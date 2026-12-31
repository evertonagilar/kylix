-module(spec_session_guard).
-export([run/0]).
-type kept :: #{theme => string}.
-session(kept).
-spec run() -> integer().
run() -> if session.id === "a" -> 1; true -> 2 end.
