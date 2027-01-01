%% The client side of HTTP/2 (RFC 9113): many requests at the same time in one connection, with bodies of any size in both
%% directions.
%%
%%     {ok, C} = kylix_http2:connect(~"https://api.exemplo.br"),
%%     {ok, #{status := 200, body := Body}} = kylix_http2:request(C, ~"GET", ~"/orders/7")
%%
%% A body that comes and goes little by little, both sides at the same time:
%%
%%     {ok, S} = kylix_http2:open(C, ~"POST", ~"/upload", [{~"content-type", ~"text/csv"}]),
%%     ok = kylix_http2:send(S, Part), ok = kylix_http2:finish(S),
%%     {ok, 200, Headers} = kylix_http2:answer(S), {ok, Data} = kylix_http2:next(S)
%%
%% Who reads late makes only its own server wait, and who sends more than the server takes waits in send/2: the memory of a
%% stream is its window. The rules of the protocol are of cow_http2_machine, of cowlib, the same one of Cowboy. The
%% connection is one process, that never waits: another one writes in the socket.
-module(kylix_http2).
-depends([
    {cowlib, "https://github.com/ninenines/cowlib", "2.23.0"}
]).
-export([connect/1, connect/2, close/1, request/3, request/4, request/5, open/3, open/4, send/2, finish/1, answer/1, answer/2, next/1, next/2, trailers/1, body/1, cancel/1, info/1]).
-export_type([connection/0, stream/0, headers/0, response/0]).

%% What may wait to be sent in a stream, and in the socket
-define(PENDING, 65536).
-define(UNSENT, 262144).

-type connection() :: pid().
-type stream() :: {connection(), reference()}.
-type headers() :: [{iodata(), iodata()}].
-type response() :: #{status := pos_integer(), headers := #{binary() => binary()}, body := binary(), trailers := #{binary() => binary()}}.
-type from() :: {pid(), reference()}.
%% queue: data that nobody took. taken: how much of the window has to be given back. asks: who waits for the headers or for data
-type h2_error() :: atom() | tuple().
-type h2_state_val() :: atom() | tuple() | map() | port() | pid() | reference().
-type side() :: #{ref := reference(), owner := reference(), head := none | {pos_integer(), #{binary() => binary()}}, queue := queue:queue(binary()), asked := boolean(),
    taken := non_neg_integer(), trailers := #{binary() => binary()}, ended := false | done | {error, h2_error()}, asks := [{answer | next, from()}], sending := none | {from(), fin | nofin}}.
-type state() :: #{socket := h2_state_val(), transport := module(), writer := pid(), unsent := non_neg_integer(), machine := h2_state_val(), buffer := binary(), sides := #{pos_integer() => side()},
    ids := #{reference() => pos_integer()}, late := queue:queue(tuple()), authority := binary(), scheme := binary(), window := pos_integer(), leaving := false | h2_error(), ping := pos_integer(), heard := boolean(),
    %% who waits for the first word of the server
    opening := none | pid()}.

%% ---- Who uses it

%% Options: tls (options of ssl), timeout to connect (10000), window, how much of a body may come before someone reads it
%% (256 KB for each stream), and ping => Milliseconds: after two of them without a sign of the server, the connection ends
%% (30000). It ends with who called this too. http:// is HTTP/2 without TLS, for a server that is known to take it.
-spec connect(unicode:chardata(), #{tls => list() | map(), timeout => timeout(), window => pos_integer(), ping => pos_integer(), socket => inet:socket()}) -> {ok, connection()} | {error, Why :: h2_error()}.
connect(Url, Options ?= #{}) ->
    {ok, _} = application:ensure_all_started([crypto, ssl]),
    Where = where(Url),
    Me = self(),
    {Pid, Ref} = spawn_monitor(fun() -> start(Me, Where, Options) end),
    case Options of
        #{socket := Sock} ->
            case gen_tcp:controlling_process(Sock, Pid) of
                ok -> Pid ! {?MODULE, socket_ready};
                {error, _} = E -> exit(Pid, kill), receive {'DOWN', Ref, _, _, _} -> E end
            end;
        _ -> ok
    end,
    receive
        {?MODULE, Pid, ok} -> demonitor(Ref, [flush]), {ok, Pid};
        {'DOWN', Ref, _, _, Why} -> {error, cause(Why)}
    end.

%% What is open is cancelled.
-spec close(connection()) -> ok.
close(C) ->
    Ref = monitor(process, C),
    C ! {close, Ref},
    receive {'DOWN', Ref, _, _, _} -> ok end.

%% One request and all of its answer, that has to fit in the memory.
-spec request(connection(), iodata(), iodata(), headers(), iodata()) -> {ok, response()} | {error, Why :: h2_error()}.
request(C, Method, Path, Headers ?= [], Body ?= "") ->
    Data = iolist_to_binary(Body),
    Sized = Data === "" ? Headers : [{"content-length", integer_to_binary(byte_size(Data))} | Headers],
    case open(C, Method, Path, Sized, Data === "" ? fin : nofin) of
        {ok, S} ->
            %% The answer may come, and even refuse the body, before the body went out.
            %% Its end goes with its last byte: by itself, with the window of the connection spent by others, it would be lost.
            _ = Data === "" orelse send_parts(S, Data, fin),
            case answer(S) of
                {ok, Status, Hs} ->
                    case rest(S, []) of
                        {ok, All} -> {ok, #{status => Status, headers => Hs, body => All, trailers => trailers(S)}};
                        Error -> Error
                    end;
                Error -> Error
            end.then(R -> begin cancel(S), R end);
        Error -> Error
    end.

-spec rest(stream(), [binary()]) -> {ok, binary()} | {error, h2_error()}.
rest(S, Parts) ->
    case next(S) of
        {ok, Data} -> rest(S, [Data | Parts]);
        done -> {ok, iolist_to_binary(lists:reverse(Parts))};
        Error -> Error
    end.

%% A request with the body to be sent. It is of who calls: when this process ends, it is cancelled. If the server does not
%% take one more now, it waits for its turn.
-spec open(connection(), iodata(), iodata(), headers()) -> {ok, stream()} | {error, Why :: h2_error()}.
open(C, Method, Path, Headers ?= []) -> open(C, Method, Path, Headers, nofin).

-spec open(connection(), iodata(), iodata(), headers(), fin | nofin) -> {ok, stream()} | {error, Why :: h2_error()}.
open(C, Method, Path, Headers, IsFin) ->
    Hs = [{string:lowercase(iolist_to_binary(N)), iolist_to_binary(V)} || {N, V} <- Headers],
    call(C, {open, self(), iolist_to_binary(Method), iolist_to_binary(Path), Hs, IsFin}).

%% It returns when the connection has room for more.
-spec send(stream(), iodata()) -> ok | {error, Why :: h2_error()}.
send(S, Data) -> send_parts(S, iolist_to_binary(Data), nofin).

-spec send_parts(stream(), binary(), fin | nofin) -> ok | {error, h2_error()}.
send_parts({C, Ref} = S, <<Part:?PENDING/binary, Rest/binary>>, IsFin) when Rest !== <<>> ->
    case call(C, {send, Ref, nofin, Part}) of ok -> send_parts(S, Rest, IsFin); Error -> Error end;
send_parts(_, <<>>, _) -> ok;
send_parts({C, Ref}, Data, IsFin) -> call(C, {send, Ref, IsFin, Data}).

%% The end of the body of the request. The answer still comes.
-spec finish(stream()) -> ok | {error, Why :: h2_error()}.
finish({C, Ref}) -> call(C, {send, Ref, fin, <<>>}).

%% The status and the headers. After a timeout it can be asked for again.
-spec answer(stream(), timeout()) -> {ok, Status :: pos_integer(), #{binary() => binary()}} | {error, Why :: h2_error()}.
answer({C, Ref}, Timeout ?= infinity) -> call(C, {answer, Ref}, Timeout).

%% The next part of the body, as it came. Not before answer/1 is what is usual, but it can be.
-spec next(stream(), timeout()) -> {ok, binary()} | done | {error, Why :: h2_error()}.
next({C, Ref}, Timeout ?= infinity) -> call(C, {next, Ref}, Timeout).

%% The headers after the body, that gRPC has. After done.
-spec trailers(stream()) -> #{binary() => binary()}.
trailers({C, Ref}) -> case call(C, {trailers, Ref}) of {error, _} -> #{}; Hs -> Hs end.

%% The body as the source of a kylix_stream
-spec body(stream()) -> kylix_stream:pipeline().
body(S) -> [{unfold, fun(X) -> case next(X) of {ok, Data} -> {Data, X}; done -> done; {error, Why} -> error(Why) end end, S}].

%% Nobody wants the rest, of one side or of the other. Also after the end: it frees what the connection knows of the stream.
-spec cancel(stream()) -> ok.
cancel({C, Ref}) -> C ! {cancel, Ref}, ok.

%% streams: how many are open; waiting: those that wait for a place; held: bytes that came and nobody took
-spec info(connection()) -> #{streams := non_neg_integer(), waiting := non_neg_integer(), held := non_neg_integer(), unsent := non_neg_integer()} | {error, h2_error()}.
info(C) -> call(C, info).

%% One answer comes, always. After the time the question is taken back, but if the answer was on its way it is the one that counts.
-spec call(connection(), tuple() | atom(), timeout()) -> ok | done | {ok, binary() | stream() | pos_integer()} | {ok, pos_integer(), #{binary() => binary()}} | #{binary() => binary() | non_neg_integer()} | {error, h2_error()}.
call(C, What, Timeout ?= infinity) ->
    Ref = monitor(process, C),
    C ! {ask, {self(), Ref}, What},
    Answer = receive
        {Ref, A} -> A;
        {'DOWN', Ref, _, _, Why} -> {error, cause(Why)}
    after Timeout ->
        C ! {unask, {self(), Ref}},
        receive
            {Ref, A} -> A;
            {'DOWN', Ref, _, _, Why} -> {error, cause(Why)}
        end
    end,
    demonitor(Ref, [flush]),
    Answer.

-spec cause(h2_error()) -> h2_error().
cause({shutdown, Why}) -> Why;
cause(noproc) -> closed;
cause(normal) -> closed;
cause(Why) -> Why.

%% ---- The connection

-spec where(unicode:chardata()) -> {binary(), charlist(), inet:port_number(), binary()}.
where(Url) ->
    case uri_string:parse(unicode:characters_to_binary(Url)) of
        #{scheme := Scheme, host := Host} = Uri when Scheme in ["http", "https"] ->
            Usual = Scheme === "http" ? 80 : 443,
            Port = Uri?.port ?? Usual,
            {Scheme, binary_to_list(Host), Port, Port === Usual ? Host : <<Host/binary, $:, (integer_to_binary(Port))/binary>>};
        _ -> error({bad_url, Url})
    end.

-spec start(pid(), {binary(), charlist(), inet:port_number(), binary()}, map()) -> no_return().
start(Owner, {Scheme, Host, Port, Authority}, Options) ->
    process_flag(trap_exit, true),
    _ = monitor(process, Owner),
    Time = Options?.timeout ?? 10000,
    Mode = [binary, {active, false}, {packet, raw}, {nodelay, true}, {buffer, 65536}],
    {Transport, Socket} = case {Scheme, Options} of
        {"http", #{socket := Sock}} ->
            receive {?MODULE, socket_ready} -> ok end,
            ok = inet:setopts(Sock, Mode),
            {gen_tcp, Sock};
        {"http", _} -> {gen_tcp, opened(gen_tcp:connect(address(Host), Port, Mode, Time))};
        {_, #{socket := Sock}} ->
            receive {?MODULE, socket_ready} -> ok end,
            Tls = case Options?.tls ?? [] of Map when is_map(Map) -> maps:to_list(Map); List -> List end,
            S = opened(ssl:connect(Sock, Mode ++ secure(Host, Tls) ++ [{alpn_advertised_protocols, ["h2"]}], Time)),
            ssl:negotiated_protocol(S) === {ok, "h2"} orelse exit({shutdown, not_http2}),
            {ssl, S};
        _ ->
            Tls = case Options?.tls ?? [] of Map when is_map(Map) -> maps:to_list(Map); List -> List end,
            S = opened(ssl:connect(address(Host), Port, Mode ++ secure(Host, Tls) ++ [{alpn_advertised_protocols, ["h2"]}], Time)),
            ssl:negotiated_protocol(S) === {ok, "h2"} orelse exit({shutdown, not_http2}),
            {ssl, S}
    end,
    Window = Options?.window ?? 262144,
    {ok, Preface, Machine} = cow_http2_machine:init(client, #{initial_stream_window_size => Window, initial_connection_window_size => 1048576,
        %% Given back after 128 KB, and not when it is almost over: who sends would wait for it.
        connection_window_update_threshold => 1048576 - 131072,
        stream_window_data_threshold => 0, max_concurrent_streams => 100, preface_timeout => Time}),
    Me = self(),
    Writer = spawn_link(fun() -> write(Transport, Socket, Me) end),
    S0 = #{socket => Socket, transport => Transport, writer => Writer, unsent => 0, machine => Machine, buffer => <<>>, sides => #{}, ids => #{}, late => queue:new(),
        authority => Authority, scheme => Scheme, window => Window, leaving => false, ping => Options?.ping ?? 30000, heard => true, opening => Owner},
    S1 = out(S0, Preface),
    _ = erlang:send_after(S1.ping, self(), ping),
    loop(active(S1)).

%% An address goes as one, that no name server is asked for.
-spec address(charlist()) -> inet:ip_address() | charlist().
address(Host) ->
    Bare = string:trim(Host, both, ~s"[]"),
    case inet:parse_address(Bare) of {ok, Ip} -> Ip; _ -> Host end.

-spec secure(charlist(), [tuple()]) -> [tuple()].
secure(Host, Tls) ->
    case lists:keymember(verify, 1, Tls) of
        true -> Tls;
        false ->
            Roots = lists:keymember(cacerts, 1, Tls) orelse lists:keymember(cacertfile, 1, Tls) ? [] : [{cacerts, public_key:cacerts_get()}],
            Name = is_tuple(address(Host)) ? [] : [{server_name_indication, Host}],
            [{verify, verify_peer}, {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}] ++ Roots ++ Name ++ Tls
    end.

-spec opened({ok, h2_state_val()} | {error, h2_error()}) -> h2_state_val().
opened({ok, Socket}) -> Socket;
opened({error, Why}) -> exit({shutdown, Why}).

%% The socket may not take more now, and what comes still has to be read: if both sides only wrote, none would go on.
-spec write(module(), h2_state_val(), pid()) -> ok.
write(Transport, Socket, Connection) ->
    receive
        {write, Data, Size} ->
            case Transport:send(Socket, Data) of
                ok -> Connection ! {written, Size}, write(Transport, Socket, Connection);
                {error, Why} -> exit({shutdown, Why})
            end;
        stop -> ok
    end.

-spec out(state(), iodata()) -> state().
out(S, Data) ->
    Size = iolist_size(Data),
    S.writer ! {write, Data, Size},
    S#{unsent := S.unsent + Size}.

-spec active(state()) -> state().
active(#{transport := gen_tcp, socket := Socket} = S) -> _ = inet:setopts(Socket, [{active, once}]), S;
active(#{socket := Socket} = S) -> _ = ssl:setopts(Socket, [{active, once}]), S.

-spec loop(state()) -> no_return().
loop(#{writer := Writer, socket := Socket} = S) ->
    receive
        {Tag, Socket, Data} when Tag === tcp; Tag === ssl ->
            #{buffer := Buffer} = S,
            loop(active(frames(S#{heard := true}, Buffer === <<>> ? Data : <<Buffer/binary, Data/binary>>)));
        {Tag, Socket} when Tag === tcp_closed; Tag === ssl_closed -> ended(S, S.leaving === false ? closed : S.leaving);
        {Tag, Socket, Why} when Tag === tcp_error; Tag === ssl_error -> ended(S, Why);
        {written, Size} -> loop(senders(S#{unsent := S.unsent - Size}));
        {'EXIT', Writer, Why} -> ended(S, cause(Why));
        {ask, From, What} -> loop(asked(What, From, S));
        {unask, From} -> loop(unasked(From, S));
        {cancel, Ref} -> loop(cancelled(Ref, S));
        {close, _} -> bye(S);
        {'DOWN', Ref, _, _, _} ->
            case [R || {_, #{ref := R, owner := O}} <- maps:to_list(S.sides), O === Ref] of
                [Mine] -> loop(cancelled(Mine, S));
                [] ->
                    case queue:any(L -> element(1, L) === Ref, S.late) of
                        true -> loop(S#{late := queue:filter(L -> element(1, L) !== Ref, S.late)});
                        %% The owner of the connection
                        false -> bye(S)
                    end
            end;
        ping when S.heard -> _ = erlang:send_after(S.ping, self(), ping), loop((S#{heard := false}).out(cow_http2:ping(0)));
        ping -> ended(S, silent);
        {timeout, Timer, {cow_http2_machine, _, Name}} ->
            case cow_http2_machine:timeout(Name, Timer, S.machine) of
                {ok, M} -> loop(S#{machine := M});
                {error, {connection_error, Why, _}, _} -> broken(S, Why)
            end;
        _ -> loop(S)
    end.

-spec bye(state()) -> no_return().
bye(S) -> _ = goodbye(S, no_error), ended(S, closed).

-spec broken(state(), atom()) -> no_return().
broken(#{opening := Owner} = S, _) when Owner !== none -> ended(S, not_http2);
broken(S, Why) -> _ = goodbye(S, Why), ended(S, Why).

-spec goodbye(state(), atom()) -> ok.
goodbye(#{writer := Writer} = S, Why) ->
    _ = S.out(cow_http2:goaway(0, Why, <<>>)),
    Writer ! stop,
    receive {'EXIT', Writer, _} -> ok after 1000 -> ok end.

-spec ended(state(), h2_error()) -> no_return().
ended(#{transport := Transport, socket := Socket} = S, Why) ->
    _ = Transport:close(Socket),
    [reply(From, {error, Why}) || #{asks := Asks, sending := Sending} <- maps:values(S.sides), From <- [F || {_, F} <- Asks] ++ (Sending === none ? [] : [element(1, Sending)])],
    [reply(From, {error, Why}) || {_, From, _} <- queue:to_list(S.late)],
    exit({shutdown, Why}).

-spec reply({pid(), reference()}, ok | done | tuple() | map()) -> ok.
reply({Pid, Ref}, Answer) -> Pid ! {Ref, Answer}, ok.

%% ---- What is asked for

-spec asked(tuple() | atom(), {pid(), reference()}, state()) -> state().
asked({open, _, _, _, _, _}, From, #{leaving := Why} = S) when Why !== false -> reply(From, {error, Why}), S;
asked({open, Pid, _, _, _, _} = Open, From, S) ->
    S.with_late({monitor(process, Pid), From, Open}).admit();
asked(info, From, S) ->
    Held = lists:sum([byte_size(D) || #{queue := Q} <- maps:values(S.sides), D <- queue:to_list(Q)]),
    reply(From, #{streams => map_size(S.sides), waiting => queue:len(S.late), held => Held, unsent => S.unsent}), S;
asked(What, From, S) ->
    case S.ids of
        #{element(2, What) := Id} -> asked(What, From, Id, S.sides[Id], S);
        _ -> reply(From, {error, cancelled}), S
    end.

-spec asked(tuple(), {pid(), reference()}, pos_integer(), side(), state()) -> state().
asked({trailers, _}, From, _, Side, S) -> reply(From, Side.trailers), S;
asked({How, _}, From, Id, Side, S) -> given(Id, Side#{asks := Side.asks ++ [{How, From}]}, S);
asked({send, _, _, _}, From, _, #{ended := {error, Why}}, S) -> reply(From, {error, Why}), S;
asked({send, _, _, _}, From, _, #{sending := Sending}, S) when Sending !== none -> reply(From, {error, busy}), S;
asked({send, _, IsFin, Data}, From, Id, Side, S) ->
    case cow_http2_machine:get_stream_local_state(Id, S.machine) of
        {ok, nofin, Last} when Last !== fin ->
            S1 = sent(cow_http2_machine:send_or_queue_data(Id, S.machine, IsFin, {data, Data}), S),
            senders(S1.side(Id, Side#{sending := {From, IsFin}}));
        %% The server closed all of it: it does not want the rest.
        _ -> reply(From, {error, finished}), S
    end.

%% One of these at most is in the connection for each question.
-spec unasked({pid(), reference()}, state()) -> state().
unasked(From, S) ->
    Late = [Id || {Id, #{asks := Asks}} <- maps:to_list(S.sides), {_, F} <- Asks, F === From],
    case Late of
        [Id] ->
            reply(From, {error, timeout}),
            Side = S.sides[Id],
            S.side(Id, Side#{asks := [A || {_, F} = A <- Side.asks, F !== From]});
        [] -> S
    end.

-spec with_late(state(), tuple()) -> state().
with_late(S, Open) -> S#{late := queue:in(Open, S.late)}.

-spec side(state(), pos_integer(), side()) -> state().
side(S, Id, Side) -> S#{sides := (S.sides)#{Id => Side}}.

%% Those that wait for a place in the connection
-spec admit(state()) -> state().
admit(S) ->
    case queue:is_empty(S.late) orelse cow_http2_machine:is_remote_concurrency_limit_reached(S.machine) of
        true -> S;
        false ->
            {{value, {Owner, From, {open, _, Method, Path, Headers, IsFin}}}, Late} = queue:out(S.late),
            {ok, Id, M1} = cow_http2_machine:init_stream(Method, S.machine),
            Pseudo = #{method => Method, scheme => S.scheme, authority => S.authority, path => Path},
            {ok, Fin, Block, M2} = cow_http2_machine:prepare_headers(Id, M1, IsFin, Pseudo, Headers),
            Ref = make_ref(),
            Side = #{ref => Ref, owner => Owner, head => none, queue => queue:new(), taken => 0, trailers => #{}, ended => false, asks => [], sending => none},
            reply(From, {ok, {self(), Ref}}),
            admit(out(S#{machine := M2, late := Late, sides := (S.sides)#{Id => Side}, ids := (S.ids)#{Ref => Id}}, cow_http2:headers(Id, Fin, Block)))
    end.

%% What there is, for who asked. It was waited for in order.
-spec given(pos_integer(), side(), state()) -> state().
given(Id, #{asks := [{How, From} | Asks]} = Side, S) ->
    Next = Side#{asks := Asks},
    case {How, Side.head, Side.ended} of
        {answer, {Status, Hs}, _} -> reply(From, {ok, Status, Hs}), given(Id, Next, S);
        {_, _, {error, Why}} -> reply(From, {error, Why}), given(Id, Next, S);
        {answer, _, _} -> S.side(Id, Side);
        {next, _, Ended} ->
            case queue:out(Side.queue) of
                {{value, Data}, Queue} -> reply(From, {ok, Data}), taken(Id, byte_size(Data), Next#{queue := Queue}, S);
                {empty, _} when Ended === done -> reply(From, done), given(Id, Next, S);
                {empty, _} -> S.side(Id, Side)
            end
    end;
given(Id, Side, S) -> S.side(Id, Side).

%% The server may send again what was read, in parts that are worth a frame. An eighth of the window: what was read and is less than a
%% part is missing while the data of the next turn of the network are on the way, and with a half it was half of the speed.
-spec taken(pos_integer(), non_neg_integer(), side(), state()) -> state().
taken(Id, Size, Side, S) ->
    Taken = Side.taken + Size,
    case Side.ended === false andalso Taken * 8 >= S.window of
        true ->
            M = cow_http2_machine:update_window(Id, Taken, S.machine),
            given(Id, Side#{taken := 0}, out(S#{machine := M}, cow_http2:window_update(Id, Taken)));
        false -> given(Id, Side#{taken := Taken}, S)
    end.

-spec cancelled(reference(), state()) -> state().
cancelled(Ref, S) ->
    case S.ids of
        #{Ref := Id} ->
            #{Owner, Asks, Sending} = S.sides[Id],
            demonitor(Owner, [flush]),
            [reply(From, {error, cancelled}) || From <- [F || {_, F} <- Asks] ++ (Sending === none ? [] : [element(1, Sending)])],
            S1 = S#{ids := maps:remove(Ref, S.ids), sides := maps:remove(Id, S.sides)},
            case cow_http2_machine:reset_stream(Id, S1.machine) of
                {ok, M} -> admit(out(S1#{machine := M}, cow_http2:rst_stream(Id, cancel)));
                %% It had ended.
                {error, _} -> admit(S1)
            end.leave();
        _ -> S
    end.

%% After the server said that it leaves, the connection ends with the last stream.
-spec leave(state()) -> state().
leave(#{leaving := Why, sides := Sides} = S) when Why !== false, map_size(Sides) === 0 -> ended(S, Why);
leave(S) -> S.

%% ---- What goes out

-spec sent({ok, h2_state_val()} | {send, [tuple()], h2_state_val()}, state()) -> state().
sent({ok, M}, S) -> S#{machine := M};
sent({send, All, M}, S) ->
    lists:foldl(fun({Id, IsFin, Parts}, Acc) ->
        Last = length(Parts),
        Frames = [cow_http2:data(Id, N === Last ? IsFin : nofin, Data) || {N, {data, Data}} <- lists:enumerate(Parts)],
        out(Acc, Frames)
    end, S#{machine := M}, All).

%% Who waits in send/2 goes on when little of it is still here.
-spec senders(state()) -> state().
senders(S) when S.unsent > ?UNSENT -> S;
senders(S) ->
    maps:fold(fun
        (_, #{sending := none}, Acc) -> Acc;
        (Id, #{sending := {From, _}} = Side, Acc) ->
            case cow_http2_machine:get_stream_local_buffer_size(Id, Acc.machine) of
                {ok, Size} when Size >= ?PENDING -> Acc;
                _ -> reply(From, ok), Acc.side(Id, Side#{sending := none})
            end
    end, S, S.sides).

%% ---- What comes

-spec frames(state(), binary()) -> state().
frames(S, Data) ->
    case cow_http2:parse(Data, 16384) of
        {ok, Frame, Rest} -> frames(framed(cow_http2_machine:frame(Frame, S.machine), Frame, S), Rest);
        {ignore, Rest} ->
            case cow_http2_machine:ignored_frame(S.machine) of
                {ok, M} -> frames(S#{machine := M}, Rest);
                {error, {connection_error, Why, _}, _} -> broken(S, Why)
            end;
        {stream_error, Id, Why, _, Rest} -> frames(failed(Id, Why, true, S), Rest);
        {connection_error, Why, _} -> broken(S, Why);
        more -> S#{buffer := Data}
    end.

-spec framed(tuple(), tuple(), state()) -> state().
framed({ok, M}, Frame, S) -> admit(noted(Frame, S#{machine := M}));
framed({ok, {headers, Id, IsFin, Hs, #{status := Status}, _}, M}, _, S) ->
    %% 100 to 199 are news about an answer that still comes.
    Status < 200 ? S#{machine := M} : come(Id, IsFin, Side -> Side#{head := {Status, joined(Hs)}}, S#{machine := M});
framed({ok, {data, Id, IsFin, Data}, M0}, _, S) ->
    %% The window of the connection comes back at once, for a slow stream not to stop the others.
    S1 = case cow_http2_machine:ensure_window(1048576, M0) of
        {ok, More, M} -> out(S#{machine := M}, cow_http2:window_update(More));
        ok -> S#{machine := M0}
    end,
    come(Id, IsFin, Side -> Data === <<>> ? Side : Side#{queue := queue:in(Data, Side.queue)}, S1);
framed({ok, {trailers, Id, Hs}, M}, _, S) -> come(Id, fin, Side -> Side#{trailers := joined(Hs)}, S#{machine := M});
framed({ok, {rst_stream, Id, Why}, M}, _, S) -> failed(Id, Why, false, S#{machine := M});
framed({ok, {push_promise, _, Id, _, _}, M}, _, S) ->
    %% Nobody asked for it.
    {ok, M1} = cow_http2_machine:reset_stream(Id, M),
    out(S#{machine := M1}, cow_http2:rst_stream(Id, cancel));
framed({ok, {goaway, Last, Why, _}, M}, _, S) ->
    Leaving = Why === no_error ? closed : Why,
    S1 = S#{machine := M, leaving := Leaving},
    [reply(From, {error, Leaving}) || {_, From, _} <- queue:to_list(S1.late)],
    %% The ones after the last that it took were not done, and may be asked again in another connection.
    lists:foldl((Id, Acc) -> failed(Id, refused_stream, false, Acc), S1#{late := queue:new()}, [Id || Id <- maps:keys(S1.sides), Id > Last]).leave();
framed({send, All, M}, Frame, S) -> senders(admit(noted(Frame, sent({send, All, M}, S))));
framed({window_changed, _, M0}, _, S) ->
    case cow_http2_machine:ensure_window(1048576, M0) of
        {ok, More, M} -> out(S#{machine := M}, cow_http2:window_update(More));
        ok -> S#{machine := M0}
    end;
framed({error, {stream_error, Id, Why, _}, M}, _, S) -> failed(Id, Why, true, S#{machine := M});
framed({error, {connection_error, Why, _}, _}, _, S) -> broken(S, Why).

%% With the first ones it is known that the server speaks HTTP/2, and how many streams it takes.
-spec noted(tuple(), state()) -> state().
noted({settings, _}, #{opening := Owner} = S) ->
    Owner === none orelse (Owner ! {?MODULE, self(), ok}),
    out(S#{opening := none}, cow_http2:settings_ack());
noted({ping, Data}, S) -> out(S, cow_http2:ping_ack(Data));
noted(_, S) -> S.

%% A header that comes many times is one, with commas, but for the cookies.
-spec joined([{binary(), binary()}]) -> #{binary() => binary()}.
joined(Headers) ->
    lists:foldl(fun({N, V}, Acc) ->
        case Acc of
            #{N := Before} -> Acc#{N := <<Before/binary, (N === "set-cookie" ? "\n" : ", ")/binary, V/binary>>};
            _ -> Acc#{N => V}
        end
    end, #{}, Headers).

-spec come(pos_integer(), fin | nofin, fun((side()) -> side()), state()) -> state().
come(Id, IsFin, Change, S) ->
    case S.sides of
        #{Id := Side} ->
            Side1 = Change(Side),
            given(Id, IsFin === fin ? Side1#{ended := done} : Side1, S).admit();
        _ -> S
    end.

%% IsOurs: the server still has to know.
-spec failed(pos_integer(), atom(), boolean(), state()) -> state().
failed(Id, Why, IsOurs, S0) ->
    S = case IsOurs of
        true ->
            M = case cow_http2_machine:reset_stream(Id, S0.machine) of {ok, M1} -> M1; _ -> S0.machine end,
            out(S0#{machine := M}, cow_http2:rst_stream(Id, Why));
        false -> S0
    end,
    case S.sides of
        #{Id := #{ended := Ended, sending := Sending} = Side} ->
            %% no_error after all the answer: the server does not want the rest of the body, and that is all.
            IsWhole = Ended === done andalso Why in [no_error, cancel],
            Sending === none orelse reply(element(1, Sending), {error, IsWhole ? finished : Why}),
            given(Id, Side#{sending := none, ended := (IsWhole ? done : {error, Why})}, S).admit();
        _ -> S
    end.
