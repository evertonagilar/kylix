-module(showcase_05).
-export([main/1]).

-proto(packet, {
    version = 1 :: u8(),
    id          :: u32(),
    flags   = 0 :: u8()
}).

main(_) ->
    Bytes = <<#packet{id = 1000, flags = 2}/proto>>,
    io:format("~p~n", [Bytes]).
