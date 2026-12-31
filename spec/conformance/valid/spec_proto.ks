-module(spec_proto).
-export([write/1, run/0]).
-proto(header, {version = 1 :: u8(), id :: u32()}).
-spec write(non_neg_integer()) -> binary().
write(Id) -> <<#header{id = Id}/proto>>.
-spec run() -> binary().
run() -> write(42).
