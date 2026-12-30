-module(showcase_02).
-export([main/1]).

main(_) ->
    io:format("~p~n", [run()]).

run() ->
    Containers = [#{node => "n1", cpu => 2},
                  #{node => "n1", cpu => 5},
                  #{node => "n2", cpu => 10},
                  #{node => "n3", cpu => 1}],
    [from C in Containers
     group by C.node into G
     having G.sum(X -> X.cpu) >= 7
     order by G.sum(X -> X.cpu) desc
     select #{node => G.key(),
              cpu => G.sum(X -> X.cpu),
              cnt => G.count()}].
