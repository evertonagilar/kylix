%%%-------------------------------------------------------------------
%%% Kylix Semantic MCP Server (#193)
%%% Local, read-only Model Context Protocol (JSON-RPC 2.0 over stdio)
%%% exposing the Kylix Semantic Engine to AI agents and IDEs.
%%% No arbitrary atoms, no writes, no shell, no eval, no network.
%%%-------------------------------------------------------------------
-module(kylix_semantic_mcp).
-export([tools/0, handle_message/2, handle_line/2, serve/1]).
-export_type([tool_def/0, json_val/0]).

-define(PROTOCOL_VERSION, <<"2024-11-05">>).
-define(MAX_LINE_BYTES, 1048576).

-type json_val() :: binary() | integer() | float() | boolean() | null | [json_val()] | #{binary() => json_val()}.
-type tool_def() :: #{binary() => json_val()}.

-spec tools() -> [tool_def()].
tools() ->
    [
        #{<<"name">> => <<"semantic_project">>,
          <<"description">> => <<"Return snapshot summary, modules, routes, and completeness for the authorized project root.">>,
          <<"inputSchema">> => #{<<"type">> => <<"object">>, <<"properties">> => #{}}},
        #{<<"name">> => <<"semantic_inspect">>,
          <<"description">> => <<"Inspect a symbol (module:function/arity): spec, visibility, routes, calls, and callers.">>,
          <<"inputSchema">> => #{<<"type">> => <<"object">>,
                                 <<"properties">> => #{<<"symbol">> => #{<<"type">> => <<"string">>}},
                                 <<"required">> => [<<"symbol">>]}},
        #{<<"name">> => <<"semantic_impact">>,
          <<"description">> => <<"Compute direct and transitive reverse dependents for a symbol.">>,
          <<"inputSchema">> => #{<<"type">> => <<"object">>,
                                 <<"properties">> => #{<<"symbol">> => #{<<"type">> => <<"string">>},
                                                       <<"max_depth">> => #{<<"type">> => <<"integer">>}},
                                 <<"required">> => [<<"symbol">>]}},
        #{<<"name">> => <<"semantic_explain">>,
          <<"description">> => <<"Explain compiler evidence (declared, proven, unknown) for a symbol.">>,
          <<"inputSchema">> => #{<<"type">> => <<"object">>,
                                 <<"properties">> => #{<<"symbol">> => #{<<"type">> => <<"string">>}},
                                 <<"required">> => [<<"symbol">>]}},
        #{<<"name">> => <<"semantic_diagnostics">>,
          <<"description">> => <<"Return structured diagnostics (#190) for the project.">>,
          <<"inputSchema">> => #{<<"type">> => <<"object">>,
                                 <<"properties">> => #{<<"severity">> => #{<<"type">> => <<"string">>}}}},
        #{<<"name">> => <<"semantic_references">>,
          <<"description">> => <<"List outgoing and incoming references for a symbol.">>,
          <<"inputSchema">> => #{<<"type">> => <<"object">>,
                                 <<"properties">> => #{<<"symbol">> => #{<<"type">> => <<"string">>}},
                                 <<"required">> => [<<"symbol">>]}},
        #{<<"name">> => <<"semantic_check">>,
          <<"description">> => <<"Run read-only static semantic check without producing build artifacts.">>,
          <<"inputSchema">> => #{<<"type">> => <<"object">>, <<"properties">> => #{}}}
    ].

%% -------------------------------------------------------------------
%% Protocol loop (stdio: protocol on stdout only, logs on stderr)
%% -------------------------------------------------------------------

-spec serve(string() | erlang:string()) -> ok.
serve(Root) ->
    case io:get_line(standard_io, "") of
        eof -> ok;
        {error, _} -> ok;
        Line when is_list(Line) ->
            Bin = unicode:characters_to_binary(Line),
            case handle_line(Root, Bin) of
                noreply -> ok;
                RespBin ->
                    ok = io:put_chars(standard_io, [RespBin, <<"\n">>])
            end,
            serve(Root)
    end.

-spec handle_line(string() | erlang:string(), binary()) -> noreply | binary().
handle_line(_Root, Line) when byte_size(Line) > ?MAX_LINE_BYTES ->
    iolist_to_binary(json:encode(rpc_error(null, -32600, <<"request exceeds maximum line size">>)));
handle_line(Root, Line) ->
    try json:decode(Line) of
        Msg when is_map(Msg) ->
            case handle_message(Root, Msg) of
                noreply -> noreply;
                Resp -> iolist_to_binary(json:encode(Resp))
            end;
        _ ->
            iolist_to_binary(json:encode(rpc_error(null, -32600, <<"invalid JSON-RPC message">>)))
    catch _:_ ->
        iolist_to_binary(json:encode(rpc_error(null, -32700, <<"parse error">>)))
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
                <<"protocolVersion">> => ?PROTOCOL_VERSION,
                <<"capabilities">> => #{<<"tools">> => #{}},
                <<"serverInfo">> => #{<<"name">> => <<"kylix-semantic-mcp">>, <<"version">> => <<"1.0.5">>}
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

-spec dispatch_tool(string() | erlang:string(), json_val(), json_val()) -> #{binary() => json_val()}.
dispatch_tool(Root, Id, #{<<"name">> := Name} = Params) when is_binary(Name) ->
    Args = case maps:get(<<"arguments">>, Params, #{}) of
        M when is_map(M) -> M;
        _ -> #{}
    end,
    case call_tool(Root, Name, Args) of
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
    Depth = case maps:get(<<"max_depth">>, Args, 5) of
        N when is_integer(N), N > 0, N =< 20 -> N;
        _ -> 5
    end,
    kylix_semantic_cli:impact(Root, Sym, Depth);
call_tool(Root, <<"semantic_explain">>, #{<<"symbol">> := Sym}) when is_binary(Sym) ->
    kylix_semantic_cli:explain(Root, Sym);
call_tool(Root, <<"semantic_diagnostics">>, Args) ->
    case kylix_semantic_cli:check(Root) of
        {error, E} -> {error, E};
        {ok, Res} ->
            Diags0 = maps:get(<<"diagnostics">>, Res, []),
            Diags = case maps:get(<<"severity">>, Args, none) of
                none -> Diags0;
                Sev when is_binary(Sev) -> [D || D <- Diags0, maps:get(<<"severity">>, D) === Sev];
                _ -> Diags0
            end,
            {ok, #{<<"snapshot_id">> => maps:get(<<"snapshot_id">>, Res),
                   <<"count">> => length(Diags),
                   <<"diagnostics">> => Diags}}
    end;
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
