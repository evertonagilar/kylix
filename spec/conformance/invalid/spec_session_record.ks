-module(spec_session_record).
-export([run/0]).
-record(session, {n = 1 :: integer()}).
-spec run() -> binary().
run() -> session.id.
