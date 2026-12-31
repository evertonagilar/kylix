-module(spec_session_field).
-export([run/0]).
-type kept :: #{theme => string}.
-session(kept).
-spec run() -> string().
run() -> session.data.thme.
