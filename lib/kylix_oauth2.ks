%% The authenticator `oauth2` (#201): a bearer token of an authorization server, that is a JWT (RFC 9068) or a text that only the
%% server understands (RFC 7662). EMSBus, Keycloak and KAuth are servers of this one provider.
%%
%%     ok = kylix_security:register_provider(authenticator, oauth2, kylix_oauth2),
%%     {ok, Provider} = kylix_security:start_provider(authenticator, oauth2, #{
%%         issuer => "https://sso.example.com/realms/loja", audience => "loja-api"}),
%%
%% docs/SECURITY.md has the options. One that is not known is an error, and so is one that the way of validation does not use.
-module(kylix_oauth2).
-behaviour(kylix_authenticator).
-include("kylix_session.hrl").
-export([init/1, close/1, capabilities/1, authenticate/3, verify_jwt/2, names/1]).
-export([web/1, login_url/2, handle_callback/3, logout/2, delegated/3]).
-export_type([options/0, state/0, claim/0]).

%% jwt: the signature is verified here. introspection: each token is a question to the server.
-enum token_validation { jwt, introspection }.

%% oidc: a person comes in with a browser, by the authorization code with PKCE (#202). The rest of the application has a session.
-enum browser_login { oidc }.

%% Where a value is in the claims: the name, or the way to it, "realm_access.roles" or ["realm_access", "roles"].
-type claim() :: string() | [string()].

-type options() :: #{
    issuer := string(),
    audience := string() | [string()],
    token_validation => token_validation(),
    client_id => string(),
    client_secret => string(),
    browser_login => browser_login(),
    redirect_uri => string(),
    post_logout_redirect_uri => string(),
    scope => string(),
    idle_timeout => pos_integer(),
    absolute_timeout => pos_integer(),
    cookie_name => string(),
    session_store => kylix_session:store(),
    algorithms => [string()],
    token_types => [string()],
    clock_skew => 0..300,
    jwks_uri => string(),
    jwks => kylix_jwt:jwk(),
    hs256_secret => binary(),
    introspection_uri => string(),
    introspection_cache => non_neg_integer(),
    groups_claim => claim(),
    roles_claim => claim(),
    permissions_claim => claim(),
    role_map => #{string() => string()},
    allowed_clients => [string()],
    kind => kylix_security:principal_kind() | string(),
    kind_claim => claim(),
    client_kinds => #{string() => kylix_security:principal_kind() | string()},
    cacertfile => string(),
    timeout => pos_integer(),
    refresh => pos_integer(),
    max_age => pos_integer(),
    wait => non_neg_integer()
}.
-type keys() :: {fixed, [kylix_jwt:key()]} | {issuer, kylix_issuer:issuer()}.
-type state() :: #{options := options(), audiences := [binary()], keys := keys(), browser => browser()}.
-type browser() :: #{client := kylix_oidc:client(), sessions := kylix_session:sessions(), web := kylix_login:web()}.
%% What a session has. until and renew_at are of its access token, in the seconds of the system.
-type kept() :: #{tokens := kylix_oidc:tokens(), principal := kylix_security:principal(), until := number(), renew_at := number()}.
-type identified() :: kylix_security:authn_result() | {ok, kylix_security:principal(), kylix_session:bound()}.
-type config_error() :: {atom(), binary()}.

-define(NAMES, [issuer, audience, token_validation, client_id, client_secret, algorithms, token_types, clock_skew, jwks_uri, jwks, hs256_secret,
    introspection_uri, introspection_cache, groups_claim, roles_claim, permissions_claim, role_map, allowed_clients, kind, kind_claim, client_kinds,
    cacertfile, timeout, refresh, max_age, wait, browser_login, redirect_uri, post_logout_redirect_uri, scope]).
-define(SESSION_NAMES, [idle_timeout, absolute_timeout, cookie_name]).
-define(ONLY_JWT, [algorithms, token_types, jwks_uri, jwks, hs256_secret, max_age, refresh]).
-define(ONLY_INTROSPECTION, [introspection_uri, introspection_cache]).
-define(ONLY_BROWSER, [redirect_uri, post_logout_redirect_uri, scope, idle_timeout, absolute_timeout, cookie_name, session_store]).
-define(DEFAULTS, #{token_validation => jwt, clock_skew => 60, token_types => ["at+jwt", "jwt"], introspection_cache => 0,
    groups_claim => "groups", roles_claim => "roles", permissions_claim => "permissions", kind => user,
    scope => "openid profile", idle_timeout => 1800, absolute_timeout => 28800, cookie_name => "kylix_session"}).

%% ------------------------------------------------------------------
%% The start: everything of the configuration that is wrong is found here
%% ------------------------------------------------------------------

%% A server that does not answer yet does not stop the program: the tokens are refused, as unavailable, until it does. One that
%% answers something wrong does.
-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, state()} | {error, config_error()}.
init(Given) ->
    maybe
        ok ?= known(Given),
        Options = maps:merge(?DEFAULTS, #{K => (K in [token_validation, browser_login] ? way(V) : V) || K := V <- Given}),
        ok ?= checked(Options),
        ok ?= used(Given, Options.token_validation),
        ok ?= browser_used(Given),
        {ok, Algorithms} ?= algorithms(Options),
        {ok, Keys} ?= started(Options),
        Audience = Options.audience,
        State = #{options => Options#{algorithms => Algorithms}, audiences => is_list(Audience) ? Audience : [Audience], keys => Keys},
        with_browser(State)
    end.

%% From a file of configuration it comes as text.
-spec way(kylix_security:sec_val()) -> kylix_security:sec_val().
way("jwt") -> jwt;
way("introspection") -> introspection;
way("oidc") -> oidc;
way(Other) -> Other.

%% The options of each section of security: in application.yaml.
-spec names(authentication | session) -> [atom()].
names(authentication) -> ?NAMES;
names(session) -> ?SESSION_NAMES.

-spec known(#{atom() => kylix_security:sec_val()}) -> ok | {error, config_error()}.
known(Given) -> case [K || K := _ <- Given, K not in ?NAMES, K not in ?SESSION_NAMES, K =/= session_store] of [] -> ok; [K | _] -> {error, {unknown_option, atom_to_binary(K)}} end.

-spec used(#{atom() => kylix_security:sec_val()}, token_validation()) -> ok | {error, config_error()}.
used(Given, How) ->
    Other = How === jwt ? ?ONLY_INTROSPECTION : ?ONLY_JWT,
    case [K || K := _ <- Given, K in Other] of [] -> ok; [K | _] -> {error, {option_not_used, ~f"{{K}} with token_validation {{How}}"}} end.

%% The keys of the server are needed, for the ID token.
-spec browser_used(#{atom() => kylix_security:sec_val()}) -> ok | {error, config_error()}.
browser_used(#{browser_login := _} = Given) ->
    case {[K || K <- [hs256_secret, jwks], is_map_key(K, Given)], [K || K <- [client_id, redirect_uri], not is_map_key(K, Given)]} of
        {[K | _], _} -> {error, {option_not_used, ~f"{{K}} with browser_login"}};
        {[], [K | _]} -> {error, {missing_option, atom_to_binary(K)}};
        {[], []} -> ok
    end;
browser_used(Given) ->
    Secret = [client_secret || is_map_key(client_secret, Given), way(maps:get(token_validation, Given, jwt)) === jwt],
    case Secret ++ [K || K <- ?ONLY_BROWSER, is_map_key(K, Given)] of
        [] -> ok;
        [K | _] -> {error, {option_not_used, ~f"{{K}} without browser_login"}}
    end.

%% The process of the issuer was started, and ends if the rest does not.
-spec with_browser(state()) -> {ok, state()} | {error, config_error()}.
with_browser(#{options := #{browser_login := oidc} = Options, keys := {issuer, Issuer}} = State) ->
    maybe
        {ok, Client} ?= kylix_oidc:started(Issuer, Options, Options.algorithms),
        Limits = (maps:with([idle_timeout, absolute_timeout], Options))#{namespace => ~f"{{Options.issuer}}#{{Options.client_id}}"},
        {ok, Sessions} ?= kylix_session:open(maps:get(session_store, Options, #{}), Limits),
        %% As a browser writes it: without the port that the scheme already has.
        {match, [Origin]} = re:run(uri_string:normalize(Options.redirect_uri), "^https?://[^/]+", [{capture, first, binary}]),
        {ok, State#{browser => #{client => Client, sessions => Sessions, web => #{login => redirect, cookie => Options.cookie_name, origin => Origin}}}}
    else
        {error, Why} -> ok = kylix_issuer:stop(Issuer), {error, is_binary(Why) ? {invalid_session_store, Why} : Why}
    end;
with_browser(State) -> {ok, State}.

-spec checked(#{atom() => kylix_security:sec_val()}) -> ok | {error, config_error()}.
checked(Options) ->
    Wrong = [K || K := V <- Options, not is_right(K, V)],
    case {[K || K <- [issuer, audience], not is_map_key(K, Options)], Wrong} of
        {[K | _], _} -> {error, {missing_option, atom_to_binary(K)}};
        {[], [K | _]} -> {error, {invalid_option, atom_to_binary(K)}};
        {[], []} -> ok
    end.

-spec is_right(atom(), kylix_security:sec_val()) -> boolean().
is_right(audience, V) -> is_text(V) orelse V !== [] andalso is_texts(V);
is_right(token_validation, V) -> V in [jwt, introspection];
is_right(session_store, V) -> is_map(V);
is_right(browser_login, V) -> V === oidc;
is_right(cookie_name, V) -> is_binary(V) andalso re:run(V, "^[A-Za-z0-9_-]{1,64}$", [{capture, none}, dollar_endonly]) === match;
is_right(clock_skew, V) -> is_integer(V) andalso V >= 0 andalso V =< 300;
is_right(K, V) when K === introspection_cache; K === wait -> is_integer(V) andalso V >= 0;
is_right(K, V) when K === timeout; K === refresh; K === max_age; K === idle_timeout; K === absolute_timeout -> is_integer(V) andalso V > 0;
is_right(K, V) when K === algorithms; K === token_types; K === allowed_clients -> V !== [] andalso is_texts(V);
is_right(K, V) when K === groups_claim; K === roles_claim; K === permissions_claim; K === kind_claim -> is_text(V) orelse V !== [] andalso is_texts(V);
is_right(role_map, V) -> is_map(V) andalso is_texts(maps:keys(V)) andalso is_texts(maps:values(V));
is_right(client_kinds, V) -> is_map(V) andalso is_texts(maps:keys(V)) andalso lists:all(fun is_kind/1, maps:values(V));
is_right(kind, V) -> is_kind(V);
is_right(jwks, V) -> is_map(V) andalso kylix_jwt:keys(V) !== [];
is_right(hs256_secret, V) -> is_binary(V) andalso byte_size(V) >= 32;
is_right(_, V) -> is_text(V).

-spec is_kind(kylix_security:sec_val()) -> boolean().
is_kind(V) -> (is_atom(V) orelse is_binary(V)) andalso element(1, kylix_security:parse_principal_kind(V)) === ok.

-spec is_text(kylix_security:sec_val()) -> boolean().
is_text(V) -> is_binary(V) andalso V !== "".

-spec is_texts(kylix_security:sec_val()) -> boolean().
is_texts(V) -> is_list(V) andalso lists:all(fun is_text/1, V).

%% A secret and public keys are never accepted at the same time: who has the public key could sign with it as if it were the secret.
-spec algorithms(options()) -> {ok, [binary()]} | {error, config_error()}.
algorithms(#{hs256_secret := _} = Options) ->
    case [K || K <- [jwks, jwks_uri], is_map_key(K, Options)] ++ [algorithms || #{algorithms := A} <- [Options], A !== ["HS256"]] of
        [] -> {ok, ["HS256"]};
        [K | _] -> {error, {option_not_used, ~f"{{K}} with hs256_secret"}}
    end;
algorithms(#{algorithms := Algorithms}) ->
    case [A || A <- Algorithms, A === "HS256" orelse not kylix_jwt:is_algorithm(A)] of
        [] -> {ok, Algorithms};
        [A | _] -> {error, {insecure_algorithm, A}}
    end;
algorithms(_) -> {ok, ["RS256", "PS256", "ES256"]}.

-spec started(options()) -> {ok, keys()} | {error, config_error()}.
started(#{token_validation := jwt, hs256_secret := Secret}) -> {ok, {fixed, [#{kid => any, alg => "HS256", key => {secret, Secret}}]}};
started(#{token_validation := jwt, jwks := Jwks}) -> {ok, {fixed, kylix_jwt:keys(Jwks)}};
started(#{token_validation := How, issuer := Name} = Options) ->
    maybe
        true ?= How === jwt orelse maps:is_key(client_id, Options) andalso maps:is_key(client_secret, Options) orelse {missing_option, "client_id and client_secret"},
        true ?= not is_map_key(introspection_uri, Options) orelse kylix_issuer:is_allowed(Options.introspection_uri, Name) orelse {invalid_endpoint, "introspection_uri"},
        {ok, Issuer} ?= kylix_issuer:start_link((maps:with([issuer, jwks_uri, cacertfile, timeout, refresh, max_age, wait], Options))#{with_keys => How === jwt orelse is_map_key(browser_login, Options)}),
        case able(Issuer, Options) of
            ok -> {ok, {issuer, Issuer}};
            {error, Wrong} -> ok = kylix_issuer:stop(Issuer), {error, {Wrong, Name}}
        end
    else
        {error, Fault} -> {error, {Fault, Name}};
        Bad -> {error, Bad}
    end.

-spec able(kylix_issuer:issuer(), options()) -> ok | {error, kylix_issuer:fault() | missing_introspection}.
able(_, #{introspection_uri := _}) -> ok;
able(Issuer, #{token_validation := How}) ->
    Found = case kylix_issuer:connect(Issuer) of ok when How === introspection -> kylix_issuer:endpoint(Issuer, "introspection_endpoint"); Other -> Other end,
    case Found of
        ok -> ok;
        {ok, _} -> ok;
        {error, unavailable} -> ok;
        {error, missing} -> {error, missing_introspection};
        {error, Fault} -> {error, Fault}
    end.

-spec close(state()) -> ok.
close(#{browser := #{sessions := Sessions}} = State) ->
    ok = kylix_session:close(Sessions),
    close(maps:remove(browser, State));
close(#{keys := {issuer, Issuer}}) -> kylix_issuer:stop(Issuer);
close(_) -> ok.

-spec capabilities(state()) -> kylix_security:provider_capabilities().
capabilities(#{options := #{token_validation := How}} = State) ->
    IsBrowser = is_map_key(browser, State),
    #{bearer => true, jwt => How === jwt, introspection => How === introspection, session => IsBrowser, login_flow => IsBrowser}.

%% ------------------------------------------------------------------
%% A token
%% ------------------------------------------------------------------

-spec authenticate(state(), kylix_security:credential(), kylix_security:request_context()) -> identified().
authenticate(_, #{kind := none}, _) -> {error, missing_credentials};
authenticate(State, #{kind := bearer, token := Token}, _) when Token !== "" ->
    maybe
        {ok, Claims} ?= claims(Token, State),
        principal(Claims, State)
    end;
authenticate(#{browser := _} = State, #{kind := session, token := Token}, _) when is_binary(Token), Token !== "" -> of_session(Token, State);
authenticate(_, _, _) -> {error, unsupported_credential}.

-spec claims(binary(), state()) -> {ok, kylix_jwt:claims()} | {error, kylix_security:authn_error()}.
claims(Token, #{options := #{token_validation := How}} = State) -> How === jwt ? verify_jwt(Token, State) : introspected(Token, State).

%% ------------------------------------------------------------------
%% A browser. The ID token says who came in, and the access token what may be done here: it is looked at with the very rules of the
%% ones that come in a request, so that the two ways give the same rights to the same person.
%% ------------------------------------------------------------------

-spec web(state()) -> kylix_login:web() | none.
web(#{browser := #{web := Web}}) -> Web;
web(_) -> none.

-spec login_url(state(), Next :: binary()) -> {ok, binary(), Sealed :: binary()} | {error, unavailable}.
login_url(#{browser := #{client := Client}}, Next) -> kylix_oidc:login_url(Client, Next).

-spec handle_callback(state(), #{binary() => binary()}, Sealed :: binary() | undefined) ->
    {ok, kylix_authenticator:login(), Next :: binary()} | {error, unavailable | invalid_callback | denied | forbidden}.
handle_callback(#{browser := #{client := Client, sessions := Sessions}, options := Options} = State, Query, Sealed) ->
    maybe
        {ok, Tokens, Next} ?= kylix_oidc:callback(Client, Query, Sealed),
        {ok, #{principal := Principal} = Kept} ?= kept(Tokens, State),
        {ok, #{token := Token, session := #session{expires_at = Until}}} ?= created(Sessions, Kept),
        {ok, #{token => Token, principal => Principal, expires_at => Until div 1000}, Next}
    else
        {error, Why} when Why === invalid_callback; Why === denied; Why === unavailable -> {error, Why};
        {error, Why} ->
            logger:warning("kylix_oauth2: the login by ~ts gave a token that is not for this application: ~w", [Options.issuer, Why]),
            {error, forbidden}
    end.

%% The reason is of the store, that says it in the log.
-spec created(kylix_session:sessions(), kept()) -> {ok, #{token := binary(), session := kylix_session:session()}} | {error, unavailable}.
created(Sessions, #{principal := #{subject := Subject}} = Kept) ->
    case kylix_session:create(Sessions, Subject, Kept) of {ok, Login} -> {ok, Login}; {error, _} -> {error, unavailable} end.

%% Where to leave the server too: for the browser to go to, and for JavaScript, without a token in it.
-spec logout(state(), Token :: binary()) -> ok | {ok, Url :: binary(), WithoutHint :: binary()} | {error, unavailable}.
logout(#{browser := #{client := Client, sessions := Sessions}}, Token) ->
    case kylix_session:drop(Sessions, Token) of
        {ok, #{tokens := Tokens}} ->
            _ = spawn(fun() -> kylix_oidc:revoked(Client, Tokens) end),
            case {kylix_oidc:end_session_url(Client, Tokens), kylix_oidc:end_session_url(Client, none)} of
                {{ok, Url}, {ok, Plain}} -> {ok, Url, Plain};
                _ -> ok
            end;
        none -> ok;
        {error, Why} -> {error, Why}
    end.

%% The access token of a session, renewed if it has to be, for an API that it says to be for.
-spec delegated(state(), Token :: binary(), Audience :: binary()) -> {ok, binary()} | {error, kylix_login:undelegated()}.
delegated(#{browser := #{sessions := Sessions}} = State, Token, Audience) ->
    maybe
        {ok, _, _} ?= of_session(Token, State),
        {ok, #{private := #{tokens := #{access := Access}}}} ?= kylix_session:find(Sessions, Token),
        {ok, Claims} ?= claims(Access, State),
        is_for(maps:get("aud", Claims, none), [Audience]) ? {ok, Access} : {error, other_audience}
    else
        {error, unavailable} -> {error, unavailable};
        _ -> {error, no_session}
    end;
delegated(_, _, _) -> {error, no_session}.

%% It is renewed a little before the access token ends: nobody has rights for longer than the server gave.
-spec kept(kylix_oidc:tokens(), state()) -> {ok, kept()} | {error, kylix_security:authn_error()}.
kept(#{access := Access, sub := Sub} = Tokens, State) ->
    maybe
        {ok, #{"sub" := Sub, "exp" := Until} = Claims} ?= claims(Access, State),
        {ok, Principal} ?= principal(Claims, State),
        Now = erlang:system_time(second),
        {ok, #{tokens => Tokens, principal => Principal, until => Until, renew_at => Until - min(30, max(0, Until - Now) / 4)}}
    else
        {error, Why} -> {error, Why};
        _ -> {error, invalid_credentials}
    end.

-spec of_session(binary(), state()) -> identified().
of_session(Token, #{browser := #{sessions := Sessions, client := Client}} = State) ->
    Now = erlang:system_time(second),
    case kylix_session:find(Sessions, Token) of
        {ok, #{private := #{renew_at := At} = Kept, bound := Bound}} when Now < At -> still_good(Token, Kept, Bound, State);
        {ok, #{private := #{until := Until} = Kept, bound := Bound} = Found} ->
            Renew = fun(#{tokens := Tokens}) ->
                maybe
                    {ok, New} ?= kylix_oidc:refreshed(Client, Tokens),
                    {ok, _} ?= kept(New, State)
                else
                    {error, unavailable} -> {error, unavailable};
                    _ -> {error, ended}
                end
            end,
            case kylix_session:renew(Sessions, Token, Found, Renew) of
                {ok, #{principal := Principal}} -> {ok, Principal, Bound};
                {error, unavailable} when Now < Until -> still_good(Token, Kept, Bound, State);
                {error, unavailable} -> {error, unavailable};
                {error, not_found} -> {error, expired_credentials}
            end;
        {error, unavailable} -> {error, unavailable};
        {error, not_found} -> {error, invalid_credentials}
    end.

%% With introspection the server is asked about each request, as with a token that comes in it.
-spec still_good(binary(), kept(), kylix_session:bound(), state()) -> identified().
still_good(_, #{principal := Principal}, Bound, #{options := #{token_validation := jwt}}) -> {ok, Principal, Bound};
still_good(Token, #{tokens := #{access := Access, sub := Sub}}, Bound, #{browser := #{sessions := Sessions}} = State) ->
    case introspected(Access, State) of
        {ok, #{"sub" := Sub} = Claims} -> case principal(Claims, State) of {ok, Principal} -> {ok, Principal, Bound}; {error, Why} -> {error, Why} end;
        {error, unavailable} -> {error, unavailable};
        _ ->
            _ = kylix_session:drop(Sessions, Token),
            {error, invalid_credentials}
    end.

-spec verify_jwt(binary(), state()) -> {ok, kylix_jwt:claims()} | {error, kylix_security:authn_error()}.
verify_jwt(Text, #{options := Options} = State) ->
    maybe
        {ok, #{header := Header, claims := Claims} = Token} ?= kylix_jwt:decode(Text),
        true ?= maps:get("alg", Header, none) in Options.algorithms,
        true ?= is_access_token(Header, Claims, Options),
        {ok, Keys} ?= keys(State, maps:get("kid", Header, none)),
        true ?= kylix_jwt:is_signed(Token, Keys, Options.algorithms),
        valid(Claims, true, State)
    else
        {error, unavailable} -> {error, unavailable};
        {error, Reason} when Reason in [issuer_mismatch, audience_mismatch, expired_credentials] -> {error, Reason};
        _ -> {error, invalid_credentials}
    end.

%% What the issuer says wrong of itself, after the start, is of the server and not of the token.
-spec keys(state(), kylix_jwt:json() | none) -> {ok, [kylix_jwt:key()]} | {error, unavailable} | false.
keys(#{keys := {fixed, Keys}}, _) -> {ok, Keys};
keys(#{keys := {issuer, Issuer}}, Kid) when is_binary(Kid); Kid === none ->
    case kylix_issuer:keys(Issuer, Kid) of {ok, Keys} -> {ok, Keys}; {error, _} -> {error, unavailable} end;
keys(_, _) -> false.

%% An ID token says who came in to a client, and is not for an API. RFC 9068 has the type in the header; Keycloak has it in the
%% claims; the others show it by what only an ID token has.
-spec is_access_token(kylix_jwt:claims(), kylix_jwt:claims(), options()) -> boolean().
is_access_token(Header, Claims, #{token_types := Types}) ->
    Type = case maps:get("typ", Header, "jwt") of T when is_binary(T) -> string:lowercase(T); _ -> "" end,
    Short = case Type of "application/" ++ Rest -> Rest; _ -> Type end,
    Short in [string:lowercase(T) || T <- Types]
        andalso maps:get("typ", Claims, "Bearer") === "Bearer"
        andalso not is_map_key("at_hash", Claims) andalso not is_map_key("c_hash", Claims).

%% The question goes with the credential of this API, and the answer is only of a server that proved its name by TLS.
-spec introspected(binary(), state()) -> {ok, kylix_jwt:claims()} | {error, kylix_security:authn_error()}.
introspected(Token, _) when byte_size(Token) > 16384 -> {error, invalid_credentials};
introspected(Token, #{keys := {issuer, Issuer}, options := Options} = State) ->
    Name = crypto:hash(sha256, Token),
    maybe
        none ?= kylix_issuer:recall(Issuer, Name),
        {ok, Url} ?= case Options of #{introspection_uri := U} -> {ok, U}; _ -> kylix_issuer:endpoint(Issuer, "introspection_endpoint") end,
        {ok, 200, Answer} ?= kylix_issuer:post(Issuer, Url, [{"token", Token}, {"token_type_hint", "access_token"}], [{"authorization", basic(Options)}]),
        {ok, Claims} ?= active(Answer, State),
        Left = trunc(map_get("exp", Claims)) - erlang:system_time(second),
        Until = min(Options.introspection_cache, Left),
        Until > 0 andalso kylix_issuer:keep(Issuer, Name, Claims, erlang:monotonic_time(second) + Until),
        {ok, Claims}
    else
        %% The time may have passed since then.
        {ok, Kept} -> valid(Kept, false, State);
        {error, Reason} when Reason in [invalid_credentials, issuer_mismatch, audience_mismatch, expired_credentials] -> {error, Reason};
        {ok, Status, _} -> logger:warning("kylix_oauth2: ~ts answered ~w to the introspection", [Options.issuer, Status]), {error, unavailable};
        _ -> {error, unavailable}
    end.

-spec active(kylix_jwt:claims(), state()) -> {ok, kylix_jwt:claims()} | {error, kylix_security:authn_error()}.
active(#{"active" := true} = Claims, State) -> valid(Claims, false, State);
active(#{"active" := false}, _) -> {error, invalid_credentials};
active(_, _) -> {error, unavailable}.

%% RFC 6749 says that the two are in the encoding of a form before the Basic.
-spec basic(options()) -> binary().
basic(#{client_id := Id, client_secret := Secret}) -> <<"Basic ", (base64:encode(<<(uri_string:quote(Id))/binary, ":", (uri_string:quote(Secret))/binary>>))/binary>>.

%% The issuer may be absent only in the answer of the introspection, that comes from the server itself.
-spec valid(kylix_jwt:claims(), IssuerNeeded :: boolean(), state()) -> {ok, kylix_jwt:claims()} | {error, kylix_security:authn_error()}.
valid(Claims, IssuerNeeded, #{options := #{issuer := Issuer, clock_skew := Skew} = Options, audiences := Audiences}) ->
    Now = erlang:system_time(second),
    maybe
        true ?= maps:get("iss", Claims, IssuerNeeded ? none : Issuer) === Issuer orelse issuer_mismatch,
        true ?= is_for(maps:get("aud", Claims, none), Audiences) orelse audience_mismatch,
        true ?= is_number(maps:get("exp", Claims, none)),
        true ?= Now < map_get("exp", Claims) + Skew orelse expired_credentials,
        true ?= is_past(maps:get("nbf", Claims, Now), Now + Skew) andalso is_past(maps:get("iat", Claims, Now), Now + Skew),
        true ?= is_text(maps:get("sub", Claims, none)),
        true ?= not is_map_key(allowed_clients, Options) orelse client(Claims) in Options.allowed_clients,
        {ok, Claims}
    else
        false -> {error, invalid_credentials};
        Reason -> {error, Reason}
    end.

-spec is_past(kylix_jwt:json(), integer()) -> boolean().
is_past(Time, Limit) -> is_number(Time) andalso Time =< Limit.

-spec is_for(kylix_jwt:json() | none, [binary()]) -> boolean().
is_for(Audience, Ours) when is_list(Audience) -> lists:any(A -> A in Ours, Audience);
is_for(Audience, Ours) -> Audience in Ours.

%% The client that got the token: RFC 9068 and RFC 7662 call it client_id, and OpenID Connect, azp.
-spec client(kylix_jwt:claims()) -> binary() | none.
client(#{"client_id" := Id}) when is_binary(Id) -> Id;
client(#{"azp" := Id}) when is_binary(Id) -> Id;
client(_) -> none.

%% ------------------------------------------------------------------
%% Who it is
%% ------------------------------------------------------------------

-spec principal(kylix_jwt:claims(), state()) -> kylix_security:authn_result().
principal(#{"sub" := Sub} = Claims, #{options := #{issuer := Issuer} = Options}) ->
    maybe
        {ok, Groups} ?= texts(Options.groups_claim, Claims),
        {ok, Roles} ?= texts(Options.roles_claim, Claims),
        {ok, Permissions} ?= texts(Options.permissions_claim, Claims),
        {ok, Kind} ?= kind(Claims, Options),
        Known = case Options of #{role_map := Map} -> [map_get(R, Map) || R <- Roles, is_map_key(R, Map)]; _ -> Roles end,
        Names = [N || K <- ["preferred_username", "username", "name"], #{K := N} <- [Claims], is_text(N)],
        {ok, P} ?= kylix_security:principal_from_claims(maps:merge(
            #{subject => kylix_security:subject(Issuer, Sub), kind => Kind, groups => Groups, roles => lists:uniq(Known), permissions => Permissions,
              attributes => #{"client_id" => C || C <- [client(Claims)], C !== none}},
            #{display_name => N || N <- lists:sublist(Names, 1)}), #{provider => oauth2, source => Issuer}),
        {ok, P}
    else
        _ -> {error, invalid_credentials}
    end.

%% A list of texts, or one text with spaces between them, as "scope" is. What is absent is empty, and what is of another type makes
%% the token invalid: a permission is not guessed.
-spec texts(claim(), kylix_jwt:claims()) -> {ok, [binary()]} | error.
texts(Claim, Claims) ->
    case found(Claim, Claims) of
        none -> {ok, []};
        Text when is_binary(Text) -> {ok, [T || T <- binary:split(Text, " ", [global]), T !== ""]};
        List -> is_list(List) andalso lists:all(fun is_binary/1, List) ? {ok, List} : error
    end.

%% The name as it is comes first: there are claims with dots, as the ones that are an address.
-spec found(claim(), kylix_jwt:json()) -> kylix_jwt:json() | none.
found(Path, Claims) when is_list(Path) -> lists:foldl(fun(K, #{} = M) -> maps:get(K, M, none); (_, _) -> none end, Claims, Path);
found(Name, Claims) -> case Claims of #{Name := V} -> V; _ -> found(binary:split(Name, ".", [global]), Claims) end.

%% A token does not say by itself that it is of a service: who configures says by which claim, or for which clients.
-spec kind(kylix_jwt:claims(), options()) -> {ok, kylix_security:principal_kind()} | {error, invalid_principal_kind}.
kind(Claims, Options) ->
    Client = client(Claims),
    case Options of
        #{client_kinds := #{Client := Kind}} -> kylix_security:parse_principal_kind(Kind);
        #{kind_claim := Claim} -> case found(Claim, Claims) of none -> kylix_security:parse_principal_kind(Options.kind); Kind when is_binary(Kind) -> kylix_security:parse_principal_kind(Kind); _ -> {error, invalid_principal_kind} end;
        #{kind := Kind} -> kylix_security:parse_principal_kind(Kind)
    end.
