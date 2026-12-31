-module(spec_enum_bad_value).
-export([run/0]).
-enum principal_kind { user, service, agent, service_account }.
-spec accept(principal_kind()) -> principal_kind().
accept(K) -> K.
-spec run() -> principal_kind().
run() -> accept(guest).
