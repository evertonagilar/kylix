%% kylix_dns, asked by the client of Erlang, inet_res, and with bytes that no client sends. On Kylix and on the official Erlang.
-module(kylix_dns_test).
-export([run/0]).

-define(TEXT, """
# The machines of the work
10.20.0.10   intranet.trabalho.lab intranet
10.20.0.11   git.trabalho.lab      # with a comment
fd00::20     intranet.trabalho.lab
""").

-spec run() -> no_return().
run() ->
    process_flag(trap_exit, true),
    Hosts = kylix_dns:hosts(?TEXT, "trabalho.lab"),
    Find = fun
        ("site.lab") -> {ok, [{cname, "web.lab"}]};
        ("web.lab") -> {ok, [{a, {10, 1, 1, 1}}, {a, {10, 1, 1, 2}}, {txt, ["v=1"]}, {mx, {10, "mail.lab"}}]};
        ("_sip._tcp.lab") -> {ok, [{srv, {0, 5, 5060, "web.lab"}}]};
        ("loop.lab") -> {ok, [{cname, "loop.lab"}]};
        ("away.lab") -> {ok, [{cname, "example.org"}]};
        ("large.lab") -> {ok, [{a, {10, 2, N div 256, N rem 256}} || N <- lists:seq(1, 300)]};
        ("middle.lab") -> {ok, [{a, {10, 2, 0, N}} || N <- lists:seq(1, 50)]};
        ("breaks.lab") -> error(on_purpose);
        (Name) -> Hosts(Name)
    end,
    {ok, Other} = kylix_dns:start_link(#{port => 0, find => kylix_dns:hosts("10.9.9.9 tv.casa.lab", "casa.lab")}),
    Away = kylix_dns:port(Other),
    Outside = kylix_dns:route([{"casa.lab", kylix_dns:forward([{tcp, {127, 0, 0, 1}, Away}])}, {"udp.casa.lab", kylix_dns:forward([{{127, 0, 0, 1}, Away}])},
        {"dead.lab", kylix_dns:forward([{{127, 0, 0, 1}, 1}, {tcp, {127, 0, 0, 1}, 1}], 200)}], fun(_) -> none end),
    {ok, Server} = kylix_dns:start_link(#{port => 0, find => Find, outside => Outside, ttl => 60, connections => 2}),
    Port = kylix_dns:port(Server),
    A = fun(Name, Type) -> ask(Port, Name, Type, []) end,
    logger:set_primary_config(level, none),
    Tests = [
        {"a machine", {ok, [{10, 20, 0, 10}]}, fun() -> A("intranet.trabalho.lab", a) end},
        {"and its IPv6", {ok, [{16#fd00, 0, 0, 0, 0, 0, 0, 16#20}]}, fun() -> A("intranet.trabalho.lab", aaaa) end},
        {"large and small letters are the same", {ok, [{10, 20, 0, 11}]}, fun() -> A("GIT.Trabalho.LAB", a) end},
        {"the name of an address", [{ok, ["intranet.trabalho.lab"]}, {ok, ["git.trabalho.lab"]}], fun() -> [A(N, ptr) || N <- ["10.0.20.10.in-addr.arpa", "11.0.20.10.in-addr.arpa"]] end},
        {"and of an IPv6 one", {ok, ["intranet.trabalho.lab"]}, fun() -> A("0.2.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.d.f.ip6.arpa", ptr) end},
        {"a name that is not there", {error, nxdomain}, fun() -> A("nada.trabalho.lab", a) end},
        {"one that is, without this type: no error", [{ok, []}, {ok, []}], fun() -> [A("git.trabalho.lab", aaaa), A("trabalho.lab", a)] end},
        {"an end that is alike is of others", none, fun() -> kylix_dns:answer(question("xtrabalho.lab", a), Hosts, fun(_) -> none end) end},
        {"many answers, and other types", [{ok, [{10, 1, 1, 1}, {10, 1, 1, 2}]}, {ok, [["v=1"]]}, {ok, [{10, "mail.lab"}]}, {ok, [{0, 5, 5060, "web.lab"}]}], fun() -> [A("web.lab", a), A("web.lab", txt), A("web.lab", mx), A("_sip._tcp.lab", srv)] end},
        {"an alias, with what it is", {ok, ["web.lab", {10, 1, 1, 1}, {10, 1, 1, 2}]}, fun() -> A("site.lab", a) end},
        {"only the alias", {ok, ["web.lab"]}, fun() -> A("site.lab", cname) end},
        {"an alias of itself ends", {error, servfail}, fun() -> A("loop.lab", a) end},
        {"an alias of who is outside: who asked goes on", {ok, ["example.org"]}, fun() -> A("away.lab", a) end},
        {"by TCP", {ok, [{10, 20, 0, 10}]}, fun() -> ask(Port, "intranet.trabalho.lab", a, [{usevc, true}]) end},
        {"what does not fit in UDP is asked again by TCP", 300, fun() -> {ok, L} = A("large.lab", a), length(L) end},
        {"what fits is what who asks says", {{true, 0}, {false, 50}}, fun() -> {size_of(Port, "middle.lab", []), size_of(Port, "middle.lab", [{udp_payload_size, 4096}])} end},
        {"outside, by TCP, to the server of this domain", [{ok, [{10, 9, 9, 9}]}, {error, nxdomain}], fun() -> [A("tv.casa.lab", a), A("nada.casa.lab", a)] end},
        {"the most precise domain counts", {error, nxdomain}, fun() -> A("x.udp.casa.lab", a) end},
        {"outside, and nobody there: it says that it failed", {error, servfail}, fun() -> A("x.dead.lab", a) end},
        {"without outside, it refuses", {error, {refused, 5}}, fun() -> code(Away, "example.org") end},
        {"a program that breaks does not take the server with it", {{error, timeout}, {ok, [{10, 20, 0, 10}]}}, fun() -> {ask(Port, "breaks.lab", a, [{timeout, 200}, {retry, 1}]), A("intranet.trabalho.lab", a)} end},
        {"many questions in one connection", [1, 2, 3], fun() ->
            {ok, S} = gen_tcp:connect(~s"127.0.0.1", Port, [binary, {packet, 2}, {active, false}]),
            [ok = gen_tcp:send(S, <<N:16, (rest(question("git.trabalho.lab", a)))/binary>>) || N <- [1, 2, 3]],
            Ids = [begin {ok, <<Id:16, _/binary>>} = gen_tcp:recv(S, 0, 2000), Id end || _ <- [1, 2, 3]], gen_tcp:close(S), Ids end},
        {"more connections than the most: the third ends, and the place comes back", {{error, closed}, ok}, fun() ->
            Open = fun() -> {ok, S} = gen_tcp:connect(~s"127.0.0.1", Port, [binary, {packet, 2}, {active, false}]), S end,
            [One, Two] = [Open(), Open()], timer:sleep(50), Three = Open(), R = gen_tcp:recv(Three, 0, 2000), [gen_tcp:close(X) || X <- [One, Two, Three]], timer:sleep(50),
            _ = Open(), timer:sleep(50), {R, element(1, ask(Port, "git.trabalho.lab", a, [{usevc, true}]))} end},
        {"an answer has no answer", none, fun() -> <<Id:16, _:1, R/bits>> = question("git.trabalho.lab", a), kylix_dns:answer(<<Id:16, 1:1, R/bits>>, Find, Outside) end},
        {"what is not a question", [none, none, {7, 1}], fun() -> [kylix_dns:answer("", Find, Outside), kylix_dns:answer("abc", Find, Outside), rcode(kylix_dns:answer(<<7:16, 0:16, 9:16, 0:48, "abc">>, Find, Outside))] end},
        {"what it does not do, it says", {9, 4}, fun() -> <<_:16, _:5, R/bits>> = question("git.trabalho.lab", a), rcode(kylix_dns:answer(<<9:16, 0:1, 2:4, R/bits>>, Find, Outside)) end},
        {"20000 broken questions: nothing breaks", ok, fun() -> Q = question("intranet.trabalho.lab", a), _ = rand:seed(exsss, {1, 2, 3}), [broken(Q, Hosts) || _ <- lists:seq(1, 20000)], ok end},
        {"200 at the same time", 200, fun() ->
            Me = self(), [spawn(fun() -> Me ! {one, A("intranet.trabalho.lab", a)} end) || _ <- lists:seq(1, 200)],
            length([1 || _ <- lists:seq(1, 200), receive {one, {ok, [{10, 20, 0, 10}]}} -> true; {one, _} -> false after 10000 -> false end]) end},
        {"a port in use is said", {error, eaddrinuse}, fun() -> kylix_dns:start_link(#{port => Port, find => Find}) end},
        {"after the end, the port is free", ok, fun() -> ok = kylix_dns:stop(Server), {ok, Again} = kylix_dns:start_link(#{port => Port, find => Find}), kylix_dns:stop(Again) end}
    ],
    Bad = [N || {N, Expected, F} <- Tests, Got <- [try F() catch C:W:St -> {C, W, St} end], Got =/= Expected, begin io:format("  FAILED ~s~n    ~0P~n", [N, Got, 30]), true end],
    io:format("dns: ~p of ~p passed~n", [length(Tests) - length(Bad), length(Tests)]),
    halt(length(Bad)).

-spec ask(inet:port_number(), binary(), atom(), [tuple()]) -> {ok, [tuple() | binary() | [binary()]]} | {error, atom()}.
ask(Port, Name, Type, Options) ->
    case inet_res:resolve(unicode:characters_to_list(Name), in, Type, [{nameservers, [{{127, 0, 0, 1}, Port}]} | Options], 5000) of
        {ok, M} -> {ok, [norm_rr(inet_dns:rr(R, data)) || R <- inet_dns:msg(M, anlist)]};
        {error, {Why, _}} when is_atom(Why) -> {error, Why};
        E -> E
    end.

-spec norm_rr(T) -> T | binary() | [binary()] | tuple() when T :: term().
norm_rr([C | _] = S) when is_integer(C) -> unicode:characters_to_binary(S);
norm_rr([S | _] = L) when is_list(S) -> [norm_rr(X) || X <- L];
norm_rr({A, B}) when is_list(B) -> {A, norm_rr(B)};
norm_rr({A, B, C, D}) when is_list(D) -> {A, B, C, norm_rr(D)};
norm_rr(V) -> V.

-spec code(inet:port_number(), binary()) -> {error, {refused, 5}} | 0..15.
code(Port, Name) -> <<_:28, Code:4, _/bits>> = udp(Port, question(Name, a)), Code =:= 5 ? {error, {refused, Code}} : Code.
-spec rcode(binary()) -> {0..65535, 0..15}.
rcode(<<Id:16, _:12, Code:4, _/binary>>) -> {Id, Code}.
-spec rest(binary()) -> binary().
rest(<<_:16, R/binary>>) -> R.

-spec question(binary(), atom()) -> binary().
question(Name, Type) -> question(Name, Type, []).
-spec question(binary(), atom(), [tuple()]) -> binary().
question(Name, Type, Opt) ->
    inet_dns:encode(inet_dns:make_msg([{header, inet_dns:make_header([{id, 7}, {opcode, query}, {rd, true}])}, {qdlist, [inet_dns:make_dns_query([{domain, unicode:characters_to_list(Name)}, {type, Type}, {class, in}])]},
        {arlist, [inet_dns:make_rr([{type, opt} | Opt]) || Opt =/= []]}])).

-spec udp(inet:port_number(), binary()) -> binary().
udp(Port, Question) ->
    {ok, S} = gen_udp:open(0, [binary, {active, false}]),
    ok = gen_udp:send(S, {127, 0, 0, 1}, Port, Question),
    {ok, {_, _, Answer}} = gen_udp:recv(S, 0, 2000), gen_udp:close(S), Answer.

%% Whether it was cut, and how many answers came
-spec size_of(inet:port_number(), binary(), [tuple()]) -> {boolean(), non_neg_integer()}.
size_of(Port, Name, Opt) ->
    <<_:22, Cut:1, _:25, N:16, _/binary>> = udp(Port, question(Name, a, Opt)), {Cut =:= 1, N}.

-spec broken(binary(), fun((binary()) -> {ok, [tuple()]} | none)) -> ok.
broken(Question, Find) ->
    At = rand:uniform(byte_size(Question)) - 1,
    <<A:At/binary, _, B/binary>> = Question,
    Bytes = rand:uniform(4) =:= 1 ? A : <<A/binary, (rand:uniform(256) - 1), B/binary>>,
    case kylix_dns:answer(Bytes, Find, fun(_) -> none end) of none -> ok; R when is_binary(R) -> ok end.
