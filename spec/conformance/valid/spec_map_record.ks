-module(spec_map_record).
-export([run/0]).
-record point { x: integer = 1, y: integer = 2 }.
-spec bump(#point{}) -> integer().
bump(P) ->
    P2 = P{x = 2},
    P2.x + P2.y.
-spec dyn(atom(), atom(), integer()) -> integer().
dyn(M, F, X) -> M:F(X).
-spec run() -> {integer(), integer(), #{a := integer(), c := integer()}}.
run() ->
    M = #{a => 1, b => 2},
    M2 = #{M[~b], c => 3},
    {bump(#point{}), dyn(erlang, abs, -10), M2}.
