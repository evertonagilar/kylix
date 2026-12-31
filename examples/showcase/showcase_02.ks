-module(showcase_02).
-export([main/1]).

-type container :: #{node := string, cpu := non_neg_integer}.
-type usage :: #{node := string, cpu := non_neg_integer, cnt := pos_integer}.

-spec overloaded([container()], non_neg_integer()) -> [usage()].
overloaded(Containers, Threshold) ->
    [from C in Containers
     group by C.node into G
     having G.sum(X -> X.cpu) >= Threshold
     order by G.sum(X -> X.cpu) desc
     select #{node => G.key(), cpu => G.sum(X -> X.cpu), cnt => G.count()}].

-spec main([charlist()]) -> ok.
main(_) ->
    Containers = [#{node => "n1", cpu => 2}, #{node => "n1", cpu => 5},
                  #{node => "n2", cpu => 10}, #{node => "n3", cpu => 1}],
    Result = overloaded(Containers, 7),
    [#{node := "n2", cpu := 10, cnt := 1},
     #{node := "n1", cpu := 7, cnt := 2}] = Result,
    io:format("~p~n", [Result]).
