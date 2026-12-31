-module(spec_precedence).
-export([run/0]).
-spec choose(boolean(), boolean()) -> integer().
choose(A, B) -> A ? 5 : B ? 6 : 7.
-spec run() -> {integer(), [integer()], integer(), integer(), integer()}.
run() -> {1 + 2 * 3, 2..4, undefined ?? 2 + 10, choose(true, false), choose(false, true)}.
