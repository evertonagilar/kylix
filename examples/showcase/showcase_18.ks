-module(showcase_18).
-export([main/1]).

-type port_number() :: u16() where Value > 0.

parse_port(Text) safecall ->
    Text as port_number().

main(_) ->
    Inputs = ["443", "0", "not-a-port"],
    Inputs.foreach(T ->
        io:format("~ts => ~p~n", [T, parse_port(T)])).
