%% The gRPC of Kylix with the ones of others, with Docker: the clients grpcurl (grpc-go) and grpc_cli (grpc in C++) with our
%% server, and our client with the server grpcbin (grpc-go).
-module(kylix_grpc_others).
-export([run/0]).

-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    {ok, Dir} = file:get_cwd(),
    {ok, S} = kylix_protobuf:load("shop.proto"),
    %% The image of grpc_cli does not have the files of Google.
    {ok, Text} = file:read_file("shop.proto"),
    ok = file:write_file("shop_alone.proto", [[L, $\n] || L <- Text.split("\n"), not L.contains("google")]),
    {ok, Port} = kylix_grpc:serve([{S, kylix_grpc_test}], #{port => 0, ip => {127, 0, 0, 1}, compress => true}),
    At = ~f"localhost:{{Port}}",
    Go = fun(Args) -> docker(Dir, "fullstorydev/grpcurl:latest", ["-plaintext", "-proto", "shop.proto"] ++ Args) end,
    Cpp = fun(Args) -> docker(Dir, "namely/grpc-cli:latest", ["call", "--protofiles=shop_alone.proto", "--proto_path=/w", At] ++ Args) end,
    Order = ~B|{"id": "-5", "items": [{"name": "chá", "many": 2, "price": 1.5}], "state": "PAID", "stock": {"a": 1}, "numbers": [0, 1, -1], "cash": "AP8=", "balance": -9, "eight": "-1", "weight": 0.5, "code": "18446744073709551615"}|,
    Checks = server(Go, Cpp, At, Order) ++ client(),
    Failed = [io:format("  FAILED ~ts: ~0tp~n", [Name, Got]) || {Name, Is, Got} <- Checks, not Is],
    io:format("grpc with others: ~w of ~w passed~n", [length(Checks) - length(Failed), length(Checks)]),
    halt(length(Failed)).

-spec docker(charlist(), charlist(), [charlist()]) -> binary().
docker(Dir, Image, Args) ->
    P = open_port({spawn_executable, os:find_executable(~s"docker")}, [{args, ["run", "--rm", "--network", "host", "-v", ~f"{{Dir}}:/w:ro", "-w", "/w", Image] ++ Args}, exit_status, stderr_to_stdout, binary]),
    out(P, []).
-spec out(port(), iodata()) -> binary().
out(P, L) -> receive {P, {data, D}} -> out(P, [L, D]); {P, {exit_status, _}} -> iolist_to_binary(L) after 60000 -> "no answer" end.

-spec has(charlist(), binary(), [binary()]) -> {charlist(), boolean(), binary()}.
has(Name, Text, Parts) -> {Name, lists:all(P -> binary:match(Text, P) =/= nomatch, Parts), Text}.

-spec server(fun(([charlist()]) -> binary()), fun(([charlist()]) -> binary()), binary(), binary()) -> [{charlist(), boolean(), binary()}].
server(Go, Cpp, At, Order) ->
    Placed = Go(["-d", Order, At, "shop.v1.Shop/PlaceOrder"]),
    [
    {"Go: a call with each type", json:decode(Placed) =:= json:decode(Order), Placed},
    has("Go: metadata", Go(["-v", "-H", "x-who: bia", "-d", "{\"id\": 1}", At, "shop.v1.Shop/Find"]), ["\"note\": \"bia\"", "x-from: shop", "x-raw-bin: AP8"]),
    has("Go: an error", Go(["-d", "{\"id\": 99}", At, "shop.v1.Shop/Find"]), ["NotFound", "não há 100% 99"]),
    has("Go: unimplemented", Go(["-d", "{}", At, "shop.v1.Shop/Forgotten"]), ["Unimplemented"]),
    has("Go: the deadline", Go(["-max-time", "1", "-d", "{\"id\": 3}", At, "shop.v1.Shop/Find"]), ["DeadlineExceeded"]),
    has("Go: many from the server", Go(["-d", "{\"id\": 3}", At, "shop.v1.Shop/Watch"]), ["\"x\"", "\"xx\"", "\"xxx\""]),
    has("Go: many from the client", Go(["-d", "{\"id\": 3} {\"id\": 4} {\"id\": 5}", At, "shop.v1.Shop/Sum"]), ["\"id\": \"12\""]),
    has("Go: many both ways", Go(["-d", "{\"text\": \"a\"} {\"text\": \"b\"}", At, "shop.v1.Shop/Talk"]), ["a\\u003e", "b\\u003e"]),
    has("C++: a call", Cpp(["shop.v1.Shop.PlaceOrder", "id: 7 state: PAID items { name: 'x' many: 2 } stock { key: 'a' value: 1 }"]), ["id: 7", "state: PAID", "many: 2", "key: \"a\""]),
    has("C++: many from the server", Cpp(["shop.v1.Shop.Watch", "id: 3"]), ["\"x\"", "\"xxx\""]),
    has("C++: an error", Cpp(["shop.v1.Shop.Find", "id: 99"]), ["99"])].

-spec client() -> [{charlist() | iodata(), boolean(), tuple() | map() | binary()}].
client() ->
    {ok, S} = kylix_protobuf:schema("""
        syntax = "proto2";
        package hello;
        service HelloService {
          rpc SayHello(HelloRequest) returns (HelloResponse);
          rpc LotsOfReplies(HelloRequest) returns (stream HelloResponse);
          rpc LotsOfGreetings(stream HelloRequest) returns (HelloResponse);
          rpc BidiHello(stream HelloRequest) returns (stream HelloResponse);
        }
        message HelloRequest { optional string greeting = 1; }
        message HelloResponse { required string reply = 1; }
        """),
    {ok, B} = kylix_protobuf:schema("""
        syntax = "proto3";
        package grpcbin;
        service GRPCBin { rpc SpecificError(SpecificErrorRequest) returns (EmptyMessage); rpc HeadersUnary(EmptyMessage) returns (HeadersMessage); }
        message EmptyMessage {}
        message SpecificErrorRequest { uint32 code = 1; string reason = 2; }
        message HeadersMessage { message Values { repeated string values = 1; } map<string, Values> Metadata = 1; }
        """),
    Id = string:trim(os:cmd(~s"docker run -d --rm -p 127.0.0.1::9000 moul/grpcbin:latest")),
    try
        [_, Port] = string:split(string:trim(os:cmd(~s"docker port " ++ Id ++ ~s" 9000/tcp")), ~s":"),
        C = connected(["http://127.0.0.1:", Port], S, 50),
        Hello = fun(Name, Greetings) ->
            {ok, Call} = kylix_grpc:open(C, <<"hello.HelloService/", Name/binary>>, #{}),
            [ok = kylix_grpc:send(Call, #{greeting => G}) || G <- Greetings], kylix_grpc:finish(Call),
            kylix_stream:to_list(kylix_grpc:messages(Call))
        end,
        Say = kylix_grpc:call(C, "hello.HelloService/SayHello", #{greeting => "Kylix"}),
        Zipped = kylix_grpc:call(C, "hello.HelloService/SayHello", #{greeting => binary:copy("k", 5000)}, #{compress => true}),
        Headers = kylix_grpc:call(C#{schema := B}, "grpcbin.GRPCBin/HeadersUnary", #{}, #{metadata => #{"x-a" => "1"}}),
        Error = kylix_grpc:call(C#{schema := B}, "grpcbin.GRPCBin/SpecificError", #{code => 9, reason => "não"}),
        [{"grpcbin: a call", Say =:= {ok, #{reply => "hello Kylix"}}, Say},
         {"grpcbin: gzip", element(1, Zipped) =:= ok orelse element(1, element(2, Zipped)) =:= unimplemented, Zipped},
         {"grpcbin: metadata", case Headers of {ok, #{'Metadata' := #{"x-a" := #{values := ["1"]}}}} -> true; _ -> false end, Headers},
         {"grpcbin: an error", Error =:= {error, {failed_precondition, "não"}}, Error}]
        ++ [{["grpcbin: ", N], case R of {ok, [#{reply := _} | _] = L} -> length(L) >= Least; _ -> false end, R}
            || {N, Gs, Least} <- [{"LotsOfReplies", ["a"], 2}, {"LotsOfGreetings", ["a", "b"], 1}, {"BidiHello", ["a", "b"], 2}], R <- [Hello(N, Gs)]]
    after os:cmd(~s"docker kill " ++ Id) end.

-spec connected(iodata(), kylix_protobuf:schema(), non_neg_integer()) -> kylix_grpc:client().
connected(Url, S, N) ->
    case kylix_grpc:connect(Url, S) of
        {ok, C} -> C;
        _ when N > 0 -> timer:sleep(200), connected(Url, S, N - 1)
    end.
