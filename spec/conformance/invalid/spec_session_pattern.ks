-module(spec_session_pattern).
-export([run/0]).
-type kept :: #{theme => string}.
-session(kept).
-spec run() -> integer().
run() -> case self() of session -> 1; _ -> 2 end.
