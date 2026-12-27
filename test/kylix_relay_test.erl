-module(kylix_relay_test).
-export([main/0, main/1, bench/0, bench/1]).

main() ->
    main([]).

main(_) ->
    Tests = [
        {exported_and_builtin, fun test_exported_and_builtin/0},
        {error_cases, fun test_error_cases/0},
        {bidirectional_integrity, fun test_bidirectional_integrity/0},
        {half_close_ab_then_ba, fun test_half_close_ab_then_ba/0},
        {half_close_ba_then_ab, fun test_half_close_ba_then_ab/0},
        {slow_peer_backpressure, fun test_slow_peer_backpressure/0},
        {peer_drop_rst_idle, fun test_peer_drop_rst_idle/0},
        {peer_drop_rst_active, fun test_peer_drop_rst_active/0},
        {local_close_cancels, fun test_local_close_cancels/0},
        {prebuffered_data, fun test_prebuffered_data/0},
        {active_mode_silenced, fun test_active_mode_silenced/0},
        {fd_leak_check, fun test_fd_leak_check/0}
    ],
    lists:foreach(fun({Name, Fun}) ->
        Fun(),
        io:format("  ok: ~p~n", [Name])
    end, Tests),
    io:format("kylix_relay_test: ~p/~p passed~n", [length(Tests), length(Tests)]),
    init:stop().

%% ---------------------------------------------------------------------------
%% Helpers
%% ---------------------------------------------------------------------------

tcp_pair() ->
    tcp_pair([]).

tcp_pair(Opts) ->
    Base = [binary, {packet, 0}, {active, false}, {reuseaddr, true}],
    {ok, L} = gen_tcp:listen(0, Base ++ Opts),
    {ok, Port} = inet:port(L),
    Parent = self(),
    spawn_link(fun() ->
        {ok, S} = gen_tcp:accept(L, 5000),
        ok = gen_tcp:controlling_process(S, Parent),
        gen_tcp:close(L),
        Parent ! {accepted, S}
    end),
    {ok, C} = gen_tcp:connect("127.0.0.1", Port, Base ++ Opts, 5000),
    S = receive {accepted, Sock} -> Sock after 5000 -> error(accept_timeout) end,
    {C, S}.

make_stream(Seed, Bytes) ->
    Block = crypto:hash(sha256, integer_to_binary(Seed)),
    Chunk = binary:copy(Block, 2048), % 64 KiB
    make_stream_acc(Chunk, Bytes, []).

make_stream_acc(_Chunk, 0, Acc) ->
    iolist_to_binary(Acc);
make_stream_acc(Chunk, Left, Acc) when Left >= byte_size(Chunk) ->
    make_stream_acc(Chunk, Left - byte_size(Chunk), [Chunk | Acc]);
make_stream_acc(Chunk, Left, Acc) ->
    iolist_to_binary([binary:part(Chunk, 0, Left) | Acc]).

send_chunks(Sock, Bin) ->
    send_chunks(Sock, Bin, 0, byte_size(Bin)).

send_chunks(_Sock, _Bin, Off, Total) when Off >= Total ->
    ok;
send_chunks(Sock, Bin, Off, Total) ->
    Len = min(65536, Total - Off),
    ok = gen_tcp:send(Sock, binary:part(Bin, Off, Len)),
    send_chunks(Sock, Bin, Off + Len, Total).

recv_all_hash(Sock) ->
    recv_all_hash(Sock, crypto:hash_init(sha256), 0).

recv_all_hash(Sock, Ctx, Total) ->
    case gen_tcp:recv(Sock, 0, 10000) of
        {ok, Bin} ->
            recv_all_hash(Sock, crypto:hash_update(Ctx, Bin), Total + byte_size(Bin));
        {error, closed} ->
            {Total, crypto:hash_final(Ctx)}
    end.

fd_count() ->
    {ok, Entries} = file:list_dir("/proc/self/fd"),
    length(Entries).

%% ---------------------------------------------------------------------------
%% Tests
%% ---------------------------------------------------------------------------

test_exported_and_builtin() ->
    _ = gen_tcp:module_info(exports),
    true = erlang:function_exported(gen_tcp, relay, 2),
    true = erlang:is_builtin(gen_tcp, relay, 2),
    ok.

test_error_cases() ->
    %% Non-ports -> badarg
    try gen_tcp:relay(not_a_port, also_not), error(expected_badarg)
    catch error:badarg -> ok
    end,
    {C1, S1} = tcp_pair(),
    {C2, S2} = tcp_pair(),
    %% Same socket
    {error, einval} = gen_tcp:relay(S1, S1),
    %% Listen socket
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}]),
    {error, einval} = gen_tcp:relay(L, S1),
    {error, einval} = gen_tcp:relay(S1, L),
    gen_tcp:close(L),
    %% Closed socket
    {C3, S3} = tcp_pair(),
    gen_tcp:close(S3),
    gen_tcp:close(C3),
    {error, closed} = gen_tcp:relay(S1, S3),
    %% Busy while relaying
    ok = gen_tcp:relay(S1, S2),
    {error, ebusy} = gen_tcp:relay(S1, S2),
    {error, ebusy} = gen_tcp:recv(S1, 0, 100),
    {error, ebusy} = gen_tcp:send(S1, <<"nope">>),
    {error, ebusy} = inet:setopts(S1, [{active, true}]),
    gen_tcp:close(C1),
    gen_tcp:close(C2),
    receive {tcp_relay, S1, S2, {0, 0}} -> ok after 5000 -> error(relay_timeout) end,
    gen_tcp:close(S1),
    gen_tcp:close(S2),
    ok.

test_bidirectional_integrity() ->
    {ClientA, RelayA} = tcp_pair([{exit_on_close, false}]),
    {ClientB, RelayB} = tcp_pair([{exit_on_close, false}]),
    SizeAB = 4 * 1024 * 1024 + 137,
    SizeBA = 3 * 1024 * 1024 + 911,
    DataAB = make_stream(101, SizeAB),
    DataBA = make_stream(202, SizeBA),
    HashAB = crypto:hash(sha256, DataAB),
    HashBA = crypto:hash(sha256, DataBA),
    Parent = self(),
    ok = gen_tcp:relay(RelayA, RelayB),
    spawn_link(fun() ->
        spawn_link(fun() ->
            ok = send_chunks(ClientA, DataAB),
            ok = gen_tcp:shutdown(ClientA, write)
        end),
        {N, H} = recv_all_hash(ClientA),
        gen_tcp:close(ClientA),
        Parent ! {side_a, N, H}
    end),
    spawn_link(fun() ->
        spawn_link(fun() ->
            ok = send_chunks(ClientB, DataBA),
            ok = gen_tcp:shutdown(ClientB, write)
        end),
        {N, H} = recv_all_hash(ClientB),
        gen_tcp:close(ClientB),
        Parent ! {side_b, N, H}
    end),
    receive {side_a, SizeBA, HashBA} -> ok after 15000 -> error(side_a_mismatch) end,
    receive {side_b, SizeAB, HashAB} -> ok after 15000 -> error(side_b_mismatch) end,
    receive {tcp_relay, RelayA, RelayB, {SizeAB, SizeBA}} -> ok
    after 10000 -> error(relay_done_timeout)
    end,
    {ok, [{recv_oct, RecvA}, {send_oct, SendA}]} = inet:getstat(RelayA, [recv_oct, send_oct]),
    true = RecvA >= SizeAB,
    true = SendA >= SizeBA,
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    %% Ensure no stray {tcp, ...} messages arrived
    receive
        {tcp, _, _} -> error(unexpected_tcp_msg);
        {tcp_closed, _} -> error(unexpected_tcp_closed)
    after 50 -> ok
    end.

test_half_close_ab_then_ba() ->
    {ClientA, RelayA} = tcp_pair([{exit_on_close, false}]),
    {ClientB, RelayB} = tcp_pair([{exit_on_close, false}]),
    SizeAB = 1024 * 1024,
    SizeBA = 2 * 1024 * 1024,
    DataAB = make_stream(303, SizeAB),
    DataBA = make_stream(404, SizeBA),
    HashAB = crypto:hash(sha256, DataAB),
    HashBA = crypto:hash(sha256, DataBA),
    Parent = self(),
    ok = gen_tcp:relay(RelayA, RelayB),
    %% Side A sends all data and immediately half-closes write, then waits for B's full response.
    spawn_link(fun() ->
        ok = send_chunks(ClientA, DataAB),
        ok = gen_tcp:shutdown(ClientA, write),
        {N, H} = recv_all_hash(ClientA),
        gen_tcp:close(ClientA),
        Parent ! {half_a, N, H}
    end),
    %% Side B reads until EOF first, ONLY THEN sends 2 MiB back and closes.
    spawn_link(fun() ->
        {N, H} = recv_all_hash(ClientB),
        ok = send_chunks(ClientB, DataBA),
        gen_tcp:close(ClientB),
        Parent ! {half_b, N, H}
    end),
    receive {half_b, SizeAB, HashAB} -> ok after 10000 -> error(half_b_failed) end,
    receive {half_a, SizeBA, HashBA} -> ok after 10000 -> error(half_a_failed) end,
    receive {tcp_relay, RelayA, RelayB, {SizeAB, SizeBA}} -> ok
    after 10000 -> error(half_relay_timeout)
    end,
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    ok.

test_half_close_ba_then_ab() ->
    {ClientA, RelayA} = tcp_pair([{exit_on_close, false}]),
    {ClientB, RelayB} = tcp_pair([{exit_on_close, false}]),
    SizeBA = 512 * 1024,
    SizeAB = 1536 * 1024,
    DataBA = make_stream(505, SizeBA),
    DataAB = make_stream(606, SizeAB),
    HashBA = crypto:hash(sha256, DataBA),
    HashAB = crypto:hash(sha256, DataAB),
    Parent = self(),
    ok = gen_tcp:relay(RelayA, RelayB),
    spawn_link(fun() ->
        ok = send_chunks(ClientB, DataBA),
        ok = gen_tcp:shutdown(ClientB, write),
        {N, H} = recv_all_hash(ClientB),
        gen_tcp:close(ClientB),
        Parent ! {half2_b, N, H}
    end),
    spawn_link(fun() ->
        {N, H} = recv_all_hash(ClientA),
        ok = send_chunks(ClientA, DataAB),
        gen_tcp:close(ClientA),
        Parent ! {half2_a, N, H}
    end),
    receive {half2_a, SizeBA, HashBA} -> ok after 10000 -> error(half2_a_failed) end,
    receive {half2_b, SizeAB, HashAB} -> ok after 10000 -> error(half2_b_failed) end,
    receive {tcp_relay, RelayA, RelayB, {SizeAB, SizeBA}} -> ok
    after 10000 -> error(half2_relay_timeout)
    end,
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    ok.

test_slow_peer_backpressure() ->
    {ClientA, RelayA} = tcp_pair(),
    {ClientB, RelayB} = tcp_pair(),
    Size = 4 * 1024 * 1024,
    Data = make_stream(707, Size),
    Hash = crypto:hash(sha256, Data),
    Parent = self(),
    ok = gen_tcp:relay(RelayA, RelayB),
    spawn_link(fun() ->
        ok = send_chunks(ClientA, Data),
        gen_tcp:close(ClientA),
        Parent ! slow_sender_done
    end),
    spawn_link(fun() ->
        Loop = fun F(Ctx, Acc, Steps) ->
            case gen_tcp:recv(ClientB, 0, 10000) of
                {ok, Bin} ->
                    case Steps rem 8 of
                        0 -> timer:sleep(5);
                        _ -> ok
                    end,
                    F(crypto:hash_update(Ctx, Bin), Acc + byte_size(Bin), Steps + 1);
                {error, closed} ->
                    {Acc, crypto:hash_final(Ctx)}
            end
        end,
        {N, H} = Loop(crypto:hash_init(sha256), 0, 0),
        gen_tcp:close(ClientB),
        Parent ! {slow_recv_done, N, H}
    end),
    receive slow_sender_done -> ok after 15000 -> error(slow_sender_timeout) end,
    receive {slow_recv_done, Size, Hash} -> ok after 15000 -> error(slow_recv_mismatch) end,
    receive {tcp_relay, RelayA, RelayB, {Size, 0}} -> ok
    after 10000 -> error(slow_relay_timeout)
    end,
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    ok.

test_peer_drop_rst_idle() ->
    {ClientA, RelayA} = tcp_pair(),
    {ClientB, RelayB} = tcp_pair(),
    ok = gen_tcp:relay(RelayA, RelayB),
    %% Abrupt RST from peer B while peer A is completely idle
    ok = inet:setopts(ClientB, [{linger, {true, 0}}]),
    gen_tcp:close(ClientB),
    receive {tcp_relay, RelayA, RelayB, {0, 0}} -> ok
    after 5000 -> error(rst_idle_timeout)
    end,
    gen_tcp:close(ClientA),
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    ok.

test_peer_drop_rst_active() ->
    {ClientA, RelayA} = tcp_pair(),
    {ClientB, RelayB} = tcp_pair(),
    ok = gen_tcp:relay(RelayA, RelayB),
    ok = inet:setopts(ClientB, [{linger, {true, 0}}]),
    Chunk = binary:copy(<<$Z>>, 65536),
    Parent = self(),
    spawn_link(fun() ->
        %% Keep sending until peer drops
        Loop = fun F(0) -> ok;
                   F(N) ->
                       case gen_tcp:send(ClientA, Chunk) of
                           ok -> F(N - 1);
                           {error, _} -> ok
                       end
               end,
        Loop(256),
        gen_tcp:close(ClientA),
        Parent ! rst_sender_done
    end),
    timer:sleep(10),
    gen_tcp:close(ClientB),
    receive {tcp_relay, RelayA, RelayB, {AB, 0}} when is_integer(AB), AB >= 0 -> ok
    after 5000 -> error(rst_active_timeout)
    end,
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    receive rst_sender_done -> ok after 5000 -> error(rst_sender_timeout) end,
    ok.

test_local_close_cancels() ->
    {ClientA, RelayA} = tcp_pair(),
    {ClientB, RelayB} = tcp_pair(),
    ok = gen_tcp:relay(RelayA, RelayB),
    gen_tcp:close(RelayA),
    receive {tcp_relay, RelayA, RelayB, {0, 0}} -> ok
    after 5000 -> error(local_close_timeout)
    end,
    gen_tcp:close(RelayB),
    gen_tcp:close(ClientA),
    gen_tcp:close(ClientB),
    ok.

test_prebuffered_data() ->
    %% Simulate kproxy CONNECT/Upgrade: header + payload arrive together, header is
    %% read with {packet, line}, then socket switches to {packet, raw} and relays.
    {ClientA, RelayA} = tcp_pair(),
    {ClientB, RelayB} = tcp_pair(),
    ok = inet:setopts(RelayA, [{packet, line}]),
    ok = gen_tcp:send(ClientA, <<"CONNECT host:443 HTTP/1.1\r\nPAYLOAD_IN_BUFFER">>),
    {ok, <<"CONNECT host:443 HTTP/1.1\r\n">>} = gen_tcp:recv(RelayA, 0, 5000),
    ok = inet:setopts(RelayA, [{packet, raw}]),
    ok = gen_tcp:relay(RelayA, RelayB),
    ok = gen_tcp:send(ClientA, <<"_AND_MORE">>),
    gen_tcp:close(ClientA),
    Expected = <<"PAYLOAD_IN_BUFFER_AND_MORE">>,
    ExpectedLen = byte_size(Expected),
    ExpectedHash = crypto:hash(sha256, Expected),
    {ExpectedLen, ExpectedHash} = recv_all_hash(ClientB),
    gen_tcp:close(ClientB),
    receive {tcp_relay, RelayA, RelayB, {ExpectedLen, 0}} -> ok
    after 5000 -> error(prebuffered_relay_timeout)
    end,
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    ok.

test_active_mode_silenced() ->
    {ClientA, RelayA} = tcp_pair(),
    {ClientB, RelayB} = tcp_pair(),
    ok = inet:setopts(RelayA, [{active, true}]),
    ok = inet:setopts(RelayB, [{active, true}]),
    ok = gen_tcp:relay(RelayA, RelayB),
    Msg = <<"hello over active sockets">>,
    Len = byte_size(Msg),
    ok = gen_tcp:send(ClientA, Msg),
    gen_tcp:close(ClientA),
    {ok, Msg} = gen_tcp:recv(ClientB, Len, 5000),
    {error, closed} = gen_tcp:recv(ClientB, 0, 5000),
    gen_tcp:close(ClientB),
    receive {tcp_relay, RelayA, RelayB, {Len, 0}} -> ok
    after 5000 -> error(active_relay_timeout)
    end,
    gen_tcp:close(RelayA),
    gen_tcp:close(RelayB),
    receive
        {tcp, _, _} -> error(active_leaked_tcp);
        {tcp_closed, _} -> error(active_leaked_closed)
    after 50 -> ok
    end.

test_fd_leak_check() ->
    Before = fd_count(),
    lists:foreach(fun(_) ->
        {C1, S1} = tcp_pair(),
        {C2, S2} = tcp_pair(),
        ok = gen_tcp:relay(S1, S2),
        ok = gen_tcp:send(C1, <<"ping">>),
        gen_tcp:close(C1),
        {ok, <<"ping">>} = gen_tcp:recv(C2, 4, 5000),
        gen_tcp:close(C2),
        receive {tcp_relay, S1, S2, {4, 0}} -> ok after 5000 -> error(leak_relay_timeout) end,
        gen_tcp:close(S1),
        gen_tcp:close(S2)
    end, lists:seq(1, 50)),
    After = fd_count(),
    case After - Before of
        0 -> ok;
        Delta -> error({fd_leak, Before, After, Delta})
    end.

%% ---------------------------------------------------------------------------
%% Benchmark: recv/send vs gen_tcp:relay/2 (1 GiB by default)
%% ---------------------------------------------------------------------------

bench() ->
    bench(1024).

bench(MB) ->
    Total = MB * 1024 * 1024,
    io:format("Benchmark (~p MiB, 64 KB chunks, same VM):~n", [MB]),
    run_bench(copy, Total),
    run_bench(relay, Total),
    ok.

run_bench(Mode, TotalBytes) ->
    ChunkSize = 65536,
    Chunk = binary:copy(<<$A>>, ChunkSize),
    NumChunks = TotalBytes div ChunkSize,
    {ok, LSink} = gen_tcp:listen(0, [binary, {packet, 0}, {active, false}, {reuseaddr, true}]),
    {ok, SinkPort} = inet:port(LSink),
    {ok, LRelay} = gen_tcp:listen(0, [binary, {packet, 0}, {active, false}, {reuseaddr, true}]),
    {ok, RelayPort} = inet:port(LRelay),
    Parent = self(),
    spawn_link(fun() ->
        {ok, S} = gen_tcp:accept(LSink),
        Loop = fun F(Acc) ->
            case gen_tcp:recv(S, 0) of
                {ok, Bin} -> F(Acc + byte_size(Bin));
                {error, closed} -> Acc
            end
        end,
        N = Loop(0),
        gen_tcp:close(S),
        gen_tcp:close(LSink),
        Parent ! {sink_done, N}
    end),
    spawn_link(fun() ->
        {ok, In} = gen_tcp:accept(LRelay),
        {ok, Out} = gen_tcp:connect("127.0.0.1", SinkPort, [binary, {packet, 0}, {active, false}]),
        case Mode of
            copy ->
                Loop = fun F(Acc) ->
                    case gen_tcp:recv(In, 0) of
                        {ok, Bin} -> ok = gen_tcp:send(Out, Bin), F(Acc + byte_size(Bin));
                        {error, closed} -> gen_tcp:shutdown(Out, write), Acc
                    end
                end,
                N = Loop(0),
                gen_tcp:close(In),
                gen_tcp:close(Out),
                gen_tcp:close(LRelay),
                Parent ! {relay_done, N};
            relay ->
                ok = gen_tcp:relay(In, Out),
                receive {tcp_relay, In, Out, {AB, 0}} ->
                    gen_tcp:close(In),
                    gen_tcp:close(Out),
                    gen_tcp:close(LRelay),
                    Parent ! {relay_done, AB}
                end
        end
    end),
    {ok, Client} = gen_tcp:connect("127.0.0.1", RelayPort, [binary, {packet, 0}, {active, false}]),
    {T0W, _} = statistics(wall_clock),
    {T0C, _} = statistics(runtime),
    Send = fun F(0) -> ok; F(K) -> ok = gen_tcp:send(Client, Chunk), F(K - 1) end,
    Send(NumChunks),
    gen_tcp:close(Client),
    receive {sink_done, TotalBytes} -> ok end,
    receive {relay_done, TotalBytes} -> ok end,
    {T1W, _} = statistics(wall_clock),
    {T1C, _} = statistics(runtime),
    WallMs = max(1, T1W - T0W),
    CpuMs = T1C - T0C,
    MBs = (TotalBytes / (1024 * 1024)) / (WallMs / 1000.0),
    io:format("  ~-5s: wall=~p ms, cpu=~p ms, throughput=~.1f MB/s~n", [atom_to_list(Mode), WallMs, CpuMs, MBs]).
