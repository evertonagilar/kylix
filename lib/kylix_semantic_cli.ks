%%%-------------------------------------------------------------------
%%% Kylix Semantic CLI (#192)
%%% Read-only inspect, impact, explain, and check commands consuming
%%% kylix_semantic, kylix_diag, and kylix_semantic_provider.
%%% Supports human and deterministic JSON output (--format=json).
%%%-------------------------------------------------------------------
-module(kylix_semantic_cli).
-export([
    run/1,
    inspect/2, impact/2, impact/3, explain/2, check/1,
    parse_symbol/1, format_output/2
]).
-export_type([cli_format/0, cli_result/0, impact_item/0]).

-type cli_format() :: human | json.
-type impact_item() :: #{
    symbol := string(),
    kind := atom(),
    certainty := atom(),
    depth := pos_integer(),
    path := [string()]
}.
-type json_val() :: binary() | integer() | boolean() | null | [json_val()] | #{binary() => json_val()}.
-type cli_result() :: {ok, #{binary() => json_val()}} | {error, #{binary() => json_val()}}.

%% -------------------------------------------------------------------
%% CLI entrypoint
%% -------------------------------------------------------------------

-spec run([string() | erlang:string()]) -> {non_neg_integer(), binary()}.
run(Args0) ->
    Args = [to_bin(A) || A <- Args0],
    {Fmt, Clean} = extract_format(Args),
    case Clean of
        [<<"inspect">>, SymBin] -> render(inspect(".", SymBin), Fmt);
        [<<"inspect">>, SymBin, Root] -> render(inspect(Root, SymBin), Fmt);
        [<<"impact">>, SymBin] -> render(impact(".", SymBin), Fmt);
        [<<"impact">>, SymBin, Root] -> render(impact(Root, SymBin), Fmt);
        [<<"explain">>, SymBin] -> render(explain(".", SymBin), Fmt);
        [<<"explain">>, SymBin, Root] -> render(explain(Root, SymBin), Fmt);
        [<<"check">>] -> render(check("."), Fmt);
        [<<"check">>, Root] -> render(check(Root), Fmt);
        _ ->
            {2, <<"usage: kylix semantic inspect|impact|explain <mod:fun/arity> [root] | check [root] [--format=json]\n">>}
    end.

-spec render(cli_result(), cli_format()) -> {non_neg_integer(), binary()}.
render({ok, Data}, Fmt) -> {0, format_output(Data, Fmt)};
render({error, Err}, Fmt) -> {1, format_output(Err, Fmt)}.

-spec extract_format([binary()]) -> {cli_format(), [binary()]}.
extract_format(Args) ->
    case lists:member(<<"--format=json">>, Args) of
        true -> {json, [A || A <- Args, A =/= <<"--format=json">>]};
        false -> {human, Args}
    end.

%% -------------------------------------------------------------------
%% Core semantic commands (shared with MCP)
%% -------------------------------------------------------------------

-spec inspect(string() | erlang:string(), string() | kylix_semantic:symbol_id()) -> cli_result().
inspect(Root, SymArg) ->
    with_snapshot_and_symbol(Root, SymArg, fun(Snap, SymId) ->
        case kylix_semantic:function(Snap, SymId) of
            {error, {not_found, _}} ->
                {error, #{<<"error">> => <<"not_found">>, <<"symbol">> => sym_to_bin(SymId)}};
            {ok, Fn} ->
                {ok, #{outgoing := Out, incoming := In}} = kylix_semantic:references(Snap, SymId),
                {ok, #{
                    <<"schema_version">> => 1,
                    <<"snapshot_id">> => unicode:characters_to_binary(Snap.snapshot_id),
                    <<"symbol">> => sym_to_bin(SymId),
                    <<"visibility">> => atom_to_binary(Fn.visibility),
                    <<"origin">> => atom_to_binary(Fn.origin),
                    <<"spec_status">> => atom_to_binary(Fn.spec_status),
                    <<"certainty">> => atom_to_binary(Fn.certainty),
                    <<"params">> => [unicode:characters_to_binary(P) || P <- Fn.spec_params],
                    <<"returns">> => unicode:characters_to_binary(Fn.spec_returns),
                    <<"file">> => unicode:characters_to_binary(Fn.span.file),
                    <<"line">> => Fn.span.line,
                    <<"routes">> => [#{<<"method">> => atom_to_binary(R.method),
                                       <<"path">> => unicode:characters_to_binary(R.path)} || R <- Fn.routes],
                    <<"calls">> => [ref_to_json(R) || R <- Out],
                    <<"callers">> => [ref_to_json(R) || R <- In]
                }}
        end
    end).

-spec impact(string() | erlang:string(), string() | kylix_semantic:symbol_id()) -> cli_result().
impact(Root, SymArg) -> impact(Root, SymArg, 5).

-spec impact(string() | erlang:string(), string() | kylix_semantic:symbol_id(), pos_integer()) -> cli_result().
impact(Root, SymArg, MaxDepth) ->
    with_snapshot_and_symbol(Root, SymArg, fun(Snap, SymId) ->
        case maps:is_key(SymId, Snap.functions) of
            false ->
                {error, #{<<"error">> => <<"not_found">>, <<"symbol">> => sym_to_bin(SymId)}};
            true ->
                Rev = build_reverse_index(Snap.references),
                {Direct, Transitive} = traverse_impact(SymId, Rev, MaxDepth),
                Unknown = [ref_to_json(R) || R <- Snap.references, R.certainty === unknown],
                {ok, #{
                    <<"schema_version">> => 1,
                    <<"snapshot_id">> => unicode:characters_to_binary(Snap.snapshot_id),
                    <<"symbol">> => sym_to_bin(SymId),
                    <<"direct_dependents">> => [impact_to_json(I) || I <- Direct],
                    <<"transitive_dependents">> => [impact_to_json(I) || I <- Transitive],
                    <<"unknown_count">> => length(Unknown),
                    <<"analysis_complete">> => Snap.completeness === complete
                }}
        end
    end).

-spec explain(string() | erlang:string(), string() | kylix_semantic:symbol_id()) -> cli_result().
explain(Root, SymArg) ->
    with_snapshot_and_symbol(Root, SymArg, fun(Snap, SymId) ->
        case kylix_semantic:function(Snap, SymId) of
            {error, {not_found, _}} ->
                {error, #{<<"error">> => <<"not_found">>, <<"symbol">> => sym_to_bin(SymId)}};
            {ok, Fn} ->
                Evidence = [
                    #{<<"fact">> => <<"spec_status">>,
                      <<"value">> => atom_to_binary(Fn.spec_status),
                      <<"certainty">> => atom_to_binary(Fn.certainty)},
                    #{<<"fact">> => <<"origin">>,
                      <<"value">> => atom_to_binary(Fn.origin),
                      <<"certainty">> => <<"proven">>},
                    #{<<"fact">> => <<"route_count">>,
                      <<"value">> => length(Fn.routes),
                      <<"certainty">> => <<"declared">>},
                    #{<<"fact">> => <<"unknown_calls">>,
                      <<"value">> => length([C || C <- Fn.calls, C.certainty === unknown]),
                      <<"certainty">> => <<"unknown">>}
                ],
                {ok, #{
                    <<"schema_version">> => 1,
                    <<"snapshot_id">> => unicode:characters_to_binary(Snap.snapshot_id),
                    <<"symbol">> => sym_to_bin(SymId),
                    <<"evidence">> => Evidence,
                    <<"completeness">> => atom_to_binary(Snap.completeness)
                }}
        end
    end).

-spec check(string() | erlang:string()) -> cli_result().
check(Root) ->
    case kylix_semantic:project(Root) of
        {error, Err} ->
            {error, #{<<"error">> => <<"invalid_project">>, <<"detail">> => iolist_to_binary(io_lib:format("~0tp", [Err]))}};
        {ok, Snap} ->
            SnapId = unicode:characters_to_binary(Snap.snapshot_id),
            Diags = [kylix_diag:to_map(kylix_diag:from_semantic_diag(D, SnapId)) || D <- Snap.diagnostics],
            {ok, #{
                <<"schema_version">> => 1,
                <<"snapshot_id">> => SnapId,
                <<"status">> => case Diags of [] -> <<"ok">>; _ -> <<"errors">> end,
                <<"completeness">> => atom_to_binary(Snap.completeness),
                <<"module_count">> => maps:size(Snap.modules),
                <<"function_count">> => maps:size(Snap.functions),
                <<"route_count">> => length(Snap.routes),
                <<"unknown_count">> => Snap.unknown_count,
                <<"diagnostic_count">> => length(Diags),
                <<"diagnostics">> => Diags
            }}
    end.

%% -------------------------------------------------------------------
%% Reverse graph traversal with cycle detection
%% -------------------------------------------------------------------

-spec build_reverse_index([kylix_semantic:reference_info()]) -> #{kylix_semantic:symbol_id() => [kylix_semantic:reference_info()]}.
build_reverse_index(Refs) ->
    lists:foldl(fun(R, Acc) ->
        case R.target of
            none -> Acc;
            Target -> Acc#{Target => [R | maps:get(Target, Acc, [])]}
        end
    end, #{}, Refs).

-spec traverse_impact(kylix_semantic:symbol_id(),
                      #{kylix_semantic:symbol_id() => [kylix_semantic:reference_info()]},
                      pos_integer()) -> {[impact_item()], [impact_item()]}.
traverse_impact(Start, Rev, MaxDepth) ->
    RootPath = [sym_to_bin(Start)],
    Visited0 = #{Start => true},
    Queue0 = [{Start, 0, RootPath}],
    {All, _} = bfs_impact(Queue0, Rev, MaxDepth, Visited0, []),
    Direct = [I || I <- All, I.depth === 1],
    Trans = [I || I <- All, I.depth > 1],
    {Direct, Trans}.

-spec bfs_impact([{kylix_semantic:symbol_id(), non_neg_integer(), [string()]}],
                 #{kylix_semantic:symbol_id() => [kylix_semantic:reference_info()]},
                 pos_integer(),
                 #{kylix_semantic:symbol_id() => boolean()},
                 [impact_item()]) -> {[impact_item()], #{kylix_semantic:symbol_id() => boolean()}}.
bfs_impact([], _Rev, _MaxDepth, Visited, Acc) ->
    {lists:reverse(Acc), Visited};
bfs_impact([{_Sym, Depth, _Path} | Rest], Rev, MaxDepth, Visited, Acc) when Depth >= MaxDepth ->
    bfs_impact(Rest, Rev, MaxDepth, Visited, Acc);
bfs_impact([{Sym, Depth, Path} | Rest], Rev, MaxDepth, Visited, Acc) ->
    Incoming = maps:get(Sym, Rev, []),
    {NewNodesRev, NextV, NextAcc} = lists:foldl(fun(R, {N0, V0, A0}) ->
        Src = R.source,
        case maps:is_key(Src, V0) of
            true -> {N0, V0, A0};
            false ->
                SrcBin = sym_to_bin(Src),
                NewPath = Path ++ [SrcBin],
                Item = #{symbol => SrcBin, kind => R.kind, certainty => R.certainty,
                         depth => Depth + 1, path => NewPath},
                {[{Src, Depth + 1, NewPath} | N0], V0#{Src => true}, [Item | A0]}
        end
    end, {[], Visited, Acc}, Incoming),
    bfs_impact(Rest ++ lists:reverse(NewNodesRev), Rev, MaxDepth, NextV, NextAcc).

%% -------------------------------------------------------------------
%% Helpers & formatting
%% -------------------------------------------------------------------

-spec with_snapshot_and_symbol(string() | erlang:string(),
                               string() | kylix_semantic:symbol_id(),
                               fun((kylix_semantic:project_snapshot(), kylix_semantic:symbol_id()) -> cli_result())) -> cli_result().
with_snapshot_and_symbol(Root, SymArg, Fun) ->
    case kylix_semantic:project(Root) of
        {error, Err} ->
            {error, #{<<"error">> => <<"invalid_project">>, <<"detail">> => iolist_to_binary(io_lib:format("~0tp", [Err]))}};
        {ok, Snap} ->
            case resolve_sym(SymArg) of
                {ok, SymId} -> Fun(Snap, SymId);
                error -> {error, #{<<"error">> => <<"invalid_symbol">>, <<"symbol">> => to_bin(SymArg)}}
            end
    end.

-spec resolve_sym(string() | kylix_semantic:symbol_id()) -> {ok, kylix_semantic:symbol_id()} | error.
resolve_sym({M, F, A} = Sym) when is_atom(M), is_atom(F), is_integer(A), A >= 0 -> {ok, Sym};
resolve_sym(Bin) when is_binary(Bin) -> parse_symbol(Bin);
resolve_sym(_) -> error.

-spec parse_symbol(string()) -> {ok, kylix_semantic:symbol_id()} | error.
parse_symbol(Bin) ->
    case binary:split(Bin, <<":">>) of
        [ModBin, Rest] ->
            case binary:split(Rest, <<"/">>) of
                [FnBin, ArityBin] ->
                    try
                        M = binary_to_existing_atom(ModBin, utf8),
                        F = binary_to_existing_atom(FnBin, utf8),
                        A = binary_to_integer(ArityBin),
                        case A >= 0 of
                            true -> {ok, {M, F, A}};
                            false -> error
                        end
                    catch error:_ -> error
                    end;
                _ -> error
            end;
        _ -> error
    end.

-spec sym_to_bin(kylix_semantic:symbol_id() | string()) -> binary().
sym_to_bin({M, F, A}) ->
    iolist_to_binary([atom_to_binary(M), <<":">>, atom_to_binary(F), <<"/">>, integer_to_binary(A)]);
sym_to_bin(B) when is_binary(B) -> B.

-spec ref_to_json(kylix_semantic:reference_info()) -> #{binary() => json_val()}.
ref_to_json(R) ->
    #{
        <<"source">> => sym_to_bin(R.source),
        <<"target">> => case R.target of none -> null; T -> sym_to_bin(T) end,
        <<"kind">> => atom_to_binary(R.kind),
        <<"certainty">> => atom_to_binary(R.certainty),
        <<"reason">> => atom_to_binary(R.reason),
        <<"file">> => unicode:characters_to_binary(R.span.file),
        <<"line">> => R.span.line
    }.

-spec impact_to_json(impact_item()) -> #{binary() => json_val()}.
impact_to_json(I) ->
    #{
        <<"symbol">> => I.symbol,
        <<"kind">> => atom_to_binary(I.kind),
        <<"certainty">> => atom_to_binary(I.certainty),
        <<"depth">> => I.depth,
        <<"path">> => I.path
    }.

-spec format_output(#{binary() => json_val()}, cli_format()) -> binary().
format_output(Map, json) ->
    iolist_to_binary([json:encode(Map), <<"\n">>]);
format_output(#{<<"error">> := Err} = Map, human) ->
    Detail = case maps:find(<<"symbol">>, Map) of
        {ok, S} -> [<<": ">>, S];
        error -> case maps:find(<<"detail">>, Map) of {ok, D} -> [<<": ">>, D]; error -> [] end
    end,
    iolist_to_binary([<<"error: ">>, Err, Detail, <<"\n">>]);
format_output(#{<<"calls">> := Calls, <<"callers">> := Callers, <<"routes">> := Routes} = Map, human) ->
    Sym = maps:get(<<"symbol">>, Map),
    Vis = maps:get(<<"visibility">>, Map),
    File = maps:get(<<"file">>, Map),
    Line = integer_to_binary(maps:get(<<"line">>, Map)),
    Status = maps:get(<<"spec_status">>, Map),
    Params = iolist_to_binary(lists:join(<<", ">>, maps:get(<<"params">>, Map, []))),
    Ret = maps:get(<<"returns">>, Map, <<>>),
    RouteLines = [[<<"  Rota: ">>, string:uppercase(maps:get(<<"method">>, R)), <<" ">>, maps:get(<<"path">>, R), <<"\n">>] || R <- Routes],
    CallList = [case maps:get(<<"target">>, C) of null -> <<"<unknown>">>; T -> T end || C <- Calls],
    CallerList = [maps:get(<<"source">>, C) || C <- Callers],
    iolist_to_binary([
        Sym, <<"  ">>, Vis, <<"\n">>,
        <<"  Fonte: ">>, File, <<":">>, Line, <<"\n">>,
        <<"  Contrato (">>, Status, <<"): (">>, Params, <<") -> ">>, Ret, <<"\n">>,
        RouteLines,
        <<"  Chamadas: ">>, lists:join(<<", ">>, lists:usort(CallList)), <<"\n">>,
        <<"  Chamadores: ">>, lists:join(<<", ">>, lists:usort(CallerList)), <<"\n">>
    ]);
format_output(#{<<"direct_dependents">> := Direct, <<"transitive_dependents">> := Trans} = Map, human) ->
    Sym = maps:get(<<"symbol">>, Map),
    Unk = integer_to_binary(maps:get(<<"unknown_count">>, Map, 0)),
    DLines = [[<<"  [direto] ">>, maps:get(<<"symbol">>, I), <<"\n">>] || I <- Direct],
    TLines = [[<<"  [transitivo d=">>, integer_to_binary(maps:get(<<"depth">>, I)), <<"] ">>, maps:get(<<"symbol">>, I), <<"\n">>] || I <- Trans],
    iolist_to_binary([
        <<"Impacto de ">>, Sym, <<" (unknown: ">>, Unk, <<")\n">>,
        DLines, TLines
    ]);
format_output(#{<<"evidence">> := Ev} = Map, human) ->
    Sym = maps:get(<<"symbol">>, Map),
    ELines = [[<<"  - ">>, maps:get(<<"fact">>, E), <<": ">>,
               format_ev_val(maps:get(<<"value">>, E)),
               <<" [">>, maps:get(<<"certainty">>, E), <<"]\n">>] || E <- Ev],
    iolist_to_binary([<<"Explicação de ">>, Sym, <<"\n">>, ELines]);
format_output(#{<<"status">> := Status, <<"diagnostic_count">> := DC} = Map, human) ->
    iolist_to_binary([
        <<"check: ">>, Status,
        <<" (modules=">>, integer_to_binary(maps:get(<<"module_count">>, Map, 0)),
        <<" functions=">>, integer_to_binary(maps:get(<<"function_count">>, Map, 0)),
        <<" routes=">>, integer_to_binary(maps:get(<<"route_count">>, Map, 0)),
        <<" unknown=">>, integer_to_binary(maps:get(<<"unknown_count">>, Map, 0)),
        <<" diagnostics=">>, integer_to_binary(DC), <<")\n">>
    ]);
format_output(Map, human) ->
    Lines = [io_lib:format("~ts: ~tp~n", [K, V]) || {K, V} <- lists:sort(maps:to_list(Map))],
    iolist_to_binary(Lines).

-spec format_ev_val(json_val()) -> binary().
format_ev_val(B) when is_binary(B) -> B;
format_ev_val(I) when is_integer(I) -> integer_to_binary(I);
format_ev_val(V) -> iolist_to_binary(io_lib:format("~tp", [V])).

-spec to_bin(string() | erlang:string()) -> binary().
to_bin(X) when is_binary(X) -> X;
to_bin(X) when is_list(X) -> unicode:characters_to_binary(X).
