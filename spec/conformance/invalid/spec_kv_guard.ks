-module(spec_kv_guard).
-export([run/0]).
-kv(products, string, integer).
-spec run() -> integer().
run() -> if products === 1 -> 1; true -> 2 end.
