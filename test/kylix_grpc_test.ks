%% Protocol Buffers and gRPC: kylix_protobuf with bytes known from its documentation, and the client and the server of
%% kylix_grpc, one with the other. On Kylix and on the official Erlang. With other implementations: make test-grpc-others.
-module(kylix_grpc_test).
-route({"/", [get], index}).
-export([run/0, serve/0, place_order/1, find/2, watch/2, sum/1, talk/1, index/1]).

%% ---- The service

-spec place_order(map()) -> map().
place_order(Order) -> Order.
-spec find(map(), map()) -> {ok, map(), map()} | map() | {error, atom(), iodata()}.
find(#{id := 1}, #{metadata := M}) -> {ok, #{id => 1, note => M?."x-who" ?? "nobody"}, #{"x-from" => "shop", "x-raw-bin" => <<0, 255>>}};
find(#{id := 2}, #{metadata := #{"x-raw-bin" := Raw}}) -> #{note => binary:encode_hex(Raw)};
find(#{id := 3}, _) -> timer:sleep(3000), #{};
find(#{id := 4}, _) -> exit(broken);
find(#{id := 5}, _) -> #{id => "not a number"};
find(#{id := 6}, #{deadline := D}) -> #{id => D - erlang:monotonic_time(millisecond)};
find(#{id := Id}, _) -> {error, not_found, ["não há 100% ", integer_to_binary(Id)]}.

-spec watch(map(), map()) -> {stream, kylix_stream:pipeline()}.
watch(#{id := 0}, _) -> {stream, [{list, []}]};
watch(#{id := -1}, _) -> {stream, [{unfold, fun(3) -> exit(broken); (N) -> {#{text => integer_to_binary(N)}, N + 1} end, 1}]};
watch(#{id := -2}, _) -> trace({watching, self()}), {stream, [{unfold, fun(N) -> timer:sleep(20), {#{text => "tic"}, N} end, 1}]};
watch(#{id := N}, _) -> {stream, [{list, lists:seq(1, N)}, {map, I -> #{text => binary:copy("x", I)}}]}.

-spec sum(kylix_stream:pipeline()) -> #{id := integer()}.
sum(Ids) -> {ok, N} = kylix_stream:fold(Ids, fun(#{id := I}, Sum) -> I < 0 ? exit({kylix_grpc, invalid_argument, "negative"}) : Sum + I end, 0), #{id => N}.
-spec talk(kylix_stream:pipeline()) -> {stream, kylix_stream:pipeline()}.
talk(Texts) -> {stream, Texts ++ [{map, fun(#{text := T}) -> #{text => ["<", T, ">"]} end}]}.

-spec trace({watching, pid()}) -> ok | {trace, {watching, pid()}}.
trace(What) -> case whereis(grpc_test) of undefined -> ok; Pid -> Pid ! {trace, What} end.

-spec index(request()) -> response().
index(_) -> "site".

-spec schema() -> kylix_protobuf:schema().
schema() -> {ok, S} = kylix_protobuf:load("shop.proto"), S.

%% For the programs of make test-grpc-others
-spec serve() -> ok.
serve() ->
    {ok, _} = kylix_grpc:serve([{schema(), ?MODULE}], #{port => 50051, compress => true}),
    io:format("ready~n").

-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    register(grpc_test, self()),
    Tests = protobuf(schema()) ++ grpc(schema()),
    Failed = [begin io:format("  FAILED ~ts: ~tp~n    and not ~tp~n", [Name, Got, Want]), Name end || {Name, Want, F} <- Tests, Got <- [try F() catch C:R:St -> {C, R, St} end], Got !== Want],
    io:format("grpc: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(length(Failed)).

%% ---- Protocol Buffers

-spec protobuf(kylix_protobuf:schema()) -> [{charlist(), tuple() | list() | map() | boolean(), fun(() -> tuple() | list() | map() | boolean())}].
protobuf(S) ->
    Two = fun(Text) -> {ok, X} = kylix_protobuf:schema(["syntax = \"proto3\"; ", Text]), X end,
    E = fun(X, Map) -> binary:encode_hex(iolist_to_binary(kylix_protobuf:encode(X, "T", Map))) end,
    D = fun(X, Hex) -> kylix_protobuf:decode(X, "T", binary:decode_hex(Hex)) end,
    O = "shop.v1.Order",
    Big = #{id => -5, items => [#{name => "chá", many => 2, price => 1.5}, #{name => "", many => 0, price => 0.0}], state => 'PAID', stock => #{"a" => 1, "" => 0},
        numbers => [0, 1, -1, 150], note => "", card => "", at => #{seconds => 1700000000, nanos => 5}, balance => -2147483648, four => 4294967295,
        eight => -9223372036854775808, is_gift => true, weight => 0.5, code => 18446744073709551615},
    [
    {"the examples of the documentation", ["089601", "120774657374696E67", "1A03089601", "3206038E029EA705"], () -> begin
        X = Two("message T { int32 a = 1; string b = 2; U c = 3; repeated int32 d = 6; } message U { int32 a = 1; }"),
        [E(X, #{a => 150}), E(X, #{b => "testing"}), E(X, #{c => #{a => 150}}), E(X, #{d => [3, 270, 86942]})] end},
    {"zigzag, fixed and negative numbers", ["0801", "08FEFFFFFF0F", "10FFFFFFFFFFFFFFFFFF01", "1D01000000", "21000000000000F03F"], () -> begin
        X = Two("message T { sint32 a = 1; int32 b = 2; fixed32 c = 3; double d = 4; }"),
        [E(X, #{a => -1}), E(X, #{a => 2147483647}), E(X, #{b => -1}), E(X, #{c => 1}), E(X, #{d => 1.0})] end},
    {"what is not there has its default", #{id => 0, items => [], state => 'STATE_UNKNOWN', stock => #{}, numbers => [], balance => 0, four => 0, eight => 0, is_gift => false, weight => 0.0, code => 0},
        () -> begin {ok, M} = kylix_protobuf:decode(S, O, ""), M end},
    {"there and back", {ok, Big}, () -> kylix_protobuf:decode(S, O, iolist_to_binary(kylix_protobuf:encode(S, O, Big)))},
    {"a list that is packed or not, and fields nobody knows", [{ok, #{d => [3, 270]}}, {ok, #{d => [3, 270]}}, {ok, #{d => [3]}}], () -> begin
        X = Two("message T { repeated int32 d = 6; }"), [D(X, "3203038E02"), D(X, "3003308E02"), D(X, "08960112007DAAAAAAAA3003")] end},
    {"the last one of a field, of a message a merge", {ok, #{a => 2, c => #{a => 1, b => 2}}}, () -> D(Two("message T { int32 a = 1; U c = 3; } message U { int32 a = 1; int32 b = 2; }"), "080108021A0208011A021002")},
    {"an enum with a number nobody knows", {ok, #{e => 9}}, () -> D(Two("message T { E e = 1; } enum E { A = 0; }"), "0809")},
    {"bytes that are no message", true, () -> begin
        X = Two("message T { int32 a = 1; string b = 2; U c = 3; } message U { int32 a = 1; }"),
        lists:all(H -> element(1, D(X, H)) =:= error, ["08", "0880", "120574", "1202FFFE", "0800FF", "08FFFFFFFFFFFFFFFFFFFF01", "0F", "00", "1A02089601"]) end},
    {"any bytes: an answer, and never a crash", true, () -> begin
        _ = rand:seed(exsss, 7), Good = iolist_to_binary(kylix_protobuf:encode(S, O, Big)),
        lists:all(_ -> begin
            At = rand:uniform(byte_size(Good)) - 1, <<A:At/binary, _, B/binary>> = Good,
            case kylix_protobuf:decode(S, O, <<A/binary, (rand:uniform(256) - 1), B/binary>>) of {ok, #{}} -> true; {error, _} -> true end end, lists:seq(1, 3000)) end},
    {"values that do not fit", true, () -> begin
        X = Two("message T { int32 a = 1; string b = 2; uint32 c = 3; }"),
        lists:all(M -> try kylix_protobuf:encode(X, "T", M), false catch error:_ -> true end, [#{a => 1 bsl 31}, #{a => "1"}, #{b => 1}, #{b => <<255>>}, #{c => -1}, #{z => 1}]) end},
    {"services", ["shop.v1.Shop"], () -> maps:keys(kylix_protobuf:services(S))}].

%% ---- gRPC

-spec with(fun((kylix_grpc:client()) -> R), map()) -> R when R :: term().
with(F, Options ?= #{}) ->
    {ok, Port} = kylix_grpc:serve([{schema(), ?MODULE}], maps:merge(#{port => 0, ip => {127, 0, 0, 1}}, Options)),
    try
        {ok, C} = kylix_grpc:connect(["http", Options?.tls === undefined ? "" : "s", "://localhost:", integer_to_list(Port)], schema(),
            maps:merge(#{metadata => #{"x-who" => "ana"}}, Options?.tls === undefined ? #{} : #{tls => #{cacertfile => "h2_cert.pem"}})),
        try F(C) after kylix_grpc:close(C) end
    after kylix_grpc:stop() end.

-spec all(kylix_grpc:call()) -> [map() | done | {error, tuple()}].
all(Call) -> case kylix_grpc:next(Call) of {ok, M, Next} -> [M | all(Next)]; Other -> [Other] end.

-spec grpc(kylix_protobuf:schema()) -> [{charlist(), tuple() | list() | map() | boolean() | atom() | binary(), fun(() -> tuple() | list() | map() | boolean() | atom() | binary())}].
grpc(S) ->
    Find = fun(C, Id, Options) -> kylix_grpc:call(C, "shop.v1.Shop/Find", #{id => Id}, Options) end,
    Open = fun(C, Name, Messages) -> {ok, Call} = kylix_grpc:open(C, <<"shop.v1.Shop/", Name/binary>>, #{}), [ok = kylix_grpc:send(Call, M) || M <- Messages], Call end,
    [
    {"a call", {{ok, #{id => 7, name => "chá"}}, {ok, "ana"}}, () -> with(fun(C) ->
        {ok, #{id := Id, items := [#{name := Name}]}} = kylix_grpc:call(C, "shop.v1.Shop/PlaceOrder", #{id => 7, items => [#{name => "chá"}]}),
        {ok, #{note := Note}} = Find(C, 1, #{}),
        {{ok, #{id => Id, name => Name}}, {ok, Note}} end)},
    {"metadata with bytes", "00FF80", () -> with(fun(C) -> {ok, #{note := N}} = Find(C, 2, #{metadata => #{"x-raw-bin" => <<0, 255, 128>>}}), N end)},
    {"errors", [{error, {not_found, "não há 100% 99"}}, {error, {internal, "internal error"}}, {error, {internal, "internal error"}}, {error, {unimplemented, "no method /shop.v1.Shop/Forgotten"}}],
        () -> with(fun(C) -> [Find(C, 99, #{}), Find(C, 4, #{}), Find(C, 5, #{}), kylix_grpc:call(C, "shop.v1.Shop/Forgotten", #{})] end)},
    {"the deadline, here and there", {{error, {deadline_exceeded, "the deadline passed"}}, true, true}, () -> with(fun(C) ->
        T = erlang:monotonic_time(millisecond), R = Find(C, 3, #{timeout => 150}), Ms = erlang:monotonic_time(millisecond) - T,
        {ok, #{id := Left}} = Find(C, 6, #{timeout => 5000}), {R, Ms < 1500, Left > 3000 andalso Left =< 5000} end)},
    {"many from the server", {500, 125250, [done], [#{text => "1"}, #{text => "2"}, {error, {internal, "internal error"}}]}, () -> with(fun(C) ->
        W = fun(N) -> Call = Open(C, "Watch", [#{id => N}]), kylix_grpc:finish(Call), all(Call) end,
        L = W(500), done = lists:last(L), Texts = lists:droplast(L),
        {length(Texts), lists:sum([byte_size(T) || #{text := T} <- Texts]), W(0), W(-1)} end)},
    {"many from the client", {[#{id => 5050}, done], [{error, {invalid_argument, "negative"}}]}, () -> with(fun(C) ->
        Sum = fun(L) -> Call = Open(C, "Sum", [#{id => N} || N <- L]), kylix_grpc:finish(Call), all(Call) end, {Sum(lists:seq(1, 100)), Sum([1, -13])} end)},
    {"a conversation", {"<um>", "<dois>", done}, () -> with(fun(C) ->
        T = Open(C, "Talk", [#{text => "um"}]), {ok, #{text := A}, T1} = kylix_grpc:next(T),
        ok = kylix_grpc:send(T1, #{text => "dois"}), {ok, #{text := B}, T2} = kylix_grpc:next(T1), kylix_grpc:finish(T2), {A, B, kylix_grpc:next(T2)} end)},
    {"the messages as a stream", {ok, 55}, () -> with(fun(C) ->
        Call = Open(C, "Watch", [#{id => 10}]), kylix_grpc:finish(Call), kylix_stream:fold(kylix_grpc:messages(Call), fun(#{text := T}, N) -> N + byte_size(T) end, 0) end)},
    {"who gives up ends the work of the server", killed_or_down, () -> with(fun(C) ->
        Call = Open(C, "Watch", [#{id => -2}]), kylix_grpc:finish(Call), {ok, _, _} = kylix_grpc:next(Call),
        receive {trace, {watching, Pid}} -> Ref = monitor(process, Pid), kylix_grpc:cancel(Call), receive {'DOWN', Ref, _, _, _} -> killed_or_down after 2000 -> alive end end end)},
    {"200 at the same time, in one connection", true, () -> with(fun(C) ->
        Me = self(), [spawn_link(fun() -> Me ! {N, kylix_grpc:call(C, "shop.v1.Shop/PlaceOrder", #{id => N})} end) || N <- lists:seq(1, 200)],
        lists:all(N -> receive {N, {ok, #{id := N}}} -> true; {N, _} -> false end, lists:seq(1, 200)) end)},
    {"big messages, and too big", {3000000, resource_exhausted}, () -> with(fun(C) ->
        P = fun(N) -> kylix_grpc:call(C, "shop.v1.Shop/PlaceOrder", #{note => binary:copy("x", N)}) end,
        {ok, #{note := T}} = P(3000000), {error, {Why, _}} = P(5000000), {byte_size(T), Why} end)},
    {"gzip, and a small one that becomes too big", {{ok, 100000}, resource_exhausted}, () -> with(fun(C) ->
        P = fun(N) -> kylix_grpc:call(C, "shop.v1.Shop/PlaceOrder", #{note => binary:copy("x", N)}, #{compress => true}) end,
        {ok, #{note := T}} = P(100000), {error, {Why, _}} = P(9000000), {{ok, byte_size(T)}, Why} end, #{compress => true})},
    {"with TLS", {ok, 1}, () -> begin kylix_http2_test:certificates(), with(fun(C) -> {ok, #{id := I}} = Find(C, 1, #{}), {ok, I} end, #{tls => #{cert => "h2_cert.pem", key => "h2_key.pem"}}) end},
    {"the health check of Kubernetes", ['SERVING', 'SERVING', not_found, 'NOT_SERVING'], () -> begin
        {ok, H} = kylix_protobuf:schema("syntax = \"proto3\"; package grpc.health.v1; message Q { string service = 1; } message A { S status = 1; enum S { UNKNOWN = 0; SERVING = 1; NOT_SERVING = 2; } } service Health { rpc Check(Q) returns (A); }"),
        Ask = fun(C, Name) -> case kylix_grpc:call(C#{schema := H}, "grpc.health.v1.Health/Check", #{service => Name}) of {ok, #{status := X}} -> X; {error, {X, _}} -> X end end,
        with(fun(C) -> [Ask(C, ""), Ask(C, "shop.v1.Shop"), Ask(C, "no")] end) ++ with(fun(C) -> [Ask(C, "")] end, #{health => fun() -> false end}) end},
    {"conversations that send a lot, twelve that nobody reads, and none waits for it", {[true, true, true, true, true, true], true}, () -> with(fun(C) ->
        Text = binary:copy("x", 65536), Me = self(), T0 = erlang:monotonic_time(millisecond),
        Quiet = [spawn(fun() -> {ok, Q} = kylix_grpc:open(C, "shop.v1.Shop/Talk"), [kylix_grpc:send(Q, #{text => Text}) || _ <- lists:seq(1, 100)] end) || _ <- lists:seq(1, 12)],
        _ = [spawn_link(fun() ->
            {ok, T} = kylix_grpc:open(C, "shop.v1.Shop/Talk"), Own = self(),
            _ = spawn_link(fun() -> [ok = kylix_grpc:send(T, #{text => Text}) || _ <- lists:seq(1, 40)], ok = kylix_grpc:finish(T), Own ! sent end),
            {ok, N} = kylix_stream:fold(kylix_grpc:messages(T), fun(#{text := X}, Sum) -> Sum + byte_size(X) end, 0),
            receive sent -> Me ! {all, N =:= 40 * 65538} end end) || _ <- lists:seq(1, 6)],
        Done = [receive {all, IsWhole} -> IsWhole after 20000 -> late end || _ <- lists:seq(1, 6)],
        [exit(P, kill) || P <- Quiet], {Done, erlang:monotonic_time(millisecond) - T0 < 4000} end)},
    {"in the port of a site", {{ok, "ana"}, 200, unimplemented}, () -> begin
        {ok, Port} = kylix_flash:run(?MODULE, #{port => 0, ip => {127, 0, 0, 1}, name => site, handlers => kylix_grpc:handlers([{S, ?MODULE}], #{})}),
        Url = ["http://localhost:", integer_to_list(Port)], {ok, C} = kylix_grpc:connect(Url, S, #{metadata => #{"x-who" => "ana"}}),
        {ok, #{note := N}} = Find(C, 1, #{}), {ok, H} = kylix_http2:connect(Url), {ok, #{status := Page}} = kylix_http2:request(H, "GET", "/"),
        {ok, Other} = kylix_protobuf:schema("syntax = \"proto3\"; message A {} service No { rpc B(A) returns (A); }"), {error, {None, _}} = kylix_grpc:call(C#{schema := Other}, "No/B", #{}),
        kylix_flash:stop(site), {{ok, N}, Page, None} end},
    {"a method that is not in the .proto", {no_method, "shop.v1.Shop/None"}, () -> with(fun(C) -> try kylix_grpc:call(C, "shop.v1.Shop/None", #{}) catch error:E -> _ = S, E end end)}].
