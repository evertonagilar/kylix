%% The network in numbers: the same 100 bytes, there and back, by HTTP/1.1, HTTP/2, WebSocket and gRPC, with and without TLS.
%% The server is another program: its CPU and memory are read from /proc. The clients are always of this one.
%%
%%     erl -s kylix_netbench run [Seconds of each case] < one line for each server: NAME PATH-OF-ERL
-module(kylix_netbench).
-route({"/echo", [post], echo}).
-route({"/line", [socket], line}).
-route({"/slow", [get], slow}).
-export([run/0, run/1, only/1, server/1, echo/1, line/1, say/1, slow/1]).

-define(CLIENTS, 50).
-define(DATA, "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789").

-spec echo(request()) -> response().
echo(Req) -> Req.body().
-spec line(request()) -> {ok, none}.
line(_) -> {ok, none}.
-spec 'line.binary'(binary(), none) -> {send, {binary, binary()}, none}.
line.binary(B, S) -> {send, {binary, B}, S}.
%% For the client that does not read
-spec slow(request()) -> response().
slow(_) -> {stream, [{unfold, fun(0) -> done; (N) -> {binary:copy("x", 65536), N - 1} end, 1600}]}.
-spec say(T) -> T when T :: term().
say(Message) -> Message.

-spec schema() -> kylix_protobuf:schema().
schema() -> {ok, S} = kylix_protobuf:schema("syntax = \"proto3\"; message M { bytes data = 1; } service Bench { rpc Say(M) returns (M); }"), S.

%% The program that is measured
-spec server([atom() | charlist()]) -> ok.
server([Port]) ->
    logger:set_primary_config(level, none),
    P = list_to_integer(atom_to_list(Port)),
    Tls = #{cert => "h2_cert.pem", key => "h2_key.pem"},
    {ok, _} = kylix_flash:run(?MODULE, #{port => P, name => a, origins => any, cowboy => #{max_keepalive => infinity}}),
    {ok, _} = kylix_flash:run(?MODULE, #{port => P + 1, name => b, origins => any, tls => Tls, cowboy => #{max_keepalive => infinity}}),
    {ok, _} = kylix_grpc:serve([{schema(), ?MODULE}], #{port => P + 2, name => c}),
    {ok, _} = kylix_grpc:serve([{schema(), ?MODULE}], #{port => P + 3, name => d, tls => Tls}),
    io:format("ready ~s~n", [os:getpid()]).

-spec run() -> no_return().
run() -> run([~s"5"]).
-spec run([atom() | charlist()]) -> no_return().
run([Seconds]) ->
    %% A client that fails ends everything.
    process_flag(trap_exit, false),
    logger:set_primary_config(level, none),
    [application:ensure_all_started(A) || A <- [ssl, crypto]],
    ok = kylix_http2_test:certificates(),
    Time = 1000 * (is_atom(Seconds) ? list_to_integer(atom_to_list(Seconds)) : list_to_integer(Seconds)),
    [measure(S, Time) || S <- servers()],
    halt().

%% One case, for so many seconds, with a server that is already there: for who looks into it
-spec only([atom() | charlist()]) -> no_return().
only([Case, Seconds, Port]) ->
    {_, F} = lists:nth(list_to_integer(atom_to_list(Case)), cases(list_to_integer(atom_to_list(Port)))),
    {Times, _Counts} = load(F, 1000 * list_to_integer(atom_to_list(Seconds))),
    io:format("~w calls/s~n", [length(Times) div list_to_integer(atom_to_list(Seconds))]), halt().

-spec servers() -> [{charlist(), charlist(), [charlist()]}].
servers() -> case io:get_line("") of eof -> []; L -> case string:lexemes(L, " \n".to_charlist()) of [Name, Erl | Extra] -> [{Name, Erl, Extra} | servers()]; _ -> servers() end end.

-spec measure({charlist(), charlist(), [charlist()]}, pos_integer()) -> ok.
measure({Name, Erl, ExtraArgs}, Time) ->
    Port = 21000,
    P = open_port({spawn_executable, Erl}, [{args, ExtraArgs ++ ["-noinput", "-s", "kylix_netbench", "server", integer_to_list(Port)]}, {line, 200}, exit_status]),
    Pid = receive {P, {data, {eol, ~s"ready " ++ X}}} -> X after 60000 -> exit(no_server) end,
    try
        io:format("~n~ts: when it starts, ~.1f MB~n", [Name, pss(Pid)]),
        io:format("~-20ts ~10ts ~9ts ~9ts ~9ts ~11ts ~9ts ~8ts ~11ts~n", ["", "calls/s", "p50 ms", "p95 ms", "p99 ms", "CPU us/call", "PSS MB", "Jain", "min/max"]),
        [begin
            _ = load(F, 500),
            C0 = cpu(Pid),
            {Times, Counts} = load(F, Time),
            Cpu = cpu(Pid) - C0,
            Sorted = list_to_tuple(lists:sort(Times)), N = tuple_size(Sorted),
            At = fun(Part) -> element(max(1, ceil(N * Part)), Sorted) / 1000 end,
            Jain = jain_fairness(Counts),
            MinC = lists:min(Counts),
            MaxC = lists:max(Counts),
            io:format("~-20ts ~10w ~9.2f ~9.2f ~9.2f ~11.1f ~9.1f ~8.4f ~4w/~-6w~n", [What, N * 1000 div Time, At(0.5), At(0.95), At(0.99), Cpu * 10000 / N, pss(Pid), Jain, MinC, MaxC])
        end || {What, F} <- cases(Port)],
        lazy(Pid, Port)
    after
        os:cmd(~s"kill " ++ Pid),
        receive {P, {exit_status, _}} -> ok after 5000 -> ok end
    end.

-spec jain_fairness([non_neg_integer()]) -> float().
jain_fairness([]) -> 0.0;
jain_fairness(Counts) ->
    N = length(Counts),
    Sum = lists:sum(Counts),
    SumSq = lists:sum([C * C || C <- Counts]),
    SumSq =:= 0 ? 0.0 : (Sum * Sum) / (N * SumSq).

%% Hundredths of a second of CPU, and MB
-spec cpu(charlist()) -> non_neg_integer().
cpu(Pid) -> {ok, B} = file:read_file(iolist_to_binary(["/proc/", Pid, "/stat"])), [_, After] = string:split(B, ") ", trailing), L = binary:split(After, " ", [global]), binary_to_integer(lists:nth(12, L)) + binary_to_integer(lists:nth(13, L)).
-spec pss(charlist()) -> float().
pss(Pid) -> {ok, B} = file:read_file(iolist_to_binary(["/proc/", Pid, "/smaps_rollup"])), {match, [N]} = re:run(B, "\nPss: *(\\d+)", [{capture, all_but_first, binary}]), binary_to_integer(N) / 1024.

%% All the clients at the same time: how long each call took, in us. F opens and gives the function that calls.
-spec load(fun(() -> fun(() -> ok)), pos_integer()) -> {[non_neg_integer()], [non_neg_integer()]}.
load(F, Time) ->
    Me = self(),
    Pids = [spawn_link(fun() -> Call = F(), Me ! {self(), open}, receive go -> ok end, Me ! {self(), calls(Call, erlang:monotonic_time(millisecond) + Time, [])} end) || _ <- lists:seq(1, ?CLIENTS)],
    [receive {Pid, open} -> ok end || Pid <- Pids],
    [Pid ! go || Pid <- Pids],
    Lists = [receive {Pid, L} -> L end || Pid <- Pids],
    {lists:append(Lists), [length(L) || L <- Lists]}.

-spec calls(fun(() -> ok), integer(), [non_neg_integer()]) -> [non_neg_integer()].
calls(Call, End, L) ->
    T = erlang:monotonic_time(microsecond),
    Call(),
    Now = erlang:monotonic_time(microsecond),
    Now div 1000 >= End ? [Now - T | L] : calls(Call, End, [Now - T | L]).

-spec cases(inet:port_number()) -> [{charlist(), fun(() -> fun(() -> ok))}].
cases(Port) ->
    Ca = #{tls => #{cacertfile => "h2_cert.pem"}},
    Url = fun(S, N) -> [S, "://localhost:", integer_to_list(Port + N)] end,
    One = fun(Key, Open) -> fun() -> _ = Key, Open() end end,
    [{"HTTP/1.1", fun() -> http1(plain(Port)) end}, {"HTTP/1.1 TLS", fun() -> http1(secure(Port + 1)) end},
     {"HTTP/2", One(a, fun() -> http2(Url("http", 0), #{}) end)}, {"HTTP/2 TLS", One(b, fun() -> http2(Url("https", 1), Ca) end)},
     {"WebSocket", fun() -> socket(plain(Port)) end}, {"WebSocket TLS", fun() -> socket(secure(Port + 1)) end},
     {"gRPC", fun() -> grpc(Url("http", 2), #{}) end}, {"gRPC TLS", fun() -> grpc(Url("https", 3), Ca) end}].

-spec plain(inet:port_number()) -> {gen_tcp, gen_tcp:socket()}.
plain(Port) -> {ok, S} = gen_tcp:connect("localhost".to_charlist(), Port, [binary, {active, false}, {nodelay, true}]), {gen_tcp, S}.
-spec secure(inet:port_number()) -> {ssl, ssl:sslsocket()}.
secure(Port) -> {ok, S} = ssl:connect("localhost".to_charlist(), Port, [binary, {active, false}, {nodelay, true}, {cacertfile, "h2_cert.pem"}]), {ssl, S}.

-spec http1({gen_tcp | ssl, gen_tcp:socket() | ssl:sslsocket()}) -> fun(() -> ok).
http1({M, S}) ->
    Request = ["POST /echo HTTP/1.1\r\nHost: localhost\r\nContent-Length: 100\r\n\r\n", ?DATA],
    fun() -> ok = M:send(S, Request), until_data(M, S, "") end.
-spec until_data(gen_tcp | ssl, gen_tcp:socket() | ssl:sslsocket(), binary()) -> ok.
until_data(M, S, B) ->
    {ok, D} = M:recv(S, 0, 5000), All = <<B/binary, D/binary>>,
    case binary:split(All, "\r\n\r\n") of [<<"HTTP/1.1 200", _/binary>>, ?DATA] -> ok; _ -> until_data(M, S, All) end.

-spec http2(iodata(), map()) -> fun(() -> ok).
http2(Url, Options) ->
    {ok, C} = kylix_http2:connect(Url, Options),
    fun() -> {ok, #{status := 200, body := ?DATA}} = kylix_http2:request(C, "POST", "/echo", [], ?DATA) end.

-spec socket({gen_tcp | ssl, gen_tcp:socket() | ssl:sslsocket()}) -> fun(() -> ok).
socket({M, S}) ->
    ok = M:send(S, "GET /line HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n"),
    {ok, <<"HTTP/1.1 101", _/binary>>} = M:recv(S, 0, 5000),
    Frame = <<1:1, 0:3, 2:4, 1:1, 100:7, 0:32, ?DATA/binary>>,
    fun() -> ok = M:send(S, Frame), {ok, <<_:2/binary, Back/binary>>} = M:recv(S, 102, 5000), Back = ?DATA end.

-spec grpc(iodata(), map()) -> fun(() -> ok).
grpc(Url, Options) ->
    {ok, C} = kylix_grpc:connect(Url, schema(), Options),
    fun() -> {ok, #{data := ?DATA}} = kylix_grpc:call(C, "Bench/Say", #{data => ?DATA}) end.

%% 20 clients ask for 100 MB each and do not read
-spec lazy(charlist(), inet:port_number()) -> ok.
lazy(Pid, Port) ->
    Before = pss(Pid),
    L = [begin {_, S} = plain(Port), ok = gen_tcp:send(S, "GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n"), S end || _ <- lists:seq(1, 20)],
    timer:sleep(2000),
    After = pss(Pid),
    %% And it goes on for the others
    {Times0, Counts0} = load(fun() -> http1(plain(Port)) end, 1000),
    Times = lists:sort(Times0),
    io:format("20 clients that do not read 100 MB: ~.1f MB, and it was ~.1f; for the others p99 is ~.2f ms, Jain ~.4f~n",
        [After, Before, lists:nth(ceil(length(Times) * 0.99), Times) / 1000, jain_fairness(Counts0)]),
    [gen_tcp:close(S) || S <- L].
