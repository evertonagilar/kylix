-module(showcase_12).
-export([main/1]).

grammar
    rule <- "limit " N:num "/min" => {limit, N} ;
    num  <- N:<[0-9]+> => binary_to_integer(N) ;
end.

main(_) ->
    io:format("~p~n", [parse("limit 120/min")]).
