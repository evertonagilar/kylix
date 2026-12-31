-module(spec_session_none).
-export([run/0]).
-spec run() -> ok | {error, kylix_session:session_error()}.
run() -> kylix_session:update(#{theme => "a"}).
