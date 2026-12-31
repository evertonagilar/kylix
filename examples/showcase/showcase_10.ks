-module(showcase_10).
-export([main/1]).

-type scale :: #{
    min := non_neg_integer,
    max := pos_integer,
    replicas := non_neg_integer
} where Value.min =< Value.max
    andalso Value.replicas in Value.min..Value.max.

-spec valid(#{min := non_neg_integer(), max := pos_integer(), replicas := non_neg_integer()}) -> boolean().
valid(C) -> C is scale().

-spec main([charlist()]) -> ok.
main(_) ->
    Cases = [#{min => 2, max => 8, replicas => 4},
             #{min => 2, max => 8, replicas => 10},
             #{min => 5, max => 2, replicas => 3}],
    Result = Cases.map(C -> valid(C)),
    [true, false, false] = Result,
    io:format("~p~n", [Result]).
