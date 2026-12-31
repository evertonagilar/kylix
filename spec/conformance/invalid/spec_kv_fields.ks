-module(spec_kv_fields).
-export([run/0]).
-kv(products, string, integer).
-spec run() -> integer().
run() -> products.name.
