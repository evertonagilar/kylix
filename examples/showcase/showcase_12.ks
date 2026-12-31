-module(showcase_12).
-export([main/1]).

-grammar(rate_limit, {
    rule <- "limit " N:num "/min" => N ;
    num  <- N:<[0-9]+> => binary_to_integer(N) ;
}).

-type per_minute :: integer where Value in 1..10000.

-spec main([charlist()]) -> ok.
main(_) ->
    {ok, Count} = parse(rate_limit, "limit 120/min"),
    true = Count is per_minute(),
    false = match(rate_limit, "limit many/min"),
    {ok, Zero} = parse(rate_limit, "limit 0/min"),
    false = Zero is per_minute(),
    io:format("limit: ~w/min~n", [Count]).
