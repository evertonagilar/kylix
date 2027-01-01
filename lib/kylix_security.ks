%% Core security contracts, typed principal, declarative policy evaluation,
%% provider registry/lifecycle, config validation, and audit redaction (#199).
%%
%% Authentication, authorization, and identity management are separate
%% contracts. No Kubernetes, OAuth2 HTTP transport, or user database logic
%% lives in this core module.
-module(kylix_security).

-export([
    subject/2, same_subject/2,
    parse_principal_kind/1, is_principal_kind/1,
    principal/1, principal_from_claims/2, validate_principal/1,
    is_verified_principal/1, strip_forged_principal/1,
    attach_principal/2, principal_of/1,
    validate_decision/1,
    authorize_policy/2,
    register_provider/3, unregister_provider/2, lookup_provider/2, list_providers/1,
    start_provider/3, stop_provider/1,
    authenticate/3, authenticate_with_timeout/4, identify_with_timeout/4,
    authorize/2, authorize_with_timeout/3,
    validate_config/1,
    audit_event/5, redact/1,
    format_error/1
]).

-export_type([
    principal_kind/0, authn_error/0, allow_decision/0, deny_tag/0,
    denial_reason/0, authorization_error/0, identity_error/0,
    credential_kind/0, provider_kind/0, auth_default/0,
    sec_scalar/0, sec_val/0,
    subject/0, provenance/0, principal/0, credential/0,
    request_context/0, policy_spec/0, authorization_context/0,
    authn_result/0, identified/0, decision/0, authenticated_request/0,
    provider_handle/0, provider_capabilities/0,
    security_config/0, audit_event/0
]).

%% Closed symbolic enums (#180).
-enum principal_kind {
    user,
    service,
    agent,
    service_account
}.

-enum authn_error {
    missing_credentials,
    invalid_credentials,
    expired_credentials,
    issuer_mismatch,
    audience_mismatch,
    unavailable,
    unsupported_credential
}.

-enum allow_decision { allow }.
-enum deny_tag { deny }.

-enum denial_reason {
    insufficient_permissions,
    unauthenticated,
    principal_kind_not_allowed,
    missing_role,
    missing_permission,
    policy_denied,
    invalid_policy,
    unknown_policy
}.

-enum authorization_error {
    invalid_context,
    unavailable,
    timeout,
    internal_error
}.

-enum identity_error {
    not_found,
    already_exists,
    forbidden,
    conflict,
    invalid_argument,
    unsupported,
    unavailable
}.

-enum credential_kind {
    bearer,
    session,
    client_cert,
    api_key,
    basic,
    none
}.

-enum provider_kind {
    authenticator,
    authorizer,
    identity_manager
}.

-enum auth_default { deny }.

%% Concrete value types (no bare term()/any() in direct contracts).
-type sec_scalar :: binary | string | integer | float | boolean | atom.
-type sec_val :: sec_scalar | [sec_val] | map | tuple | pid | reference | function.

-type subject :: #{
    issuer := string,
    id := string
}.

-type provenance :: #{
    provider := atom,
    source := string,
    verified_at => non_neg_integer
}.

-type principal :: #{
    subject := subject,
    kind := principal_kind,
    groups := [string],
    roles := [string],
    permissions := [string],
    display_name => string,
    attributes => #{string() => sec_scalar},
    provenance => provenance,
    '__kylix_verified__' => '__kylix_principal_ok__'
}.

-type credential :: #{
    kind := credential_kind,
    token => binary,
    scheme => binary,
    attributes => #{string() => sec_scalar}
}.

-type request_context :: #{
    method => atom,
    path => binary,
    args => #{atom() => binary | integer},
    query => #{binary() => binary},
    %% It asks for a WebSocket
    upgrade => boolean,
    headers => #{binary() => binary},
    remote_addr => binary,
    listener => atom,
    correlation_id => binary,
    attributes => #{string() => sec_scalar}
}.

-type policy_spec :: #{
    authenticated => boolean,
    public => boolean,
    principals => [principal_kind],
    roles => [string],
    permissions => [string],
    authorizer => atom,
    authorize => {module, atom}
}.

-type authorization_context :: #{
    principal := principal | none,
    policy := atom,
    policy_spec => policy_spec,
    action := binary | atom,
    resource => #{string() => sec_scalar},
    request => request_context,
    attributes => #{string() => sec_scalar}
}.

-type authn_result :: {ok, principal} | {error, authn_error}.
%% With the session that the credential is of, for kylix_flash.
-type identified :: {ok, principal, kylix_session:bound() | none} | {error, authn_error}.

-type decision :: allow_decision
                | {deny_tag, denial_reason}
                | {error, authorization_error}.

-type authenticated_request :: #{
    principal := principal,
    atom | binary => sec_val
}.

-type provider_capabilities :: #{
    bearer => boolean,
    session => boolean,
    login_flow => boolean,
    introspection => boolean,
    jwt => boolean,
    client_cert => boolean,
    read_users => boolean,
    write_users => boolean,
    read_groups => boolean,
    write_groups => boolean
}.

-type provider_handle :: #{
    '__type__' := 'kylix_security_provider',
    kind := provider_kind,
    id := atom,
    module := module,
    state := sec_val,
    capabilities := provider_capabilities
}.

-type security_config :: #{
    authentication => #{
        provider := atom | binary,
        issuer => binary | string,
        client_id => binary | string,
        audience => binary | string,
        options => #{atom | binary => sec_val}
    },
    authorization => #{
        provider := atom | binary,
        options => #{atom | binary => sec_val}
    },
    identity_management => #{
        provider := atom | binary,
        options => #{atom | binary => sec_val}
    }
}.

-type audit_event :: #{
    timestamp := non_neg_integer,
    correlation_id := binary,
    subject := subject | none,
    kind := principal_kind | none,
    action := binary,
    resource := binary,
    policy := atom,
    decision := binary,
    provider := atom
}.

-define(REGISTRY_TABLE, kylix_security_registry).
-define(VERIFIED_KEY, '__kylix_verified__').
-define(VERIFIED_MARK, '__kylix_principal_ok__').

%% ------------------------------------------------------------------
%% Subject and Principal construction & anti-forgery
%% ------------------------------------------------------------------

-spec subject(binary() | charlist(), binary() | charlist()) -> subject().
subject(Issuer, Id) ->
    I = to_str(Issuer),
    S = to_str(Id),
    I !== "" andalso S !== "" orelse error({badarg, empty_subject}),
    #{issuer => I, id => S}.

%% Stable identity equality: issuer AND id must both match.
-spec same_subject(subject(), subject()) -> boolean().
same_subject(#{issuer := I1, id := S1}, #{issuer := I2, id := S2}) ->
    I1 === I2 andalso S1 === S2;
same_subject(_, _) ->
    false.

%% Closed catalog parsing from external YAML/JSON/HTTP strings (no binary_to_atom).
-spec parse_principal_kind(binary() | charlist() | atom()) -> {ok, principal_kind()} | {error, invalid_principal_kind}.
parse_principal_kind(user) -> {ok, user};
parse_principal_kind(service) -> {ok, service};
parse_principal_kind(agent) -> {ok, agent};
parse_principal_kind(service_account) -> {ok, service_account};
parse_principal_kind("user") -> {ok, user};
parse_principal_kind("service") -> {ok, service};
parse_principal_kind("agent") -> {ok, agent};
parse_principal_kind("service_account") -> {ok, service_account};
parse_principal_kind(L) when is_list(L) -> parse_principal_kind(to_str(L));
parse_principal_kind(_) -> {error, invalid_principal_kind}.

-spec is_principal_kind(sec_val()) -> boolean().
is_principal_kind(K) ->
    case parse_principal_kind(K) of
        {ok, _} when is_atom(K) -> true;
        _ -> false
    end.

-spec principal(#{atom() => sec_val()}) -> {ok, principal()} | {error, invalid_principal}.
principal(Map) when is_map(Map) ->
    validate_principal(Map);
principal(_) ->
    {error, invalid_principal}.

%% Build a verified principal from normalized claims produced by a trusted authenticator.
-spec principal_from_claims(#{atom() => sec_val()}, provenance()) -> {ok, principal()} | {error, invalid_principal}.
principal_from_claims(Claims, Provenance) when is_map(Claims), is_map(Provenance) ->
    case validate_principal(Claims) of
        {ok, P} ->
            Now = erlang:system_time(millisecond),
            Prov = Provenance#{verified_at => maps:get(verified_at, Provenance, Now)},
            {ok, P#{provenance => Prov, ?VERIFIED_KEY => ?VERIFIED_MARK}};
        Err ->
            Err
    end;
principal_from_claims(_, _) ->
    {error, invalid_principal}.

-spec validate_principal(#{atom() => sec_val()}) -> {ok, principal()} | {error, invalid_principal}.
validate_principal(#{subject := #{issuer := Issuer, id := Id}, kind := Kind} = Map) ->
    I = to_str(Issuer),
    S = to_str(Id),
    case I !== "" andalso S !== "" andalso is_principal_kind(Kind) of
        false ->
            {error, invalid_principal};
        true ->
            Groups = to_str_list(maps:get(groups, Map, [])),
            Roles = to_str_list(maps:get(roles, Map, [])),
            Perms = to_str_list(maps:get(permissions, Map, [])),
            case Groups !== error andalso Roles !== error andalso Perms !== error of
                false ->
                    {error, invalid_principal};
                true ->
                    Base = #{
                        subject => #{issuer => I, id => S},
                        kind => Kind,
                        groups => Groups,
                        roles => Roles,
                        permissions => Perms
                    },
                    Base1 = case maps:find(display_name, Map) of
                        {ok, DN} -> Base#{display_name => to_str(DN)};
                        error -> Base
                    end,
                    Base2 = case maps:find(attributes, Map) of
                        {ok, Attrs} when is_map(Attrs) -> Base1#{attributes => redact_scalar_map(Attrs)};
                        _ -> Base1
                    end,
                    Base3 = case maps:find(provenance, Map) of
                        {ok, Prov} when is_map(Prov) -> Base2#{provenance => Prov};
                        _ -> Base2
                    end,
                    %% Never preserve '__kylix_verified__' from untrusted input;
                    %% only principal_from_claims/2 may attach the verified marker.
                    {ok, Base3}
            end
    end;
validate_principal(_) ->
    {error, invalid_principal}.

-spec is_verified_principal(sec_val()) -> boolean().
is_verified_principal(#{?VERIFIED_KEY := ?VERIFIED_MARK, subject := #{issuer := I, id := S}, kind := K})
    when is_binary(I), is_binary(S), I =/= <<>>, S =/= <<>> ->
    is_principal_kind(K);
is_verified_principal(_) ->
    false.

%% Remove any client-forged principal fields before authentication runs.
-spec strip_forged_principal(#{atom() | binary() => sec_val()}) -> #{atom() | binary() => sec_val()}.
strip_forged_principal(Req) when is_map(Req) ->
    M1 = maps:remove(principal, Req),
    M2 = maps:remove(<<"principal">>, M1),
    maps:remove(?VERIFIED_KEY, M2).

%% Attach a verified principal to a request map (only trusted middleware should call this).
-spec attach_principal(#{atom() | binary() => sec_val()}, principal()) -> authenticated_request().
attach_principal(Req, Principal) when is_map(Req), is_map(Principal) ->
    case is_verified_principal(Principal) of
        true ->
            Clean = strip_forged_principal(Req),
            Clean#{principal => Principal};
        false ->
            error({security_violation, unverified_principal})
    end.

-spec principal_of(#{atom() | binary() => sec_val()}) -> {ok, principal()} | {error, unauthenticated}.
principal_of(#{principal := P}) ->
    case is_verified_principal(P) of
        true -> {ok, P};
        false -> {error, unauthenticated}
    end;
principal_of(_) ->
    {error, unauthenticated}.

%% ------------------------------------------------------------------
%% Decision validation and declarative policy evaluation
%% ------------------------------------------------------------------

-spec validate_decision(sec_val()) -> decision().
validate_decision(allow) -> allow;
validate_decision({deny, Reason}) when Reason in [insufficient_permissions, unauthenticated, principal_kind_not_allowed, missing_role, missing_permission, policy_denied, invalid_policy, unknown_policy] ->
    {deny, Reason};
validate_decision({error, Err}) when Err in [invalid_context, unavailable, timeout, internal_error] ->
    {error, Err};
validate_decision(_) ->
    {error, internal_error}.

%% Evaluate a declarative policy_spec against an authorization_context (fail-closed).
-spec authorize_policy(policy_spec(), authorization_context()) -> decision().
authorize_policy(#{public := true}, _Ctx) ->
    allow;
authorize_policy(Policy, Ctx) when is_map(Policy), is_map(Ctx) ->
    case maps:get(principal, Ctx, none) of
        none ->
            {deny, unauthenticated};
        P ->
            case is_verified_principal(P) of
                false ->
                    {deny, unauthenticated};
                true ->
                    check_policy_steps(Policy, P, Ctx)
            end
    end;
authorize_policy(_, _) ->
    {error, invalid_context}.

-spec check_policy_steps(policy_spec(), principal(), authorization_context()) -> decision().
check_policy_steps(Policy, Principal, Ctx) ->
    case check_principals(maps:get(principals, Policy, undefined), Principal) of
        ok ->
            case check_all_present(maps:get(roles, Policy, []), maps:get(roles, Principal, []), missing_role) of
                ok ->
                    case check_all_present(maps:get(permissions, Policy, []), maps:get(permissions, Principal, []), missing_permission) of
                        ok ->
                            check_custom_authorizer(Policy, Ctx);
                        Deny ->
                            Deny
                    end;
                Deny ->
                    Deny
            end;
        Deny ->
            Deny
    end.

-spec check_principals([principal_kind()] | undefined, principal()) -> ok | {deny, principal_kind_not_allowed}.
check_principals(undefined, _Principal) ->
    ok;
check_principals([], _Principal) ->
    {deny, principal_kind_not_allowed};
check_principals(Allowed, #{kind := Kind}) when is_list(Allowed) ->
    case lists:member(Kind, Allowed) of
        true -> ok;
        false -> {deny, principal_kind_not_allowed}
    end;
check_principals(_, _) ->
    {deny, principal_kind_not_allowed}.

-spec check_all_present([string()], [string()], denial_reason()) -> ok | {deny, denial_reason()}.
check_all_present([], _Have, _Reason) ->
    ok;
check_all_present([Req | Rest], Have, Reason) ->
    case lists:member(Req, Have) of
        true -> check_all_present(Rest, Have, Reason);
        false -> {deny, Reason}
    end.

-spec check_custom_authorizer(policy_spec(), authorization_context()) -> decision().
check_custom_authorizer(#{authorize := {Mod, Fun}}, Ctx) when is_atom(Mod), is_atom(Fun) ->
    safe_call_authorizer(Mod, Fun, Ctx);
check_custom_authorizer(#{authorizer := AuthzId}, Ctx) when is_atom(AuthzId) ->
    case lookup_provider(authorizer, AuthzId) of
        {ok, Mod} ->
            authorize_via_module(Mod, Ctx);
        {error, not_found} ->
            {error, unavailable}
    end;
check_custom_authorizer(_, _Ctx) ->
    allow.

-spec safe_call_authorizer(module(), atom(), authorization_context()) -> decision().
safe_call_authorizer(Mod, Fun, Ctx) ->
    try
        validate_decision(Mod:Fun(Ctx))
    catch
        _:_ -> {error, internal_error}
    end.

-spec authorize_via_module(module(), authorization_context()) -> decision().
authorize_via_module(Mod, Ctx) ->
    try
        case erlang:function_exported(Mod, authorize, 1) of
            true -> validate_decision(Mod:authorize(Ctx));
            false ->
                case erlang:function_exported(Mod, authorize, 2) of
                    true -> validate_decision(Mod:authorize(undefined, Ctx));
                    false -> {error, unavailable}
                end
        end
    catch
        _:_ -> {error, internal_error}
    end.

%% ------------------------------------------------------------------
%% Allowlisted provider registry & lifecycle
%% ------------------------------------------------------------------

-spec ensure_registry() -> ok.
ensure_registry() ->
    case ets:whereis(?REGISTRY_TABLE) of
        undefined ->
            try
                ets:new(?REGISTRY_TABLE, [named_table, public, set, {read_concurrency, true}]),
                ok
            catch
                error:badarg -> ok
            end;
        _ ->
            ok
    end.

-spec register_provider(provider_kind(), atom(), module()) -> ok | {error, invalid_provider}.
register_provider(Kind, Id, Mod) when Kind in [authenticator, authorizer, identity_manager], is_atom(Id), is_atom(Mod) ->
    ensure_registry(),
    ets:insert(?REGISTRY_TABLE, {{Kind, Id}, Mod}),
    ok;
register_provider(_, _, _) ->
    {error, invalid_provider}.

-spec unregister_provider(provider_kind(), atom()) -> ok.
unregister_provider(Kind, Id) ->
    ensure_registry(),
    ets:delete(?REGISTRY_TABLE, {Kind, Id}),
    ok.

-spec lookup_provider(provider_kind(), atom()) -> {ok, module()} | {error, not_found}.
lookup_provider(Kind, Id) when is_atom(Kind), is_atom(Id) ->
    ensure_registry(),
    case ets:lookup(?REGISTRY_TABLE, {Kind, Id}) of
        [{{Kind, Id}, Mod}] -> {ok, Mod};
        [] -> {error, not_found}
    end;
lookup_provider(_, _) ->
    {error, not_found}.

-spec list_providers(provider_kind()) -> [{atom(), module()}].
list_providers(Kind) ->
    ensure_registry(),
    [{Id, Mod} || {{K, Id}, Mod} <- ets:tab2list(?REGISTRY_TABLE), K === Kind].

-spec start_provider(provider_kind(), atom(), #{atom() => sec_val()}) -> {ok, provider_handle()} | {error, atom() | {atom(), string()}}.
start_provider(Kind, Id, Opts) when is_map(Opts) ->
    case lookup_provider(Kind, Id) of
        {ok, Mod} ->
            try
                case Mod:init(Opts) of
                    {ok, State} ->
                        Caps = case erlang:function_exported(Mod, capabilities, 1) of
                            true -> Mod:capabilities(State);
                            false -> #{}
                        end,
                        {ok, #{
                            '__type__' => 'kylix_security_provider',
                            kind => Kind,
                            id => Id,
                            module => Mod,
                            state => State,
                            capabilities => Caps
                        }};
                    {error, Reason} when is_atom(Reason) ->
                        {error, Reason};
                    {error, {What, Which}} when is_atom(What), is_binary(Which) ->
                        {error, {What, Which}};
                    _ ->
                        {error, init_failed}
                end
            catch
                _:_ -> {error, init_failed}
            end;
        {error, not_found} ->
            {error, unknown_provider}
    end.

-spec stop_provider(provider_handle()) -> ok.
stop_provider(#{'__type__' := 'kylix_security_provider', module := Mod, state := State}) ->
    try
        case erlang:function_exported(Mod, close, 1) of
            true -> Mod:close(State), ok;
            false -> ok
        end
    catch
        _:_ -> ok
    end;
stop_provider(_) ->
    ok.

%% ------------------------------------------------------------------
%% Bounded Authentication & Authorization execution
%% ------------------------------------------------------------------

-spec authenticate(provider_handle(), credential(), request_context()) -> authn_result().
authenticate(Handle, Cred, ReqCtx) -> without_session(identify(Handle, Cred, ReqCtx)).

-spec without_session(identified()) -> authn_result().
without_session({ok, Principal, _}) -> {ok, Principal};
without_session({error, Why}) -> {error, Why}.

-spec identify(provider_handle(), credential(), request_context()) -> identified().
identify(#{'__type__' := 'kylix_security_provider', kind := authenticator, id := Id, module := Mod, state := State}, Cred, ReqCtx) ->
    try
        case Mod:authenticate(State, Cred, ReqCtx) of
            {ok, Principal, Session} ->
                is_verified_principal(Principal) ? {ok, Principal, Session} : {error, invalid_credentials};
            {ok, Principal} ->
                case is_verified_principal(Principal) of
                    true ->
                        {ok, Principal, none};
                    false ->
                        case principal_from_claims(Principal, #{provider => Id, source => atom_to_binary(Mod, utf8)}) of
                            {ok, Verified} -> {ok, Verified, none};
                            {error, _} -> {error, invalid_credentials}
                        end
                end;
            {error, Err} when Err in [missing_credentials, invalid_credentials, expired_credentials, issuer_mismatch, audience_mismatch, unavailable, unsupported_credential] ->
                {error, Err};
            _ ->
                {error, unavailable}
        end
    catch
        _:_ -> {error, unavailable}
    end;
identify(_, _, _) ->
    {error, unavailable}.

-spec authenticate_with_timeout(provider_handle(), credential(), request_context(), pos_integer()) -> authn_result().
authenticate_with_timeout(Handle, Cred, ReqCtx, TimeoutMs) -> without_session(identify_with_timeout(Handle, Cred, ReqCtx, TimeoutMs)).

-spec identify_with_timeout(provider_handle(), credential(), request_context(), pos_integer()) -> identified().
identify_with_timeout(Handle, Cred, ReqCtx, TimeoutMs) when is_integer(TimeoutMs), TimeoutMs > 0 ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        Res = identify(Handle, Cred, ReqCtx),
        Parent ! {Ref, Res}
    end),
    receive
        {Ref, Res} ->
            demonitor(Mon, [flush]),
            Res;
        {'DOWN', Mon, process, Pid, _Reason} ->
            {error, unavailable}
    after TimeoutMs ->
        exit(Pid, kill),
        demonitor(Mon, [flush]),
        {error, unavailable}
    end.

-spec authorize(provider_handle(), authorization_context()) -> decision().
authorize(#{'__type__' := 'kylix_security_provider', kind := authorizer, module := Mod, state := State}, Ctx) ->
    try
        Res = case erlang:function_exported(Mod, authorize, 2) of
            true -> Mod:authorize(State, Ctx);
            false -> Mod:authorize(Ctx)
        end,
        validate_decision(Res)
    catch
        _:_ -> {error, internal_error}
    end;
authorize(_, _) ->
    {error, unavailable}.

-spec authorize_with_timeout(provider_handle(), authorization_context(), pos_integer()) -> decision().
authorize_with_timeout(Handle, Ctx, TimeoutMs) when is_integer(TimeoutMs), TimeoutMs > 0 ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Mon} = spawn_monitor(fun() ->
        Res = authorize(Handle, Ctx),
        Parent ! {Ref, Res}
    end),
    receive
        {Ref, Res} ->
            demonitor(Mon, [flush]),
            Res;
        {'DOWN', Mon, process, Pid, _Reason} ->
            {error, internal_error}
    after TimeoutMs ->
        exit(Pid, kill),
        demonitor(Mon, [flush]),
        {error, timeout}
    end.

%% ------------------------------------------------------------------
%% Configuration validation (allowlisted, no arbitrary atom conversion)
%% ------------------------------------------------------------------

-spec validate_config(#{atom() | binary() => sec_val()}) -> ok | {error, {atom(), binary()}}.
validate_config(Config) when is_map(Config) ->
    AllowedTop = [authentication, authorization, identity_management],
    Unknown = [K || K <- maps:keys(Config), not lists:member(K, AllowedTop)],
    case Unknown of
        [Bad | _] ->
            {error, {unknown_config_key, format_key(Bad)}};
        [] ->
            case validate_section(authenticator, maps:get(authentication, Config, undefined)) of
                ok ->
                    case validate_section(authorizer, maps:get(authorization, Config, undefined)) of
                        ok ->
                            validate_section(identity_manager, maps:get(identity_management, Config, undefined));
                        Err ->
                            Err
                    end;
                Err ->
                    Err
            end
    end;
validate_config(_) ->
    {error, {invalid_config, <<"security config must be a map">>}}.

-spec validate_section(provider_kind(), #{atom() => sec_val()} | undefined) -> ok | {error, {atom(), binary()}}.
validate_section(_Kind, undefined) ->
    ok;
validate_section(_Kind, #{provider := none}) ->
    ok;
validate_section(_Kind, #{provider := <<"none">>}) ->
    ok;
validate_section(Kind, #{provider := ProvId}) when is_atom(ProvId) ->
    case lookup_provider(Kind, ProvId) of
        {ok, _} -> ok;
        {error, not_found} -> {error, {unknown_provider, atom_to_binary(ProvId, utf8)}}
    end;
validate_section(Kind, #{provider := ProvBin}) when is_binary(ProvBin) ->
    Providers = list_providers(Kind),
    case [Id || {Id, _} <- Providers, atom_to_binary(Id, utf8) === ProvBin] of
        [_] -> ok;
        [] -> {error, {unknown_provider, ProvBin}}
    end;
validate_section(_Kind, _) ->
    {error, {invalid_provider_config, <<"missing or invalid provider">>}}.

%% ------------------------------------------------------------------
%% Audit & Redaction
%% ------------------------------------------------------------------

-spec audit_event(principal() | none, binary() | atom(), binary() | atom(), atom(), decision()) -> audit_event().
audit_event(Principal, Action, Resource, Policy, Decision) ->
    {Subj, Kind} = case Principal of
        #{subject := S, kind := K} -> {S, K};
        _ -> {none, none}
    end,
    #{
        timestamp => erlang:system_time(millisecond),
        correlation_id => <<>>,
        subject => Subj,
        kind => Kind,
        action => to_bin(Action),
        resource => to_bin(Resource),
        policy => Policy,
        decision => format_decision(Decision),
        provider => core
    }.

-spec redact(sec_val()) -> sec_val().
redact(Map) when is_map(Map) ->
    maps:fold(fun(K, V, Acc) ->
        case is_sensitive_key(K) of
            true -> Acc#{K => <<"[REDACTED]">>};
            false -> Acc#{K => redact(V)}
        end
    end, #{}, Map);
redact({K, V}) ->
    case is_sensitive_key(K) of
        true -> {K, <<"[REDACTED]">>};
        false -> {K, redact(V)}
    end;
redact(Tup) when is_tuple(Tup) ->
    list_to_tuple([redact(E) || E <- tuple_to_list(Tup)]);
redact(List) when is_list(List) ->
    case io_lib:printable_unicode_list(List) of
        true -> List;
        false -> [redact(E) || E <- List]
    end;
redact(Val) ->
    Val.

-spec format_error(authn_error() | denial_reason() | authorization_error() | identity_error()) -> binary().
format_error(missing_credentials) -> <<"missing credentials">>;
format_error(invalid_credentials) -> <<"invalid credentials">>;
format_error(expired_credentials) -> <<"expired credentials">>;
format_error(issuer_mismatch) -> <<"issuer mismatch">>;
format_error(audience_mismatch) -> <<"audience mismatch">>;
format_error(unavailable) -> <<"security provider unavailable">>;
format_error(unsupported_credential) -> <<"unsupported credential">>;
format_error(insufficient_permissions) -> <<"insufficient permissions">>;
format_error(unauthenticated) -> <<"authentication required">>;
format_error(principal_kind_not_allowed) -> <<"principal kind not allowed">>;
format_error(missing_role) -> <<"required role missing">>;
format_error(missing_permission) -> <<"required permission missing">>;
format_error(policy_denied) -> <<"access denied by policy">>;
format_error(invalid_policy) -> <<"invalid security policy">>;
format_error(unknown_policy) -> <<"unknown security policy">>;
format_error(invalid_context) -> <<"invalid authorization context">>;
format_error(timeout) -> <<"authorization timed out">>;
format_error(internal_error) -> <<"authorization internal error">>;
format_error(not_found) -> <<"identity not found">>;
format_error(already_exists) -> <<"identity already exists">>;
format_error(forbidden) -> <<"identity operation forbidden">>;
format_error(conflict) -> <<"identity conflict">>;
format_error(invalid_argument) -> <<"invalid argument">>;
format_error(unsupported) -> <<"operation not supported">>.

%% ------------------------------------------------------------------
%% Internal helpers
%% ------------------------------------------------------------------

-spec is_sensitive_key(sec_val()) -> boolean().
is_sensitive_key(K) when is_atom(K) ->
    is_sensitive_bin(string:lowercase(atom_to_binary(K, utf8)));
is_sensitive_key(K) when is_binary(K) ->
    is_sensitive_bin(string:lowercase(K));
is_sensitive_key(K) when is_list(K) ->
    is_sensitive_bin(string:lowercase(to_str(K)));
is_sensitive_key(_) ->
    false.

-spec is_sensitive_bin(binary()) -> boolean().
is_sensitive_bin(B) ->
    B in [<<"authorization">>, <<"proxy-authorization">>, <<"token">>, <<"access_token">>,
          <<"id_token">>, <<"refresh_token">>, <<"secret">>, <<"client_secret">>,
          <<"client_assertion">>, <<"password">>, <<"passwd">>, <<"cookie">>, <<"set-cookie">>,
          <<"credential">>, <<"credentials">>, <<"api_key">>, <<"x-api-key">>,
          <<"private_key">>, <<"session">>, <<"session_id">>, <<"jwt">>, <<"bearer">>].

-spec redact_scalar_map(#{string() | binary() | atom() => sec_scalar()}) -> #{string() => sec_scalar()}.
redact_scalar_map(Map) ->
    maps:fold(fun(K, V, Acc) ->
        case is_sensitive_key(K) of
            true -> Acc;
            false -> Acc#{to_str(K) => V}
        end
    end, #{}, Map).

-spec format_decision(decision()) -> binary().
format_decision(allow) -> <<"allow">>;
format_decision({deny, Reason}) -> <<"deny:", (atom_to_binary(Reason, utf8))/binary>>;
format_decision({error, Err}) -> <<"error:", (atom_to_binary(Err, utf8))/binary>>.

-spec format_key(sec_val()) -> binary().
format_key(A) when is_atom(A) -> atom_to_binary(A, utf8);
format_key(B) when is_binary(B) -> B;
format_key(L) when is_list(L) -> to_str(L);
format_key(_) -> <<"unknown">>.

-spec to_str(sec_val()) -> binary().
to_str(B) when is_binary(B) -> B;
to_str(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_str(L) when is_list(L) ->
    case unicode:characters_to_binary(L) of
        Bin when is_binary(Bin) -> Bin;
        _ -> <<>>
    end;
to_str(_) ->
    <<>>.

-spec to_bin(binary() | charlist() | atom()) -> binary().
to_bin(Val) -> to_str(Val).

-spec to_str_list(sec_val()) -> [binary()] | error.
to_str_list(List) when is_list(List) ->
    to_str_list_acc(List, []);
to_str_list(_) ->
    error.

-spec to_str_list_acc([sec_val()], [binary()]) -> [binary()] | error.
to_str_list_acc([], Acc) ->
    lists:reverse(Acc);
to_str_list_acc([H | T], Acc) when is_binary(H) ->
    to_str_list_acc(T, [H | Acc]);
to_str_list_acc([H | T], Acc) when is_list(H) ->
    to_str_list_acc(T, [to_str(H) | Acc]);
to_str_list_acc(_, _) ->
    error.
