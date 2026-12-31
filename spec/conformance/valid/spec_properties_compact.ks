-module(spec_properties_compact).
-export([run/0]).
-type contact :: #{
    name := string {setter(_, V) -> V.trim()},
    tag => string {getter(V) -> ~f"@{{V}}"}
}.
-spec run() -> {string(), string()}.
run() ->
    C = #{name => "  Ana  ", tag => "ana"} as contact(),
    {C.name, C.tag}.
