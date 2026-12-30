-module(showcase_17).
-export([main/1]).

main(_) ->
    Windows = [#{ok => 9990, total => 10000},
               #{ok => 9985, total => 10000}],
    Total = Windows.map(W -> W.total).sum(),
    Good = Windows.map(W -> W.ok).sum(),
    Allowed = Total div 1000,
    Used = Total - Good,
    io:format("SLO: 99.9%~nUsed: ~p~nLeft: ~p~n",
              [Used, Allowed - Used]).
