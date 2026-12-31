-module(spec_enum_bad_return).
-export([run/0]).
-enum principal_kind { user, service, agent, service_account }.
-spec run() -> principal_kind().
run() -> unknown_actor.
