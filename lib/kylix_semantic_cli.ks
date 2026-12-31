%%%-------------------------------------------------------------------
%%% Kylix Semantic CLI (#192)
%%% Read-only inspect, impact, explain, check, diff and query commands consuming
%%% kylix_semantic, kylix_diag, and kylix_semantic_provider.
%%% Supports human and deterministic JSON output (--format=json).
%%%-------------------------------------------------------------------
-module(kylix_semantic_cli).
-export([
    run/1,
    inspect/2, impact/2, impact/3, explain/2, check/1, diff/2, query/2,
    parse_symbol/1, format_output/2
]).
-export_type([cli_format/0, cli_result/0, impact_item/0]).

-type cli_format() :: human | json.
-type impact_item() :: #{
    id := kylix_semantic:symbol_id(),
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
        [<<"diff">>, Before] -> render(diff(Before, "."), Fmt);
        [<<"diff">>, Before, After] -> render(diff(Before, After), Fmt);
        [<<"query">>, Source | Options] ->
            case request(Options, #{"source" => Source}, ".") of
                {ok, Request, Root} -> render(query(Root, Request), Fmt);
                error -> usage()
            end;
        [<<"check">>] -> render(check("."), Fmt);
        [<<"check">>, Root] -> render(check(Root), Fmt);
        _ -> usage()
    end.

-spec usage() -> {2, binary()}.
usage() ->
    {2, """
        usage: kylix semantic inspect|explain <module:function/arity> [root]
               kylix semantic impact <module:function/arity | policy:module:name> [root]
               kylix semantic check [root]
               kylix semantic diff <root before> [root after]
               kylix semantic query <source> [field=value | field!=value | field~=part]... [--select=a,b] [--order=a] [--limit=N] [--cursor=C] [--root=DIR]
               all of them take --format=json

        """}.

%% The options of query, as the request of kylix_semantic_provider:search/2.
-spec request([binary()], #{binary() => json_val()}, binary()) -> {ok, #{binary() => json_val()}, binary()} | error.
request([], Request, Root) -> {ok, Request, Root};
request([Option | Rest], Request, Root) ->
    case Option of
        <<"--root=", Dir/binary>> -> request(Rest, Request, Dir);
        <<"--select=", Names/binary>> -> request(Rest, Request#{"select" => binary:split(Names, ",", [global])}, Root);
        <<"--order=", Names/binary>> -> request(Rest, Request#{"order_by" => binary:split(Names, ",", [global])}, Root);
        <<"--limit=", N/binary>> -> request(Rest, Request#{"limit" => value(N)}, Root);
        <<"--cursor=", C/binary>> -> request(Rest, Request#{"cursor" => C}, Root);
        <<"--", _/binary>> -> error;
        _ ->
            case re:run(Option, "^(\\w+)(=|!=|~=)(.*)$", [unicode, {capture, all_but_first, binary}]) of
                {match, [Field, Op, V]} ->
                    One = #{"field" => Field, "op" => case Op of "=" -> "eq"; "!=" -> "ne"; "~=" -> "contains" end, "value" => Op === "~=" ? V : value(V)},
                    request(Rest, Request#{"where" => maps:get("where", Request, []) ++ [One]}, Root);
                nomatch -> error
            end
    end.

-spec value(binary()) -> json_val().
value("true") -> true;
value("false") -> false;
value(Text) -> try binary_to_integer(Text) catch error:badarg -> Text end.

-spec render(cli_result(), cli_format()) -> {non_neg_integer(), binary()}.
%% A check that found errors is a failure, for a script or a CI; the warnings are not.
render({ok, #{"status" := "errors"} = Data}, Fmt) -> {3, format_output(Data, Fmt)};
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
impact(Root, <<"policy:", Name/binary>>, _MaxDepth) -> policy_impact(Root, Name);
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
                    <<"routes">> => routes_of([SymId | [I.id || I <- Direct ++ Transitive]], Snap),
                    <<"tests">> => tests_of([SymId | [I.id || I <- Direct ++ Transitive]], Snap),
                    <<"unknown_count">> => length(Unknown),
                    <<"analysis_complete">> => Snap.completeness === complete
                }}
        end
    end).

%% The routes that a change may reach, by their handlers.
-spec routes_of([kylix_semantic:symbol_id()], kylix_semantic:project_snapshot()) -> [#{binary() => json_val()}].
routes_of(Ids, Snap) ->
    [route_to_json(R) || R <- Snap.routes, R.handler in Ids].

-spec route_to_json(kylix_semantic:route_info()) -> #{binary() => json_val()}.
route_to_json(R) ->
    #{"method" => atom_to_binary(R.method), "path" => unicode:characters_to_binary(R.path), "handler" => sym_to_bin(R.handler),
      "policy" => atom_to_binary(R.policy), "certainty" => atom_to_binary(R.resolution)}.

%% The modules of tests from where a call gets there. They are a suggestion: with calls that are not known, only the whole
%% suite is certain.
-spec tests_of([kylix_semantic:symbol_id()], kylix_semantic:project_snapshot()) -> #{binary() => json_val()}.
tests_of(Ids, Snap) ->
    Modules = [M || {M, _, _} <- Ids],
    #{"candidates" => lists:usort([unicode:characters_to_binary(T.path) || T <- Snap.tests, T.module in Modules]),
      "coverage" => "unknown",
      "advice" => Snap.completeness === complete ? "candidates" : "whole_suite"}.

%% Who depends on a -policy: its routes and their handlers, and the callback that decides.
-spec policy_impact(string() | erlang:string(), binary()) -> cli_result().
policy_impact(Root, Name) ->
    case kylix_semantic:project(Root) of
        {error, Err} -> {error, #{"error" => "invalid_project", "detail" => ~f"{{Err:p}}"}};
        {ok, Snap} ->
            case [P || P <- Snap.policies, P.id === Name] of
                [] -> {error, #{"error" => "not_found", "symbol" => ~f"policy:{{Name}}"}};
                [P | _] ->
                    Handlers = lists:usort([R.handler || R <- P.routes]),
                    {ok, #{
                        "schema_version" => 1,
                        "snapshot_id" => unicode:characters_to_binary(Snap.snapshot_id),
                        "policy" => Name,
                        "requires" => #{"principals" => [atom_to_binary(K) || K <- P.principals], "roles" => P.roles, "permissions" => P.permissions,
                                        "authorizer" => atom_to_binary(P.authorizer)},
                        "callback" => case P.callback of none -> null; Id -> #{"symbol" => sym_to_bin(Id), "certainty" => atom_to_binary(P.resolution)} end,
                        "routes" => [route_to_json(R) || R <- P.routes],
                        "handlers" => [sym_to_bin(H) || H <- Handlers],
                        "tests" => tests_of(Handlers ++ [I.id || H <- Handlers, Rev <- [build_reverse_index(Snap.references)], {D, T} <- [traverse_impact(H, Rev, 5)], I <- D ++ T], Snap),
                        "analysis_complete" => Snap.completeness === complete
                    }}
            end
    end.

%% What changed between two folders of the same project, as a git worktree of the revision before, and who depends on it.
-spec diff(string() | erlang:string(), string() | erlang:string()) -> cli_result().
diff(Before, After) ->
    maybe
        {ok, Old} ?= kylix_semantic:project(Before),
        {ok, New} ?= kylix_semantic:project(After),
        {Added, Removed, Changed} = compared(Old.functions, New.functions, F -> {F.visibility, F.spec_status, F.spec_params, F.spec_returns}),
        {TypesAdded, TypesRemoved, TypesChanged} = compared(Old.types, New.types, T -> {T.kind, T.exported, T.text}),
        ByRoute = fun(Snap) -> #{{unicode:characters_to_binary(R.path), R.method} => R || R <- Snap.routes} end,
        {RoutesAdded, RoutesRemoved, RoutesChanged} = compared(ByRoute(Old), ByRoute(New), R -> {R.handler, R.policy}),
        Rev = build_reverse_index(New.references),
        Reached = lists:usort([I.symbol || Id <- Removed ++ Changed, {D, T} <- [traverse_impact(Id, Rev, 5)], I <- D ++ T]),
        {ok, #{
            "schema_version" => 1,
            "before" => unicode:characters_to_binary(Old.snapshot_id),
            "after" => unicode:characters_to_binary(New.snapshot_id),
            "same_sources" => Old.snapshot_id === New.snapshot_id,
            "files_changed" => files_changed(Old, New),
            "functions" => #{
                "added" => [sym_to_bin(Id) || Id <- Added],
                "removed" => [sym_to_bin(Id) || Id <- Removed],
                "contract_changed" => [#{"symbol" => sym_to_bin(Id), "before" => contract(map_get(Id, Old.functions)), "after" => contract(map_get(Id, New.functions))} || Id <- Changed]},
            "types" => #{"added" => [sym_to_bin(Id) || Id <- TypesAdded], "removed" => [sym_to_bin(Id) || Id <- TypesRemoved], "changed" => [sym_to_bin(Id) || Id <- TypesChanged]},
            "routes" => #{"added" => [route_name(R) || R <- RoutesAdded], "removed" => [route_name(R) || R <- RoutesRemoved], "changed" => [route_name(R) || R <- RoutesChanged]},
            "dependents" => Reached,
            "tests" => tests_of(Added ++ Changed ++ [Id || {M, _, _} = Id := _ <- New.functions, atom_to_binary(M) in [hd(binary:split(X, ":")) || X <- Reached]], New),
            "analysis_complete" => Old.completeness === complete andalso New.completeness === complete
        }}
    else
        {error, Err} -> {error, #{"error" => "invalid_project", "detail" => ~f"{{Err:p}}"}}
    end.

-spec compared(#{K => V}, #{K => V}, fun((V) -> tuple())) -> {Added :: [K], Removed :: [K], Changed :: [K]} when K :: term(), V :: term().
compared(Old, New, Seen) ->
    {lists:sort([K || K := _ <- New, not is_map_key(K, Old)]),
     lists:sort([K || K := _ <- Old, not is_map_key(K, New)]),
     lists:sort([K || K := V <- New, is_map_key(K, Old), Seen(V) !== Seen(map_get(K, Old))])}.

-spec files_changed(kylix_semantic:project_snapshot(), kylix_semantic:project_snapshot()) -> [binary()].
files_changed(Old, New) ->
    Hashes = fun(Snap) -> #{unicode:characters_to_binary(S.path) => S.hash || S <- Snap.sources} end,
    {Added, Removed, Changed} = compared(Hashes(Old), Hashes(New), H -> {H}),
    lists:sort(Added ++ Removed ++ Changed).

-spec contract(kylix_semantic:function_info()) -> binary().
contract(F) ->
    unicode:characters_to_binary([atom_to_binary(F.visibility), " (", lists:join(", ", F.spec_params), ") -> ", F.spec_returns]).

-spec route_name({binary(), atom()}) -> binary().
route_name({Path, Method}) -> ~f"{{string:uppercase(atom_to_binary(Method))}} {{Path}}".

%% The rows of a source of the project, see kylix_semantic_provider:search/2.
-spec query(string() | erlang:string(), kylix_semantic_provider:request()) -> cli_result().
query(Root, Request) ->
    case kylix_semantic:project(Root, #{check => maps:get("source", Request, none) === "diagnostics"}) of
        {ok, Snap} -> kylix_semantic_provider:search(Snap, Request);
        {error, Err} -> {error, #{"error" => "invalid_project", "detail" => ~f"{{Err:p}}"}}
    end.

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
    case kylix_semantic:project(Root, #{check => true}) of
        {error, Err} ->
            {error, #{<<"error">> => <<"invalid_project">>, <<"detail">> => iolist_to_binary(io_lib:format("~0tp", [Err]))}};
        {ok, Snap} ->
            SnapId = unicode:characters_to_binary(Snap.snapshot_id),
            Diags = [kylix_diag:to_map(D) || D <- Snap.diagnostics],
            Errors = length([1 || D <- Snap.diagnostics, D.severity === error]),
            {ok, #{
                <<"schema_version">> => 1,
                <<"snapshot_id">> => SnapId,
                <<"status">> => Errors === 0 ? "ok" : "errors",
                <<"error_count">> => Errors,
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
                Item = #{id => Src, symbol => SrcBin, kind => R.kind, certainty => R.certainty,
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
            case resolve_sym(SymArg, Snap) of
                {ok, SymId} -> Fun(Snap, SymId);
                {many, Ids} -> {error, #{"error" => "ambiguous_symbol", "symbol" => to_bin(SymArg), "candidates" => [sym_to_bin(Id) || Id <- Ids]}};
                error -> {error, #{<<"error">> => <<"invalid_symbol">>, <<"symbol">> => to_bin(SymArg)}}
            end
    end.

%% Without the arity it is the only function with that name, or the ones that there are.
-spec resolve_sym(string() | kylix_semantic:symbol_id(), kylix_semantic:project_snapshot()) ->
    {ok, kylix_semantic:symbol_id()} | {many, [kylix_semantic:symbol_id()]} | error.
resolve_sym({M, F, A} = Sym, _) when is_atom(M), is_atom(F), is_integer(A), A >= 0 -> {ok, Sym};
resolve_sym(Bin, Snap) when is_binary(Bin) ->
    case parse_symbol(Bin) of
        {ok, Id} -> {ok, Id};
        error ->
            case lists:sort([Id || {M, F, _} = Id := _ <- Snap.functions, ~f"{{M}}:{{F}}" === Bin]) of
                [Id] -> {ok, Id};
                [] -> error;
                Ids -> {many, Ids}
            end
    end;
resolve_sym(_, _) -> error.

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
format_output(#{"rows" := Rows, "total" := Total, "source" := Source} = Page, human) ->
    More = case maps:get("next_cursor", Page) of null -> ""; C -> ~f"  --cursor={{C}}\n" end,
    iolist_to_binary([~f"{{Source}}: {{length(Rows)}} de {{Total}}\n", [["  ", lists:join("  ", [~f"{{K}}={{format_ev_val(V)}}" || {K, V} <- lists:sort(maps:to_list(R))]), "\n"] || R <- Rows], More]);
format_output(#{"policy" := Name, "handlers" := _, "routes" := Routes, "tests" := Tests} = Map, human) ->
    Callback = case maps:get("callback", Map) of null -> ""; #{"symbol" := Id, "certainty" := Known} -> ~f"  Callback: {{Id}} [{{Known}}]\n" end,
    iolist_to_binary([~f"Impacto da política {{Name}}\n", Callback, format_routes(Routes), format_tests(Tests)]);
format_output(#{"before" := _, "functions" := Fs, "types" := Ts, "routes" := Rs, "dependents" := Reached, "tests" := Tests}, human) ->
    Part = fun(Title, Of) -> [~f"  {{Title}} {{K}}: {{changed(X)}}\n" || {K, Xs} <- lists:sort(maps:to_list(Of)), X <- Xs] end,
    iolist_to_binary(["Diferenças\n", Part("função", Fs), Part("tipo", Ts), Part("rota", Rs), [~f"  [dependente] {{X}}\n" || X <- Reached], format_tests(Tests)]);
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
        DLines, TLines, format_routes(maps:get("routes", Map, [])), format_tests(maps:get("tests", Map))
    ]);
format_output(#{<<"evidence">> := Ev} = Map, human) ->
    Sym = maps:get(<<"symbol">>, Map),
    ELines = [[<<"  - ">>, maps:get(<<"fact">>, E), <<": ">>,
               format_ev_val(maps:get(<<"value">>, E)),
               <<" [">>, maps:get(<<"certainty">>, E), <<"]\n">>] || E <- Ev],
    iolist_to_binary(["Explicação de ", Sym, "\n", ELines]);
format_output(#{<<"status">> := Status, <<"diagnostic_count">> := DC} = Map, human) ->
    iolist_to_binary([
        <<"check: ">>, Status,
        <<" (modules=">>, integer_to_binary(maps:get(<<"module_count">>, Map, 0)),
        <<" functions=">>, integer_to_binary(maps:get(<<"function_count">>, Map, 0)),
        <<" routes=">>, integer_to_binary(maps:get(<<"route_count">>, Map, 0)),
        <<" unknown=">>, integer_to_binary(maps:get(<<"unknown_count">>, Map, 0)),
        <<" diagnostics=">>, integer_to_binary(DC), <<")\n">>,
        [format_diagnostic(D) || D <- maps:get("diagnostics", Map, [])]
    ]);
format_output(Map, human) ->
    Lines = [io_lib:format("~ts: ~tp~n", [K, V]) || {K, V} <- lists:sort(maps:to_list(Map))],
    iolist_to_binary(Lines).

-spec changed(json_val()) -> binary().
changed(#{"symbol" := Id, "before" := Before, "after" := After}) -> ~f"{{Id}}  {{Before}}  =>  {{After}}";
changed(Id) -> Id.

-spec format_routes([#{binary() => json_val()}]) -> iodata().
format_routes(Routes) ->
    [~f"  [rota] {{string:uppercase(map_get(\"method\", R))}} {{map_get(\"path\", R)}} -> {{map_get(\"handler\", R)}} [{{map_get(\"policy\", R)}}]\n" || R <- Routes].

-spec format_tests(#{binary() => json_val()}) -> iodata().
format_tests(#{"candidates" := Paths, "advice" := Advice}) ->
    [[~f"  [teste] {{P}}\n" || P <- Paths], Advice === "whole_suite" ? "  Há chamadas desconhecidas: rode a suíte inteira.\n" : ""].

%% As the compiler writes it: file:line:column, that an editor opens.
-spec format_diagnostic(#{binary() => json_val()}) -> iodata().
format_diagnostic(#{"file" := File, "range" := #{"start" := #{"line" := L, "column" := C}}, "severity" := Severity, "code" := Code, "message" := Message, "fixes" := Fixes}) ->
    [~f"{{File}}:{{L}}:{{C}}: {{Severity}} [{{Code}}] {{Message}}\n", [~f"  {{map_get(\"message\", F)}}\n" || F <- Fixes]].

-spec format_ev_val(json_val()) -> binary().
format_ev_val(B) when is_binary(B) -> B;
format_ev_val(I) when is_integer(I) -> integer_to_binary(I);
format_ev_val(V) -> iolist_to_binary(io_lib:format("~tp", [V])).

-spec to_bin(string() | erlang:string()) -> binary().
to_bin(X) when is_binary(X) -> X;
to_bin(X) when is_list(X) -> unicode:characters_to_binary(X).
