-module(showcase_18).
-export([main/1]).

-type port_number :: integer where Value in 1..65535.

-spec parse_port(string()) -> {ok, port_number()} | {error, atom() | tuple()}.
parse_port(Text) safecall ->
    Text as port_number().

-spec main([charlist()]) -> ok.
main(_) ->
    {ok, 443} = parse_port("443"),
    {error, _} = parse_port("0"),
    {error, _} = parse_port("not-a-port"),
    Inputs = ["443", "0", "not-a-port"],
    Inputs.foreach(T -> io:format("~ts => ~p~n", [T, parse_port(T)])),
    ok.
