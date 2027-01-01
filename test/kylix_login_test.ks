%% The login of a person with a browser (#202): kylix_flash with the providers oauth2 and local, a server of identity made here, that
%% checks what it receives as a real one does, and a browser that is a map of cookies. make test-keycloak does it with a Keycloak.
-module(kylix_login_test).
-use_helper([kylix_request]).
-export([run/0, home/1, who/1, change/1, stream/1, health/1, other_api/1]).

-include_lib("public_key/include/public_key.hrl").

-auth(#{default => deny}).
-policy({signed, #{authenticated => true}}).
-route(#{path => "/", methods => [get], handler => home, policy => signed}).
-route(#{path => "/who", methods => [get], handler => who, policy => signed}).
-route(#{path => "/change", methods => [post], handler => change, policy => signed}).
-route(#{path => "/stream", methods => [get], handler => stream, policy => signed}).
-route(#{path => "/other-api/<audience>", methods => [get], handler => other_api, policy => signed}).
-route(#{path => "/health", methods => [get], handler => health, policy => public}).

-define(AUDIENCE, "loja-api").
-define(SECRET, "secret:of the web%").
-define(BACK, "http://localhost/auth/callback").
-define(PASSWORD, "uma frase longa da ana").

-type idp() :: #{url := binary(), table := ets:table(), pid := pid(), key := #'ECPrivateKey'{}}.
-type jar() :: #{binary() => binary()}.
-type answer() :: #{status := 100..599, headers := #{binary() => binary()}, body := binary(), jar := jar(), cookies := [binary()]}.
-type app() :: #{wsgi := kylix_flash:application(), provider := kylix_security:provider_handle()}.
-type headers() :: [{binary(), binary()}].

-spec home(kylix_flash:request()) -> binary().
home(_) -> "home".

-spec who(kylix_flash:request()) -> binary().
who(Req) -> Req.principal().subject.id.

-spec change(kylix_flash:request()) -> binary().
change(_) -> "changed".

-spec health(kylix_flash:request()) -> binary().
health(_) -> "ok".

%% What another API would get, asked for by another process. A real application does not show it.
-spec other_api(kylix_flash:request()) -> binary().
other_api(#{args := #{audience := Audience}} = Req) ->
    Delegated = kylix_flash:delegated(Req),
    nomatch = binary:match(iolist_to_binary(io_lib:format("~p", [Delegated])), "ey"),
    {_, Ref} = spawn_monitor(fun() -> exit(Delegated(Audience)) end),
    receive {'DOWN', Ref, _, _, {ok, Token}} -> Token; {'DOWN', Ref, _, _, {error, Why}} -> atom_to_binary(Why) end.

%% A part each second, without an end.
-spec stream(kylix_flash:request()) -> kylix_flash:response().
stream(_) -> kylix_flash:events(fun(N) -> timer:sleep(1000), {integer_to_binary(N), N + 1} end, 1).

-spec run() -> no_return().
run() ->
    ok = logger:set_primary_config(level, none),
    Tests = [
        {"options", fun options/0}, {"in and out", fun in_and_out/0}, {"what the server receives", fun asked_for/0}, {"callbacks that are not good", fun bad_callbacks/0},
        {"ID tokens that are not good", fun bad_id_tokens/0}, {"access tokens that are not for here", fun bad_access/0}, {"the cookie", fun the_cookie/0},
        {"where it goes after", fun next/0}, {"another site", fun other_site/0}, {"pages and programs", fun pages_and_programs/0},
        {"renewal", fun renewal/0}, {"renewal together", fun renewal_together/0}, {"renewal refused", fun renewal_refused/0}, {"renewal without a server", fun renewal_unavailable/0},
        {"the end of a session", fun ends/0}, {"introspection", fun introspection/0}, {"server that is not there", fun no_server/0},
        {"another API", fun another_api/0}, {"routes of a library", fun of_library/0},
        {"local accounts", fun local/0}, {"reserved routes", fun reserved/0}, {"what is open ends", fun open_ones/0}, {"a program of the terminal", fun terminal/0}, {"the file of its login", fun terminal_file/0}
    ],
    Me = self(),
    %% Each one has its own server, and one of them waits: they run at the same time.
    Refs = [begin {_, R} = spawn_monitor(fun() -> process_flag(trap_exit, true), Me ! {self(), passed(N, F)} end), R end || {N, F} <- Tests],
    Passed = length([yes || R <- Refs, receive {'DOWN', R, _, Pid, _} -> receive {Pid, Is} -> Is after 0 -> false end end]),
    io:format("login: ~w of ~w passed~n", [Passed, length(Tests)]),
    halt(Passed === length(Tests) ? 0 : 1).

-spec passed(binary(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() of ok -> true
    catch C:R:Stack -> io:format("FAIL ~ts: ~p:~0tp~n~tp~n", [Name, C, R, lists:sublist(Stack, 4)]), false
    end.

%% ------------------------------------------------------------------
%% The tests
%% ------------------------------------------------------------------

-spec options() -> ok.
options() ->
    Idp = idp(),
    Good = section(Idp),
    Wrong = fun(More) -> {error, Why} = kylix_auth:start(#{"authentication" => maps:merge(Good, More)}), Why end,
    [{option_not_used, _} = Wrong(M) || M <- [#{"hs256-secret" => binary:copy("s", 40)}, #{"jwks" => #{"keys" => [kylix_jwt:public_jwk(Idp.key, "k")]}}]],
    [{error, {missing_option, _}} = kylix_auth:start(#{"authentication" => maps:remove(K, Good)}) || K <- ["client-id", "redirect-uri"]],
    [{invalid_option, "redirect_uri"} = Wrong(#{"redirect-uri" => U}) || U <- ["http://app.example.com/auth/callback", "https://app.example.com/other", "https://a:b@app.example.com/auth/callback",
        "https://app.example.com/auth/callback?x=1", "https://app.example.com/auth/callback#x", "/auth/callback"]],
    {invalid_option, "scope"} = Wrong(#{"scope" => "profile"}),
    {invalid_option, "browser_login"} = Wrong(#{"browser-login" => "saml"}),
    {invalid_option, "post_logout_redirect_uri"} = Wrong(#{"post-logout-redirect-uri" => "http://app.example.com/"}),
    [{error, {_, _}} = kylix_auth:start(#{"authentication" => Good, "session" => S}) || S <- [#{"idle-timeout" => 0}, #{"idle-timeout" => "2x"}, #{"cookie-name" => "a b"}, #{"other" => 1}, "x"]],
    {error, {option_not_used, _}} = kylix_auth:start(#{"authentication" => #{"provider" => "oauth2", "issuer" => Idp.url, "audience" => ?AUDIENCE}, "session" => #{"idle-timeout" => 5}}),
    ets:insert(Idp.table, {without, "token_endpoint"}),
    {missing_oidc, "token_endpoint"} = Wrong(#{}),
    stopped(Idp).

-spec in_and_out() -> ok.
in_and_out() ->
    {Idp, App} = both(),
    #{status := 303, headers := #{"location" := "/auth/login?next=%2Fwho%3Fa%3D1"}} = page(App, "/who?a=1", #{}),
    #{status := 303, headers := #{"location" := "/who?a=1", "cache-control" := "no-store"}, jar := Jar} = came_in(Idp, App, "/who?a=1"),
    ["kylix_session"] = maps:keys(Jar),
    #{status := 200, body := "u-1", headers := #{"cache-control" := "no-store"}} = page(App, "/who", Jar),
    #{status := 200, body := Session} = page(App, "/auth/session", Jar),
    #{"user" := #{"id" := "u-1", "groups" := ["/devops"], "name" := "Ana", "kind" := "user"}} = json:decode(Session),
    %% Nothing of the server of identity goes to the browser.
    [nomatch = binary:match(Session, T) || {_, T} <- ets:lookup(Idp.table, token)],
    #{status := 200, body := "changed"} = asked(App, "POST", "/change", Jar, same()),
    #{status := 303, headers := #{"location" := Out}, jar := Left} = asked(App, "POST", "/auth/logout", Jar, same()),
    0 = map_size(Left),
    #{"id_token_hint" := _, "client_id" := "web", "post_logout_redirect_uri" := "http://localhost/"} = query(Out),
    %% Who kept the cookie has nothing.
    #{status := 401} = asked(App, "GET", "/who", Jar, []),
    #{status := 401} = page(App, "/auth/session", Jar),
    ok = until(fun() -> count(Idp, "/revoke") === 1 end),
    #{jar := Again} = came_in(Idp, App, "/"),
    #{status := 200, body := Body} = asked(App, "POST", "/auth/logout", Again, [{"accept", "application/json"} | same()]),
    #{"redirect" := Plain} = json:decode(Body),
    false = is_map_key("id_token_hint", query(Plain)),
    finished(Idp, App).

%% The server of the test refuses the code without the right verifier, address and secret; here is what goes in the address.
-spec asked_for() -> ok.
asked_for() ->
    {Idp, App} = both(),
    #{status := 303, headers := #{"location" := To}, jar := #{"kylix_session_login" := Sealed}} = page(App, "/auth/login", #{}),
    #{"response_type" := "code", "code_challenge_method" := "S256", "code_challenge" := Challenge, "state" := State, "nonce" := Nonce, "redirect_uri" := ?BACK, "scope" := "openid profile"} = query(To),
    true = byte_size(State) >= 43 andalso byte_size(Nonce) >= 43 andalso byte_size(Challenge) === 43,
    [nomatch = binary:match(Sealed, T) || T <- [State, Nonce]],
    #{headers := #{"location" := Other}} = page(App, "/auth/login", #{}),
    true = map_get("state", query(Other)) !== State,
    %% A server that takes the secret only in the form, and a client that has none.
    ets:insert(Idp.table, {methods, ["client_secret_post"]}),
    Form = app(section(Idp)),
    #{status := 303} = came_in(Idp, Form, "/"),
    ets:insert(Idp.table, {methods, ["none"]}),
    Public = app(maps:remove("client-secret", section(Idp))),
    #{status := 303} = came_in(Idp, Public, "/"),
    [ok = kylix_auth:stop(A.provider) || A <- [Form, Public]],
    finished(Idp, App).

-spec bad_callbacks() -> ok.
bad_callbacks() ->
    {Idp, App} = both(),
    Start = fun() -> #{headers := #{"location" := To}, jar := Jar} = page(App, "/auth/login", #{}), {approved(Idp, To), Jar} end,
    Back = fun(Query, Jar) -> #{status := Status, jar := After} = page(App, back(Query), Jar), {Status, is_map_key("kylix_session", After)} end,
    {Q1, J1} = Start(),
    [{400, false} = Back(Q, J1) || Q <- [#{}, maps:remove("state", Q1), Q1#{"state" := "x"}, Q1#{"iss" => "https://other"}]],
    %% The login of one browser in another one, and a cookie that somebody made.
    {Q2, J2} = Start(),
    {400, false} = Back(Q2, #{}),
    {Q3, J3} = Start(),
    {400, false} = Back(Q3, J2),
    #{"kylix_session_login" := <<First, Rest/binary>>} = J3,
    {400, false} = Back(Q3, #{"kylix_session_login" => <<(First === $A ? $B : $A), Rest/binary>>}),
    {400, false} = Back(Q3, #{"kylix_session_login" => "e30"}),
    %% Used once, also with a server that would take the code again.
    {303, true} = Back(Q3, J3),
    ets:insert(Idp.table, {reuse, true}),
    {400, false} = Back(Q3, J3),
    ets:delete(Idp.table, reuse),
    {Q4, J4} = Start(),
    {400, false} = Back(Q4#{"code" := "another"}, J4),
    {Q5, J5} = Start(),
    {403, false} = Back((maps:remove("code", Q5))#{"error" => "access_denied"}, J5),
    %% A server that says that it always sends iss, and an answer without it.
    ets:insert(Idp.table, {iss, true}),
    Strict = app(section(Idp)),
    #{headers := #{"location" := To}, jar := Jar} = page(Strict, "/auth/login", #{}),
    #{status := 400} = page(Strict, back(approved(Idp, To)), Jar),
    #{headers := #{"location" := To2}, jar := Jar2} = page(Strict, "/auth/login", #{}),
    #{status := 303} = page(Strict, back((approved(Idp, To2))#{"iss" => Idp.url}), Jar2),
    ok = kylix_auth:stop(Strict.provider),
    finished(Idp, App).

-spec bad_id_tokens() -> ok.
bad_id_tokens() ->
    {Idp, App} = both(),
    Now = erlang:system_time(second),
    Status = fun(Claims) -> ets:insert(Idp.table, {id, Claims}), #{status := S} = came_in(Idp, App, "/"), S end,
    303 = Status(#{}),
    303 = Status(#{"aud" => ["web", "other"], "azp" => "web"}),
    [{_, 403} = {C, Status(C)} || C <- [#{"iss" => "https://other"}, #{"aud" => "other"}, #{"aud" => ["web", "other"]}, #{"azp" => "other"}, #{"exp" => Now - 60}, #{"iat" => Now + 600},
        #{"nonce" => "x"}, #{"nonce" => null}, #{"at_hash" => "x"}, #{"sub" => ""}, #{"sub" => "u-2"}, #{"exp" => "never"}]],
    ets:insert(Idp.table, [{id, #{}}, {id_key, public_key:generate_key({namedCurve, ?secp256r1})}]),
    #{status := 403} = came_in(Idp, App, "/"),
    ets:delete(Idp.table, id_key),
    ets:insert(Idp.table, {no_id, true}),
    #{status := 403} = came_in(Idp, App, "/"),
    finished(Idp, App).

%% Who came in is somebody, and the token gives nothing in this application.
-spec bad_access() -> ok.
bad_access() ->
    {Idp, App} = both(),
    [begin ets:insert(Idp.table, {access, C}), #{status := 403, jar := Jar} = came_in(Idp, App, "/"), 0 = map_size(Jar) end || C <- [#{"aud" => "other-api"}, #{"iss" => "https://other"}, #{"sub" => "u-2"}]],
    finished(Idp, App).

-spec the_cookie() -> ok.
the_cookie() ->
    Idp = idp(),
    Secure = app((section(Idp))#{"redirect-uri" => "https://app.example.com/auth/callback"}),
    #{headers := #{"location" := To}, cookies := [<<"__Host-kylix_session_login=", _/binary>> = Login], jar := Jar} = page(Secure, "/auth/login", #{}),
    #{cookies := [<<"__Host-kylix_session=", _/binary>> = Cookie, <<"__Host-kylix_session_login=;", _/binary>>], jar := In} = page(Secure, back(approved(Idp, To)), Jar),
    [{_, true} = {A, binary:match(C, A) !== nomatch} || C <- [Login, Cookie], A <- ["HttpOnly", "Secure", "SameSite=Lax", "Path=/"]],
    nomatch = binary:match(Cookie, "Domain"),
    #{status := 200} = page(Secure, "/who", In),
    %% The name without the prefix is one that somebody else in the domain may have written.
    #{"__Host-kylix_session" := Token} = In,
    #{status := 401} = asked(Secure, "GET", "/who", #{"kylix_session" => Token}, []),
    ok = kylix_auth:stop(Secure.provider),
    App = app(section(Idp)),
    %% A token that was there before does not become a session, and the old session ends with the new one.
    #{headers := #{"location" := To1}, jar := Jar1} = page(App, "/auth/login", #{"kylix_session" => "of-the-attacker"}),
    #{jar := #{"kylix_session" := First} = J1} = page(App, back(approved(Idp, To1)), Jar1),
    true = First !== "of-the-attacker",
    #{headers := #{"location" := To2}, jar := Jar2} = page(App, "/auth/login", J1),
    #{jar := #{"kylix_session" := Second} = J2} = page(App, back(approved(Idp, To2)), Jar2),
    true = First !== Second,
    #{status := 401} = asked(App, "GET", "/who", J1, []),
    #{status := 200} = page(App, "/who", J2),
    %% The token of a session is not one for the header.
    #{status := 401} = asked(App, "GET", "/who", #{}, [{"authorization", <<"Bearer ", Second/binary>>}]),
    finished(Idp, App).

-spec next() -> ok.
next() ->
    {Idp, App} = both(),
    [begin
        #{headers := #{"location" := To}, jar := Jar} = page(App, <<"/auth/login?next=", (uri_string:quote(N))/binary>>, #{}),
        {_, #{status := 303, headers := #{"location" := "/"}}} = {N, page(App, back(approved(Idp, To)), Jar)}
     end || N <- ["https://evil.com", "//evil.com", "/\\evil.com", "/\t/evil.com", "/a\r\nx: y", "evil", "", "/é", <<"/", (binary:copy("a", 3000))/binary>>]],
    finished(Idp, App).

-spec other_site() -> ok.
other_site() ->
    {Idp, App} = both(),
    #{jar := Jar} = came_in(Idp, App, "/"),
    Status = fun(Path, Headers) -> #{status := S} = asked(App, "POST", Path, Jar, Headers), S end,
    [{_, _, 403} = {P, H, Status(P, H)} || P <- ["/change", "/auth/logout"], H <- [[], [{"sec-fetch-site", "cross-site"}], [{"sec-fetch-site", "same-site"}], [{"sec-fetch-site", "none"}],
        [{"origin", "https://evil.com"}], [{"origin", "null"}], [{"origin", "http://localhost.evil.com"}], [{"origin", "http://localhost:8080"}], [{"sec-fetch-site", "cross-site"}, {"origin", "http://localhost"}]]],
    [200 = Status("/change", H) || H <- [same(), [{"origin", "http://localhost"}]]],
    %% To open a socket is a GET.
    Upgrade = [{"connection", "Upgrade"}, {"upgrade", "websocket"}, {"sec-websocket-version", "13"}, {"sec-websocket-key", "dGhlIHNhbXBsZSBub25jZQ=="}],
    #{status := 403} = asked(App, "GET", "/who", Jar, [{"origin", "https://evil.com"} | Upgrade]),
    %% A program with a token in the header does not have this problem.
    #{status := 200} = asked(App, "POST", "/change", #{}, [{"authorization", <<"Bearer ", (access(Idp, #{}))/binary>>}]),
    #{status := 401} = asked(App, "POST", "/change", Jar, [{"authorization", "Bearer wrong"}]),
    finished(Idp, App).

-spec pages_and_programs() -> ok.
pages_and_programs() ->
    {Idp, App} = both(),
    #{status := 303} = asked(App, "GET", "/who", #{}, [{"sec-fetch-mode", "navigate"}]),
    [#{status := 401} = asked(App, M, "/who", #{}, H) || {M, H} <- [{"GET", []}, {"GET", [{"accept", "application/json"}]}, {"GET", [{"sec-fetch-mode", "cors"}, {"accept", "text/html"}]},
        {"GET", [{"accept", "text/html"}, {"authorization", "Bearer x"}]}]],
    #{status := 401} = asked(App, "POST", "/change", #{}, [{"accept", "text/html"}]),
    #{status := 200, headers := Public} = page(App, "/health", #{}),
    false = is_map_key("cache-control", Public),
    #{status := 405} = asked(App, "POST", "/auth/login", #{}, same()),
    #{status := 405} = asked(App, "GET", "/auth/logout", #{}, same()),
    finished(Idp, App).

%% The access token is short, and the person does not see it. The old refresh token would not be taken twice.
-spec renewal() -> ok.
renewal() ->
    {Idp, App} = both(),
    ets:insert(Idp.table, {life, 2}),
    #{jar := Jar} = came_in(Idp, App, "/"),
    1 = count(Idp, "/token"),
    #{status := 200} = page(App, "/who", Jar),
    1 = count(Idp, "/token"),
    [begin timer:sleep(2100), #{status := 200, body := "u-1"} = page(App, "/who", Jar) end || _ <- [1, 2]],
    3 = count(Idp, "/token"),
    %% New rights come with the new token.
    ets:insert(Idp.table, {access, #{"groups" => ["/other"]}}),
    timer:sleep(2100),
    #{body := Session} = page(App, "/auth/session", Jar),
    #{"user" := #{"groups" := ["/other"]}} = json:decode(Session),
    %% And one for another person is not taken.
    ets:insert(Idp.table, {access, #{"sub" => "u-2"}}),
    timer:sleep(2100),
    #{status := 401} = asked(App, "GET", "/who", Jar, []),
    finished(Idp, App).

-spec renewal_together() -> ok.
renewal_together() ->
    {Idp, App} = both(),
    ets:insert(Idp.table, [{life, 2}, {wait, 200}]),
    #{jar := Jar} = came_in(Idp, App, "/"),
    timer:sleep(2100),
    ets:insert(Idp.table, {life, 300}),
    Me = self(),
    Pids = [spawn(fun() -> #{status := S} = asked(App, "GET", "/who", Jar, []), Me ! {self(), S} end) || _ <- lists:seq(1, 50)],
    [200 = receive {P, S} -> S after 5000 -> none end || P <- Pids],
    2 = count(Idp, "/token"),
    finished(Idp, App).

-spec renewal_refused() -> ok.
renewal_refused() ->
    {Idp, App} = both(),
    ets:insert(Idp.table, {life, 2}),
    #{jar := Jar} = came_in(Idp, App, "/"),
    ets:insert(Idp.table, {refuse, true}),
    timer:sleep(2100),
    #{status := 303, headers := #{"location" := <<"/auth/login", _/binary>>}} = page(App, "/who", Jar),
    2 = count(Idp, "/token"),
    #{status := 401} = asked(App, "GET", "/who", Jar, []),
    2 = count(Idp, "/token"),
    finished(Idp, App).

%% The rights last as long as the token, and the session is there when the server comes back.
-spec renewal_unavailable() -> ok.
renewal_unavailable() ->
    {Idp, App} = both(),
    ets:insert(Idp.table, {life, 8}),
    #{jar := Jar} = came_in(Idp, App, "/"),
    ets:insert(Idp.table, {down, true}),
    timer:sleep(6100),
    #{status := 200} = page(App, "/who", Jar),
    timer:sleep(2100),
    #{status := 503} = page(App, "/who", Jar),
    ets:delete(Idp.table, down),
    #{status := 200} = page(App, "/who", Jar),
    finished(Idp, App).

-spec ends() -> ok.
ends() ->
    Idp = idp(),
    Idle = app(section(Idp), #{"idle-timeout" => "2", "absolute-timeout" => 60}),
    #{jar := Jar} = came_in(Idp, Idle, "/"),
    [begin timer:sleep(1000), #{status := 200} = page(Idle, "/who", Jar) end || _ <- [1, 2, 3]],
    timer:sleep(3100),
    #{status := 401} = asked(Idle, "GET", "/who", Jar, []),
    Absolute = app(section(Idp), #{"idle-timeout" => 60, "absolute-timeout" => 2, "cookie-name" => "loja"}),
    #{jar := #{"loja" := _} = Jar2} = came_in(Idp, Absolute, "/"),
    #{status := 200} = page(Absolute, "/who", Jar2),
    timer:sleep(3100),
    #{status := 401} = asked(Absolute, "GET", "/who", Jar2, []),
    ok = kylix_auth:stop(Idle.provider),
    finished(Idp, Absolute).

%% The server says at each request if the session is still there.
-spec introspection() -> ok.
introspection() ->
    Idp = idp(),
    App = app((section(Idp))#{"token-validation" => "introspection"}),
    #{jar := Jar} = came_in(Idp, App, "/"),
    #{status := 200, body := "u-1"} = page(App, "/who", Jar),
    ets:insert(Idp.table, {inactive, true}),
    #{status := 401} = asked(App, "GET", "/who", Jar, []),
    ets:delete(Idp.table, inactive),
    #{status := 401} = asked(App, "GET", "/who", Jar, []),
    finished(Idp, App).

-spec no_server() -> ok.
no_server() ->
    {Idp, App} = both(),
    #{headers := #{"location" := To}, jar := Jar} = page(App, "/auth/login", #{}),
    Query = approved(Idp, To),
    ets:insert(Idp.table, {down, true}),
    #{status := 503, jar := After} = page(App, back(Query), Jar),
    0 = map_size(After),
    finished(Idp, App).

%% In the name of who came in, and only what is for that API.
-spec another_api() -> ok.
another_api() ->
    Idp = idp(),
    ets:insert(Idp.table, {access, #{"aud" => [?AUDIENCE, "stock-api"]}}),
    App = app(section(Idp)),
    #{jar := Jar} = came_in(Idp, App, "/"),
    #{status := 200, body := Token} = page(App, "/other-api/stock-api", Jar),
    {ok, #{claims := #{"sub" := "u-1", "aud" := [_, "stock-api"]}}} = kylix_jwt:decode(Token),
    #{status := 200, body := "other_audience"} = page(App, "/other-api/bank-api", Jar),
    %% A token that came in the request stays here.
    #{status := 200, body := "no_session"} = asked(App, "GET", "/other-api/stock-api", #{}, [{"authorization", ~f"Bearer {{Token}}"}]),
    finished(Idp, App).

%% With a default, a route without a policy has it. Without one the application does not start.
-spec of_library() -> ok.
of_library() ->
    {Idp, #{provider := Provider} = App} = both(),
    %% What kylix_rpc:run/2 puts there
    Own = #{methods => #{}, topics => #{}, connections => counters:new(1, [])},
    Wsgi = fun(Security) ->
        Run = kylix_flash:wsgi([?MODULE, kylix_rpc], #{authenticator => Provider, security => Security}),
        fun(Environ, Start) -> Run(Environ#{"kylix.rpc" => Own}, Start) end
    end,
    Wrong = fun(Security) -> try Wsgi(Security) catch error:{security_error, Why} -> Why end end,
    {missing_policy, {kylix_rpc, _}} = Wrong(#{}),
    {unknown_default_policy, other} = Wrong(#{default => other}),
    [begin
        With = App#{wsgi => Wsgi(#{default => Default})},
        {Status, _} = {(sent(With, "POST", "/rpc", #{}, [], "{}")).status, Default},
        #{status := Status} = asked(With, "GET", "/topics/x", #{}, [])
    end || {Default, Status} <- [{signed, 401}, {deny, 403}]],
    Signed = App#{wsgi => Wsgi(#{default => signed})},
    #{jar := Jar} = came_in(Idp, Signed, "/"),
    #{status := 403} = sent(Signed, "POST", "/rpc", Jar, [], "{}"),
    #{status := 200} = sent(Signed, "POST", "/rpc", Jar, same(), "{}"),
    finished(Idp, App).

-spec local() -> ok.
local() ->
    {ok, Provider} = kylix_auth:start(#{"authentication" => #{"provider" => "local", "kdf-iterations" => 2000, "browser-login" => "form"}, "storage" => #{"driver" => "memory"},
        "session" => #{"cookie-name" => "notes"}}),
    {ok, Accounts} = kylix_auth:accounts(Provider),
    {ok, _} = kylix_local_auth:bootstrap_admin(Accounts, "ana", ?PASSWORD, "Ana"),
    App = #{wsgi => kylix_flash:wsgi(?MODULE, #{authenticator => Provider}), provider => Provider},
    #{status := 303, headers := #{"location" := "/auth/login?next=%2Fwho"}} = page(App, "/who", #{}),
    #{status := 303, headers := #{"location" := "/login?next=%2Fwho"}} = page(App, "/auth/login?next=/who", #{}),
    Form = fun(Password, Next) -> iolist_to_binary(uri_string:compose_query([{"username", "ana"}, {"password", Password}, {"next", Next}])) end,
    Send = fun(Body, Headers) -> sent(App, "POST", "/auth/login", #{}, [{"content-type", "application/x-www-form-urlencoded"} | Headers], Body) end,
    #{status := 303, headers := #{"location" := "/who"}, jar := Jar} = Send(Form(?PASSWORD, "/who"), same()),
    #{status := 303, headers := #{"location" := "/"}} = Send(Form(?PASSWORD, "//evil.com"), same()),
    #{status := 303, headers := #{"location" := "/login?next=%2Fwho&error=invalid_credentials"}, jar := None} = Send(Form("wrong", "/who"), same()),
    0 = map_size(None),
    %% A login that another site makes would put its own account in this browser.
    #{status := 403} = Send(Form(?PASSWORD, "/who"), [{"sec-fetch-site", "cross-site"}]),
    #{status := 200, body := Who} = page(App, "/who", Jar),
    true = byte_size(Who) > 0,
    Json = fun(Body) -> sent(App, "POST", "/auth/login", #{}, [{"content-type", "application/json"} | same()], iolist_to_binary(json:encode(Body))) end,
    #{status := 200, body := Said, jar := #{"notes" := Token} = Jar2} = Json(#{"username" => "ana", "password" => ?PASSWORD}),
    #{"user" := #{"name" := "Ana", "roles" := ["admin"]}, "expires_at" := _} = json:decode(Said),
    nomatch = binary:match(Said, Token),
    [#{status := 401} = Json(B) || B <- [#{"username" => "ana", "password" => "wrong"}, #{"username" => "ana"}, [], "x", #{"username" => 1, "password" => 2}]],
    #{status := 200, body := "changed"} = asked(App, "POST", "/change", Jar2, same()),
    #{status := 403} = asked(App, "POST", "/change", Jar2, []),
    #{status := 303, headers := #{"location" := "/"}} = asked(App, "POST", "/auth/logout", Jar, same()),
    #{status := 401} = asked(App, "GET", "/who", Jar, []),
    #{status := 200} = page(App, "/who", Jar2),
    #{status := 400} = page(App, "/auth/callback?state=x&code=y", #{}),
    kylix_auth:stop(Provider).

-spec reserved() -> ok.
reserved() ->
    {ok, Provider} = kylix_auth:start(#{"authentication" => #{"provider" => "local", "kdf-iterations" => 2000}, "storage" => #{"driver" => "memory"}}),
    %% Without the login of a browser, the paths are of the application, and a cookie is nothing.
    App = #{wsgi => kylix_flash:wsgi(?MODULE, #{authenticator => Provider}), provider => Provider},
    #{status := 404} = page(App, "/auth/login", #{}),
    #{status := 401} = page(App, "/who", #{"kylix_session" => "x"}),
    ok = kylix_auth:stop(Provider),
    {ok, Form} = kylix_auth:start(#{"authentication" => #{"provider" => "local", "kdf-iterations" => 2000, "browser-login" => "form"}, "storage" => #{"driver" => "memory"}}),
    Path = filename:absname(~s"kylix_login_taken"),
    ok = file:write_file(Path ++ ~s".erl", "-module(kylix_login_taken).\n-export([mine/1]).\n-route({\"/auth/session\", [get], mine}).\nmine(_) -> <<>>.\n"),
    {ok, Taken, Binary} = compile:file(Path, [binary]),
    {module, Taken} = code:load_binary(Taken, Path, Binary),
    ok = file:delete(Path ++ ~s".erl"),
    {reserved_route, {Taken, mine}} = try kylix_flash:wsgi(Taken, #{authenticator => Form}), none catch error:Why -> Why end,
    kylix_auth:stop(Form).

%% A stream and a socket that are open when the person leaves. A socket is asked by the message that it gets from time to time.
-spec open_ones() -> ok.
open_ones() ->
    {Idp, App} = both(),
    #{jar := Jar} = came_in(Idp, App, "/"),
    Me = self(),
    Pid = spawn_link(fun() -> #{status := 200, body := Body} = asked(App, "GET", "/stream", Jar, []), Me ! {self(), Body} end),
    timer:sleep(1500),
    #{status := 303} = asked(App, "POST", "/auth/logout", Jar, same()),
    Body = receive {Pid, B} -> B after 40000 -> error(still_open) end,
    true = length(binary:matches(Body, "data:")) in lists:seq(15, 27),
    Flash = kylix_flash:app(?MODULE, #{authenticator => App.provider}),
    Req = kylix_flash:received(Flash, kylix_flash:environ("GET", "/who", [], "")),
    Socket = fun(IsIn) -> #{app => Flash, function => {?MODULE, who}, req => Req#{still_in => () -> IsIn}, state => none, timer => none, streams => #{}, reason => none} end,
    {[{ping, ""}], _} = kylix_flash:websocket_info({kylix_flash, ask}, Socket(true)),
    {[{close, 1008, _}], _} = kylix_flash:websocket_info({kylix_flash, ask}, Socket(false)),
    finished(Idp, App).

%% The browser comes back to a port that is open only for it (kylix_cli_login, kaptain#37).
-spec terminal() -> ok.
terminal() ->
    Idp = idp(),
    ets:insert(Idp.table, {methods, ["none"]}),
    Options = #{issuer => Idp.url, client_id => "web", wait => 10},
    Browser = fun(Change) -> fun(Url) ->
        Query = approved(Idp, Url),
        Back = map_get("redirect_uri", query(Url)),
        <<"http://127.0.0.1:", _/binary>> = Back,
        _ = spawn(fun() ->
            %% One that is never used, a page that is not of it and somebody who does not know the state do not end it.
            #{port := Port} = uri_string:parse(Back),
            {ok, _} = gen_tcp:connect({127, 0, 0, 1}, Port, []),
            404 = visited(binary:replace(Back, "/auth/callback", "/favicon.ico")),
            400 = visited(<<Back/binary, "?code=x&state=other">>),
            200 = visited(<<Back/binary, "?", (iolist_to_binary(uri_string:compose_query(maps:to_list(Change(Query)))))/binary>>),
            timer:sleep(1000)
        end),
        ok
    end end,
    {ok, #{tokens := #{access := Access, refresh := _, sub := "u-1", until := Until}}} = kylix_cli_login:login(Options, Browser(Q -> Q)),
    true = Until > erlang:system_time(second) + 200,
    {ok, #{claims := #{"aud" := ?AUDIENCE}}} = kylix_jwt:decode(Access),
    {error, denied} = kylix_cli_login:login(Options, Browser(Q -> (maps:remove("code", Q))#{"error" => "access_denied"})),
    {error, refused} = kylix_cli_login:login(Options, Browser(Q -> Q#{"code" := "invented"})),
    {error, late} = kylix_cli_login:login(Options#{wait := 1}, _ -> ok),
    ets:insert(Idp.table, {down, yes}),
    {error, unavailable} = kylix_cli_login:login(Options, _ -> ok),
    {error, invalid_server} = kylix_cli_login:login(Options#{issuer := "http://id.example.com"}, _ -> ok),
    stopped(Idp).

-spec visited(binary()) -> integer().
visited(Url) ->
    #{port := Port, path := Path} = Parsed = uri_string:parse(Url),
    {ok, Socket} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(Socket, [~f"GET {{Path}}", [["?", Q] || #{query := Q} <- [Parsed]], " HTTP/1.1\r\nhost: 127.0.0.1\r\n\r\n"]),
    {ok, <<"HTTP/1.1 ", Status:3/binary, _/binary>>} = gen_tcp:recv(Socket, 0, 10000),
    gen_tcp:close(Socket),
    binary_to_integer(Status).

-spec terminal_file() -> ok.
terminal_file() ->
    Idp = idp(),
    ets:insert(Idp.table, {methods, ["none"]}),
    Dir = ~f"/tmp/kylix-cli-login-{{os:getpid()}}",
    File = ~f"{{Dir}}/inner/dev.json",
    {ok, Login} = kylix_cli_login:login(#{issuer => Idp.url, client_id => "web"}, fun(Url) ->
        _ = spawn(fun() -> 200 = visited(<<(map_get("redirect_uri", query(Url)))/binary, "?", (iolist_to_binary(uri_string:compose_query(maps:to_list(approved(Idp, Url)))))/binary>>) end), ok end),
    try
        {error, not_found} = kylix_cli_login:token(File),
        ok = kylix_cli_login:save(File, Login#{more => #{"server" => "https://k"}}),
        {ok, Info} = file:read_file_info(File),
        8#600 = element(8, Info) band 8#777,
        First = Login.tokens.access,
        {ok, #{token := First}} = kylix_cli_login:token(File),
        {ok, #{more := #{"server" := "https://k"}}} = kylix_cli_login:read(File),
        %% It is at the end: of twenty at the same time, one renews it, and the server would refuse a second use.
        #{tokens := Tokens} = Login,
        ok = kylix_cli_login:save(File, Login#{tokens := Tokens#{until => erlang:system_time(second) + 5}}),
        Before = count(Idp, "/token"),
        Me = self(),
        _ = [spawn_link(fun() -> Me ! {token, kylix_cli_login:token(File)} end) || _ <- lists:seq(1, 20)],
        [{ok, #{token := Second}}] = lists:usort([receive {token, T} -> T after 20000 -> late end || _ <- lists:seq(1, 20)]),
        true = Second =/= First,
        1 = count(Idp, "/token") - Before,
        %% Without the server, what there is goes on to its end, and then there is nothing.
        {ok, #{tokens := Now} = Kept} = kylix_cli_login:read(File),
        ets:insert(Idp.table, {down, yes}),
        ok = kylix_cli_login:save(File, Kept#{tokens := Now#{until => erlang:system_time(second) + 5}}),
        {ok, #{token := Second}} = kylix_cli_login:token(File),
        ok = kylix_cli_login:save(File, Kept#{tokens := Now#{until => 1}}),
        {error, unavailable} = kylix_cli_login:token(File),
        ets:delete(Idp.table, down),
        {ok, #{token := Third}} = kylix_cli_login:token(File),
        {ok, _} = kylix_cli_login:logout(File),
        1 = count(Idp, "/revoke"),
        {ok, Text} = file:read_file(File),
        nomatch = binary:match(Text, Third),
        [{error, ended}, {error, ended}] = [kylix_cli_login:token(File), kylix_cli_login:logout(File)],
        %% One that the server does not take any more
        ok = kylix_cli_login:save(File, Kept#{tokens := Now#{until => 1}}),
        {error, ended} = kylix_cli_login:token(File),
        ok = file:change_mode(File, 8#644),
        {error, unsafe_file} = kylix_cli_login:token(File),
        ok = file:write_file(File, "{"),
        ok = file:change_mode(File, 8#600),
        {error, invalid_file} = kylix_cli_login:token(File)
    after file:del_dir_r(Dir) end,
    stopped(Idp).

%% ------------------------------------------------------------------
%% The application and the browser
%% ------------------------------------------------------------------

-spec section(idp()) -> #{binary() => kylix_security:sec_val()}.
section(#{url := Url}) ->
    #{"provider" => "oauth2", "issuer" => Url, "audience" => ?AUDIENCE, "browser-login" => "oidc", "client-id" => "web", "client-secret" => ?SECRET, "redirect-uri" => ?BACK,
      "post-logout-redirect-uri" => "http://localhost/"}.

-spec app(#{binary() => kylix_security:sec_val()}) -> app().
app(Section) -> app(Section, #{}).

-spec app(#{binary() => kylix_security:sec_val()}, #{binary() => kylix_security:sec_val()}) -> app().
app(Section, Session) ->
    {ok, Provider} = kylix_auth:start(#{"authentication" => Section, "session" => Session}),
    #{wsgi => kylix_flash:wsgi(?MODULE, #{authenticator => Provider}), provider => Provider}.

-spec both() -> {idp(), app()}.
both() -> Idp = idp(), {Idp, app(section(Idp))}.

-spec finished(idp(), app()) -> ok.
finished(Idp, #{provider := Provider}) -> ok = kylix_auth:stop(Provider), stopped(Idp).

%% What a browser says of a page of the same address.
-spec same() -> headers().
same() -> [{"sec-fetch-site", "same-origin"}].

-spec page(app(), binary(), jar()) -> answer().
page(App, Path, Jar) -> asked(App, "GET", Path, Jar, [{"accept", "text/html,*/*"}, {"sec-fetch-mode", "navigate"}]).

-spec asked(app(), binary(), binary(), jar(), headers()) -> answer().
asked(App, Method, Path, Jar, Headers) -> sent(App, Method, Path, Jar, Headers, "").

-spec sent(app(), binary(), binary(), jar(), headers(), binary()) -> answer().
sent(#{wsgi := Wsgi}, Method, Path, Jar, Headers, Body) ->
    Cookies = [{"cookie", iolist_to_binary(lists:join("; ", [[N, "=", V] || N := V <- Jar]))} || map_size(Jar) > 0],
    %% As the server marks a request for a WebSocket
    IsSocket = lists:keymember("upgrade", 1, Headers),
    {<<Code:3/binary, _/binary>>, Got, Data} = kylix_flash:request((Environ, Start) -> Wsgi(IsSocket ? Environ#{"kylix.upgrade" => true} : Environ, Start), Method, Path, [{"host", "localhost"} | Cookies ++ Headers], Body),
    Pairs = [{string:lowercase(iolist_to_binary(N)), iolist_to_binary(V)} || {N, V} <- Got],
    After = lists:foldl(fun({"set-cookie", C}, J) -> kept(C, J); (_, J) -> J end, Jar, Pairs),
    #{status => binary_to_integer(Code), headers => maps:from_list(Pairs), body => Data, jar => After, cookies => [C || {"set-cookie", C} <- Pairs]}.

-spec kept(binary(), jar()) -> jar().
kept(Cookie, Jar) ->
    [Pair | Rest] = binary:split(Cookie, "; ", [global]),
    [Name, Value] = binary:split(Pair, "="),
    lists:member("Max-Age=0", Rest) ? maps:remove(Name, Jar) : Jar#{Name => Value}.

-spec came_in(idp(), app(), Next :: binary()) -> answer().
came_in(Idp, App, Next) ->
    #{status := 303, headers := #{"location" := To}, jar := Jar} = page(App, <<"/auth/login?next=", (uri_string:quote(Next))/binary>>, #{}),
    page(App, back(approved(Idp, To)), Jar).

-spec back(#{binary() => binary()}) -> binary().
back(Query) -> <<"/auth/callback?", (iolist_to_binary(uri_string:compose_query(maps:to_list(Query))))/binary>>.

-spec query(binary()) -> #{binary() => binary()}.
query(Url) -> #{query := Q} = uri_string:parse(Url), #{K => V || {K, V} <- uri_string:dissect_query(Q)}.

-spec until(fun(() -> boolean())) -> ok.
until(Is) -> Is() ? ok : begin timer:sleep(20), until(Is) end.

%% ------------------------------------------------------------------
%% The server of identity
%% ------------------------------------------------------------------

%% The person said yes there.
-spec approved(idp(), binary()) -> #{binary() => binary()}.
approved(#{table := T}, Url) ->
    #{"code_challenge" := Challenge, "nonce" := Nonce, "redirect_uri" := Redirect, "state" := State, "client_id" := "web"} = query(Url),
    Code = kylix_session:new_token(),
    ets:insert(T, {{code, Code}, Challenge, Nonce, Redirect}),
    #{"code" => Code, "state" => State}.

-spec count(idp(), binary()) -> non_neg_integer().
count(#{table := T}, Path) -> ets:lookup_element(T, {asked, Path}, 2, 0).

-spec stopped(idp()) -> ok.
stopped(#{pid := Pid, table := T}) -> unlink(Pid), exit(Pid, kill), ets:delete(T), ok.

-spec idp() -> idp().
idp() ->
    T = ets:new(idp, [public]),
    Key = public_key:generate_key({namedCurve, ?secp256r1}),
    Me = self(),
    Pid = spawn_link(fun() ->
        {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}, {packet, http_bin}, {backlog, 128}, {ip, {127, 0, 0, 1}}]),
        {ok, Port} = inet:port(Listen),
        Me ! {self(), Port},
        receive {go, Idp} -> accepting(Listen, Idp) end
    end),
    receive {Pid, Port} ->
        Idp = #{url => ~f"http://127.0.0.1:{{Port}}", table => T, pid => Pid, key => Key},
        Pid ! {go, Idp},
        Idp
    end.

-spec accepting(gen_tcp:socket(), idp()) -> no_return().
accepting(Listen, Idp) ->
    {ok, Socket} = gen_tcp:accept(Listen),
    Pid = spawn(fun() -> receive go -> served(Socket, Idp) end end),
    _ = gen_tcp:controlling_process(Socket, Pid),
    Pid ! go,
    accepting(Listen, Idp).

-spec served(gen_tcp:socket(), idp()) -> ok.
served(Socket, #{table := T} = Idp) ->
    {ok, {http_request, _, {abs_path, Path}, _}} = gen_tcp:recv(Socket, 0),
    Headers = headers(Socket),
    ok = inet:setopts(Socket, [{packet, raw}]),
    Form = case Headers of
        #{"content-length" := N} when N !== "0" -> {ok, B} = gen_tcp:recv(Socket, binary_to_integer(N)), #{K => V || {K, V} <- uri_string:dissect_query(B)};
        _ -> #{}
    end,
    ets:update_counter(T, {asked, Path}, 1, {{asked, Path}, 0}),
    timer:sleep(ets:lookup_element(T, wait, 2, 0)),
    {Status, Json} = ets:member(T, down) ? {503, #{}} : answered(Path, Form, maps:get("authorization", Headers, none), Idp),
    Out = iolist_to_binary(json:encode(Json)),
    _ = gen_tcp:send(Socket, [~f"HTTP/1.1 {{Status}} x\r\ncontent-type: application/json\r\nconnection: close\r\ncontent-length: {{byte_size(Out)}}\r\n\r\n", Out]),
    gen_tcp:close(Socket).

-spec headers(gen_tcp:socket()) -> #{binary() => binary()}.
headers(Socket) ->
    case gen_tcp:recv(Socket, 0) of
        {ok, {http_header, _, Name, _, Value}} -> (headers(Socket))#{string:lowercase(is_atom(Name) ? atom_to_binary(Name) : Name) => Value};
        {ok, http_eoh} -> #{}
    end.

-spec answered(binary(), #{binary() => binary()}, binary() | none, idp()) -> {100..599, kylix_jwt:json()}.
answered("/.well-known/openid-configuration", _, _, #{url := Url, table := T}) ->
    Endpoint = fun(P) -> <<Url/binary, P/binary>> end,
    All = #{"issuer" => Url, "jwks_uri" => Endpoint("/keys"), "authorization_endpoint" => Endpoint("/authorize"), "token_endpoint" => Endpoint("/token"),
        "revocation_endpoint" => Endpoint("/revoke"), "end_session_endpoint" => Endpoint("/logout"), "introspection_endpoint" => Endpoint("/introspect"),
        "token_endpoint_auth_methods_supported" => ets:lookup_element(T, methods, 2, ["client_secret_basic", "client_secret_post"]),
        "authorization_response_iss_parameter_supported" => ets:member(T, iss)},
    {200, maps:remove(ets:lookup_element(T, without, 2, none), All)};
answered("/keys", _, _, #{key := Key}) -> {200, #{"keys" => [kylix_jwt:public_jwk(Key, "k")]}};
answered(Path, Form, Authorization, #{table := T} = Idp) ->
    Basic = <<"Basic ", (base64:encode("web:secret%3Aof%20the%20web%25"))/binary>>,
    IsKnown = case ets:lookup_element(T, methods, 2, []) of
        [] -> Authorization === Basic;
        ["client_secret_post"] -> Authorization === none andalso maps:get("client_secret", Form, none) === ?SECRET;
        ["none"] -> Authorization === none andalso maps:get("client_id", Form, none) === "web"
    end,
    IsKnown ? of_client(Path, Form, Idp) : {401, #{"error" => "invalid_client"}}.

-spec of_client(binary(), #{binary() => binary()}, idp()) -> {100..599, kylix_jwt:json()}.
of_client("/token", #{"grant_type" := "authorization_code", "code" := Code, "code_verifier" := Verifier, "redirect_uri" := Redirect}, #{table := T} = Idp) ->
    Challenge = kylix_jwt:encode64(crypto:hash(sha256, Verifier)),
    Found = ets:lookup(T, {code, Code}),
    ets:member(T, reuse) orelse ets:delete(T, {code, Code}),
    case Found of
        [{_, Challenge, Nonce, Redirect}] -> {200, tokens(Idp, #{"nonce" => Nonce})};
        _ -> {400, #{"error" => "invalid_grant"}}
    end;
of_client("/token", #{"grant_type" := "refresh_token", "refresh_token" := Refresh}, #{table := T} = Idp) ->
    case not ets:member(T, refuse) andalso ets:take(T, {refresh, Refresh}) of
        [_] -> {200, tokens(Idp, #{})};
        _ -> {400, #{"error" => "invalid_grant"}}
    end;
of_client("/introspect", #{"token" := Token}, #{table := T}) ->
    {ok, #{claims := Claims}} = kylix_jwt:decode(Token),
    {200, ets:member(T, inactive) ? #{"active" => false} : Claims#{"active" => true}};
of_client("/revoke", #{"token" := Refresh, "token_type_hint" := "refresh_token"}, #{table := T}) -> [_] = ets:take(T, {refresh, Refresh}), {200, #{}};
of_client(_, _, _) -> {404, #{}}.

-spec tokens(idp(), kylix_jwt:claims()) -> kylix_jwt:claims().
tokens(#{table := T, url := Url, key := Key} = Idp, More) ->
    Access = access(Idp, ets:lookup_element(T, access, 2, #{})),
    <<Half:16/binary, _/binary>> = crypto:hash(sha256, Access),
    Now = erlang:system_time(second),
    Id = maps:merge(#{"iss" => Url, "aud" => "web", "sub" => "u-1", "iat" => Now, "exp" => Now + 300, "at_hash" => kylix_jwt:encode64(Half)}, maps:merge(More, ets:lookup_element(T, id, 2, #{}))),
    Refresh = kylix_session:new_token(),
    ets:insert(T, [{{refresh, Refresh}}, {token, Refresh}]),
    All = #{"access_token" => Access, "token_type" => "Bearer", "expires_in" => ets:lookup_element(T, life, 2, 300), "refresh_token" => Refresh,
        "id_token" => kylix_jwt:sign("ES256", Id, ets:lookup_element(T, id_key, 2, Key), #{"kid" => "k"})},
    ets:member(T, no_id) ? maps:remove("id_token", All) : All.

-spec access(idp(), kylix_jwt:claims()) -> binary().
access(#{table := T, url := Url, key := Key}, More) ->
    Now = erlang:system_time(second),
    kylix_jwt:sign("ES256", maps:merge(#{"iss" => Url, "aud" => ?AUDIENCE, "sub" => "u-1", "name" => "Ana", "groups" => ["/devops"], "iat" => Now, "exp" => Now + ets:lookup_element(T, life, 2, 300)}, More), Key, #{"kid" => "k"}).
