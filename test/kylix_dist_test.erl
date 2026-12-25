%% Distribution between two nodes: `make test-dist` starts the other one and gives its name.
-module(kylix_dist_test).
-export([run/1, echo/0, die/1]).

echo() -> receive {P, R, M} -> P ! {R, M, self(), node(P)}, echo(); stop -> ok end.
die(R) -> receive go -> exit(R) end.

check(Name, Expected, F) ->
    case try F() catch C:E:St -> {C, E, St} end of
        Expected -> io:format("  [PASS] ~s~n", [Name]);
        Other -> io:format("  [FAIL] ~s: ~0p~n", [Name, Other]), put(failed, true)
    end.

down(Ref) -> receive {'DOWN', Ref, process, _, X} -> X after 3000 -> timeout end.
exited(Pid) -> receive {'EXIT', Pid, X} -> X after 3000 -> timeout end.

run(B) ->
    pong = net_adm:ping(B),
    check(nodes, {[B], []}, fun() -> {nodes(), nodes(hidden)} end),
    check(rpc, B, fun() -> rpc:call(B, erlang, node, []) end),
    check(erpc, [1,2,3], fun() -> erpc:call(B, lists, seq, [1,3]) end),
    P = spawn(B, ?MODULE, echo, []),
    check(spawn, B, fun() -> node(P) end),
    M = {make_ref(), self(), fun lists:map/2, #{a => 1.5}, <<1:3>>, 1 bsl 90, [1|2]},
    check(echo, {ok, node()}, fun() -> R = make_ref(), P ! {self(), R, M}, receive {R, M, P, N} -> {ok, N} after 3000 -> timeout end end),
    check(monitor, bye, fun() -> {Q, R} = spawn_opt(B, ?MODULE, die, [bye], [monitor]), Q ! go, down(R) end),
    check(monitor_normal, normal, fun() -> R = monitor(process, P), P ! stop, down(R) end),
    check(monitor_noproc, noproc, fun() -> down(monitor(process, {nobody, B})) end),
    process_flag(trap_exit, true),
    %% A pid that an earlier start of this node left in a file: that process ended, no matter who has its number now.
    check(earlier_start, {noproc, noproc, false, hello, true, alive}, fun() ->
        Q = spawn(?MODULE, echo, []), T = term_to_binary(Q), Size = byte_size(T) - 4, <<Same:Size/binary, C:32>> = T,
        Old = binary_to_term(<<Same/binary, (C bxor 8):32>>), link(Old),
        {down(monitor(process, Old)), exited(Old), is_process_alive(Old), Old ! hello, exit(Old, kill), case is_process_alive(Q) of true -> alive; _ -> dead end} end),
    check(link, linked, fun() -> Q = spawn_link(B, ?MODULE, die, [linked]), Q ! go, exited(Q) end),
    check(exit_signal, killed_by_me, fun() -> Q = spawn_link(B, ?MODULE, echo, []), exit(Q, killed_by_me), exited(Q) end),
    check(global, {ok, yes, self()}, fun() -> {global:sync(), global:register_name(x, self()), rpc:call(B, global, whereis_name, [x])} end),
    check(big, 6000000, fun() -> X = binary:copy(<<"abc">>, 1000000), byte_size(rpc:call(B, erlang, iolist_to_binary, [[X, X]])) end),
    check(pid_order, true, fun() ->
        L = [self(), spawn(B, ?MODULE, echo, []), make_ref(), rpc:call(B, erlang, make_ref, []), whereis(init), rpc:call(B, erlang, whereis, [init])],
        lists:sort(L) =:= rpc:call(B, lists, sort, [L]) end),
    check(pid_text, {true, true}, fun() -> Q = spawn(B, ?MODULE, echo, []), {list_to_pid(pid_to_list(Q)) =:= Q, binary_to_term(term_to_binary(Q)) =:= Q} end),
    check(disconnect, {true, [], pong, true}, fun() ->
        K = whereis(net_kernel), D = erlang:disconnect_node(B), N = nodes(), {D, N, net_adm:ping(B), K =:= whereis(net_kernel)} end),
    L = spawn_link(B, ?MODULE, echo, []), R = monitor(process, {rex, B}), monitor_node(B, true),
    rpc:cast(B, erlang, halt, []),
    check(node_down, {noconnection, noconnection, ok}, fun() -> {exited(L), down(R), receive {nodedown, B} -> ok after 3000 -> timeout end} end),
    check(after_down, {[], pang, {badrpc, nodedown}}, fun() -> {nodes(), net_adm:ping(B), rpc:call(B, erlang, node, [])} end),
    %% A node whose distribution is started and stopped by the program has no name afterwards, and may take another one.
    check(restart, "one@127.0.0.1 nonode@nohost two@127.0.0.1", fun() ->
        os:cmd(code:root_dir() ++ "/bin/erl -noinput -eval 'S = fun(N) -> {ok, _} = net_kernel:start([N, longnames]), node() end, "
               "A = S(list_to_atom(\"one@127.0.0.1\")), ok = net_kernel:stop(), B = node(), "
               "io:format(\"~s ~s ~s\", [A, B, S(list_to_atom(\"two@127.0.0.1\"))]), halt().'") end),
    halt(case get(failed) of true -> 1; _ -> io:format("=== Distribution: PASSED ===~n"), 0 end).
