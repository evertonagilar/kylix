%%%-------------------------------------------------------------------
%%% Kylix Semantic Engine (#189)
%%% Read-only semantic snapshot, symbols, types, routes, and reference
%%% graph built directly from compiler facts (kylix_ks) and BEAM chunks
%%% (KSpc / abstract_code / exports) without executing project code.
%%%-------------------------------------------------------------------
-module(kylix_semantic).
-export([project/1, project/2, module/2, function/2, references/2, routes/1, sqls/1, to_map/1]).
-export_type([project_snapshot/0, symbol_id/0, module_info/0, function_info/0,
              type_info/0, route_info/0, sql_info/0, reference_info/0, dependency_info/0,
              semantic_error/0]).

-define(SCHEMA_VERSION, 1).

-type symbol_id() :: {module(), atom(), arity()}.
-type origin() :: authored | generated | imported | external.
-type certainty() :: declared | proven | inferred | resolved | unknown.
-type lang() :: ks | erl | beam.

-type span() :: #{file := erlang:string(), line := pos_integer(), column := pos_integer()}.
-type source_info() :: #{
    id := erlang:string(),
    path := erlang:string(),
    language := lang(),
    hash := erlang:string(),
    generated := boolean()
}.
-type type_info() :: #{
    module := module(),
    name := atom(),
    arity := non_neg_integer(),
    kind := type | opaque | nominal | enum,
    exported := boolean(),
    origin := origin(),
    certainty := certainty(),
    span := span(),
    text := erlang:string()
}.
-type route_info() :: #{
    module := module(),
    path := erlang:string(),
    method := atom(),
    handler := symbol_id(),
    policy := atom(),
    span := span(),
    resolution := resolved | unresolved
}.
-type sql_info() :: #{
    module := module(),
    name := atom(),
    kind := select | insert | update | delete | ddl,
    effect := read | write | schema,
    result_mode := map | record | command,
    target_record := atom(),
    has_returning := boolean(),
    projections := [map()],
    params := [atom()],
    tables := [binary()],
    span := span()
}.
-type reference_info() :: #{
    source := symbol_id(),
    target := symbol_id() | none,
    kind := call | local_call | remote_call | fun_ref | remote_fun_ref | route | dynamic,
    certainty := resolved | unknown,
    reason := none | dynamic_apply | dynamic_callee | unresolved_module | unresolved_handler,
    span := span()
}.
-type dependency_info() :: #{
    from := module(),
    to := module(),
    kind := call | route,
    certainty := resolved | unknown
}.
-type function_info() :: #{
    id := symbol_id(),
    module := module(),
    name := atom(),
    arity := arity(),
    visibility := public | private,
    origin := origin(),
    spec_status := declared | missing | unknown,
    spec_params := [erlang:string()],
    spec_returns := erlang:string(),
    certainty := certainty(),
    span := span(),
    routes := [route_info()],
    calls := [reference_info()]
}.
-type module_info() :: #{
    name := module(),
    language := lang(),
    origin := origin(),
    source_id := erlang:string(),
    path := erlang:string(),
    exports := all | [{atom(), arity()}],
    export_types := [{atom(), arity()}],
    includes := [erlang:string()],
    completeness := complete | partial,
    collision := boolean()
}.
-type diagnostic_entry() :: #{
    file := erlang:string(),
    line := pos_integer(),
    column := pos_integer(),
    message := erlang:string()
}.
-type semantic_error() ::
    {invalid_root, erlang:string()}
  | {not_found, symbol_id() | module()}
  | {ambiguous_module, module()}
  | {path_escape, erlang:string()}
  | {io_error, erlang:string()}.

-type project_options() :: #{
    beam_paths => [string() | erlang:string()],
    include_tests => boolean(),
    include_deps => boolean()
}.

-type project_snapshot() :: #{
    schema_version := pos_integer(),
    snapshot_id := erlang:string(),
    root := erlang:string(),
    compiler_version := erlang:string(),
    target := erlang:string(),
    completeness := complete | partial,
    sources := [source_info()],
    modules := #{module() => module_info()},
    functions := #{symbol_id() => function_info()},
    types := #{{module(), atom(), non_neg_integer()} => type_info()},
    routes := [route_info()],
    sqls => [sql_info()],
    references := [reference_info()],
    dependencies := [dependency_info()],
    diagnostics := [diagnostic_entry()],
    collisions := [module()],
    unknown_count := non_neg_integer()
}.

%% -------------------------------------------------------------------
%% Public API
%% -------------------------------------------------------------------

-spec project(string() | binary() | erlang:string()) -> {ok, project_snapshot()} | {error, semantic_error()}.
project(Root) -> project(Root, #{}).

-spec project(string() | binary() | erlang:string(), project_options()) -> {ok, project_snapshot()} | {error, semantic_error()}.
project(Root0, Opts) ->
    RootStr = to_chars(Root0),
    case canonical_root(RootStr) of
        {error, Err} -> {error, Err};
        {ok, Root} ->
            IncludeTests = maps:get(include_tests, Opts, true),
            IncludeDeps = maps:get(include_deps, Opts, false),
            BeamPaths = maps:get(beam_paths, Opts, []),
            SourceFiles = discover_sources(Root, IncludeTests),
            DepBeams = case IncludeDeps of
                true -> discover_beams(Root, BeamPaths);
                false -> lists:append([list_beams(to_chars(P)) || P <- BeamPaths])
            end,
            build_snapshot(Root, SourceFiles, DepBeams)
    end.

-spec module(project_snapshot(), module()) -> {ok, module_info()} | {error, semantic_error()}.
module(Snapshot, Mod) ->
    case maps:find(Mod, Snapshot.modules) of
        {ok, Info} -> {ok, Info};
        error -> {error, {not_found, Mod}}
    end.

-spec function(project_snapshot(), symbol_id()) -> {ok, function_info()} | {error, semantic_error()}.
function(Snapshot, SymId) ->
    case maps:find(SymId, Snapshot.functions) of
        {ok, Info} -> {ok, Info};
        error -> {error, {not_found, SymId}}
    end.

-spec references(project_snapshot(), symbol_id()) ->
    {ok, #{outgoing := [reference_info()], incoming := [reference_info()]}} | {error, semantic_error()}.
references(Snapshot, SymId) ->
    case maps:is_key(SymId, Snapshot.functions) of
        false -> {error, {not_found, SymId}};
        true ->
            Out = [from R in Snapshot.references where R.source === SymId select R],
            In = [from R in Snapshot.references where R.target === SymId select R],
            {ok, #{outgoing => Out, incoming => In}}
    end.

-spec routes(project_snapshot()) -> [route_info()].
routes(Snapshot) -> Snapshot.routes.

-spec sqls(project_snapshot()) -> [sql_info()].
sqls(Snapshot) -> maps:get(sqls, Snapshot, []).

-spec to_map(project_snapshot()) -> #{binary() => binary() | integer() | boolean() | [map()]}.
to_map(Snapshot) ->
    Sqls = sqls(Snapshot),
    #{
        <<"schema_version">> => Snapshot.schema_version,
        <<"snapshot_id">> => unicode:characters_to_binary(Snapshot.snapshot_id),
        <<"root">> => unicode:characters_to_binary(Snapshot.root),
        <<"compiler_version">> => unicode:characters_to_binary(Snapshot.compiler_version),
        <<"target">> => unicode:characters_to_binary(Snapshot.target),
        <<"completeness">> => atom_to_binary(Snapshot.completeness),
        <<"module_count">> => maps:size(Snapshot.modules),
        <<"function_count">> => maps:size(Snapshot.functions),
        <<"type_count">> => maps:size(Snapshot.types),
        <<"route_count">> => length(Snapshot.routes),
        <<"sql_count">> => length(Sqls),
        <<"reference_count">> => length(Snapshot.references),
        <<"dependency_count">> => length(Snapshot.dependencies),
        <<"diagnostic_count">> => length(Snapshot.diagnostics),
        <<"unknown_count">> => Snapshot.unknown_count,
        <<"collisions">> => [atom_to_binary(M) || M <- Snapshot.collisions],
        <<"routes">> => [route_to_map(R) || R <- Snapshot.routes],
        <<"sqls">> => [sql_to_map(S) || S <- Sqls],
        <<"diagnostics">> => [diag_to_map(D) || D <- Snapshot.diagnostics]
    }.

-spec sql_to_map(sql_info()) -> #{binary() => binary() | integer() | boolean() | [binary()]}.
sql_to_map(S) ->
    #{
        <<"module">> => atom_to_binary(S.module),
        <<"name">> => atom_to_binary(S.name),
        <<"kind">> => atom_to_binary(S.kind),
        <<"effect">> => atom_to_binary(S.effect),
        <<"result_mode">> => atom_to_binary(S.result_mode),
        <<"target_record">> => atom_to_binary(S.target_record),
        <<"has_returning">> => S.has_returning,
        <<"params">> => [atom_to_binary(P) || P <- S.params],
        <<"tables">> => S.tables,
        <<"file">> => unicode:characters_to_binary(S.span.file),
        <<"line">> => S.span.line,
        <<"column">> => S.span.column
    }.

-spec route_to_map(route_info()) -> #{binary() => binary() | integer()}.
route_to_map(R) ->
    {M, F, A} = R.handler,
    #{
        <<"module">> => atom_to_binary(R.module),
        <<"path">> => unicode:characters_to_binary(R.path),
        <<"method">> => atom_to_binary(R.method),
        <<"handler">> => format_symbol(M, F, A),
        <<"policy">> => atom_to_binary(R.policy),
        <<"resolution">> => atom_to_binary(R.resolution),
        <<"file">> => unicode:characters_to_binary(R.span.file),
        <<"line">> => R.span.line,
        <<"column">> => R.span.column
    }.

-spec diag_to_map(diagnostic_entry()) -> #{binary() => binary() | integer()}.
diag_to_map(D) ->
    #{
        <<"file">> => unicode:characters_to_binary(D.file),
        <<"line">> => D.line,
        <<"column">> => D.column,
        <<"message">> => unicode:characters_to_binary(D.message)
    }.

-spec format_symbol(module(), atom(), arity()) -> binary().
format_symbol(M, F, A) ->
    iolist_to_binary([atom_to_binary(M), <<":">>, atom_to_binary(F), <<"/">>, integer_to_binary(A)]).

%% -------------------------------------------------------------------
%% Snapshot construction
%% -------------------------------------------------------------------

-spec build_snapshot(erlang:string(), [erlang:string()], [erlang:string()]) ->
    {ok, project_snapshot()} | {error, semantic_error()}.
build_snapshot(Root, SourceFiles, BeamFiles) ->
    SrcEntries = [load_source_entry(Root, F) || F <- lists:sort(SourceFiles)],
    BeamEntries = [load_beam_entry(Root, B) || B <- lists:sort(BeamFiles)],
    AllEntries = SrcEntries ++ BeamEntries,
    Sources = [S || {S, _, _, _, _, _, _} <- AllEntries],
    {Modules, Collisions} = merge_modules(AllEntries),
    Types = merge_types(AllEntries),
    {RawFuncs, RawRoutes, RawSqls, RawDiags} = merge_entities(AllEntries),
    ResolvedRoutes = [resolve_route(R, RawFuncs) || R <- RawRoutes],
    RouteByHandler = index_routes(ResolvedRoutes),
    RawRefs = build_references(AllEntries, Modules, RawFuncs, ResolvedRoutes),
    Functions = attach_func_details(RawFuncs, RouteByHandler, RawRefs),
    Deps = derive_dependencies(RawRefs, Modules),
    UnknownCount = length([R || R <- RawRefs, R.certainty === unknown]),
    Completeness = case RawDiags === [] andalso Collisions === [] andalso UnknownCount === 0 of
        true -> complete;
        false -> partial
    end,
    Target = case os:getenv(~s"KYLIX_TARGET") of false -> ~s"default"; T -> T end,
    CompilerVsn = compiler_version(),
    SnapId = compute_snapshot_id(Sources, CompilerVsn, Target),
    {ok, #{
        schema_version => ?SCHEMA_VERSION,
        snapshot_id => SnapId,
        root => Root,
        compiler_version => CompilerVsn,
        target => Target,
        completeness => Completeness,
        sources => Sources,
        modules => Modules,
        functions => Functions,
        types => Types,
        routes => ResolvedRoutes,
        sqls => RawSqls,
        references => RawRefs,
        dependencies => Deps,
        diagnostics => RawDiags,
        collisions => Collisions,
        unknown_count => UnknownCount
    }}.

-spec compiler_version() -> erlang:string().
compiler_version() ->
    case application:get_key(kylix, vsn) of
        {ok, V} when is_list(V) -> V;
        _ -> "1.0.5"
    end.

-spec compute_snapshot_id([source_info()], erlang:string(), erlang:string()) -> erlang:string().
compute_snapshot_id(Sources, CompilerVsn, Target) ->
    Payload = [integer_to_list(?SCHEMA_VERSION), "|", CompilerVsn, "|", Target, "|",
               [[S.path, ":", S.hash, ";"] || S <- Sources]],
    hex(crypto:hash(sha256, unicode:characters_to_binary(Payload))).

-spec hex(binary()) -> erlang:string().
hex(Bin) ->
    lists:flatten([io_lib:format("~2.16.0b", [B]) || <<B:8>> <= Bin]).

%% -------------------------------------------------------------------
%% Safe file discovery & path containment
%% -------------------------------------------------------------------

-spec canonical_root(erlang:string()) -> {ok, erlang:string()} | {error, semantic_error()}.
canonical_root(RootStr) ->
    Abs = filename:absname(RootStr),
    case filelib:is_dir(Abs) of
        true -> {ok, normalize_path(Abs)};
        false -> {error, {invalid_root, RootStr}}
    end.

-spec normalize_path(erlang:string()) -> erlang:string().
normalize_path(Path) ->
    Parts = filename:split(filename:absname(Path)),
    filename:join(resolve_dots(Parts, [])).

-spec resolve_dots([erlang:string()], [erlang:string()]) -> [erlang:string()].
resolve_dots([], Acc) -> lists:reverse(Acc);
resolve_dots(["." | Rest], Acc) -> resolve_dots(Rest, Acc);
resolve_dots([".." | Rest], [_ | Acc]) -> resolve_dots(Rest, Acc);
resolve_dots([".." | Rest], []) -> resolve_dots(Rest, []);
resolve_dots([Part | Rest], Acc) -> resolve_dots(Rest, [Part | Acc]).

-spec is_within_root(erlang:string(), erlang:string()) -> boolean().
is_within_root(Root, Path) ->
    NormRoot = normalize_path(Root),
    NormPath = normalize_path(Path),
    NormPath === NormRoot orelse lists:prefix(NormRoot ++ ~s"/", NormPath).

-spec is_sensitive_or_ignored(erlang:string()) -> boolean().
is_sensitive_or_ignored(RelPath) ->
    Parts = filename:split(RelPath),
    Base = filename:basename(RelPath),
    lists:any(fun(P) ->
        P in [~s".git", ~s"build", ~s"node_modules", ~s"_build", ~s"deps", ~s"data", ~s".cache"]
    end, Parts)
    orelse Base === ~s".env"
    orelse lists:prefix(~s".env.", Base)
    orelse lists:suffix(~s".pem", Base)
    orelse lists:suffix(~s".key", Base)
    orelse lists:suffix(~s".db", Base).

-spec discover_sources(erlang:string(), boolean()) -> [erlang:string()].
discover_sources(Root, IncludeTests) ->
    walk_dir(Root, Root, IncludeTests, []).

-spec walk_dir(erlang:string(), erlang:string(), boolean(), [erlang:string()]) -> [erlang:string()].
walk_dir(Root, Dir, IncludeTests, Acc) ->
    case file:list_dir(Dir) of
        {ok, Names} ->
            lists:foldl(fun(Name, A) ->
                Full = filename:join(Dir, Name),
                Rel = relative_path(Root, Full),
                case is_sensitive_or_ignored(Rel) orelse not is_safe_symlink(Root, Full) of
                    true -> A;
                    false ->
                        case filelib:is_dir(Full) of
                            true ->
                                SkipTest = (not IncludeTests) andalso (Name === ~s"test"),
                                case SkipTest of
                                    true -> A;
                                    false -> walk_dir(Root, Full, IncludeTests, A)
                                end;
                            false ->
                                case lists:suffix(~s".ks", Name) orelse lists:suffix(~s".erl", Name) of
                                    true -> [Full | A];
                                    false -> A
                                end
                        end
                end
            end, Acc, lists:sort(Names));
        {error, _} -> Acc
    end.

-spec is_safe_symlink(erlang:string(), erlang:string()) -> boolean().
is_safe_symlink(Root, Full) ->
    case file:read_link_all(Full) of
        {ok, Target} ->
            Resolved = case filename:pathtype(Target) of
                absolute -> normalize_path(Target);
                _ -> normalize_path(filename:join(filename:dirname(Full), Target))
            end,
            is_within_root(Root, Resolved);
        {error, _} -> true
    end.

-spec discover_beams(erlang:string(), [string() | erlang:string()]) -> [erlang:string()].
discover_beams(Root, ExtraPaths) ->
    Default = [filename:join([Root, ~s"build", ~s"deps"]), filename:join([Root, ~s"deps"])],
    lists:usort(lists:append([list_beams(to_chars(P)) || P <- Default ++ ExtraPaths])).

-spec list_beams(erlang:string()) -> [erlang:string()].
list_beams(Path) ->
    case filelib:is_regular(Path) andalso lists:suffix(~s".beam", Path) of
        true -> [Path];
        false ->
            case filelib:is_dir(Path) of
                true -> filelib:wildcard(filename:join(Path, ~s"**/*.beam"));
                false -> []
            end
    end.

-spec relative_path(erlang:string(), erlang:string()) -> erlang:string().
relative_path(Root, Full) ->
    NormRoot = normalize_path(Root) ++ ~s"/",
    NormFull = normalize_path(Full),
    case lists:prefix(NormRoot, NormFull) of
        true -> lists:nthtail(length(NormRoot), NormFull);
        false -> filename:basename(NormFull)
    end.

-spec file_hash(erlang:string()) -> erlang:string().
file_hash(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> hex(crypto:hash(sha256, Bin));
        {error, _} -> "missing"
    end.

%% -------------------------------------------------------------------
%% Source & BEAM loading (zero code execution)
%% -------------------------------------------------------------------

-type raw_entry() :: {source_info(), module_info() | none, [type_info()], [function_info()], [route_info()], [sql_info()], [diagnostic_entry()]}.

-spec load_source_entry(erlang:string(), erlang:string()) -> raw_entry().
load_source_entry(Root, File) ->
    Rel = relative_path(Root, File),
    Hash = file_hash(File),
    Lang = lists:suffix(~s".ks", File) ? ks : erl,
    SrcInfo = #{id => Rel, path => Rel, language => Lang, hash => Hash, generated => false},
    case kylix_ks:facts(File) of
        {ok, F} ->
            Mod = F.module,
            Diags = [#{file => Rel, line => E.line, column => E.column, message => E.message} || E <- F.errors],
            case Mod of
                none ->
                    {SrcInfo, none, [], [], [], [], Diags};
                _ ->
                    ModInfo = #{name => Mod, language => Lang, origin => authored,
                        source_id => Rel, path => Rel,
                        exports => F.exports, export_types => F.export_types,
                        includes => F.includes, completeness => F.completeness,
                        collision => false},
                    Types = [#{module => Mod, name => T.name, arity => T.arity, kind => T.kind,
                        exported => T.exported, origin => authored, certainty => declared,
                        span => #{file => Rel, line => T.line, column => T.column},
                        text => T.text} || T <- F.types],
                    Funcs = [#{id => {Mod, Fn.name, Fn.arity}, module => Mod, name => Fn.name,
                        arity => Fn.arity, visibility => Fn.visibility, origin => Fn.origin,
                        spec_status => Fn.spec_status, spec_params => Fn.spec_params,
                        spec_returns => Fn.spec_returns,
                        certainty => Fn.spec_status === declared ? declared : unknown,
                        span => #{file => Rel, line => Fn.line, column => Fn.column},
                        routes => [],
                        calls => [raw_call_to_ref(Mod, Fn.name, Fn.arity, Rel, C) || C <- Fn.calls]}
                        || Fn <- F.functions],
                    Routes = lists:append([[#{module => Mod, path => R.path, method => M,
                        handler => {Mod, R.handler, 1},
                        policy => maps:get(policy, R, none),
                        span => #{file => Rel, line => R.line, column => R.column},
                        resolution => resolved} || M <- R.methods] || R <- F.routes]),
                    Sqls = [#{module => Mod, name => S.name, kind => S.kind, effect => S.effect,
                        result_mode => S.result_mode, target_record => S.target_record,
                        has_returning => S.has_returning, projections => S.projections,
                        params => S.params, tables => S.tables,
                        span => #{file => Rel, line => S.line, column => S.column}}
                        || S <- maps:get(sqls, F, [])],
                    {SrcInfo, ModInfo, Types, Funcs, Routes, Sqls, Diags}
            end;
        {error, E} ->
            {SrcInfo, none, [], [], [], [], [#{file => Rel, line => E.line, column => E.column, message => E.message}]}
    end.

-spec raw_call_to_ref(module(), atom(), arity(), erlang:string(), map()) -> reference_info().
raw_call_to_ref(Mod, Fn, Arity, Rel, C) ->
    Target = case C.certainty of
        unknown -> none;
        resolved ->
            case C.module of
                self -> {Mod, C.name, C.arity};
                M when is_atom(M) -> {M, C.name, C.arity};
                _ -> none
            end
    end,
    Kind = case C.kind of
        local -> local_call;
        remote -> remote_call;
        fun_ref -> fun_ref;
        remote_fun_ref -> remote_fun_ref;
        dynamic -> dynamic
    end,
    #{source => {Mod, Fn, Arity}, target => Target, kind => Kind,
      certainty => C.certainty, reason => C.reason,
      span => #{file => Rel, line => C.line, column => C.column}}.

-spec load_beam_entry(erlang:string(), erlang:string()) -> raw_entry().
load_beam_entry(Root, BeamPath) ->
    Rel = relative_path(Root, BeamPath),
    Hash = file_hash(BeamPath),
    SrcInfo = #{id => Rel, path => Rel, language => beam, hash => Hash, generated => true},
    KSpc = [$K, $S, $p, $c],
    case beam_lib:chunks(BeamPath, [exports, KSpc, abstract_code, attributes], [allow_missing_chunks]) of
        {ok, {Mod, Chunks}} ->
            Exports = case lists:keyfind(exports, 1, Chunks) of
                {exports, Ex} when is_list(Ex) -> Ex;
                _ -> []
            end,
            Kept = case lists:keyfind(KSpc, 1, Chunks) of
                {KSpc, B} when is_binary(B) ->
                    try binary_to_term(B, [safe]) catch error:_ -> [] end;
                _ -> []
            end,
            Forms = case Kept of
                Fs when is_list(Fs), Fs =/= [] -> Fs;
                _ ->
                    case lists:keyfind(abstract_code, 1, Chunks) of
                        {abstract_code, {_, AbFs}} when is_list(AbFs) -> AbFs;
                        _ -> []
                    end
            end,
            HasMeta = Forms =/= [],
            ExportTypes = lists:append([L || {attribute, _, export_type, L} <- Forms]),
            ModInfo = #{name => Mod, language => beam, origin => external,
                source_id => Rel, path => Rel,
                exports => Exports, export_types => ExportTypes,
                includes => [],
                completeness => HasMeta ? complete : partial,
                collision => false},
            Specs = beam_specs(Forms),
            Funcs = [begin
                {St, Ps, Ret} = case maps:find({F, A}, Specs) of
                    {ok, {PList, RText}} -> {declared, PList, RText};
                    error -> {unknown, [], ""}
                end,
                #{id => {Mod, F, A}, module => Mod, name => F, arity => A,
                  visibility => public, origin => external,
                  spec_status => St, spec_params => Ps, spec_returns => Ret,
                  certainty => St === declared ? declared : unknown,
                  span => #{file => Rel, line => 1, column => 1},
                  routes => [], calls => []}
            end || {F, A} <- Exports],
            Types = [#{module => Mod, name => TN, arity => length(Vars), kind => TK,
                exported => {TN, length(Vars)} in ExportTypes,
                origin => external, certainty => declared,
                span => #{file => Rel, line => 1, column => 1},
                text => lists:flatten(io_lib:format("~tp/~w", [TN, length(Vars)]))}
                || {attribute, _, TK, {TN, _, Vars}} <- Forms,
                   TK === type orelse TK === opaque orelse TK === nominal],
            {SrcInfo, ModInfo, Types, Funcs, [], [], []};
        {error, _, Reason} ->
            {SrcInfo, none, [], [], [], [],
             [#{file => Rel, line => 1, column => 1, message => lists:flatten(io_lib:format("beam read error: ~0tp", [Reason]))}]}
    end.

-spec beam_specs([tuple()]) -> #{{atom(), arity()} => {[erlang:string()], erlang:string()}}.
beam_specs(Forms) ->
    lists:foldl(fun(Form, Acc) ->
        case Form of
            {attribute, _, spec, {{F, A}, [FunType | _]}} ->
                Acc#{{F, A} => format_beam_fun_type(FunType)};
            {attribute, _, spec, {{_M, F, A}, [FunType | _]}} ->
                Acc#{{F, A} => format_beam_fun_type(FunType)};
            _ -> Acc
        end
    end, #{}, Forms).

-spec format_beam_fun_type(tuple()) -> {[erlang:string()], erlang:string()}.
format_beam_fun_type({type, _, 'fun', [{type, _, product, Args}, Ret]}) ->
    {[erl_pp_type(A) || A <- Args], erl_pp_type(Ret)};
format_beam_fun_type({type, _, bounded_fun, [Inner, _]}) ->
    format_beam_fun_type(Inner);
format_beam_fun_type(_) -> {[], "unknown"}.

-spec erl_pp_type(tuple()) -> erlang:string().
erl_pp_type({type, _, N, []}) -> atom_to_list(N) ++ ~s"()";
erl_pp_type({type, _, N, Args}) when is_list(Args) ->
    atom_to_list(N) ++ ~s"(" ++ lists:flatten(lists:join(~s", ", [erl_pp_type(A) || A <- Args, is_tuple(A)])) ++ ~s")";
erl_pp_type({remote_type, _, [{atom, _, M}, {atom, _, N}, Args]}) ->
    atom_to_list(M) ++ ~s":" ++ atom_to_list(N) ++ ~s"(" ++ lists:flatten(lists:join(~s", ", [erl_pp_type(A) || A <- Args, is_tuple(A)])) ++ ~s")";
erl_pp_type({atom, _, A}) -> atom_to_list(A);
erl_pp_type({integer, _, I}) -> integer_to_list(I);
erl_pp_type({var, _, V}) -> atom_to_list(V);
erl_pp_type(_) -> ~s"unknown".

%% -------------------------------------------------------------------
%% Graph & entity assembly
%% -------------------------------------------------------------------

-spec merge_modules([raw_entry()]) -> {#{module() => module_info()}, [module()]}.
merge_modules(Entries) ->
    lists:foldl(fun({_, ModInfo, _, _, _, _, _}, {Acc, Cols}) ->
        case ModInfo of
            none -> {Acc, Cols};
            #{name := Name} ->
                case maps:is_key(Name, Acc) of
                    true ->
                        Prev = map_get(Name, Acc),
                        {Acc#{Name => Prev#{collision => true}}, lists:usort([Name | Cols])};
                    false ->
                        {Acc#{Name => ModInfo}, Cols}
                end
        end
    end, {#{}, []}, Entries).

-spec merge_types([raw_entry()]) -> #{{module(), atom(), non_neg_integer()} => type_info()}.
merge_types(Entries) ->
    lists:foldl(fun({_, _, Ts, _, _, _, _}, Acc) ->
        lists:foldl(fun(T, A) ->
            A#{{T.module, T.name, T.arity} => T}
        end, Acc, Ts)
    end, #{}, Entries).

-spec merge_entities([raw_entry()]) -> {#{symbol_id() => function_info()}, [route_info()], [sql_info()], [diagnostic_entry()]}.
merge_entities(Entries) ->
    {Funcs, RoutesRev, SqlsRev, DiagsRev} = lists:foldl(fun({_, _, _, Fs, Rs, Ss, Ds}, {FAcc, RAcc, SAcc, DAcc}) ->
        FAcc1 = lists:foldl(fun(F, A) -> A#{F.id => F} end, FAcc, Fs),
        {FAcc1, lists:reverse(Rs, RAcc), lists:reverse(Ss, SAcc), lists:reverse(Ds, DAcc)}
    end, {#{}, [], [], []}, Entries),
    {Funcs, lists:reverse(RoutesRev), lists:reverse(SqlsRev), lists:reverse(DiagsRev)}.

-spec resolve_route(route_info(), #{symbol_id() => function_info()}) -> route_info().
resolve_route(R, Funcs) ->
    Res = case maps:is_key(R.handler, Funcs) of
        true -> resolved;
        false -> unresolved
    end,
    R#{resolution => Res}.

-spec index_routes([route_info()]) -> #{symbol_id() => [route_info()]}.
index_routes(Routes) ->
    lists:foldl(fun(R, Acc) ->
        Prev = maps:get(R.handler, Acc, []),
        Acc#{R.handler => [R | Prev]}
    end, #{}, Routes).

-spec build_references([raw_entry()], #{module() => module_info()}, #{symbol_id() => function_info()}, [route_info()]) ->
    [reference_info()].
build_references(Entries, _Modules, Funcs, Routes) ->
    CallRefs = lists:append([lists:append([F.calls || F <- Fs]) || {_, _, _, Fs, _, _, _} <- Entries]),
    NormCalls = [normalize_ref(R, Funcs) || R <- CallRefs],
    RouteRefs = [#{source => R.handler, target => R.handler, kind => route,
        certainty => R.resolution === resolved ? resolved : unknown,
        reason => R.resolution === resolved ? none : unresolved_handler,
        span => R.span} || R <- Routes],
    NormCalls ++ RouteRefs.

-spec normalize_ref(reference_info(), #{symbol_id() => function_info()}) -> reference_info().
normalize_ref(#{certainty := unknown} = R, _Funcs) -> R;
normalize_ref(#{target := {M, F, A} = T} = R, Funcs) ->
    case maps:is_key(T, Funcs) of
        true -> R;
        false ->
            case R.kind of
                local_call ->
                    case erlang:is_builtin(erlang, F, A) orelse erl_internal:bif(F, A) of
                        true -> R#{target => {erlang, F, A}, kind => remote_call, certainty => resolved, reason => none};
                        false -> R#{target => none, certainty => unknown, reason => unresolved_module}
                    end;
                fun_ref ->
                    case erlang:is_builtin(erlang, F, A) orelse erl_internal:bif(F, A) of
                        true -> R#{target => {erlang, F, A}, kind => remote_fun_ref, certainty => resolved, reason => none};
                        false -> R#{target => none, certainty => unknown, reason => unresolved_module}
                    end;
                _ -> R#{target => {M, F, A}}
            end
    end;
normalize_ref(R, _) -> R.

-spec attach_func_details(#{symbol_id() => function_info()}, #{symbol_id() => [route_info()]}, [reference_info()]) ->
    #{symbol_id() => function_info()}.
attach_func_details(Funcs, RouteByHandler, AllRefs) ->
    CallsBySource = lists:foldl(fun(R, Acc) ->
        case R.kind of
            route -> Acc;
            _ -> Acc#{R.source => [R | maps:get(R.source, Acc, [])]}
        end
    end, #{}, AllRefs),
    maps:map(fun(Id, F) ->
        F#{routes => lists:reverse(maps:get(Id, RouteByHandler, [])),
           calls => lists:reverse(maps:get(Id, CallsBySource, []))}
    end, Funcs).

-spec derive_dependencies([reference_info()], #{module() => module_info()}) -> [dependency_info()].
derive_dependencies(Refs, _Modules) ->
    lists:usort([#{from => element(1, R.source), to => element(1, R.target),
                   kind => R.kind === route ? route : call,
                   certainty => R.certainty}
                 || R <- Refs, R.target =/= none, element(1, R.source) =/= element(1, R.target)]).

-spec to_chars(string() | binary() | erlang:string()) -> erlang:string().
to_chars(X) when is_binary(X) -> unicode:characters_to_list(X);
to_chars(X) when is_list(X) -> X.
