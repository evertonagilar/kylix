-module(spec_session_needed).
-export([run/0]).
-type kept :: #{theme := string}.
-session(kept).
-spec run() -> integer().
run() -> 1.
