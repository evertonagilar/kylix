%% kylix_rpc: the examples of the specification of JSON-RPC 2.0, the topics, what is not valid, and who gives up. By
%% kylix_flash:request/5, by HTTP and by WebSocket. On Kylix and on the official Erlang. With clients of others:
%% make test-rpc-others.
-module(kylix_rpc_test).
-export([run/0, serve/1, subtract/1, item/1, ear/1]).

-type item() :: #{name := binary(), many => 1..10}.

-spec subtract([number()] | #{binary() => number()}) -> number().
subtract([A, B]) -> A - B;
subtract(#{"minuend" := A, "subtrahend" := B}) -> A - B.
-spec item(map()) -> item().
item(P) -> P as item().

-spec interface() -> map().
interface() -> #{
    timeout => 300,
    max_connections => 3,
    auth => fun(Req) -> case Req.header("authorization") of "Bearer no" -> {401, "no"}; undefined -> {ok, nobody}; <<"Bearer ", W/binary>> -> {ok, W} end end,
    methods => #{
        "subtract" => fun ?MODULE:subtract/1, "item" => fun ?MODULE:item/1,
        "sum" => fun(L) -> lists:sum(L) end, "get_data" => fun(_) -> ["hello", 5] end, "update" => fun(L) -> trace({update, L}), null end,
        "who" => fun(_, W) -> W end, "fails" => fun(_) -> error(secret) end, "no" => fun(_) -> {error, 7, "não", #{a => 1}} end,
        "slow" => fun([Ms]) -> trace({slow, self()}), timer:sleep(Ms), Ms end, "pid" => fun(_) -> self() end},
    topics => #{
        "count" => fun(P) -> {N, _} = string:to_integer(P?."to" ?? "3"), [{list, lists:seq(1, N)}, {map, fun(I) -> #{n => I} end}] end,
        "ticks" => fun(_) -> trace({ticks, self()}), [{every, 20}] end, "breaks" => fun(_) -> [{unfold, fun(2) -> error(oops); (N) -> {N, N + 1} end, 1}] end,
        "closed" => fun(_) -> {error, 1, "closed"} end}}.

-spec trace(tuple()) -> ok | {trace, tuple()}.
trace(What) -> case whereis(rpc_test) of undefined -> ok; Pid -> Pid ! {trace, What} end.
-spec traces(timeout()) -> [tuple()].
traces(Ms) -> receive {trace, W} -> [W | traces(Ms)] after Ms -> [] end.

%% For the programs of make test-rpc-others
-spec serve(inet:port_number()) -> {ok, inet:port_number()}.
serve(Port) -> kylix_rpc:run((interface()).without([max_connections]), #{port => Port, ip => {127, 0, 0, 1}, origins => any}).

-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    register(rpc_test, self()),
    {ok, _} = application:ensure_all_started(inets),
    Tests = tests() ++ sockets(),
    Failed = [begin io:format("  FAILED ~ts: ~tp~n    and not ~tp~n", [Name, Got, Want]), Name end || {Name, Want, F} <- Tests, Got <- [try F() catch C:R:St -> {C, R, St} end], Got !== Want],
    io:format("rpc: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(length(Failed)).

-spec with(fun((inet:port_number()) -> R)) -> R when R :: term().
with(F) -> {ok, Port} = kylix_rpc:run(interface(), #{port => 0, ip => {127, 0, 0, 1}, origins => any}), try F(Port) after kylix_rpc:stop() end.

-spec post(inet:port_number(), iodata(), [{charlist(), charlist()}]) -> {pos_integer(), map() | list() | binary()}.
post(Port, Body, More ?= []) ->
    {ok, {{_, Status, _}, _, Answer}} = httpc:request(post, {~f"http://127.0.0.1:{{Port}}/rpc", More, ~s"application/json", iolist_to_binary(Body)}, [], [{body_format, binary}]),
    {Status, try json:decode(Answer) catch error:_ -> Answer end}.
-spec get(inet:port_number(), binary()) -> {pos_integer(), binary()}.
get(Port, Path) -> {ok, {{_, Status, _}, _, Answer}} = httpc:request(get, {~f"http://127.0.0.1:{{Port}}{{Path}}", []}, [], [{body_format, binary}]), {Status, Answer}.

-spec ok(integer() | binary() | null, integer() | binary() | boolean() | list()) -> map().
ok(Id, V) -> #{"jsonrpc" => "2.0", "id" => Id, "result" => V}.
%% Without the text, that is for people
-spec bad(integer() | binary() | null, integer()) -> {integer() | binary() | null, integer()}.
bad(Id, Code) -> {Id, Code}.
-spec short(T) -> T | {integer() | binary() | null, integer()} | list() when T :: term().
short(#{"id" := Id, "error" := #{"code" := C}}) -> {Id, C};
short(L) when is_list(L) -> lists:map(fun short/1, L);
short(X) -> X.

-spec tests() -> [{charlist(), list() | tuple(), fun(() -> list() | tuple())}].
tests() -> [
    {"the examples of the specification", [
        {200, ok(1, 19)}, {200, ok(2, -19)}, {200, ok(3, 19)}, {204, ""}, {200, bad("1", -32601)}, {200, bad(null, -32700)}, {200, bad(null, -32600)}, {200, bad(null, -32700)}, {200, bad(null, -32600)},
        {200, [bad(null, -32600), bad(null, -32600)]}, {200, [ok("1", 7), ok("2", 19), bad(null, -32600), bad("5", -32601), ok("9", ["hello", 5])]}, {204, ""}, [{update, [1, 2, 3]}, {update, [7]}]],
        () -> with(fun(Port) ->
            Answers = [begin {St, A} = post(Port, T), {St, short(A)} end || T <- [
                ~B|{"jsonrpc": "2.0", "method": "subtract", "params": [42, 23], "id": 1}|, ~B|{"jsonrpc": "2.0", "method": "subtract", "params": [23, 42], "id": 2}|,
                ~B|{"jsonrpc": "2.0", "method": "subtract", "params": {"subtrahend": 23, "minuend": 42}, "id": 3}|, ~B|{"jsonrpc": "2.0", "method": "update", "params": [1,2,3]}|,
                ~B|{"jsonrpc": "2.0", "method": "foobar", "id": "1"}|, ~B|{"jsonrpc": "2.0", "method": "foobar, "params": "bar", "baz]|, ~B|{"jsonrpc": "2.0", "method": 1, "params": "bar"}|,
                ~B|[{"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"}, {"jsonrpc": "2.0", "method"|, ~B|[]|, ~B|[1, 2]|,
                ~B|[{"jsonrpc": "2.0", "method": "sum", "params": [1,2,4], "id": "1"}, {"jsonrpc": "2.0", "method": "update", "params": [7]}, {"jsonrpc": "2.0", "method": "subtract", "params": [42,23], "id": "2"}, {"foo": "boo"}, {"jsonrpc": "2.0", "method": "foo.get", "params": {"name": "myself"}, "id": "5"}, {"jsonrpc": "2.0", "method": "get_data", "id": "9"}]|,
                ~B|[{"jsonrpc": "2.0", "method": "sum", "params": [1,2,4]}, {"jsonrpc": "2.0", "method": "nothing", "params": [7]}]|]],
            Answers ++ [traces(50)] end)},
    {"errors, and nothing of the inside goes out", [{200, {1, -32603}}, {200, #{"code" => 7, "message" => "não", "data" => #{"a" => 1}}}, {200, {1, -32602}}, {200, {1, -32000}}, {200, {1, -32603}}, true], () -> with(fun(Port) ->
        P = fun(M, Ps) -> post(Port, json:encode(#{jsonrpc => "2.0", id => 1, method => M, params => Ps})) end,
        {A1, A} = P("fails", []), {B1, #{"error" := B}} = P("no", []),
        [{A1, short(A)}, {B1, B}] ++ [begin {St, X} = P(M, Ps), {St, short(X)} end || {M, Ps} <- [{"subtract", [1]}, {"slow", [2000]}, {"pid", []}]] ++ [binary:match(iolist_to_binary(json:encode(A)), "secret") =:= nomatch] end)},
    {"a value of the wrong type says where", {-32602, #{"path" => ["many"], "type" => "1..10"}}, () -> with(fun(Port) ->
        {200, #{"error" := #{"code" := C, "data" := D}}} = post(Port, ~B|{"jsonrpc":"2.0","id":1,"method":"item","params":{"name":"a","many":99}}|), {C, D} end)},
    {"who calls", [{200, ok(1, "ana")}, {401, "no"}], () -> with(fun(Port) ->
        [post(Port, ~B|{"jsonrpc":"2.0","id":1,"method":"who"}|, [{~s"authorization", binary_to_list(~f"Bearer {{W}}")}]) || W <- ["ana", "no"]] end)},
    {"a topic for a browser", [{200, ~B|data: {"n":1}|}, {404, "no such topic"}, {400, "closed"}, 0], () -> with(fun(Port) ->
        {200, Es} = get(Port, "/topics/count?to=2"), [First | _] = binary:split(Es, "\n"),
        Atoms = erlang:system_info(atom_count), _ = [post(Port, json:encode(#{jsonrpc => "2.0", id => 1, method => ~f"never{{N}}", params => #{~f"key{{N}}" => N}})) || N <- lists:seq(1, 50)],
        [{200, First}, get(Port, "/topics/never"), get(Port, "/topics/closed"), erlang:system_info(atom_count) - Atoms] end)}].

%% ---- WebSocket, with the client of kylix_flash

-spec ear(map()) -> {ok, pid()}.
ear(#{args := Pid}) -> {ok, Pid}.
-spec 'ear.text'(binary(), pid()) -> {ok, pid()}.
ear.text(T, Pid) -> Pid ! {heard, json:decode(T)}, {ok, Pid}.
-spec 'ear.info'({say, map() | binary()} | bye, pid()) -> {send, map() | binary(), pid()} | {close, pid()}.
ear.info({say, T}, Pid) -> {send, T, Pid};
ear.info(bye, Pid) -> {close, Pid}.

-spec heard(timeout()) -> none | map().
heard(Ms ?= 2000) -> receive {heard, X} -> X after Ms -> none end.
-spec line(inet:port_number()) -> pid().
line(Port) -> {ok, P} = kylix_flash:connect(["ws://127.0.0.1:", integer_to_list(Port), "/rpc"], fun ?MODULE:ear/1, #{args => self()}), P.
-spec call(pid(), integer(), binary(), list() | map()) -> {say, map()}.
call(P, Id, M, Ps) -> P ! {say, #{jsonrpc => "2.0", id => Id, method => M, params => Ps}}.

-spec sockets() -> [{charlist(), list() | tuple() | boolean(), fun(() -> list() | tuple() | boolean())}].
sockets() -> [
    {"a slow call does not hold the others", [ok(2, 3), ok(1, 100)], () -> with(fun(Port) ->
        P = line(Port), call(P, 1, "slow", [100]), call(P, 2, "sum", [1, 2]), R = [heard(), heard()], P ! bye, _ = traces(50), R end)},
    {"100 calls, that are more than it does at once", true, () -> with(fun(Port) ->
        P = line(Port), [call(P, N, "slow", [20]) || N <- lists:seq(1, 100)], R = lists:sort([begin #{"id" := I} = heard(), I end || _ <- lists:seq(1, 100)]) =:= lists:seq(1, 100), P ! bye, _ = traces(50), R end)},
    {"topics", [ok(1, 1), #{"subscription" => 1, "data" => #{"n" => 1}}, #{"subscription" => 1, "data" => #{"n" => 2}}, {"end", #{"subscription" => 1, "ok" => true}}], () -> with(fun(Port) ->
        P = line(Port), call(P, 1, "subscribe", #{topic => "count", params => #{to => "2"}}),
        R = [case heard() of #{"method" := "event", "params" := X} -> X; #{"method" := M, "params" := X} -> {M, X}; X -> X end || _ <- [1, 2, 3, 4]], P ! bye, R end)},
    {"two topics, and one is left", {[1, 2], ok(3, true), ok(4, false), true}, () -> with(fun(Port) ->
        P = line(Port), [call(P, N, "subscribe", #{topic => "ticks"}) || N <- [1, 2]], Skip = fun Skip() -> case heard() of #{"id" := _} = X -> X; _ -> Skip() end end,
        Two = [begin #{"result" := X} = Skip(), X end || _ <- [1, 2]], call(P, 3, "unsubscribe", #{subscription => 1}), A = Skip(), call(P, 4, "unsubscribe", #{subscription => 1}), B = Skip(),
        Only = lists:all(_ -> maps:get("subscription", maps:get("params", heard())) =:= 2, lists:seq(1, 5)), P ! bye, _ = traces(50), {Two, A, B, Only} end)},
    {"a topic that fails, and ones that are not there", [ok(1, 1), 1, #{"subscription" => 1, "ok" => false}, {2, -32601}, {3, -32602}, {4, 1}, {null, -32700}], () -> with(fun(Port) ->
        P = line(Port), call(P, 1, "subscribe", #{topic => "breaks"}), A = heard(), #{"params" := #{"data" := B}} = heard(), #{"params" := C} = heard(),
        call(P, 2, "subscribe", #{topic => "none"}), D = heard(), call(P, 3, "subscribe", []), E = heard(), call(P, 4, "subscribe", #{topic => "closed"}), F = heard(), P ! {say, "{"}, G = heard(), P ! bye,
        [A, B, C | lists:map(fun short/1, [D, E, F, G])] end)},
    {"who leaves ends the work", [true, true], () -> with(fun(Port) ->
        P = line(Port), call(P, 1, "slow", [250]), Work = receive {trace, {slow, X}} -> X after 1000 -> none end, call(P, 2, "subscribe", #{topic => "ticks"}), _ = heard(),
        Refs = [monitor(process, Work)], P ! bye, _ = traces(50),
        [receive {'DOWN', R, _, _, Why} -> Why =:= killed after 2000 -> alive end || R <- Refs] ++ [length([1 || Q <- processes(), {current_function, {kylix_stream, _, _}} <- [process_info(Q, current_function)]]) =:= 0] end)},
    {"no more connections than there may be", {{error, {status, 503}}, true}, () -> with(fun(Port) ->
        Ps = [line(Port) || _ <- [1, 2, 3]], Where = ["ws://127.0.0.1:", integer_to_list(Port), "/rpc"], No = kylix_flash:connect(Where, fun ?MODULE:ear/1, #{args => self()}),
        [P ! bye || P <- Ps], timer:sleep(200), P = line(Port), P ! bye, {No, is_pid(P)} end)}].
