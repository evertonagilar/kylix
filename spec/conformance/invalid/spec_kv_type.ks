-module(spec_kv_type).
-export([run/0]).
-kv(products, string, [integer]).
-spec run() -> integer().
run() -> 1.
