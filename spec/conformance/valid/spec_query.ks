-module(spec_query).
-export([run/0]).
-spec run() -> [integer()].
run() -> [from X in [1, 2, 3] where X > 1 select X * 2].
