-module(spec_session_twice).
-export([run/0]).
-type kept :: #{theme => string}.
-session(kept).
-session(kept).
-spec run() -> integer().
run() -> 1.
