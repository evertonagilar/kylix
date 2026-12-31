-module(spec_charlist).
-export([run/0]).
-spec run() -> integer().
run() -> list_to_integer("42").
