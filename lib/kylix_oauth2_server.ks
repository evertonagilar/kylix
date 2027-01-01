%% The rules of an authorization server of OAuth 2.0 and OpenID Connect, without storage and without pages: what is asked for is
%% read and verified here, and the tokens are made and verified here. Who keeps the codes, the grants and the keys, and who talks
%% to the person, is the program. KAuth is one.
%%
%%     {ok, Asked} = kylix_oauth2_server:authorization(QueryString, Id -> clients:find(Id)),
%%     Url = kylix_oauth2_server:answer(Asked, Issuer, [{"code", Code}]),
%%
%% The profile is the one of RFC 9700: the authorization code with PKCE S256 for everybody, client credentials, and refresh tokens.
%% There is no implicit grant, no password grant, and no address of return that is not registered whole. The exception is the port
%% of an address of this machine (RFC 8252).
-module(kylix_oauth2_server).
-export([metadata/2, fields/1, authorization/2, answer/3, credential/2, is_authentic/2, digest/1, exchange/1, granted/4, is_verifier/2]).
-export([access_token/3, id_token/3, verified/4, is_redirect_uri/1, parse_scope/1, parse_grant_type/1, opaque/0]).
-export_type([client/0, grant_type/0, oauth_error/0, asked/0, credential/0, exchange/0, key/0, subject/0, endpoints/0, prompt/0]).

-enum grant_type { authorization_code, refresh_token, client_credentials }.
-enum prompt { login, consent, select_account }.

%% As they go to the client, in RFC 6749, 8707 and OpenID Connect Core.
-enum oauth_error {
    invalid_request, invalid_client, invalid_grant, invalid_scope, invalid_target, unauthorized_client, access_denied,
    unsupported_grant_type, unsupported_response_type, request_not_supported, request_uri_not_supported, registration_not_supported,
    login_required, consent_required, server_error, temporarily_unavailable
}.

%% What is registered of a client. secret: the digest of it, and none for who cannot keep one, as a page or a program in the
%% computer of a person. audiences: the APIs that its tokens may be for, the first one when it does not say.
-type client() :: #{
    id := binary(),
    secret := binary() | none,
    redirect_uris := [binary()],
    grant_types := [grant_type()],
    scopes := [binary()],
    audiences := [binary()],
    atom() => _
}.

%% An authorization that was asked for, and is right. prompt: silent when nothing may be shown to the person.
-type asked() :: #{
    client_id := binary(),
    redirect_uri := binary(),
    scope := [binary()],
    audience := binary(),
    challenge := binary(),
    state := binary() | none,
    nonce := binary() | none,
    max_age := non_neg_integer() | none,
    prompt := silent | [prompt()],
    login_hint := binary() | none
}.
%% Where an error goes: to a page, when it is not known where the client is, or back to it.
-type refused() :: {page, oauth_error(), Why :: binary()} | {redirect, #{redirect_uri := binary(), state := binary() | none}, oauth_error(), Why :: binary()}.
-type fields() :: #{binary() => binary()}.
-type credential() :: #{id := binary(), secret := binary() | none}.
-type exchange() ::
    #{grant_type := authorization_code, code := binary(), redirect_uri := binary(), verifier := binary()}
    | #{grant_type := refresh_token, token := binary(), scope := binary() | none}
    | #{grant_type := client_credentials, scope := binary() | none, audience := binary() | none}.
-type key() :: #{kid := binary(), algorithm := binary(), private := kylix_jwt:private_key()}.
%% Who a token is about. claims: what else is said of them.
-type subject() :: #{issuer := binary(), sub := binary(), client_id := binary(), lifetime := pos_integer(), claims := kylix_jwt:claims()}.
-type endpoints() :: #{authorization := binary(), token := binary(), userinfo := binary(), jwks := binary(), revocation := binary(),
    introspection := binary(), end_session := binary()}.

-define(MAX_VALUE, 2048).

%% ------------------------------------------------------------------
%% What the server says of itself (RFC 8414 and OpenID Connect Discovery)
%% ------------------------------------------------------------------

-spec metadata(Issuer :: binary(), #{endpoints := endpoints(), scopes := [binary()], algorithms := [binary()], claims := [binary()]}) -> kylix_jwt:claims().
metadata(Issuer, #{endpoints := E, scopes := Scopes, algorithms := Algorithms, claims := Claims}) ->
    At = fun(Path) -> <<Issuer/binary, Path/binary>> end,
    Methods = ["client_secret_basic", "client_secret_post"],
    #{
        "issuer" => Issuer,
        "authorization_endpoint" => At(E.authorization),
        "token_endpoint" => At(E.token),
        "userinfo_endpoint" => At(E.userinfo),
        "jwks_uri" => At(E.jwks),
        "revocation_endpoint" => At(E.revocation),
        "introspection_endpoint" => At(E.introspection),
        "end_session_endpoint" => At(E.end_session),
        "scopes_supported" => Scopes,
        "claims_supported" => Claims,
        "response_types_supported" => ["code"],
        "response_modes_supported" => ["query"],
        "grant_types_supported" => [atom_to_binary(G) || G <- [authorization_code, refresh_token, client_credentials]],
        "subject_types_supported" => ["public"],
        "id_token_signing_alg_values_supported" => Algorithms,
        "code_challenge_methods_supported" => ["S256"],
        "token_endpoint_auth_methods_supported" => ["none" | Methods],
        "revocation_endpoint_auth_methods_supported" => ["none" | Methods],
        "introspection_endpoint_auth_methods_supported" => Methods,
        "authorization_response_iss_parameter_supported" => true,
        "claims_parameter_supported" => false,
        "request_parameter_supported" => false,
        "request_uri_parameter_supported" => false
    }.

%% ------------------------------------------------------------------
%% The fields of a request
%% ------------------------------------------------------------------

%% Of a query, or of the body of a form. The same name twice is refused (RFC 6749, 3.1), and one without a value is as if it was not there.
-spec fields(binary()) -> {ok, fields()} | {error, invalid_request}.
fields(Text) ->
    case uri_string:dissect_query(Text) of
        Pairs when is_list(Pairs) ->
            Names = [N || {N, _} <- Pairs],
            case length(lists:usort(Names)) === length(Names) andalso lists:all(fun({N, V}) -> is_plain(N) andalso (V === true orelse is_plain(V)) end, Pairs) of
                true -> {ok, #{N => V || {N, V} <- Pairs, is_binary(V), V =/= ""}};
                false -> {error, invalid_request}
            end;
        {error, _, _} -> {error, invalid_request}
    end.

-spec is_plain(binary()) -> boolean().
is_plain(Text) -> byte_size(Text) =< ?MAX_VALUE andalso [C || <<C>> <= Text, C < 32 orelse C === 127] === [].

%% ------------------------------------------------------------------
%% GET /authorize
%% ------------------------------------------------------------------

%% The client and its address come first: before they are right, nobody is sent anywhere.
-spec authorization(Query :: binary() | fields(), Find :: fun((binary()) -> {ok, client()} | {error, unavailable | not_found})) -> {ok, asked()} | {error, refused()}.
authorization(Query, Find) when is_binary(Query) ->
    case fields(Query) of
        {ok, Fields} -> authorization(Fields, Find);
        {error, _} -> {error, {page, invalid_request, "a parameter is there twice, or is not text"}}
    end;
authorization(#{"client_id" := Id, "redirect_uri" := Uri} = Fields, Find) ->
    case Find(Id) of
        {ok, #{redirect_uris := Registered} = Client} ->
            case lists:any(R -> is_same_address(R, Uri, Client), Registered) of
                true ->
                    case checked(Fields, Client) of
                        {ok, Asked} -> {ok, Asked};
                        {Error, Why} -> {error, {redirect, #{redirect_uri => Uri, state => maps:get("state", Fields, none)}, Error, Why}}
                    end;
                false -> {error, {page, invalid_request, "this redirect_uri is not registered for the client"}}
            end;
        {error, unavailable} -> {error, {page, temporarily_unavailable, "the server cannot answer now"}};
        {error, not_found} -> {error, {page, invalid_client, "this client is not known"}}
    end;
authorization(#{"client_id" := _}, _) -> {error, {page, invalid_request, "redirect_uri is missing"}};
authorization(_, _) -> {error, {page, invalid_request, "client_id is missing"}}.

-spec checked(fields(), client()) -> {ok, asked()} | {oauth_error(), Why :: binary()}.
checked(Fields, Client) ->
    Field = fun(Name) -> maps:get(Name, Fields, none) end,
    maybe
        none ?= Field("request") === none ? none : {request_not_supported, "request is not supported"},
        none ?= Field("request_uri") === none ? none : {request_uri_not_supported, "request_uri is not supported"},
        none ?= Field("registration") === none ? none : {registration_not_supported, "registration is not supported"},
        true ?= Field("response_type") =/= none orelse {invalid_request, "response_type is missing"},
        true ?= Field("response_type") === "code" orelse {unsupported_response_type, "the only response_type is code"},
        true ?= Field("response_mode") in [none, "query"] orelse {invalid_request, "the only response_mode is query"},
        true ?= authorization_code in Client.grant_types orelse {unauthorized_client, "this client does not use the authorization code"},
        true ?= Field("code_challenge_method") === "S256" orelse {invalid_request, "code_challenge_method must be S256"},
        Challenge = Field("code_challenge"),
        true ?= is_binary(Challenge) andalso is_match(Challenge, "^[A-Za-z0-9_-]{43}$") orelse {invalid_request, "code_challenge is not one of S256"},
        {ok, Scope} ?= scope(Field("scope"), Client),
        {ok, Audience} ?= audience(Field("resource"), Client),
        {ok, Prompt} ?= prompt(Field("prompt")),
        {ok, MaxAge} ?= seconds(Field("max_age")),
        {ok, #{client_id => Client.id, redirect_uri => Field("redirect_uri"), scope => Scope, audience => Audience, challenge => Challenge,
            state => Field("state"), nonce => Field("nonce"), max_age => MaxAge, prompt => Prompt, login_hint => Field("login_hint")}}
    end.

%% All of it, or nothing: a client that asks for what it may not have is told so.
-spec scope(binary() | none, client()) -> {ok, [binary()]} | {invalid_scope, binary()}.
scope(none, _) -> {ok, []};
scope(Text, #{scopes := Allowed}) ->
    case parse_scope(Text) of
        {ok, Names} -> Names -- Allowed === [] ? {ok, Names} : {invalid_scope, "the client may not ask for this scope"};
        error -> {invalid_scope, "scope is not well written"}
    end.

-spec parse_scope(binary()) -> {ok, [binary()]} | error.
parse_scope(Text) ->
    Names = [N || N <- binary:split(Text, " ", [global]), N =/= ""],
    lists:all(N -> is_match(N, "^[\\x21\\x23-\\x5B\\x5D-\\x7E]+$"), Names) ? {ok, lists:uniq(Names)} : error.

%% RFC 8707: for which API the token is.
-spec audience(binary() | none, client()) -> {ok, binary()} | {invalid_target, binary()}.
audience(none, #{audiences := [First | _]}) -> {ok, First};
%% Who has no API asks only who the person is.
audience(none, #{id := Id, audiences := []}) -> {ok, Id};
audience(Name, #{audiences := Allowed}) -> Name in Allowed ? {ok, Name} : {invalid_target, "the client may not ask for this resource"}.

-spec prompt(binary() | none) -> {ok, silent | [prompt()]} | {invalid_request, binary()}.
prompt(none) -> {ok, []};
prompt("none") -> {ok, silent};
prompt(Text) ->
    Known = #{"login" => login, "consent" => consent, "select_account" => select_account},
    Names = binary:split(Text, " ", [global]),
    lists:all(N -> is_map_key(N, Known), Names) ? {ok, [map_get(N, Known) || N <- Names]} : {invalid_request, "prompt is not known"}.

-spec seconds(binary() | none) -> {ok, non_neg_integer() | none} | {invalid_request, binary()}.
seconds(none) -> {ok, none};
seconds(Text) -> is_match(Text, "^[0-9]{1,9}$") ? {ok, binary_to_integer(Text)} : {invalid_request, "max_age is not a number of seconds"}.

%% The same text. A program in the computer of a person listens in the port that is free, so that only the port may be another, and
%% only in an address of this machine: a name, even localhost, is of who answers for it.
-spec is_same_address(binary(), binary(), client()) -> boolean().
is_same_address(Registered, Asked, _) when Registered === Asked -> true;
is_same_address(Registered, Asked, #{secret := none}) ->
    case {loopback(Registered), loopback(Asked)} of
        {{ok, Same}, {ok, Same}} -> true;
        _ -> false
    end;
is_same_address(_, _, _) -> false.

-spec loopback(binary()) -> {ok, {Host :: binary(), Rest :: binary()}} | none.
loopback(Uri) ->
    case re:run(Uri, "^http://(127\\.0\\.0\\.1|\\[::1\\])(?::([0-9]{1,5}))?(/[^#\\s]*)?$", [{capture, all_but_first, binary}, dollar_endonly]) of
        {match, [Host | Rest]} -> {ok, {Host, case Rest of [_, Path] -> Path; _ -> "" end}};
        nomatch -> none
    end.

%% What may be registered: HTTPS, an address of this machine, or a scheme of its own, that has a dot (RFC 8252, 7.1).
-spec is_redirect_uri(binary()) -> boolean().
is_redirect_uri(Uri) ->
    is_plain(Uri) andalso not is_match(Uri, "[*#\\s\\\\]") andalso
        (is_match(Uri, "^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[^\\s]*)?$") orelse loopback(Uri) =/= none orelse is_match(Uri, "^[a-z][a-z0-9+-]*(\\.[a-z0-9+-]+)+:/[^\\s]*$")).

%% The way back to the client, with who answers (RFC 9207). Nothing of the address that was asked for is lost.
-spec answer(#{redirect_uri := binary(), state := binary() | none, atom() => _}, Issuer :: binary(), [{binary(), binary()}]) -> Url :: binary().
answer(#{redirect_uri := Uri, state := State}, Issuer, Values) ->
    Query = iolist_to_binary(uri_string:compose_query(Values ++ [{"state", State} || State =/= none] ++ [{"iss", Issuer}])),
    Mark = binary:match(Uri, "?") === nomatch ? "?" : "&",
    <<Uri/binary, Mark/binary, Query/binary>>.

%% ------------------------------------------------------------------
%% POST /token, /revoke and /introspect
%% ------------------------------------------------------------------

%% Who the client says that it is: in the header, or in the fields, and never in both (RFC 6749, 2.3).
-spec credential(Authorization :: binary() | undefined, fields()) -> {ok, credential()} | {error, invalid_request | invalid_client}.
credential(undefined, #{"client_id" := Id} = Fields) -> {ok, #{id => Id, secret => maps:get("client_secret", Fields, none)}};
credential(undefined, _) -> {error, invalid_client};
credential(_, #{"client_secret" := _}) -> {error, invalid_request};
credential(Header, Fields) ->
    maybe
        [Scheme, Encoded] ?= binary:split(Header, " "),
        "basic" ?= string:lowercase(Scheme),
        {ok, Text} ?= decoded(Encoded),
        [Id0, Secret0] ?= binary:split(Text, ":"),
        Id = unquoted(Id0),
        Secret = unquoted(Secret0),
        true ?= is_binary(Id) andalso is_binary(Secret),
        %% The fields may say who it is again, but not that it is another.
        true ?= maps:get("client_id", Fields, Id) === Id,
        {ok, #{id => Id, secret => Secret}}
    else
        _ -> {error, invalid_client}
    end.

-spec decoded(binary()) -> {ok, binary()} | error.
decoded(Text) -> try {ok, base64:decode(Text)} catch error:_ -> error end.

-spec unquoted(binary()) -> binary() | error.
unquoted(Text) ->
    try uri_string:percent_decode(binary:replace(Text, "+", "%20", [global])) of T when is_binary(T) -> T; _ -> error catch _:_ -> error end.

%% A client without a secret only says who it is. One that sends a secret that it does not have is wrong too.
-spec is_authentic(client(), credential()) -> boolean().
is_authentic(#{secret := none}, #{secret := none}) -> true;
is_authentic(#{secret := Digest}, #{secret := Secret}) when is_binary(Digest), is_binary(Secret) -> crypto:hash_equals(Digest, digest(Secret));
is_authentic(_, _) -> false.

%% What is kept of a secret that this server made: it has 256 bits of chance, so that there is nothing to guess.
-spec digest(binary()) -> binary().
digest(Secret) -> binary:encode_hex(crypto:hash(sha256, Secret), lowercase).

%% A code, a refresh token, a secret or the token of a session.
-spec opaque() -> binary().
opaque() -> kylix_jwt:encode64(crypto:strong_rand_bytes(32)).

-spec parse_grant_type(binary()) -> {ok, grant_type()} | error.
parse_grant_type(Name) -> case [G || G <- [authorization_code, refresh_token, client_credentials], atom_to_binary(G) === Name] of [G] -> {ok, G}; [] -> error end.

%% What is given in exchange for the tokens.
-spec exchange(fields()) -> {ok, exchange()} | {error, oauth_error()}.
exchange(#{"grant_type" := Name} = Fields) ->
    case {parse_grant_type(Name), Fields} of
        {{ok, authorization_code}, #{"code" := Code, "redirect_uri" := Uri, "code_verifier" := Verifier}} ->
            {ok, #{grant_type => authorization_code, code => Code, redirect_uri => Uri, verifier => Verifier}};
        {{ok, refresh_token}, #{"refresh_token" := Token}} -> {ok, #{grant_type => refresh_token, token => Token, scope => maps:get("scope", Fields, none)}};
        {{ok, client_credentials}, _} -> {ok, #{grant_type => client_credentials, scope => maps:get("scope", Fields, none), audience => maps:get("resource", Fields, none)}};
        {{ok, _}, _} -> {error, invalid_request};
        {error, _} -> {error, unsupported_grant_type}
    end;
exchange(_) -> {error, invalid_request}.

%% The scope and the API of a token of client credentials, or the scope of a new access token of a grant, that is never more than
%% what there was (RFC 6749, 6).
-spec granted(client(), Scope :: binary() | none, Resource :: binary() | none, Had :: [binary()] | all) -> {ok, [binary()], Audience :: binary()} | {error, oauth_error()}.
granted(Client, Text, Resource, Had) ->
    Limits = case Had of all -> Client.scopes; _ -> Had end,
    maybe
        {ok, Scope} ?= Text === none ? {ok, Limits} : scope(Text, Client#{scopes := Limits}),
        {ok, Audience} ?= audience(Resource, Client),
        {ok, Scope, Audience}
    else
        {Error, _} -> {error, Error}
    end.

%% RFC 7636: who exchanges the code is who asked for it.
-spec is_verifier(Verifier :: binary(), Challenge :: binary()) -> boolean().
is_verifier(Verifier, Challenge) ->
    is_match(Verifier, "^[A-Za-z0-9._~-]{43,128}$") andalso byte_size(Challenge) === 43 andalso
        crypto:hash_equals(kylix_jwt:encode64(crypto:hash(sha256, Verifier)), Challenge).

%% ------------------------------------------------------------------
%% The tokens
%% ------------------------------------------------------------------

%% A token for an API (RFC 9068).
-spec access_token(key(), subject(), #{audience := binary(), scope := [binary()]}) -> {Token :: binary(), kylix_jwt:claims()}.
access_token(Key, #{client_id := Client} = Subject, #{audience := Audience, scope := Scope}) ->
    signed(Key, "at+jwt", Subject, #{"aud" => Audience, "client_id" => Client, "scope" => iolist_to_binary(lists:join(" ", Scope))}).

%% What says to the client who the person is (OpenID Connect Core, 2). It is for the client, and not for an API.
-spec id_token(key(), subject(), #{nonce := binary() | none, auth_time := integer(), access_token := binary()}) -> {Token :: binary(), kylix_jwt:claims()}.
id_token(Key, #{client_id := Client} = Subject, #{nonce := Nonce, auth_time := At, access_token := Access}) ->
    <<Half:16/binary, _/binary>> = crypto:hash(sha256, Access),
    Own = #{"aud" => Client, "azp" => Client, "auth_time" => At, "at_hash" => kylix_jwt:encode64(Half)},
    signed(Key, "JWT", Subject, Nonce === none ? Own : Own#{"nonce" => Nonce}).

%% What is of the protocol is never replaced by what is said of the person.
-spec signed(key(), Type :: binary(), subject(), kylix_jwt:claims()) -> {binary(), kylix_jwt:claims()}.
signed(#{kid := Kid, algorithm := Algorithm, private := Private}, Type, #{issuer := Issuer, sub := Sub, lifetime := Lifetime, claims := More}, Own) ->
    Now = erlang:system_time(second),
    Common = #{"iss" => Issuer, "sub" => Sub, "iat" => Now, "exp" => Now + Lifetime, "jti" => kylix_jwt:encode64(crypto:strong_rand_bytes(16))},
    Claims = maps:merge(More, maps:merge(Common, Own)),
    {kylix_jwt:sign(Algorithm, Claims, Private, #{"kid" => Kid, "typ" => Type}), Claims}.

%% A token that this server made, of this type. late: until how many seconds after its end it is good, that for the hint of a logout is long.
-spec verified(Token :: binary(), Type :: binary(), [kylix_jwt:key()], #{issuer := binary(), algorithms := [binary()], late => non_neg_integer()}) -> {ok, kylix_jwt:claims()} | {error, invalid_token | expired}.
verified(Text, Type, Keys, #{issuer := Issuer, algorithms := Algorithms} = Options) ->
    maybe
        {ok, #{header := Header, claims := Claims} = Token} ?= kylix_jwt:decode(Text),
        true ?= maps:get("typ", Header, none) === Type,
        true ?= kylix_jwt:is_signed(Token, Keys, Algorithms),
        #{"iss" := Issuer, "exp" := Until} ?= Claims,
        true ?= is_integer(Until),
        true ?= erlang:system_time(second) < Until + maps:get(late, Options, 0) orelse expired,
        {ok, Claims}
    else
        expired -> {error, expired};
        _ -> {error, invalid_token}
    end.

-spec is_match(binary(), binary()) -> boolean().
is_match(Text, Pattern) -> re:run(Text, Pattern, [{capture, none}, dollar_endonly]) === match.
