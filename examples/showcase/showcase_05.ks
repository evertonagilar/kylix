-module(showcase_05).
-export([main/1]).

-proto(packet, {
    version = 1 :: u8(),
    id          :: u32(),
    flags   = 0 :: u8()
}).

-spec encode(u32(), u8()) -> binary().
encode(Id, Flags) -> <<#packet{id = Id, flags = Flags}/proto>>.

-spec decode(binary()) -> {non_neg_integer(), non_neg_integer()}.
decode(<<#packet{id = Id, flags = Flags}/proto>>) -> {Id, Flags}.

-spec main([charlist()]) -> ok.
main(_) ->
    Bytes = encode(1000, 2),
    <<1, 0, 0, 3, 232, 2>> = Bytes,
    {1000, 2} = decode(Bytes),
    io:format("~p -> ~p~n", [Bytes, decode(Bytes)]).
