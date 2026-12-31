-module(spec_kv_pattern).
-export([run/0]).
-kv(products, string, integer).
-spec run() -> integer().
run() -> case self() of products -> 1; _ -> 2 end.
