%% Differential and lifecycle tests for the socket / prim_socket module (PR 1 of #92).
%% Covers: open, bind, listen, accept, connect, send, sendto, sendv, recv, recvfrom,
%% close, shutdown, sockname, peername, select, cancel, nowait, options, owner-death,
%% and FD leak check (1000 abandoned sockets without close/1).
-module(kylix_socket_test).
-compile(nowarn_types).
-export([main/1, compare/1, leak/0]).

main([run, File]) ->
    ok = file:write_file(File, term_to_binary(cases())),
    halt().

compare([A, B]) ->
    [Fa, Fb] = [begin {ok, X} = file:read_file(F), binary_to_term(X) end || F <- [A, B]],
    Bad = [{K, V, W} || {{K, V}, {K, W}} <- lists:zip(Fa, Fb), V =/= W],
    [io:format("  DIFFERENT ~p~n    official: ~P~n    kylix:    ~P~n", [K, V, 30, W, 30])
     || {K, V, W} <- Bad],
    io:format("socket: ~p of ~p equal~n", [length(Fa) - length(Bad), length(Fa)]),
    halt(min(1, length(Bad))).

t(F) ->
    try F() of
        V -> {ok, V}
    catch
        C:R -> {C, R}
    end.

cases() ->
    [
        {inet_stream_echo, t(fun inet_stream_echo/0)},
        {inet6_stream_echo, t(fun inet6_stream_echo/0)},
        {local_stream_echo, t(fun local_stream_echo/0)},
        {local_abstract_stream, t(fun local_abstract_stream/0)},
        {inet_dgram_sendto_recvfrom, t(fun inet_dgram_sendto_recvfrom/0)},
        {inet6_dgram_sendto_recvfrom, t(fun inet6_dgram_sendto_recvfrom/0)},
        {local_dgram_sendto_recvfrom, t(fun local_dgram_sendto_recvfrom/0)},
        {sendv_and_exact_recv, t(fun sendv_and_exact_recv/0)},
        {select_nowait_accept_recv, t(fun select_nowait_accept_recv/0)},
        {cancel_accept_and_recv, t(fun cancel_accept_and_recv/0)},
        {close_aborts_select, t(fun close_aborts_select/0)},
        {shutdown_write_eof, t(fun shutdown_write_eof/0)},
        {options_basic, t(fun options_basic/0)},
        {owner_death_closes, t(fun owner_death_closes/0)},
        {errors_invalid_and_closed, t(fun errors_invalid_and_closed/0)},
        {raw_without_root_eperm, t(fun raw_without_root_eperm/0)}
    ].

inet_stream_echo() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:setopt(L, {socket, reuseaddr}, true),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    {ok, #{family := inet, addr := {127, 0, 0, 1}, port := Port}} = socket:sockname(L),
    ok = socket:listen(L),
    Self = self(),
    spawn_link(fun() ->
        {ok, C} = socket:open(inet, stream, tcp),
        ok = socket:connect(C, #{family => inet, addr => loopback, port => Port}),
        {ok, #{family := inet, addr := {127, 0, 0, 1}, port := Port}} = socket:peername(C),
        ok = socket:send(C, <<"hello inet">>),
        {ok, <<"HELLO INET">>} = socket:recv(C, 10),
        ok = socket:close(C),
        Self ! client_done
    end),
    {ok, A} = socket:accept(L),
    {ok, <<"hello inet">>} = socket:recv(A, 10),
    ok = socket:send(A, <<"HELLO INET">>),
    {error, closed} = socket:recv(A),
    ok = socket:close(A),
    ok = socket:close(L),
    receive client_done -> ok after 5000 -> timeout end.

inet6_stream_echo() ->
    {ok, L} = socket:open(inet6, stream, tcp),
    ok = socket:setopt(L, {socket, reuseaddr}, true),
    ok = socket:setopt(L, {ipv6, v6only}, true),
    ok = socket:bind(L, #{family => inet6, addr => loopback, port => 0}),
    {ok, #{family := inet6, addr := {0, 0, 0, 0, 0, 0, 0, 1}, port := Port}} = socket:sockname(L),
    ok = socket:listen(L),
    Self = self(),
    spawn_link(fun() ->
        {ok, C} = socket:open(inet6, stream, tcp),
        ok = socket:connect(C, #{family => inet6, addr => loopback, port => Port}),
        {ok, #{family := inet6, port := Port}} = socket:peername(C),
        ok = socket:send(C, <<"hello v6">>),
        {ok, <<"OK6">>} = socket:recv(C, 3),
        ok = socket:close(C),
        Self ! done6
    end),
    {ok, A} = socket:accept(L),
    {ok, <<"hello v6">>} = socket:recv(A, 8),
    ok = socket:send(A, <<"OK6">>),
    ok = socket:close(A),
    ok = socket:close(L),
    receive done6 -> ok after 5000 -> timeout end.

local_stream_echo() ->
    Path = list_to_binary("/tmp/kylix_sock_" ++ integer_to_list(erlang:unique_integer([positive]))),
    _ = file:delete(Path),
    try
        {ok, L} = socket:open(local, stream, default),
        ok = socket:bind(L, #{family => local, path => Path}),
        {ok, #{family := local, path := Path}} = socket:sockname(L),
        ok = socket:listen(L),
        Self = self(),
        spawn_link(fun() ->
            {ok, C} = socket:open(local, stream, default),
            ok = socket:connect(C, #{family => local, path => Path}),
            {ok, #{family := local, path := Path}} = socket:peername(C),
            ok = socket:send(C, <<"unix!">>),
            {ok, <<"UNIX!">>} = socket:recv(C, 5),
            ok = socket:close(C),
            Self ! done_local
        end),
        {ok, A} = socket:accept(L),
        {ok, <<"unix!">>} = socket:recv(A, 5),
        ok = socket:send(A, <<"UNIX!">>),
        ok = socket:close(A),
        ok = socket:close(L),
        receive done_local -> ok after 5000 -> timeout end
    after
        _ = file:delete(Path)
    end.

local_abstract_stream() ->
    Path = <<0, "kylix_abs_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    {ok, L} = socket:open(local, stream, default),
    ok = socket:bind(L, #{family => local, path => Path}),
    {ok, #{family := local, path := Path}} = socket:sockname(L),
    ok = socket:listen(L),
    Self = self(),
    spawn_link(fun() ->
        {ok, C} = socket:open(local, stream, default),
        ok = socket:connect(C, #{family => local, path => Path}),
        ok = socket:send(C, <<"abs">>),
        ok = socket:close(C),
        Self ! done_abs
    end),
    {ok, A} = socket:accept(L),
    {ok, <<"abs">>} = socket:recv(A, 3),
    ok = socket:close(A),
    ok = socket:close(L),
    receive done_abs -> ok after 5000 -> timeout end.

inet_dgram_sendto_recvfrom() ->
    {ok, S1} = socket:open(inet, dgram, udp),
    {ok, S2} = socket:open(inet, dgram, udp),
    ok = socket:bind(S1, #{family => inet, addr => loopback, port => 0}),
    ok = socket:bind(S2, #{family => inet, addr => loopback, port => 0}),
    {ok, A1} = socket:sockname(S1),
    {ok, A2} = socket:sockname(S2),
    ok = socket:sendto(S1, <<"ping">>, A2),
    {ok, {From, <<"ping">>}} = socket:recvfrom(S2),
    true = (maps:get(port, From) =:= maps:get(port, A1)),
    ok = socket:sendto(S2, <<"pong">>, From),
    {ok, {_, <<"pong">>}} = socket:recvfrom(S1),
    ok = socket:close(S1),
    ok = socket:close(S2),
    ok.

inet6_dgram_sendto_recvfrom() ->
    {ok, S1} = socket:open(inet6, dgram, udp),
    {ok, S2} = socket:open(inet6, dgram, udp),
    ok = socket:bind(S1, #{family => inet6, addr => loopback, port => 0}),
    ok = socket:bind(S2, #{family => inet6, addr => loopback, port => 0}),
    {ok, A1} = socket:sockname(S1),
    {ok, A2} = socket:sockname(S2),
    ok = socket:sendto(S1, <<"v6dgram">>, A2),
    {ok, {From, <<"v6dgram">>}} = socket:recvfrom(S2),
    true = (maps:get(port, From) =:= maps:get(port, A1)),
    ok = socket:close(S1),
    ok = socket:close(S2),
    ok.

local_dgram_sendto_recvfrom() ->
    P1 = list_to_binary("/tmp/kylix_dg1_" ++ integer_to_list(erlang:unique_integer([positive]))),
    P2 = list_to_binary("/tmp/kylix_dg2_" ++ integer_to_list(erlang:unique_integer([positive]))),
    _ = file:delete(P1),
    _ = file:delete(P2),
    try
        {ok, S1} = socket:open(local, dgram, default),
        {ok, S2} = socket:open(local, dgram, default),
        ok = socket:bind(S1, #{family => local, path => P1}),
        ok = socket:bind(S2, #{family => local, path => P2}),
        ok = socket:sendto(S1, <<"dgram-unix">>, #{family => local, path => P2}),
        {ok, {#{family := local, path := P1}, <<"dgram-unix">>}} = socket:recvfrom(S2),
        ok = socket:close(S1),
        ok = socket:close(S2),
        ok
    after
        _ = file:delete(P1),
        _ = file:delete(P2)
    end.

sendv_and_exact_recv() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    {ok, #{port := Port}} = socket:sockname(L),
    ok = socket:listen(L),
    Self = self(),
    spawn_link(fun() ->
        {ok, C} = socket:open(inet, stream, tcp),
        ok = socket:connect(C, #{family => inet, addr => loopback, port => Port}),
        ok = socket:sendv(C, [<<"part1-">>, <<"part2-">>, <<"part3">>]),
        ok = socket:close(C),
        Self ! sendv_done
    end),
    {ok, A} = socket:accept(L),
    {ok, <<"part1-part2-part3">>} = socket:recv(A, 17),
    ok = socket:close(A),
    ok = socket:close(L),
    receive sendv_done -> ok after 5000 -> timeout end.

select_nowait_accept_recv() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    {ok, #{port := Port}} = socket:sockname(L),
    ok = socket:listen(L),
    {select, {select_info, accept, AccRef}} = socket:accept(L, nowait),
    {ok, C} = socket:open(inet, stream, tcp),
    ok = socket:connect(C, #{family => inet, addr => loopback, port => Port}),
    receive
        {'$socket', L, select, AccRef} -> ok
    after 2000 ->
        error(accept_select_timeout)
    end,
    {ok, A} = socket:accept(L, nowait),
    {select, {select_info, recv, RecvRef}} = socket:recv(A, 0, [], nowait),
    ok = socket:send(C, <<"async-data">>),
    receive
        {'$socket', A, select, RecvRef} -> ok
    after 2000 ->
        error(recv_select_timeout)
    end,
    {ok, <<"async-data">>} = socket:recv(A, 0, [], nowait),
    {error, timeout} = socket:recv(A, 0, [], 0),
    ok = socket:close(C),
    ok = socket:close(A),
    ok = socket:close(L),
    ok.

cancel_accept_and_recv() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    ok = socket:listen(L),
    {select, SI} = socket:accept(L, nowait),
    ok = socket:cancel(L, SI),
    {error, {invalid, SI}} = socket:cancel(L, SI),
    ok = socket:close(L),
    ok.

close_aborts_select() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    ok = socket:listen(L),
    {select, {select_info, accept, Ref}} = socket:accept(L, nowait),
    ok = socket:close(L),
    receive
        {'$socket', L, abort, {Ref, closed}} -> ok
    after 2000 ->
        error(abort_missing)
    end.

shutdown_write_eof() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    {ok, #{port := Port}} = socket:sockname(L),
    ok = socket:listen(L),
    {ok, C} = socket:open(inet, stream, tcp),
    ok = socket:connect(C, #{family => inet, addr => loopback, port => Port}),
    {ok, A} = socket:accept(L),
    ok = socket:send(C, <<"bye">>),
    ok = socket:shutdown(C, write),
    {ok, <<"bye">>} = socket:recv(A, 3),
    {error, closed} = socket:recv(A),
    ok = socket:close(C),
    ok = socket:close(A),
    ok = socket:close(L),
    ok.

options_basic() ->
    {ok, S} = socket:open(inet, stream, tcp),
    ok = socket:setopt(S, {socket, reuseaddr}, true),
    {ok, true} = socket:getopt(S, {socket, reuseaddr}),
    ok = socket:setopt(S, {tcp, nodelay}, true),
    {ok, true} = socket:getopt(S, {tcp, nodelay}),
    {ok, stream} = socket:getopt(S, {socket, type}),
    {ok, inet} = socket:getopt(S, {socket, domain}),
    {ok, tcp} = socket:getopt(S, {socket, protocol}),
    ok = socket:setopt(S, {otp, rcvbuf}, 16384),
    {ok, 16384} = socket:getopt(S, {otp, rcvbuf}),
    ok = socket:close(S),
    ok.

owner_death_closes() ->
    Self = self(),
    Pid = spawn(fun() ->
        {ok, L} = socket:open(inet, stream, tcp),
        ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
        {ok, #{port := Port}} = socket:sockname(L),
        ok = socket:listen(L),
        Self ! {sock, L, Port},
        receive die -> ok end
    end),
    {L, Port} = receive {sock, S, P} -> {S, P} end,
    MRef = monitor(process, Pid),
    Pid ! die,
    receive {'DOWN', MRef, process, Pid, _} -> ok end,
    {error, closed} = socket:sockname(L),
    {ok, C} = socket:open(inet, stream, tcp),
    {error, econnrefused} = socket:connect(C, #{family => inet, addr => loopback, port => Port}),
    ok = socket:close(C),
    ok.

errors_invalid_and_closed() ->
    R1 = socket:open(bogus_domain, stream, default),
    R2 = socket:open(inet, bogus_type, default),
    {ok, S} = socket:open(inet, stream, tcp),
    ok = socket:close(S),
    R3 = socket:close(S),
    R4 = socket:sockname(S),
    R5 = socket:send(S, <<"x">>),
    R6 = socket:recv(S),
    {R1, R2, R3, R4, R5, R6}.

raw_without_root_eperm() ->
    %% Without CAP_NET_RAW / root, opening a raw socket must fail with eperm
    case socket:open(inet, raw, icmp) of
        {error, eperm} -> eperm;
        {ok, S} -> ok = socket:close(S), ok_as_root;
        Other -> Other
    end.

%% Requirement 3: 1000 opened and abandoned sockets must not leak file descriptors.
leak() ->
    open_abandon(50),
    erlang:garbage_collect(),
    Fd0 = count_fds(),
    open_abandon(1000),
    erlang:garbage_collect(),
    Fd1 = count_fds(),
    Delta = Fd1 - Fd0,
    io:format("socket leak check: FDs before=~p, after=~p, delta=~p~n", [Fd0, Fd1, Delta]),
    true = (Delta < 20),
    halt(0).

open_abandon(0) -> ok;
open_abandon(N) ->
    {ok, S} = socket:open(inet, dgram, udp),
    ok = socket:bind(S, #{family => inet, addr => loopback, port => 0}),
    %% Intentionally do NOT call socket:close(S)
    open_abandon(N - 1).

count_fds() ->
    {ok, L} = file:list_dir("/proc/self/fd"),
    length(L).
