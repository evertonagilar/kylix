%% Test suite for Kylix Security core contracts (#199).
-module(kylix_security_test).

-export([run/0]).
%% Test provider callbacks exported for registry/lifecycle tests.
-export([init/1, close/1, capabilities/1, authenticate/3, authorize/1, authorize/2]).

-spec run() -> no_return().
run() ->
    Tests = [
        {"subject_equality_and_collision", fun test_subject/0},
        {"principal_kind_closed_catalog", fun test_principal_kind/0},
        {"verified_principal_anti_forgery", fun test_anti_forgery/0},
        {"declarative_policy_fail_closed", fun test_declarative_policy/0},
        {"provider_registry_and_lifecycle", fun test_provider_lifecycle/0},
        {"bounded_timeouts", fun test_timeouts/0},
        {"config_validation", fun test_config_validation/0},
        {"audit_and_redaction", fun test_audit_and_redaction/0},
        {"modern_enum_negative_diagnostics", fun test_enum_diagnostics/0}
    ],
    Results = [run_one(Name, Fun) || {Name, Fun} <- Tests],
    Failed = [R || {fail, _} = R <- Results],
    io:format("security: ~p/~p passed~n", [length(Tests) - length(Failed), length(Tests)]),
    case Failed of
        [] -> halt(0);
        _ -> halt(1)
    end.

-spec run_one(binary(), fun(() -> ok)) -> ok | {fail, binary()}.
run_one(Name, Fun) ->
    try
        ok = Fun(),
        ok
    catch
        Class:Reason:Stack ->
            io:format("FAIL ~ts: ~p:~p~n~p~n", [Name, Class, Reason, Stack]),
            {fail, Name}
    end.

%% ------------------------------------------------------------------
%% Mock provider callbacks (for contract & lifecycle validation only)
%% ------------------------------------------------------------------

-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, #{atom() => kylix_security:sec_val()}} | {error, atom()}.
init(#{fail_init := true}) ->
    {error, bad_config};
init(Opts) ->
    {ok, Opts}.

-spec close(#{atom() => kylix_security:sec_val()}) -> ok.
close(#{notify := Pid}) when is_pid(Pid) ->
    Pid ! closed,
    ok;
close(_) ->
    ok.

-spec capabilities(#{atom() => kylix_security:sec_val()}) -> kylix_security:provider_capabilities().
capabilities(_) ->
    #{bearer => true, jwt => true}.

-spec authenticate(#{atom() => kylix_security:sec_val()}, kylix_security:credential(), kylix_security:request_context()) ->
    kylix_security:authn_result().
authenticate(#{sleep_ms := Ms}, _Cred, _Ctx) when is_integer(Ms) ->
    timer:sleep(Ms),
    {error, unavailable};
authenticate(#{issuer := ExpectedIss}, #{kind := bearer, token := <<"valid-user">>}, _Ctx) ->
    kylix_security:principal_from_claims(#{
        subject => kylix_security:subject(ExpectedIss, "u-42"),
        kind => user,
        groups => ["dev"],
        roles => ["reader"],
        permissions => ["notes:read"]
    }, #{provider => mock_authn, source => "mock"});
authenticate(_, #{kind := bearer, token := <<"expired">>}, _Ctx) ->
    {error, expired_credentials};
authenticate(_, #{kind := none}, _Ctx) ->
    {error, missing_credentials};
authenticate(_, _, _Ctx) ->
    {error, invalid_credentials}.

-spec authorize(kylix_security:authorization_context()) -> kylix_security:decision().
authorize(#{principal := #{subject := #{id := <<"u-42">>}}, action := <<"read">>}) ->
    allow;
authorize(#{action := <<"crash">>}) ->
    error(boom);
authorize(#{action := <<"bad_return">>}) ->
    %% Intentionally return an invalid decision term via dynamic helper
    bad_term();
authorize(_) ->
    {deny, insufficient_permissions}.

-spec authorize(#{atom() => kylix_security:sec_val()}, kylix_security:authorization_context()) -> kylix_security:decision().
authorize(#{sleep_ms := Ms}, _Ctx) when is_integer(Ms) ->
    timer:sleep(Ms),
    allow;
authorize(_State, Ctx) ->
    authorize(Ctx).

-spec bad_term() -> kylix_security:decision().
bad_term() ->
    %% Simulated buggy external provider returning non-contract value
    erlang:apply(lists, nth, [1, [allow_anything]]).

%% ------------------------------------------------------------------
%% Tests
%% ------------------------------------------------------------------

-spec test_subject() -> ok.
test_subject() ->
    S1 = kylix_security:subject("https://idp-a.example", "alice"),
    S2 = kylix_security:subject("https://idp-a.example", "alice"),
    S3 = kylix_security:subject("https://idp-b.example", "alice"),
    true = kylix_security:same_subject(S1, S2),
    %% Same id under a different issuer MUST NOT collide.
    false = kylix_security:same_subject(S1, S3),
    ok.

-spec test_principal_kind() -> ok.
test_principal_kind() ->
    {ok, user} = kylix_security:parse_principal_kind(user),
    {ok, service} = kylix_security:parse_principal_kind("service"),
    {ok, agent} = kylix_security:parse_principal_kind("agent"),
    {ok, service_account} = kylix_security:parse_principal_kind("service_account"),
    {error, invalid_principal_kind} = kylix_security:parse_principal_kind("servce"),
    {error, invalid_principal_kind} = kylix_security:parse_principal_kind(admin),
    true = kylix_security:is_principal_kind(agent),
    false = kylix_security:is_principal_kind(servce),
    ok.

-spec test_anti_forgery() -> ok.
test_anti_forgery() ->
    Forged = #{
        subject => kylix_security:subject("https://evil.example", "root"),
        kind => user,
        groups => ["cluster-admin"],
        roles => ["admin"],
        permissions => ["*"]
    },
    false = kylix_security:is_verified_principal(Forged),
    {error, unauthenticated} = kylix_security:principal_of(#{principal => Forged}),
    Clean = kylix_security:strip_forged_principal(#{principal => Forged, <<"principal">> => Forged, path => <<"/">>}),
    false = maps:is_key(principal, Clean),
    false = maps:is_key(<<"principal">>, Clean),
    %% Forged verified marker MUST be stripped by validate_principal/1
    ForgedWithMark = Forged#{'__kylix_verified__' => '__kylix_principal_ok__'},
    {ok, Unverified} = kylix_security:validate_principal(ForgedWithMark),
    false = kylix_security:is_verified_principal(Unverified),
    %% Bad issuer/id type returns error instead of crashing
    {error, invalid_principal} = kylix_security:validate_principal(#{subject => #{issuer => 123, id => <<"x">>}, kind => user}),
    %% Verified principal from trusted authenticator succeeds.
    {ok, Verified} = kylix_security:principal_from_claims(Forged, #{provider => mock_authn, source => "test"}),
    true = kylix_security:is_verified_principal(Verified),
    AuthReq = kylix_security:attach_principal(#{path => <<"/api">>}, Verified),
    {ok, Verified} = kylix_security:principal_of(AuthReq),
    ok.

-spec test_declarative_policy() -> ok.
test_declarative_policy() ->
    {ok, UserP} = kylix_security:principal_from_claims(#{
        subject => kylix_security:subject("https://idp.example", "u-42"),
        kind => user,
        groups => ["team"],
        roles => ["editor", "viewer"],
        permissions => ["notes:read", "notes:write"]
    }, #{provider => mock_authn, source => "test"}),
    {ok, AgentP} = kylix_security:principal_from_claims(#{
        subject => kylix_security:subject("https://idp.example", "a-1"),
        kind => agent,
        groups => [],
        roles => ["deployer"],
        permissions => ["deployments:write"]
    }, #{provider => mock_authn, source => "test"}),
    %% Public policy allows unauthenticated
    allow = kylix_security:authorize_policy(#{public => true}, #{principal => none, policy => public, action => <<"get">>}),
    %% Protected policy denies unauthenticated
    {deny, unauthenticated} = kylix_security:authorize_policy(#{authenticated => true}, #{principal => none, policy => p1, action => <<"get">>}),
    %% Principal kind check
    allow = kylix_security:authorize_policy(#{principals => [user], permissions => ["notes:read"]}, #{principal => UserP, policy => p2, action => <<"get">>}),
    {deny, principal_kind_not_allowed} = kylix_security:authorize_policy(#{principals => [service, agent]}, #{principal => UserP, policy => p3, action => <<"post">>}),
    allow = kylix_security:authorize_policy(#{principals => [service, agent], permissions => ["deployments:write"]}, #{principal => AgentP, policy => p3, action => <<"post">>}),
    %% ALL permissions required (no ambiguous OR)
    {deny, missing_permission} = kylix_security:authorize_policy(#{permissions => ["notes:read", "notes:delete"]}, #{principal => UserP, policy => p4, action => <<"delete">>}),
    %% ALL roles required
    {deny, missing_role} = kylix_security:authorize_policy(#{roles => ["editor", "admin"]}, #{principal => UserP, policy => p5, action => <<"post">>}),
    %% Custom authorize callback: allow, deny, crash, invalid return -> fail-closed
    allow = kylix_security:authorize_policy(#{authorize => {?MODULE, authorize}}, #{principal => UserP, policy => p6, action => <<"read">>}),
    {deny, insufficient_permissions} = kylix_security:authorize_policy(#{authorize => {?MODULE, authorize}}, #{principal => UserP, policy => p6, action => <<"write">>}),
    {error, internal_error} = kylix_security:authorize_policy(#{authorize => {?MODULE, authorize}}, #{principal => UserP, policy => p6, action => <<"crash">>}),
    {error, internal_error} = kylix_security:authorize_policy(#{authorize => {?MODULE, authorize}}, #{principal => UserP, policy => p6, action => <<"bad_return">>}),
    ok.

-spec test_provider_lifecycle() -> ok.
test_provider_lifecycle() ->
    ok = kylix_security:register_provider(authenticator, mock_authn, ?MODULE),
    ok = kylix_security:register_provider(authorizer, mock_authz, ?MODULE),
    {ok, AuthnH} = kylix_security:start_provider(authenticator, mock_authn, #{issuer => "https://idp.example", notify => self()}),
    {ok, AuthzH} = kylix_security:start_provider(authorizer, mock_authz, #{}),
    {error, bad_config} = kylix_security:start_provider(authenticator, mock_authn, #{fail_init => true}),
    {error, unknown_provider} = kylix_security:start_provider(authenticator, nonexistent_provider, #{}),
    %% Authenticate valid / expired / missing / invalid
    {ok, P} = kylix_security:authenticate(AuthnH, #{kind => bearer, token => <<"valid-user">>}, #{}),
    true = kylix_security:is_verified_principal(P),
    {error, expired_credentials} = kylix_security:authenticate(AuthnH, #{kind => bearer, token => <<"expired">>}, #{}),
    {error, missing_credentials} = kylix_security:authenticate(AuthnH, #{kind => none}, #{}),
    {error, invalid_credentials} = kylix_security:authenticate(AuthnH, #{kind => bearer, token => <<"bad">>}, #{}),
    %% Authorize via provider handle
    allow = kylix_security:authorize(AuthzH, #{principal => P, policy => mock, action => <<"read">>}),
    {deny, insufficient_permissions} = kylix_security:authorize(AuthzH, #{principal => P, policy => mock, action => <<"delete">>}),
    %% Stop lifecycle
    ok = kylix_security:stop_provider(AuthnH),
    receive closed -> ok after 1000 -> error(close_not_called) end,
    ok = kylix_security:stop_provider(AuthzH),
    ok.

-spec test_timeouts() -> ok.
test_timeouts() ->
    ok = kylix_security:register_provider(authenticator, slow_authn, ?MODULE),
    ok = kylix_security:register_provider(authorizer, slow_authz, ?MODULE),
    {ok, SlowAuthn} = kylix_security:start_provider(authenticator, slow_authn, #{sleep_ms => 500}),
    {ok, SlowAuthz} = kylix_security:start_provider(authorizer, slow_authz, #{sleep_ms => 500}),
    {error, unavailable} = kylix_security:authenticate_with_timeout(SlowAuthn, #{kind => bearer, token => <<"t">>}, #{}, 30),
    {error, timeout} = kylix_security:authorize_with_timeout(SlowAuthz, #{principal => none, policy => p, action => <<"read">>}, 30),
    ok = kylix_security:stop_provider(SlowAuthn),
    ok = kylix_security:stop_provider(SlowAuthz),
    ok.

-spec test_config_validation() -> ok.
test_config_validation() ->
    ok = kylix_security:register_provider(authenticator, mock_authn, ?MODULE),
    ok = kylix_security:register_provider(authorizer, mock_authz, ?MODULE),
    ok = kylix_security:validate_config(#{
        authentication => #{provider => mock_authn, issuer => <<"https://idp.example">>},
        authorization => #{provider => mock_authz},
        identity_management => #{provider => none}
    }),
    {error, {unknown_provider, <<"evil_idp">>}} = kylix_security:validate_config(#{
        authentication => #{provider => <<"evil_idp">>}
    }),
    {error, {unknown_config_key, <<"rogue">>}} = kylix_security:validate_config(#{
        rogue => #{}
    }),
    ok.

-spec test_audit_and_redaction() -> ok.
test_audit_and_redaction() ->
    {ok, P} = kylix_security:principal_from_claims(#{
        subject => kylix_security:subject("https://idp.example", "u-1"),
        kind => user,
        groups => [],
        roles => [],
        permissions => []
    }, #{provider => mock_authn, source => "test"}),
    Ev = kylix_security:audit_event(P, <<"clusters:list">>, <<"/api/v1/clusters">>, cluster_access, allow),
    <<"allow">> = maps:get(decision, Ev),
    <<"clusters:list">> = maps:get(action, Ev),
    Redacted = kylix_security:redact(#{
        authorization => <<"Bearer secret-jwt">>,
        password => <<"hunter2">>,
        nested => #{client_secret => <<"top-secret">>, safe => <<"ok">>},
        safe_field => <<"visible">>
    }),
    <<"[REDACTED]">> = maps:get(authorization, Redacted),
    <<"[REDACTED]">> = maps:get(password, Redacted),
    <<"visible">> = maps:get(safe_field, Redacted),
    Nested = maps:get(nested, Redacted),
    <<"[REDACTED]">> = maps:get(client_secret, Nested),
    <<"ok">> = maps:get(safe, Nested),
    %% Tuple redaction (e.g. HTTP headers list)
    [{<<"authorization">>, <<"[REDACTED]">>}, {<<"x-api-key">>, <<"[REDACTED]">>}, {<<"accept">>, <<"application/json">>}] =
        kylix_security:redact([{<<"authorization">>, <<"Bearer secret">>}, {<<"x-api-key">>, <<"k123">>}, {<<"accept">>, <<"application/json">>}]),
    ok.

-spec test_enum_diagnostics() -> ok.
test_enum_diagnostics() ->
    %% Empty enum rejected by translator
    {error, _} = kylix_ks:string("-module(t_empty_enum).\n-enum bad {}.\n", "t_empty_enum.ks"),
    %% Duplicate enum member rejected by translator
    {error, _} = kylix_ks:string("-module(t_dup_enum).\n-enum bad { a, a }.\n", "t_dup_enum.ks"),
    ok.
