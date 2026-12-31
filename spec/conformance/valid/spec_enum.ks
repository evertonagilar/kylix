-module(spec_enum).
-export([run/0]).
-enum principal_kind { user, service, agent, service_account }.
-type principal :: #{kind := principal_kind}.
-spec kind(principal()) -> principal_kind().
kind(P) -> P.kind.
-spec run() -> principal_kind().
run() -> kind(#{kind => user}).
