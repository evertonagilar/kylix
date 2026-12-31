%%%-------------------------------------------------------------------
%%% Kylix Semantic MCP Server (#193)
%%% Local, read-only Model Context Protocol (JSON-RPC 2.0 over stdio)
%%% exposing the Kylix Semantic Engine to AI agents and IDEs.
%%% No arbitrary atoms, no writes, no shell, no eval, no network.
%%%-------------------------------------------------------------------
-module(kylix_semantic_mcp).
-export([tools/0, handle_message/2, handle_line/2, serve/1, serve/2]).
-export_type([tool_def/0, json_val/0]).

%% The versions of the protocol that this server speaks, the newest first. The one that the client asks for is used when it is
%% one of these, as the protocol says.
-define(VERSIONS, ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]).
-define(MAX_LINE_BYTES, 1048576).
%% A request that takes more than this is stopped, and what comes while so many are running waits.
-define(TIMEOUT, 60000).
-define(AT_ONCE, 4).

-type json_val() :: binary() | integer() | float() | boolean() | null | [json_val()] | #{binary() => json_val()}.
-type tool_def() :: #{binary() => json_val()}.

-spec tools() -> [tool_def()].
tools() ->
    Symbol = #{"type" => "string", "description" => "module:function/arity. Without the arity, when there is only one."},
    Limit = #{"type" => "integer", "minimum" => 1, "maximum" => 200},
    Cursor = #{"type" => "string", "description" => "next_cursor of the page before. It is of one snapshot: after a change in the project it is refused."},
    [
        tool("semantic_project", "Return snapshot summary, modules, routes, and completeness for the authorized project root.", #{}, []),
        tool("semantic_inspect", "Inspect a symbol (module:function/arity): spec, visibility, routes, calls, and callers.", #{"symbol" => Symbol}, ["symbol"]),
        tool("semantic_impact", "Direct and transitive dependents of a function, with the routes and the tests that they reach. With policy:module:name, the routes, handlers and callback of a -policy.",
            #{"symbol" => Symbol, "max_depth" => #{"type" => "integer", "minimum" => 1, "maximum" => 20}}, ["symbol"]),
        tool("semantic_explain", "Explain compiler evidence (declared, proven, unknown) for a symbol.", #{"symbol" => Symbol}, ["symbol"]),
        tool("semantic_diagnostics", "Structured diagnostics (#190) of the compiler, with the types, a page at a time.",
            #{"severity" => #{"type" => "string", "enum" => ["error", "warning", "info"]}, "code" => #{"type" => "string"}, "file" => #{"type" => "string"}, "limit" => Limit, "cursor" => Cursor}, []),
        tool("semantic_references", "List outgoing and incoming references for a symbol.", #{"symbol" => Symbol}, ["symbol"]),
        tool("semantic_query", "Rows of one source of the project, by conditions on its fields. It takes data, never code. An unknown field answers with the ones that there are.",
            #{"source" => #{"type" => "string", "enum" => ["modules", "functions", "types", "references", "calls", "dependencies", "routes", "policies", "security", "contexts", "stores", "sessions", "sqls", "tests", "diagnostics"]},
              "where" => #{"type" => "array", "items" => #{"type" => "object",
                  "properties" => #{"field" => #{"type" => "string"}, "op" => #{"type" => "string", "enum" => ["eq", "ne", "contains", "starts_with", "gt", "lt"]}, "value" => #{}},
                  "required" => ["field", "value"], "additionalProperties" => false}},
              "select" => #{"type" => "array", "items" => #{"type" => "string"}},
              "order_by" => #{"type" => "array", "items" => #{"type" => "string"}},
              "limit" => Limit, "cursor" => Cursor}, ["source"]),
        tool("semantic_check", "Compile the project in memory and return the status and all of the diagnostics. It leaves nothing in the project.", #{}, [])
    ].

-spec tool(string(), string(), #{binary() => json_val()}, [string()]) -> tool_def().
tool(Name, Description, Properties, Required) ->
    #{"name" => Name, "description" => Description,
      "inputSchema" => #{"type" => "object", "properties" => Properties, "required" => Required, "additionalProperties" => false},
      "annotations" => #{"readOnlyHint" => true, "openWorldHint" => false}}.

%% -------------------------------------------------------------------
%% Protocol loop (stdio: protocol on stdout only, logs on stderr)
%% -------------------------------------------------------------------

-spec serve(string() | erlang:string()) -> ok.
serve(Root) ->
    %% The texts are UTF-8 in the two ways.
    _ = io:setopts(standard_io, [binary, {encoding, utf8}]),
    serve(Root, #{
        read => fun() -> io:get_line(standard_io, "") end,
        write => fun(Line) -> io:put_chars(standard_io, [Line, "\n"]) end
    }).

%% The lines come from a process, so that a cancellation is seen while a request runs. Each request is a process too.
-spec serve(string() | erlang:string(), #{read := fun(() -> unicode:chardata() | eof | {error, atom()}), write := fun((binary()) -> ok)}) -> ok.
serve(Root, #{read := Read, write := Write}) ->
    kylix_semantic:remember(),
    Me = self(),
    {Reader, Ref} = spawn_monitor(fun() -> lines(Me, Read) end),
    turn(#{root => Root, write => Write, reader => Reader, ref => Ref, running => #{}, waiting => [], open => true}).

-spec lines(pid(), fun(() -> unicode:chardata() | eof | {error, atom()})) -> ok.
lines(To, Read) ->
    case Read() of
        eof -> To ! {self(), eof}, ok;
        {error, _} -> To ! {self(), eof}, ok;
        Line ->
            To ! {self(), {line, unicode:characters_to_binary(Line)}},
            %% The next one only when this one was taken: who writes without reading waits.
            receive {To, more} -> lines(To, Read) end
    end.

-type serving() :: #{root := string() | erlang:string(), write := fun((binary()) -> ok), reader := pid(), ref := reference(),
    running := #{reference() => {pid(), json_val(), reference()}}, waiting := [#{binary() => json_val()}], open := boolean()}.

-spec turn(serving()) -> ok.
turn(#{open := false, running := R, waiting := []}) when map_size(R) === 0 -> ok;
turn(#{reader := Reader, ref := ReaderRef, running := Running, write := Write} = S) ->
    receive
        {Reader, eof} -> turn(S#{open := false});
        {'DOWN', ReaderRef, process, Reader, _} -> turn(S#{open := false});
        {Reader, {line, Line}} ->
            S1 = taken(Line, S),
            Reader ! {self(), more},
            turn(S1);
        {'DOWN', Ref, process, _, Why} when is_map_key(Ref, Running) ->
            {_, Id, Timer} = map_get(Ref, Running),
            _ = erlang:cancel_timer(Timer),
            case Why of
                {answer, noreply} -> ok;
                {answer, Response} -> ok = Write(encoded(Response));
                too_late -> ok = Write(encoded(rpc_error(Id, -32603, "the request took too long, and was stopped")));
                %% What it was does not go to the client: it may have data of the machine.
                _ -> ok = Write(encoded(rpc_error(Id, -32603, "internal error")))
            end,
            turn(next(S#{running := maps:remove(Ref, Running)}));
        {too_late, Pid} -> exit(Pid, too_late), turn(S);
        _ -> turn(S)
    end.

%% A line is a request, that starts or waits, a cancellation, or something wrong that has its answer now.
-spec taken(binary(), serving()) -> serving().
taken(Line, #{root := Root, write := Write} = S) ->
    case string:trim(Line) of
        "" -> S;
        _ ->
            case parsed(Line) of
                {ok, #{"method" := "notifications/cancelled"} = Msg} -> cancelled(Msg, S);
                {ok, #{"id" := _} = Msg} -> next(S#{waiting := S.waiting ++ [Msg]});
                {ok, Msg} -> _ = handle_message(Root, Msg), S;
                {error, Response} -> ok = Write(encoded(Response)), S
            end
    end.

-spec next(serving()) -> serving().
next(#{waiting := [Msg | Rest], running := Running, root := Root} = S) when map_size(Running) < ?AT_ONCE ->
    {Pid, Ref} = spawn_monitor(fun() -> exit({answer, handle_message(Root, Msg)}) end),
    Timer = erlang:send_after(?TIMEOUT, self(), {too_late, Pid}),
    next(S#{waiting := Rest, running := Running#{Ref => {Pid, map_get("id", Msg), Timer}}});
next(S) -> S.

%% A request that was cancelled has no answer.
-spec cancelled(#{binary() => json_val()}, serving()) -> serving().
cancelled(#{"params" := #{"requestId" := Id}}, #{running := Running, waiting := Waiting} = S) ->
    Stopped = #{Ref => Pid || Ref := {Pid, I, Timer} <- Running, I === Id, _ <- [erlang:cancel_timer(Timer)]},
    [begin erlang:demonitor(Ref, [flush]), exit(Pid, kill) end || Ref := Pid <- Stopped],
    next(S#{running := maps:without(maps:keys(Stopped), Running), waiting := [M || M <- Waiting, map_get("id", M) !== Id]});
cancelled(_, S) -> S.

-spec encoded(#{binary() => json_val()}) -> binary().
encoded(Response) -> iolist_to_binary(json:encode(Response)).

-spec parsed(binary()) -> {ok, #{binary() => json_val()}} | {error, #{binary() => json_val()}}.
parsed(Line) when byte_size(Line) > ?MAX_LINE_BYTES -> {error, rpc_error(null, -32600, "request exceeds maximum line size")};
parsed(Line) ->
    try json:decode(Line) of
        Msg when is_map(Msg) -> {ok, Msg};
        _ -> {error, rpc_error(null, -32600, "invalid JSON-RPC message")}
    catch _:_ -> {error, rpc_error(null, -32700, "parse error")}
    end.

-spec handle_line(string() | erlang:string(), binary()) -> noreply | binary().
handle_line(Root, Line) ->
    case parsed(Line) of
        {error, Response} -> encoded(Response);
        {ok, Msg} -> case handle_message(Root, Msg) of noreply -> noreply; Response -> encoded(Response) end
    end.

-spec handle_message(string() | erlang:string(), #{binary() => json_val()}) -> noreply | #{binary() => json_val()}.
handle_message(Root, Msg) ->
    Id = maps:get(<<"id">>, Msg, none),
    Method = maps:get(<<"method">>, Msg, none),
    Params = maps:get(<<"params">>, Msg, #{}),
    case {Id, Method} of
        {none, <<"notifications/initialized">>} -> noreply;
        {none, _} -> noreply;
        {_, <<"initialize">>} ->
            rpc_ok(Id, #{
                <<"protocolVersion">> => version(Params),
                <<"capabilities">> => #{<<"tools">> => #{}},
                <<"serverInfo">> => #{<<"name">> => <<"kylix-semantic-mcp">>, <<"version">> => release()}
            });
        {_, <<"ping">>} ->
            rpc_ok(Id, #{});
        {_, <<"tools/list">>} ->
            rpc_ok(Id, #{<<"tools">> => tools()});
        {_, <<"tools/call">>} ->
            dispatch_tool(Root, Id, Params);
        {_, _} ->
            rpc_error(Id, -32601, <<"method not found">>)
    end.

-spec version(json_val()) -> binary().
version(#{"protocolVersion" := Asked}) when is_binary(Asked) -> Asked in ?VERSIONS ? Asked : hd(?VERSIONS);
version(_) -> hd(?VERSIONS).

-spec release() -> binary().
release() ->
    _ = application:load(kylix),
    case application:get_key(kylix, vsn) of {ok, V} -> unicode:characters_to_binary(V); undefined -> "unknown" end.

-spec dispatch_tool(string() | erlang:string(), json_val(), json_val()) -> #{binary() => json_val()}.
dispatch_tool(Root, Id, #{<<"name">> := Name} = Params) when is_binary(Name) ->
    Args = maps:get(<<"arguments">>, Params, #{}),
    Answer = case [Schema || #{"name" := N, "inputSchema" := Schema} <- tools(), N === Name] of
        [] -> {error, #{"error" => "unknown_tool", "tool" => Name}};
        [Schema] -> case valid(Args, Schema, "arguments") of ok -> call_tool(Root, Name, Args); Wrong -> Wrong end
    end,
    case Answer of
        {invalid, Where} -> rpc_error(Id, -32602, ~f"invalid params: {{Where}}");
        {ok, Payload} ->
            rpc_ok(Id, #{
                <<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => iolist_to_binary(json:encode(Payload))}],
                <<"structuredContent">> => Payload,
                <<"isError">> => false
            });
        {error, ErrPayload} ->
            rpc_ok(Id, #{
                <<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => iolist_to_binary(json:encode(ErrPayload))}],
                <<"structuredContent">> => ErrPayload,
                <<"isError">> => true
            })
    end;
dispatch_tool(_Root, Id, _) ->
    rpc_error(Id, -32602, <<"invalid params: expected tool name">>).

%% The part of JSON Schema that the tools use.
-spec valid(json_val(), #{binary() => json_val()}, binary()) -> ok | {invalid, binary()}.
valid(V, Schema, Where) ->
    Typed = case Schema of
        #{"type" := "object"} -> is_map(V);
        #{"type" := "array"} -> is_list(V);
        #{"type" := "string"} -> is_binary(V);
        #{"type" := "integer"} -> is_integer(V);
        _ -> true
    end,
    case Schema of
        _ when not Typed -> {invalid, ~f"{{Where}} must be {{map_get(\"type\", Schema)}}"};
        #{"enum" := Values} -> V in Values ? ok : {invalid, ~f"{{Where}} must be one of {{lists:join(\", \", Values)}}"};
        #{"minimum" := Min} when V < Min -> {invalid, ~f"{{Where}} must be at least {{Min}}"};
        #{"maximum" := Max} when V > Max -> {invalid, ~f"{{Where}} must be at most {{Max}}"};
        #{"properties" := Properties} ->
            Unknown = [K || K := _ <- V, not is_map_key(K, Properties)],
            Missing = [K || K <- maps:get("required", Schema, []), not is_map_key(K, V)],
            case {Unknown, Missing} of
                {[K | _], _} -> {invalid, ~f"{{Where}}.{{K}} is not a parameter"};
                {[], [K | _]} -> {invalid, ~f"{{Where}}.{{K}} is missing"};
                {[], []} -> first_wrong([valid(X, map_get(K, Properties), ~f"{{Where}}.{{K}}") || K := X <- V])
            end;
        #{"items" := Item} -> first_wrong([valid(X, Item, ~f"{{Where}}[{{N}}]") || {N, X} <- lists:enumerate(0, V)]);
        _ -> ok
    end.

-spec first_wrong([ok | {invalid, binary()}]) -> ok | {invalid, binary()}.
first_wrong(Results) -> case [R || {invalid, _} = R <- Results] of [R | _] -> R; [] -> ok end.

-spec call_tool(string() | erlang:string(), binary(), #{binary() => json_val()}) ->
    {ok, #{binary() => json_val()}} | {error, #{binary() => json_val()}}.
call_tool(Root, <<"semantic_project">>, _Args) ->
    case kylix_semantic:project(Root) of
        {ok, Snap} -> {ok, kylix_semantic:to_map(Snap)};
        {error, Err} -> {error, #{<<"error">> => <<"invalid_project">>, <<"detail">> => iolist_to_binary(io_lib:format("~0tp", [Err]))}}
    end;
call_tool(Root, <<"semantic_inspect">>, #{<<"symbol">> := Sym}) when is_binary(Sym) ->
    kylix_semantic_cli:inspect(Root, Sym);
call_tool(Root, <<"semantic_impact">>, #{<<"symbol">> := Sym} = Args) when is_binary(Sym) ->
    kylix_semantic_cli:impact(Root, Sym, maps:get("max_depth", Args, 5));
call_tool(Root, <<"semantic_explain">>, #{<<"symbol">> := Sym}) when is_binary(Sym) ->
    kylix_semantic_cli:explain(Root, Sym);
call_tool(Root, "semantic_diagnostics", Args) ->
    case kylix_semantic:project(Root, #{check => true}) of
        {error, Err} -> {error, #{"error" => "invalid_project", "detail" => ~f"{{Err:p}}"}};
        {ok, Snap} ->
            Found = [D || D <- Snap.diagnostics, lists:all(({K, V}) -> maps:get(K, Args, V) === V, [{"severity", atom_to_binary(D.severity)}, {"code", D.code}, {"file", D.file}])],
            case kylix_semantic_provider:page(Found, Snap, Args) of
                {ok, Page, Next} ->
                    {ok, #{"snapshot_id" => unicode:characters_to_binary(Snap.snapshot_id), "count" => length(Found),
                           "diagnostics" => [kylix_diag:to_map(D) || D <- Page], "next_cursor" => Next}};
                {error, _} = Error -> Error
            end
    end;
call_tool(Root, "semantic_query", Args) ->
    kylix_semantic_cli:query(Root, Args);
call_tool(Root, <<"semantic_references">>, #{<<"symbol">> := Sym}) when is_binary(Sym) ->
    case kylix_semantic_cli:inspect(Root, Sym) of
        {error, E} -> {error, E};
        {ok, Res} ->
            {ok, #{<<"snapshot_id">> => maps:get(<<"snapshot_id">>, Res),
                   <<"symbol">> => Sym,
                   <<"outgoing">> => maps:get(<<"calls">>, Res),
                   <<"incoming">> => maps:get(<<"callers">>, Res)}}
    end;
call_tool(Root, <<"semantic_check">>, _Args) ->
    kylix_semantic_cli:check(Root);
call_tool(_Root, Name, _Args) ->
    {error, #{<<"error">> => <<"unknown_tool">>, <<"tool">> => Name}}.

-spec rpc_ok(json_val(), #{binary() => json_val()}) -> #{binary() => json_val()}.
rpc_ok(Id, Result) ->
    #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id, <<"result">> => Result}.

-spec rpc_error(json_val(), integer(), binary()) -> #{binary() => json_val()}.
rpc_error(Id, Code, Message) ->
    #{<<"jsonrpc">> => <<"2.0">>, <<"id">> => Id,
      <<"error">> => #{<<"code">> => Code, <<"message">> => Message}}.
