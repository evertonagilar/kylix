%% Certificates of a program that is its own authority, for who has no public one:
%%
%%     Ca = kylix_cert:authority(~"my site"),
%%     Mine = kylix_cert:server([~"site.lan", ~"10.0.0.5"], Ca),
%%     {Cert, Key} = kylix_cert:to_pem(Mine).
%%
%% Who connects trusts the authority by its fingerprint, that comes by another way, as inside a code of invitation:
%%
%%     ssl:connect(Host, Port, [{verify, verify_peer} | kylix_cert:pinned(Fingerprint)]).
%%
%% The names, the dates and the signatures are still verified by ssl: only the root is another. The server has to send the
%% authority too, after its own certificate. The keys are of the curve P-256.
-module(kylix_cert).
-export([authority/1, server/2, to_pem/1, from_pem/2, fingerprint/1, pinned/1]).
-export_type([pair/0, fingerprint/0]).

-include_lib("public_key/include/public_key.hrl").

-define(SHA256_ECDSA, {1, 2, 840, 10045, 4, 3, 2}).
-define(DAYS, 3650).

-type pair() :: #{cert := public_key:der_encoded(), key := #'ECPrivateKey'{}}.
-type fingerprint() :: binary().    % SHA-256 of the certificate, in base64 for addresses

-spec authority(Name :: binary()) -> pair().
authority(Name) ->
    Key = new_key(), Called = {rdnSequence, [[#'AttributeTypeAndValue'{type = ?'id-at-commonName', value = {utf8String, Name}}]]},
    sign(Key, Called, Called, Key, [
        extension(?'id-ce-basicConstraints', true, #'BasicConstraints'{cA = true}),
        extension(?'id-ce-keyUsage', true, [keyCertSign, cRLSign])
    ]).

%% Names: the names and the IP addresses by which the server is called.
-spec server(Names :: [binary(), ...], Authority :: pair()) -> pair().
server([_ | _] = Names, #{cert := Ca, key := CaKey}) ->
    #'OTPCertificate'{tbsCertificate = #'OTPTBSCertificate'{subject = Issuer}} = public_key:pkix_decode_cert(Ca, otp),
    %% The names are only in subjectAltName, that has no limit of size.
    sign(new_key(), {rdnSequence, []}, Issuer, CaKey, [
        extension(?'id-ce-keyUsage', true, [digitalSignature]),
        extension(?'id-ce-extKeyUsage', false, [?'id-kp-serverAuth']),
        extension(?'id-ce-subjectAltName', true, [alternative(N) || N <- Names])
    ]).

-spec alternative(binary()) -> {iPAddress, binary()} | {dNSName, charlist()}.
alternative(Name) ->
    Text = binary_to_list(Name),
    case inet:parse_strict_address(Text) of
        {ok, {A, B, C, D}} -> {iPAddress, <<A, B, C, D>>};
        {ok, Ip6} -> {iPAddress, << <<N:16>> || N <- tuple_to_list(Ip6) >>};
        {error, _} -> {dNSName, Text}
    end.

%% The public part and the private one. The second is a secret.
-spec to_pem(pair()) -> {Cert :: binary(), Key :: binary()}.
to_pem(#{cert := Cert, key := Key}) ->
    {public_key:pem_encode([{'Certificate', Cert, not_encrypted}]), public_key:pem_encode([public_key:pem_entry_encode('ECPrivateKey', Key)])}.

-spec from_pem(Cert :: binary(), Key :: binary()) -> pair().
from_pem(Cert, Key) ->
    [{'Certificate', Der, not_encrypted} | _] = public_key:pem_decode(Cert),
    [Entry] = public_key:pem_decode(Key),
    #{cert => Der, key => public_key:pem_entry_decode(Entry)}.

-spec fingerprint(pair() | public_key:der_encoded()) -> fingerprint().
fingerprint(#{cert := Der}) -> fingerprint(Der);
fingerprint(Der) -> base64:encode(crypto:hash(sha256, Der), #{mode => urlsafe, padding => false}).

%% Options of ssl for who only trusts the authority with this fingerprint
-spec pinned(fingerprint()) -> [ssl:tls_client_option()].
pinned(Fingerprint) ->
    Trusted = fun(Chain) ->
        case [Der || Der <- Chain, fingerprint(Der) === Fingerprint] of [Der | _] -> {trusted_ca, Der}; [] -> unknown_ca end
    end,
    [{cacerts, []}, {partial_chain, Trusted}].

%% ---

-spec new_key() -> #'ECPrivateKey'{}.
new_key() -> public_key:generate_key({namedCurve, secp256r1}).

%% It begins a day before, for clocks that are late.
-spec sign(#'ECPrivateKey'{}, {rdnSequence, [[#'AttributeTypeAndValue'{}]]}, {rdnSequence, [[#'AttributeTypeAndValue'{}]]}, #'ECPrivateKey'{}, [#'Extension'{}]) -> pair().
sign(#'ECPrivateKey'{publicKey = Public} = Key, Subject, Issuer, #'ECPrivateKey'{publicKey = Signer} = SignerKey, Extensions) ->
    {Today, _} = calendar:universal_time(),
    Day = calendar:date_to_gregorian_days(Today),
    Cert = public_key:pkix_sign(#'OTPTBSCertificate'{
        version = v3, serialNumber = binary:decode_unsigned(crypto:strong_rand_bytes(8)),
        signature = #'SignatureAlgorithm'{algorithm = ?SHA256_ECDSA, parameters = asn1_NOVALUE},
        issuer = Issuer, subject = Subject,
        validity = #'Validity'{notBefore = date(Day - 1), notAfter = date(Day + ?DAYS)},
        subjectPublicKeyInfo = #'OTPSubjectPublicKeyInfo'{
            algorithm = #'PublicKeyAlgorithm'{algorithm = ?'id-ecPublicKey', parameters = {namedCurve, ?secp256r1}},
            subjectPublicKey = #'ECPoint'{point = Public}},
        extensions = Extensions ++ [
            extension(?'id-ce-subjectKeyIdentifier', false, crypto:hash(sha, Public)),
            extension(?'id-ce-authorityKeyIdentifier', false, #'AuthorityKeyIdentifier'{keyIdentifier = crypto:hash(sha, Signer)})]
    }, SignerKey),
    #{cert => Cert, key => Key}.

-spec extension(tuple(), boolean(), Value) -> #'Extension'{} when Value :: term().
extension(Id, Critical, Value) -> #'Extension'{extnID = Id, critical = Critical, extnValue = Value}.

%% RFC 5280: with two digits in the year until 2049
-spec date(non_neg_integer()) -> {utcTime | generalTime, charlist()}.
date(Day) ->
    {Y, M, D} = calendar:gregorian_days_to_date(Day),
    Rest = io_lib:format("~2..0w~2..0w000000Z", [M, D]),
    Y < 2050 ? {utcTime, lists:flatten(io_lib:format("~2..0w~s", [Y rem 100, Rest]))} : {generalTime, lists:flatten(io_lib:format("~4..0w~s", [Y, Rest]))}.
