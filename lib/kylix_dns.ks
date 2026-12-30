%% A DNS server, in UDP and in TCP. The program says what each name is, and this module speaks the protocol:
%%
%%     Machines = kylix_dns:hosts(~"10.20.0.10 intranet.trabalho.lab intranet", ~"trabalho.lab"),
%%     {ok, _} = kylix_dns:start_link(#{port => 53, find => Machines, outside => kylix_dns:forward([{{10, 0, 0, 2}, 53}])}).
%%
%% find gets a name, in small letters and without the last point, and gives everything that it has, of any type. This module
%% takes from it what was asked, follows the aliases, and says what is too large for UDP. What find says that is not its own
%% goes to outside, as it came. answer/3 does the same without a socket, for who gets the questions in another way.
%% The formats of the messages are of inet_dns, that comes with Erlang.
-module(kylix_dns).
-behaviour(gen_server).

-export([start_link/1, start_link/2, port/1, stop/1, answer/3, hosts/1, hosts/2, forward/1, forward/2, route/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export_type([name/0, entry/0, find/0, outside/0, options/0, server/0]).

-include_lib("kernel/src/inet_dns.hrl").

-define(ALIASES, 8).            % how many of them, one after the other
-define(UDP, 512).              % what fits in UDP, when who asks does not say more
-define(MOST_UDP, 1232).        % and the most: larger ones may be cut in pieces by the network, and lost
-define(IDLE, 10000).           % ms that a TCP connection may say nothing

-type name() :: binary().
%% {a, {10, 0, 0, 1}}, {aaaa, _}, {cname, "other.name"}, {ptr, "name"}, {txt, ["text"]}, {mx, {10, "name"}}, {srv, {0, 0, Port, "name"}}
-type rdata() ::
    inet:ip_address()
    | binary()
    | charlist()
    | [binary() | charlist()]
    | {non_neg_integer(), binary() | charlist()}
    | {non_neg_integer(), non_neg_integer(), inet:port_number(), binary() | charlist()}
    | tuple().
-type entry() :: {Type :: atom(), Data :: rdata()}.
-type server_state() :: #{options := options(), udp := gen_udp:socket(), tcp := gen_tcp:socket(), port := inet:port_number()}.
-type find() :: fun((name()) -> {ok, [entry()]} | not_found | outside).
-type outside() :: (Question: binary) -> binary | none.
-type server() :: {inet:ip_address(), inet:port_number()} | {tcp, inet:ip_address(), inet:port_number()}.
-type options() :: #{
    find := find(),
    outside => outside(),               %% without it, these questions are refused
    ip => inet:ip_address(),            %% {127, 0, 0, 1}
    port => inet:port_number(),         %% 53. With 0 the system chooses: port/1 says which
    ttl => non_neg_integer(),           %% seconds that who asked may keep the answer (5)
    connections => pos_integer()        %% of TCP, at the same time (100)
}.

%% --- The server ---

-spec start_link(options()) -> gen_server:start_ret().
start_link(Options) -> gen_server:start_link(?MODULE, Options, []).

-spec start_link(gen_server:server_name(), options()) -> gen_server:start_ret().
start_link(Name, Options) -> gen_server:start_link(Name, ?MODULE, Options, []).

-spec port(gen_server:server_ref()) -> inet:port_number().
port(Server) -> gen_server:call(Server, port).

-spec stop(gen_server:server_ref()) -> ok.
stop(Server) -> gen_server:stop(Server).

-spec init(options()) -> {ok, server_state()} | {stop, inet:posix()}.
init(#{find := Find} = O) when is_function(Find, 1) ->
    Ip = O?.ip ?? {127, 0, 0, 1},
    maybe
        {ok, Udp, Tcp} ?= open(Ip, O?.port ?? 53, 10),
        {ok, Port} = inet:port(Udp),
        Left = counters:new(1, []), counters:put(Left, 1, O?.connections ?? 100),
        _ = spawn_link(fun() -> accept(Tcp, O, Left) end),
        {ok, #{options => O, udp => Udp, tcp => Tcp, port => Port}}
    else
        {error, Why} -> {stop, Why}
    end.

%% The same port in both. One that the system chose for UDP may have someone in TCP: then it chooses another.
-spec open(inet:ip_address(), inet:port_number(), pos_integer()) -> {ok, gen_udp:socket(), gen_tcp:socket()} | {error, inet:posix()}.
open(Ip, Port, Times) ->
    Family = tuple_size(Ip) === 8 ? inet6 : inet,
    maybe
        {ok, Udp} ?= gen_udp:open(Port, [Family, binary, {ip, Ip}, {active, 100}]),
        {ok, Real} = inet:port(Udp),
        case gen_tcp:listen(Real, [Family, binary, {ip, Ip}, {active, false}, {packet, 2}, {reuseaddr, true}, {nodelay, true}]) of
            {ok, Tcp} -> {ok, Udp, Tcp};
            {error, eaddrinuse} when Port === 0, Times > 1 -> gen_udp:close(Udp), open(Ip, Port, Times - 1);
            {error, Why} -> gen_udp:close(Udp), {error, Why}
        end
    end.

-spec handle_call(port, gen_server:from(), server_state()) -> {reply, inet:port_number(), server_state()}.
handle_call(port, _, S) -> {reply, S.port, S}.

-spec handle_cast(Msg, server_state()) -> {noreply, server_state()} when Msg :: term().
handle_cast(_, S) -> {noreply, S}.

%% A question that takes long, or breaks, does not hold the others.
-spec handle_info(Msg, server_state()) -> {noreply, server_state()} when Msg :: term().
handle_info({udp, Udp, From, Port, Question}, #{udp := Udp} = S) ->
    _ = spawn(fun() -> case reply(Question, S.options, udp) of none -> ok; A -> gen_udp:send(Udp, From, Port, A) end end),
    {noreply, S};
handle_info({udp_passive, Udp}, S) -> ok = inet:setopts(Udp, [{active, 100}]), {noreply, S};
handle_info(_, S) -> {noreply, S}.

-spec terminate(Reason, server_state()) -> ok when Reason :: term().
terminate(_, S) -> gen_udp:close(S.udp), gen_tcp:close(S.tcp).

-spec accept(gen_tcp:socket(), options(), counters:counters_ref()) -> ok.
accept(Tcp, O, Left) ->
    case gen_tcp:accept(Tcp) of
        {ok, Socket} ->
            ok = counters:sub(Left, 1, 1),
            case counters:get(Left, 1) >= 0 of
                true ->
                    {Pid, _} = spawn_monitor(fun() -> receive go -> connection(Socket, O) end end),
                    ok = gen_tcp:controlling_process(Socket, Pid),
                    Pid ! go;
                false -> gen_tcp:close(Socket), counters:add(Left, 1, 1)
            end,
            ended(Left), accept(Tcp, O, Left);
        {error, closed} -> ok;
        {error, _} -> timer:sleep(100), ended(Left), accept(Tcp, O, Left)
    end.

%% The places of the ones that ended are free again.
-spec ended(counters:counters_ref()) -> ok.
ended(Left) -> receive {'DOWN', _, process, _, _} -> counters:add(Left, 1, 1), ended(Left) after 0 -> ok end.

-spec connection(gen_tcp:socket(), options()) -> ok.
connection(Socket, O) ->
    maybe
        {ok, Question} ?= gen_tcp:recv(Socket, 0, ?IDLE),
        Answer = reply(Question, O, tcp),
        true ?= is_binary(Answer),
        ok ?= gen_tcp:send(Socket, Answer),
        connection(Socket, O)
    else
        _ -> gen_tcp:close(Socket)
    end.

-spec reply(binary(), options(), udp | tcp) -> binary() | none.
reply(Question, O, Way) -> answer(Question, O.find, #{outside => O?.outside ?? fun refused/1, ttl => O?.ttl ?? 5, way => Way}).

%% --- A question and its answer ---

%% With more than outside: ttl, and way, that is udp or tcp. In udp, what does not fit is said to be cut, and who asked
%% asks again in TCP. none: it is not a question, and there is nothing to say.
-spec answer(binary(), find(), outside() | #{outside := outside(), ttl => non_neg_integer(), way => udp | tcp}) -> binary() | none.
answer(Bytes, Find, Outside) when is_function(Outside, 1) -> answer(Bytes, Find, #{outside => Outside});
answer(<<_:16, 1:1, _/bits>>, _, _) -> none;         % an answer: to answer it would never end
answer(Bytes, Find, O) ->
    case inet_dns:decode(Bytes, false) of
        {ok, #dns_rec{header = #dns_header{opcode = query}, qdlist = [#dns_query{class = in, domain = Name, type = Type}]} = Asked} ->
            case records(name(Name), Type, Find, ?ALIASES) of
                outside -> (O.outside)(Bytes);
                {Code, Found} -> fits(says(Asked, Code, [rr(R, Name, O?.ttl ?? 5) || R <- Found]), Asked, O?.way ?? udp)
            end;
        {ok, #dns_rec{header = #dns_header{opcode = query}, qdlist = [_]} = Asked} -> inet_dns:encode(says(Asked, ?REFUSED, []));
        {ok, #dns_rec{header = #dns_header{opcode = query}} = Asked} -> inet_dns:encode(says(Asked, ?FORMERR, []));
        {ok, Asked} -> inet_dns:encode(says(Asked, ?NOTIMP, []));
        {error, _} -> wrong(Bytes)
    end.

%% What a name has of this type. A name that exists without it is no error: to say so would end the search of the other types.
-spec records(name(), atom(), find(), non_neg_integer()) -> outside | {non_neg_integer(), [{name(), entry()}]}.
records(Name, Type, Find, Times) ->
    case Find(Name) of
        {ok, All} ->
            case {[{Name, R} || {T, _} = R <- All, T === Type orelse Type === any], lists:keyfind(cname, 1, All)} of
                {[], {cname, Other} = Alias} when Times > 0 ->
                    %% The other name may be of who is outside. Who asked goes on from here.
                    case records(name(Other), Type, Find, Times - 1) of
                        outside -> {?NOERROR, [{Name, Alias}]};
                        {Code, More} -> {Code, [{Name, Alias} | More]}
                    end;
                {[], {cname, _}} -> {?SERVFAIL, []};
                {Found, _} -> {?NOERROR, Found}
            end;
        not_found -> {?NXDOMAIN, []};
        outside -> outside
    end.

%% The name goes back as it was written, with its large letters.
-spec rr({name(), entry()}, charlist(), non_neg_integer()) -> #dns_rr{}.
rr({Name, {Type, Data}}, Asked, Ttl) ->
    #dns_rr{domain = Name === name(Asked) ? Asked : binary_to_list(Name), type = Type, class = in, ttl = Ttl, data = text(Data)}.

-spec text(rdata()) -> rdata().
text(B) when is_binary(B) -> binary_to_list(B);
text({P, Host}) when is_binary(Host) -> {P, binary_to_list(Host)};
text({P, W, Port, Host}) when is_binary(Host) -> {P, W, Port, binary_to_list(Host)};
text(T) -> T.

-spec says(#dns_rec{}, non_neg_integer(), [#dns_rr{}]) -> #dns_rec{}.
says(Asked, Code, Answers) ->
    H = Asked#dns_rec.header,
    Asked#dns_rec{header = H#dns_header{qr = true, aa = Code in [?NOERROR, ?NXDOMAIN], tc = false, ra = true, pr = false, rcode = Code}, anlist = Answers, nslist = [],
        arlist = [#dns_rr_opt{udp_payload_size = ?MOST_UDP} || #dns_rr_opt{} <- Asked#dns_rec.arlist]}.

-spec fits(#dns_rec{}, #dns_rec{}, udp | tcp) -> binary().
fits(Answer, Asked, Way) ->
    Bytes = inet_dns:encode(Answer),
    Most = case [N || #dns_rr_opt{udp_payload_size = N} <- Asked#dns_rec.arlist] of [N | _] -> min(?MOST_UDP, max(?UDP, N)); [] -> ?UDP end,
    case Way === tcp orelse byte_size(Bytes) =< Most of
        true -> Bytes;
        false -> H = Answer#dns_rec.header, inet_dns:encode(Answer#dns_rec{header = H#dns_header{tc = true}, anlist = []})
    end.

%% Something else came, but with the number of a question: it is told that it could not be read.
-spec wrong(binary()) -> binary() | none.
wrong(<<Id:16, 0:1, Opcode:4, _:2, Rd:1, _:72, _/binary>>) -> <<Id:16, 1:1, Opcode:4, 0:2, Rd:1, 0:4, ?FORMERR:4, 0:64>>;
wrong(_) -> none.

-spec refused(binary()) -> binary() | none.
refused(Question) -> case inet_dns:decode(Question, false) of {ok, Asked} -> inet_dns:encode(says(Asked, ?REFUSED, [])); {error, _} -> none end.

-spec name(binary() | charlist()) -> name().
name(Name) ->
    Small = string:lowercase(unicode:characters_to_binary(Name, latin1)),
    case byte_size(Small) of
        N when N > 1, binary_part(Small, N - 1, 1) === "." -> binary_part(Small, 0, N - 1);
        _ -> Small
    end.

%% --- Names from a text ---

%% The format of /etc/hosts: an address and its names, in each line. The address also gives its first name back.
-spec hosts(iodata()) -> find().
hosts(Text) -> hosts(Text, "").

%% The names under Domain, and Domain itself, are all here: one that is not in the text does not exist, and for others see outside.
-spec hosts(iodata(), name()) -> find().
hosts(Text, Domain) ->
    Lines = [string:lexemes(hd(binary:split(L, "#")), ~s" \t\r") || L <- binary:split(iolist_to_binary(Text), "\n", [global])],
    Pairs = lists:append([machine(address(Ip), [name(N) || N <- Names]) || [Ip | [_ | _] = Names] <- Lines]),
    Known = maps:groups_from_list(fun({N, _}) -> N end, fun({_, R}) -> R end, Pairs),
    Own = name(Domain),
    fun(Name) ->
        case Known of
            #{Name := Records} -> {ok, Records};
            #{} -> Own !== "" andalso is_under(Name, Own) ? (Name === Own ? {ok, []} : not_found) : outside
        end
    end.

-spec machine(inet:ip_address(), [name(), ...]) -> [{name(), entry()}].
machine(Ip, [First | _] = Names) -> [{back(Ip), {ptr, First}} | [{N, {tuple_size(Ip) === 4 ? a : aaaa, Ip}} || N <- Names]].

-spec address(binary()) -> inet:ip_address().
address(Text) -> case inet:parse_address(binary_to_list(Text)) of {ok, Ip} -> Ip; {error, _} -> error({bad_address, Text}) end.

-spec back(inet:ip_address()) -> name().
back({A, B, C, D}) -> ~f"{{D}}.{{C}}.{{B}}.{{A}}.in-addr.arpa";
back(Ip) ->
    Digits = lists:reverse([io_lib:format("~.16b", [N]) || <<N:4>> <= << <<W:16>> || W <- tuple_to_list(Ip) >>]),
    iolist_to_binary([lists:join(".", Digits), ".ip6.arpa"]).

-spec is_under(name(), name()) -> boolean().
is_under(Name, Domain) -> Name === Domain orelse binary:longest_common_suffix([Name, <<".", Domain/binary>>]) === byte_size(Domain) + 1.

%% --- The questions that go to another server ---

%% The first of the servers that answers. {tcp, Ip, Port} asks in TCP, for who is on the other side of a tunnel.
-spec forward([server()]) -> outside().
forward(Servers) -> forward(Servers, 3000).

-spec forward([server()], timeout()) -> outside().
forward(Servers, Time) -> fun(Question) -> first(Servers, Question, Time) end.

%% Each domain has its server, and the others have Default. The most precise domain is the one that counts.
-spec route([{name(), outside()}], outside()) -> outside().
route(Ways, Default) ->
    Sorted = lists:sort(fun({A, _}, {B, _}) -> byte_size(A) >= byte_size(B) end, [{name(D), F} || {D, F} <- Ways]),
    fun(Question) ->
        case inet_dns:decode(Question, false) of
            {ok, #dns_rec{qdlist = [#dns_query{domain = Asked} | _]}} ->
                Name = name(Asked),
                case [F || {D, F} <- Sorted, is_under(Name, D)] of [F | _] -> F(Question); [] -> Default(Question) end;
            _ -> none
        end
    end.

%% With no answer from any, it says that it failed: silence would make who asked wait for nothing.
-spec first([server()], binary(), timeout()) -> binary() | none.
first([], Question, _) -> case inet_dns:decode(Question, false) of {ok, Asked} -> inet_dns:encode(says(Asked, ?SERVFAIL, [])); {error, _} -> none end;
first([Server | Rest], Question, Time) -> case ask(Server, Question, Time) of {ok, Answer} -> Answer; {error, _} -> first(Rest, Question, Time) end.

%% The socket only takes what comes from this server, and an answer has the number of its question.
-spec ask(server(), binary(), timeout()) -> {ok, binary()} | {error, inet:posix() | timeout}.
ask({tcp, Ip, Port}, Question, Time) ->
    maybe
        {ok, Socket} ?= gen_tcp:connect(Ip, Port, [binary, {active, false}, {packet, 2}], Time),
        Answer = maybe ok ?= gen_tcp:send(Socket, Question), gen_tcp:recv(Socket, 0, Time) end,
        gen_tcp:close(Socket),
        Answer
    end;
ask({Ip, Port}, <<Id:2/binary, _/binary>> = Question, Time) ->
    {ok, Socket} = gen_udp:open(0, [binary, {active, false}, tuple_size(Ip) === 8 ? inet6 : inet]),
    defer gen_udp:close(Socket),
    maybe
        ok ?= gen_udp:connect(Socket, Ip, Port),
        ok ?= gen_udp:send(Socket, Question),
        waits(Socket, Id, erlang:monotonic_time(millisecond) + Time)
    end.

-spec waits(gen_udp:socket(), binary(), integer()) -> {ok, binary()} | {error, inet:posix() | timeout}.
waits(Socket, Id, End) ->
    case gen_udp:recv(Socket, 0, max(0, End - erlang:monotonic_time(millisecond))) of
        {ok, {_, _, <<Id:2/binary, 1:1, _/bits>> = Answer}} -> {ok, Answer};
        {ok, _} -> waits(Socket, Id, End);
        {error, Why} -> {error, Why}
    end.
