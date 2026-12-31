-module(spec_properties).
-export([run/0]).
-type contact :: #{name := string { setter(_, V) -> V.trim() }}.
-spec run() -> string().
run() ->
    C = #{name => "  Ana  "} as contact(),
    C.name.
