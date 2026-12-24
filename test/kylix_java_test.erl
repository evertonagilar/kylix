%% Messages with a node of JInterface: `make test-java` starts it.
-module(kylix_java_test).
-export([run/0]).

run() ->
    Java = 'java@127.0.0.1',
    pong = net_adm:ping(Java),
    [Java] = nodes(hidden),
    Term = {make_ref(), self(), 1.5, <<"x">>, [a|b], 1 bsl 70, "abc", #{k => [1000]}},
    {echo, Java} ! {self(), Term},
    receive {Pid, Term} when node(Pid) =:= Java -> ok after 3000 -> error(timeout) end,
    pong = net_adm:ping(Java),
    io:format("=== JInterface: PASSED ===~n"),
    halt().
