%% Programs of any language call functions of Kylix and hear its streams, with the clients that they already have: JSON-RPC
%% 2.0 by HTTP and by WebSocket, and server-sent events.
%%
%%     kylix_rpc:run(#{methods => #{~"stock.get" => fun ?MODULE:get/1}, topics => #{~"prices" => fun ?MODULE:prices/1}}, #{port => 8080}).
%%
%%     get(#{~"item" := I}) -> #{item => I, left => 3}.
%%     prices(_) -> [{every, 1000}, {map, fun(N) -> #{price => N} end}].
%%
%% What is not in these two maps does not exist for who calls: no name that comes from outside chooses a module, a function or
%% a process, or becomes an atom.
%%
%%   POST /rpc             one call, or a list of them
%%   WebSocket /rpc        calls, whose answers come when they are ready, and subscribe and unsubscribe for the topics
%%   GET /topics/<name>    the items of a topic, for the EventSource of a browser. The query is its params
-module(kylix_rpc).
-route({"/rpc", [post], rpc}).
-route({"/rpc", [socket], line}).
-route({"/topics/<name>", [get], topic}).
-export([run/2, stop/0, stop/1, rpc/1, line/1, topic/1]).
-export_type([interface/0, json/0, params/0, method/0, topic/0]).

%% The calls of one connection at the same time, the topics it hears, the calls in one list, and the time for one, in ms
-define(CALLS, 32).
-define(TOPICS, 32).
-define(LIST, 100).
-define(TIME, 30000).

-type json() :: json:encode_value().
-type who() :: none | atom() | binary() | integer() | map() | tuple() | list() | pid() | reference().
-type rpc_result() :: json() | {error, integer(), unicode:chardata()} | {error, integer(), unicode:chardata(), json()}.
-type rpc_id() :: null | binary() | number().
-type params() :: #{binary() => json:decode_value()} | [json:decode_value()].
%% The value of the answer, or {error, Code, Text} or {error, Code, Text, Data}. With a second argument it gets who calls.
-type method() :: ((params) -> rpc_result) | ((params, Who: who) -> rpc_result).
%% Its items become JSON.
-type topic() :: ((params) -> flow) | ((params, Who: who) -> flow).
-type flow() :: kylix_stream:pipeline() | {error, Code :: integer(), Text :: unicode:chardata()}.
%% auth: who it is, {ok, Who}, or an answer of kylix_flash, as {401, ~"no"}. timeout: of one call, in ms.
%% max_connections: of WebSocket and of topics
-type interface() :: #{methods => #{binary() => method()}, topics => #{binary() => topic()}, auth => (kylix_flash:request()) -> {ok, Who: who} | kylix_flash:response(),
    timeout => pos_integer(), max_connections => pos_integer()}.
%% subscriptions: the stream of each one. calls: the processes that work
-type state() :: #{interface := interface(), who := who(), calls := #{reference() => pid()}, next := pos_integer(), subscriptions := #{reference() => {pos_integer(), kylix_stream:stream()}}}.

%% Options: the ones of kylix_flash:run/2. modules => [Module], to have other routes in the same server.
-spec run(interface(), map()) -> {ok, inet:port_number()}.
run(Interface, Options) ->
    [is_binary(N) andalso (is_function(F, 1) orelse is_function(F, 2)) orelse error({bad_service, N}) || N := F <- maps:merge(Interface?.topics ?? #{}, Interface?.methods ?? #{})],
    Own = Interface#{connections => counters:new(1, [])},
    kylix_flash:run([?MODULE | Options?.modules ?? []], (Options.without([modules]))#{environ => (Options?.environ ?? #{})#{"kylix.rpc" => Own}}).

-spec stop(Name :: atom()) -> ok | {error, atom()}.
stop(Name ?= kylix_flash) -> kylix_flash:stop(Name).

%% ---- HTTP

-spec rpc(kylix_flash:request()) -> kylix_flash:response().
rpc(Req) ->
    #{environ."kylix.rpc" := I, who := Who} = Req,
    case answers(Req.body(), I, Who) of none -> {204, ""}; Answer -> {200, [{"Content-Type", "application/json"}], Answer} end.
-spec 'rpc.before'(kylix_flash:request()) -> {ok, kylix_flash:request()} | kylix_flash:response().
rpc.before(Req) -> entered(Req, false).

-spec line(kylix_flash:request()) -> {ok, state()}.
line(#{environ."kylix.rpc" := I, who := Who}) ->
    {ok, #{interface => I, who => Who, calls => #{}, next => 1, subscriptions => #{}}}.

-spec 'line.before'(kylix_flash:request()) -> {ok, kylix_flash:request()} | kylix_flash:response().
line.before(Req) -> entered(Req, true).
-spec 'line.close'(atom() | tuple(), state()) -> ok.
line.close(_, #{interface := I} = S) ->
    [exit(P, kill) || P <- maps:values(S.calls)],
    [kylix_stream:stop(Stream) || {_, Stream} <- maps:values(S.subscriptions)],
    left(I);
line.close(_, _) -> ok.

-spec topic(kylix_flash:request()) -> kylix_flash:response().
topic(#{args.name := Name, query := Q, environ."kylix.rpc" := I, who := Who}) ->
    case I?.topics ?? #{} of
        #{Name := F} ->
            case applied(F, Q, Who) of
                {ok, Flow} -> {events, Flow ++ [{map, fun json_text/1}]};
                {error, Code, Text, _} -> {Code === -32603 ? 500 : 400, Text}
            end;
        _ -> {404, "no such topic"}
    end.
-spec 'topic.before'(kylix_flash:request()) -> {ok, kylix_flash:request()} | kylix_flash:response().
topic.before(Req) -> entered(Req, true).
-spec 'topic.close'(atom() | tuple(), kylix_flash:request()) -> ok.
topic.close(_, #{environ."kylix.rpc" := I}) -> left(I).

%% Who it is, and whether there is a place for one more that stays
-spec entered(kylix_flash:request(), boolean()) -> {ok, kylix_flash:request()} | kylix_flash:response().
entered(#{environ."kylix.rpc" := I} = Req, Stays) ->
    case (I?.auth ?? fun(_) -> {ok, none} end)(Req) of
        {ok, Who} when Stays ->
            counters:add(I.connections, 1, 1),
            case counters:get(I.connections, 1) > (I?.max_connections ?? 10000) of
                true -> left(I), {503, "too many connections"};
                false -> {ok, Req#{who => Who}}
            end;
        {ok, Who} -> {ok, Req#{who => Who}};
        Other -> Other
    end.

-spec left(map()) -> ok.
left(I) -> counters:sub(I.connections, 1, 1).

-spec json_text(json()) -> iodata().
json_text(Item) -> json:encode(Item).

%% ---- JSON-RPC

%% What goes back for the text of a request. Nothing, when nobody waits for an answer.
-spec answers(binary(), map(), who()) -> none | iodata().
answers(Text, I, Who) ->
    case parsed(Text) of
        {ok, [_ | _] = Calls} when length(Calls) =< ?LIST ->
            case [A || C <- Calls, A <- [answer(C, I, Who)], A !== none] of [] -> none; L -> [$[, lists:join($,, L), $]] end;
        {ok, L} when is_list(L) -> failed(null, -32600, L === [] ? "an empty list" : "too many calls in a list", none);
        {ok, Call} -> answer(Call, I, Who);
        error -> failed(null, -32700, "this is not JSON", none)
    end.

-spec parsed(binary()) -> {ok, json:decode_value()} | error.
parsed(Text) -> try {ok, json:decode(Text)} catch error:_ -> error end.

-spec answer(json:decode_value(), map(), who()) -> none | iodata().
answer(Call, I, Who) ->
    case checked(Call) of
        {ok, Id, Name, Params} ->
            Result = case I?.methods ?? #{} of
                #{Name := F} -> in_time(F, Params, Who, I?.timeout ?? ?TIME);
                _ -> {error, -32601, "no such method", none}
            end,
            Id === none ? none : result(Id, Result);
        Bad -> Bad
    end.

%% The id is none in a call that wants no answer.
-spec checked(json:decode_value()) -> {ok, none | rpc_id(), binary(), params()} | iodata().
checked(#{"jsonrpc" := "2.0", "method" := Name} = Call) when is_binary(Name) ->
    Id = Call?."id" ?? none, Params = Call?."params" ?? [],
    if
        not (is_binary(Id) orelse is_number(Id) orelse Id === null orelse Id === none) -> failed(null, -32600, "the id has to be a text or a number", none);
        is_map(Params); is_list(Params) -> {ok, Id, Name, Params};
        true -> failed(Id === none ? null : Id, -32600, "params has to be a list or an object", none)
    end;
checked(#{"id" := Id}) when is_binary(Id); is_number(Id) -> failed(Id, -32600, "this is not a call of JSON-RPC 2.0", none);
checked(_) -> failed(null, -32600, "this is not a call of JSON-RPC 2.0", none).

%% In a process of its own, that ends when the time does, and with this one
-spec in_time(method(), params(), who(), pos_integer()) -> {ok, json()} | {error, integer(), unicode:chardata(), none | json()}.
in_time(F, Params, Who, Time) ->
    {Pid, Ref} = spawn_opt(fun() -> exit({?MODULE, applied(F, Params, Who)}) end, [monitor, link]),
    Traps = process_flag(trap_exit, true),
    Result = receive
        {'DOWN', Ref, _, _, {?MODULE, R}} -> R;
        {'DOWN', Ref, _, _, Why} -> logger:error("kylix_rpc: ~tp", [Why]), {error, -32603, "internal error", none};
        %% Who asked is gone.
        {'EXIT', From, Why} when From !== Pid -> exit(Pid, kill), exit(Why)
    after Time ->
        exit(Pid, kill), receive {'DOWN', Ref, _, _, _} -> ok end,
        {error, -32000, "it took too long", none}
    end,
    process_flag(trap_exit, Traps), receive {'EXIT', Pid, _} -> ok after 0 -> ok end,
    Result.

%% The text of who fails is only for the log.
-spec applied(method() | topic(), params(), who()) -> {ok, json() | kylix_stream:pipeline()} | {error, integer(), unicode:chardata(), none | json()}.
applied(F, Params, Who) ->
    try is_function(F, 1) ? F(Params) : F(Params, Who) of
        {error, Code, Text} when is_integer(Code) -> {error, Code, Text, none};
        {error, Code, Text, Data} when is_integer(Code) -> {error, Code, Text, Data};
        Value -> {ok, Value}
    catch
        error:{badtype, #{path := Path} = What} ->
            {error, -32602, "a value of the wrong type", #{path => [is_atom(P) ? atom_to_binary(P) : P || P <- Path], type => unicode:characters_to_binary(io_lib:format("~ts", [What?.type ?? ""]))}};
        C:R:St ->
            case {R, St} of
                %% None of the clauses of the function has these params: it did not even begin.
                {function_clause, [{_, _, [Params | _], _} | _]} -> {error, -32602, "these params do not serve", none};
                _ -> logger:error("kylix_rpc: ~tp", [{C, R, St}]), {error, -32603, "internal error", none}
            end
    end.

-spec result(rpc_id(), {ok, json()} | {error, integer(), unicode:chardata(), none | json()}) -> iodata().
result(Id, {ok, Value}) ->
    try json:encode(#{jsonrpc => "2.0", id => Id, result => Value})
    catch error:R:St -> logger:error("kylix_rpc: the answer is not JSON: ~tp", [{R, St}]), failed(Id, -32603, "internal error", none)
    end;
result(Id, {error, Code, Text, Data}) -> failed(Id, Code, Text, Data).

-spec failed(rpc_id(), integer(), unicode:chardata(), none | json()) -> iodata().
failed(Id, Code, Text, Data) ->
    E = #{code => Code, message => unicode:characters_to_binary(Text)},
    json:encode(#{jsonrpc => "2.0", id => Id, error => Data === none ? E : E#{data => Data}}).

%% ---- WebSocket: a call does not wait for the ones before it

-spec 'line.text'(binary(), state()) -> {ok, state()} | {send, binary(), state()}.
line.text(Text, #{interface := I, who := Who, calls := Calls} = S) ->
    case parsed(Text) of
        {ok, #{"method" := Name} = Call} when Name === "subscribe"; Name === "unsubscribe" ->
            case checked(Call) of {ok, Id, _, Params} -> topics(Name, Id, Params, S); Bad -> {send, Bad, S} end;
        {ok, _} ->
            {Pid, Ref} = spawn_opt(fun() -> exit({?MODULE, answers(Text, I, Who)}) end, [monitor]),
            %% Who sends more than it may waits.
            map_size(Calls) + 1 === ?CALLS andalso kylix_flash:pause(),
            {ok, S#{calls := Calls#{Ref => Pid}}};
        error -> {send, failed(null, -32700, "this is not JSON", none), S}
    end.
-spec 'line.binary'(binary(), state()) -> {send, binary(), state()}.
line.binary(_, S) -> {send, failed(null, -32700, "the calls come in text", none), S}.

-spec 'line.info'(tuple() | atom(), state()) -> {ok, state()} | {send, binary(), state()}.
line.info({'DOWN', Ref, _, _, Why}, #{calls := Calls, subscriptions := Subs} = S) ->
    case S of
        #{calls := #{Ref := _}} ->
            map_size(Calls) === ?CALLS andalso kylix_flash:resume(),
            S1 = S#{calls := maps:remove(Ref, Calls)},
            case Why of
                {?MODULE, none} -> {ok, S1};
                {?MODULE, Answer} -> {send, Answer, S1};
                _ -> {ok, S1}
            end;
        #{subscriptions := #{Ref := {N, _}}} ->
            Why === normal orelse logger:error("kylix_rpc: a topic ended: ~tp", [Why]),
            {send, told("end", #{subscription => N, ok => Why === normal}), S#{subscriptions := maps:remove(Ref, Subs)}};
        _ -> {ok, S}
    end;
%% One is asked for when the one before went out: who reads slowly makes the source wait.
line.info({stream, Ref, Items}, #{subscriptions := Subs} = S) ->
    case Subs of
        #{Ref := {N, Stream}} ->
            kylix_stream:ask(Stream, length(Items)),
            {send, told("event", #{subscription => N, data => hd(Items)}), S};
        _ -> {ok, S}
    end;
line.info(_, S) -> {ok, S}.

-spec told(binary(), map()) -> iodata().
told(Method, Params) -> json:encode(#{jsonrpc => "2.0", method => Method, params => Params}).

-spec topics(binary(), none | rpc_id(), params(), state()) -> {ok, state()} | {send, iodata(), state()}.
topics("subscribe", Id, #{"topic" := Name} = P, #{interface := I, who := Who, subscriptions := Subs, next := N} = S) ->
    case I?.topics ?? #{} of
        _ when map_size(Subs) >= ?TOPICS -> replied(Id, {error, -32000, "too many subscriptions", none}, S);
        #{Name := F} ->
            case applied(F, P?."params" ?? #{}, Who) of
                {ok, Flow} ->
                    {_, Ref} = Stream = kylix_stream:start(Flow),
                    kylix_stream:ask(Stream, 1),
                    replied(Id, {ok, N}, S#{next := N + 1, subscriptions := Subs#{Ref => {N, Stream}}});
                Error -> replied(Id, Error, S)
            end;
        _ -> replied(Id, {error, -32601, "no such topic", none}, S)
    end;
topics("unsubscribe", Id, #{"subscription" := N}, #{subscriptions := Subs} = S) ->
    case [{R, Stream} || R := {M, Stream} <- Subs, M === N] of
        [{R, Stream}] -> kylix_stream:stop(Stream), replied(Id, {ok, true}, S#{subscriptions := maps:remove(R, Subs)});
        [] -> replied(Id, {ok, false}, S)
    end;
topics(_, Id, _, S) -> replied(Id, {error, -32602, "the topic, or the subscription, is missing", none}, S).

-spec replied(none | rpc_id(), {ok, json()} | {error, integer(), unicode:chardata(), none | json()}, state()) -> {ok, state()} | {send, iodata(), state()}.
replied(none, _, S) -> {ok, S};
replied(Id, Result, S) -> {send, result(Id, Result), S}.
