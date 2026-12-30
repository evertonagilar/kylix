%% kylix_rpc with the clients that people have: curl (C) for the calls and the topics, and websocat (Rust) for the WebSocket.
%% With Docker, for websocat.
-module(kylix_rpc_others).
-export([run/0]).

-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    {ok, Port} = kylix_rpc_test:serve(0),
    P = integer_to_list(Port),
    Curl = fun(Args) -> program(~s"curl", ["-s", "-m", "5" | Args], "") end,
    Post = fun(Body) -> Curl(["-H", "Content-Type: application/json", "-d", Body, ~f"http://127.0.0.1:{{P}}/rpc"]) end,
    Line = fun(Text) -> program(~s"docker", ["run", "--rm", "-i", "--network", "host", "ghcr.io/vi/websocat:latest", "--no-close", "-t", ~f"ws://127.0.0.1:{{P}}/rpc"], Text) end,
    Checks = [
        has("curl: a call", Post(~B|{"jsonrpc":"2.0","id":1,"method":"subtract","params":[42,23]}|), [~B|"result":19|]),
        has("curl: who calls", Curl(["-H", "Authorization: Bearer bia", "-d", ~B|{"jsonrpc":"2.0","id":1,"method":"who"}|, ~f"http://127.0.0.1:{{P}}/rpc"]), [~B|"result":"bia"|]),
        has("curl: an error", Post(~B|{"jsonrpc":"2.0","id":1,"method":"none"}|), ["-32601"]),
        has("curl: a topic", Curl(["-N", ~f"http://127.0.0.1:{{P}}/topics/count?to=3"]), [~B|data: {"n":1}|, ~B|data: {"n":3}|]),
        has("websocat: calls and a topic", Line("""
            {"jsonrpc":"2.0","id":1,"method":"sum","params":[1,2,3]}
            {"jsonrpc":"2.0","id":2,"method":"subscribe","params":{"topic":"count"}}

            """), [~B|"result":6|, ~B|"n":1|, ~B|"n":3|, ~B|"method":"end"|])],
    Failed = [io:format("  FAILED ~ts: ~ts~n", [Name, Got]) || {Name, Is, Got} <- Checks, not Is],
    io:format("rpc with others: ~w of ~w passed~n", [length(Checks) - length(Failed), length(Checks)]),
    halt(length(Failed)).

-spec has(charlist(), binary(), [binary()]) -> {charlist(), boolean(), binary()}.
has(Name, Text, Parts) -> {Name, lists:all(P -> binary:match(Text, P) =/= nomatch, Parts), Text}.

%% What it writes, until it ends or is quiet for two seconds
-spec program(charlist(), [binary()], binary()) -> binary().
program(Name, Args, Input) ->
    P = open_port({spawn_executable, os:find_executable(Name)}, [{args, Args}, exit_status, stderr_to_stdout, binary]),
    Input =:= "" orelse port_command(P, Input),
    (fun Out(L) -> receive {P, {data, D}} -> Out([L, D]); {P, {exit_status, _}} -> iolist_to_binary(L) after 2000 -> catch port_close(P), iolist_to_binary(L) end end)([]).
