-module(showcase_01).
-export([main/1]).

main(_) ->
    io:format("~p~n", [run()]).

run() ->
    Pods = [#{name => "p1", node => "n1"},
            #{name => "p2", node => "n2"},
            #{name => "p3", node => "n9"}],
    Nodes = [#{name => "n1", cpu => 4},
             #{name => "n2", cpu => 8}],
    [from P in Pods
     left join N in Nodes
         on P.node == N.name
     select {P.name, N?.cpu ?? 0}].
