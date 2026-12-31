-module(spec_route_inline).
-export([run/1]).
-spec run(integer()) -> integer().
run(R) get "/" -> R.
