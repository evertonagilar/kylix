-module(spec_proto).
-export([write/1]).
-proto(header, {version = 1 :: u8(), id :: u32()}).
-spec write(non_neg_integer()) -> binary().
write(Id) -> <<#header{id = Id}/proto>>.
