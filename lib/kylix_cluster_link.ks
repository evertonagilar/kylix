%% How the members of a group talk (#254): TLS 1.3 where both sides show a certificate of the group.
%%
%% The authority of the certificates is made of the secret and of the name of the group, in each member. So there is no certificate to
%% take care of, and who has another secret, or the same one in another namespace or application, does not get in: the handshake
%% fails, before anything is read. Each member makes its own certificate when it starts, and nothing is written to a disk.
%%
%% A connection goes one way: what a member says to another one goes by the connection that it opened, in order, or is lost. The
%% consensus says it again. What is large, a copy of the state, has a connection of its own, and the others do not wait for it.
-module(kylix_cluster_link).
-export([identity/2, listen/3, port/1, close/1, dial/3, say/2, copy/4, ask/4]).
-export_type([identity/0, address/0, listener/0]).

-type identity() :: #{cas := [public_key:der_encoded()], cert := public_key:der_encoded(), key := public_key:der_encoded()}.
%% host:port
-type address() :: binary().
-type listener() :: #{socket := gen_tcp:socket(), pid := pid()}.
-type socket() :: ssl:sslsocket().
-type line() :: #{address := address(), identity := identity(), socket := none | socket(), again := integer(), wait := pos_integer()}.
%% The first frame of a connection. A copy is one frame that says how much comes, and then the bytes.
-type opening() :: main | {ask, question()} | {copy, Size :: non_neg_integer(), Sha256 :: binary()}.
-type question() :: tuple().

-define(CONNECT_MS, 3000).
-define(SEND_MS, 5000).
-define(FRAME, 16777216).
-define(PIECE, 262144).
%% Who connects and does not show a certificate
-define(MAX_NEW, 64).
-define(MAX_COPY, 1073741824).

%% The first secret is the one of this member; the certificates of the others may be of any of them, while the secret changes.
-spec identity(Secrets :: [binary(), ...], Group :: binary()) -> identity().
identity([_ | _] = Secrets, Group) ->
    [Mine | _] = Authorities = [kylix_cert:authority(Group, Secret) || Secret <- Secrets],
    #{cert := Cert, key := Key} = kylix_cert:peer(["member"], Mine),
    #{cas => [Ca || #{cert := Ca} <- Authorities], cert => Cert, key => public_key:der_encode('ECPrivateKey', Key)}.

-spec options(identity()) -> [ssl:tls_option()].
options(#{cas := Cas, cert := Cert, key := Key}) ->
    [{versions, ['tlsv1.3']}, {verify, verify_peer}, {cacerts, Cas}, {cert, Cert}, {key, {'ECPrivateKey', Key}}, {log_level, none}].

%% ------------------------------------------------------------------
%% Who gets the connections
%% ------------------------------------------------------------------

%% Owner is a gen_server. It answers identity, that may change, and {asked, Question}; and gets {said, Frame}, with who said it inside.
-spec listen(Address :: binary() | any, inet:port_number(), Owner :: pid()) -> {ok, listener()} | {error, inet:posix()}.
listen(Address, Port, Owner) ->
    Where = case Address of
        any -> [];
        _ -> {ok, Ip} = inet:parse_address(binary_to_list(Address)), [{ip, Ip} | [inet6 || tuple_size(Ip) =:= 8]]
    end,
    case gen_tcp:listen(Port, Where ++ [binary, {active, false}, {packet, raw}, {reuseaddr, true}, {backlog, 128}, {nodelay, true}]) of
        {ok, Socket} ->
            New = atomics:new(1, []),
            {ok, #{socket => Socket, pid => spawn_link(fun() -> accepting(Socket, Owner, New) end)}};
        {error, Why} -> {error, Why}
    end.

-spec port(listener()) -> inet:port_number().
port(#{socket := Socket}) -> {ok, Port} = inet:port(Socket), Port.

-spec close(listener()) -> ok.
close(#{socket := Socket, pid := Pid}) -> unlink(Pid), exit(Pid, kill), gen_tcp:close(Socket).

-spec accepting(gen_tcp:socket(), pid(), atomics:atomics_ref()) -> ok.
accepting(Listen, Owner, New) ->
    case gen_tcp:accept(Listen) of
        {ok, Socket} ->
            case atomics:add_get(New, 1, 1) > ?MAX_NEW of
                true -> atomics:sub(New, 1, 1), gen_tcp:close(Socket);
                false ->
                    Pid = spawn(fun() -> receive go -> accepted(Socket, Owner, New) end end),
                    _ = gen_tcp:controlling_process(Socket, Pid),
                    Pid ! go
            end,
            accepting(Listen, Owner, New);
        {error, closed} -> ok;
        {error, _} -> timer:sleep(100), accepting(Listen, Owner, New)
    end.

-spec accepted(gen_tcp:socket(), pid(), atomics:atomics_ref()) -> ok.
accepted(Tcp, Owner, New) ->
    _ = monitor(process, Owner),
    Done = try ssl:handshake(Tcp, [{fail_if_no_peer_cert, true} | options(gen_server:call(Owner, identity))], ?CONNECT_MS) catch exit:_ -> {error, closed} end,
    atomics:sub(New, 1, 1),
    maybe
        {ok, Socket} ?= Done,
        ok ?= ssl:setopts(Socket, [{packet, 4}, {packet_size, ?FRAME}, {nodelay, true}, {send_timeout, ?SEND_MS}, {send_timeout_close, true}]),
        {ok, First} ?= ssl:recv(Socket, 0, ?CONNECT_MS),
        served(term(First), Socket, Owner),
        _ = ssl:close(Socket),
        ok
    else
        _ -> gen_tcp:close(Tcp)
    end.

-spec served(opening(), socket(), pid()) -> ok.
served(main, Socket, Owner) -> heard(Socket, Owner);
served({ask, Question}, Socket, Owner) ->
    try gen_server:call(Owner, {asked, Question}) of
        Answer -> _ = ssl:send(Socket, term_to_binary(Answer)), ok
    catch exit:_ -> ok
    end;
served({copy, Size, Sum}, Socket, Owner) when Size =< ?MAX_COPY ->
    case pieces(Socket, Size, crypto:hash_init(sha256), []) of
        {ok, Bytes, Sum} -> Owner ! {said, Bytes}, _ = ssl:send(Socket, "ok"), ok;
        _ -> ok
    end.

-spec pieces(socket(), integer(), crypto:hash_state(), [binary()]) -> {ok, binary(), Sum :: binary()} | error.
pieces(_, 0, Sum, Acc) -> {ok, iolist_to_binary(lists:reverse(Acc)), crypto:hash_final(Sum)};
pieces(Socket, Left, Sum, Acc) ->
    case ssl:recv(Socket, 0, ?SEND_MS * 2) of
        {ok, Piece} when byte_size(Piece) =< Left -> pieces(Socket, Left - byte_size(Piece), crypto:hash_update(Sum, Piece), [Piece | Acc]);
        _ -> error
    end.

%% When the owner has too much to do, the others wait, by the connection.
-spec heard(socket(), pid()) -> ok.
heard(Socket, Owner) ->
    case process_info(Owner, message_queue_len) of
        undefined -> ok;
        {_, N} when N > 2000 -> timer:sleep(5), heard(Socket, Owner);
        _ ->
            case ssl:recv(Socket, 0) of
                {ok, Frame} -> Owner ! {said, Frame}, heard(Socket, Owner);
                {error, _} -> ok
            end
    end.

%% The other side is of the group. Even so it does not make atoms or functions here.
-spec term(binary()) -> dynamic().
term(Bytes) -> binary_to_term(Bytes, [safe]).

%% ------------------------------------------------------------------
%% Who connects
%% ------------------------------------------------------------------

%% A process that keeps a connection, and ends with who calls it.
-spec dial(address(), identity(), Owner :: pid()) -> pid().
dial(Address, Identity, _Owner) ->
    spawn_link(fun() -> line(#{address => Address, identity => Identity, socket => none, again => 0, wait => 100}) end).

%% false: it has too much to say already, or there is no connection, and this is lost.
-spec say(pid(), iodata()) -> boolean().
say(Line, Frame) ->
    case process_info(Line, message_queue_len) of
        {_, N} when N < 200 -> Line ! {say, Frame}, true;
        _ -> false
    end.

-spec line(line()) -> no_return().
line(#{socket := Socket} = L) ->
    receive
        {say, Frame} ->
            case opened(L) of
                #{socket := none} = L1 -> line(L1);
                #{socket := Open} = L1 ->
                    case ssl:send(Open, Frame) of
                        ok -> line(L1);
                        {error, _} -> _ = ssl:close(Open), line(L1#{socket := none})
                    end
            end;
        {ssl_closed, Socket} -> line(L#{socket := none});
        {ssl_error, Socket, _} -> _ = ssl:close(Socket), line(L#{socket := none});
        _ -> line(L)
    end.

%% After a failure it waits more each time, up to a second.
-spec opened(line()) -> line().
opened(#{socket := none, again := Again, wait := Wait, address := Address, identity := Identity} = L) ->
    case erlang:monotonic_time(millisecond) >= Again of
        false -> L;
        true ->
            case connected(Address, Identity, main, [{active, once}], ?CONNECT_MS) of
                {ok, Socket} -> L#{socket := Socket, wait := 100};
                {error, _} -> L#{again := erlang:monotonic_time(millisecond) + Wait + rand:uniform(Wait), wait := min(1000, Wait * 2)}
            end
    end;
opened(L) -> L.

-spec connected(address(), identity(), opening(), [ssl:tls_option()], pos_integer()) -> {ok, socket()} | {error, Why :: tuple() | atom()}.
connected(Address, Identity, Opening, Options, Ms) ->
    maybe
        {ok, Host, Port} ?= parts(Address),
        {ok, Tcp} ?= gen_tcp:connect(Host, Port, [binary, {active, false}, {packet, raw}, {nodelay, true}, {send_timeout, ?SEND_MS}, {send_timeout_close, true}] ++ [inet6 || is_tuple(Host), tuple_size(Host) =:= 8], Ms),
        case ssl:connect(Tcp, [{server_name_indication, disable} | options(Identity)], Ms) of
            {ok, Socket} ->
                maybe
                    ok ?= ssl:setopts(Socket, [{packet, 4}]),
                    ok ?= ssl:send(Socket, term_to_binary(Opening)),
                    ok ?= Options =:= [] ? ok : ssl:setopts(Socket, Options),
                    {ok, Socket}
                else
                    Failed -> _ = ssl:close(Socket), Failed
                end;
            Refused -> gen_tcp:close(Tcp), {error, element(2, Refused)}
        end
    end.

-spec parts(address()) -> {ok, inet:ip_address() | charlist(), inet:port_number()} | {error, bad_address}.
parts(Address) ->
    case re:run(Address, "^(?:\\[([0-9a-fA-F:.]+)\\]|([^:\\[\\]]+)):([0-9]{1,5})$", [{capture, all_but_first, list}]) of
        {match, [Ip6, Name, Port]} ->
            Host = Ip6 =:= [] ? Name : Ip6,
            {ok, case inet:parse_address(Host) of {ok, Ip} -> Ip; {error, _} -> Host end, list_to_integer(Port)};
        nomatch -> {error, bad_address}
    end.

%% One question, with its answer, by a connection of its own.
-spec ask(address(), identity(), question(), pos_integer()) -> {ok, Answer} | {error, Why} when Answer :: dynamic(), Why :: atom() | tuple().
ask(Address, Identity, Question, Ms) ->
    maybe
        {ok, Socket} ?= connected(Address, Identity, {ask, Question}, [], Ms),
        Got = ssl:recv(Socket, 0, Ms),
        _ = ssl:close(Socket),
        {ok, Answer} ?= Got,
        {ok, term(Answer)}
    end.

%% ok: the other one has it all, and the sum is right.
-spec copy(address(), identity(), binary(), pos_integer()) -> ok | {error, Why :: atom() | tuple()}.
copy(Address, Identity, Bytes, Ms) ->
    maybe
        {ok, Socket} ?= connected(Address, Identity, {copy, byte_size(Bytes), crypto:hash(sha256, Bytes)}, [], ?CONNECT_MS),
        Sent = maybe
            ok ?= sent(Socket, Bytes),
            {ok, _} ?= ssl:recv(Socket, 0, Ms),
            ok
        end,
        _ = ssl:close(Socket),
        Sent
    end.

-spec sent(socket(), binary()) -> ok | {error, Why :: atom() | tuple()}.
sent(_, <<>>) -> ok;
sent(Socket, <<Piece:?PIECE/binary, Rest/binary>>) -> case ssl:send(Socket, Piece) of ok -> sent(Socket, Rest); Failed -> Failed end;
sent(Socket, Last) -> ssl:send(Socket, Last).
