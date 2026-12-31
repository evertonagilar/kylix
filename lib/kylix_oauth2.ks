%% OAuth 2.0 / OpenID Connect protocol authenticator provider (#201).
%%
%% Single generic `oauth2` provider supporting strict JWT validation (HS256,
%% RS256, ES256), RFC 7662 opaque token introspection, and RFC 8414 / OIDC
%% discovery metadata validation. Uses OTP `crypto` and `public_key` only.
-module(kylix_oauth2).
-behaviour(kylix_authenticator).

-export([
    init/1, close/1, capabilities/1, authenticate/3,
    sign_hs256/3, verify_jwt/2,
    validate_introspection/2, validate_discovery/2,
    b64url_encode/1, b64url_decode/1
]).

-type oauth2_state :: #{
    issuer := binary,
    audience := binary,
    mode := 'jwt' | 'introspection',
    allowed_algs := [binary],
    clock_skew_sec := non_neg_integer,
    hs256_secret => binary,
    jwks => #{binary => kylix_security:sec_val},
    introspect_fn => function,
    default_kind := kylix_security:principal_kind,
    groups_claim := binary,
    roles_claim := binary,
    permissions_claim := binary
}.

-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, oauth2_state()} | {error, atom()}.
init(Opts) when is_map(Opts) ->
    Issuer = to_bin(maps:get(issuer, Opts, <<>>)),
    Audience = to_bin(maps:get(audience, Opts, <<>>)),
    Mode = maps:get(mode, Opts, jwt),
    case Issuer =/= <<>> andalso Audience =/= <<>> andalso Mode in [jwt, introspection] of
        false ->
            {error, invalid_config};
        true ->
            Algs = [to_bin(A) || A <- maps:get(allowed_algs, Opts, [<<"RS256">>, <<"ES256">>, <<"HS256">>])],
            %% Never allow alg=none in configuration
            case lists:member(<<"none">>, [string:lowercase(A) || A <- Algs]) orelse Algs === [] of
                true ->
                    {error, insecure_algorithm};
                false ->
                    State0 = #{
                        issuer => Issuer,
                        audience => Audience,
                        mode => Mode,
                        allowed_algs => Algs,
                        clock_skew_sec => maps:get(clock_skew_sec, Opts, 60),
                        default_kind => maps:get(default_kind, Opts, user),
                        groups_claim => to_bin(maps:get(groups_claim, Opts, <<"groups">>)),
                        roles_claim => to_bin(maps:get(roles_claim, Opts, <<"roles">>)),
                        permissions_claim => to_bin(maps:get(permissions_claim, Opts, <<"permissions">>))
                    },
                    State1 = case maps:find(hs256_secret, Opts) of
                        {ok, Sec} when is_binary(Sec), byte_size(Sec) >= 16 -> State0#{hs256_secret => Sec};
                        _ -> State0
                    end,
                    State2 = case maps:find(jwks, Opts) of
                        {ok, Keys} when is_map(Keys) -> State1#{jwks => Keys};
                        _ -> State1
                    end,
                    State3 = case maps:find(introspect_fn, Opts) of
                        {ok, Fn} when is_function(Fn, 1) -> State2#{introspect_fn => Fn};
                        _ -> State2
                    end,
                    {ok, State3}
            end
    end;
init(_) ->
    {error, invalid_config}.

-spec close(oauth2_state()) -> ok.
close(_) -> ok.

-spec capabilities(oauth2_state()) -> kylix_security:provider_capabilities().
capabilities(#{mode := jwt}) ->
    #{bearer => true, jwt => true, introspection => false};
capabilities(#{mode := introspection}) ->
    #{bearer => true, jwt => false, introspection => true}.

-spec authenticate(oauth2_state(), kylix_security:credential(), kylix_security:request_context()) ->
    kylix_security:authn_result().
authenticate(_State, #{kind := none}, _Ctx) ->
    {error, missing_credentials};
authenticate(#{mode := jwt} = State, #{kind := bearer, token := Token}, _Ctx) when is_binary(Token), Token =/= <<>> ->
    case verify_jwt(Token, State) of
        {ok, Claims} -> claims_to_principal(Claims, State);
        {error, Err} -> {error, Err}
    end;
authenticate(#{mode := introspection, introspect_fn := Fn} = State, #{kind := bearer, token := Token}, _Ctx) when is_binary(Token), Token =/= <<>> ->
    try Fn(Token) of
        {ok, Response} when is_map(Response) ->
            case validate_introspection(Response, State) of
                {ok, Claims} -> claims_to_principal(Claims, State);
                {error, Err} -> {error, Err}
            end;
        {error, _} ->
            {error, unavailable};
        _ ->
            {error, unavailable}
    catch
        _:_ -> {error, unavailable}
    end;
authenticate(#{mode := introspection}, #{kind := bearer}, _Ctx) ->
    {error, unavailable};
authenticate(_, _, _) ->
    {error, unsupported_credential}.

%% ------------------------------------------------------------------
%% JWT signing & strict verification (RFC 8725 / RFC 9068)
%% ------------------------------------------------------------------

-spec sign_hs256(#{binary() => kylix_security:sec_val()}, binary(), #{binary() => kylix_security:sec_val()}) -> binary().
sign_hs256(Claims, Secret, ExtraHeader) when is_map(Claims), is_binary(Secret), byte_size(Secret) >= 16, is_map(ExtraHeader) ->
    Header = maps:merge(#{<<"alg">> => <<"HS256">>, <<"typ">> => <<"JWT">>}, ExtraHeader),
    H = b64url_encode(iolist_to_binary(json:encode(Header))),
    P = b64url_encode(iolist_to_binary(json:encode(Claims))),
    SigningInput = <<H/binary, ".", P/binary>>,
    Sig = b64url_encode(crypto:mac(hmac, sha256, Secret, SigningInput)),
    <<SigningInput/binary, ".", Sig/binary>>.

-spec verify_jwt(binary(), oauth2_state()) -> {ok, #{binary() => kylix_security:sec_val()}} | {error, kylix_security:authn_error()}.
verify_jwt(Token, State) when is_binary(Token) ->
    case binary:split(Token, <<".">>, [global]) of
        [HB64, PB64, SB64] when HB64 =/= <<>>, PB64 =/= <<>>, SB64 =/= <<>> ->
            case {decode_json_part(HB64), decode_json_part(PB64), b64url_decode(SB64)} of
                {{ok, Header}, {ok, Payload}, {ok, Sig}} when is_map(Header), is_map(Payload) ->
                    SigningInput = <<HB64/binary, ".", PB64/binary>>,
                    case verify_header_and_sig(Header, SigningInput, Sig, State) of
                        ok -> validate_claims(Payload, State);
                        {error, Err} -> {error, Err}
                    end;
                _ ->
                    {error, invalid_credentials}
            end;
        _ ->
            {error, invalid_credentials}
    end;
verify_jwt(_, _) ->
    {error, invalid_credentials}.

-spec verify_header_and_sig(#{binary() => kylix_security:sec_val()}, binary(), binary(), oauth2_state()) ->
    ok | {error, kylix_security:authn_error()}.
verify_header_and_sig(#{<<"alg">> := Alg} = Header, SigningInput, Sig, #{allowed_algs := Allowed} = State) when is_binary(Alg) ->
    %% Reject alg=none and any algorithm not explicitly allowlisted
    case string:lowercase(Alg) === <<"none">> orelse not lists:member(Alg, Allowed) of
        true ->
            {error, invalid_credentials};
        false ->
            verify_signature(Alg, Header, SigningInput, Sig, State)
    end;
verify_header_and_sig(_, _, _, _) ->
    {error, invalid_credentials}.

-spec verify_signature(binary(), #{binary() => kylix_security:sec_val()}, binary(), binary(), oauth2_state()) ->
    ok | {error, kylix_security:authn_error()}.
verify_signature(<<"HS256">>, _Header, SigningInput, Sig, #{hs256_secret := Secret}) when is_binary(Secret) ->
    Expected = crypto:mac(hmac, sha256, Secret, SigningInput),
    case byte_size(Expected) === byte_size(Sig) andalso crypto:hash_equals(Expected, Sig) of
        true -> ok;
        false -> {error, invalid_credentials}
    end;
verify_signature(Alg, Header, SigningInput, Sig, #{jwks := Jwks}) when Alg === <<"RS256">>; Alg === <<"ES256">> ->
    Kid = maps:get(<<"kid">>, Header, <<"default">>),
    case maps:find(Kid, Jwks) of
        {ok, PubKey} ->
            try
                case public_key:verify(SigningInput, sha256, Sig, PubKey) of
                    true -> ok;
                    false -> {error, invalid_credentials}
                end
            catch
                _:_ -> {error, invalid_credentials}
            end;
        error ->
            {error, invalid_credentials}
    end;
verify_signature(_, _, _, _, _) ->
    {error, invalid_credentials}.

-spec validate_claims(#{binary() => kylix_security:sec_val()}, oauth2_state()) ->
    {ok, #{binary() => kylix_security:sec_val()}} | {error, kylix_security:authn_error()}.
validate_claims(Claims, #{issuer := ExpectedIss, audience := ExpectedAud, clock_skew_sec := Skew}) ->
    Now = erlang:system_time(second),
    case maps:get(<<"iss">>, Claims, undefined) of
        ExpectedIss ->
            case match_audience(maps:get(<<"aud">>, Claims, undefined), ExpectedAud) of
                false ->
                    {error, audience_mismatch};
                true ->
                    case check_time_claims(Claims, Now, Skew) of
                        ok ->
                            case maps:get(<<"sub">>, Claims, <<>>) of
                                Sub when is_binary(Sub), Sub =/= <<>> -> {ok, Claims};
                                _ -> {error, invalid_credentials}
                            end;
                        Err ->
                            Err
                    end
            end;
        _ ->
            {error, issuer_mismatch}
    end.

-spec check_time_claims(#{binary() => kylix_security:sec_val()}, integer(), non_neg_integer()) ->
    ok | {error, kylix_security:authn_error()}.
check_time_claims(Claims, Now, Skew) ->
    case maps:get(<<"exp">>, Claims, undefined) of
        Exp when is_integer(Exp) ->
            case Now > Exp + Skew of
                true ->
                    {error, expired_credentials};
                false ->
                    case maps:get(<<"nbf">>, Claims, undefined) of
                        undefined -> ok;
                        Nbf when is_integer(Nbf), Now + Skew >= Nbf -> ok;
                        _ -> {error, invalid_credentials}
                    end
            end;
        _ ->
            {error, invalid_credentials}
    end.

-spec match_audience(kylix_security:sec_val(), binary()) -> boolean().
match_audience(Aud, Expected) when is_binary(Aud) ->
    Aud === Expected;
match_audience(Auds, Expected) when is_list(Auds) ->
    lists:member(Expected, Auds);
match_audience(_, _) ->
    false.

%% ------------------------------------------------------------------
%% RFC 7662 Introspection & RFC 8414 / OIDC Discovery validation
%% ------------------------------------------------------------------

-spec validate_introspection(#{binary() => kylix_security:sec_val()}, oauth2_state()) ->
    {ok, #{binary() => kylix_security:sec_val()}} | {error, kylix_security:authn_error()}.
validate_introspection(#{<<"active">> := true} = Resp, State) ->
    validate_claims(Resp, State);
validate_introspection(#{<<"active">> := false}, _State) ->
    {error, invalid_credentials};
validate_introspection(_, _State) ->
    {error, invalid_credentials}.

-spec validate_discovery(#{binary() => kylix_security:sec_val()}, binary()) ->
    {ok, #{binary() => kylix_security:sec_val()}} | {error, atom()}.
validate_discovery(#{<<"issuer">> := Iss, <<"jwks_uri">> := JwksUri} = Meta, ExpectedIssuer)
    when is_binary(Iss), is_binary(JwksUri) ->
    case Iss === ExpectedIssuer of
        false ->
            {error, issuer_mismatch};
        true ->
            case valid_endpoint_url(JwksUri) of
                true -> {ok, Meta};
                false -> {error, invalid_endpoint}
            end
    end;
validate_discovery(_, _) ->
    {error, invalid_discovery}.

-spec valid_endpoint_url(binary()) -> boolean().
valid_endpoint_url(<<"https://", Rest/binary>>) when Rest =/= <<>> -> true;
valid_endpoint_url(<<"http://127.0.0.1/", _/binary>>) -> true;
valid_endpoint_url(<<"http://127.0.0.1:", _/binary>>) -> true;
valid_endpoint_url(<<"http://127.0.0.1">>) -> true;
valid_endpoint_url(<<"http://localhost/", _/binary>>) -> true;
valid_endpoint_url(<<"http://localhost:", _/binary>>) -> true;
valid_endpoint_url(<<"http://localhost">>) -> true;
valid_endpoint_url(_) -> false.

%% ------------------------------------------------------------------
%% Claims normalization -> verified principal
%% ------------------------------------------------------------------

-spec claims_to_principal(#{binary() => kylix_security:sec_val()}, oauth2_state()) ->
    kylix_security:authn_result().
claims_to_principal(Claims, #{issuer := Iss, default_kind := DefaultKind, groups_claim := GC, roles_claim := RC, permissions_claim := PC}) ->
    Sub = maps:get(<<"sub">>, Claims),
    Kind = case maps:find(<<"principal_kind">>, Claims) of
        {ok, RawK} ->
            case kylix_security:parse_principal_kind(RawK) of
                {ok, K} -> K;
                {error, _} -> DefaultKind
            end;
        error ->
            DefaultKind
    end,
    Groups = str_list(maps:get(GC, Claims, [])),
    Roles = str_list(maps:get(RC, Claims, [])),
    Perms = str_list(maps:get(PC, Claims, [])),
    case kylix_security:principal_from_claims(#{
        subject => kylix_security:subject(Iss, Sub),
        kind => Kind,
        groups => Groups,
        roles => Roles,
        permissions => Perms
    }, #{provider => oauth2, source => Iss}) of
        {ok, P} -> {ok, P};
        {error, _} -> {error, invalid_credentials}
    end.

-spec b64url_encode(binary()) -> binary().
b64url_encode(Bin) ->
    base64:encode(Bin, #{mode => urlsafe, padding => false}).

-spec b64url_decode(binary()) -> {ok, binary()} | error.
b64url_decode(Bin) when is_binary(Bin) ->
    try
        {ok, base64:decode(Bin, #{mode => urlsafe, padding => false})}
    catch
        _:_ -> error
    end.

-spec decode_json_part(binary()) -> {ok, kylix_security:sec_val()} | error.
decode_json_part(B64) ->
    case b64url_decode(B64) of
        {ok, Raw} ->
            try {ok, json:decode(Raw)} catch _:_ -> error end;
        error ->
            error
    end.

-spec str_list(kylix_security:sec_val()) -> [binary()].
str_list(L) when is_list(L) -> [B || B <- L, is_binary(B)];
str_list(_) -> [].

-spec to_bin(binary() | charlist() | atom()) -> binary().
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) ->
    case unicode:characters_to_binary(L) of
        Bin when is_binary(Bin) -> Bin;
        _ -> <<>>
    end.
