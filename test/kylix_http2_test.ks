%% HTTP/2: the client of kylix_http2 with the server of kylix_flash, and with a server that writes its frames by hand for
%% what a good one does not do. On Kylix and on the official Erlang.
-module(kylix_http2_test).
-route({"/hello/<name>", [get, put], hello}).
-route({"/echo", [post], echo}).
-route({"/big/<int:n>", [get], big}).
-route({"/size", [post], size}).
-route({"/slow/<int:ms>", [get], slow}).
-route({"/turns", [post], turns}).
-export([run/0, certificates/0, hello/1, echo/1, big/1, size/1, slow/1, turns/1]).

-spec hello(request()) -> response().
hello(#{method := "GET"} = Req) -> Req.reply(["hello ", Req.args.name, " ", Req.header("x-a") ?? "-"]).add_header("X-Version", Req.environ."SERVER_PROTOCOL");
hello(#{method := "PUT"} = Req) -> Req.reply(Req.body()).

%% Each part goes back when it comes.
-spec echo(request()) -> response().
echo(Req) -> {stream, Req.incoming() ++ [{map, D -> ["<", D, ">"]}]}.
-spec 'echo.close'(atom() | tuple(), none | map()) -> ok | {trace, tuple()}.
echo.close(Why, _) -> trace({echo, Why}).
-spec big(request()) -> response().
big(#{args := #{n := N}}) -> {stream, [{unfold, fun(0) -> done; (I) -> {binary:copy("b", 65536), I - 1} end, N}]}.
-spec 'big.close'(atom() | tuple(), none | map()) -> ok | {trace, tuple()}.
big.close(Why, _) -> trace({big, Why}).
-spec size(request()) -> response().
size(Req) -> Ms = Req.query?."fast" === undefined ? 1 : 0, {ok, N} = kylix_stream:fold(Req.incoming(), fun(D, Sum) -> timer:sleep(Ms), Sum + byte_size(D) end, 0), N.to_binary().
-spec slow(request()) -> response().
slow(#{args := #{ms := Ms}}) -> timer:sleep(Ms), "late".
%% The answer before the body of the request
-spec turns(request()) -> response().
turns(_) -> {413, "no"}.

-spec trace(tuple()) -> ok | {trace, tuple()}.
trace(What) -> case whereis(http2_test) of undefined -> ok; Pid -> Pid ! {trace, What} end.
-spec traced(timeout()) -> none | tuple().
traced(Time ?= 2000) -> receive {trace, What} -> What after Time -> none end.

-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    register(http2_test, self()),
    Tests = tests(),
    Failed = [begin io:format("  FAILED ~ts: ~tp~n    and not ~tp~n", [Name, Got, Want]), Name end || {Name, Want, F} <- Tests, Got <- [try F() catch C:R:St -> {C, R, St} end], Got !== Want],
    io:format("http2: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(length(Failed)).

-spec with(fun((iodata()) -> R), map()) -> R when R :: term().
with(F, Options ?= #{}) ->
    {ok, Port} = kylix_flash:run(kylix_http2_test, maps:merge(#{port => 0, ip => {127, 0, 0, 1}}, Options)),
    Url = [Options?.tls === undefined ? "http" : "https", "://localhost:", integer_to_list(Port)],
    try F(Url) after kylix_flash:stop(kylix_flash) end.

%% With a connection too
-spec linked(fun((kylix_http2:connection()) -> R), map()) -> R when R :: term().
linked(F, Options ?= #{}) -> with(fun(Url) -> {ok, C} = kylix_http2:connect(Url, Options), try F(C) after kylix_http2:close(C) end end).

-spec read(kylix_http2:stream()) -> non_neg_integer() | {error, atom() | tuple()}.
read(S) -> case kylix_http2:next(S) of {ok, D} -> byte_size(D) + read(S); done -> 0; E -> E end.
-spec text(kylix_http2:stream()) -> binary().
text(S) -> case kylix_http2:next(S) of {ok, D} -> <<D/binary, (text(S))/binary>>; done -> "" end.

-spec tests() -> [{charlist(), tuple() | list() | atom() | non_neg_integer(), fun(() -> tuple() | list() | atom() | non_neg_integer())}].
tests() -> [
    {"requests and answers", [{200, "hello ana 1", "HTTP/2"}, {200, "abc", none}, {200, "", "HTTP/2"}, {404, true, none}, {405, true, none}], () -> linked(fun(C) ->
        R = fun(M, P, Hs, B) -> {ok, A} = kylix_http2:request(C, M, P, Hs, B), {A.status, A.status < 400 ? A.body : A.body !== "", A.headers?."x-version" ?? none} end,
        [R("GET", "/hello/ana", [{"X-A", "1"}], ""), R("PUT", "/hello/ana", [], ["a", "bc"]), R("HEAD", "/hello/ana", [], ""), R("GET", "/none", [], ""), R("DELETE", "/hello/x", [], "")] end)},
    {"an answer before the body", {413, "no"}, () -> linked(fun(C) -> {ok, R} = kylix_http2:request(C, "POST", "/turns", [], binary:copy("x", 3000000)), {R.status, R.body} end)},
    {"300 at a time, in the places there are", {300, true, #{streams => 0, waiting => 0, held => 0}}, () -> linked(fun(C) ->
        Me = self(),
        [spawn_link(fun() -> {ok, R} = kylix_http2:request(C, "GET", ["/hello/", integer_to_list(N)]), Me ! {got, N, R.body} end) || N <- lists:seq(1, 300)],
        Got = [receive {got, N, B} -> B end || N <- lists:seq(1, 300)],
        {length(Got), Got === [~f"hello {{N}} -" || N <- lists:seq(1, 300)], kylix_http2:info(C).remove(unsent)} end)},
    {"a conversation in one request", [200, "<um>", "<dois>", "<três>", done, {echo, done}], () -> linked(fun(C) ->
        {ok, S} = kylix_http2:open(C, "POST", "/echo"),
        ok = kylix_http2:send(S, "um"),
        {ok, Status, _} = kylix_http2:answer(S),
        {ok, A} = kylix_http2:next(S),
        ok = kylix_http2:send(S, "dois"), {ok, B} = kylix_http2:next(S),
        ok = kylix_http2:send(S, "três"), {ok, D} = kylix_http2:next(S),
        ok = kylix_http2:finish(S),
        [Status, A, B, D, kylix_http2:next(S), traced()] end)},
    {"32 MB each way at the same time, with little in the memory", {{33554432, 33554432}, true}, () -> linked(fun(C) ->
        {ok, Up} = kylix_http2:open(C, "POST", "/size"), {ok, Down} = kylix_http2:open(C, "GET", "/big/512"), ok = kylix_http2:finish(Down),
        Me = self(), Before = erlang:memory(binary),
        spawn_link(fun() -> [ok = kylix_http2:send(Up, binary:copy("u", 65536)) || _ <- lists:seq(1, 512)], ok = kylix_http2:finish(Up), Me ! {up, text(Up).to_integer()} end),
        spawn_link(fun() -> Me ! {down, read(Down)} end),
        Most = fun Most(M, Left) -> receive {How, N} when How === up; How === down -> put(How, N), Left === 1 ? M : Most(M, Left - 1) after 5 -> Most(max(M, erlang:memory(binary)), Left) end end,
        Peak = Most(0, 2), _ = traced(),
        {{get(up), get(down)}, Peak - Before < 16000000 ? true : {Before, Peak}} end)},
    {"a body that ends exactly with the window", [262144, 262144, 1048576], () -> linked(fun(C) -> [begin
        {ok, S} = kylix_http2:open(C, "GET", ["/big/", integer_to_list(N)]), ok = kylix_http2:finish(S), {ok, 200, _} = kylix_http2:answer(S), Size = read(S), _ = traced(), Size end || N <- [4, 4, 16]] end)},
    %% More frames than what Cowboy takes in ten seconds, if it is not told
    {"12000 small messages", {200, "12000"}, () -> linked(fun(C) ->
        {ok, S} = kylix_http2:open(C, "POST", "/size?fast"), [ok = kylix_http2:send(S, "x") || _ <- lists:seq(1, 12000)], ok = kylix_http2:finish(S),
        {ok, Status, _} = kylix_http2:answer(S), {Status, text(S)} end)},
    {"who does not read stops only its own", {true, 200, "hello b -"}, () -> linked(fun(C) ->
        {ok, S} = kylix_http2:open(C, "GET", "/big/512"), ok = kylix_http2:finish(S), {ok, 200, _} = kylix_http2:answer(S),
        timer:sleep(200),
        Held = kylix_http2:info(C).held, {ok, R} = kylix_http2:request(C, "GET", "/hello/b"),
        kylix_http2:cancel(S), _ = traced(),
        {Held > 100000 andalso Held =< 262144, R.status, R.body} end)},
    {"cancel is told to the server", {{big, gone}, {error, cancelled}, 0}, () -> linked(fun(C) ->
        {ok, S} = kylix_http2:open(C, "GET", "/big/100000"), ok = kylix_http2:finish(S), {ok, _} = kylix_http2:next(S),
        kylix_http2:cancel(S), {traced(), kylix_http2:next(S), kylix_http2:info(C).streams} end)},
    {"the end of who asked is a cancel", {big, gone}, () -> linked(fun(C) ->
        spawn(fun() -> {ok, S} = kylix_http2:open(C, "GET", "/big/100000"), ok = kylix_http2:finish(S), {ok, _} = kylix_http2:next(S) end), traced() end)},
    {"a time that ends loses nothing", {{error, timeout}, {error, timeout}, {ok, 200}, "late"}, () -> linked(fun(C) ->
        {ok, S} = kylix_http2:open(C, "GET", "/slow/300"), ok = kylix_http2:finish(S),
        A = kylix_http2:answer(S, 50), B = kylix_http2:next(S, 50), {ok, Status, _} = kylix_http2:answer(S), {A, B, {ok, Status}, text(S)} end)},
    {"as a kylix_stream", {ok, ["b", "b"]}, () -> linked(fun(C) ->
        {ok, S} = kylix_http2:open(C, "GET", "/big/64"), ok = kylix_http2:finish(S),
        R = kylix_stream:to_list(kylix_http2:body(S) ++ [{map, D -> binary:part(D, 0, 1)}, {take, 2}]), kylix_http2:cancel(S), _ = traced(), R end)},
    {"the certificate of the server", {{200, "hello s -"}, true, true}, fun() ->
        ok = certificates(),
        with(fun(Url) ->
            {ok, C} = kylix_http2:connect(Url, #{tls => #{cacertfile => "h2_cert.pem"}}), {ok, R} = kylix_http2:request(C, "GET", "/hello/s"), kylix_http2:close(C),
            Unknown = case kylix_http2:connect(Url, #{tls => [{cacerts, []}]}) of {error, {tls_alert, {unknown_ca, _}}} -> true; No -> No end,
            Other = case kylix_http2:connect(string:replace(Url, "localhost", "127.0.0.1"), #{tls => #{cacertfile => "h2_cert.pem"}}) of {error, {tls_alert, {bad_certificate, _}}} -> true; No2 -> No2 end,
            {{R.status, R.body}, Unknown, Other} end, #{tls => #{cert => "h2_cert.pem", key => "h2_key.pem"}}) end},
    {"no server, and one that does not speak HTTP/2", {{error, econnrefused}, {error, not_http2}, {error, not_http2}}, fun() ->
        {ok, L} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]), {ok, P} = inet:port(L), gen_tcp:close(L),
        {kylix_http2:connect(["http://127.0.0.1:", integer_to_list(P)]),
         raw(none, #{}, #{}, ["HTTP/1.1 400 Bad Request\r\n\r\n", lists:duplicate(20, $x)]),
         plain_tls()} end},
    {"a server that leaves: the last one ends, and the others may be asked again", {{ok, 200}, "end", {error, refused_stream}, {error, closed}}, () -> raw(fun(S, C) ->
        {ok, A} = kylix_http2:open(C, "GET", "/"), {ok, B} = kylix_http2:open(C, "GET", "/"),
        send(S, [cow_http2:goaway(1, no_error, <<>>), block(1, nofin, [{":status", "200"}])]),
        {ok, St, _} = kylix_http2:answer(A), R = kylix_http2:answer(B), N = kylix_http2:request(C, "GET", "/"),
        send(S, cow_http2:data(1, fin, "end")), {{ok, St}, text(A), R, N} end)},
    {"trailers, news before the answer, a frame of another version, a header many times", {200, "ab", #{"grpc-status" => "0"}, "1, 2"}, () -> raw(fun(S, C) ->
        {ok, A} = kylix_http2:open(C, "POST", "/"),
        send(S, [block(1, nofin, [{":status", "103"}]), <<3:24, 200:8, 0:8, 1:32, "xyz">>, block(1, nofin, [{":status", "200"}, {"x", "1"}, {"x", "2"}]),
            cow_http2:data(1, nofin, "a"), cow_http2:data(1, nofin, <<>>), cow_http2:data(1, nofin, "b"), block(1, fin, [{"grpc-status", "0"}])]),
        {ok, St, Hs} = kylix_http2:answer(A), {St, text(A), kylix_http2:trailers(A), Hs."x"} end)},
    {"a window that the server chose is given back as it is read, and not only when nothing is left", {given, none}, () ->
        {half_sent(#{initial_stream_window_size => 131072, stream_window_margin_size => 16384, stream_window_update_threshold => 114688}), half_sent(#{initial_stream_window_size => 131072})}},
    {"a window of ten bytes, and send that waits", [10, 5, 65521], () -> raw(fun(S, C) ->
        {ok, A} = kylix_http2:open(C, "POST", "/"), _ = heard(S, headers), Me = self(),
        spawn_link(fun() -> ok = kylix_http2:send(A, binary:copy("x", 65536)), Me ! first, ok = kylix_http2:send(A, binary:copy("y", 20)), Me ! second, timer:sleep(infinity) end),
        N1 = heard(S, data), receive first -> ok end, none = receive second -> early after 100 -> none end,
        send(S, cow_http2:window_update(1, 5)), N2 = heard(S, data), none = receive second -> early after 100 -> none end,
        send(S, [cow_http2:window_update(100), cow_http2:window_update(1, 65521)]), N3 = heard_all(S, 65521), receive second -> ok end, [N1, N2, N3] end, #{initial_window_size => 10})},
    {"one stream at a time", {none, "1", "2"}, () -> raw(fun(S, C) ->
        {ok, A} = kylix_http2:open(C, "GET", "/"), Me = self(),
        spawn_link(fun() -> {ok, B} = kylix_http2:open(C, "GET", "/"), Me ! opened, Me ! {b, text(B)} end),
        None = receive opened -> opened after 100 -> none end, ok = kylix_http2:finish(A),
        send(S, [block(1, nofin, [{":status", "200"}]), cow_http2:data(1, fin, "1")]), T = text(A),
        receive opened -> ok end, send(S, [block(3, nofin, [{":status", "200"}]), cow_http2:data(3, fin, "2")]),
        {None, T, receive {b, B} -> B end} end, #{max_concurrent_streams => 1})},
    {"what a server does wrong", [{error, enhance_your_calm}, {error, protocol_error}, {error, closed}], () -> [raw(fun(S, C) ->
        {ok, A} = kylix_http2:open(C, "GET", "/"), F === none ? gen_tcp:close(S) : send(S, F), kylix_http2:answer(A) end)
        || F <- [cow_http2:rst_stream(1, enhance_your_calm), cow_http2:data(7, nofin, "x"), none]]},
    {"a server that is quiet", {error, silent}, () -> raw(fun(_, C) -> kylix_http2:request(C, "GET", "/") end, #{}, #{ping => 100})},
    {"the end of who connected", closed, () -> with(fun(Url) ->
        Me = self(), {P, _} = spawn_monitor(fun() -> {ok, C} = kylix_http2:connect(Url), Me ! {c, C}, receive stop -> ok end end),
        C = receive {c, C0} -> C0 end, Ref = monitor(process, C), P ! stop, receive {'DOWN', Ref, _, _, {shutdown, Why}} -> Why after 2000 -> none end end)},
    {"a bad address", [true, true], () -> [try kylix_http2:connect(U) catch error:{bad_url, _} -> true end || U <- ["ftp://x", "x"]]}].

%% ---- A server by hand: the first frames, and then what the test wants

-spec raw(none | fun((gen_tcp:socket(), kylix_http2:connection()) -> R), map(), map(), none | iodata()) -> R | {error, atom() | tuple()} when R :: term().
raw(F, Settings ?= #{}, Options ?= #{}, First ?= none) ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    Me = self(),
    Pid = spawn_link(fun() ->
        {ok, S0} = gen_tcp:accept(L),
        {ok, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"} = gen_tcp:recv(S0, 24),
        ok = gen_tcp:send(S0, First === none ? cow_http2:settings(Settings) : First),
        _ = First === none andalso heard(S0, settings_ack),
        ok = gen_tcp:controlling_process(S0, Me), Me ! {socket, self(), S0}
    end),
    put(encoder, cow_hpack:init()),
    case kylix_http2:connect(["http://127.0.0.1:", integer_to_list(Port)], Options) of
        {ok, C} -> S = receive {socket, Pid, S1} -> S1 end, try F(S, C) after kylix_http2:close(C), gen_tcp:close(S), gen_tcp:close(L) end;
        Error -> Error
    end.

-spec send(gen_tcp:socket(), iodata()) -> ok.
send(S, Frames) -> ok = gen_tcp:send(S, Frames).
-spec block(pos_integer(), fin | nofin, [{binary(), binary()}]) -> iodata().
block(Id, IsFin, Headers) ->
    {Block, E} = cow_hpack:encode(Headers, get(encoder)), put(encoder, E),
    cow_http2:headers(Id, IsFin, Block).

%% A part of a window of 128 KB, less than the 64 KB of the connection, goes to a server that reads it: does the stream get more before it asks for the rest?
-spec half_sent(map()) -> given | none.
half_sent(Cowboy) -> with(fun(Url) ->
    #{port := Port} = uri_string:parse(iolist_to_binary(Url)),
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]), put(encoder, cow_hpack:init()),
    send(S, ["PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n", cow_http2:settings(#{}), block(1, nofin, [{":method", "POST"}, {":scheme", "http"}, {":authority", "localhost"}, {":path", "/size?fast"}])]),
    send(S, [cow_http2:data(1, nofin, binary:copy("a", 16384)) || _ <- lists:seq(1, 3)]),
    Is = more_for_one(S), gen_tcp:close(S), Is end, #{cowboy => Cowboy}).
-spec more_for_one(gen_tcp:socket()) -> given | none.
more_for_one(S) ->
    case gen_tcp:recv(S, 9, 700) of
        {ok, <<4:24, 8, _, 1:32>>} -> given;
        {ok, <<Size:24, _/binary>>} -> _ = Size > 0 andalso gen_tcp:recv(S, Size, 700), more_for_one(S);
        {error, _} -> none
    end.

%% The next frame of this kind: its size
-spec heard(gen_tcp:socket(), data | headers | settings_ack) -> non_neg_integer().
heard(S, Kind) ->
    {ok, <<Size:24, Type, Flags, _:32>>} = gen_tcp:recv(S, 9, 3000),
    _ = Size > 0 andalso gen_tcp:recv(S, Size, 3000),
    Is = case {Type, Flags band 1} of {0, _} -> data; {1, _} -> headers; {4, 1} -> settings_ack; _ -> other end,
    Is === Kind ? Size : heard(S, Kind).
-spec heard_all(gen_tcp:socket(), non_neg_integer()) -> 65521.
heard_all(_, 0) -> 65521;
heard_all(S, Left) -> heard_all(S, Left - heard(S, data)).

-spec plain_tls() -> {ok, kylix_http2:connection()} | {error, atom() | tuple()}.
plain_tls() ->
    {ok, L} = ssl:listen(0, [{certfile, "h2_cert.pem"}, {keyfile, "h2_key.pem"}, {ip, {127, 0, 0, 1}}]), {ok, {_, Port}} = ssl:sockname(L),
    spawn_link(fun() -> {ok, H} = ssl:transport_accept(L), _ = ssl:handshake(H), timer:sleep(infinity) end),
    kylix_http2:connect(["https://localhost:", integer_to_list(Port)], #{tls => #{cacertfile => "h2_cert.pem"}}).

%% One for localhost, that signs itself
-spec certificates() -> ok | {error, atom()}.
certificates() ->
    Hash = [{digest, sha256}, {key, {namedCurve, secp256r1}}],
    #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{
        server_chain => #{root => Hash, intermediates => [], peer => Hash ++ [{extensions, [{'Extension', {2, 5, 29, 17}, false, [{dNSName, ~s"localhost"}]}]}]},
        client_chain => #{root => Hash, intermediates => [], peer => Hash}}),
    {Kind, Key} = proplists:get_value(key, Server),
    ok = file:write_file("h2_key.pem", public_key:pem_encode([{Kind, Key, not_encrypted}])),
    file:write_file("h2_cert.pem", public_key:pem_encode([{'Certificate', D, not_encrypted} || D <- [proplists:get_value(cert, Server) | proplists:get_value(cacerts, Client)]])).
