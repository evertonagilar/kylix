%% TLS between two Erlang systems, that may be Kylix and the official one:
%%   main([server, Dir]) makes the certificates, listens and echoes until a client says stop;
%%   main([client, Dir]) connects with each version, cipher and kind of key, with and without its own certificate.
-module(kylix_tls_test).
-export([main/1]).

-define(BIG, 300000).

main([server, Dir]) ->
    {ok, _} = application:ensure_all_started(ssl), logger:set_primary_config(level, error),
    Data = [{K, data(K)} || K <- [rsa, ec, ed]],
    Ports = [begin
        #{server_config := Server} = D,
        {ok, L} = ssl:listen(0, [{ip, {127, 0, 0, 1}}, {reuseaddr, true}, {versions, ['tlsv1.3', 'tlsv1.2']}, {verify, Verify}, {fail_if_no_peer_cert, Verify =:= verify_peer},
                                 {alpn_preferred_protocols, [<<"h2">>, <<"http/1.1">>]}, {session_tickets, stateless}, binary, {active, false} | Server]),
        Self = self(), [spawn_link(fun() -> accept(L, Self) end) || _ <- [1, 2, 3]],
        {ok, {_, Port}} = ssl:sockname(L), {{K, Verify}, Port}
    end || {K, D} <- Data, Verify <- [verify_none, verify_peer]],
    ok = file:write_file(filename:join(Dir, "tmp"), term_to_binary({Ports, [{K, maps:get(client_config, D)} || {K, D} <- Data]})),
    ok = file:rename(filename:join(Dir, "tmp"), filename:join(Dir, "ready")),
    receive stop -> halt() after 100000 -> halt(1) end;
main([client, Dir]) ->
    {ok, _} = application:ensure_all_started(ssl), logger:set_primary_config(level, error),
    {Ports, Clients} = ready(filename:join(Dir, "ready"), 100),
    Suites = [{V, S} || V <- ['tlsv1.3', 'tlsv1.2'], S <- [default | ssl:cipher_suites(default, V)], S =:= default orelse kx(V, S)],
    Tests = [{K, Verify, Port, V, S} || {{K, Verify}, Port} <- Ports, {V, S} <- Suites, fits(K, V, S)],
    Results = [try talk(Port, V, S, proplists:get_value(K, Clients)) of ok -> ok
               catch C:R -> io:format("  FAILED ~p ~p ~p ~p: ~P~n", [K, Verify, V, S, {C, R}, 25]), bad end || {K, Verify, Port, V, S} <- Tests],
    Others = [other(Name, F) || {Name, F} <- others(Ports, Clients)],
    {_, P} = hd(Ports), {ok, Stop} = ssl:connect("localhost", P, [{verify, verify_none}, {active, false}]), ssl:send(Stop, "stop"),
    All = Results ++ Others,
    io:format("tls: ~p of ~p passed~n", [length([ok || ok <- All]), length(All)]),
    halt(case lists:member(bad, All) of true -> 1; false -> 0 end).

ready(F, N) when N > 0 -> case file:read_file(F) of {ok, B} -> binary_to_term(B); _ -> timer:sleep(200), ready(F, N - 1) end.

data(Kind) ->
    Key = case Kind of rsa -> {rsa, 2048, 65537}; ec -> {namedCurve, secp256r1}; ed -> {namedCurve, ed25519} end,
    Chain = #{root => [{key, Key}, {digest, sha256}], intermediates => [[{key, Key}, {digest, sha256}]], peer => [{key, Key}, {digest, sha256}]},
    public_key:pkix_test_data(#{server_chain => Chain, client_chain => Chain}).

kx('tlsv1.3', #{key_exchange := K}) -> K =:= any;
kx(_, #{key_exchange := K}) -> lists:member(K, [ecdhe_rsa, ecdhe_ecdsa, dhe_rsa, rsa]).
fits(ed, 'tlsv1.2', _) -> false;
fits(_, _, default) -> true;
fits(rsa, _, #{key_exchange := K}) -> K =/= ecdhe_ecdsa;
fits(ed, 'tlsv1.3', _) -> true;
fits(_, _, #{key_exchange := K}) -> lists:member(K, [any, ecdhe_ecdsa]).

accept(L, Owner) ->
    {ok, T} = ssl:transport_accept(L),
    case ssl:handshake(T, 10000) of {ok, S} -> echo(S, Owner); _ -> ok end,
    accept(L, Owner).
echo(S, Owner) ->
    case ssl:recv(S, 0, 10000) of
        {ok, <<"stop">>} -> Owner ! stop;
        {ok, B} -> ok = ssl:send(S, B), echo(S, Owner);
        _ -> ssl:close(S)
    end.

talk(Port, V, Suite, Config) ->
    {ok, S} = ssl:connect("localhost", Port, [{versions, [V]}, {verify, verify_peer}, {server_name_indication, disable}, binary, {active, false}, {alpn_advertised_protocols, [<<"http/1.1">>]}
                                              | [{ciphers, [Suite]} || Suite =/= default] ++ Config], 10000),
    {ok, [{protocol, V}, {selected_cipher_suite, Used}]} = ssl:connection_information(S, [protocol, selected_cipher_suite]),
    true = Suite =:= default orelse Suite =:= Used,
    {ok, <<"http/1.1">>} = ssl:negotiated_protocol(S),
    {ok, _} = ssl:peercert(S),
    ok = echoed(S, <<"hello">>), ok = echoed(S, binary:copy(<<"0123456789">>, ?BIG div 10)),
    ssl:close(S).

echoed(S, Data) -> Self = self(), spawn_link(fun() -> ok = ssl:send(S, Data), Self ! sent end), {ok, Data} = ssl:recv(S, byte_size(Data), 20000), receive sent -> ok end.

other(Name, F) -> try F() of true -> ok; X -> io:format("  FAILED ~p: ~P~n", [Name, X, 25]), bad catch C:R -> io:format("  FAILED ~p: ~P~n", [Name, {C, R}, 25]), bad end.
others(Ports, Clients) ->
    Port = proplists:get_value({rsa, verify_none}, Ports), Strict = proplists:get_value({rsa, verify_peer}, Ports), Mine = proplists:get_value(rsa, Clients),
    Go = fun(P, O) -> ssl:connect("localhost", P, [{active, false}, binary | O], 10000) end,
    [{unknown_ca, fun() -> {error, {tls_alert, {unknown_ca, _}}} = Go(Port, [{verify, verify_peer}, {cacerts, proplists:get_value(cacerts, proplists:get_value(ec, Clients))}]), true end},
     {no_certificate, fun() -> {error, {tls_alert, {_, _}}} = Go(Strict, [{verify, verify_none}, {versions, ['tlsv1.2']}]), true end},
     {wrong_name, fun() -> {error, {tls_alert, {bad_certificate, _}}} = Go(Port, [{verify, verify_peer}, {server_name_indication, "other.example"} | Mine]), true end},
     {exporter, fun() -> {ok, S} = Go(Port, [{verify, verify_none}]), {ok, K} = ssl:export_key_materials(S, [<<"label">>], [<<"context">>], [32]), byte_size(hd(K)) =:= 32 end},
     {ticket, fun() ->
         O = [{verify, verify_none}, {versions, ['tlsv1.3']}, {session_tickets, auto}],
         {ok, S1} = Go(Port, O), ok = echoed(S1, <<"a">>), timer:sleep(300), ssl:close(S1),
         {ok, S2} = Go(Port, O), {ok, [{session_resumption, R}]} = ssl:connection_information(S2, [session_resumption]), ssl:close(S2), R end},
     {resumption, fun() ->
         O = [{verify, verify_none}, {versions, ['tlsv1.2']}],
         {ok, S1} = Go(Port, O ++ [{reuse_sessions, save}]), {ok, [{session_id, Id}, {session_data, D}]} = ssl:connection_information(S1, [session_id, session_data]), ok = echoed(S1, <<"a">>), ssl:close(S1),
         {ok, S2} = Go(Port, O ++ [{reuse_session, {Id, D}}]), {ok, [{session_resumption, R}]} = ssl:connection_information(S2, [session_resumption]), ssl:close(S2), R end},
     {groups, fun() -> lists:all(fun(G) -> {ok, S} = Go(Port, [{verify, verify_none}, {versions, ['tlsv1.3']}, {supported_groups, [G]}]), ok = echoed(S, <<"a">>), ssl:close(S), true end,
         [x25519, x448, secp256r1, secp384r1, secp521r1]) end},
     {active, fun() -> {ok, S} = ssl:connect("localhost", Port, [{verify, verify_none}, {active, true}, list]), ok = ssl:send(S, "abc"),
         receive {ssl, S, "abc"} -> ssl:close(S), true after 5000 -> timeout end end}].
