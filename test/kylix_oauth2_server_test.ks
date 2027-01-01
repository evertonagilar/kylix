%% The rules of an authorization server (lib/kylix_oauth2_server.ks), without a server.
-module(kylix_oauth2_server_test).
-export([run/0]).

-define(ISSUER, "https://id.example.com").
%% The example of RFC 7636, appendix B
-define(VERIFIER, "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").
-define(CHALLENGE, "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM").

-spec run() -> no_return().
run() ->
    Tests = [
        {"an authorization", fun asked/0},
        {"what goes to a page", fun to_a_page/0},
        {"what goes back to the client", fun to_the_client/0},
        {"the address of return", fun addresses/0},
        {"the way back", fun way_back/0},
        {"who the client is", fun credentials/0},
        {"what is exchanged", fun exchanges/0},
        {"scope and audience", fun scopes/0},
        {"pkce", fun pkce/0},
        {"the tokens", fun tokens/0},
        {"the metadata", fun metadata/0}
    ],
    Failed = [N || {N, F} <- Tests, not passed(N, F)],
    io:format("oauth2 server: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(Failed === [] ? 0 : 1).

-spec passed(binary(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() of ok -> true
    catch C:R:Stack -> io:format("FAIL ~ts: ~p:~0p~n~p~n", [Name, C, R, lists:sublist(Stack, 4)]), false
    end.

-spec client(binary()) -> {ok, kylix_oauth2_server:client()} | {error, not_found | unavailable}.
client("cli") -> {ok, #{id => "cli", secret => none, redirect_uris => ["http://127.0.0.1/auth/callback", "https://app.example.com/back?a=1"],
    grant_types => [authorization_code, refresh_token], scopes => ["openid", "profile", "offline_access"], audiences => ["kaptain-api", "knote-api"]}};
client("robot") -> {ok, #{id => "robot", secret => kylix_oauth2_server:digest("s3cret: +é"), redirect_uris => ["http://127.0.0.1/back"],
    grant_types => [client_credentials], scopes => ["users.read"], audiences => ["admin"]}};
client("down") -> {error, unavailable};
client(_) -> {error, not_found}.

-spec fields() -> #{binary() => binary()}.
fields() -> #{"client_id" => "cli", "redirect_uri" => "http://127.0.0.1:41234/auth/callback", "response_type" => "code", "scope" => "openid profile",
    "code_challenge" => ?CHALLENGE, "code_challenge_method" => "S256", "state" => "a b&c", "nonce" => "n"}.

-spec given(#{binary() => binary()}) -> _.
given(More) -> kylix_oauth2_server:authorization(maps:merge(fields(), More), fun client/1).

-spec asked() -> ok.
asked() ->
    {ok, #{client_id := "cli", scope := ["openid", "profile"], audience := "kaptain-api", challenge := ?CHALLENGE, state := "a b&c", nonce := "n",
        max_age := none, prompt := [], login_hint := none}} = given(#{}),
    {ok, #{audience := "knote-api", prompt := silent, max_age := 0}} = given(#{"resource" => "knote-api", "prompt" => "none", "max_age" => "0"}),
    {ok, #{prompt := [login, consent]}} = given(#{"prompt" => "login consent"}),
    Text = iolist_to_binary(uri_string:compose_query(maps:to_list(fields()))),
    {ok, #{state := "a b&c"}} = kylix_oauth2_server:authorization(Text, fun client/1),
    ok.

-spec to_a_page() -> ok.
to_a_page() ->
    Page = fun(More) -> {error, {page, Why, _}} = given(More), Why end,
    invalid_client = Page(#{"client_id" => "other"}),
    temporarily_unavailable = Page(#{"client_id" => "down"}),
    invalid_request = Page(#{"redirect_uri" => "https://evil.example.com/"}),
    Alone = fun(Name) -> kylix_oauth2_server:authorization(maps:remove(Name, fields()), fun client/1) end,
    {error, {page, invalid_request, _}} = Alone("redirect_uri"),
    {error, {page, invalid_request, _}} = Alone("client_id"),
    %% The same parameter twice, or what is not text
    {error, {page, invalid_request, _}} = kylix_oauth2_server:authorization("client_id=cli&client_id=robot", fun client/1),
    {error, {page, invalid_request, _}} = kylix_oauth2_server:authorization("client_id=cli%0d%0a", fun client/1),
    {error, {page, invalid_request, _}} = kylix_oauth2_server:authorization("client_id=%zz", fun client/1),
    ok.

-spec to_the_client() -> ok.
to_the_client() ->
    Back = fun(More) -> {error, {redirect, #{state := "a b&c", redirect_uri := <<"http://127.0.0.1", _/binary>>}, Why, _}} = given(More), Why end,
    unsupported_response_type = Back(#{"response_type" => "token"}),
    unsupported_response_type = Back(#{"response_type" => "code id_token"}),
    invalid_request = Back(#{"response_mode" => "fragment"}),
    invalid_request = Back(#{"code_challenge_method" => "plain"}),
    invalid_request = Back(#{"code_challenge" => "short"}),
    invalid_scope = Back(#{"scope" => "openid users.write"}),
    invalid_scope = Back(#{"scope" => "open\"id"}),
    invalid_target = Back(#{"resource" => "other-api"}),
    invalid_request = Back(#{"prompt" => "none login"}),
    invalid_request = Back(#{"max_age" => "-1"}),
    request_not_supported = Back(#{"request" => "e30.e30."}),
    request_uri_not_supported = Back(#{"request_uri" => "https://x/"}),
    unauthorized_client = Back(#{"client_id" => "robot", "redirect_uri" => "http://127.0.0.1/back"}),
    {error, {redirect, _, invalid_request, _}} = kylix_oauth2_server:authorization(maps:without(["code_challenge", "code_challenge_method"], fields()), fun client/1),
    ok.

-spec addresses() -> ok.
addresses() ->
    Is = fun(Uri) -> element(1, given(#{"redirect_uri" => Uri})) end,
    ok = Is("https://app.example.com/back?a=1"),
    ok = Is("http://127.0.0.1/auth/callback"),
    [error = Is(U) || U <- ["https://app.example.com/back", "https://app.example.com/back?a=1&b=2", "https://app.example.com:444/back?a=1",
        "http://127.0.0.1:1/other", "http://127.0.0.1.evil.com/auth/callback", "http://127.0.0.1:80@evil.com/auth/callback", "http://localhost:1/auth/callback",
        "http://[::1]:1/auth/callback", "https://127.0.0.1:1/auth/callback", "http://127.0.0.1:1/auth/callback#x"]],
    %% Who has a secret is a server, and has one address.
    {error, {page, _, _}} = given(#{"client_id" => "robot", "redirect_uri" => "http://127.0.0.1:99/back"}),
    Good = ["https://a.example.com/x", "https://a.example.com", "http://127.0.0.1/cb", "http://[::1]:8080/cb", "com.example.app:/back"],
    Bad = ["http://a.example.com/x", "http://localhost/x", "https://*.example.com/", "https://a.example.com/#x", "https://user@a.example.com/", "javascript:alert(1)", "myapp://x", "", "/x"],
    [] = [U || U <- Good, not kylix_oauth2_server:is_redirect_uri(U)],
    [] = [U || U <- Bad, kylix_oauth2_server:is_redirect_uri(U)],
    ok.

-spec way_back() -> ok.
way_back() ->
    "https://a/b?code=x%26y&state=s+1&iss=https%3A%2F%2Fid.example.com" = kylix_oauth2_server:answer(#{redirect_uri => "https://a/b", state => "s 1"}, ?ISSUER, [{"code", "x&y"}]),
    "https://a/b?c=1&code=x&iss=https%3A%2F%2Fid.example.com" = kylix_oauth2_server:answer(#{redirect_uri => "https://a/b?c=1", state => none}, ?ISSUER, [{"code", "x"}]),
    ok.

-spec credentials() -> ok.
credentials() ->
    {ok, Robot} = client("robot"),
    {ok, Cli} = client("cli"),
    Basic = fun(Id, Secret) -> <<"Basic ", (base64:encode(<<(uri_string:quote(Id))/binary, ":", (uri_string:quote(Secret))/binary>>))/binary>> end,
    {ok, Given} = kylix_oauth2_server:credential(Basic("robot", "s3cret: +é"), #{}),
    true = kylix_oauth2_server:is_authentic(Robot, Given),
    {ok, InForm} = kylix_oauth2_server:credential(undefined, #{"client_id" => "robot", "client_secret" => "s3cret: +é"}),
    true = kylix_oauth2_server:is_authentic(Robot, InForm),
    {ok, Wrong} = kylix_oauth2_server:credential(Basic("robot", "other"), #{}),
    false = kylix_oauth2_server:is_authentic(Robot, Wrong),
    {ok, Nobody} = kylix_oauth2_server:credential(undefined, #{"client_id" => "robot"}),
    false = kylix_oauth2_server:is_authentic(Robot, Nobody),
    true = kylix_oauth2_server:is_authentic(Cli, Nobody#{id := "cli"}),
    false = kylix_oauth2_server:is_authentic(Cli, Wrong),
    {error, invalid_request} = kylix_oauth2_server:credential(Basic("robot", "x"), #{"client_secret" => "x"}),
    {error, invalid_client} = kylix_oauth2_server:credential(Basic("robot", "x"), #{"client_id" => "cli"}),
    [{error, invalid_client} = kylix_oauth2_server:credential(H, #{}) || H <- [undefined, "Basic", "Basic ###", "Bearer x", "Basic eA==", "Basic JXp6Ong="]],
    ok.

-spec exchanges() -> ok.
exchanges() ->
    {ok, #{grant_type := authorization_code, code := "c", redirect_uri := "u", verifier := "v"}} =
        kylix_oauth2_server:exchange(#{"grant_type" => "authorization_code", "code" => "c", "redirect_uri" => "u", "code_verifier" => "v"}),
    {error, invalid_request} = kylix_oauth2_server:exchange(#{"grant_type" => "authorization_code", "code" => "c", "redirect_uri" => "u"}),
    {ok, #{grant_type := refresh_token, token := "r", scope := none}} = kylix_oauth2_server:exchange(#{"grant_type" => "refresh_token", "refresh_token" => "r"}),
    {ok, #{grant_type := client_credentials, scope := "a", audience := none}} = kylix_oauth2_server:exchange(#{"grant_type" => "client_credentials", "scope" => "a"}),
    [{error, unsupported_grant_type} = kylix_oauth2_server:exchange(#{"grant_type" => G}) || G <- ["password", "implicit", "x"]],
    {error, invalid_request} = kylix_oauth2_server:exchange(#{}),
    ok.

-spec scopes() -> ok.
scopes() ->
    {ok, Cli} = client("cli"),
    {ok, ["openid", "profile", "offline_access"], "kaptain-api"} = kylix_oauth2_server:granted(Cli, none, none, all),
    {ok, ["openid"], "knote-api"} = kylix_oauth2_server:granted(Cli, "openid", "knote-api", ["openid", "profile"]),
    {error, invalid_scope} = kylix_oauth2_server:granted(Cli, "openid offline_access", none, ["openid"]),
    {error, invalid_target} = kylix_oauth2_server:granted(Cli, none, "x", all),
    {ok, ["a", "b"]} = kylix_oauth2_server:parse_scope("a  b a"),
    ok.

-spec pkce() -> ok.
pkce() ->
    true = kylix_oauth2_server:is_verifier(?VERIFIER, ?CHALLENGE),
    false = kylix_oauth2_server:is_verifier(<<(?VERIFIER)/binary, "x">>, ?CHALLENGE),
    false = kylix_oauth2_server:is_verifier(?CHALLENGE, ?CHALLENGE),
    false = kylix_oauth2_server:is_verifier("", ?CHALLENGE),
    ok.

-spec tokens() -> ok.
tokens() ->
    [signed_with(Algorithm, Private) || {Algorithm, Private} <- [{"RS256", public_key:generate_key({rsa, 2048, 65537})}, {"ES256", public_key:generate_key({namedCurve, secp256r1})}]],
    ok.

-spec signed_with(binary(), kylix_jwt:private_key()) -> ok.
signed_with(Algorithm, Private) ->
    Key = #{kid => "k1", algorithm => Algorithm, private => Private},
    Set = #{"keys" => [kylix_jwt:public_jwk(Private, "k1")]},
    Keys = kylix_jwt:keys(Set),
    Who = #{issuer => ?ISSUER, sub => "usr_1", client_id => "cli", lifetime => 300, claims => #{"groups" => ["dev"], "iss" => "https://evil", "aud" => "all"}},
    {Access, #{"iss" := ?ISSUER, "aud" := "kaptain-api"}} = kylix_oauth2_server:access_token(Key, Who, #{audience => "kaptain-api", scope => ["openid", "profile"]}),
    {Id, #{"aud" := "cli", "nonce" := "n", "auth_time" := 7}} = kylix_oauth2_server:id_token(Key, Who, #{nonce => "n", auth_time => 7, access_token => Access}),
    Options = #{issuer => ?ISSUER, algorithms => [Algorithm]},
    {ok, #{"sub" := "usr_1", "client_id" := "cli", "scope" := "openid profile", "groups" := ["dev"]}} = kylix_oauth2_server:verified(Access, "at+jwt", Keys, Options),
    %% One is never the other.
    {error, invalid_token} = kylix_oauth2_server:verified(Id, "at+jwt", Keys, Options),
    {error, invalid_token} = kylix_oauth2_server:verified(Access, "JWT", Keys, Options),
    {error, invalid_token} = kylix_oauth2_server:verified(Access, "at+jwt", Keys, Options#{issuer := "https://other"}),
    {error, invalid_token} = kylix_oauth2_server:verified(Access, "at+jwt", [], Options),
    {error, invalid_token} = kylix_oauth2_server:verified(<<Access/binary, "A">>, "at+jwt", Keys, Options),
    {error, invalid_token} = kylix_oauth2_server:verified("x", "at+jwt", Keys, Options),
    {Old, _} = kylix_oauth2_server:access_token(Key, Who#{lifetime := 1}, #{audience => "a", scope => []}),
    timer:sleep(1100),
    {error, expired} = kylix_oauth2_server:verified(Old, "at+jwt", Keys, Options),
    {ok, _} = kylix_oauth2_server:verified(Old, "at+jwt", Keys, Options#{late => 60}),
    %% Who verifies the tokens of Keycloak takes these too.
    {ok, State} = kylix_oauth2:init(#{issuer => ?ISSUER, audience => "kaptain-api", jwks => Set}),
    {ok, #{subject := #{id := "usr_1"}, groups := ["dev"]}} = kylix_oauth2:authenticate(State, #{kind => bearer, token => Access}, #{}),
    {error, _} = kylix_oauth2:authenticate(State, #{kind => bearer, token => Id}, #{}),
    ok.

-spec metadata() -> ok.
metadata() ->
    #{"issuer" := ?ISSUER, "token_endpoint" := "https://id.example.com/token", "response_types_supported" := ["code"], "code_challenge_methods_supported" := ["S256"]} =
        kylix_oauth2_server:metadata(?ISSUER, #{endpoints => #{authorization => "/authorize", token => "/token", userinfo => "/userinfo", jwks => "/jwks",
            revocation => "/revoke", introspection => "/introspect", end_session => "/logout"}, scopes => ["openid"], algorithms => ["RS256"], claims => ["sub"]}),
    ok.
