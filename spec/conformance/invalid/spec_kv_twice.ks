-module(spec_kv_twice).
-export([run/0]).
-kv(products, string, integer).
-kv(products, string, integer).
-spec run() -> integer().
run() -> 1.
