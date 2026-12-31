-module(showcase_17).
-export([main/1]).

-type window :: #{ok := non_neg_integer, total := pos_integer}
    where Value.ok =< Value.total.
-type budget :: #{allowed := non_neg_integer, used := non_neg_integer, left := integer}.

-spec budget([window()]) -> budget().
budget(Windows) ->
    Total = Windows.map(W -> W.total).sum(),
    Good = Windows.map(W -> W.ok).sum(),
    Allowed = Total div 1000,
    Used = Total - Good,
    #{allowed => Allowed, used => Used, left => Allowed - Used}.

-spec main([charlist()]) -> ok.
main(_) ->
    Result = budget([#{ok => 9990, total => 10000},
                     #{ok => 9985, total => 10000}]),
    #{allowed := 20, used := 25, left := -5} = Result,
    io:format("SLO: 99.9%~n~p~n", [Result]).
