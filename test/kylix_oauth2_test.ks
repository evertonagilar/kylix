%% The authenticator oauth2 (#201) against a server of this test, by HTTP and by TLS, with keys and tokens made here.
-module(kylix_oauth2_test).
-export([run/0]).

-include_lib("public_key/include/public_key.hrl").

-define(AUDIENCE, "loja-api").
-define(SECRET, "a secret of the test with 32 bytes or more").

-type reply() :: {100..599, kylix_jwt:json()} | {100..599, kylix_jwt:json(), Wait :: non_neg_integer()} | {redirect, binary()}.
-type server() :: #{url := binary(), table := ets:table(), pid := pid()}.

-spec run() -> no_return().
run() ->
    ok = logger:set_primary_config(level, none),
    Tests = [
        {"signatures of each algorithm", fun signatures/0},
        {"tokens that are not good", fun refused/0},
        {"keys of a set", fun key_sets/0},
        {"options", fun options/0},
        {"options of a file", fun of_a_file/0},
        {"claims to a principal", fun claims/0},
        {"discovery", fun discovery/0},
        {"rotation of the keys", fun rotation/0},
        {"a server that stops", fun server_down/0},
        {"many tokens, one request", fun together/0},
        {"introspection", fun introspection/0},
        {"cache of the introspection", fun introspection_cache/0},
        {"certificates", fun certificates/0},
        {"limits of the answers", fun limits/0}
    ],
    Failed = [N || {N, F} <- Tests, not passed(N, F)],
    io:format("oauth2: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(Failed === [] ? 0 : 1).

-spec passed(binary(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() of ok -> true
    catch C:R:Stack -> io:format("FAIL ~ts: ~p:~0p~n~p~n", [Name, C, R, lists:sublist(Stack, 4)]), false
    end.

%% ------------------------------------------------------------------
%% Without a server
%% ------------------------------------------------------------------

-spec signatures() -> ok.
signatures() ->
    {Rsa, Ec} = {rsa(), ec()},
    Set = #{"keys" => [kylix_jwt:public_jwk(Rsa, "r"), maps:remove("alg", kylix_jwt:public_jwk(Rsa, "any")), kylix_jwt:public_jwk(Ec, "e")]},
    {ok, State} = kylix_oauth2:init(#{issuer => "https://i", audience => ?AUDIENCE, jwks => Set}),
    Good = good("https://i"),
    Is = fun(Alg, Key, Kid) -> verdict(State, kylix_jwt:sign(Alg, Good, Key, #{"kid" => Kid})) end,
    ok = Is("RS256", Rsa, "r"),
    ok = Is("PS256", Rsa, "any"),
    ok = Is("ES256", Ec, "e"),
    %% The set lets this key be used only with RS256.
    invalid_credentials = Is("PS256", Rsa, "r"),
    %% The name of one key and the signature of another
    invalid_credentials = Is("ES256", Ec, "r"),
    invalid_credentials = Is("RS256", rsa(), "r"),
    invalid_credentials = Is("ES256", ec(), "e"),
    {ok, Shared} = kylix_oauth2:init(#{issuer => "https://i", audience => ?AUDIENCE, hs256_secret => ?SECRET}),
    ok = verdict(Shared, kylix_jwt:sign("HS256", Good, ?SECRET, #{})),
    ok = verdict(Shared, kylix_jwt:sign("HS256", Good, ?SECRET, #{"kid" => "any-name"})),
    invalid_credentials = verdict(Shared, kylix_jwt:sign("HS256", Good, <<?SECRET/binary, "x">>, #{})),
    %% The public key as if it were the secret
    #{"n" := N} = kylix_jwt:public_jwk(Rsa, "r"),
    invalid_credentials = verdict(State, kylix_jwt:sign("HS256", Good, N, #{"kid" => "r"})),
    ok.

-spec refused() -> ok.
refused() ->
    Key = ec(),
    {ok, State} = kylix_oauth2:init(#{issuer => "https://i", audience => [?AUDIENCE, "other-of-ours"], jwks => #{"keys" => [kylix_jwt:public_jwk(Key, "e")]}, allowed_clients => ["web", "cli"]}),
    Now = erlang:system_time(second),
    Good = (good("https://i"))#{"azp" => "web"},
    With = fun(Claims, Header) -> verdict(State, kylix_jwt:sign("ES256", maps:merge(Good, Claims), Key, maps:merge(#{"kid" => "e"}, Header))) end,
    Without = fun(Name) -> verdict(State, kylix_jwt:sign("ES256", maps:remove(Name, Good), Key, #{"kid" => "e"})) end,
    Accepted = [{#{}, #{}}, {#{"aud" => ["x", "other-of-ours"]}, #{}}, {#{"exp" => Now + 0.5}, #{}}, {#{"exp" => Now - 30}, #{}}, {#{"nbf" => Now + 30}, #{}},
        {#{}, #{"typ" => "at+jwt"}}, {#{}, #{"typ" => "application/AT+JWT"}}, {#{"typ" => "Bearer"}, #{}}, {#{"client_id" => "cli"}, #{}}],
    [ok = With(C, H) || {C, H} <- Accepted],
    Refused = [
        {issuer_mismatch, #{"iss" => "https://i/"}, #{}}, {issuer_mismatch, #{"iss" => ["https://i"]}, #{}},
        {audience_mismatch, #{"aud" => "loja"}, #{}}, {audience_mismatch, #{"aud" => []}, #{}}, {audience_mismatch, #{"aud" => 1}, #{}},
        {expired_credentials, #{"exp" => Now - 61}, #{}}, {invalid_credentials, #{"exp" => "tomorrow"}, #{}},
        {invalid_credentials, #{"nbf" => Now + 120}, #{}}, {invalid_credentials, #{"iat" => Now + 120}, #{}}, {invalid_credentials, #{"nbf" => null}, #{}},
        {invalid_credentials, #{"sub" => ""}, #{}}, {invalid_credentials, #{"sub" => 7}, #{}},
        {invalid_credentials, #{"azp" => "unknown"}, #{}},
        {invalid_credentials, #{"groups" => ["a", 1]}, #{}}, {invalid_credentials, #{"roles" => #{}}, #{}},
        %% A token of identity, or of refresh, is not of access.
        {invalid_credentials, #{"typ" => "ID"}, #{}}, {invalid_credentials, #{"typ" => "Refresh"}, #{}}, {invalid_credentials, #{"at_hash" => "x"}, #{}},
        {invalid_credentials, #{}, #{"typ" => "logout+jwt"}}, {invalid_credentials, #{}, #{"typ" => 1}},
        {invalid_credentials, #{}, #{"crit" => ["exp"]}}, {invalid_credentials, #{}, #{"kid" => "unknown"}}, {invalid_credentials, #{}, #{"kid" => 1}}],
    [{Why, C, H} = {With(C, H), C, H} || {Why, C, H} <- Refused],
    [invalid_credentials, issuer_mismatch, audience_mismatch, invalid_credentials] = [Without(N) || N <- ["exp", "iss", "aud", "sub"]],
    %% What the header says of its own keys is not used.
    invalid_credentials = verdict(State, kylix_jwt:sign("ES256", Good, ec(), #{"kid" => "x", "jwk" => kylix_jwt:public_jwk(ec(), "x"), "jku" => "https://evil/keys"})),
    Token = kylix_jwt:sign("ES256", Good, Key, #{"kid" => "e"}),
    [Head, Body, Sig] = binary:split(Token, ".", [global]),
    Changed = kylix_jwt:encode64(iolist_to_binary(json:encode(Good#{"sub" => "root"}))),
    None = kylix_jwt:encode64("{\"alg\":\"none\"}"),
    Zero = kylix_jwt:encode64(<<0:512>>),
    Broken = [<<Head/binary, ".", Changed/binary, ".", Sig/binary>>, <<None/binary, ".", Body/binary, ".", Sig/binary>>, <<None/binary, ".", Body/binary, ".">>,
        <<Head/binary, ".", Body/binary, ".", Zero/binary>>, <<Head/binary, ".", Body/binary>>, <<Token/binary, ".x">>, <<Token/binary, "\n">>, <<Token/binary, "=">>,
        <<" ", Token/binary>>, "a.b.c", "..", "x", <<0, 255>>, binary:copy("a", 20000)],
    [{invalid_credentials, B} = {verdict(State, B), B} || B <- Broken],
    {error, missing_credentials} = kylix_oauth2:authenticate(State, #{kind => none}, #{}),
    {error, unsupported_credential} = kylix_oauth2:authenticate(State, #{kind => basic, token => Token}, #{}),
    ok.

-spec key_sets() -> ok.
key_sets() ->
    Good = kylix_jwt:public_jwk(ec(), "e"),
    Weak = kylix_jwt:public_jwk(public_key:generate_key({rsa, 1024, 65537}), "w"),
    Left = [Weak, Good#{"use" => "enc"}, Good#{"key_ops" => ["sign"]}, Good#{"crv" => "P-384"}, Good#{"x" => "AAAA"}, Good#{"x" => 1}, maps:remove("y", Good),
        #{"kty" => "oct", "k" => "AAAA"}, #{"kty" => "OKP", "crv" => "Ed25519", "x" => "AAAA"}, #{}, "x"],
    [{J, []} = {J, kylix_jwt:keys(#{"keys" => [J]})} || J <- Left],
    [_] = kylix_jwt:keys(#{"keys" => [Good | Left]}),
    [] = kylix_jwt:keys(#{"keys" => 1}),
    %% Without a name in the token, only when there is no doubt
    Key = ec(),
    One = [K || K <- kylix_jwt:keys(#{"keys" => [kylix_jwt:public_jwk(Key, "a")]})],
    Two = One ++ kylix_jwt:keys(#{"keys" => [Good]}),
    {ok, Token} = kylix_jwt:decode(kylix_jwt:sign("ES256", #{}, Key, #{})),
    true = kylix_jwt:is_signed(Token, One, ["ES256"]),
    false = kylix_jwt:is_signed(Token, Two, ["ES256"]),
    false = kylix_jwt:is_signed(Token, One, ["RS256"]),
    ok.

-spec options() -> ok.
options() ->
    Base = #{issuer => "https://i", audience => ?AUDIENCE},
    Set = #{"keys" => [kylix_jwt:public_jwk(ec(), "e")]},
    Wrong = fun(Options) -> {error, Why} = kylix_oauth2:init(maps:merge(Base, Options)), Why end,
    {unknown_option, "audiense"} = Wrong(#{audiense => "x"}),
    {error, {missing_option, "audience"}} = kylix_oauth2:init(#{issuer => "https://i"}),
    {error, {missing_option, "issuer"}} = kylix_oauth2:init(#{audience => ?AUDIENCE}),
    [{invalid_option, _} = Wrong(O) || O <- [#{audience => []}, #{audience => ""}, #{issuer => ""}, #{token_validation => both}, #{clock_skew => 3600}, #{clock_skew => -1},
        #{hs256_secret => "short"}, #{jwks => #{"keys" => []}}, #{kind => admin}, #{client_kinds => #{"a" => "admin"}}, #{algorithms => []}, #{timeout => 0}]],
    [{insecure_algorithm, _} = Wrong(#{jwks => Set, algorithms => A}) || A <- [["none"], ["RS256", "NONE"], ["HS256"], ["RS1"]]],
    [{option_not_used, _} = Wrong(O) || O <- [#{hs256_secret => ?SECRET, jwks => Set}, #{hs256_secret => ?SECRET, algorithms => ["RS256"]}, #{introspection_cache => 10}, #{client_secret => "x"},
        #{token_validation => introspection, algorithms => ["RS256"], client_id => "a", client_secret => "b"}]],
    {missing_option, _} = Wrong(#{token_validation => introspection}),
    [{invalid_endpoint, _} = Wrong(O) || O <- [#{issuer => "http://sso.example.com"}, #{issuer => "http://localhost.evil.com"}, #{issuer => "http://127.0.0.1.evil.com/a"}, #{issuer => "ftp://i"}, #{issuer => "i"},
        #{issuer => "https://user:pass@i"}, #{issuer => "https://i#x"}, #{jwks_uri => "http://i/keys"},
        %% An issuer that is far away does not make this machine ask itself.
        #{jwks_uri => "http://127.0.0.1/keys"},
        #{token_validation => introspection, client_id => "a", client_secret => "b", introspection_uri => "http://i/introspect"}]],
    ok.

%% With no file, the names as they are in YAML, and no atom of what was written.
-spec of_a_file() -> ok.
of_a_file() ->
    Config = kylix_config:from_yaml(iolist_to_binary(["""
    security:
      authentication:
        provider: oauth2
        issuer: "${AUTH_ISSUER}"
        audience: loja-api
        token-validation: jwt
        hs256-secret: "${AUTH_SECRET}"
        roles-claim: realm_access.roles
        client-kinds:
          backup: agent
    """]), #{env => #{"AUTH_ISSUER" => "https://i", "AUTH_SECRET" => ?SECRET}}),
    {ok, #{"security" := #{"authentication" := Section}}} = Config,
    {ok, Provider} = kylix_auth:start(#{"authentication" => Section, "authorization" => #{"provider" => "policy"}}),
    Token = kylix_jwt:sign("HS256", (good("https://i"))#{"azp" => "backup", "realm_access" => #{"roles" => ["reader"]}}, ?SECRET, #{}),
    {ok, P} = kylix_security:authenticate(Provider, #{kind => bearer, token => Token}, #{}),
    true = kylix_security:is_verified_principal(P),
    {agent, ["reader"]} = {P.kind, P.roles},
    {error, {unknown_option, "an-option-that-nobody-has"}} = kylix_auth:start(#{"authentication" => Section#{"an-option-that-nobody-has" => 1}}),
    {error, {invalid_option, "hs256_secret"}} = kylix_auth:start(#{"authentication" => Section#{"hs256-secret" => "short"}}),
    {error, {unknown_provider, "keycloak"}} = kylix_auth:start(#{"authentication" => Section#{"provider" => "keycloak"}}),
    {error, {unknown_option, "storage"}} = kylix_auth:start(#{"authentication" => Section, "storage" => #{"driver" => "memory"}}),
    {error, {missing_option, "authentication.provider"}} = kylix_auth:start(#{}),
    ok.

-spec claims() -> ok.
claims() ->
    Who = fun(Options, Claims) ->
        {ok, State} = kylix_oauth2:init(maps:merge(#{issuer => "https://i", audience => ?AUDIENCE, hs256_secret => ?SECRET}, Options)),
        kylix_oauth2:authenticate(State, #{kind => bearer, token => kylix_jwt:sign("HS256", maps:merge(good("https://i"), Claims), ?SECRET, #{})}, #{})
    end,
    {ok, P} = Who(#{}, #{"groups" => ["devops"], "permissions" => ["a", "b"], "preferred_username" => "ana", "azp" => "web"}),
    #{subject := #{issuer := "https://i", id := "u-1"}, kind := user, groups := ["devops"], roles := [], permissions := ["a", "b"], display_name := "ana", attributes := #{"client_id" := "web"}} = P,
    %% A token does not choose what it is.
    {ok, #{kind := user}} = Who(#{}, #{"principal_kind" => "service_account", "kind" => "agent"}),
    {ok, #{kind := service}} = Who(#{kind_claim => "principal_kind"}, #{"principal_kind" => "service"}),
    {error, invalid_credentials} = Who(#{kind_claim => "principal_kind"}, #{"principal_kind" => "root"}),
    {ok, #{kind := service}} = Who(#{kind => service}, #{}),
    {ok, #{permissions := ["pods:read", "pods:list"]}} = Who(#{permissions_claim => "scope"}, #{"scope" => "pods:read  pods:list"}),
    {ok, #{roles := ["x"]}} = Who(#{roles_claim => ["resource_access", "my.client", "roles"]}, #{"resource_access" => #{"my.client" => #{"roles" => ["x"]}}}),
    {ok, #{roles := ["y"]}} = Who(#{roles_claim => "https://loja.com/roles"}, #{"https://loja.com/roles" => ["y"]}),
    {ok, #{roles := []}} = Who(#{roles_claim => "realm_access.roles"}, #{"realm_access" => "x"}),
    %% With a map, only what is in it passes.
    {ok, #{roles := ["admin"]}} = Who(#{role_map => #{"loja-admin" => "admin"}}, #{"roles" => ["loja-admin", "admin-of-other", "admin"]}),
    ok.

%% ------------------------------------------------------------------
%% With a server
%% ------------------------------------------------------------------

-spec discovery() -> ok.
discovery() ->
    Key = ec(),
    Server = server(none),
    Url = Server.url,
    Start = fun(More) -> kylix_oauth2:init(maps:merge(#{issuer => Url, audience => ?AUDIENCE, wait => 0}, More)) end,
    Meta = #{"issuer" => Url, "jwks_uri" => <<Url/binary, "/keys">>},
    set(Server, "/keys", {200, #{"keys" => [kylix_jwt:public_jwk(Key, "e")]}}),
    Refused = [{issuer_mismatch, Meta#{"issuer" => <<Url/binary, "/">>}}, {invalid_discovery, #{}}, {invalid_discovery, ["x"]}, {invalid_discovery, Meta#{"jwks_uri" => 1}},
        {invalid_endpoint, Meta#{"jwks_uri" => "http://169.254.169.254/latest"}}, {invalid_endpoint, Meta#{"jwks_uri" => "file:///etc/passwd"}}],
    [begin set(Server, "/.well-known/openid-configuration", {200, M}), {{error, {Why, Url}}, M} = {Start(#{}), M} end || {Why, M} <- Refused],
    set(Server, "/.well-known/openid-configuration", {404, #{}}),
    {error, {invalid_discovery, Url}} = Start(#{}),
    set(Server, "/.well-known/oauth-authorization-server", {200, Meta}),
    {ok, State} = Start(#{}),
    ok = verdict(State, kylix_jwt:sign("ES256", good(Url), Key, #{"kid" => "e"})),
    ok = kylix_oauth2:close(State),
    %% The path of the issuer is in the end for one of the two standards and in the beginning for the other.
    Realm = <<Url/binary, "/realms/loja">>,
    set(Server, "/.well-known/oauth-authorization-server/realms/loja", {200, Meta#{"issuer" => Realm}}),
    {ok, S2} = Start(#{issuer => Realm}),
    ok = kylix_oauth2:close(S2),
    set(Server, "/realms/loja/.well-known/openid-configuration", {200, Meta#{"issuer" => Realm}}),
    {ok, S3} = Start(#{issuer => Realm}),
    ok = verdict(S3, kylix_jwt:sign("ES256", good(Realm), Key, #{"kid" => "e"})),
    ok = kylix_oauth2:close(S3),
    %% Without discovery, the address is of who configures.
    {ok, S4} = Start(#{issuer => <<Url/binary, "/nothing">>, jwks_uri => <<Url/binary, "/keys">>}),
    ok = verdict(S4, kylix_jwt:sign("ES256", good(<<Url/binary, "/nothing">>), Key, #{"kid" => "e"})),
    ok = kylix_oauth2:close(S4),
    stop(Server).

-spec rotation() -> ok.
rotation() ->
    {Old, New} = {ec(), ec()},
    Server = server(none),
    configured(Server, [kylix_jwt:public_jwk(Old, "old")]),
    {ok, State} = kylix_oauth2:init(#{issuer => Server.url, audience => ?AUDIENCE, wait => 300}),
    Good = good(Server.url),
    ByOld = kylix_jwt:sign("ES256", Good, Old, #{"kid" => "old"}),
    ByNew = kylix_jwt:sign("ES256", Good, New, #{"kid" => "new"}),
    ok = verdict(State, ByOld),
    set(Server, "/keys", {200, #{"keys" => [kylix_jwt:public_jwk(New, "new")]}}),
    %% Inside the wait an unknown name does not make a request, and after it makes one.
    Before = asked(Server, "/keys"),
    [invalid_credentials = verdict(State, ByNew) || _ <- lists:seq(1, 20)],
    Before = asked(Server, "/keys"),
    timer:sleep(350),
    ok = verdict(State, ByNew),
    %% The key that left the set is of no use any more, and one with the same name and another value neither.
    invalid_credentials = verdict(State, ByOld),
    invalid_credentials = verdict(State, kylix_jwt:sign("ES256", Good, Old, #{"kid" => "new"})),
    ok = kylix_oauth2:close(State),
    stop(Server).

-spec server_down() -> ok.
server_down() ->
    Key = ec(),
    Server = server(none),
    %% It does not answer yet: the program starts, and refuses.
    set(Server, "/.well-known/openid-configuration", {503, #{}}),
    {ok, State} = kylix_oauth2:init(#{issuer => Server.url, audience => ?AUDIENCE, wait => 0, max_age => 1, refresh => 1}),
    Token = kylix_jwt:sign("ES256", good(Server.url), Key, #{"kid" => "e"}),
    unavailable = verdict(State, Token),
    configured(Server, [kylix_jwt:public_jwk(Key, "e")]),
    ok = verdict(State, Token),
    %% The keys that it has are good for max_age, and not more.
    set(Server, "/keys", {500, #{}}),
    ok = verdict(State, Token),
    timer:sleep(1100),
    unavailable = verdict(State, Token),
    set(Server, "/keys", {200, #{"keys" => "x"}}),
    unavailable = verdict(State, Token),
    set(Server, "/keys", {redirect, <<(Server.url)/binary, "/other">>}),
    set(Server, "/other", {200, #{"keys" => [kylix_jwt:public_jwk(Key, "e")]}}),
    unavailable = verdict(State, Token),
    0 = asked(Server, "/other"),
    configured(Server, [kylix_jwt:public_jwk(Key, "e")]),
    ok = verdict(State, Token),
    ok = kylix_oauth2:close(State),
    unavailable = verdict(State, Token),
    stop(Server).

-spec together() -> ok.
together() ->
    Key = ec(),
    Server = server(none),
    configured(Server, []),
    {ok, State} = kylix_oauth2:init(#{issuer => Server.url, audience => ?AUDIENCE, wait => 200}),
    timer:sleep(250),
    set(Server, "/keys", {200, #{"keys" => [kylix_jwt:public_jwk(Key, "e")]}, 100}),
    Token = kylix_jwt:sign("ES256", good(Server.url), Key, #{"kid" => "e"}),
    Me = self(),
    Before = asked(Server, "/keys"),
    Pids = [spawn_link(fun() -> Me ! {self(), verdict(State, Token)} end) || _ <- lists:seq(1, 50)],
    [ok = receive {P, V} -> V end || P <- Pids],
    1 = asked(Server, "/keys") - Before,
    ok = kylix_oauth2:close(State),
    stop(Server).

-spec introspection() -> ok.
introspection() ->
    Server = server(none),
    Url = Server.url,
    Options = #{issuer => Url, audience => ?AUDIENCE, token_validation => introspection, client_id => "api:1", client_secret => "a b", wait => 0, timeout => 500},
    %% A server that cannot do it is refused at the start, as the EMSBus of today.
    set(Server, "/.well-known/openid-configuration", {200, #{"issuer" => Url}}),
    {error, {missing_introspection, Url}} = kylix_oauth2:init(Options),
    set(Server, "/.well-known/openid-configuration", {200, #{"issuer" => Url, "introspection_endpoint" => <<Url/binary, "/introspect">>}}),
    {ok, State} = kylix_oauth2:init(Options),
    Good = (good(Url))#{"active" => true},
    Is = fun(Answer) -> set(Server, "/introspect", Answer), verdict(State, "opaque&token") end,
    ok = Is({200, Good}),
    {"token=opaque%26token&token_type_hint=access_token", Authorization} = last(Server),
    %% "api%3A1:a%20b", as RFC 6749 says
    "Basic YXBpJTNBMTphJTIwYg==" = Authorization,
    ok = Is({200, maps:remove("iss", Good)}),
    invalid_credentials = Is({200, #{"active" => false}}),
    invalid_credentials = Is({200, Good#{"active" => false}}),
    issuer_mismatch = Is({200, Good#{"iss" => "https://other"}}),
    audience_mismatch = Is({200, maps:remove("aud", Good)}),
    expired_credentials = Is({200, Good#{"exp" => 1}}),
    invalid_credentials = Is({200, maps:remove("exp", Good)}),
    [unavailable = Is(A) || A <- [{401, #{}}, {503, #{}}, {200, #{}}, {200, Good#{"active" => "true"}}, {200, []}, {200, Good, 700}]],
    ok = Is({200, Good}),
    ok = kylix_oauth2:close(State),
    stop(Server).

-spec introspection_cache() -> ok.
introspection_cache() ->
    Server = server(none),
    Url = Server.url,
    Options = #{issuer => Url, audience => ?AUDIENCE, token_validation => introspection, client_id => "a", client_secret => "b", introspection_uri => <<Url/binary, "/introspect">>},
    Good = (good(Url))#{"active" => true},
    set(Server, "/introspect", {200, Good}),
    {ok, Each} = kylix_oauth2:init(Options),
    [ok = verdict(Each, "t") || _ <- [1, 2, 3]],
    3 = asked(Server, "/introspect"),
    ok = kylix_oauth2:close(Each),
    {ok, Kept} = kylix_oauth2:init(Options#{introspection_cache => 1}),
    [ok = verdict(Kept, "t") || _ <- [1, 2, 3]],
    4 = asked(Server, "/introspect"),
    set(Server, "/introspect", {200, #{"active" => false}}),
    %% The window of the revocation is the time of the cache.
    ok = verdict(Kept, "t"),
    invalid_credentials = verdict(Kept, "other"),
    timer:sleep(2000),
    invalid_credentials = verdict(Kept, "t"),
    ok = kylix_oauth2:close(Kept),
    stop(Server).

-spec certificates() -> ok.
certificates() ->
    Authority = kylix_cert:authority("test"),
    Key = ec(),
    Dir = filename:join("/tmp", ~f"kylix-oauth2-{{os:getpid()}}"),
    ok = filelib:ensure_path(Dir),
    try
        File = fun(Name, Pair) -> {Pem, _} = kylix_cert:to_pem(Pair), F = <<Dir/binary, "/", Name/binary>>, ok = file:write_file(F, Pem), F end,
        {Ours, Other} = {File("ours.pem", Authority), File("other.pem", kylix_cert:authority("other"))},
        Verdict = fun(Names, Ca) ->
            Server = server(kylix_cert:server(Names, Authority)),
            configured(Server, [kylix_jwt:public_jwk(Key, "e")]),
            {ok, State} = kylix_oauth2:init(maps:merge(#{issuer => Server.url, audience => ?AUDIENCE, wait => 0, timeout => 2000}, #{cacertfile => C || C <- [Ca], C !== none})),
            V = verdict(State, kylix_jwt:sign("ES256", good(Server.url), Key, #{"kid" => "e"})),
            ok = kylix_oauth2:close(State),
            ok = stop(Server),
            V
        end,
        ok = Verdict(["localhost"], Ours),
        %% Another authority, the ones of the system, and another name
        unavailable = Verdict(["localhost"], Other),
        unavailable = Verdict(["localhost"], none),
        unavailable = Verdict(["sso.example.com"], Ours),
        ok
    after file:del_dir_r(Dir)
    end.

-spec limits() -> ok.
limits() ->
    Key = ec(),
    Server = server(none),
    configured(Server, [kylix_jwt:public_jwk(Key, "e")]),
    {ok, State} = kylix_oauth2:init(#{issuer => Server.url, audience => ?AUDIENCE, wait => 0, timeout => 300, max_age => 1}),
    Token = kylix_jwt:sign("ES256", good(Server.url), Key, #{"kid" => "e"}),
    ok = verdict(State, Token),
    timer:sleep(1100),
    set(Server, "/keys", {200, #{"keys" => [kylix_jwt:public_jwk(Key, "e")], "x" => binary:copy("x", 300000)}}),
    unavailable = verdict(State, Token),
    set(Server, "/keys", {200, #{"keys" => [kylix_jwt:public_jwk(Key, "e")]}, 600}),
    {Time, unavailable} = timer:tc(fun() -> verdict(State, Token) end, millisecond),
    true = Time < 600,
    ok = kylix_oauth2:close(State),
    stop(Server).

%% ------------------------------------------------------------------
%% The tools of the test
%% ------------------------------------------------------------------

-spec rsa() -> #'RSAPrivateKey'{}.
rsa() -> public_key:generate_key({rsa, 2048, 65537}).

-spec ec() -> #'ECPrivateKey'{}.
ec() -> public_key:generate_key({namedCurve, ?secp256r1}).

-spec good(binary()) -> kylix_jwt:claims().
good(Issuer) -> #{"iss" => Issuer, "sub" => "u-1", "aud" => ?AUDIENCE, "exp" => erlang:system_time(second) + 300, "iat" => erlang:system_time(second)}.

-spec verdict(kylix_oauth2:state(), binary()) -> ok | kylix_security:authn_error().
verdict(State, Token) ->
    Handle = #{'__type__' => kylix_security_provider, kind => authenticator, id => oauth2, module => kylix_oauth2, state => State, capabilities => #{}},
    case kylix_security:authenticate(Handle, #{kind => bearer, token => Token}, #{}) of {ok, _} -> ok; {error, Why} -> Why end.

-spec configured(server(), [kylix_jwt:jwk()]) -> ok.
configured(#{url := Url} = Server, Keys) ->
    set(Server, "/.well-known/openid-configuration", {200, #{"issuer" => Url, "jwks_uri" => <<Url/binary, "/keys">>}}),
    set(Server, "/keys", {200, #{"keys" => Keys}}).

-spec set(server(), binary(), reply()) -> ok.
set(#{table := T}, Path, Reply) -> ets:insert(T, {Path, Reply}), ok.

-spec asked(server(), binary()) -> non_neg_integer().
asked(#{table := T}, Path) -> ets:lookup_element(T, {asked, Path}, 2, 0).

-spec last(server()) -> {binary(), binary()}.
last(#{table := T}) -> ets:lookup_element(T, last, 2).

-spec stop(server()) -> ok.
stop(#{pid := Pid, table := T}) -> unlink(Pid), exit(Pid, kill), ets:delete(T), ok.

%% One process for each connection, and an answer for each path
-spec server(none | kylix_cert:pair()) -> server().
server(Pair) ->
    Table = ets:new(server, [public]),
    Me = self(),
    Common = [binary, {active, false}, {reuseaddr, true}, {packet, http_bin}, {backlog, 128}],
    Pid = spawn_link(fun() ->
        {Socket, Port} = case Pair of
            none -> {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}} | Common]), {ok, P} = inet:port(L), {L, P};
            #{cert := Cert, key := Key} ->
                {ok, _} = application:ensure_all_started(ssl),
                {ok, L} = ssl:listen(0, [{cert, Cert}, {key, {'ECPrivateKey', public_key:der_encode('ECPrivateKey', Key)}} | Common]),
                {ok, {_, P}} = ssl:sockname(L),
                {L, P}
        end,
        Me ! {self(), Port},
        accepting(Socket, Pair !== none, Table)
    end),
    receive {Pid, Port} -> #{url => Pair === none ? ~f"http://127.0.0.1:{{Port}}" : ~f"https://localhost:{{Port}}", table => Table, pid => Pid} end.

-spec accepting(gen_tcp:socket() | ssl:sslsocket(), boolean(), ets:table()) -> no_return().
accepting(Listen, Tls, Table) ->
    case Tls of
        false ->
            {ok, Socket} = gen_tcp:accept(Listen),
            Pid = spawn(fun() -> receive go -> answered(gen_tcp, inet, Socket, Table) end end),
            _ = gen_tcp:controlling_process(Socket, Pid),
            Pid ! go;
        true ->
            {ok, Before} = ssl:transport_accept(Listen),
            case ssl:handshake(Before, 5000) of {ok, Socket} -> answered(ssl, ssl, Socket, Table); {error, _} -> ok end
    end,
    accepting(Listen, Tls, Table).

-spec answered(gen_tcp | ssl, inet | ssl, gen_tcp:socket() | ssl:sslsocket(), ets:table()) -> ok.
answered(M, O, Socket, Table) ->
    {ok, {http_request, _, {abs_path, Path}, _}} = M:recv(Socket, 0),
    Headers = headers(M, Socket),
    ok = O:setopts(Socket, [{packet, raw}]),
    Body = case Headers of
        #{"content-length" := N} when N !== "0" -> {ok, B} = M:recv(Socket, binary_to_integer(N)), B;
        _ -> ""
    end,
    ets:update_counter(Table, {asked, Path}, 1, {{asked, Path}, 0}),
    ets:insert(Table, {last, {Body, maps:get("authorization", Headers, "")}}),
    {Status, Extra, Out, Wait} = case ets:lookup(Table, Path) of
        [{_, {redirect, To}}] -> {302, ["location: ", To, "\r\n"], "", 0};
        [{_, {S, Json}}] -> {S, "", json:encode(Json), 0};
        [{_, {S, Json, W}}] -> {S, "", json:encode(Json), W};
        [] -> {404, "", "", 0}
    end,
    timer:sleep(Wait),
    _ = M:send(Socket, [~f"HTTP/1.1 {{Status}} x\r\ncontent-type: application/json\r\nconnection: close\r\ncontent-length: {{iolist_size(Out)}}\r\n", Extra, "\r\n", Out]),
    _ = M:close(Socket),
    ok.

-spec headers(gen_tcp | ssl, gen_tcp:socket() | ssl:sslsocket()) -> #{binary() => binary()}.
headers(M, Socket) ->
    case M:recv(Socket, 0) of
        {ok, {http_header, _, Name, _, Value}} -> (headers(M, Socket))#{string:lowercase(is_atom(Name) ? atom_to_binary(Name) : Name) => Value};
        {ok, http_eoh} -> #{}
    end.
