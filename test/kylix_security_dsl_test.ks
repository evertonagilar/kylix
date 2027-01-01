%% End-to-end compile-time and Flash runtime fail-closed tests for
%% Kylix Security DSL: -auth, -policy, and -route map (#200).
-module(kylix_security_dsl_test).

-auth(#{default => deny}).

-policy({notes_read, #{
    principals => [user, agent],
    permissions => ["notes:read"]
}}).

-policy({admin_write, #{
    principals => [user],
    roles => ["admin"],
    permissions => ["notes:write", "notes:delete"]
}}).

-policy({custom_owner, #{
    authenticated => true,
    authorize => check_owner
}}).

-policy({broken_authorizer, #{
    authenticated => true,
    authorize => crashing_authorizer
}}).

-policy({of_team, #{
    authorize => check_team
}}).

-route(#{path => "/healthz", methods => [get], handler => healthz, policy => public}).
-route(#{path => "/notes", methods => [get], handler => notes, policy => notes_read}).
-route(#{path => "/admin", methods => [post], handler => admin, policy => admin_write}).
-route(#{path => "/owned", methods => [get], handler => owned, policy => custom_owner}).
-route(#{path => "/broken", methods => [get], handler => broken, policy => broken_authorizer}).
-route(#{path => "/locked", methods => [get], handler => locked, policy => deny}).

-route(#{path => "/teams/<team>/notes/<int:number>", methods => [get], handler => team_notes, policy => of_team}).

-route(#{path => "/talk", methods => [socket], handler => talk, policy => notes_read}).

-before(track_before).
-errorhandler({403, refusal}).

-export([run/0, healthz/1, notes/1, admin/1, owned/1, broken/1, locked/1, team_notes/1, talk/1, refusal/1, track_before/1]).
-export([check_owner/1, check_team/1, crashing_authorizer/1]).
-export([init/1, close/1, capabilities/1, authenticate/3]).

%% ------------------------------------------------------------------
%% Handlers & hooks (with execution counter to prove zero execution on deny)
%% ------------------------------------------------------------------

-spec inc(atom()) -> integer().
inc(Key) ->
    ets:update_counter(kylix_sec_dsl_counters, Key, {2, 1}, {Key, 0}).

-spec count(atom()) -> non_neg_integer().
count(Key) ->
    case ets:lookup(kylix_sec_dsl_counters, Key) of
        [{_, N}] -> N;
        [] -> 0
    end.

-spec track_before(kylix_flash:request()) -> ok.
track_before(_Req) ->
    inc(before_runs),
    ok.

-spec healthz(kylix_flash:request()) -> binary().
healthz(_Req) ->
    inc(healthz_runs),
    <<"ok">>.

-spec notes(kylix_flash:request()) -> binary().
notes(Req) ->
    inc(notes_runs),
    P = Req.principal(),
    Subj = P.subject,
    <<"notes-for:", (Subj.id)/binary>>.

-spec admin(kylix_flash:request()) -> binary().
admin(_Req) ->
    inc(admin_runs),
    <<"admin-ok">>.

-spec owned(kylix_flash:request()) -> binary().
owned(_Req) ->
    inc(owned_runs),
    <<"owned-ok">>.

-spec broken(kylix_flash:request()) -> binary().
broken(_Req) ->
    inc(broken_runs),
    <<"never">>.

-spec locked(kylix_flash:request()) -> binary().
locked(_Req) ->
    inc(locked_runs),
    <<"never">>.

-spec check_owner(kylix_security:authorization_context()) -> kylix_security:decision().
check_owner(#{principal := #{subject := #{id := <<"owner-1">>}}}) ->
    allow;
check_owner(_) ->
    {deny, insufficient_permissions}.

%% By what the route read, the query and the kind of request
-spec check_team(kylix_security:authorization_context()) -> kylix_security:decision().
check_team(#{request := #{path := <<"/teams/", _/binary>>, args := #{team := <<"blue">>, number := 7}, query := #{"open" := "1"}, upgrade := false}}) ->
    count(team_closed) === 0 ? allow : {deny, policy_denied};
check_team(_) -> {deny, missing_permission}.

%% What stays open asks again, for who it is and for what they may do.
-spec team_notes(kylix_flash:request()) -> binary().
team_notes(#{still_in := StillIn}) ->
    Before = StillIn(),
    inc(team_closed),
    ~f"{{Before}} {{StillIn()}}".

-spec talk(kylix_flash:request()) -> {send, binary(), none}.
talk(Req) -> {send, Req.principal().subject.id, none}.

-spec refusal(kylix_flash:request()) -> kylix_flash:response().
refusal(#{denied := #{reason := Reason, principal := Principal}}) ->
    {403, #{"reason" => atom_to_binary(Reason), "who" => case Principal of none -> "nobody"; _ -> Principal.subject.id end}}.

-spec crashing_authorizer(kylix_security:authorization_context()) -> kylix_security:decision().
crashing_authorizer(_Ctx) ->
    error(authorizer_exploded).

%% ------------------------------------------------------------------
%% Mock Authenticator for runtime tests
%% ------------------------------------------------------------------

-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, #{atom() => kylix_security:sec_val()}}.
init(Opts) -> {ok, Opts}.

-spec close(#{atom() => kylix_security:sec_val()}) -> ok.
close(_) -> ok.

-spec capabilities(#{atom() => kylix_security:sec_val()}) -> kylix_security:provider_capabilities().
capabilities(_) -> #{bearer => true}.

-spec authenticate(#{atom() => kylix_security:sec_val()}, kylix_security:credential(), kylix_security:request_context()) ->
    kylix_security:authn_result().
authenticate(_, #{kind := bearer, token := <<"user-reader">>}, _) ->
    kylix_security:principal_from_claims(#{
        subject => kylix_security:subject("https://idp.test", "u-1"),
        kind => user,
        groups => ["users"],
        roles => ["reader"],
        permissions => ["notes:read"]
    }, #{provider => dsl_mock, source => "test"});
authenticate(_, #{kind := bearer, token := <<"user-admin">>}, _) ->
    kylix_security:principal_from_claims(#{
        subject => kylix_security:subject("https://idp.test", "owner-1"),
        kind => user,
        groups => ["admins"],
        roles => ["admin"],
        permissions => ["notes:read", "notes:write", "notes:delete"]
    }, #{provider => dsl_mock, source => "test"});
authenticate(_, #{kind := bearer, token := <<"service-tok">>}, _) ->
    kylix_security:principal_from_claims(#{
        subject => kylix_security:subject("https://idp.test", "svc-1"),
        kind => service,
        groups => [],
        roles => [],
        permissions => ["notes:read"]
    }, #{provider => dsl_mock, source => "test"});
authenticate(_, #{kind := bearer, token := <<"expired-tok">>}, _) ->
    {error, expired_credentials};
authenticate(_, #{kind := bearer, token := <<"idp-down">>}, _) ->
    {error, unavailable};
authenticate(_, #{kind := none}, _) ->
    {error, missing_credentials};
authenticate(_, _, _) ->
    {error, invalid_credentials}.

%% ------------------------------------------------------------------
%% Runner
%% ------------------------------------------------------------------

-spec run() -> no_return().
run() ->
    ets:new(kylix_sec_dsl_counters, [named_table, public, set]),
    Tests = [
        {"compile_time_dsl_diagnostics", fun test_compile_diagnostics/0},
        {"runtime_public_and_protected", fun test_runtime_enforcement/0},
        {"runtime_fail_closed_no_authenticator", fun test_no_authenticator/0},
        {"a_websocket_has_its_policy", fun test_websocket/0},
        {"semantic_facts_include_policy", fun test_semantic_facts/0}
    ],
    Results = [run_one(Name, Fun) || {Name, Fun} <- Tests],
    Failed = [R || {fail, _} = R <- Results],
    io:format("security-dsl: ~p/~p passed~n", [length(Tests) - length(Failed), length(Tests)]),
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

-spec call_wsgi(kylix_flash:application(), binary(), binary(), [{binary(), binary()}]) -> {binary(), [{binary(), binary()}], binary()}.
call_wsgi(Wsgi, Method, Path, Headers) ->
    %% By the server of kylix_flash, that checks the answer as the one of the network does.
    kylix_flash:request(Wsgi, Method, Path, Headers, <<>>).

-spec test_compile_diagnostics() -> ok.
test_compile_diagnostics() ->
    %% 1. Missing policy in protected module
    {error, _} = kylix_ks:string("-module(t1).\n-auth(#{default => deny}).\n-route({\"/x\", [get], x}).\n-export([x/1]).\n-spec x(kylix_flash:request()) -> binary().\nx(_) -> \"x\".\n", "t1.ks"),
    %% 2. Invalid principal_kind in -policy
    {error, _} = kylix_ks:string("-module(t2).\n-auth(#{default => deny}).\n-policy({p, #{principals => [servce]}}).\n-export([r/0]).\n-spec r() -> ok.\nr() -> ok.\n", "t2.ks"),
    %% 3. Unknown policy referenced by -route
    {error, _} = kylix_ks:string("-module(t3).\n-auth(#{default => deny}).\n-route(#{path => \"/x\", methods => [get], handler => x, policy => ghost}).\n-export([x/1]).\n-spec x(kylix_flash:request()) -> binary().\nx(_) -> \"x\".\n", "t3.ks"),
    %% 4. Reserved policy name public
    {error, _} = kylix_ks:string("-module(t4).\n-policy({public, #{authenticated => false}}).\n-export([r/0]).\n-spec r() -> ok.\nr() -> ok.\n", "t4.ks"),
    %% 5. Unknown key in -route map
    {error, _} = kylix_ks:string("-module(t5).\n-route(#{path => \"/x\", methods => [get], handler => x, policy => public, extra => 1}).\n-export([x/1]).\n-spec x(kylix_flash:request()) -> binary().\nx(_) -> \"x\".\n", "t5.ks"),
    %% 6. Unknown key in -policy map
    {error, _} = kylix_ks:string("-module(t6).\n-policy({p, #{bogus => true}}).\n-export([r/0]).\n-spec r() -> ok.\nr() -> ok.\n", "t6.ks"),
    %% 7. Invalid -auth default (not deny)
    {error, _} = kylix_ks:string("-module(t7).\n-auth(#{default => allow}).\n-export([r/0]).\n-spec r() -> ok.\nr() -> ok.\n", "t7.ks"),
    %% 8. Undefined local authorize callback
    {error, _} = kylix_ks:string("-module(t8).\n-policy({p, #{authorize => missing_cb}}).\n-export([r/0]).\n-spec r() -> ok.\nr() -> ok.\n", "t8.ks"),
    ok.

-spec test_runtime_enforcement() -> ok.
test_runtime_enforcement() ->
    ok = kylix_security:register_provider(authenticator, dsl_mock, ?MODULE),
    {ok, AuthnH} = kylix_security:start_provider(authenticator, dsl_mock, #{}),
    Wsgi = kylix_flash:wsgi(?MODULE, #{authenticator => AuthnH}),
    %% 1. Public route succeeds without credentials
    {<<"200 OK">>, _, <<"ok">>} = call_wsgi(Wsgi, <<"GET">>, <<"/healthz">>, []),
    1 = count(healthz_runs),
    1 = count(before_runs),
    %% 2. Protected route without credentials -> 401; neither -before nor handler runs!
    {<<"401 Unauthorized">>, Hs401, _} = call_wsgi(Wsgi, <<"GET">>, <<"/notes">>, []),
    true = lists:keymember("www-authenticate", 1, Hs401),
    0 = count(notes_runs),
    1 = count(before_runs),
    %% 3. Protected route with expired / invalid token -> 401
    {<<"401 Unauthorized">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/notes">>, [{<<"authorization">>, <<"Bearer expired-tok">>}]),
    {<<"401 Unauthorized">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/notes">>, [{<<"authorization">>, <<"Bearer bogus">>}]),
    0 = count(notes_runs),
    %% 4. IdP unavailable -> 503 fail-closed
    {<<"503 Service Unavailable">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/notes">>, [{<<"authorization">>, <<"Bearer idp-down">>}]),
    0 = count(notes_runs),
    %% 5. Valid reader user -> 200 and Req.principal() works
    {<<"200 OK">>, _, <<"notes-for:u-1">>} = call_wsgi(Wsgi, <<"GET">>, <<"/notes">>, [{<<"authorization">>, <<"Bearer user-reader">>}]),
    1 = count(notes_runs),
    2 = count(before_runs),
    %% 6. Wrong principal kind (service not in [user, agent]) -> 403; handler does NOT run
    {<<"403 Forbidden">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/notes">>, [{<<"authorization">>, <<"Bearer service-tok">>}]),
    1 = count(notes_runs),
    %% 7. Missing role/permission on /admin -> 403; handler does NOT run
    {<<"403 Forbidden">>, _, _} = call_wsgi(Wsgi, <<"POST">>, <<"/admin">>, [{<<"authorization">>, <<"Bearer user-reader">>}]),
    0 = count(admin_runs),
    %% 8. Admin user passes /admin -> 200
    {<<"200 OK">>, _, <<"admin-ok">>} = call_wsgi(Wsgi, <<"POST">>, <<"/admin">>, [{<<"authorization">>, <<"Bearer user-admin">>}]),
    1 = count(admin_runs),
    %% 9. Custom authorizer: non-owner -> 403, owner -> 200
    {<<"403 Forbidden">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/owned">>, [{<<"authorization">>, <<"Bearer user-reader">>}]),
    0 = count(owned_runs),
    {<<"200 OK">>, _, <<"owned-ok">>} = call_wsgi(Wsgi, <<"GET">>, <<"/owned">>, [{<<"authorization">>, <<"Bearer user-admin">>}]),
    1 = count(owned_runs),
    %% 10. Crashing authorizer -> 503 fail-closed; handler NEVER executes
    {<<"503 Service Unavailable">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/broken">>, [{<<"authorization">>, <<"Bearer user-admin">>}]),
    0 = count(broken_runs),
    %% 11. Explicit policy => deny -> 403; handler NEVER executes even for admin
    {<<"403 Forbidden">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/locked">>, [{<<"authorization">>, <<"Bearer user-admin">>}]),
    0 = count(locked_runs),
    %% 12. OPTIONS on protected route must NOT leak Allow header (fail-closed 403)
    {<<"403 Forbidden">>, _, _} = call_wsgi(Wsgi, <<"OPTIONS">>, <<"/notes">>, []),
    %% 13. OPTIONS on public route still returns 200 OK
    {<<"200 OK">>, _, _} = call_wsgi(Wsgi, <<"OPTIONS">>, <<"/healthz">>, []),
    %% 14. The authorizer sees the arguments of the route and the query, and a stream ends with the permission
    Reader = [{<<"authorization">>, <<"Bearer user-reader">>}],
    {<<"200 OK">>, _, <<"true false">>} = call_wsgi(Wsgi, <<"GET">>, <<"/teams/blue/notes/7?open=1">>, Reader),
    %% 15. A refusal has the page of the application, with the reason and who it was
    {<<"403 Forbidden">>, Hs403, Refusal} = call_wsgi(Wsgi, <<"GET">>, <<"/teams/red/notes/7?open=1">>, Reader),
    #{"reason" := "missing_permission", "who" := "u-1"} = json:decode(Refusal),
    [<<"application/json", _/binary>>] = [V || {N, V} <- Hs403, string:lowercase(N) === "content-type"],
    {<<"403 Forbidden">>, _, Locked} = call_wsgi(Wsgi, <<"GET">>, <<"/locked">>, Reader),
    #{"reason" := "policy_denied", "who" := "nobody"} = json:decode(Locked),
    ok = kylix_security:stop_provider(AuthnH),
    ok.

-spec test_no_authenticator() -> ok.
test_no_authenticator() ->
    %% Protected app with no authenticator configured must fail-closed (503) on protected routes
    Wsgi = kylix_flash:wsgi(?MODULE, #{}),
    {<<"200 OK">>, _, <<"ok">>} = call_wsgi(Wsgi, <<"GET">>, <<"/healthz">>, []),
    {<<"503 Service Unavailable">>, _, _} = call_wsgi(Wsgi, <<"GET">>, <<"/notes">>, [{<<"authorization">>, <<"Bearer user-reader">>}]),
    ok.

%% By the network: a test without it does not open a WebSocket.
-spec test_websocket() -> ok.
test_websocket() ->
    ok = kylix_security:register_provider(authenticator, dsl_mock, ?MODULE),
    {ok, AuthnH} = kylix_security:start_provider(authenticator, dsl_mock, #{}),
    {ok, Port} = kylix_flash:run(?MODULE, #{name => dsl_socket, port => 0, ip => {127, 0, 0, 1}, authenticator => AuthnH}),
    Opened = fun(Token) ->
        {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
        ok = gen_tcp:send(S, ["GET /talk HTTP/1.1\r\nhost: localhost\r\nconnection: upgrade\r\nupgrade: websocket\r\nsec-websocket-version: 13\r\nsec-websocket-key: dGhlIHNhbXBsZSBub25jZQ==\r\n",
            [["authorization: Bearer ", Token, "\r\n"] || Token =/= none], "\r\n"]),
        <<"HTTP/1.1 ", Code:3/binary, _/binary>> = All = received(S, ""),
        ok = gen_tcp:close(S),
        {Code, All}
    end,
    {"101", Hello} = Opened("user-reader"),
    true = binary:match(Hello, <<129, 3, "u-1">>) =/= nomatch,
    ["401", "401", "403", "503"] = [element(1, Opened(T)) || T <- [none, "bogus", "service-tok", "idp-down"]],
    ok = kylix_flash:stop(dsl_socket),
    kylix_security:stop_provider(AuthnH).

%% What comes until it is quiet
-spec received(gen_tcp:socket(), binary()) -> binary().
received(S, Before) -> case gen_tcp:recv(S, 0, 300) of {ok, Data} -> received(S, <<Before/binary, Data/binary>>); {error, _} -> Before end.

-spec test_semantic_facts() -> ok.
test_semantic_facts() ->
    Src = "-module(t_facts).\n-auth(#{default => deny}).\n-policy({p1, #{authenticated => true}}).\n-route(#{path => \"/pub\", methods => [get], handler => pub, policy => public}).\n-route(#{path => \"/priv\", methods => [get], handler => priv, policy => p1}).\n-export([pub/1, priv/1]).\n-spec pub(kylix_flash:request()) -> binary().\npub(_) -> \"ok\".\n-spec priv(kylix_flash:request()) -> binary().\npriv(_) -> \"ok\".\n",
    {ok, Facts} = kylix_ks:facts_string(Src, "t_facts.ks"),
    Routes = maps:get(routes, Facts),
    2 = length(Routes),
    [R1, R2] = Routes,
    public = maps:get(policy, R1),
    p1 = maps:get(policy, R2),
    ok.
