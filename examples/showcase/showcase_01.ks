-module(showcase_01).
-export([main/1]).

-type pod :: #{name := string, node := string}.
-type node_capacity :: #{name := string, cpu := non_neg_integer}.
-type placement :: #{pod := string, node := string, cpu := non_neg_integer}.

-spec placements([pod()], [node_capacity()]) -> [placement()].
placements(Pods, Nodes) ->
    [from P in Pods
     left join N in Nodes on P.node === N.name
     order by P.name
     select #{pod => P.name, node => P.node, cpu => N?.cpu ?? 0}].

-spec main([charlist()]) -> ok.
main(_) ->
    Pods = [#{name => "api", node => "n1"},
            #{name => "web", node => "n2"},
            #{name => "worker", node => "n9"}],
    Nodes = [#{name => "n1", cpu => 4}, #{name => "n2", cpu => 8}],
    Result = placements(Pods, Nodes),
    [#{pod := "api", cpu := 4}, #{pod := "web", cpu := 8},
     #{pod := "worker", cpu := 0}] = Result,
    io:format("~p~n", [Result]).
