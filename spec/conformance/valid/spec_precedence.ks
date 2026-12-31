-module(spec_precedence).
-export([run/0]).
-spec run() -> {integer(), [integer()], integer(), integer()}.
run() -> {1 + 2 * 3, 2..4, undefined ?? 2 + 10, true ? 5 : 6}.
