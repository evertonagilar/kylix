%% The login in a browser, for an application of kylix_flash whose authenticator has one (#202, #203). It answers:
%%
%%     GET  /auth/login?next=/notes    goes to the server of identity, or to the page of the application that asks for the password
%%     POST /auth/login                username and password, in a form or in JSON: only of the local accounts
%%     GET  /auth/callback             from the server of identity
%%     GET  /auth/session              who came in, as JSON, or 401
%%     POST /auth/logout               ends the session
%%
%% The browser gets a cookie with a random text, that JavaScript cannot read, and nothing else. A request with this cookie that
%% changes something, or that opens a WebSocket, has to come from a page of this same address: see is_same_origin/2.
-module(kylix_login).
-use_helper([kylix_request, kylix_response]).
-export([paths/0, web/1, login/1, callback/1, logout/1, session/1]).
-export([credential/2, is_same_origin/2, challenge/2, cookie_name/2, profile/1, delegated/3]).
-export_type([web/0, undelegated/0]).

%% form: the password is asked for here. redirect: by a server of identity. origin: the address of the browser, when it is not the
%% one of the header Host. cookie: its name, for two programs in one machine.
-type web() :: #{login := form | redirect, cookie := binary(), login_page => binary(), origin => binary()}.
%% no_session: who asks did not come in by a server of identity with a browser. other_audience: the token is not for that API.
-type undelegated() :: no_session | other_audience | unavailable.
-type request() :: kylix_flash:request().
-type response() :: kylix_flash:response().

-define(MAX_NEXT, 2000).

-spec paths() -> [{Path :: binary(), Methods :: [atom()], Function :: atom()}].
paths() -> [{"/auth/login", [get, post], login}, {"/auth/callback", [get], callback}, {"/auth/session", [get], session}, {"/auth/logout", [post], logout}].

%% What the authenticator says of the login, or none.
-spec web(kylix_security:provider_handle() | none) -> web() | none.
web(#{module := Module, state := State}) ->
    _ = code:ensure_loaded(Module),
    erlang:function_exported(Module, web, 1) ? Module:web(State) : none;
web(_) -> none.

%% ------------------------------------------------------------------
%% The endpoints
%% ------------------------------------------------------------------

-spec login(request()) -> response().
login(Req) ->
    #{authenticator := #{module := Module, state := State}, web := Web} = kylix_flash:security(),
    case {Req.method, Web.login} of
        {"GET", form} -> to(with_next(page(Web), next(Req.query, Req)));
        {"GET", redirect} ->
            case Module:login_url(State, next(Req.query, Req)) of
                {ok, Url, Sealed} -> kylix_flash:set_cookie(to(Url), sealed_name(Web, Req), Sealed, (cookie_options(Web, Req))#{max_age => 600});
                {error, _} -> plain(503, "The server of identity does not answer. Try again in a moment.\n")
            end;
        {"POST", form} -> is_same_origin(Req, Web) ? entered(Req, Module, State, Web) : other_origin();
        {"POST", redirect} -> plain(405, "The password is only given to the server of identity.\n")
    end.

-spec entered(request(), module(), kylix_security:sec_val(), web()) -> response().
entered(Req, Module, State, Web) ->
    IsJson = is_json(Req.header("content-type")),
    Given = IsJson ? Req.json() : Req.form(),
    {Name, Password} = case Given of
        #{"username" := N, "password" := P} when is_binary(N), is_binary(P) -> {N, P};
        _ -> {<<>>, <<>>}
    end,
    Next = next(is_map(Given) ? Given : #{}, Req),
    case Module:login(State, Name, Password, #{remote_addr => maps:get("REMOTE_ADDR", Req.environ, <<>>)}) of
        {ok, #{principal := Principal, expires_at := Until} = Login} ->
            Answer = IsJson ? {200, {json, #{"user" => profile(Principal), "expires_at" => Until}}} : to(Next),
            came_in(Answer, Login, Module, State, Web, Req);
        {error, Why} ->
            Status = Why === unavailable ? 503 : 401,
            Code = Why === unavailable ? "unavailable" : "invalid_credentials",
            IsJson ? no_store({Status, {json, #{"error" => Code}}}) : to(with_query(with_next(page(Web), Next), "error", Code))
    end.

%% The session is a new one, and the one that the browser had ends: nobody comes in with a token that was there before.
-spec came_in(response(), #{token := binary(), expires_at := integer(), _ => _}, module(), kylix_security:sec_val(), web(), request()) -> response().
came_in(Answer, #{token := Token, expires_at := Until}, Module, State, Web, Req) ->
    case Req.cookie(cookie_name(Web, Req)) of
        Old when is_binary(Old), Old =/= <<>> -> Module:logout(State, Old);
        _ -> ok
    end,
    kylix_flash:set_cookie(no_store(Answer), cookie_name(Web, Req), Token, (cookie_options(Web, Req))#{max_age => max(1, Until - erlang:system_time(second))}).

-spec callback(request()) -> response().
callback(Req) ->
    #{authenticator := #{module := Module, state := State}, web := Web} = kylix_flash:security(),
    Sealed = Req.cookie(sealed_name(Web, Req)),
    Answer = case Web.login === redirect ? Module:handle_callback(State, Req.query, Sealed) : {error, invalid_callback} of
        {ok, Login, Next} -> came_in(to(Next), Login, Module, State, Web, Req);
        %% Another tab came in first, or the person went back in the browser.
        {error, invalid_callback} -> is_in(Req) ? to(home()) : plain(400, "This login is not valid any more. Start again.\n");
        {error, denied} -> plain(403, "The login was not completed.\n");
        {error, unavailable} -> plain(503, "The server of identity does not answer. Try again in a moment.\n");
        {error, _} -> plain(403, "This account cannot use this application.\n")
    end,
    kylix_flash:set_cookie(no_store(Answer), sealed_name(Web, Req), "", (cookie_options(Web, Req))#{max_age => 0}).

-spec session(request()) -> response().
session(Req) ->
    case kylix_flash:authenticated(Req) of
        {ok, Principal} -> no_store({200, {json, #{"user" => profile(Principal)}}});
        {error, unavailable} -> no_store({503, {json, #{"error" => "unavailable"}}});
        {error, _} -> no_store({401, {json, #{"error" => "unauthenticated"}}})
    end.

%% A form goes on to the server of identity, for the person to leave it too. Who asked for JSON gets the address, without the token
%% that is a hint in it: JavaScript never sees one.
-spec logout(request()) -> response().
logout(Req) ->
    #{authenticator := #{module := Module, state := State}, web := Web} = kylix_flash:security(),
    case is_same_origin(Req, Web) of
        false -> other_origin();
        true ->
            IsJson = is_json(Req.header("accept")),
            Left = case Req.cookie(cookie_name(Web, Req)) of
                Token when is_binary(Token), Token =/= <<>> -> Module:logout(State, Token);
                _ -> ok
            end,
            Answer = case {Left, IsJson} of
                %% The session is there, so the cookie stays: who thinks that it ended leaves the computer open.
                {{error, _}, true} -> no_store({503, {json, #{"error" => "unavailable"}}});
                {{error, _}, false} -> plain(503, "The session could not be ended. Try again in a moment.\n");
                {{ok, _, Url}, true} -> {200, {json, #{"redirect" => Url}}};
                {_, true} -> {200, {json, #{"redirect" => null}}};
                {{ok, Url, _}, false} -> to(Url);
                {_, false} -> to(home())
            end,
            Left === {error, unavailable} ? Answer : kylix_flash:set_cookie(no_store(Answer), cookie_name(Web, Req), "", (cookie_options(Web, Req))#{max_age => 0})
    end.

%% ------------------------------------------------------------------
%% For kylix_flash, in the other requests
%% ------------------------------------------------------------------

-spec credential(web() | none, request()) -> kylix_security:credential().
credential(none, _) -> #{kind => none};
credential(Web, Req) ->
    case Req.cookie(cookie_name(Web, Req)) of
        Token when is_binary(Token), Token =/= <<>> -> #{kind => session, token => Token};
        _ -> #{kind => none}
    end.

%% See kylix_flash:delegated/1. Who has accounts of their own has no token for another API.
-spec delegated(kylix_security:provider_handle() | none, kylix_security:credential(), Audience :: binary()) -> {ok, binary()} | {error, undelegated()}.
delegated(#{module := Module, state := State}, #{kind := session, token := Token}, Audience) ->
    erlang:function_exported(Module, delegated, 3) ? Module:delegated(State, Token, Audience) : {error, no_session};
delegated(_, _, _) -> {error, no_session}.

%% The browser sends the cookie also in what another site makes it ask for. It says where a request comes from, and a page cannot
%% change that: Sec-Fetch-Site, or Origin in the older ones. Without any of the two it is refused.
-spec is_same_origin(request(), web()) -> boolean().
is_same_origin(Req, Web) ->
    case Req.header("sec-fetch-site") of
        undefined ->
            case {Req.header("origin"), Web} of
                {undefined, _} -> false;
                {Origin, #{origin := Ours}} -> Origin === Ours;
                {Origin, _} -> host_of(Origin) === Req.header("host")
            end;
        Site -> Site === "same-origin"
    end.

-spec host_of(binary()) -> binary() | none.
host_of(Origin) ->
    case binary:split(Origin, "://") of
        [Scheme, Host] when Scheme === "http"; Scheme === "https" -> Host;
        _ -> none
    end.

%% A person that opens a page goes to the login, and comes back to it. A program that asks has the 401.
-spec challenge(web() | none, request()) -> {redirect, binary()} | none.
challenge(none, _) -> none;
challenge(_, Req) ->
    IsPage = Req.environ."REQUEST_METHOD" === "GET" andalso Req.header("authorization") === undefined andalso case Req.header("sec-fetch-mode") of
        undefined -> binary:match(Req.header("accept") ?? "", "text/html") =/= nomatch;
        Mode -> Mode === "navigate"
    end,
    case IsPage of
        true ->
            Path = uri_string:quote(<<(script())/binary, (Req.path)/binary>>, ~s"/"),
            Query = Req.environ?."QUERY_STRING" ?? "",
            {redirect, with_next(<<(script())/binary, "/auth/login">>, Query === "" ? Path : <<Path/binary, "?", Query/binary>>)};
        false -> none
    end.

%% __Host-: the browser only takes it by HTTPS, and from this very host.
-spec cookie_name(web(), request()) -> binary().
cookie_name(#{cookie := Name} = Web, _) ->
    case is_secure(Web) of
        true -> script() === "" ? <<"__Host-", Name/binary>> : <<"__Secure-", Name/binary>>;
        false -> Name
    end.

-spec sealed_name(web(), request()) -> binary().
sealed_name(Web, Req) -> <<(cookie_name(Web, Req))/binary, "_login">>.

-spec is_secure(web()) -> boolean().
is_secure(#{origin := "https://" ++ _}) -> true;
is_secure(_) -> kylix_flash:is_cookie_secure().

%% lax: the browser comes from the server of identity with the cookie, and a form of another site goes without it.
-spec cookie_options(web(), request()) -> kylix_flash:cookie_options().
cookie_options(Web, _) -> #{http_only => true, same_site => lax, secure => is_secure(Web), path => <<(script())/binary, "/">>}.

%% What may be shown of who came in. Not the claims, nor the attributes.
-spec profile(kylix_security:principal()) -> #{binary() => binary() | [binary()] | null}.
profile(#{subject := #{issuer := Issuer, id := Id}, kind := Kind, groups := Groups, roles := Roles, permissions := Permissions} = Principal) ->
    #{"id" => Id, "issuer" => Issuer, "kind" => atom_to_binary(Kind), "name" => maps:get(display_name, Principal, null),
      "groups" => Groups, "roles" => Roles, "permissions" => Permissions}.

%% ------------------------------------------------------------------

-spec is_in(request()) -> boolean().
is_in(Req) -> element(1, kylix_flash:authenticated(Req)) === ok.

-spec script() -> binary().
script() -> kylix_flash:script().

-spec page(web()) -> binary().
page(Web) -> <<(script())/binary, (Web?.login_page ?? "/login")/binary>>.

-spec home() -> binary().
home() -> <<(script())/binary, "/">>.

%% Only a place of this same address: "//evil.com" and "/\evil.com" are of another one.
-spec next(#{binary() => _}, request()) -> binary().
next(#{"next" := <<"/", Rest/binary>> = Next}, _) when byte_size(Next) =< ?MAX_NEXT ->
    IsOther = case Rest of <<C, _/binary>> -> C in [$/, $\\]; _ -> false end,
    IsPlain = [C || <<C>> <= Next, C =< 32 orelse C >= 127 orelse C === $\\] === [],
    not IsOther andalso IsPlain ? Next : home();
next(_, _) -> home().

-spec with_next(binary(), binary()) -> binary().
with_next(Url, Next) -> Next === home() ? Url : with_query(Url, "next", Next).

-spec with_query(binary(), binary(), binary()) -> binary().
with_query(Url, Name, Value) ->
    Mark = binary:match(Url, "?") === nomatch ? "?" : "&",
    <<Url/binary, Mark/binary, (iolist_to_binary(uri_string:compose_query([{Name, Value}])))/binary>>.

%% 303: whatever the method was, the next one is GET.
-spec to(binary()) -> response().
to(Url) -> {303, [{"location", Url}, {"cache-control", "no-store"}], ""}.

-spec plain(kylix_flash:status(), binary()) -> response().
plain(Status, Text) -> {Status, [{"content-type", "text/plain; charset=utf-8"}, {"cache-control", "no-store"}], Text}.

-spec other_origin() -> response().
other_origin() -> plain(403, "This request comes from another site.\n").

-spec no_store(response()) -> response().
no_store({Status, Body}) -> {Status, [{"cache-control", "no-store"}], Body};
no_store(Response) -> Response.

-spec is_json(binary() | undefined) -> boolean().
is_json(undefined) -> false;
is_json(Type) -> binary:match(string:lowercase(Type), "application/json") =/= nomatch.
