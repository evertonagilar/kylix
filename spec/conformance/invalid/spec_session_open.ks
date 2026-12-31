-module(spec_session_open).
-export([run/0]).
-type kept :: #{atom() => string}.
-session(kept).
-spec run() -> integer().
run() -> 1.
