%% The crypto module in Kylix and in the official Erlang, with the same libcrypto: the results and the
%% errors have to be equal, and what one of them signs, encrypts or agrees on has to serve the other.
%% main([first, File]) does the work and writes it; main([second, File, Mine]) repeats it and checks the first.
-module(kylix_crypto_test).
-export([main/1, compare/1]).

main([first, File]) -> save(File), halt();
main([second, Theirs, Mine]) ->
    {ok, B} = file:read_file(Theirs),
    {_, Given} = binary_to_term(B),
    save(Mine),
    Bad = [K || {K, V} <- Given, try accept(K, V) of true -> false; _ -> true catch _:_ -> true end],
    [io:format("  REFUSED ~p~n", [K]) || K <- Bad],
    halt(min(1, length(Bad))).

save(File) -> ok = file:write_file(File, term_to_binary({fixed(), made()})).

compare([A, B]) ->
    [{Fa, _}, {Fb, _}] = [begin {ok, X} = file:read_file(F), binary_to_term(X) end || F <- [A, B]],
    Bad = [{K, V, W} || {{K, V}, {K, W}} <- lists:zip(Fa, Fb), V =/= W],
    [io:format("  DIFFERENT ~p~n    official: ~P~n    kylix:    ~P~n", [K, V, 30, W, 30]) || {K, V, W} <- Bad],
    io:format("crypto: ~p of ~p equal~n", [length(Fa) - length(Bad), length(Fa)]),
    halt(min(1, length(Bad))).

%% Only the class and the reason: the stack is not the same.
t(F) -> try F() of V when is_reference(V) -> ref; V -> {ok, V} catch C:R -> {C, R} end.

data() -> <<"The quick brown fox jumps over the lazy dog, twice and then some more text">>.
bytes(N) -> binary:part(iolist_to_binary([<<X:32>> || X <- lists:seq(1, N div 4 + 1)]), 0, N).

fixed() ->
    Hashes = crypto:supports(hashs), Ciphers = crypto:supports(ciphers),
    lists:flatten([
        [{{supports, K}, t(fun() -> L = crypto:supports(K), case K of ciphers -> lists:sort(L); _ -> L end end)} || K <- [hashs, ciphers, kems, public_keys, macs, curves, rsa_opts, foo]],
        {info, t(fun crypto:info/0)}, {info_lib, t(fun crypto:info_lib/0)}, {fips, t(fun crypto:info_fips/0)},
        [{{hash_info, H}, t(fun() -> crypto:hash_info(H) end)} || H <- [foo, 1 | Hashes]],
        [{{cipher_info, C}, t(fun() -> crypto:cipher_info(C) end)} || C <- [foo, 1 | Ciphers]],
        [hash(H, D) || H <- [foo, 1 | Hashes], D <- [<<>>, data(), [1, [<<2>>, 3]], <<1:3>>, foo, bytes(20000)]],
        [{{xof, H, L}, t(fun() -> S = crypto:hash_update(crypto:hash_init(H), data()), crypto:hash_final_xof(S, L) end)}
         || H <- [shake128, shake256], L <- [8, 256, 4096, foo]],
        {bad_state, t(fun() -> crypto:hash_update(foo, <<>>) end)}, {bad_state, t(fun() -> crypto:hash_final(make_ref()) end)},
        [{{hmac, H, K}, t(fun() -> crypto:mac(hmac, H, K, data()) end)} || H <- [foo | Hashes], K <- [<<>>, <<"key">>, bytes(300), foo]],
        [{{cmac, C, N}, t(fun() -> crypto:mac(cmac, C, bytes(N), data()) end)} || C <- [aes_128_cbc, aes_cbc, aes_256_cbc, blowfish_cbc, foo], N <- [15, 16, 32]],
        [{{poly1305, N}, t(fun() -> crypto:mac(poly1305, bytes(N), data()) end)} || N <- [31, 32]],
        {mac, t(fun() -> crypto:mac(foo, sha, <<>>, <<>>) end)}, {mac, t(fun() -> crypto:mac(hmac, sha, <<>>, foo) end)},
        [{{mac_state, M}, t(fun() -> S = crypto:mac_init(M, X, K), crypto:mac_update(S, "ab"), crypto:mac_final(crypto:mac_update(S, data())) end)}
         || {M, X, K} <- [{hmac, sha256, <<"k">>}, {hmac, foo, <<"k">>}, {cmac, aes_128_cbc, bytes(16)}, {cmac, aes_128_cbc, bytes(3)}, {foo, sha, <<>>}, {hmac, sha, foo}]],
        {mac_state, t(fun() -> crypto:mac_update(foo, <<>>) end)}, {mac_state, t(fun() -> crypto:mac_final(make_ref()) end)},
        {mac_state, t(fun() -> crypto:mac_update(crypto:mac_init(hmac, sha, <<>>), foo) end)},
        [{{pbkdf2, A}, t(fun() -> apply(crypto, pbkdf2_hmac, A) end)}
         || A <- [[sha256, <<"p">>, <<"salt">>, 1000, 70], [sha, <<>>, <<>>, 1, 20], [md5, <<>>, <<>>, 1, 20], [foo, <<>>, <<>>, 1, 20], [sha, x, <<>>, 1, 20],
                  [sha, <<>>, x, 1, 20], [sha, <<>>, <<>>, 0, 20], [sha, <<>>, <<>>, 1, 0], [sha, <<>>, <<>>, x, 20], [sha, <<>>, <<>>, -1, 20], [sha, <<>>, <<>>, 1, 1 bsl 32],
                  [sha, <<>>, <<>>, 1 bsl 32, 1], [sha, <<>>, <<>>, 1, x]]],
        [stream(C, D, O) || C <- Ciphers, D <- [<<>>, bytes(16), data()], O <- [true, false, [{encrypt, true}, {padding, pkcs_padding}], [{padding, zero}], [{padding, none}]]],
        [{{stream_error, A}, t(fun() -> apply(crypto, crypto_one_time, A) end)}
         || A <- [[foo, <<>>, <<>>, <<>>, true], [aes_cbc, bytes(5), bytes(16), <<>>, true], [aes_cbc, bytes(16), bytes(5), <<>>, true], [aes_cbc, bytes(16), foo, <<>>, true],
                  [aes_cbc, foo, bytes(16), <<>>, true], [aes_cbc, bytes(16), bytes(16), foo, true], [aes_cbc, bytes(16), bytes(16), <<>>, foo], ["a", <<>>, <<>>, <<>>, true],
                  [aes_cbc, bytes(16), bytes(16), <<>>, [foo]], [aes_cbc, bytes(16), bytes(16), <<>>, [{foo, 1}]], [aes_cbc, bytes(16), bytes(16), <<>>, [{encrypt, 1}]],
                  [aes_cbc, bytes(16), bytes(16), <<>>, [{padding, 1}]], [aes_cbc, bytes(16), bytes(16), <<>>, [{padding, none}, {padding, none}]],
                  [aes_cbc, bytes(16), bytes(16), <<>>, [{encrypt, true}, {encrypt, true}]], [aes_128_gcm, bytes(16), bytes(12), <<>>, true], [aes_cbc, bytes(16), undefined, <<>>, true]]],
        {bad_stream, t(fun() -> crypto:crypto_update(foo, <<>>) end)}, {bad_stream, t(fun() -> crypto:crypto_final(foo) end)}, {bad_stream, t(fun() -> crypto:crypto_get_data(foo) end)},
        [aead(C, D, A, T) || C <- [aes_128_gcm, aes_gcm, aes_256_gcm, aes_128_ccm, aes_256_ccm, chacha20_poly1305, sm4_gcm, sm4_ccm], D <- [<<>>, data(), bytes(16384)], A <- [<<>>, <<"aad">>], T <- [16, 8, 3]],
        [{{aead_error, A}, t(fun() -> apply(crypto, crypto_one_time_aead, A) end)}
         || A <- [[foo, <<>>, <<>>, <<>>, <<>>, 16, true], [aes_gcm, bytes(3), <<>>, <<>>, <<>>, 16, true], [aes_gcm, bytes(16), <<>>, <<>>, <<>>, 16, true],
                  [aes_gcm, bytes(16), bytes(12), foo, <<>>, 16, true], [aes_gcm, bytes(16), bytes(12), <<>>, foo, 16, true], [aes_gcm, bytes(16), bytes(12), <<>>, <<>>, foo, true],
                  [aes_gcm, bytes(16), bytes(12), <<>>, <<>>, 16, foo], [aes_gcm, foo, bytes(12), <<>>, <<>>, 16, true], [aes_gcm, bytes(16), foo, <<>>, <<>>, 16, true],
                  [aes_cbc, bytes(16), bytes(16), <<>>, <<>>, 16, true], [aes_gcm, bytes(16), bytes(12), <<"abc">>, <<>>, bytes(16), false],
                  [aes_128_ccm, bytes(16), bytes(12), <<"abc">>, <<>>, bytes(16), false], [chacha20_poly1305, bytes(32), bytes(12), <<"abc">>, <<>>, bytes(16), false],
                  [aes_gcm, bytes(16), bytes(12), <<"abc">>, <<>>, foo, false], ["x", bytes(16), bytes(12), <<>>, <<>>, 16, true]]],
        [{{aead_init, A}, t(fun() -> apply(crypto, crypto_one_time_aead_init, A) end)}
         || A <- [[aes_gcm, bytes(16), 16, true], [foo, bytes(16), 16, true], [aes_gcm, bytes(2), 16, true], [aes_cbc, bytes(16), 16, true], [aes_gcm, bytes(16), foo, true], [aes_gcm, bytes(16), 16, foo]]],
        [{{aead_state, X}, t(fun() -> crypto:crypto_one_time_aead(X, bytes(12), <<"ab">>, <<>>) end)} || X <- [foo, 1]],
        {aead_state, t(fun() -> crypto:crypto_one_time_aead(crypto:crypto_one_time_aead_init(aes_gcm, bytes(16), 16, false), bytes(12), <<"ab">>, <<>>) end)},
        {aead_state, t(fun() -> crypto:crypto_one_time_aead(crypto:crypto_one_time_aead_init(aes_gcm, bytes(16), 16, false), bytes(12), bytes(40), <<>>) end)},
        signatures(), keys(), numbers()]).

hash(H, D) ->
    [{{hash, H, byte_size(term_to_binary(D))}, t(fun() -> crypto:hash(H, D) end)},
     {{hash_state, H, byte_size(term_to_binary(D))},
      t(fun() -> S0 = crypto:hash_init(H), S1 = crypto:hash_update(S0, D), S2 = crypto:hash_update(S1, "x"), [crypto:hash_final(S) || S <- [S2, S1, S0, S1]] end)}].

stream(C, D, O) ->
    I = try crypto:cipher_info(C) catch _:_ -> #{key_length => 16, iv_length => 16} end,
    #{key_length := K, iv_length := V} = I,
    [{{stream, C, byte_size(D), O}, t(fun() -> crypto:crypto_one_time(C, bytes(K), bytes(V), D, O) end)},
     {{stream_state, C, byte_size(D), O}, t(fun() ->
         S = crypto:crypto_init(C, bytes(K), bytes(V), O), A = crypto:crypto_update(S, D), B = crypto:crypto_update(S, "abc"), Data = crypto:crypto_get_data(S),
         {A, B, Data, t(fun() -> crypto:crypto_final(S) end), crypto:crypto_get_data(S)} end)}].

aead(C, D, A, T) ->
    #{key_length := K} = try crypto:cipher_info(C) catch _:_ -> #{key_length => 16} end,
    Name = {C, byte_size(D), A, T},
    [{{aead, Name}, t(fun() -> {E, Tag} = crypto:crypto_one_time_aead(C, bytes(K), bytes(12), D, A, T, true),
         {crypto:hash(sha, E), Tag, D =:= crypto:crypto_one_time_aead(C, bytes(K), bytes(12), E, A, Tag, false),
          crypto:crypto_one_time_aead(C, bytes(K), bytes(12), E, <<"other">>, Tag, false)} end)},
     {{aead_once, Name}, t(fun() ->
         Enc = crypto:crypto_one_time_aead_init(C, bytes(K), T, true), Dec = crypto:crypto_one_time_aead_init(C, bytes(K), T, false),
         [begin E = crypto:crypto_one_time_aead(Enc, <<N:96>>, D, A), {crypto:hash(sha, E), D =:= crypto:crypto_one_time_aead(Dec, <<N:96>>, E, A)} end || N <- [1, 2, 3]] end)}].

%% An RSA key of 1024 bits, so that the test does not wait; its P and Q are fixed.
rsa() ->
    P = 16#f9a5a0c5d5f3b2f7c3f6f2a4b3e3cfd5c1f4a8d0b6a6e2c9d7f1b9b4b8e5e3a1c8d2f3b6a9c4e7d1f2a5b8c3e6d9f1a4b7c2e5d8f3a6b9c1e4d7f2a5b0000001,
    Q = 16#e3b1c2d4f5a6978877665544332211ffeeddccbbaa99887766554433221100ffeeddccbbaa99887766554433221100ffeeddccbbaa998877665544332210000001,
    {P1, Q1} = {prime(P), prime(Q)}, E = 65537, N = P1 * Q1, D = inverse(E, (P1 - 1) * (Q1 - 1)),
    {[E, N], [E, N, D], [E, N, D, P1, Q1, D rem (P1 - 1), D rem (Q1 - 1), inverse(Q1, P1)]}.
prime(N) -> case crypto:mod_pow(2, N - 1, N) =:= <<1>> andalso crypto:mod_pow(3, N - 1, N) =:= <<1>> andalso (N - 1) rem 65537 =/= 0 of true -> N; false -> prime(N + 2) end.
inverse(A, M) -> {1, X, _} = egcd(A, M), ((X rem M) + M) rem M.
egcd(A, 0) -> {A, 1, 0};
egcd(A, B) -> {G, X, Y} = egcd(B, A rem B), {G, Y, X - (A div B) * Y}.

signatures() ->
    {Pub, Short, Priv} = rsa(), D = data(),
    Ec = binary:copy(<<7>>, 32), {EcPub, _} = crypto:generate_key(ecdh, secp256r1, Ec),
    Ed = bytes(32), {EdPub, _} = crypto:generate_key(eddsa, ed25519, Ed),
    Verify = fun(A, H, K, P, O) -> fun() -> S = crypto:sign(A, H, D, K, O), {crypto:verify(A, H, D, S, P, O), crypto:verify(A, H, <<"x">>, S, P, O)} end end,
    [{rsa_key, Priv},
     [{{rsa, H, O}, t(fun() -> crypto:sign(rsa, H, D, Priv, O) end)} || H <- [sha, sha256, sha384, sha512, md5, none, foo, blake2s, 1], O <- [[], [{rsa_padding, rsa_pkcs1_padding}], [{rsa_padding, rsa_x931_padding}],
         [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_pss_saltlen, 0}], [{rsa_padding, foo}], [foo], [{foo, 1}], foo, [{rsa_pss_saltlen, foo}], [{rsa_mgf1_md, foo}], [{rsa_mgf1_md, 1}]]],
     [{{rsa_short, H}, t(fun() -> crypto:sign(rsa, H, D, Short) end)} || H <- [sha256, sha512]],
     {rsa_digest, t(fun() -> crypto:sign(rsa, sha256, {digest, crypto:hash(sha256, D)}, Priv) end)},
     [{{rsa_digest, X}, t(fun() -> crypto:sign(rsa, sha256, X, Priv) end)} || X <- [{digest, <<1>>}, {digest, foo}, {foo, <<1>>}, {a, b, c}, foo]],
     [{{pss, H, O}, t(Verify(rsa, H, Priv, Pub, [{rsa_padding, rsa_pkcs1_pss_padding} | O]))} || H <- [sha256, sha384], O <- [[], [{rsa_pss_saltlen, -1}], [{rsa_pss_saltlen, 32}, {rsa_mgf1_md, sha}], [{rsa_pss_saltlen, 500}]]],
     [{{ecdsa, H}, t(Verify(ecdsa, H, [Ec, secp256r1], [EcPub, secp256r1], []))} || H <- [sha, sha256, sha512, none, foo]],
     {ecdsa, t(fun() -> crypto:sign(ecdsa, sha256, D, [Ec, foo]) end)}, {ecdsa, t(fun() -> crypto:sign(ecdsa, sha256, D, [Ec, secp256r1], [{a, 1}]) end)},
     {ecdsa, t(fun() -> crypto:verify(ecdsa, sha256, D, <<1>>, [EcPub, secp256r1]) end)}, {ecdsa, t(fun() -> crypto:verify(ecdsa, sha256, D, <<1>>, [<<4>>, secp256r1]) end)},
     {eddsa, t(fun() -> crypto:sign(eddsa, none, D, [Ed, ed25519]) end)}, {eddsa, t(Verify(eddsa, none, [Ed, ed25519], [EdPub, ed25519], []))},
     {eddsa, t(fun() -> crypto:sign(eddsa, none, D, [<<1>>, ed25519]) end)}, {eddsa, t(fun() -> crypto:sign(eddsa, none, D, [Ed, foo]) end)},
     [{{bad_key, A, K}, t(fun() -> crypto:sign(A, sha256, D, K) end)} || A <- [rsa, dss, ecdsa, eddsa, foo], K <- [[1, 2], [foo], foo, <<>>]],
     [{{bad_key, A, K}, t(fun() -> crypto:verify(A, sha256, D, <<"sig">>, K) end)} || A <- [rsa, dss, ecdsa, eddsa, foo], K <- [[1, 2], [foo], foo, <<>>]],
     {verify, t(fun() -> crypto:verify(rsa, sha256, D, foo, Pub) end)}, {verify, t(fun() -> crypto:verify(rsa, sha256, D, <<"s">>, Pub) end)},
     [{{private_encrypt, P, byte_size(X)}, t(fun() -> C = crypto:private_encrypt(rsa, X, Priv, P), {C, crypto:public_decrypt(rsa, C, Pub, P)} end)}
      || P <- [rsa_pkcs1_padding, rsa_no_padding, foo, [{rsa_padding, rsa_pkcs1_padding}, {signature_md, sha256}]], X <- [<<"abc">>, bytes(32), <<0, (bytes(127))/binary>>, bytes(200)]],
     [{{public_encrypt, P}, t(fun() -> crypto:private_decrypt(rsa, crypto:public_encrypt(rsa, <<"abc">>, Pub, P), Priv, P) end)}
      || P <- [rsa_pkcs1_padding, rsa_pkcs1_oaep_padding, [{rsa_padding, rsa_pkcs1_oaep_padding}, {rsa_oaep_md, sha256}, {rsa_mgf1_md, sha}, {rsa_oaep_label, <<"label">>}],
               [{rsa_oaep_md, 1}], [{rsa_oaep_label, x}], [{rsa_mgf1_md, 1}], [{signature_md, 1}], [{foo, 1}], [x], [{rsa_padding, foo}]]],
     {decrypt, t(fun() -> crypto:private_decrypt(rsa, bytes(128), Priv, rsa_pkcs1_oaep_padding) end)}, {encrypt, t(fun() -> crypto:public_encrypt(foo, <<>>, Pub, []) end)},
     {encrypt, t(fun() -> crypto:public_encrypt(rsa, foo, Pub, []) end)}, {encrypt, t(fun() -> crypto:public_encrypt(rsa, <<>>, foo, []) end)},
     {encrypt, t(fun() -> crypto:public_encrypt(ecdsa, <<>>, [EcPub, secp256r1], []) end)},
     [{{public_of, A, K}, t(fun() -> crypto:privkey_to_pubkey(A, K) end)} || {A, K} <- [{rsa, Priv}, {rsa, Short}, {rsa, [1]}, {ecdsa, [Ec, secp256r1]}, {dss, [1, 2, 3, 4]}, {foo, 1}]]].

keys() ->
    Named = crypto:supports(curves) -- [ed25519, ed448, x25519, x448], P = prime(1 bsl 255 + 1),
    [[{{ec, C, N}, t(fun() -> crypto:generate_key(ecdh, C, N) end)} || C <- [foo | Named], N <- [5, <<0, 0, 9>>]],
     [{{ec, C}, t(fun() -> {A, X} = crypto:generate_key(ecdh, C), {B, Y} = crypto:generate_key(ecdh, C),
                           {byte_size(A), byte_size(X), crypto:compute_key(ecdh, B, X, C) =:= crypto:compute_key(ecdh, A, Y, C)} end)} || C <- [foo | Named]],
     [{{ecdh, C}, t(fun() -> {A, _} = crypto:generate_key(ecdh, C, 77777), crypto:compute_key(ecdh, A, 99, C) end)} || C <- [secp256r1, secp384r1, secp521r1, brainpoolP256r1, sect283k1, x25519]],
     {explicit, t(fun() -> {Def, _} = crypto_ec_curves:curve_with_name(secp256r1), crypto:generate_key(ecdh, Def, 5) end)},
     {explicit, t(fun() -> {Def, _} = crypto_ec_curves:curve_with_name(secp256r1), {A, _} = crypto:generate_key(ecdh, Def, 5), crypto:compute_key(ecdh, A, 7, Def) end)},
     {explicit, t(fun() -> crypto:generate_key(ecdh, {{prime_field, 7}, {1, 2, none}, <<4, 1, 1>>, 5, 1}, 5) end)},
     [{{ecdh_error, A}, t(fun() -> apply(crypto, compute_key, [ecdh | A]) end)} || A <- [[<<4>>, 5, secp256r1], [foo, 5, secp256r1], [<<4>>, 5, foo], [<<1>>, <<1>>, x25519], [foo, <<1>>, x25519]]],
     [{{raw, T, C}, t(fun() -> crypto:generate_key(T, C, bytes(N)) end)} || {T, C, N} <- [{eddh, x25519, 32}, {eddh, x448, 56}, {eddsa, ed25519, 32}, {eddsa, ed448, 57}, {eddsa, ed25519, 3}]],
     [{{seed, C}, t(fun() -> {A, _} = crypto:generate_key(C, [], {seed, bytes(32)}), crypto:hash(sha, A) end)} || C <- [mldsa44, mldsa65, mldsa87, mlkem768, foo]],
     [{{sized, C}, t(fun() -> {A, X} = crypto:generate_key(C, []), {byte_size(A), byte_size(X)} end)} || C <- [mldsa44, mlkem512, mlkem768, slh_dsa_sha2_128f, foo]],
     [{{message, C, O}, t(fun() -> {A, X} = crypto:generate_key(C, []), S = crypto:sign(C, none, data(), X, O),
         {byte_size(S), crypto:verify(C, none, data(), S, A, O), crypto:verify(C, none, <<"x">>, S, A, O)} end)}
      || C <- [mldsa44, mldsa65, slh_dsa_sha2_128f], O <- [[], [{context_string, <<"c">>}], [{context_string, bytes(256)}], [{foo, 1}]]],
     {expanded, t(fun() -> {_, X} = crypto:generate_key(mldsa44, []), byte_size(crypto:sign(mldsa44, none, <<>>, {expandedkey, X})) end)},
     {expanded, t(fun() -> crypto:sign(mldsa44, none, <<>>, {foo, <<>>}) end)}, {expanded, t(fun() -> crypto:sign(slh_dsa_sha2_128f, none, <<>>, {seed, <<>>}) end)},
     [{{kem, C}, t(fun() -> {A, X} = crypto:generate_key(C, []), {S, E} = crypto:encapsulate_key(C, A), {byte_size(E), byte_size(S), S =:= crypto:decapsulate_key(C, X, E)} end)} || C <- [mlkem512, mlkem768, mlkem1024]],
     [{{kem, A}, t(fun() -> apply(crypto, encapsulate_key, A) end)} || A <- [[foo, <<>>], [mlkem768, <<>>], [mlkem768, foo]]],
     {kem, t(fun() -> crypto:decapsulate_key(mlkem768, <<>>, foo) end)},
     [{{dh, A}, t(fun() -> apply(crypto, generate_key, [dh | A]) end)} || A <- [[[P, 2], 5], [[P, foo], 5], [[foo, 2], 5], [[P], 5], [foo, 5], [[P, 2], foo], [[P, 2, foo], 5]]],
     {dh, t(fun() -> G = group14(), {A, X} = crypto:generate_key(dh, G), {B, Y} = crypto:generate_key(dh, G ++ [256]), {byte_size(Y) =< 32, crypto:compute_key(dh, B, X, G) =:= crypto:compute_key(dh, A, Y, G)} end)},
     {dh, t(fun() -> [P14, G] = L = group14(), crypto:compute_key(dh, crypto:mod_pow(G, 123456789, P14), 987654321, L) end)},
     [{{dh_error, A}, t(fun() -> apply(crypto, compute_key, [dh | A]) end)} || A <- [[foo, 5, group14()], [5, foo, group14()], [5, 5, [1]], [1, 5, group14()]]],
     [{{rsa_generate, A}, t(fun() -> {[E, N], K} = crypto:generate_key(rsa, A), {E, byte_size(N), length(K), [byte_size(X) =< 128 || X <- K] =/= []} end)} || A <- [{1024, 65537}, {1024, 3}, {100, 3}, {foo, 3}, {1024, foo}]]].

group14() ->
    [16#FFFFFFFFFFFFFFFFC90FDAA22168C234C4C6628B80DC1CD129024E088A67CC74020BBEA63B139B22514A08798E3404DDEF9519B3CD3A431B302B0A6DF25F14374FE1356D6D51C245E485B576625E7EC6F44C42E9A637ED6B0BFF5CB6F406B7EDEE386BFB5A899FA5AE9F24117C4B1FE649286651ECE45B3DC2007CB8A163BF0598DA48361C55D39A69163FA8FD24CF5F83655D23DCA3AD961C62F356208552BB9ED529077096966D670C354E4ABC9804F1746C08CA18217C32905E462E36CE3BE39E772C180E86039B2783A2EC07A28FB5C55DF06F4C52C9DE2BCBF6955817183995497CEA956AE515D2261898FA051015728E5A8AACAA68FFFFFFFFFFFFFFFF, 2].

numbers() ->
    G = [Gp, Gg] = [binary:encode_unsigned(N) || N <- group14()], V = crypto:mod_pow(Gg, 77, Gp),
    [[{{pow, A}, t(fun() -> apply(crypto, mod_pow, A) end)} || A <- [[2, 100, 97], [2, 1 bsl 300, 1 bsl 200 + 1], [0, 5, 7], [2, 5, 0], [foo, 1, 2], [2, 5, 32]]],
     [{{srp, Ver}, t(fun() ->
         {A, X} = crypto:generate_key(srp, {user, [Gg, Gp, Ver]}, bytes(32)), {B, Y} = crypto:generate_key(srp, {host, [V, Gg, Gp, Ver]}, bytes(31)),
         {A, B, crypto:compute_key(srp, B, {A, X}, {user, [<<77>>, Gp, Gg, Ver]}), crypto:compute_key(srp, A, {B, Y}, {host, [V, Gp, Ver]})} end)} || Ver <- ['3', '6', '6a']],
     {srp, t(fun() -> crypto:compute_key(srp, Gp, {<<1>>, <<2>>}, {user, [<<77>>, Gp, Gg, '6a']}) end)}, {srp, length(G)},
     {exor, t(fun() -> crypto:exor(<<1, 2, 3>>, [3, 2, 1]) end)}, {exor, t(fun() -> crypto:exor(<<1>>, <<>>) end)},
     {equals, t(fun() -> {crypto:hash_equals(<<1>>, <<1>>), crypto:hash_equals(<<1>>, <<2>>)} end)}, {equals, t(fun() -> crypto:hash_equals(<<1>>, <<>>) end)},
     {random, t(fun() -> {byte_size(crypto:strong_rand_bytes(33)), crypto:strong_rand_bytes(0)} end)}, {random, t(fun() -> crypto:strong_rand_bytes(-1) end)},
     {random, t(fun() -> lists:usort([crypto:rand_uniform(5, 8) || _ <- lists:seq(1, 200)]) end)}, {random, t(fun() -> crypto:rand_uniform(5, 5) end)},
     {random, t(fun() -> crypto:rand_seed(<<"x">>) end)}, {random, t(fun() -> crypto:rand_seed(foo) end)},
     {random, t(fun() -> crypto:rand_seed_s(), lists:usort([rand:uniform(3) || _ <- lists:seq(1, 200)]) end)}].

%% What has chance in it: made here, checked by the other side.
made() ->
    {Pub, _, Priv} = rsa(), D = data(),
    Curves = [secp256r1, secp384r1, secp521r1, brainpoolP256r1],
    [{{sign, rsa, Pub, O}, crypto:sign(rsa, sha256, D, Priv, O)} || O <- [[], [{rsa_padding, rsa_pkcs1_pss_padding}], [{rsa_padding, rsa_pkcs1_pss_padding}, {rsa_mgf1_md, sha}, {rsa_pss_saltlen, 20}]]] ++
    [begin {P, K} = crypto:generate_key(ecdh, C), {{sign, ecdsa, [P, C], []}, crypto:sign(ecdsa, sha256, D, [K, C])} end || C <- Curves] ++
    [begin {P, K} = crypto:generate_key(eddsa, C), {{sign, eddsa, [P, C], []}, crypto:sign(eddsa, none, D, [K, C])} end || C <- [ed25519, ed448]] ++
    [{{decrypt, O}, crypto:public_encrypt(rsa, D, Pub, O)} || O <- [rsa_pkcs1_padding], byte_size(D) < 100] ++
    [{{decrypt, O}, crypto:public_encrypt(rsa, D, Pub, O)} || O <- [rsa_pkcs1_oaep_padding]] ++
    [begin {P, K} = crypto:generate_key(T, C), {Q, L} = crypto:generate_key(T, C), {{agree, T, C, Q, K}, {P, L, crypto:compute_key(T, Q, K, C)}} end
     || {T, C} <- [{ecdh, secp256r1}, {ecdh, secp521r1}, {eddh, x25519}, {eddh, x448}, {dh, group14()}]] ++
    [begin {P, K} = crypto:generate_key(mlkem768, []), {S, E} = crypto:encapsulate_key(mlkem768, P), {{kem, K, E}, S} end || lists:member(mlkem768, crypto:supports(kems))] ++
    [begin {P, K} = crypto:generate_key(mldsa65, []), {{message, P}, crypto:sign(mldsa65, none, D, K)} end || lists:member(mldsa65, crypto:supports(public_keys))].

accept({sign, A, Pub, O}, S) -> crypto:verify(A, sha256, data(), S, Pub, O);
accept({decrypt, O}, C) -> {_, _, Priv} = rsa(), crypto:private_decrypt(rsa, C, Priv, O) =:= data();
accept({agree, T, C, Q, K}, {P, L, S}) -> crypto:compute_key(T, P, L, C) =:= S andalso crypto:compute_key(T, Q, K, C) =:= S;
accept({kem, K, E}, S) -> crypto:decapsulate_key(mlkem768, K, E) =:= S;
accept({message, P}, S) -> crypto:verify(mldsa65, none, data(), S, P).
