-module(spec_session_unknown).
-export([run/0]).
-type kept :: #{theme => string}.
-session(kept).
-spec run() -> binary().
run() -> session.token.
