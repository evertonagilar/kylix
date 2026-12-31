%% Signed JSON Web Tokens (RFC 7515, 7517, 7518 and 7519), with crypto and public_key of the OTP.
%%
%%     Keys = kylix_jwt:keys(json:decode(JwkSet)),
%%     {ok, Token} = kylix_jwt:decode(Text),
%%     true = kylix_jwt:is_signed(Token, Keys, ["RS256", "ES256"]).
%%
%% It says who signed. If the claims are good (issuer, audience, time) is a question for who knows what to expect: kylix_oauth2.
-module(kylix_jwt).
-export([decode/1, is_signed/3, keys/1, is_algorithm/1, sign/4, public_jwk/2, encode64/1, decode64/1]).
-export_type([token/0, key/0, claims/0, json/0, private_key/0, jwk/0]).

-include_lib("public_key/include/public_key.hrl").

-type json() :: binary() | number() | boolean() | null | [json()] | #{binary() => json()}.
-type claims() :: #{binary() => json()}.
-type jwk() :: #{binary() => json()}.
-type token() :: #{header := claims(), claims := claims(), input := binary(), signature := binary()}.
%% kid: the name of the key in the set, none when it has no name, and any for a secret, that is of the configuration. alg: the only algorithm that the set lets it be used with.
-type key() :: #{kid := binary() | none | any, alg := binary() | any, key := material()}.
-type material() :: {rsa, #'RSAPublicKey'{}} | {ec, {#'ECPoint'{}, {namedCurve, tuple()}}} | {secret, binary()}.
-type private_key() :: #'RSAPrivateKey'{} | #'ECPrivateKey'{} | binary().

%% A token of a real server has some KB, and it comes in a header.
-define(MAX_BYTES, 16384).
%% NIST SP 800-131A, and RFC 7518 for the size of the secret.
-define(MIN_RSA_BITS, 2048).
-define(MIN_SECRET, 32).
-define(PSS, [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, 32}]).

-spec is_algorithm(binary()) -> boolean().
is_algorithm(Name) -> Name in ["RS256", "PS256", "ES256", "HS256"].

%% The parts of a token, that is not verified yet. A header with "crit" asks for something that is not done here, and the RFC
%% says to refuse it.
-spec decode(binary()) -> {ok, token()} | {error, malformed | too_large}.
decode(Text) when byte_size(Text) > ?MAX_BYTES -> {error, too_large};
decode(Text) ->
    maybe
        [Head, Body, Sig] ?= binary:split(Text, ".", [global]),
        {ok, Header} ?= object(Head),
        false ?= is_map_key("crit", Header),
        {ok, Claims} ?= object(Body),
        {ok, Signature} ?= decode64(Sig),
        {ok, #{header => Header, claims => Claims, input => <<Head/binary, ".", Body/binary>>, signature => Signature}}
    else
        _ -> {error, malformed}
    end.

-spec object(binary()) -> {ok, claims()} | error.
object(Text) ->
    maybe
        {ok, Bytes} ?= decode64(Text),
        try json:decode(Bytes) of Map when is_map(Map) -> {ok, Map}; _ -> error catch error:_ -> error end
    end.

%% By a key of the set, with one of the algorithms that the caller accepts. The algorithm of the header only chooses between
%% these, and it must be of the type of the key: a public key is never the secret of a HMAC.
-spec is_signed(token(), [key()], Algorithms :: [binary()]) -> boolean().
is_signed(#{header := #{"alg" := Alg} = Header, input := Input, signature := Signature}, Keys, Algorithms) when is_binary(Alg) ->
    Alg in Algorithms andalso is_algorithm(Alg) andalso lists:any(K -> is_by(Alg, Input, Signature, K.key), candidates(Header, Alg, Keys));
is_signed(_, _, _) -> false.

%% Two keys may have the same name, one of each type. Without a name in the token, the key must be the only one that fits.
-spec candidates(claims(), binary(), [key()]) -> [key()].
candidates(Header, Alg, Keys) ->
    Fit = [K || #{alg := A} = K <- Keys, A === any orelse A === Alg, fits(Alg, K.key)],
    case Header of
        #{"kid" := Kid} -> [K || K <- Fit, K.kid === Kid orelse K.kid === any];
        _ -> case Fit of [_] -> Fit; _ -> [] end
    end.

-spec fits(binary(), material()) -> boolean().
fits("RS256", {rsa, _}) -> true;
fits("PS256", {rsa, _}) -> true;
fits("ES256", {ec, _}) -> true;
fits("HS256", {secret, _}) -> true;
fits(_, _) -> false.

-spec is_by(binary(), binary(), binary(), material()) -> boolean().
is_by("RS256", Input, Signature, {rsa, Key}) -> public_key:verify(Input, sha256, Signature, Key);
is_by("PS256", Input, Signature, {rsa, Key}) -> public_key:verify(Input, sha256, Signature, Key, ?PSS);
%% The JWS has the two numbers, 32 bytes each, and the OTP takes them in DER.
is_by("ES256", Input, <<R:256, S:256>>, {ec, Key}) when R > 0, S > 0 ->
    public_key:verify(Input, sha256, public_key:der_encode('ECDSA-Sig-Value', #'ECDSA-Sig-Value'{r = R, s = S}), Key);
is_by("HS256", Input, Signature, {secret, Secret}) when byte_size(Signature) === 32 ->
    crypto:hash_equals(crypto:mac(hmac, sha256, Secret, Input), Signature);
is_by(_, _, _, _) -> false.

%% The keys of a set that can verify a signature. What is of another use, of another type, or weak is left out, as the RFC
%% says for what is not known. A secret has no place in a set that a server shows to all.
-spec keys(jwk()) -> [key()].
keys(#{"keys" := List}) when is_list(List) -> [K || #{} = J <- List, K <- key(J)];
keys(_) -> [].

-spec key(jwk()) -> [key()].
key(Jwk) ->
    maybe
        true ?= maps:get("use", Jwk, "sig") === "sig",
        true ?= can_verify(maps:get("key_ops", Jwk, none)),
        {ok, Key} ?= material(Jwk),
        [#{kid => maps:get("kid", Jwk, none), alg => maps:get("alg", Jwk, any), key => Key}]
    else
        _ -> []
    end.

-spec can_verify(json() | none) -> boolean().
can_verify(none) -> true;
can_verify(Ops) -> is_list(Ops) andalso "verify" in Ops.

-spec material(jwk()) -> {ok, material()} | error.
material(#{"kty" := "RSA", "n" := N64, "e" := E64}) when is_binary(N64), is_binary(E64) ->
    maybe
        {ok, N} ?= decode64(N64),
        {ok, E} ?= decode64(E64),
        Modulus = binary:decode_unsigned(N),
        Exponent = binary:decode_unsigned(E),
        true ?= Modulus >= 1 bsl (?MIN_RSA_BITS - 1) andalso Exponent > 1 andalso Exponent band 1 === 1,
        {ok, {rsa, #'RSAPublicKey'{modulus = Modulus, publicExponent = Exponent}}}
    else
        _ -> error
    end;
material(#{"kty" := "EC", "crv" := "P-256", "x" := X64, "y" := Y64}) when is_binary(X64), is_binary(Y64) ->
    case {decode64(X64), decode64(Y64)} of
        {{ok, <<X:32/binary>>}, {ok, <<Y:32/binary>>}} -> {ok, {ec, {#'ECPoint'{point = <<4, X/binary, Y/binary>>}, {namedCurve, ?secp256r1}}}};
        _ -> error
    end;
material(_) -> error.

%% A token signed with a private key, or with the secret of HS256. Header: what goes in it besides "alg", as "kid" and "typ".
-spec sign(Algorithm :: binary(), claims(), private_key(), Header :: claims()) -> binary().
sign(Alg, Claims, Key, Header) ->
    Part = fun(Map) -> encode64(iolist_to_binary(json:encode(Map))) end,
    Input = <<(Part(Header#{"alg" => Alg}))/binary, ".", (Part(Claims))/binary>>,
    <<Input/binary, ".", (encode64(signature(Alg, Input, Key)))/binary>>.

-spec signature(binary(), binary(), private_key()) -> binary().
signature("RS256", Input, #'RSAPrivateKey'{} = Key) -> public_key:sign(Input, sha256, Key);
signature("PS256", Input, #'RSAPrivateKey'{} = Key) -> public_key:sign(Input, sha256, Key, ?PSS);
signature("ES256", Input, #'ECPrivateKey'{} = Key) ->
    #'ECDSA-Sig-Value'{r = R, s = S} = public_key:der_decode('ECDSA-Sig-Value', public_key:sign(Input, sha256, Key)),
    <<R:256, S:256>>;
signature("HS256", Input, Secret) when byte_size(Secret) >= ?MIN_SECRET -> crypto:mac(hmac, sha256, Secret, Input).

%% What a server shows of its key.
-spec public_jwk(#'RSAPrivateKey'{} | #'ECPrivateKey'{}, Kid :: binary()) -> jwk().
public_jwk(#'RSAPrivateKey'{modulus = N, publicExponent = E}, Kid) ->
    #{"kty" => "RSA", "use" => "sig", "alg" => "RS256", "kid" => Kid, "n" => encode64(binary:encode_unsigned(N)), "e" => encode64(binary:encode_unsigned(E))};
public_jwk(#'ECPrivateKey'{publicKey = <<4, X:32/binary, Y:32/binary>>}, Kid) ->
    #{"kty" => "EC", "crv" => "P-256", "use" => "sig", "alg" => "ES256", "kid" => Kid, "x" => encode64(X), "y" => encode64(Y)}.

-spec encode64(binary()) -> binary().
encode64(Bytes) -> base64:encode(Bytes, #{mode => urlsafe, padding => false}).

%% Only the alphabet of the RFC: base64 of the OTP passes over spaces and line breaks.
-spec decode64(binary()) -> {ok, binary()} | error.
decode64(Text) ->
    case re:run(Text, "^[A-Za-z0-9_-]+$", [{capture, none}, dollar_endonly]) of
        match -> try {ok, base64:decode(Text, #{mode => urlsafe, padding => false})} catch error:_ -> error end;
        nomatch -> error
    end.
