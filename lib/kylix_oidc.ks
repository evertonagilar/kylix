%% The login of a person with a browser in a server of OpenID Connect (#202): the authorization code with PKCE S256, for the provider
%% oauth2, that has the options and says who the access token is of.
%%
%% The browser goes to the server with a state, and comes back with it and a code. What proves that it is the same browser, and what
%% is needed to use the code, is in a cookie that only this program can read: nothing is kept here for who did not come in yet.
-module(kylix_oidc).
-export([started/3, login_url/2, callback/3, refreshed/2, end_session_url/2, revoked/2]).
-export_type([client/0, tokens/0]).

%% Seconds for the person to come in there.
-define(LOGIN_TIME, 600).
-define(MAX_NEXT, 2000).

-type client() :: #{
    issuer := kylix_issuer:issuer(),
    name := binary(),
    client_id := binary(),
    client_secret => binary(),
    redirect_uri := binary(),
    post_logout_redirect_uri => binary(),
    scope := binary(),
    algorithms := [binary()],
    clock_skew := non_neg_integer(),
    key := binary()
}.
%% until: when the access token ends, in the seconds of the system, if the server said it
-type tokens() :: #{access := binary(), id => binary(), refresh => binary(), sub => binary(), until => integer()}.
-type fault() :: unavailable | invalid_callback | denied | invalid_token.

%% What a server has to have, when it answers at the start.
-spec started(kylix_issuer:issuer(), map(), [binary()]) -> {ok, client()} | {error, {atom(), binary()}}.
started(Issuer, #{issuer := Name, redirect_uri := Redirect} = Options, Algorithms) ->
    Client = (maps:with([client_id, client_secret, redirect_uri, post_logout_redirect_uri, scope, clock_skew], Options))#{
        issuer => Issuer, name => Name, algorithms => Algorithms, key => crypto:strong_rand_bytes(32)},
    maybe
        true ?= is_callback(Redirect) orelse {invalid_option, "redirect_uri"},
        true ?= "openid" in binary:split(Client.scope, " ", [global]) orelse {invalid_option, "scope"},
        true ?= not is_map_key(post_logout_redirect_uri, Options) orelse is_address(Options.post_logout_redirect_uri) orelse {invalid_option, "post_logout_redirect_uri"},
        Missing = [E || E <- ["authorization_endpoint", "token_endpoint", "jwks_uri"], kylix_issuer:endpoint(Issuer, E) === {error, missing}],
        [] ?= Missing,
        {ok, Client}
    else
        [Endpoint | _] -> {error, {missing_oidc, Endpoint}};
        Bad -> {error, Bad}
    end.

%% HTTPS, or HTTP of this machine, for who develops.
-spec is_address(binary()) -> boolean().
is_address(Url) ->
    case uri_string:parse(Url) of
        #{userinfo := _} -> false;
        #{fragment := _} -> false;
        #{scheme := "https", host := Host} -> Host !== "";
        #{scheme := "http", host := Host} -> Host in ["127.0.0.1", "::1", "[::1]", "localhost"];
        _ -> false
    end.

-spec is_callback(binary()) -> boolean().
is_callback(Url) ->
    is_address(Url) andalso case uri_string:parse(Url) of
        #{query := _} -> false;
        #{path := Path} -> string:find(Path, "/auth/callback", trailing) === "/auth/callback";
        _ -> false
    end.

%% ------------------------------------------------------------------
%% To the server
%% ------------------------------------------------------------------

%% The address there, and what the browser keeps until it comes back.
-spec login_url(client(), Next :: binary()) -> {ok, Url :: binary(), Sealed :: binary()} | {error, unavailable}.
login_url(#{issuer := Issuer} = Client, Next) ->
    case kylix_issuer:endpoint(Issuer, "authorization_endpoint") of
        {ok, Url} ->
            [State, Nonce, Verifier] = [kylix_session:new_token() || _ <- lists:seq(1, 3)],
            Asked = [{"response_type", "code"}, {"client_id", Client.client_id}, {"redirect_uri", Client.redirect_uri}, {"scope", Client.scope},
                {"state", State}, {"nonce", Nonce}, {"code_challenge", kylix_jwt:encode64(crypto:hash(sha256, Verifier))}, {"code_challenge_method", "S256"}],
            Kept = [State, Nonce, Verifier, byte_size(Next) =< ?MAX_NEXT ? Next : "/", erlang:system_time(second) + ?LOGIN_TIME],
            {ok, with_query(Url, Asked), sealed(Client, Kept)};
        {error, _} -> {error, unavailable}
    end.

-spec with_query(binary(), [{binary(), binary()}]) -> binary().
with_query(Url, Pairs) ->
    Mark = binary:match(Url, "?") === nomatch ? "?" : "&",
    <<Url/binary, Mark/binary, (iolist_to_binary(uri_string:compose_query(Pairs)))/binary>>.

-spec sealed(client(), [binary() | integer()]) -> binary().
sealed(#{key := Key}, Kept) ->
    Iv = crypto:strong_rand_bytes(12),
    {Text, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, Iv, iolist_to_binary(json:encode(Kept)), "kylix_oidc", true),
    kylix_jwt:encode64(<<Iv/binary, Tag/binary, Text/binary>>).

-spec opened(client(), binary() | undefined) -> {ok, [binary() | integer()]} | error.
opened(#{key := Key}, Sealed) when is_binary(Sealed), byte_size(Sealed) < 8192 ->
    maybe
        {ok, <<Iv:12/binary, Tag:16/binary, Text/binary>>} ?= kylix_jwt:decode64(Sealed),
        Json = crypto:crypto_one_time_aead(aes_256_gcm, Key, Iv, Text, "kylix_oidc", Tag, false),
        true ?= is_binary(Json),
        {ok, json:decode(Json)}
    else
        _ -> error
    end;
opened(_, _) -> error.

%% ------------------------------------------------------------------
%% And back
%% ------------------------------------------------------------------

%% The query of the callback and what the browser kept. A login is used once: the server refuses the code the second time, and so
%% does this program, that knows the state.
-spec callback(client(), #{binary() => binary()}, Sealed :: binary() | undefined) -> {ok, tokens(), Next :: binary()} | {error, fault()}.
callback(#{issuer := Issuer} = Client, Query, Sealed) ->
    maybe
        {ok, [State, Nonce, Verifier, Next, Until]} ?= opened(Client, Sealed),
        true ?= Until > erlang:system_time(second),
        #{"state" := Given} ?= Query,
        true ?= byte_size(Given) === byte_size(State) andalso crypto:hash_equals(Given, State),
        Used = <<"state:", State/binary>>,
        none ?= kylix_issuer:recall(Issuer, Used),
        kylix_issuer:keep(Issuer, Used, #{}, erlang:monotonic_time(second) + ?LOGIN_TIME),
        ok ?= from_issuer(Client, Query),
        #{"code" := Code} ?= Query,
        {ok, Tokens} ?= exchanged(Client, [{"grant_type", "authorization_code"}, {"code", Code}, {"redirect_uri", Client.redirect_uri}, {"code_verifier", Verifier}]),
        {ok, Sub} ?= identified(Client, Tokens, Nonce),
        {ok, Tokens#{sub => Sub}, Next}
    else
        {error, denied} -> {error, denied};
        {error, unavailable} -> {error, unavailable};
        {error, invalid_token} -> {error, invalid_token};
        {error, refused} -> {error, invalid_callback};
        _ -> {error, invalid_callback}
    end.

%% RFC 9207: the answer says of which server it is, so that the code of one is not given to another.
-spec from_issuer(client(), #{binary() => binary()}) -> ok | {error, denied | invalid_callback}.
from_issuer(#{name := Name, issuer := Issuer}, Query) ->
    Said = maps:get("iss", Query, none),
    case Said === Name orelse Said === none andalso not kylix_issuer:says(Issuer, "authorization_response_iss_parameter_supported") of
        false -> {error, invalid_callback};
        true when is_map_key("error", Query) -> {error, denied};
        true -> ok
    end.

%% The secret goes in the header, or in the form when the server only takes it there. Without one, PKCE is what proves who asks.
-spec exchanged(client(), [{binary(), binary()}]) -> {ok, tokens()} | {error, unavailable | refused}.
exchanged(#{issuer := Issuer, client_id := Id} = Client, Form) ->
    maybe
        {ok, Url} ?= kylix_issuer:endpoint(Issuer, "token_endpoint"),
        {Headers, More} = proved(Client),
        {ok, Status, Answer} ?= kylix_issuer:post(Issuer, Url, Form ++ More, Headers),
        case {Status, Answer} of
            {200, #{"access_token" := Access, "token_type" := Type}} when is_binary(Access), is_binary(Type) ->
                case string:lowercase(Type) of
                    "bearer" -> {ok, maps:merge(timed(Answer, #{access => Access}), #{K => T || {K, N} <- [{id, "id_token"}, {refresh, "refresh_token"}], #{N := T} <- [Answer], is_binary(T)})};
                    _ -> {error, refused}
                end;
            _ ->
                %% Only the name of the error: the rest may have what was sent.
                logger:warning("kylix_oidc: ~ts answered ~w ~0tp to ~ts", [Client.name, Status, maps:get("error", Answer, none), Id]),
                {error, Status >= 500 ? unavailable : refused}
        end
    else
        {error, _} -> {error, unavailable}
    end.

-spec timed(kylix_jwt:claims(), tokens()) -> tokens().
timed(#{"expires_in" := N}, Tokens) when is_integer(N) -> Tokens#{until => erlang:system_time(second) + N};
timed(_, Tokens) -> Tokens.

-spec proved(client()) -> {[{binary(), binary()}], [{binary(), binary()}]}.
proved(#{client_id := Id, client_secret := Secret, issuer := Issuer}) ->
    case kylix_issuer:lists(Issuer, "token_endpoint_auth_methods_supported") of
        {ok, Methods} when Methods =/= [] ->
            case "client_secret_post" in Methods andalso "client_secret_basic" not in Methods of
                true -> {[], [{"client_id", Id}, {"client_secret", Secret}]};
                false -> {[basic(Id, Secret)], []}
            end;
        _ -> {[basic(Id, Secret)], []}
    end;
proved(#{client_id := Id}) -> {[], [{"client_id", Id}]}.

%% RFC 6749 says that the two are in the encoding of a form before the Basic.
-spec basic(binary(), binary()) -> {binary(), binary()}.
basic(Id, Secret) -> {"authorization", <<"Basic ", (base64:encode(<<(uri_string:quote(Id))/binary, ":", (uri_string:quote(Secret))/binary>>))/binary>>}.

%% OpenID Connect Core, 3.1.3.7: who came in, said by this server, to this client, in the answer to this login.
-spec identified(client(), tokens(), Nonce :: binary() | any) -> {ok, Sub :: binary()} | {error, unavailable | invalid_token}.
identified(#{issuer := Issuer, algorithms := Algorithms, name := Name, client_id := Id, clock_skew := Skew}, #{id := Text, access := Access}, Nonce) ->
    Now = erlang:system_time(second),
    maybe
        {ok, #{header := Header, claims := Claims} = Token} ?= kylix_jwt:decode(Text),
        true ?= maps:get("alg", Header, none) in Algorithms,
        {ok, Keys} ?= kylix_issuer:keys(Issuer, kid(Header)),
        true ?= kylix_jwt:is_signed(Token, Keys, Algorithms),
        #{"iss" := Name, "aud" := Audience, "exp" := Until, "iat" := At, "sub" := Sub} ?= Claims,
        true ?= Audience === Id orelse is_list(Audience) andalso Id in Audience andalso (length(Audience) === 1 orelse is_map_key("azp", Claims)),
        true ?= maps:get("azp", Claims, Id) === Id,
        true ?= is_number(Until) andalso Until + Skew > Now andalso is_number(At) andalso At =< Now + Skew,
        true ?= Nonce === any orelse maps:get("nonce", Claims, none) === Nonce,
        <<Half:16/binary, _/binary>> = crypto:hash(sha256, Access),
        true ?= maps:get("at_hash", Claims, kylix_jwt:encode64(Half)) === kylix_jwt:encode64(Half),
        true ?= is_binary(Sub) andalso Sub =/= <<>>,
        {ok, Sub}
    else
        {error, unavailable} -> {error, unavailable};
        _ -> {error, invalid_token}
    end;
identified(_, _, _) -> {error, invalid_token}.

-spec kid(kylix_jwt:claims()) -> binary() | none.
kid(#{"kid" := Kid}) when is_binary(Kid) -> Kid;
kid(_) -> none.

%% ------------------------------------------------------------------
%% After it
%% ------------------------------------------------------------------

%% New tokens, for the same person. A server that changes the refresh token at each use gives another, and the old one is not kept.
-spec refreshed(client(), tokens()) -> {ok, tokens()} | {error, ended | unavailable}.
refreshed(Client, #{refresh := Refresh, sub := Sub} = Old) ->
    maybe
        {ok, New} ?= exchanged(Client, [{"grant_type", "refresh_token"}, {"refresh_token", Refresh}]),
        {ok, Sub} ?= is_map_key(id, New) ? identified(Client, New, any) : {ok, Sub},
        {ok, maps:merge(maps:remove(until, Old), New)}
    else
        {error, unavailable} -> {error, unavailable};
        _ -> {error, ended}
    end;
refreshed(_, _) -> {error, ended}.

%% Where the person leaves the server too, if it has such an address. With the ID token it does not ask who is leaving.
-spec end_session_url(client(), tokens() | none) -> {ok, binary()} | none.
end_session_url(#{issuer := Issuer, client_id := Id} = Client, Tokens) ->
    case kylix_issuer:endpoint(Issuer, "end_session_endpoint") of
        {ok, Url} ->
            {ok, with_query(Url, [{"client_id", Id}]
                ++ [{"id_token_hint", T} || #{id := T} <- [Tokens]]
                ++ [{"post_logout_redirect_uri", U} || #{post_logout_redirect_uri := U} <- [Client]])};
        {error, _} -> none
    end.

%% RFC 7009, when the server has it: the refresh token ends there too. The session here ended already, whatever the answer.
-spec revoked(client(), tokens()) -> ok.
revoked(#{issuer := Issuer} = Client, #{refresh := Refresh}) ->
    case kylix_issuer:endpoint(Issuer, "revocation_endpoint") of
        {ok, Url} ->
            {Headers, More} = proved(Client),
            _ = kylix_issuer:post(Issuer, Url, [{"token", Refresh}, {"token_type_hint", "refresh_token"} | More], Headers),
            ok;
        {error, _} -> ok
    end;
revoked(_, _) -> ok.
