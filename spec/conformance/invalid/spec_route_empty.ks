-module(spec_route_empty).
-route({"/", [], run}).
-export([run/1]).
-spec run(integer()) -> integer().
run(R) -> R.
