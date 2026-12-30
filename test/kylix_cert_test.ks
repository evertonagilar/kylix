%% kylix_cert with the ssl of Erlang in the two sides, and with openssl as judge when it is here.
-module(kylix_cert_test).
-export([run/0]).

-spec run() -> no_return().
run() ->
    {ok, _} = application:ensure_all_started(ssl),
    Ca = kylix_cert:authority("test"), Other = kylix_cert:authority("test"),
    Print = kylix_cert:fingerprint(Ca),
    Here = kylix_cert:server(["localhost", "127.0.0.1", "::1"], Ca), Elsewhere = kylix_cert:server(["other.lan", "10.0.0.1"], Ca),
    Failed = [Name || {Name, Want, Test} <- [
        {"the authority with the fingerprint is trusted, by IP", ok, fun() -> meets(Here, Ca, Print, "127.0.0.1") end},
        {"and by name", ok, fun() -> meets(Here, Ca, Print, "localhost") end},
        {"another authority with the same name is not", {error, unknown_ca}, fun() -> meets(kylix_cert:server(["127.0.0.1"], Other), Other, Print, "127.0.0.1") end},
        {"one who sends the good authority but was not signed by it is not", {error, refused}, fun() -> bad(meets(kylix_cert:server(["127.0.0.1"], Other), Ca, Print, "127.0.0.1")) end},
        {"a certificate of another address is not", {error, refused}, fun() -> bad(meets(Elsewhere, Ca, Print, "127.0.0.1")) end},
        {"the certificate of the server is not an authority", {error, refused}, fun() -> bad(meets(kylix_cert:server(["127.0.0.1"], Here), Here, Print, "127.0.0.1")) end},
        {"goes to PEM and comes back", Ca, fun() -> {C, K} = kylix_cert:to_pem(Ca), kylix_cert:from_pem(C, K) end},
        {"the fingerprint has 43 characters", 43, fun() -> byte_size(Print) end},
        {"openssl agrees", ok, fun() -> openssl(Ca, Here) end}
    ], not is(Name, Want, Test)],
    io:format("kylix_cert: ~s~n", [Failed =:= [] ? "all passed" : "FAILED"]),
    halt(Failed =:= [] ? 0 : 1).

-spec is(charlist(), ok | 43 | map() | {error, atom()}, fun(() -> ok | 43 | map() | {error, atom()})) -> boolean().
is(Name, Want, Test) ->
    Got = try Test() catch C:R:St -> {C, R, St} end,
    Got =:= Want orelse io:format("FAILED ~ts~n  ~0tp~n", [Name, Got]),
    Got =:= Want.

-spec bad(ok | {error, atom() | tuple()}) -> ok | {error, refused}.
bad(ok) -> ok;
bad({error, _}) -> {error, refused}.

%% A server that shows Mine and then Ca, and a client that only knows the fingerprint
-spec meets(map(), map(), binary(), binary()) -> ok | {error, atom() | tuple()}.
meets(#{cert := Cert, key := Key}, #{cert := Root}, Print, Host) ->
    logger:set_primary_config(level, none),
    {ok, L} = ssl:listen(0, [{certs_keys, [#{cert => [Cert, Root], key => {'ECPrivateKey', public_key:der_encode('ECPrivateKey', Key)}}]}, {ip, {127, 0, 0, 1}}, {reuseaddr, true}]),
    {ok, {_, Port}} = ssl:sockname(L),
    Server = spawn(fun() -> {ok, S} = ssl:transport_accept(L), _ = ssl:handshake(S, 5000), timer:sleep(5000) end),
    Result = case ssl:connect(binary_to_list(Host), Port, [inet, {verify, verify_peer}, {log_level, none} | kylix_cert:pinned(Print)], 5000) of
        {ok, C} -> ssl:close(C);
        {error, {tls_alert, {Why, _}}} -> {error, Why};
        {error, Why} -> {error, Why}
    end,
    exit(Server, kill), ssl:close(L),
    Result.

-spec openssl(map(), map()) -> ok | charlist().
openssl(Ca, Mine) ->
    case os:find_executable(~s"openssl") of
        false -> ok;
        _ ->
            {CaPem, _} = kylix_cert:to_pem(Ca), {Pem, Key} = kylix_cert:to_pem(Mine),
            ok = file:write_file("cert-ca.pem", CaPem), ok = file:write_file("cert-own.pem", [Pem, Key]),
            Said = os:cmd(~s"openssl verify -x509_strict -purpose sslserver -verify_ip 127.0.0.1 -CAfile cert-ca.pem cert-own.pem; openssl ec -in cert-own.pem -check -noout 2>&1"),
            _ = file:delete("cert-ca.pem"), _ = file:delete("cert-own.pem"),
            string:find(Said, "cert-own.pem: OK") =/= nomatch andalso string:find(Said, "EC Key valid") =/= nomatch ? ok : Said
    end.
