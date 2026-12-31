-module(spec_kv_any).
-export([run/0]).
-kv(products, string, any).
-spec run() -> integer().
run() -> 1.
