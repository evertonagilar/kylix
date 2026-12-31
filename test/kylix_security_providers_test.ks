%% Tests for Kylix Security providers: kylix_oauth2 (#201) and kylix_local_auth (#203).
-module(kylix_security_providers_test).

-export([run/0]).

-spec run() -> no_return().
run() ->
    Tests = [
        {"oauth2_jwt_valid_and_negative", fun test_oauth2_jwt/0},
        {"oauth2_introspection_and_discovery", fun test_oauth2_introspection/0},
        {"local_kdf_and_sessions", fun test_local_kdf_and_sessions/0},
        {"local_identity_manager_authorization", fun test_local_identity_manager/0}
    ],
    Results = [run_one(Name, Fun) || {Name, Fun} <- Tests],
    Failed = [R || {fail, _} = R <- Results],
    io:format("security-providers: ~p/~p passed~n", [length(Tests) - length(Failed), length(Tests)]),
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

-spec test_oauth2_jwt() -> ok.
test_oauth2_jwt() ->
    Secret = <<"super-secret-signing-key-32bytes!">>,
    Iss = <<"https://kauth.local">>,
    Aud = <<"kaptain-api">>,
    %% Reject insecure alg=none in config
    {error, insecure_algorithm} = kylix_oauth2:init(#{issuer => Iss, audience => Aud, allowed_algs => [<<"none">>]}),
    ok = kylix_security:register_provider(authenticator, oauth2, kylix_oauth2),
    {ok, Handle} = kylix_security:start_provider(authenticator, oauth2, #{
        issuer => Iss,
        audience => Aud,
        mode => jwt,
        allowed_algs => [<<"HS256">>],
        hs256_secret => Secret
    }),
    Now = erlang:system_time(second),
    %% Valid JWT
    Tok = kylix_oauth2:sign_hs256(#{
        <<"iss">> => Iss,
        <<"sub">> => <<"u-100">>,
        <<"aud">> => Aud,
        <<"exp">> => Now + 300,
        <<"groups">> => [<<"devops">>],
        <<"roles">> => [<<"operator">>],
        <<"permissions">> => [<<"clusters:read">>]
    }, Secret, #{}),
    {ok, P} = kylix_security:authenticate(Handle, #{kind => bearer, token => Tok}, #{}),
    true = kylix_security:is_verified_principal(P),
    #{issuer := Iss, id := <<"u-100">>} = P.subject,
    [<<"devops">>] = P.groups,
    %% Expired JWT rejected
    ExpTok = kylix_oauth2:sign_hs256(#{
        <<"iss">> => Iss, <<"sub">> => <<"u-100">>, <<"aud">> => Aud, <<"exp">> => Now - 120
    }, Secret, #{}),
    {error, expired_credentials} = kylix_security:authenticate(Handle, #{kind => bearer, token => ExpTok}, #{}),
    %% Wrong issuer rejected
    BadIss = kylix_oauth2:sign_hs256(#{
        <<"iss">> => <<"https://evil.idp">>, <<"sub">> => <<"u-100">>, <<"aud">> => Aud, <<"exp">> => Now + 300
    }, Secret, #{}),
    {error, issuer_mismatch} = kylix_security:authenticate(Handle, #{kind => bearer, token => BadIss}, #{}),
    %% Wrong audience rejected
    BadAud = kylix_oauth2:sign_hs256(#{
        <<"iss">> => Iss, <<"sub">> => <<"u-100">>, <<"aud">> => <<"other-api">>, <<"exp">> => Now + 300
    }, Secret, #{}),
    {error, audience_mismatch} = kylix_security:authenticate(Handle, #{kind => bearer, token => BadAud}, #{}),
    %% alg=none forged JWT rejected
    NoneH = kylix_oauth2:b64url_encode(<<"{\"alg\":\"none\",\"typ\":\"JWT\"}">>),
    NoneP = kylix_oauth2:b64url_encode(iolist_to_binary(json:encode(#{<<"iss">> => Iss, <<"sub">> => <<"root">>, <<"aud">> => Aud, <<"exp">> => Now + 300}))),
    NoneTok = <<NoneH/binary, ".", NoneP/binary, ".sig">>,
    {error, invalid_credentials} = kylix_security:authenticate(Handle, #{kind => bearer, token => NoneTok}, #{}),
    ok = kylix_security:stop_provider(Handle),
    ok.

-spec test_oauth2_introspection() -> ok.
test_oauth2_introspection() ->
    Iss = <<"https://kauth.local">>,
    Aud = <<"kaptain-api">>,
    Now = erlang:system_time(second),
    Introspect = fun
        (<<"opaque-ok">>) ->
            {ok, #{<<"active">> => true, <<"iss">> => Iss, <<"sub">> => <<"svc-9">>, <<"aud">> => Aud, <<"exp">> => Now + 60, <<"principal_kind">> => <<"service">>}};
        (<<"opaque-revoked">>) ->
            {ok, #{<<"active">> => false}};
        (_) ->
            {error, timeout}
    end,
    ok = kylix_security:register_provider(authenticator, oauth2_introspect, kylix_oauth2),
    {ok, Handle} = kylix_security:start_provider(authenticator, oauth2_introspect, #{
        issuer => Iss, audience => Aud, mode => introspection, introspect_fn => Introspect
    }),
    {ok, P} = kylix_security:authenticate(Handle, #{kind => bearer, token => <<"opaque-ok">>}, #{}),
    service = P.kind,
    {error, invalid_credentials} = kylix_security:authenticate(Handle, #{kind => bearer, token => <<"opaque-revoked">>}, #{}),
    {error, unavailable} = kylix_security:authenticate(Handle, #{kind => bearer, token => <<"opaque-down">>}, #{}),
    %% Discovery validation
    {ok, _} = kylix_oauth2:validate_discovery(#{<<"issuer">> => Iss, <<"jwks_uri">> => <<"https://kauth.local/jwks">>}, Iss),
    {error, issuer_mismatch} = kylix_oauth2:validate_discovery(#{<<"issuer">> => <<"https://other">>, <<"jwks_uri">> => <<"https://other/jwks">>}, Iss),
    {error, invalid_endpoint} = kylix_oauth2:validate_discovery(#{<<"issuer">> => Iss, <<"jwks_uri">> => <<"http://evil.example/jwks">>}, Iss),
    {error, invalid_endpoint} = kylix_oauth2:validate_discovery(#{<<"issuer">> => Iss, <<"jwks_uri">> => <<"http://localhost.evil.com/jwks">>}, Iss),
    {error, invalid_endpoint} = kylix_oauth2:validate_discovery(#{<<"issuer">> => Iss, <<"jwks_uri">> => <<"http://127.0.0.1.evil.com/jwks">>}, Iss),
    {ok, _} = kylix_oauth2:validate_discovery(#{<<"issuer">> => Iss, <<"jwks_uri">> => <<"http://127.0.0.1:8443/jwks">>}, Iss),
    ok = kylix_security:stop_provider(Handle),
    ok.

-spec test_local_kdf_and_sessions() -> ok.
test_local_kdf_and_sessions() ->
    %% Distinct salts produce distinct hashes; verification succeeds/fails properly
    H1 = kylix_local_auth:hash_password(<<"CorrectHorse1!">>, 2000),
    H2 = kylix_local_auth:hash_password(<<"CorrectHorse1!">>, 2000),
    true = H1 =/= H2,
    true = kylix_local_auth:verify_password(<<"CorrectHorse1!">>, H1),
    false = kylix_local_auth:verify_password(<<"WrongPass1!">>, H1),
    {ok, State} = kylix_local_auth:init(#{issuer => <<"kylix:local">>, kdf_iterations => 2000}),
    {ok, AdminRec} = kylix_local_auth:bootstrap_admin(State, <<"admin">>, <<"AdminSecret99!">>, <<"Admin">>),
    <<"admin">> = maps:get(username, AdminRec),
    %% Second bootstrap rejected
    {error, already_exists} = kylix_local_auth:bootstrap_admin(State, <<"admin2">>, <<"AdminSecret99!">>, <<"Admin2">>),
    %% Login valid / invalid
    {ok, AdminP} = kylix_local_auth:verify_login(State, <<"admin">>, <<"AdminSecret99!">>),
    true = kylix_security:is_verified_principal(AdminP),
    {error, invalid_credentials} = kylix_local_auth:verify_login(State, <<"admin">>, <<"WrongPass99!">>),
    %% Opaque session lifecycle
    {ok, SessTok} = kylix_local_auth:create_session(State, <<"admin">>, default),
    {ok, SessP} = kylix_local_auth:verify_session(State, SessTok),
    true = kylix_security:same_subject(AdminP.subject, SessP.subject),
    ok = kylix_local_auth:revoke_session(State, SessTok),
    {error, invalid_credentials} = kylix_local_auth:verify_session(State, SessTok),
    ok = kylix_local_auth:close(State),
    ok.

-spec test_local_identity_manager() -> ok.
test_local_identity_manager() ->
    {ok, State} = kylix_local_auth:init(#{issuer => <<"kylix:local">>, kdf_iterations => 2000}),
    {ok, _} = kylix_local_auth:bootstrap_admin(State, <<"admin">>, <<"AdminSecret99!">>, <<"Admin">>),
    {ok, AdminP} = kylix_local_auth:verify_login(State, <<"admin">>, <<"AdminSecret99!">>),
    %% Admin creates regular user
    {ok, Alice} = kylix_local_auth:create_user(State, AdminP, #{
        username => <<"alice">>, password => <<"AlicePass99!">>, groups => [<<"dev">>], roles => [<<"reader">>]
    }),
    <<"alice">> = maps:get(username, Alice),
    {ok, AliceP} = kylix_local_auth:verify_login(State, <<"alice">>, <<"AlicePass99!">>),
    %% Non-admin cannot create users or escalate group membership
    {error, forbidden} = kylix_local_auth:create_user(State, AliceP, #{username => <<"mallory">>, password => <<"MalloryPass99!">>}),
    {error, forbidden} = kylix_local_auth:set_membership(State, AliceP, <<"alice">>, [<<"admins">>]),
    %% Admin updates membership and disables user (revoking sessions)
    ok = kylix_local_auth:set_membership(State, AdminP, <<"alice">>, [<<"dev">>, <<"loja">>]),
    {ok, #{items := Groups}} = kylix_local_auth:list_groups(State, #{}),
    true = length(Groups) >= 2,
    {ok, AliceSess} = kylix_local_auth:create_session(State, <<"alice">>, default),
    ok = kylix_local_auth:disable_user(State, AdminP, <<"alice">>),
    {error, invalid_credentials} = kylix_local_auth:verify_session(State, AliceSess),
    {error, invalid_credentials} = kylix_local_auth:verify_login(State, <<"alice">>, <<"AlicePass99!">>),
    ok = kylix_local_auth:close(State),
    ok.
