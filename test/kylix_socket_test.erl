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

%% Each one in its own process, with nothing else among its messages.
t(F) ->
    {_, M} = spawn_monitor(fun() -> exit(try {ok, F()} catch C:R -> {C, R} end) end),
    receive {'DOWN', M, _, _, V} -> V after 15000 -> hung end.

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
        {raw_without_root_eperm, t(fun raw_without_root_eperm/0)},
        {many_acceptors, t(fun many_acceptors/0)},
        {many_readers, t(fun many_readers/0)},
        {many_writers, t(fun many_writers/0)},
        {reader_dies, t(fun reader_dies/0)},
        {told_and_dead, t(fun told_and_dead/0)},
        {twice_the_same, t(fun twice_the_same/0)},
        {cancel_after_told, t(fun cancel_after_told/0)},
        {cancel_gives_the_turn, t(fun cancel_gives_the_turn/0)},
        {close_with_readers, t(fun close_with_readers/0)},
        {only_the_owner_gives, t(fun only_the_owner_gives/0)},
        {timeouts, t(fun timeouts/0)},
        {full_buffers, t(fun full_buffers/0)},
        {connect_errors, t(fun connect_errors/0)},
        {options_extended_and_native, t(fun options_extended_and_native/0)},
        {info_and_supports, t(fun info_and_supports/0)},
        {netlink_getlink_unprivileged, t(fun netlink_getlink_unprivileged/0)},
        {sendmsg_recvmsg_cmsgs_udp, t(fun sendmsg_recvmsg_cmsgs_udp/0)},
        {sendmsg_recvmsg_cmsgs_ipv6, t(fun sendmsg_recvmsg_cmsgs_ipv6/0)},
        {sendmsg_recvmsg_stream, t(fun sendmsg_recvmsg_stream/0)},
        {many_recvmsg_readers, t(fun many_recvmsg_readers/0)},
        {scm_rights_fd_passing, t(fun scm_rights_fd_passing/0)},
        {gen_tcp_socket_backend, t(fun gen_tcp_socket_backend/0)},
        {gen_udp_socket_backend, t(fun gen_udp_socket_backend/0)}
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
    %% The protocol is a number (ICMP): its name needs /etc/protocols, that small containers do not have.
    case socket:open(inet, raw, 1) of
        {error, eperm} -> eperm;
        {ok, S} -> ok = socket:close(S), ok_as_root;
        Other -> Other
    end.

%% --- Several processes at the same socket ---

listener() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    ok = socket:listen(L),
    {ok, Addr} = socket:sockname(L),
    {L, Addr}.

client(Addr) ->
    {ok, C} = socket:open(inet, stream, tcp),
    ok = socket:connect(C, Addr),
    C.

pair() ->
    {L, Addr} = listener(),
    C = client(Addr),
    {ok, S} = socket:accept(L),
    {C, S}.

%% Calls F in N processes, 50 ms after each other. The answers are in the order they arrive.
each(N, F) ->
    Me = self(),
    [begin spawn(fun() -> Me ! {each, I, F()}, timer:sleep(3000) end), timer:sleep(50) end || I <- lists:seq(1, N)].

answers(N) -> [receive {each, I, X} -> {I, X} after 2000 -> lost end || _ <- lists:seq(1, N)].

messages() -> [case M of {'$socket', _, What, {_, Why}} -> {What, Why}; {'$socket', _, What, _} -> What; _ -> M end
               || M <- element(2, process_info(self(), messages))].

many_acceptors() ->
    {L, Addr} = listener(),
    each(5, fun() -> {ok, S} = socket:accept(L), socket:send(S, <<"hi">>) end),
    Cs = [client(Addr) || _ <- lists:seq(1, 5)],
    {[socket:recv(C, 2, 2000) || C <- Cs], [A || {_, A} <- answers(5)]}.

many_readers() ->
    {C, S} = pair(),
    each(3, fun() -> socket:recv(S, 4) end),
    %% The second and the third do not take what the first one waits for.
    [begin ok = socket:send(C, B), timer:sleep(30) end || B <- [<<"aa">>, <<"aab">>, <<"bbbcc">>, <<"cc">>]],
    answers(3).

many_writers() ->
    {C, S} = pair(),
    Size = 3000000,
    each(3, fun() -> socket:send(C, binary:copy(<<"x">>, Size)) end),
    {ok, All} = socket:recv(S, 3 * Size, 5000),
    {byte_size(All), lists:sort(answers(3))}.

reader_dies() ->
    {C, S} = pair(),
    P = spawn(fun() -> socket:recv(S, 1) end),
    timer:sleep(50),
    each(1, fun() -> socket:recv(S, 1, 2000) end),
    exit(P, kill),
    timer:sleep(50),
    ok = socket:send(C, <<"q">>),
    answers(1).

told_and_dead() ->
    {C, S} = pair(),
    Me = self(),
    %% It is told of the data and ends without reading.
    spawn(fun() -> {select, _} = socket:recv(S, 0, [], nowait), Me ! ready, receive {'$socket', _, select, _} -> ok end end),
    receive ready -> ok end,
    each(1, fun() -> socket:recv(S, 1, 2000) end),
    ok = socket:send(C, <<"q">>),
    answers(1).

twice_the_same() ->
    {C, S} = pair(),
    {select, A} = socket:recv(S, 0, [], nowait),
    {select, _} = socket:recv(S, 0, [], nowait),
    ok = socket:send(C, <<"z">>),
    timer:sleep(100),
    {messages(), element(1, socket:cancel(S, A))}.

cancel_after_told() ->
    {C, S} = pair(),
    {select, A} = socket:recv(S, 0, [], nowait),
    ok = socket:send(C, <<"z">>),
    timer:sleep(100),
    Before = messages(),
    {Before, socket:cancel(S, A), messages(), socket:recv(S, 0, [], nowait), messages()}.

cancel_gives_the_turn() ->
    {C, S} = pair(),
    {select, A} = socket:recv(S, 0, [], nowait),
    each(1, fun() -> socket:recv(S, 1, 2000) end),
    ok = socket:cancel(S, A),
    ok = socket:send(C, <<"q">>),
    answers(1).

close_with_readers() ->
    {_, S} = pair(),
    each(3, fun() -> socket:recv(S, 1) end),
    {socket:close(S), lists:sort(answers(3))}.

only_the_owner_gives() ->
    {C, _} = pair(),
    Give = fun() -> socket:setopt(C, {otp, controlling_process}, self()) end,
    each(1, Give),
    Dead = spawn(fun() -> ok end),
    timer:sleep(20),
    {answers(1), Give(), socket:setopt(C, {otp, controlling_process}, Dead), socket:setopt(C, {otp, controlling_process}, x)}.

timeouts() ->
    {C, S} = pair(),
    {L, _} = listener(),
    None = {socket:recv(S, 1, 50), socket:recv(S, 1, 0), socket:accept(L, 50), socket:accept(L, 0)},
    ok = socket:send(C, <<"abc">>),
    timer:sleep(50),
    Some = {socket:recv(S, 10, 50), socket:recv(S, 10, 0)},
    ok = socket:send(C, <<"def">>),
    timer:sleep(50),
    {None, Some, socket:recv(S, 3, [peek]), socket:recv(S, 10, 0), socket:recv(S, 10, 0), element(1, socket:sockname(C))}.

full_buffers() ->
    {C, S} = pair(),
    {error, {timeout, Rest}} = socket:send(C, binary:copy(<<"x">>, 30000000), 0),
    Size = 30000000 - byte_size(Rest),
    {ok, Got} = socket:recv(S, Size, 2000),
    Many = [<<I:32>> || I <- lists:seq(1, 5000)],
    ok = socket:sendv(C, Many),
    {byte_size(Got) =:= Size, socket:recv(S, 20000, 2000) =:= {ok, iolist_to_binary(Many)}}.

connect_errors() ->
    {L, Addr} = listener(),
    ok = socket:close(L),
    {ok, C} = socket:open(inet, stream, tcp),
    Path = "/tmp/kylix_full_" ++ os:getpid(),
    {ok, U} = socket:open(local, stream),
    ok = socket:bind(U, #{family => local, path => Path}),
    ok = socket:listen(U, 0),
    %% The queue of a local socket is full: an error, not a wait.
    Local = [begin {ok, X} = socket:open(local, stream), {X, socket:connect(X, #{family => local, path => Path}, 200)} end || _ <- [1, 2, 3]],
    ok = file:delete(Path),
    {ok, N} = socket:open(inet, stream, tcp),
    {socket:connect(C, Addr), [R || {_, R} <- Local], socket:peername(N), socket:recv(N, 1, 100), socket:send(N, <<"a">>),
     socket:bind(N, #{family => inet, addr => {1, 2, 3, 400}, port => 0}), socket:bind(N, #{family => local, path => "/tmp/not_of_this_family"}), element(1, socket:sockname(U))}.

options_extended_and_native() ->
    {ok, S} = socket:open(inet, stream, tcp),
    ok = socket:setopt(S, {socket, linger}, #{onoff => true, linger => 5}),
    {ok, #{onoff := true, linger := 5}} = socket:getopt(S, {socket, linger}),
    ok = socket:setopt(S, {socket, linger}, #{onoff => false, linger => 0}),
    {ok, #{onoff := false}} = socket:getopt(S, {socket, linger}),
    ok = socket:setopt(S, {ip, ttl}, 45),
    {ok, 45} = socket:getopt(S, {ip, ttl}),
    ok = socket:setopt(S, {tcp, keepidle}, 30),
    {ok, 30} = socket:getopt(S, {tcp, keepidle}),
    ok = socket:setopt(S, {otp, meta}, #{tag => kylix}),
    {ok, #{tag := kylix}} = socket:getopt(S, {otp, meta}),
    {ok, Fd} = socket:getopt(S, {otp, fd}),
    true = is_integer(Fd) andalso Fd >= 0,
    ok = socket:setopt_native(S, {socket, 9}, true),
    {ok, true} = socket:getopt_native(S, {socket, 9}, boolean),
    ok = socket:setopt_native(S, {socket, 9}, 0),
    {ok, 0} = socket:getopt_native(S, {socket, 9}, integer),
    {ok, <<0:32/native>>} = socket:getopt_native(S, {socket, 9}, 4),
    ok = socket:close(S),
    ok.

info_and_supports() ->
    true = socket:is_supported(ipv6),
    true = socket:is_supported(local),
    true = socket:is_supported(options, socket, reuseaddr),
    true = socket:is_supported(options, ip, pktinfo),
    true = socket:is_supported(options, ipv6, v6only),
    true = socket:is_supported(options, tcp, nodelay),
    #{counters := #{num_cnt_bits := 64}} = socket:info(),
    {ok, S} = socket:open(inet, stream, tcp),
    #{domain := inet, type := stream, owner := Self} = socket:info(S),
    true = (Self =:= self()),
    ok = socket:close(S),
    ok.

netlink_getlink_unprivileged() ->
    {error, {invalid, {domain, netlink}}} = socket:open(netlink, raw, 0),
    {ok, NL} = socket:open(16, raw, 0),
    ok = socket:bind(NL, #{family => 16, addr => <<0:16, 0:32, 0:32>>}),
    {ok, #{family := 16, addr := BindAddr}} = socket:sockname(NL),
    10 = byte_size(BindAddr),
    Req = <<32:32/little, 18:16/little, 16#0301:16/little, 1:32/little, 0:32/little, 0:128>>,
    ok = socket:sendto(NL, Req, #{family => 16, addr => <<0:16, 0:32, 0:32>>}),
    {ok, {#{family := 16}, Resp}} = socket:recvfrom(NL),
    <<NlLen:32/little, NlType:16/little, _/binary>> = Resp,
    true = (NlLen >= 32) andalso (NlType =:= 16),
    ok = socket:close(NL),
    ok.

sendmsg_recvmsg_cmsgs_udp() ->
    {ok, S1} = socket:open(inet, dgram, udp),
    {ok, S2} = socket:open(inet, dgram, udp),
    ok = socket:setopt(S2, {ip, pktinfo}, true),
    ok = socket:setopt(S2, {ip, recvttl}, true),
    ok = socket:bind(S2, #{family => inet, addr => loopback, port => 0}),
    {ok, A2} = socket:sockname(S2),
    ok = socket:sendmsg(S1, #{
        addr => A2,
        iov => [<<"ctrl-">>, <<"udp">>],
        ctrl => [#{level => ip, type => ttl, value => 42}]
    }),
    {ok, #{
        flags := [],
        iov := [<<"ctrl-udp">>],
        addr := #{family := inet, addr := {127, 0, 0, 1}},
        ctrl := Cmsgs
    }} = socket:recvmsg(S2),
    [#{value := #{addr := {127, 0, 0, 1}, spec_dst := {127, 0, 0, 1}}}] =
        [C || #{level := ip, type := pktinfo} = C <- Cmsgs],
    [#{value := 42, data := <<42:32/native>>}] =
        [C || #{level := ip, type := ttl} = C <- Cmsgs],
    ok = socket:close(S1),
    ok = socket:close(S2),
    ok.

sendmsg_recvmsg_cmsgs_ipv6() ->
    {ok, S1} = socket:open(inet6, dgram, udp),
    {ok, S2} = socket:open(inet6, dgram, udp),
    ok = socket:setopt(S2, {ipv6, recvpktinfo}, true),
    ok = socket:setopt(S2, {ipv6, recvhoplimit}, true),
    ok = socket:bind(S2, #{family => inet6, addr => loopback, port => 0}),
    {ok, A2} = socket:sockname(S2),
    ok = socket:sendmsg(S1, #{
        addr => A2,
        iov => [<<"v6-ctrl">>],
        ctrl => [#{level => ipv6, type => hoplimit, value => 21}]
    }),
    {ok, #{
        flags := [],
        iov := [<<"v6-ctrl">>],
        addr := #{family := inet6, addr := {0, 0, 0, 0, 0, 0, 0, 1}},
        ctrl := Cmsgs
    }} = socket:recvmsg(S2),
    [#{value := #{addr := {0, 0, 0, 0, 0, 0, 0, 1}}}] =
        [C || #{level := ipv6, type := pktinfo} = C <- Cmsgs],
    [#{value := 21}] =
        [C || #{level := ipv6, type := hoplimit} = C <- Cmsgs],
    ok = socket:close(S1),
    ok = socket:close(S2),
    ok.

sendmsg_recvmsg_stream() ->
    {ok, L} = socket:open(inet, stream, tcp),
    ok = socket:bind(L, #{family => inet, addr => loopback, port => 0}),
    {ok, #{port := Port}} = socket:sockname(L),
    ok = socket:listen(L),
    {ok, C} = socket:open(inet, stream, tcp),
    ok = socket:connect(C, #{family => inet, addr => loopback, port => Port}),
    {ok, A} = socket:accept(L),
    ok = socket:sendmsg(C, #{iov => [<<"s1-">>, <<"s2">>]}),
    {ok, M} = socket:recvmsg(A),
    false = maps:is_key(addr, M),
    #{flags := [], iov := [<<"s1-s2">>], ctrl := []} = M,
    ok = socket:close(C),
    ok = socket:close(A),
    ok = socket:close(L),
    ok.

many_recvmsg_readers() ->
    {ok, S1} = socket:open(inet, dgram, udp),
    {ok, S2} = socket:open(inet, dgram, udp),
    ok = socket:bind(S2, #{family => inet, addr => loopback, port => 0}),
    {ok, A2} = socket:sockname(S2),
    Self = self(),
    R1 = spawn_link(fun() ->
        {ok, #{iov := [Data]}} = socket:recvmsg(S2),
        Self ! {r1, Data}
    end),
    timer:sleep(30),
    R2 = spawn_link(fun() ->
        {ok, #{iov := [Data]}} = socket:recvmsg(S2),
        Self ! {r2, Data}
    end),
    timer:sleep(30),
    ok = socket:sendmsg(S1, #{addr => A2, iov => [<<"first">>]}),
    ok = socket:sendmsg(S1, #{addr => A2, iov => [<<"second">>]}),
    Res1 = receive {r1, D1} -> D1 after 2000 -> timeout1 end,
    Res2 = receive {r2, D2} -> D2 after 2000 -> timeout2 end,
    true = is_pid(R1) andalso is_pid(R2),
    ok = socket:close(S1),
    ok = socket:close(S2),
    {Res1, Res2}.

scm_rights_fd_passing() ->
    erlang:garbage_collect(),
    Fd0 = count_fds(),
    Path = <<0, "kylix_rights_", (integer_to_binary(erlang:unique_integer([positive])))/binary>>,
    {ok, S1} = socket:open(local, dgram, default),
    {ok, S2} = socket:open(local, dgram, default),
    ok = socket:bind(S2, #{family => local, path => Path}),
    {ok, Peer} = socket:open(inet, dgram, udp),
    ok = socket:bind(Peer, #{family => inet, addr => loopback, port => 0}),
    {ok, PeerAddr} = socket:sockname(Peer),
    {ok, Target} = socket:open(inet, dgram, udp),
    ok = socket:bind(Target, #{family => inet, addr => loopback, port => 0}),
    {ok, TargetAddr} = socket:sockname(Target),
    {ok, Fd} = socket:getopt(Target, {otp, fd}),
    ok = socket:sendmsg(S1, #{
        addr => #{family => local, path => Path},
        iov => [<<"pass">>],
        ctrl => [#{level => socket, type => rights, data => <<Fd:32/native>>}]
    }),
    {ok, #{iov := [<<"pass">>], ctrl := [#{level := socket, type := rights, data := <<GotFd:32/native>>}]}} =
        socket:recvmsg(S2),
    {ok, Copy} = socket:open(GotFd),
    {ok, CopyFd} = socket:getopt(Copy, {otp, fd}),
    true = CopyFd =/= GotFd,
    ok = socket:close(Copy),
    {ok, Adopted} = socket:open(GotFd, #{dup => false}),
    {ok, GotFd} = socket:getopt(Adopted, {otp, fd}),
    ok = socket:sendto(Peer, <<"via-fd">>, TargetAddr),
    {ok, {PeerAddr, <<"via-fd">>}} = socket:recvfrom(Adopted),
    ok = socket:close(Adopted),
    ok = socket:close(Target),
    ok = socket:close(Peer),
    ok = socket:close(S1),
    ok = socket:close(S2),
    erlang:garbage_collect(),
    Fd1 = count_fds(),
    % Closed as a socket, the adopted descriptor is still open: it is of who opened it.
    1 = Fd1 - Fd0,
    {ok, Last} = socket:open(GotFd),
    {ok, _} = socket:sockname(Last),
    ok = socket:close(Last).

gen_tcp_socket_backend() ->
    {ok, L} = gen_tcp:listen(0, [{inet_backend, socket}, binary, {active, false}, {reuseaddr, true}]),
    {ok, Port} = inet:port(L),
    {ok, C} = gen_tcp:connect({127, 0, 0, 1}, Port, [{inet_backend, socket}, binary, {active, false}]),
    {ok, A} = gen_tcp:accept(L),
    {ok, {{127, 0, 0, 1}, Port}} = inet:peername(C),
    ok = gen_tcp:send(C, <<"gtcp-passive">>),
    {ok, <<"gtcp-passive">>} = gen_tcp:recv(A, 12),
    ok = gen_tcp:close(C),
    {error, closed} = gen_tcp:recv(A, 0),
    ok = gen_tcp:close(A),
    ok = gen_tcp:close(L),
    {ok, L2} = gen_tcp:listen(0, [{inet_backend, socket}, binary, {active, true}, {reuseaddr, true}]),
    {ok, P2} = inet:port(L2),
    {ok, C2} = gen_tcp:connect({127, 0, 0, 1}, P2, [{inet_backend, socket}, binary, {active, true}]),
    {ok, A2} = gen_tcp:accept(L2),
    ok = gen_tcp:send(C2, <<"gtcp-active">>),
    receive {tcp, A2, <<"gtcp-active">>} -> ok after 2000 -> error(tcp_active_timeout) end,
    ok = gen_tcp:close(C2),
    receive {tcp_closed, A2} -> ok after 2000 -> error(tcp_closed_timeout) end,
    ok = gen_tcp:close(A2),
    ok = gen_tcp:close(L2),
    ok.

gen_udp_socket_backend() ->
    {ok, U1} = gen_udp:open(0, [{inet_backend, socket}, binary, {active, false}]),
    {ok, U2} = gen_udp:open(0, [{inet_backend, socket}, binary, {active, false}]),
    {ok, P1} = inet:port(U1),
    {ok, P2} = inet:port(U2),
    ok = gen_udp:send(U1, {127, 0, 0, 1}, P2, <<"gudp-passive">>),
    {ok, {{127, 0, 0, 1}, P1, <<"gudp-passive">>}} = gen_udp:recv(U2, 0),
    ok = inet:setopts(U2, [{active, once}]),
    ok = gen_udp:send(U1, {127, 0, 0, 1}, P2, <<"gudp-active">>),
    receive
        {udp, U2, {127, 0, 0, 1}, P1, <<"gudp-active">>} -> ok
    after 2000 ->
        error(udp_active_timeout)
    end,
    ok = gen_udp:close(U1),
    ok = gen_udp:close(U2),
    ok.

%% 1000 opened and abandoned sockets must not leak file descriptors.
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
