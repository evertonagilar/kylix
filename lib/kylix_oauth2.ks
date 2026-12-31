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
-export([init/1, close/1, capabilities/1, authenticate/3, verify_jwt/2, names/0]).
-export_type([options/0, state/0, claim/0]).

%% jwt: the signature is verified here. introspection: each token is a question to the server.
-enum token_validation { jwt, introspection }.

%% Where a value is in the claims: the name, or the way to it, "realm_access.roles" or ["realm_access", "roles"].
-type claim() :: string() | [string()].

-type options() :: #{
    issuer := string(),
    audience := string() | [string()],
    token_validation => token_validation(),
    client_id => string(),
    client_secret => string(),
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
-type state() :: #{options := options(), audiences := [binary()], keys := keys()}.
-type config_error() :: {atom(), binary()}.

-define(NAMES, [issuer, audience, token_validation, client_id, client_secret, algorithms, token_types, clock_skew, jwks_uri, jwks, hs256_secret,
    introspection_uri, introspection_cache, groups_claim, roles_claim, permissions_claim, role_map, allowed_clients, kind, kind_claim, client_kinds,
    cacertfile, timeout, refresh, max_age, wait]).
-define(ONLY_JWT, [algorithms, token_types, jwks_uri, jwks, hs256_secret, max_age, refresh]).
-define(ONLY_INTROSPECTION, [introspection_uri, introspection_cache, client_secret]).
-define(DEFAULTS, #{token_validation => jwt, clock_skew => 60, token_types => ["at+jwt", "jwt"], introspection_cache => 0,
    groups_claim => "groups", roles_claim => "roles", permissions_claim => "permissions", kind => user}).

%% ------------------------------------------------------------------
%% The start: everything of the configuration that is wrong is found here
%% ------------------------------------------------------------------

%% A server that does not answer yet does not stop the program: the tokens are refused, as unavailable, until it does. One that
%% answers something wrong does.
-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, state()} | {error, config_error()}.
init(Given) ->
    maybe
        ok ?= known(Given),
        Options = maps:merge(?DEFAULTS, case Given of #{token_validation := How} -> Given#{token_validation := way(How)}; _ -> Given end),
        ok ?= checked(Options),
        ok ?= used(Given, Options.token_validation),
        {ok, Algorithms} ?= algorithms(Options),
        {ok, Keys} ?= started(Options),
        Audience = Options.audience,
        {ok, #{options => Options#{algorithms => Algorithms}, audiences => is_list(Audience) ? Audience : [Audience], keys => Keys}}
    end.

%% From a file of configuration it comes as text.
-spec way(kylix_security:sec_val()) -> kylix_security:sec_val().
way("jwt") -> jwt;
way("introspection") -> introspection;
way(Other) -> Other.

-spec names() -> [atom()].
names() -> ?NAMES.

-spec known(#{atom() => kylix_security:sec_val()}) -> ok | {error, config_error()}.
known(Given) -> case [K || K := _ <- Given, K not in ?NAMES] of [] -> ok; [K | _] -> {error, {unknown_option, atom_to_binary(K)}} end.

-spec used(#{atom() => kylix_security:sec_val()}, token_validation()) -> ok | {error, config_error()}.
used(Given, How) ->
    Other = How === jwt ? ?ONLY_INTROSPECTION : ?ONLY_JWT,
    case [K || K := _ <- Given, K in Other] of [] -> ok; [K | _] -> {error, {option_not_used, ~f"{{K}} with token_validation {{How}}"}} end.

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
is_right(clock_skew, V) -> is_integer(V) andalso V >= 0 andalso V =< 300;
is_right(K, V) when K === introspection_cache; K === wait -> is_integer(V) andalso V >= 0;
is_right(K, V) when K === timeout; K === refresh; K === max_age -> is_integer(V) andalso V > 0;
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
        {ok, Issuer} ?= kylix_issuer:start_link((maps:with([issuer, jwks_uri, cacertfile, timeout, refresh, max_age, wait], Options))#{with_keys => How === jwt}),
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
close(#{keys := {issuer, Issuer}}) -> kylix_issuer:stop(Issuer);
close(_) -> ok.

-spec capabilities(state()) -> kylix_security:provider_capabilities().
capabilities(#{options := #{token_validation := How}}) -> #{bearer => true, jwt => How === jwt, introspection => How === introspection}.

%% ------------------------------------------------------------------
%% A token
%% ------------------------------------------------------------------

-spec authenticate(state(), kylix_security:credential(), kylix_security:request_context()) -> kylix_security:authn_result().
authenticate(_, #{kind := none}, _) -> {error, missing_credentials};
authenticate(#{options := #{token_validation := How}} = State, #{kind := bearer, token := Token}, _) when Token !== "" ->
    maybe
        {ok, Claims} ?= How === jwt ? verify_jwt(Token, State) : introspected(Token, State),
        principal(Claims, State)
    end;
authenticate(_, _, _) -> {error, unsupported_credential}.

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
