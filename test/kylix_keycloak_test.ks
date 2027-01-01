%% The authenticator oauth2 (#201) with a real Keycloak, that `make test-keycloak` starts for this test and throws away.
%% The realm, the clients and the user are made here, by its API of administration. Nothing here is of a real place.
-module(kylix_keycloak_test).
-use_helper([kylix_request]).
-export([run/1, who_am_i/1]).

-auth(#{default => deny}).
-policy({signed, #{authenticated => true}}).
-route(#{path => "/who", methods => [get], handler => who_am_i, policy => signed}).

-define(AUDIENCE, "loja-api").

-type json() :: kylix_jwt:json().

-spec run(Base :: binary()) -> no_return().
run(Base) ->
    {ok, _} = application:ensure_all_started([inets, ssl]),
    ok = logger:set_primary_config(level, none),
    ok = up(Base, 120),
    Admin = admin(Base),
    ok = realm(Base, Admin, "loja"),
    ok = realm(Base, Admin, "other"),
    Issuer = <<Base/binary, "/realms/loja">>,
    Tests = [
        {"the token of a user, with groups and roles", () -> user(Base, Issuer)},
        {"the token of a service", () -> service(Base, Issuer)},
        {"what is refused", () -> refused(Base, Issuer)},
        {"a new key of the realm", () -> rotation(Base, Admin, Issuer)},
        {"introspection and the end of the session", () -> introspection(Base, Issuer)},
        {"who manages the users and the groups (kaptain#36)", () -> management(Base, Admin, Issuer)},
        {"a browser, by its page of login (#202)", () -> browser(Issuer)}
    ],
    Failed = [N || {N, F} <- Tests, not passed(N, F)],
    io:format("keycloak: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(Failed === [] ? 0 : 1).

-spec passed(binary(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() of ok -> io:format("  ok ~ts~n", [Name]), true
    catch C:R:Stack -> io:format("FAIL ~ts: ~p:~0p~n~p~n", [Name, C, R, lists:sublist(Stack, 4)]), false
    end.

-spec options(binary()) -> #{atom() => kylix_security:sec_val()}.
options(Issuer) ->
    #{issuer => Issuer, audience => ?AUDIENCE, roles_claim => "realm_access.roles", role_map => #{"operator" => "operator"}, permissions_claim => "scope",
      client_kinds => #{"backup" => service}, wait => 0}.

-spec user(binary(), binary()) -> ok.
user(Base, Issuer) ->
    {ok, State} = kylix_oauth2:init(options(Issuer)),
    {ok, P} = who(State, access(of_user(Base, "loja"))),
    #{kind := user, groups := ["/devops"], roles := ["operator"], display_name := "ana", subject := #{issuer := Issuer}, permissions := Scopes} = P,
    true = "profile" in Scopes,
    kylix_oauth2:close(State).

-spec service(binary(), binary()) -> ok.
service(Base, Issuer) ->
    {ok, State} = kylix_oauth2:init(options(Issuer)),
    {ok, #{kind := service, attributes := #{"client_id" := "backup"}}} = who(State, access(of_client(Base, "loja"))),
    kylix_oauth2:close(State).

-spec refused(binary(), binary()) -> ok.
refused(Base, Issuer) ->
    {ok, State} = kylix_oauth2:init(options(Issuer)),
    #{"id_token" := Id, "refresh_token" := Refresh} = Tokens = of_user(Base, "loja"),
    {error, invalid_credentials} = who(State, Id),
    {error, invalid_credentials} = who(State, Refresh),
    %% The other realm has other keys: its name is not even read.
    {error, invalid_credentials} = who(State, access(of_user(Base, "other"))),
    {ok, Elsewhere} = kylix_oauth2:init((options(Issuer))#{audience => "another-api"}),
    {error, audience_mismatch} = who(Elsewhere, access(Tokens)),
    {ok, Few} = kylix_oauth2:init((options(Issuer))#{allowed_clients => ["backup"]}),
    {error, invalid_credentials} = who(Few, access(Tokens)),
    %% The same server by another name says that it is of the first one, when its name is fixed; here it follows who asks.
    {ok, Renamed} = kylix_oauth2:init(options(binary:replace(Issuer, "127.0.0.1", "localhost"))),
    {error, issuer_mismatch} = who(Renamed, access(Tokens)),
    [ok = kylix_oauth2:close(S) || S <- [State, Elsewhere, Few, Renamed]],
    ok.

%% The credential of the program is a client of the realm, with the roles of realm-management that it needs.
-spec management(binary(), binary(), binary()) -> ok.
management(Base, Admin, Issuer) ->
    Section = fun(Id, More) -> #{"authentication" => #{"provider" => "oauth2", "issuer" => Issuer}, "identity-management" => maps:merge(#{"provider" => "keycloak", "client-id" => Id, "client-secret" => <<"secret-of-the-", Id/binary>>}, More)} end,
    ok = may(Base, Admin, "manager", ["view-users", "query-groups", "manage-users"]),
    ok = may(Base, Admin, "reader", ["view-users", "query-groups"]),
    {ok, #{module := M, state := S, capabilities := #{read_users := true, write_users := true, read_groups := true, write_groups := false}}} = kylix_auth:manager(Section("manager", #{})),
    {ok, #{state := Reader, capabilities := #{read_users := true, write_users := false}}} = kylix_auth:manager(Section("reader", #{"group-names" => "name"})),
    {error, {invalid_option, "identity-management.client-secret"}} = kylix_auth:manager(Section("manager", #{"client-secret" => "wrong"})),
    {error, {missing_option, "identity-management.client-id"}} = kylix_auth:manager(#{"authentication" => #{"issuer" => Issuer}, "identity-management" => #{"provider" => "keycloak"}}),
    {error, {unknown_option, "identity-management.password"}} = kylix_auth:manager(Section("manager", #{"password" => "x"})),
    {error, {unknown_provider, "scim"}} = kylix_auth:manager(Section("manager", #{"provider" => "scim"})),
    none = kylix_auth:manager(#{"authentication" => #{"provider" => "oauth2"}}),
    Caller = #{subject => #{issuer => "test", id => "root"}, kind => user, groups => [], roles => [], permissions => []},

    %% The id of the record is the sub of the tokens
    {ok, #{items := [#{id := AnaId, username := "ana", display_name := "Ana Teste", enabled := true}], has_more := false}} = M:list_users(S, #{name => "ana"}),
    {ok, #{claims := #{"sub" := AnaId}}} = kylix_jwt:decode(access(of_user(Base, "loja"))),
    {ok, #{groups := ["/devops"]}} = M:get_user(S, AnaId),
    {ok, #{groups := ["devops"]}} = M:get_user(Reader, AnaId),
    {ok, #{items := []}} = M:list_users(S, #{name => "an"}),
    {error, not_found} = M:get_user(S, "../../loja"),
    {error, not_found} = M:get_user(S, "no-such-id"),

    {error, forbidden} = M:create_user(Reader, Caller, #{username => "rui"}),
    {error, invalid_argument} = M:create_user(S, Caller, #{username => "rui", password => "x"}),
    {ok, #{id := RuiId, username := "rui", display_name := "Rui", enabled := true}} = M:create_user(S, Caller, #{username => "rui", first_name => "Rui", email => "rui@example.com"}),
    {error, already_exists} = M:create_user(S, Caller, #{username => "rui"}),
    %% It has no password until it chooses one.
    {200, #{"requiredActions" := ["UPDATE_PASSWORD"]}} = call(get, <<Base/binary, "/admin/realms/loja/users/", RuiId/binary>>, Admin, none),
    {ok, #{items := [_], has_more := true}} = M:list_users(S, #{limit => 1}),
    {ok, #{items := [_], has_more := false}} = M:list_users(S, #{limit => 1, offset => 1}),

    {error, forbidden} = M:disable_user(Reader, Caller, RuiId),
    ok = M:disable_user(S, Caller, RuiId),
    ok = M:disable_user(S, Caller, RuiId),
    {200, #{"enabled" := false, "email" := "rui@example.com", "firstName" := "Rui"}} = call(get, <<Base/binary, "/admin/realms/loja/users/", RuiId/binary>>, Admin, none),

    {ok, #{items := [#{name := "/devops"}]}} = M:list_groups(S, #{}),
    {ok, #{items := [#{name := "/devops/night"}]}} = M:list_groups(S, #{filter => "NIGHT"}),
    {ok, #{items := [#{name := "/devops/night"}]}} = M:list_groups(S, #{name => "/devops/night"}),
    {ok, #{items := [#{name := "night"}]}} = M:list_groups(Reader, #{name => "night"}),
    {ok, #{items := []}} = M:list_groups(S, #{name => "night"}),
    [ok = M:close(State) || State <- [S, Reader]],
    ok.

%% A client with a service account, and its roles
-spec may(binary(), binary(), binary(), [binary()]) -> ok.
may(Base, Admin, Id, Roles) ->
    Realm = <<Base/binary, "/admin/realms/loja">>,
    {201, _} = call(post, <<Realm/binary, "/clients">>, Admin, #{"clientId" => Id, "secret" => <<"secret-of-the-", Id/binary>>, "serviceAccountsEnabled" => true, "standardFlowEnabled" => false}),
    One = fun(Name) -> {200, [#{"id" := Found}]} = call(get, <<Realm/binary, "/clients?clientId=", Name/binary>>, Admin, none), Found end,
    {Client, Management} = {One(Id), One("realm-management")},
    {200, #{"id" := Account}} = call(get, <<Realm/binary, "/clients/", Client/binary, "/service-account-user">>, Admin, none),
    Found = [element(2, {200, _} = call(get, <<Realm/binary, "/clients/", Management/binary, "/roles/", R/binary>>, Admin, none)) || R <- Roles],
    {204, _} = call(post, <<Realm/binary, "/users/", Account/binary, "/role-mappings/clients/", Management/binary>>, Admin, Found),
    ok.

-spec rotation(binary(), binary(), binary()) -> ok.
rotation(Base, Admin, Issuer) ->
    {ok, State} = kylix_oauth2:init(options(Issuer)),
    Before = access(of_user(Base, "loja")),
    {ok, _} = who(State, Before),
    #{"id" := Realm} = got(call(get, <<Base/binary, "/admin/realms/loja">>, Admin, none)),
    {201, _} = call(post, <<Base/binary, "/admin/realms/loja/components">>, Admin, #{"name" => "new-key", "providerId" => "rsa-generated", "providerType" => "org.keycloak.keys.KeyProvider",
        "parentId" => Realm, "config" => #{"priority" => ["1000"], "active" => ["true"], "enabled" => ["true"], "algorithm" => ["RS256"], "keySize" => ["2048"]}}),
    After = access(of_user(Base, "loja")),
    true = kid(Before) !== kid(After),
    {ok, _} = who(State, After),
    %% The old key is still in the set: its tokens are good until they expire.
    {ok, _} = who(State, Before),
    kylix_oauth2:close(State).

-spec introspection(binary(), binary()) -> ok.
introspection(Base, Issuer) ->
    Options = maps:merge(options(Issuer), #{token_validation => introspection, client_id => "loja-api", client_secret => "secret-of-the-api"}),
    {ok, State} = kylix_oauth2:init(Options),
    #{"refresh_token" := Refresh} = Tokens = of_user(Base, "loja"),
    {ok, #{groups := ["/devops"], roles := ["operator"], display_name := "ana"}} = who(State, access(Tokens)),
    {error, invalid_credentials} = who(State, "not-a-token"),
    {ok, Local} = kylix_oauth2:init(options(Issuer)),
    {ok, Kept} = kylix_oauth2:init(Options#{introspection_cache => 60}),
    Time = fun(S) -> {ok, _} = who(S, access(Tokens)), {T, _} = timer:tc(fun() -> [{ok, _} = who(S, access(Tokens)) || _ <- lists:seq(1, 100)] end), T div 100 end,
    io:format("  one token: ~w us by its signature, ~w us by introspection, ~w us by introspection with cache~n", [Time(Local), Time(State), Time(Kept)]),
    [ok = kylix_oauth2:close(S) || S <- [Local, Kept]],
    {ok, Wrong} = kylix_oauth2:init(Options#{client_secret => "wrong"}),
    {error, unavailable} = who(Wrong, access(Tokens)),
    {204, _} = form(<<Issuer/binary, "/protocol/openid-connect/logout">>, [{"client_id", "web"}, {"client_secret", "secret-of-the-web"}, {"refresh_token", Refresh}]),
    {error, invalid_credentials} = who(State, access(Tokens)),
    ok = kylix_oauth2:close(Wrong),
    kylix_oauth2:close(State).

%% ------------------------------------------------------------------
%% A person with a browser: the page of Keycloak is filled in as a browser would do it
%% ------------------------------------------------------------------

-type jar() :: #{binary() => binary()}.

-spec who_am_i(kylix_flash:request()) -> binary().
who_am_i(Req) -> Req.principal().display_name.

-spec browser(binary()) -> ok.
browser(Issuer) ->
    Back = "http://127.0.0.1:18099/auth/callback",
    {ok, Provider} = kylix_auth:start(#{"authentication" => #{"provider" => "oauth2", "issuer" => Issuer, "audience" => ?AUDIENCE, "browser-login" => "oidc",
        "client-id" => "web", "client-secret" => "secret-of-the-web", "redirect-uri" => Back}}),
    Wsgi = kylix_flash:wsgi(?MODULE, #{authenticator => Provider}),
    {303, _, #{"location" := "/auth/login?next=%2Fwho"}} = here(Wsgi, "GET", "/who", #{}),
    {303, Jar, #{"location" := To}} = here(Wsgi, "GET", "/auth/login?next=/who", #{}),
    {200, There, _, Page} = there(get, To, #{}, ""),
    {match, [Action]} = re:run(Page, "action=\"([^\"]+)\"", [{capture, all_but_first, binary}]),
    {302, There2, #{"location" := <<"http://127.0.0.1:18099", Path/binary>>}, _} = there(post, binary:replace(Action, "&amp;", "&", [global]), There, "username=ana&password=password-of-ana"),
    {303, In, #{"location" := "/who"}} = here(Wsgi, "GET", Path, Jar),
    {200, _, #{body := "ana"}} = here(Wsgi, "GET", "/who", In),
    {400, _, _} = here(Wsgi, "GET", Path, Jar),
    %% The person is still in there: the second login does not ask for the password.
    {303, Jar2, #{"location" := To2}} = here(Wsgi, "GET", "/auth/login", #{}),
    {302, _, #{"location" := <<"http://127.0.0.1:18099", Path2/binary>>}, _} = there(get, To2, There2, ""),
    {303, In2, _} = here(Wsgi, "GET", Path2, Jar2),
    {303, Out, #{"location" := Leave}} = here(Wsgi, "POST", "/auth/logout", In2),
    0 = map_size(Out),
    {303, _, _} = here(Wsgi, "GET", "/who", In2),
    {Left, _, _, _} = there(get, Leave, There2, ""),
    true = Left < 400,
    %% And after leaving there it asks again.
    {303, _, #{"location" := To3}} = here(Wsgi, "GET", "/auth/login", #{}),
    {200, _, _, _} = there(get, To3, There2, ""),
    kylix_auth:stop(Provider).

-spec here(kylix_flash:application(), binary(), binary(), jar()) -> {100..599, jar(), #{binary() | atom() => binary()}}.
here(Wsgi, Method, Path, Jar) ->
    Headers = [{"cookie", cookies(Jar)}, {"accept", "text/html"}, {"sec-fetch-site", "same-origin"}],
    {<<Code:3/binary, _/binary>>, Got, Body} = kylix_flash:request(Wsgi, Method, Path, Headers, ""),
    Pairs = [{string:lowercase(iolist_to_binary(N)), iolist_to_binary(V)} || {N, V} <- Got],
    {binary_to_integer(Code), kept(Pairs, Jar), (maps:from_list(Pairs))#{body => Body}}.

-spec there(get | post, binary(), jar(), binary()) -> {100..599, jar(), #{binary() => binary()}, binary()}.
there(Method, Url, Jar, Form) ->
    Headers = [{~s"cookie", (cookies(Jar)).to_charlist()}],
    Request = Method === get ? {Url.to_charlist(), Headers} : {Url.to_charlist(), Headers, ~s"application/x-www-form-urlencoded", Form},
    {ok, {{_, Status, _}, Got, Body}} = httpc:request(Method, Request, [{autoredirect, false}, {timeout, 30000}], [{body_format, binary}]),
    Pairs = [{list_to_binary(N), list_to_binary(V)} || {N, V} <- Got],
    {Status, kept(Pairs, Jar), maps:from_list(Pairs), Body}.

-spec cookies(jar()) -> binary().
cookies(Jar) -> iolist_to_binary(lists:join("; ", [[N, "=", V] || N := V <- Jar])).

-spec kept([{binary(), binary()}], jar()) -> jar().
kept(Pairs, Jar) ->
    lists:foldl(fun
        ({"set-cookie", Cookie}, J) ->
            [Pair | Rest] = binary:split(Cookie, [";", "; "], [global]),
            [Name, Value] = binary:split(Pair, "="),
            [M || M <- Rest, string:lowercase(M) === "max-age=0"] === [] ? J#{Name => Value} : maps:remove(Name, J);
        (_, J) -> J
    end, Jar, Pairs).

%% ------------------------------------------------------------------
%% Keycloak
%% ------------------------------------------------------------------

-spec who(kylix_oauth2:state(), binary()) -> kylix_security:authn_result().
who(State, Token) -> kylix_oauth2:authenticate(State, #{kind => bearer, token => Token}, #{}).

-spec access(#{binary() => json()}) -> binary().
access(#{"access_token" := Token}) when is_binary(Token) -> Token.

-spec kid(binary()) -> json().
kid(Token) -> {ok, #{header := #{"kid" := Kid}}} = kylix_jwt:decode(Token), Kid.

-spec up(binary(), non_neg_integer()) -> ok.
up(Base, Left) when Left > 0 ->
    case call(get, <<Base/binary, "/realms/master">>, none, none) of
        {200, _} -> ok;
        _ -> timer:sleep(1000), up(Base, Left - 1)
    end.

-spec admin(binary()) -> binary().
admin(Base) ->
    {200, Tokens} = form(<<Base/binary, "/realms/master/protocol/openid-connect/token">>, [{"grant_type", "password"}, {"client_id", "admin-cli"}, {"username", "admin"}, {"password", "admin"}]),
    access(Tokens).

%% web: where people come in. loja-api: this program, that asks about tokens. backup: a service.
-spec realm(binary(), binary(), binary()) -> ok.
realm(Base, Admin, Name) ->
    _ = call(delete, <<Base/binary, "/admin/realms/", Name/binary>>, Admin, none),
    Mapper = fun(N, Type, Config) -> #{"name" => N, "protocol" => "openid-connect", "protocolMapper" => Type, "config" => Config#{"access.token.claim" => "true", "introspection.token.claim" => "true"}} end,
    Mappers = [Mapper("audience", "oidc-audience-mapper", #{"included.client.audience" => ?AUDIENCE}),
        Mapper("groups", "oidc-group-membership-mapper", #{"claim.name" => "groups", "full.path" => "true"})],
    Client = fun(Id, Secret, More) -> maps:merge(#{"clientId" => Id, "secret" => Secret, "publicClient" => false, "protocolMappers" => Mappers, "standardFlowEnabled" => false}, More) end,
    {201, _} = call(post, <<Base/binary, "/admin/realms">>, Admin, #{
        "realm" => Name, "enabled" => true, "sslRequired" => "none",
        "roles" => #{"realm" => [#{"name" => "operator"}]},
        "groups" => [#{"name" => "devops", "subGroups" => [#{"name" => "night"}]}],
        "clients" => [
            Client(?AUDIENCE, "secret-of-the-api", #{}),
            Client("web", "secret-of-the-web", #{"directAccessGrantsEnabled" => true, "standardFlowEnabled" => true, "redirectUris" => ["http://127.0.0.1:*"]}),
            Client("backup", "secret-of-the-backup", #{"serviceAccountsEnabled" => true})],
        "users" => [#{"username" => "ana", "enabled" => true, "email" => "ana@example.com", "emailVerified" => true, "firstName" => "Ana", "lastName" => "Teste",
            "credentials" => [#{"type" => "password", "value" => "password-of-ana"}], "realmRoles" => ["operator"], "groups" => ["/devops"]}]}),
    ok.

%% With the password, only to have a token of a user without a browser. The provider does not know this way.
-spec of_user(binary(), binary()) -> #{binary() => json()}.
of_user(Base, Realm) ->
    got(form(<<Base/binary, "/realms/", Realm/binary, "/protocol/openid-connect/token">>,
        [{"grant_type", "password"}, {"client_id", "web"}, {"client_secret", "secret-of-the-web"}, {"username", "ana"}, {"password", "password-of-ana"}, {"scope", "openid"}])).

-spec of_client(binary(), binary()) -> #{binary() => json()}.
of_client(Base, Realm) ->
    got(form(<<Base/binary, "/realms/", Realm/binary, "/protocol/openid-connect/token">>, [{"grant_type", "client_credentials"}, {"client_id", "backup"}, {"client_secret", "secret-of-the-backup"}])).

-spec got({integer(), json()}) -> #{binary() => json()}.
got({200, #{} = Json}) -> Json.

-spec form(binary(), [{binary(), binary()}]) -> {integer(), json()}.
form(Url, Fields) -> sent(post, {Url.to_charlist(), [], ~s"application/x-www-form-urlencoded", iolist_to_binary(uri_string:compose_query(Fields))}).

-spec call(get | post | delete, binary(), binary() | none, json() | none) -> {integer(), json()}.
call(Method, Url, Token, Body) ->
    Headers = [{~s"authorization", (<<"Bearer ", T/binary>>).to_charlist()} || T <- [Token], T !== none],
    sent(Method, Body === none ? {Url.to_charlist(), Headers} : {Url.to_charlist(), Headers, ~s"application/json", iolist_to_binary(json:encode(Body))}).

-spec sent(get | post | delete, {charlist(), [{charlist(), charlist()}]} | {charlist(), [{charlist(), charlist()}], charlist(), binary()}) -> {integer(), json()}.
sent(Method, Request) ->
    case httpc:request(Method, Request, [{timeout, 30000}], [{body_format, binary}]) of
        {ok, {{_, Status, _}, _, Body}} -> {Status, try json:decode(Body) catch error:_ -> null end};
        {error, _} -> {0, null}
    end.
