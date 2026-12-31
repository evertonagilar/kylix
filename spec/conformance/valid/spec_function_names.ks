-module(spec_function_names).
-export([run/0, any/0, term/0, map/1, tuple/0]).

%% The name of a function in its -spec is not the type of the same name.
-spec run() -> {integer(), atom(), #{a := integer()}, {integer()}}.
run() -> {any(), term(), map(7), tuple()}.

-spec any() -> integer().
any() -> 1.

-spec term() -> atom().
term() -> ok.

-spec map(integer()) -> #{a := integer()}.
map(N) -> #{a => N}.

-spec tuple() -> {integer()}.
tuple() -> {2}.
