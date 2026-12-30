%% The conformance of WebSocket, by Autobahn, with Docker: its client with our server, and its server with our client.
%% Not in `make test`: each half takes some seven minutes, nearly all of Autobahn itself. For one of them: run server, or run client.
-module(kylix_autobahn).
-route({"/", [socket], echo}).
-export([run/0, run/1, echo/1, turn/1]).

-spec echo(request()) -> {ok, none}.
echo(_) -> {ok, none}.
-spec 'echo.text'(binary(), none) -> {send, binary(), none}.
echo.text(T, S) -> {send, T, S}.
-spec 'echo.binary'(binary(), none) -> {send, {binary, binary()}, none}.
echo.binary(B, S) -> {send, {binary, B}, S}.

-spec turn(map()) -> {ok, pid()}.
turn(#{args := Pid}) -> {ok, Pid}.
-spec 'turn.text'(binary(), pid()) -> {send, binary(), pid()}.
turn.text(T, Pid) -> Pid ! {text, T}, {send, T, Pid}.
-spec 'turn.binary'(binary(), pid()) -> {send, {binary, binary()}, pid()}.
turn.binary(B, Pid) -> {send, {binary, B}, Pid}.
-spec 'turn.close'(atom() | tuple(), pid()) -> over.
turn.close(_, Pid) -> Pid ! over.

-spec run() -> no_return().
run() -> run([server, client]).
-spec run([server | client]) -> no_return().
run(Sides) ->
    logger:set_primary_config(level, none),
    {ok, Dir} = file:get_cwd(),
    ok = filelib:ensure_path("autobahn"),
    Bad = lists:sum([case Side of server -> server(Dir); client -> client(Dir) end || Side <- Sides]),
    halt(min(Bad, 1)).

-spec server(charlist()) -> non_neg_integer().
server(Dir) ->
    {ok, Port} = kylix_flash:run(?MODULE, #{port => 0, ip => {127, 0, 0, 1}, compress => true, max_message => 33554432, origins => any}),
    ok = file:write_file("autobahn/client.json", json:encode(#{outdir => "/w/server", servers => [#{agent => "server", url => ~f"ws://127.0.0.1:{{Port}}/"}], cases => ["*"], 'exclude-cases' => [], 'exclude-agent-cases' => #{}})),
    _ = os:cmd(docker(Dir, "--rm", "fuzzingclient", "client.json")),
    counted("server").

-spec client(charlist()) -> non_neg_integer().
client(Dir) ->
    ok = file:write_file("autobahn/server.json", json:encode(#{outdir => "/w/client", url => "ws://127.0.0.1:19001", cases => ["*"], 'exclude-cases' => [], 'exclude-agent-cases' => #{}})),
    Id = string:trim(os:cmd(docker(Dir, "-d --rm", "fuzzingserver", "server.json"))),
    try
        N = binary_to_integer(count(100)),
        [visit(~f"/runCase?case={{I}}&agent=client") || I <- lists:seq(1, N)],
        visit("/updateReports?agent=client")
    after os:cmd(~s"docker kill " ++ Id) end,
    counted("client").

-spec docker(charlist(), charlist(), charlist(), charlist()) -> charlist().
docker(Dir, How, Mode, File) ->
    ["docker run ", How, " --network host -u ", string:trim(os:cmd(~s"id -u")), " -v ", Dir, "/autobahn:/w crossbario/autobahn-testsuite:latest wstest -m ", Mode, " -s /w/", File].unicode:characters_to_list().

-spec count(non_neg_integer()) -> binary().
count(Tries) ->
    case kylix_flash:connect("ws://127.0.0.1:19001/getCaseCount", fun ?MODULE:turn/1, #{args => self()}) of
        {ok, _} -> receive {text, T} -> receive over -> T end end;
        _ when Tries > 0 -> timer:sleep(200), count(Tries - 1)
    end.

-spec visit(charlist()) -> ok.
visit(Path) ->
    {ok, _} = kylix_flash:connect(["ws://127.0.0.1:19001", Path], fun ?MODULE:turn/1, #{args => self(), compress => true, max_message => 33554432}),
    (fun Wait() -> receive over -> ok; _ -> Wait() after 120000 -> io:format("~ts did not end~n", [Path]) end end)().

%% Each case: OK, NON-STRICT (allowed, and there is a better way), INFORMATIONAL (no right answer), or a failure
-spec counted(charlist()) -> non_neg_integer().
counted(Side) ->
    {ok, Text} = file:read_file(["autobahn/", Side, "/index.json"]),
    [Cases] = maps:values(json:decode(Text)),
    Of = maps:groups_from_list(fun({_, #{"behavior" := B, "behaviorClose" := C}}) -> B =:= "OK" ? C : B end, maps:to_list(Cases)),
    io:format("autobahn, ~ts: ~ts~n", [Side, lists:join(", ", [io_lib:format("~w ~ts", [length(L), B]) || B := L <- Of])]),
    Bad = [{B, N, D?."remoteCloseCode"} || B := L <- maps:without(["OK", "NON-STRICT", "INFORMATIONAL"], Of), {N, D} <- L],
    [io:format("  ~ts ~ts ~p~n", [N, B, D]) || {B, N, D} <- lists:sublist(Bad, 40)],
    [io:format("  not strict: ~ts~n", [N]) || {N, _} <- maps:get("NON-STRICT", Of, [])],
    length(Bad).
