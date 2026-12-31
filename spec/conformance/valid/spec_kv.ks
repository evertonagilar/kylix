-module(spec_kv).
-export([run/0]).
-type product :: #{name := string, stock := non_neg_integer}.
-kv(products, string, product).
-kv(hits, integer, integer()).
-spec run() -> {{ok, integer()}, [string()], atom(), atom(), #{atom() => integer()}}.
run() ->
    Closed = try kylix_kv:get(products, "a"), opened catch error:{no_store, {spec_kv, 'products'}} -> no_store end,
    ok = kylix_kv:open(spec_kv, [{spec_kv, 'products'}, {spec_kv, 'hits'}], none),
    ok = kylix_kv:put(products, "a", #{name => "a", stock => 0}),
    ok = kylix_kv:put(products, "b", #{name => "b", stock => 1}),
    {ok, 1} = kylix_kv:increment(hits, 7),
    Hits = kylix_kv:increment(hits, 7, 2),
    Missing = [from P in products where P.stock === 0 select P.name],
    ok = kylix_kv:close(spec_kv),
    {Hits, Missing, Closed, 'products', #{products => 1}}.
