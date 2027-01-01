%% The provider distributed (#254) with programs that are really apart: each member is a process of the system, and they end with kill -9.
%% Between each two of them there is a proxy of this test, by its own address of 127.0.0.0/8, so that the network between any two of
%% them ends and comes back.
-module(kylix_cluster_test).
-export([run/0, official/0, bench/0, node/1]).
%% In the members
-export([open/0, put/2, put/3, get/1, add/2, delete/1, all/0, close/0, session/2, watched/1, capable/0, fill/2, measured/3, seen/0]).

-kv(items, string, integer).

-type name() :: binary().
-type net() :: #{pid := pid(), names := [name()], ports := #{name() => inet:port_number()}, dir := charlist()}.
-type member() :: #{name := name(), port := port(), conn := pid(), os := charlist()}.
-type members() :: #{name() => member()}.

-define(SECRET, "0123456789abcdef0123456789abcdef").

-spec run() -> ok.
run() ->
    report(tests() ++ [
        {"many changes and reads, while members end and the network divides", fun() -> storm(list_to_integer(os:getenv(~s"STORM_MS", ~s"25000"))) end}
    ]).

-spec official() -> ok.
official() -> report(tests()).

-spec tests() -> [{string(), fun(() -> ok)}].
tests() -> [
    {"the settings", fun settings/0},
    {"alone", fun alone/0},
    {"three members: all of them have everything, and see it at once", fun three/0},
    {"the leader ends with kill -9, and another one starts", fun killed/0},
    {"a member that is away from the others does not answer with what is old", fun divided/0},
    {"a leader that stopped, and goes on later", fun stopped/0},
    {"without a majority nothing is answered, and no other group begins", fun majority_lost/0},
    {"one after the other, all of them start again, and nothing is lost", fun rolling/0},
    {"all of them leave at the same time", fun all_leave/0},
    {"what expires", fun expired/0},
    {"who has another secret, another group or another name does not come in", fun strangers/0},
    {"the secret changes while they run", fun new_secret/0},
    {"sessions: in one, seen in another, ended in the third", fun sessions/0},
    {"watching", fun watching/0},
    {"many entries, for one that comes later, while the others change them", fun large/0}
].

-spec report([{string(), fun(() -> ok)}]) -> ok.
report(Tests) ->
    logger:set_primary_config(level, error),
    Only = os:getenv(~s"ONLY", ~s""),
    Chosen = [T || {Name, _} = T <- Tests, Only =:= ~s"" orelse string:find(Name, Only) =/= nomatch],
    Good = [Name || {Name, F} <- Chosen, begin
        At = erlang:monotonic_time(millisecond),
        try F() of ok -> io:put_chars(~f"  ok {{Name}} ({{erlang:monotonic_time(millisecond) - At}} ms)\n"), true
        catch C:Why:Stack -> io:format("  FAILED ~ts~n~tp~n", [Name, {C, Why, Stack}]), said(), halt(1)
        end
    end],
    io:format("cluster: ~b of ~b passed~n", [length(Good), length(Chosen)]),
    length(Good) =:= length(Chosen) orelse halt(1),
    ok.

%% What the members wrote
-spec said() -> ok.
said() -> receive {Port, {data, Text}} when is_port(Port) -> io:put_chars([io_lib:format("~p ", [Port]), Text]), said() after 0 -> ok end.

%% ------------------------------------------------------------------
%% The network
%% ------------------------------------------------------------------

%% Each member finds the others by name, and the address of a name is another one for each who asks: 127.1.FROM.TO.
-spec net([name()]) -> net().
net(Names) ->
    Dir = filename:join(~s"/tmp", ~s"kylix_cluster_test_" ++ os:getpid() ++ ~s"_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    %% The real ports. Nobody else takes them in the meantime, most of the time.
    Ports = #{N => free_port() || N <- Names},
    Self = self(),
    Pid = spawn(fun() ->
        _ = ets:new(cut, [named_table, public]),
        [begin
            {ok, L} = gen_tcp:listen(7946, [binary, {active, false}, {reuseaddr, true}, {ip, {127, 1, number(From, Names), number(To, Names)}}, {nodelay, true}, {backlog, 128}]),
            spawn_link(fun() -> passing(L, {From, To}, maps:get(To, Ports)) end)
        end || From <- Names, To <- Names, From =/= To],
        Self ! {self(), ready},
        receive {Self, stop} -> exit(shutdown) end
    end),
    receive {Pid, ready} -> ok end,
    #{pid => Pid, names => Names, ports => Ports, dir => Dir}.

-spec number(name(), [name()]) -> pos_integer().
number(Name, [Name | _]) -> 1;
number(Name, [_ | T]) -> 1 + number(Name, T).

-spec free_port() -> inet:port_number().
free_port() ->
    {ok, L} = gen_tcp:listen(0, []),
    {ok, Port} = inet:port(L),
    ok = gen_tcp:close(L),
    Port.

-spec passing(gen_tcp:socket(), {name(), name()}, inet:port_number()) -> no_return().
passing(Listen, Pair, Port) ->
    {ok, In} = gen_tcp:accept(Listen),
    Pid = spawn(fun() ->
        receive go -> ok end,
        case ets:member(cut, Pair) of
            true -> ok;
            false ->
                case gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, true}, {nodelay, true}], 1000) of
                    {ok, Out} -> ok = inet:setopts(In, [{active, true}]), pumped(In, Out, Pair);
                    {error, _} -> ok
                end
        end
    end),
    ok = gen_tcp:controlling_process(In, Pid),
    Pid ! go,
    passing(Listen, Pair, Port).

-spec pumped(gen_tcp:socket(), gen_tcp:socket(), {name(), name()}) -> ok.
pumped(In, Out, Pair) ->
    receive
        {tcp, From, Bytes} ->
            %% What was on its way is lost.
            case ets:member(cut, Pair) of
                true -> ok;
                false -> _ = gen_tcp:send(From =:= In ? Out : In, Bytes), pumped(In, Out, Pair)
            end;
        {tcp_closed, _} -> ok;
        {tcp_error, _, _} -> ok
    after 50 -> ets:member(cut, Pair) ? ok : pumped(In, Out, Pair)
    end.

%% These are away from the others, in both ways.
-spec cut([name()], net()) -> ok.
cut(Away, #{names := Names}) ->
    ets:insert(cut, [{Pair} || A <- Away, B <- Names -- Away, Pair <- [{A, B}, {B, A}]]),
    ok.

-spec healed() -> ok.
healed() -> ets:delete_all_objects(cut), ok.

-spec ended(net(), members()) -> ok.
ended(#{pid := Pid, dir := Dir}, Members) ->
    [killed(M) || #{port := Port} = M <- maps:values(Members), erlang:port_info(Port) =/= undefined],
    Ref = monitor(process, Pid),
    Pid ! {self(), stop},
    receive {'DOWN', Ref, process, _, _} -> ok end,
    ok = file:del_dir_r(Dir).

%% ------------------------------------------------------------------
%% The members
%% ------------------------------------------------------------------

-spec environment(name(), net()) -> [{charlist(), charlist()}].
environment(Name, #{names := Names, ports := Ports, dir := Dir}) ->
    Rc = filename:join(Dir, binary_to_list(Name) ++ ~s".inetrc"),
    ok = file:write_file(Rc, [[io_lib:format("{host, {127,1,~b,~b}, [~p]}.~n", [number(Name, Names), number(N, Names), binary_to_list(<<N/binary, "-test">>)]) || N <- Names], "{lookup, [file]}.\n"]),
    [{~s"ERL_INETRC", Rc}, {~s"KYLIX_CLUSTER", ~s"static"}, {~s"KYLIX_CLUSTER_NAME", ~s"tests"}, {~s"KYLIX_CLUSTER_MEMBER", binary_to_list(Name)},
        {~s"KYLIX_CLUSTER_PORT", integer_to_list(maps:get(Name, Ports))}, {~s"KYLIX_CLUSTER_LISTEN", ~s"127.0.0.1"}, {~s"KYLIX_CLUSTER_SECRET", binary_to_list(?SECRET)},
        {~s"KYLIX_CLUSTER_MEMBERS", lists:flatten(lists:join($,, [io_lib:format("~ts=~ts-test:7946", [N, N]) || N <- Names]))}].

-spec started(name(), net()) -> member().
started(Name, Net) -> started_with(Name, environment(Name, Net)).

-spec started_with(name(), [{charlist(), charlist() | false}]) -> member().
started_with(Name, Env) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {packet, 4}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    Erl = filename:join([code:root_dir(), ~s"bin", ~s"erl"]),
    Opened = open_port({spawn_executable, Erl}, [{args, [~s"-noinput", ~s"-pa", filename:dirname(code:which(?MODULE)), ~s"-eval", lists:flatten(io_lib:format("kylix_cluster_test:node(~b).", [Port]))]},
        {env, [{~s"KYLIX_TARGET", ~s"64MB"} | Env]}, stderr_to_stdout, binary, exit_status]),
    {ok, Socket} = gen_tcp:accept(L, 20000),
    ok = gen_tcp:close(L),
    Conn = spawn(fun() -> receive go -> ok = inet:setopts(Socket, [{active, true}]), talking(Socket) end end),
    ok = gen_tcp:controlling_process(Socket, Conn),
    Conn ! go,
    #{name => Name, port => Opened, conn => Conn, os => asked(Conn, {os, getpid, []})}.

%% The questions of many processes to a member. The answers come in any order.
-spec talking(gen_tcp:socket()) -> ok.
talking(Socket) ->
    receive
        {ask, Id, Call} -> _ = gen_tcp:send(Socket, term_to_binary({Id, Call})), talking(Socket);
        {tcp, Socket, Bytes} -> {{Pid, _} = Id, Answer} = binary_to_term(Bytes), Pid ! {Id, Answer}, talking(Socket);
        {tcp_closed, Socket} -> ok
    end.

%% The program of a member: does what this test says. The stores are open since the beginning.
-spec node(inet:port_number()) -> no_return().
node(Port) ->
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}, {packet, 4}]),
    logger:set_primary_config(level, os:getenv(~s"VERBOSE") =:= false ? error : notice),
    serving(Socket).

-spec serving(gen_tcp:socket()) -> no_return().
serving(Socket) ->
    case gen_tcp:recv(Socket, 0) of
        {ok, Bytes} ->
            {Id, {M, F, As}} = binary_to_term(Bytes),
            spawn(fun() -> _ = gen_tcp:send(Socket, term_to_binary({Id, try apply(M, F, As) catch C:Why -> {C, Why} end})) end),
            serving(Socket);
        {error, _} -> halt()
    end.

-spec asked(pid(), {module(), atom(), list()}) -> dynamic().
asked(Conn, Call) ->
    Id = {self(), erlang:unique_integer()},
    Ref = monitor(process, Conn),
    Conn ! {ask, Id, Call},
    receive
        {Id, Answer} -> demonitor(Ref, [flush]), Answer;
        {'DOWN', Ref, process, _, _} -> {error, ended}
    after 60000 -> error({no_answer, Call})
    end.

-spec does(member(), atom(), list()) -> dynamic().
does(#{conn := Conn}, F, As) -> asked(Conn, {?MODULE, F, As}).

-spec status(member()) -> dynamic().
status(#{conn := Conn}) -> asked(Conn, {kylix_cluster, status, []}).

-spec killed(member()) -> ok.
killed(#{os := Os, port := Port}) -> _ = os:cmd(~s"kill -9 " ++ Os ++ ~s" 2>/dev/null"), exited(Port).

-spec signal(charlist(), member()) -> ok.
signal(Name, #{os := Os}) -> _ = os:cmd(~s"kill -" ++ Name ++ ~s" " ++ Os), ok.

-spec exited(port()) -> ok.
exited(Port) -> receive {Port, {exit_status, _}} -> ok after 20000 -> error(still_running) end.

%% As a pod that ends: with SIGTERM
-spec left(member()) -> ok.
left(#{port := Port} = M) -> signal(~s"TERM", M), exited(Port).

%% All of them, when they can answer
-spec group([name()]) -> {net(), members()}.
group(Names) ->
    Net = net(Names),
    Members = #{Name => started(Name, Net) || Name <- Names},
    [ok = does(M, open, []) || M <- maps:values(Members)],
    N = length(Names),
    ok = until(fun() -> lists:all(fun(M) -> #{state := voter, leader := L, members := Ms} = status(M), L =/= none andalso map_size(Ms) =:= N end, maps:values(Members)) end),
    {Net, Members}.

-spec again(name(), {net(), members()}) -> members().
again(Name, {Net, Members}) ->
    M = started(Name, Net),
    ok = does(M, open, []),
    Members#{Name => M}.

-spec until(fun(() -> boolean())) -> ok.
until(F) -> until(F, erlang:monotonic_time(millisecond) + 60000).

-spec until(fun(() -> boolean()), integer()) -> ok.
until(F, Deadline) ->
    case {try F() catch error:{badmatch, _} -> false end, erlang:monotonic_time(millisecond) < Deadline} of
        {true, _} -> ok;
        {false, true} -> timer:sleep(50), until(F, Deadline);
        {false, false} -> error(too_late)
    end.

-spec leader(members()) -> name().
leader(Members) ->
    ok = until(fun() -> [1 || M <- maps:values(Members), status(M).is_leader] =/= [] end),
    [Name | _] = [N || N := M <- Members, status(M).is_leader],
    Name.

%% What a member does, for this test. Only this module has the store.

-spec open() -> ok | {error, string()}.
open() -> kylix_kv:open(?MODULE, [{?MODULE, 'items'}], #{"items" => #{provider => "distributed"}}).
-spec close() -> ok.
close() -> kylix_kv:close(?MODULE).
-spec put(string(), integer()) -> ok | {error, kylix_kv:kv_error()}.
put(K, V) -> kylix_kv:put(items, K, V).
-spec put(string(), integer(), kylix_kv:put_options()) -> ok | {error, kylix_kv:kv_error()}.
put(K, V, Options) -> kylix_kv:put(items, K, V, Options).
-spec get(string()) -> {ok, integer()} | {error, kylix_kv:kv_error()}.
get(K) -> kylix_kv:get(items, K).
-spec add(string(), pos_integer()) -> [{ok, integer()} | {error, kylix_kv:kv_error()}].
add(K, Times) -> [kylix_kv:increment(items, K) || _ <- lists:seq(1, Times)].
-spec delete(string()) -> ok | {error, kylix_kv:kv_error()}.
delete(K) -> kylix_kv:delete(items, K).
-spec all() -> [{string(), integer()}].
all() -> lists:sort(kylix_kv:entries(items)).
-spec seen() -> dynamic().
seen() -> {os:system_time(millisecond) rem 100000, kylix_cluster:status()}.
-spec capable() -> kylix_kv_provider:capabilities().
capable() -> kylix_kv:capabilities(items).
-spec fill(integer(), integer()) -> ok.
fill(From, To) ->
    Workers = [spawn_monitor(fun() -> [ok = kylix_kv:put(items, ~f"k{{N}}", N) || N <- lists:seq(From + W, To, 20)] end) || W <- lists:seq(0, 19)],
    [receive {'DOWN', Ref, process, _, normal} -> ok; {'DOWN', Ref, process, _, Why} -> error(Why) end || {_, Ref} <- Workers],
    ok.

%% ------------------------------------------------------------------
%% The tests
%% ------------------------------------------------------------------

-spec settings() -> ok.
settings() ->
    Good = #{"KYLIX_CLUSTER" => "static", "KYLIX_CLUSTER_NAME" => "shop", "KYLIX_CLUSTER_MEMBER" => "a", "KYLIX_CLUSTER_SECRET" => ?SECRET, "KYLIX_CLUSTER_MEMBERS" => "a=10.0.0.1:7946, b=[::1]:7947"},
    {ok, #{kind := alone}} = kylix_cluster:settings(#{}),
    {ok, #{kind := static, port := 7946, members := #{"b" := "[::1]:7947"}}} = kylix_cluster:settings(Good),
    {ok, #{port := 9000}} = kylix_cluster:settings(Good#{"KYLIX_CLUSTER_PORT" => "9000"}),
    Bad = [
        {Good#{"KYLIX_CLUSTER" => "raft"}, "KYLIX_CLUSTER:"},
        {maps:remove("KYLIX_CLUSTER", Good), "KYLIX_CLUSTER:"},
        {Good#{"KYLIX_CLUSTER_NAMES" => "x"}, "KYLIX_CLUSTER_NAMES:"},
        {Good#{"KYLIX_CLUSTER_NAME" => "Shop!"}, "KYLIX_CLUSTER_NAME:"},
        {Good#{"KYLIX_CLUSTER_MEMBER" => "c"}, "KYLIX_CLUSTER_MEMBER:"},
        {Good#{"KYLIX_CLUSTER_SECRET" => "short"}, "KYLIX_CLUSTER_SECRET:"},
        {maps:remove("KYLIX_CLUSTER_SECRET", Good), "KYLIX_CLUSTER_SECRET_FILE:"},
        {Good#{"KYLIX_CLUSTER_SECRET_FILE" => "/x"}, "KYLIX_CLUSTER_SECRET:"},
        {Good#{"KYLIX_CLUSTER_MEMBERS" => "a=10.0.0.1"}, "KYLIX_CLUSTER_MEMBERS:"},
        {Good#{"KYLIX_CLUSTER_MEMBERS" => "a=1.1.1.1:1,a=1.1.1.2:1"}, "KYLIX_CLUSTER_MEMBERS:"},
        {Good#{"KYLIX_CLUSTER_PORT" => "70000"}, "KYLIX_CLUSTER_PORT:"},
        {Good#{"KYLIX_CLUSTER_LISTEN" => "localhost"}, "KYLIX_CLUSTER_LISTEN:"},
        {Good#{"KYLIX_CLUSTER_UID" => "x"}, "KYLIX_CLUSTER_UID:"},
        {Good#{"KYLIX_CLUSTER" => "kubernetes"}, "KYLIX_CLUSTER_MEMBERS:"},
        {maps:remove("KYLIX_CLUSTER_MEMBERS", Good#{"KYLIX_CLUSTER" => "kubernetes"}), "KYLIX_CLUSTER_UID:"}
    ],
    [case kylix_cluster:settings(Env) of
        {error, Why} -> string:prefix(Why, Begin) =/= nomatch orelse error({Begin, Why});
        {ok, _} -> error({Begin, taken})
    end || {Env, Begin} <- Bad],
    ok.

-spec alone() -> ok.
alone() ->
    M = started_with("alone", []),
    ok = does(M, open, []),
    ok = does(M, put, ["a", 1]),
    {ok, 1} = does(M, get, ["a"]),
    #{kind := alone, state := voter, is_leader := true, redundancy := 0, entries := 1} = status(M),
    #{replicated := false, shared := false, durable := false, watch := true} = does(M, capable, []),
    true = asked(M.conn, {kylix_cluster, is_ready, []}),
    ok = does(M, close, []),
    none = status(M),
    left(M).

-spec three() -> ok.
three() ->
    {Net, #{"a" := A, "b" := B, "c" := C} = Members} = group(["a", "b", "c"]),
    [begin ok = does(X, put, ["key", N]), {ok, N} = does(Y, get, ["key"]) end || N <- lists:seq(1, 100), X <- [A, B, C], Y <- [A, B, C], X =/= Y],
    %% At the same time, in all of them: none is lost.
    Self = self(),
    Pids = [spawn_monitor(fun() -> Self ! {self(), [ok || {ok, _} <- asked(M.conn, {?MODULE, add, ["sum", 100]})]} end) || M <- [A, B, C]],
    Done = lists:sum([receive {P, Oks} -> length(Oks); {'DOWN', R, process, _, Why} when Why =/= normal -> error(Why) end || {P, R} <- Pids]),
    300 = Done,
    {ok, 300} = does(B, get, ["sum"]),
    Statuses = [status(M) || M <- [A, B, C]],
    [#{redundancy := 1, state := voter, entries := 2, kind := static} = St || St <- Statuses],
    [One] = lists:usort([St.group || St <- Statuses]),
    true = is_binary(One),
    #{replicated := true, shared := true} = does(A, capable, []),
    ended(Net, Members).

-spec killed() -> ok.
killed() ->
    {Net, Members} = group(["a", "b", "c"]),
    First = leader(Members),
    #{First := Lead} = Members,
    [N1, N2] = maps:keys(maps:remove(First, Members)),
    #{N1 := M1, N2 := M2} = Members,
    ok = does(M1, fill, [1, 200]),
    ok = does(M1, delete, ["k1"]),
    killed(Lead),
    %% The first change waits for the election.
    ok = does(M2, put, ["later", 1]),
    {ok, 1} = does(M1, get, ["later"]),
    #{First := New} = Now = again(First, {Net, Members}),
    ok = until(fun() -> status(New).state =:= voter end),
    {error, not_found} = does(New, get, ["k1"]),
    All = does(M1, all, []),
    200 = length(All),
    All = does(New, all, []),
    %% It comes to be the same number of members, and not one more.
    ok = until(fun() -> map_size(status(New).members) =:= 3 end),
    ended(Net, Now).

-spec divided() -> ok.
divided() ->
    {Net, Members} = group(["a", "b", "c"]),
    First = leader(Members),
    #{First := Lead} = Members,
    [N1, N2] = maps:keys(maps:remove(First, Members)),
    #{N1 := M1, N2 := M2} = Members,
    ok = does(M1, put, ["x", 1]),
    cut([First], Net),
    ok = does(M1, put, ["x", 2]),
    {ok, 2} = does(M2, get, ["x"]),
    %% The leader of before, that still thinks that it leads or already not
    {error, unavailable} = does(Lead, get, ["x"]),
    {error, _} = does(Lead, put, ["x", 3]),
    false = asked(Lead.conn, {kylix_cluster, is_ready, []}),
    healed(),
    ok = until(fun() -> does(Lead, get, ["x"]) =:= {ok, 2} end),
    ok = does(Lead, put, ["x", 4]),
    {ok, 4} = does(M2, get, ["x"]),
    ended(Net, Members).

-spec stopped() -> ok.
stopped() ->
    {Net, Members} = group(["a", "b", "c"]),
    First = leader(Members),
    #{First := Lead} = Members,
    [N1, _] = maps:keys(maps:remove(First, Members)),
    #{N1 := M1} = Members,
    ok = does(M1, put, ["x", 1]),
    signal(~s"STOP", Lead),
    ok = does(M1, put, ["x", 2]),
    ok = does(M1, delete, ["y"]),
    signal(~s"CONT", Lead),
    %% The first thing that it does: it may not know, but not say 1.
    case does(Lead, get, ["x"]) of {ok, 2} -> ok; {error, unavailable} -> ok end,
    ok = until(fun() -> does(Lead, get, ["x"]) =:= {ok, 2} end),
    ended(Net, Members).

-spec majority_lost() -> ok.
majority_lost() ->
    {Net, #{"a" := A, "b" := B, "c" := C} = Members} = group(["a", "b", "c"]),
    ok = does(A, put, ["x", 1]),
    killed(B), killed(C),
    ok = until(fun() -> does(A, get, ["x"]) =:= {error, unavailable} end),
    {error, Why} = does(A, put, ["x", 2]),
    true = Why =:= unavailable orelse Why =:= timeout,
    %% The two come back, with nothing. They are a majority of the list, and A is there: no other group begins.
    #{"b" := B1, "c" := C1} = Now = again("c", {Net, again("b", {Net, Members})}),
    timer:sleep(6000),
    [{error, unavailable} = does(M, get, ["x"]) || M <- [A, B1, C1]],
    seeking = status(B1).state,
    %% Who takes care of it starts the last one again, and knows that everything is lost.
    killed(A),
    #{"a" := A1} = Last = again("a", {Net, Now}),
    ok = until(fun() -> does(A1, get, ["x"]) =:= {error, not_found} end),
    ended(Net, Last).

-spec rolling() -> ok.
rolling() ->
    {Net, Members} = group(["a", "b", "c"]),
    ok = does(maps:get("a", Members), fill, [1, 100]),
    Last = lists:foldl(fun(Name, Acc) ->
        left(maps:get(Name, Acc)),
        #{Name := M} = New = again(Name, {Net, Acc}),
        ok = until(fun() -> St = status(M), St.state =:= voter andalso map_size(St.members) =:= 3 end),
        New
    end, Members, ["a", "b", "c"]),
    [100 = length(does(M, all, [])) || M <- maps:values(Last)],
    ended(Net, Last).

%% None of them waits for the others until the time ends.
-spec all_leave() -> ok.
all_leave() ->
    {Net, Members} = group(["a", "b", "c"]),
    At = erlang:monotonic_time(millisecond),
    [signal(~s"TERM", M) || M <- maps:values(Members)],
    [exited(P) || #{port := P} <- maps:values(Members)],
    true = erlang:monotonic_time(millisecond) - At < 4000,
    ended(Net, Members).

-spec expired() -> ok.
expired() ->
    {Net, Members} = group(["a", "b", "c"]),
    First = leader(Members),
    #{First := Lead} = Members,
    [N1, N2] = maps:keys(maps:remove(First, Members)),
    #{N1 := M1, N2 := M2} = Members,
    ok = does(M1, put, ["short", 1, #{ttl => 2}]),
    ok = does(M1, put, ["long", 1, #{ttl => 600}]),
    {ok, 1} = does(M2, get, ["short"]),
    killed(Lead),
    ok = until(fun() -> does(M2, get, ["short"]) =:= {error, not_found} end),
    {ok, 1} = does(M1, get, ["long"]),
    {error, not_found} = does(M1, get, ["short"]),
    %% It leaves the memory of both.
    ok = until(fun() -> [1, 1] =:= [status(M).entries || M <- [M1, M2]] end),
    ended(Net, Members).

-spec strangers() -> ok.
strangers() ->
    {Net, #{"a" := A, "b" := B, "c" := C} = Members} = group(["a", "b", "c"]),
    ok = does(A, put, ["x", 1]),
    killed(C),
    Env = environment("c", Net),
    [begin
        M = started_with("c", lists:keystore(Key, 1, Env, {Key, Value})),
        ok = does(M, open, []),
        timer:sleep(2500),
        #{state := seeking, entries := 0, group := none} = status(M),
        {error, unavailable} = does(M, get, ["x"]),
        killed(M)
    end || {Key, Value} <- [{~s"KYLIX_CLUSTER_SECRET", ~s"another-secret-another-secret-another"}, {~s"KYLIX_CLUSTER_NAME", ~s"others"}]],
    %% It has the secret, and an address that is not the one of the list.
    Elsewhere = ~s"a=a-test:7946,b=b-test:7946,c=127.0.0.1:" ++ integer_to_list(maps:get("c", Net.ports)),
    M1 = started_with("c", lists:keystore(~s"KYLIX_CLUSTER_MEMBERS", 1, Env, {~s"KYLIX_CLUSTER_MEMBERS", Elsewhere})),
    ok = does(M1, open, []),
    timer:sleep(2500),
    #{state := joining, entries := 0} = status(M1),
    {error, unavailable} = does(M1, get, ["x"]),
    killed(M1),
    {ok, 1} = does(B, get, ["x"]),
    ended(Net, Members).

-spec new_secret() -> ok.
new_secret() ->
    Net = net(["a", "b", "c"]),
    File = filename:join(Net.dir, ~s"secret"),
    ok = file:write_file(File, ?SECRET),
    Env = fun(N) -> [{~s"KYLIX_CLUSTER_SECRET_FILE", File} | lists:keydelete(~s"KYLIX_CLUSTER_SECRET", 1, environment(N, Net))] end,
    Members = #{N => started_with(N, Env(N)) || N <- Net.names},
    [ok = does(M, open, []) || M <- maps:values(Members)],
    #{"a" := A, "b" := B} = Members,
    ok = until(fun() -> does(A, put, ["x", 1]) =:= ok end),
    New = "new-secret-new-secret-new-secret-new",
    %% First everybody takes both, and then only the new one.
    ok = file:write_file(File, [?SECRET, "\n", New, "\n"]), timer:sleep(11000),
    ok = until(fun() -> does(A, put, ["x", 2]) =:= ok end),
    ok = file:write_file(File, [New, "\n", ?SECRET, "\n"]), timer:sleep(11000),
    ok = until(fun() -> does(A, put, ["x", 3]) =:= ok end),
    ok = file:write_file(File, [New, "\n"]), timer:sleep(11000),
    ok = until(fun() -> does(A, put, ["x", 4]) =:= ok end),
    {ok, 4} = does(B, get, ["x"]),
    ended(Net, Members).

%% What a pod does with the sessions. The service stays open in the program.
-spec session(atom(), binary() | none) -> dynamic().
session(What, Token) ->
    S = case persistent_term:get({?MODULE, sessions}, none) of
        none ->
            {ok, Opened} = kylix_session:open(#{provider => "distributed"}, #{idle_timeout => 600, absolute_timeout => 3600, namespace => "tests"}),
            ok = persistent_term:put({?MODULE, sessions}, Opened),
            Opened;
        There -> There
    end,
    case What of
        create -> kylix_session:create(S, #{id => "u1", issuer => "tests"}, #{});
        find -> case kylix_session:find(S, Token) of {ok, #{session := #session{id = Id}}} -> {ok, Id}; Other -> Other end;
        rotate -> kylix_session:rotate(S, Token);
        drop -> kylix_session:drop(S, Token)
    end.

-spec sessions() -> ok.
sessions() ->
    {Net, #{"a" := A, "b" := B, "c" := C} = Members} = group(["a", "b", "c"]),
    {ok, #{token := Token, session := #session{id = Id}}} = does(A, session, [create, none]),
    {ok, Id} = does(B, session, [find, Token]),
    {ok, New} = does(B, session, [rotate, Token]),
    {error, not_found} = does(C, session, [find, Token]),
    {ok, Id} = does(C, session, [find, New]),
    {ok, _} = does(C, session, [drop, New]),
    [{error, not_found} = does(M, session, [find, New]) || M <- [A, B, C]],
    %% Ended in the others while this one hears nobody: it does not say that it is good.
    {ok, #{token := Last}} = does(A, session, [create, none]),
    {ok, _} = does(B, session, [find, Last]),
    cut(["b"], Net),
    {ok, _} = does(C, session, [drop, Last]),
    {error, unavailable} = does(B, session, [find, Last]),
    healed(),
    ok = until(fun() -> does(B, session, [find, Last]) =:= {error, not_found} end),
    ended(Net, Members).

%% Puts what this process gets in a list, for this many of them.
-spec watched(non_neg_integer()) -> list().
watched(N) ->
    {ok, W} = kylix_kv:watch(items),
    Got = [receive M -> kylix_kv:change_of(items, M) after 20000 -> nothing end || _ <- lists:seq(1, N)],
    ok = kylix_kv:unwatch(items, W),
    Got.

-spec watching() -> ok.
watching() ->
    {Net, #{"a" := A, "b" := B} = Members} = group(["a", "b", "c"]),
    Self = self(),
    _ = spawn(fun() -> Self ! {watched, does(B, watched, [2])} end),
    timer:sleep(500),
    ok = does(A, put, ["w", 7]),
    ok = does(A, delete, ["w"]),
    receive {watched, Got} -> [{put, "w", 7}, {delete, "w"}] = Got after 20000 -> error(nothing) end,
    ended(Net, Members).

%% More than what the log keeps: the one that comes gets a copy.
-spec large() -> ok.
large() ->
    {Net, #{"a" := A, "b" := B, "c" := C} = Members} = group(["a", "b", "c"]),
    killed(C),
    ok = does(A, fill, [1, 20000]),
    Self = self(),
    _ = spawn(fun() -> Self ! {filled, does(B, fill, [20001, 30000])} end),
    At = erlang:monotonic_time(millisecond),
    #{"c" := New} = Now = again("c", {Net, Members}),
    ok = until(fun() -> status(New).state =:= voter end),
    io:format("     in the group after ~b ms, with ~b entries~n", [erlang:monotonic_time(millisecond) - At, status(New).entries]),
    receive {filled, ok} -> ok after 60000 -> error(not_filled) end,
    {ok, 30000} = does(New, get, ["k30000"]),
    {ok, 1} = does(New, get, ["k1"]),
    [30000 = status(M).entries || M <- [A, B, New]],
    ended(Net, Now).

%% ------------------------------------------------------------------
%% Many changes, with everything going wrong
%% ------------------------------------------------------------------

%% The writers are in this program, each one with a member. A read in any member sees what was answered before it began, and never goes back.
-spec storm(pos_integer()) -> ok.
storm(Ms) ->
    Names = ["a", "b", "c", "d", "e"],
    {Net, Members} = group(Names),
    Table = ets:new(storm, [public]),
    ets:insert(Table, [{{sure, N}, 0} || N <- Names] ++ [{{tried, N}, 0} || N <- Names] ++ [{{member, N}, M} || N := M <- Members] ++ [{reads, 0}, {writes, 0}, {errors, 0}]),
    Until = erlang:monotonic_time(millisecond) + Ms,
    Workers = [spawn_monitor(fun() -> storm_writes(N, Table, Until) end) || N <- Names] ++ [spawn_monitor(fun() -> storm_reads(N, Table, Until) end) || N <- Names, _ <- [1, 2]],
    {_, Last} = nemesis(Net, Members, Table, Until, 1),
    [receive {'DOWN', R, process, _, Why} -> Why =:= normal orelse error(Why) end || {_, R} <- Workers],
    healed(),
    ok = until(fun() -> lists:all(fun(M) -> asked(M.conn, {kylix_cluster, is_ready, []}) end, maps:values(Last)) end),
    %% In the end all of them have the same, and nothing that was answered is lost.
    [All] = lists:usort([does(M, all, []) || M <- maps:values(Last)]),
    [begin
        V = proplists:get_value(N, All, 0),
        [{_, Sure}] = ets:lookup(Table, {sure, N}), [{_, Tried}] = ets:lookup(Table, {tried, N}),
        V >= Sure andalso V =< Tried orelse error({lost, N, V, Sure, Tried})
    end || N <- Names],
    [{_, Reads}] = ets:lookup(Table, reads), [{_, Writes}] = ets:lookup(Table, writes), [{_, Errors}] = ets:lookup(Table, errors),
    io:format("     ~b changes, ~b reads, ~b without an answer~n", [Writes, Reads, Errors]),
    true = Reads > 500 andalso Writes > 200,
    ended(Net, Last).

-spec storm_ask(name(), ets:table(), atom(), list()) -> dynamic().
storm_ask(Name, Table, F, As) ->
    [{_, M}] = ets:lookup(Table, {member, Name}),
    does(M, F, As).

-spec storm_writes(name(), ets:table(), integer()) -> ok.
storm_writes(Name, Table, Until) ->
    case erlang:monotonic_time(millisecond) >= Until of
        true -> ok;
        false ->
            N = ets:update_counter(Table, {tried, Name}, 1),
            case storm_ask(Name, Table, put, [Name, N]) of
                ok -> ets:insert(Table, {{sure, Name}, N}), ets:update_counter(Table, writes, 1);
                _ -> ets:update_counter(Table, errors, 1), timer:sleep(50)
            end,
            storm_writes(Name, Table, Until)
    end.

-spec storm_reads(name(), ets:table(), integer()) -> ok.
storm_reads(Name, Table, Until) ->
    case erlang:monotonic_time(millisecond) >= Until of
        true -> ok;
        false ->
            Key = lists:nth(rand:uniform(5), ["a", "b", "c", "d", "e"]),
            [{_, Sure}] = ets:lookup(Table, {sure, Key}),
            case storm_ask(Name, Table, get, [Key]) of
                {ok, V} ->
                    [{_, Tried}] = ets:lookup(Table, {tried, Key}),
                    V >= Sure andalso V =< Tried orelse error({old_value, Name, Key, V, Sure, Tried}),
                    ets:update_counter(Table, reads, 1);
                {error, not_found} -> Sure =:= 0 orelse error({lost, Key, Sure, Name, storm_ask(Name, Table, seen, [])});
                _ -> timer:sleep(20)
            end,
            storm_reads(Name, Table, Until)
    end.

-spec said_too(string(), list()) -> ok.
said_too(Format, As) -> os:getenv(~s"VERBOSE") =:= false orelse io:format(Format, As), ok.

-spec nemesis(net(), members(), ets:table(), integer(), pos_integer()) -> {net(), members()}.
nemesis(Net, Members, Table, Until, Turn) ->
    timer:sleep(1500),
    case erlang:monotonic_time(millisecond) >= Until of
        true -> {Net, Members};
        false ->
            Name = lists:nth(rand:uniform(5), Net.names),
            #{Name := M} = Members,
            said_too("  ~p: ~ts of ~ts~n", [os:system_time(millisecond) rem 100000, element(Turn rem 3 + 1, {"stop", "cut", "kill"}), Name]),
            Now = case Turn rem 3 of
                0 -> signal(~s"STOP", M), timer:sleep(4000), signal(~s"CONT", M), Members;
                1 -> cut([Name, lists:nth(rand:uniform(5), Net.names)], Net), timer:sleep(4000), healed(), Members;
                2 ->
                    killed(M),
                    New = started(Name, Net),
                    ok = does(New, open, []),
                    ok = until(fun() -> status(New).state =/= seeking end),
                    ets:insert(Table, {{member, Name}, New}),
                    Members#{Name := New}
            end,
            nemesis(Net, Now, Table, Until, Turn + 1)
    end.

%% ------------------------------------------------------------------
%% How long it takes
%% ------------------------------------------------------------------

%% From each member, one at a time and with many at the same time.
-spec bench() -> ok.
bench() ->
    {Net, Members} = group(["a", "b", "c"]),
    First = leader(Members),
    [N1 | _] = maps:keys(maps:remove(First, Members)),
    [begin
        #{Name := M} = Members,
        #{counters := Before} = status(M),
        Mem = asked(M.conn, {erlang, memory, [total]}),
        {Per, P50, P95, P99} = does(M, measured, [What, Pids, Times]),
        #{counters := After} = status(M),
        Sent = maps:get(sent_bytes, After) - maps:get(sent_bytes, Before),
        io:format("  ~ts ~-5ts ~3b at a time: ~7b/s, p50 ~.2f ms, p95 ~.2f ms, p99 ~.2f ms, ~b bytes sent for each, memory ~b KB~n",
            [Name =:= First ? "leader  " : "follower", What, Pids, Per, P50, P95, P99, Sent div (Pids * Times), Mem div 1024])
    end || Name <- [First, N1], What <- [put, get], {Pids, Times} <- [{1, 300}, {50, 100}]],
    ended(Net, Members).

-spec measured(put | get, pos_integer(), pos_integer()) -> {integer(), float(), float(), float()}.
measured(What, Pids, Times) ->
    Self = self(),
    Start = erlang:monotonic_time(microsecond),
    Workers = [spawn_monitor(fun() -> Self ! {times, [timed(What, ~f"b{{P}}-{{N rem 100}}", N) || N <- lists:seq(1, Times)]} end) || P <- lists:seq(1, Pids)],
    All = lists:sort(lists:append([receive {times, L} -> L end || _ <- Workers])),
    Took = erlang:monotonic_time(microsecond) - Start,
    At = fun(Part) -> lists:nth(max(1, trunc(length(All) * Part)), All) / 1000 end,
    {length(All) * 1000000 div Took, At(0.5), At(0.95), At(0.99)}.

-spec timed(put | get, string(), integer()) -> integer().
timed(What, Key, N) ->
    Start = erlang:monotonic_time(microsecond),
    case What of put -> ok = kylix_kv:put(items, Key, N); get -> {ok, _} = kylix_kv:get(items, Key) end,
    erlang:monotonic_time(microsecond) - Start.
