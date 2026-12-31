%% Tests for the local provider of Kylix Security, kylix_local_auth (#203). kylix_oauth2_test has the ones of oauth2.
-module(kylix_security_providers_test).

-export([run/0]).

-spec run() -> no_return().
run() ->
    Tests = [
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
