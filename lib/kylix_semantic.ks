%%%-------------------------------------------------------------------
%%% Kylix Semantic Engine (#189)
%%% Read-only semantic snapshot, symbols, types, routes, and reference
%%% graph built directly from compiler facts (kylix_ks) and BEAM chunks
%%% (KSpc / abstract_code / exports) without executing project code.
%%%-------------------------------------------------------------------
-module(kylix_semantic).
-export([project/1, project/2, remember/0, module/2, function/2, references/2, routes/1, sqls/1, to_map/1, policy/3, format_symbol/3]).
-export_type([project_snapshot/0, symbol_id/0, module_info/0, function_info/0,
              type_info/0, route_info/0, policy_info/0, security_info/0, test_info/0, project_options/0, sql_info/0, reference_info/0, dependency_info/0,
              semantic_error/0]).

-include_lib("kernel/include/file.hrl").

-define(SCHEMA_VERSION, 1).
-define(SNAPSHOTS, kylix_semantic_snapshots).

-type made() :: {ok, project_snapshot()} | {error, semantic_error()}.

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
%% Before the symbols are known: the diagnostic is made when all of the project was read.
-type found() :: kylix_check:found().
%% A -policy (#200). Its routes are the ones of the module: a policy is of who declares it.
-type policy_info() :: #{
    id := binary(),
    module := module(),
    name := atom(),
    authenticated := boolean(),
    principals := [atom()],
    roles := [binary()],
    permissions := [binary()],
    authorizer := atom(),
    callback := symbol_id() | none,
    resolution := resolved | unresolved | none,
    routes := [route_info()],
    span := span()
}.
%% A -configfile (#252). What the file has is not here: only its name.
-type context_info() :: #{
    id := binary(),
    module := module(),
    name := atom(),
    type := atom(),
    resource := binary(),
    hook := boolean(),
    span := span()
}.
%% A -session (#255): the type of what the application keeps, and never a session.
-type session_info() :: #{id := binary(), module := module(), type := atom(), span := span()}.
%% A -kv (#253). The entries are not here, nor where they are.
-type store_info() :: #{id := binary(), module := module(), name := atom(), key := binary(), value := binary(), span := span()}.
%% What is known of the security of a module that has routes, or that calls a provider. It says what was declared, and not
%% that the module is safe.
-type security_info() :: #{
    module := module(),
    protected := boolean(),
    routes := non_neg_integer(),
    public := non_neg_integer(),
    denied := non_neg_integer(),
    without_policy := non_neg_integer(),
    providers := [module()],
    implements := [atom()],
    certainty := declared,
    file := erlang:string()
}.
%% A module of tests, and what of the project it reaches directly. What it covers is only known when it runs.
-type test_info() :: #{module := module(), path := erlang:string(), functions := non_neg_integer(), calls := [symbol_id()], coverage := unknown}.
-type semantic_error() ::
    {invalid_root, erlang:string()}
  | {not_found, symbol_id() | module()}
  | {ambiguous_module, module()}
  | {path_escape, erlang:string()}
  | {io_error, erlang:string()}.

-type project_options() :: #{
    beam_paths => [string() | erlang:string()],
    include_tests => boolean(),
    include_deps => boolean(),
    %% Compiles the modules in memory too: the diagnostics are the ones of the compiler, with the types.
    check => boolean()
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
    policies := [policy_info()],
    contexts := [context_info()],
    stores := [store_info()],
    sessions := [session_info()],
    security := [security_info()],
    tests := [test_info()],
    diagnostics := [kylix_diag:diagnostic()],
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
            remembered(Root, Opts, () -> made(Root, Opts))
    end.

%% A server answers many questions about the same project. After this, the last snapshot of each project is kept while the
%% process that called it lives, and it is used again only while the files are the same.
-spec remember() -> ok.
remember() ->
    ets:whereis(?SNAPSHOTS) === undefined andalso ets:new(?SNAPSHOTS, [named_table, public, {read_concurrency, true}]),
    ok.

%% The beams of the dependencies are not in the fingerprint: a snapshot with them is always made.
-spec remembered(erlang:string(), project_options(), fun(() -> made())) -> made().
remembered(Root, Opts, Make) ->
    case ets:whereis(?SNAPSHOTS) === undefined orelse maps:keys(Opts) -- [check, include_tests] !== [] of
        true -> Make();
        false ->
            %% Before the snapshot: what changes while it is made is seen by the next question.
            Now = fingerprint(Root),
            case ets:lookup(?SNAPSHOTS, {Root, Opts}) of
                [{_, Now, Snapshot}] -> {ok, Snapshot};
                _ ->
                    Made = Make(),
                    case Made of {ok, New} -> ets:insert(?SNAPSHOTS, {{Root, Opts}, Now, New}); _ -> ok end,
                    Made
            end
    end.

%% The sources by what they have; the headers, templates and the rest that a source may read, by size and time.
-spec fingerprint(erlang:string()) -> binary().
fingerprint(Root) ->
    crypto:hash(sha256, term_to_binary([{File, is_source(File) ? file_hash(File) : file:read_file_info(File, [raw, {time, posix}]).seen()} || File <- walk_dir(Root, Root, true, [])])).

-spec seen({ok, file:file_info()} | {error, atom()}) -> tuple().
seen({ok, #file_info{size = Size, mtime = Changed, ctime = Touched}}) -> {Size, Changed, Touched};
seen(Error) -> Error.

-spec made(erlang:string(), project_options()) -> made().
made(Root, Opts) ->
    IncludeTests = maps:get(include_tests, Opts, true),
    IncludeDeps = maps:get(include_deps, Opts, false),
    BeamPaths = maps:get(beam_paths, Opts, []),
    SourceFiles = discover_sources(Root, IncludeTests),
    DepBeams = case IncludeDeps of
        true -> discover_beams(Root, BeamPaths);
        false -> lists:append([list_beams(to_chars(P)) || P <- BeamPaths])
    end,
    build_snapshot(Root, SourceFiles, DepBeams, maps:get(check, Opts, false)).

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

-spec policy(project_snapshot(), module(), atom()) -> {ok, policy_info()} | {error, semantic_error()}.
policy(Snapshot, Module, Name) ->
    case [P || P <- Snapshot.policies, P.module === Module, P.name === Name] of
        [Policy | _] -> {ok, Policy};
        [] -> {error, {not_found, Module}}
    end.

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
        <<"policy_count">> => length(Snapshot.policies),
        <<"context_count">> => length(Snapshot.contexts),
        <<"store_count">> => length(Snapshot.stores),
        <<"session_count">> => length(Snapshot.sessions),
        <<"test_module_count">> => length(Snapshot.tests),
        <<"diagnostics">> => [kylix_diag:to_map(D) || D <- Snapshot.diagnostics]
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

-spec format_symbol(module(), atom(), arity()) -> binary().
format_symbol(M, F, A) ->
    iolist_to_binary([atom_to_binary(M), <<":">>, atom_to_binary(F), <<"/">>, integer_to_binary(A)]).

%% -------------------------------------------------------------------
%% Snapshot construction
%% -------------------------------------------------------------------

-spec build_snapshot(erlang:string(), [erlang:string()], [erlang:string()], Check :: boolean()) ->
    {ok, project_snapshot()} | {error, semantic_error()}.
build_snapshot(Root, SourceFiles, BeamFiles, Check) ->
    SrcEntries = [load_source_entry(Root, F) || F <- lists:sort(SourceFiles)],
    BeamEntries = [load_beam_entry(Root, B) || B <- lists:sort(BeamFiles)],
    AllEntries = SrcEntries ++ BeamEntries,
    Sources = [S || {S, _, _, _, _, _, _, _} <- AllEntries],
    {Modules, Collisions} = merge_modules(AllEntries),
    Types = merge_types(AllEntries),
    {RawFuncs, RawRoutes, RawSqls, RawDiags} = merge_entities(AllEntries),
    ResolvedRoutes = [resolve_route(R, RawFuncs) || R <- RawRoutes],
    RouteByHandler = index_routes(ResolvedRoutes),
    RawRefs = build_references(AllEntries, Modules, RawFuncs, ResolvedRoutes),
    Functions = attach_func_details(RawFuncs, RouteByHandler, RawRefs),
    Deps = derive_dependencies(RawRefs, Modules),
    UnknownCount = length([R || R <- RawRefs, R.certainty === unknown]),
    {Checked, Whole} = Check ? kylix_check:modules(unicode:characters_to_binary(Root), [unicode:characters_to_binary(S.path) || S <- Sources, S.language !== beam]) : {[], complete},
    Policies = [policy_info(P, ResolvedRoutes, Functions) || {_, _, _, _, _, _, _, #{policies := Ps}} <- AllEntries, P <- Ps],
    Completeness = case RawDiags === [] andalso Whole === complete andalso Collisions === [] andalso UnknownCount === 0 of
        true -> complete;
        false -> partial
    end,
    Target = erlang:system_info(system_architecture),
    CompilerVsn = compiler_version(),
    SnapId = compute_snapshot_id(Sources, CompilerVsn, Target),
    Diagnostics = diagnostics(Root, RawDiags ++ Checked, Functions, unicode:characters_to_binary(SnapId)),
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
        policies => Policies,
        contexts => [C || {_, _, _, _, _, _, _, #{contexts := Cs}} <- AllEntries, C <- Cs],
        stores => [C || {_, _, _, _, _, _, _, #{stores := Cs}} <- AllEntries, C <- Cs],
        sessions => [C || {_, _, _, _, _, _, _, #{sessions := Cs}} <- AllEntries, C <- Cs],
        security => [security_info(M, Extra, ResolvedRoutes, RawRefs) || {_, #{} = M, _, _, _, _, _, Extra} <- SrcEntries, has_security(M, Extra, ResolvedRoutes, RawRefs)],
        tests => [test_info(M, RawFuncs, RawRefs) || M <- maps:values(Modules), is_test(M.path)],
        diagnostics => Diagnostics,
        collisions => Collisions,
        unknown_count => UnknownCount
    }}.

-define(PROVIDERS, [kylix_oauth2, kylix_local_auth, kylix_oidc]).
-define(SECURITY_BEHAVIOURS, [kylix_authenticator, kylix_authorizer, kylix_identity_manager]).

-spec policy_info(map(), [route_info()], #{symbol_id() => function_info()}) -> policy_info().
policy_info(#{module := Mod, name := Name} = P, Routes, Functions) ->
    Callback = case P.authorize of none -> none; {M, F} -> {M, F, 1}; F -> {Mod, F, 1} end,
    P1 = maps:remove(authorize, P),
    P1#{id => iolist_to_binary([atom_to_binary(Mod), ":", atom_to_binary(Name)]),
        callback => Callback,
        %% The module of another repository is not here, and may well exist.
        resolution => Callback === none ? none : is_map_key(Callback, Functions) ? resolved : unresolved,
        routes => [R || R <- Routes, R.module === Mod, R.policy === Name]}.

-spec has_security(module_info(), map(), [route_info()], [reference_info()]) -> boolean().
has_security(M, Extra, Routes, Refs) ->
    Extra.protected orelse [1 || R <- Routes, R.module === M.name] !== [] orelse providers(M, Refs) !== [] orelse [B || B <- Extra.behaviours, B in ?SECURITY_BEHAVIOURS] !== [].

-spec providers(module_info(), [reference_info()]) -> [module()].
providers(M, Refs) -> lists:usort([T || #{source := {Mod, _, _}, target := {T, _, _}} <- Refs, Mod === M.name, T in ?PROVIDERS]).

-spec security_info(module_info(), map(), [route_info()], [reference_info()]) -> security_info().
security_info(M, Extra, Routes, Refs) ->
    Policies = [R.policy || R <- Routes, R.module === M.name],
    #{module => M.name, protected => Extra.protected, routes => length(Policies),
      public => length([1 || public <- Policies]), denied => length([1 || deny <- Policies]), without_policy => length([1 || none <- Policies]),
      providers => providers(M, Refs), implements => [B || B <- Extra.behaviours, B in ?SECURITY_BEHAVIOURS],
      certainty => declared, file => M.path}.

%% By the conventions of the projects: the folder test, or the end of the name.
-spec is_test(erlang:string()) -> boolean().
is_test(Path) ->
    Name = filename:rootname(filename:basename(Path)),
    ~s"test" in filename:split(filename:dirname(Path)) orelse lists:suffix(~s"_test", Name) orelse lists:suffix(~s"_SUITE", Name).

-spec test_info(module_info(), #{symbol_id() => function_info()}, [reference_info()]) -> test_info().
test_info(M, Functions, Refs) ->
    #{module => M.name, path => M.path,
      functions => length([1 || {Mod, _, _} := _ <- Functions, Mod === M.name]),
      calls => lists:usort([T || #{source := {Mod, _, _}, target := {To, _, _} = T} <- Refs, Mod === M.name, To !== Mod, is_map_key(T, Functions)]),
      coverage => unknown}.

%% The errors that two of the steps found are here once. With the function where each one is, and the place of the contract
%% that it is about.
-spec diagnostics(erlang:string(), [found()], #{symbol_id() => function_info()}, binary()) -> [kylix_diag:diagnostic()].
diagnostics(Root, Found, Functions, SnapId) ->
    Once = maps:values(#{{File, Fact.line, Fact.code, exact === Precision ? Fact.column : unicode:characters_to_binary(Fact.message)} => D || {File, Precision, Fact, _} = D <- lists:reverse(Found)}),
    ByFile = maps:groups_from_list(({File, _, _, _}) -> File, Once),
    Starts = maps:groups_from_list(({File, _, _}) -> File, ({_, Line, Id}) -> {Line, Id}, [{unicode:characters_to_binary(F.span.file), F.span.line, F.id} || F <- maps:values(Functions), F.origin === authored]),
    lists:append([begin
        Text = case file:read_file(filename:join(Root, File)) of {ok, B} -> B; _ -> <<>> end,
        Here = lists:sort(maps:get(File, Starts, [])),
        [begin
            Symbol = case lists:takewhile(({L, _}) -> L =< Fact.line, Here) of [] -> none; Before -> {_, Id} = lists:last(Before), Id end,
            D = kylix_diag:from_error(Fact, File, Extra#{
                symbol => case Symbol of none -> none; {M, F, A} -> format_symbol(M, F, A) end,
                related => related(maps:get(callee, Extra, none), Symbol, Functions),
                snapshot_id => SnapId}),
            Precision === exact andalso Text === <<>> ? D : kylix_diag:with_range(D, Text, Precision)
        end || {_, Precision, Fact, Extra} <- lists:sort(({_, _, A, _}, {_, _, B, _}) -> {A.line, A.column} =< {B.line, B.column}, Ds)]
    end || {File, Ds} <- lists:sort(maps:to_list(ByFile))]).

-spec related(mfa() | {atom(), arity()} | none, symbol_id() | none, #{symbol_id() => function_info()}) -> [kylix_diag:related_span()].
related(Callee, Symbol, Functions) ->
    Id = case {Callee, Symbol} of {{_, _, _}, _} -> Callee; {{F, A}, {M, _, _}} -> {M, F, A}; _ -> none end,
    case Functions of
        #{Id := #{spec_status := declared, span := Span}} ->
            {M1, F1, A1} = Id,
            [#{symbol => format_symbol(M1, F1, A1), kind => "contract", file => unicode:characters_to_binary(Span.file), line => Span.line, column => Span.column}];
        _ -> []
    end.

-spec compiler_version() -> erlang:string().
compiler_version() ->
    _ = application:load(kylix),
    case application:get_key(kylix, vsn) of
        {ok, V} when is_list(V) -> V;
        _ -> ~s"unknown"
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
resolve_dots([~s"." | Rest], Acc) -> resolve_dots(Rest, Acc);
resolve_dots([~s".." | Rest], [~s"/"]) -> resolve_dots(Rest, [~s"/"]);
resolve_dots([~s".." | Rest], [_ | Acc]) -> resolve_dots(Rest, Acc);
resolve_dots([~s".." | Rest], []) -> resolve_dots(Rest, []);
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
    [F || F <- walk_dir(Root, Root, IncludeTests, []), is_source(F)].

-spec is_source(erlang:string()) -> boolean().
is_source(File) -> filename:extension(File) in [~s".ks", ~s".erl"].

%% All of the files of the project, without the ones that are of nobody's concern.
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
                                [Full | A]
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

-type raw_entry() :: {source_info(), module_info() | none, [type_info()], [function_info()], [route_info()], [sql_info()], [found()], Extra :: map()}.

-spec load_source_entry(erlang:string(), erlang:string()) -> raw_entry().
load_source_entry(Root, File) ->
    Rel = relative_path(Root, File),
    Hash = file_hash(File),
    Lang = lists:suffix(~s".ks", File) ? ks : erl,
    SrcInfo = #{id => Rel, path => Rel, language => Lang, hash => Hash, generated => false},
    Name = unicode:characters_to_binary(Rel),
    None = #{policies => [], contexts => [], stores => [], sessions => [], protected => false, behaviours => []},
    case kylix_ks:facts(File) of
        {ok, F} ->
            Mod = F.module,
            Diags = [{Name, exact, E, #{certainty => proven}} || E <- F.errors],
            case Mod of
                none ->
                    {SrcInfo, none, [], [], [], [], Diags, None};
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
                    Policies = [(maps:without([line, column], P))#{module => Mod, span => #{file => Rel, line => P.line, column => P.column}} || P <- maps:get(policies, F, [])],
                    Contexts = [#{id => iolist_to_binary([atom_to_binary(Mod), ":", atom_to_binary(C.name)]), module => Mod, name => C.name, type => C.type,
                        resource => unicode:characters_to_binary(C.resource), hook => C.hook,
                        span => #{file => Rel, line => C.line, column => C.column}} || C <- maps:get(contexts, F, [])],
                    Stores = [#{id => iolist_to_binary([atom_to_binary(Mod), ":", atom_to_binary(C.name)]), module => Mod, name => C.name, key => C.key, value => C.value,
                        span => #{file => Rel, line => C.line, column => C.column}} || C <- maps:get(stores, F, [])],
                    Sessions = [#{id => atom_to_binary(Mod), module => Mod, type => C.type, span => #{file => Rel, line => C.line, column => C.column}} || C <- maps:get(sessions, F, [])],
                    {SrcInfo, ModInfo, Types, Funcs, Routes, Sqls, Diags, #{policies => Policies, contexts => Contexts, stores => Stores, sessions => Sessions, protected => maps:get(protected, F, false), behaviours => maps:get(behaviours, F, [])}}
            end;
        {error, E} ->
            {SrcInfo, none, [], [], [], [], [{Name, exact, E, #{certainty => proven}}], None}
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
                    error -> {unknown, [], ~s""}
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
            {SrcInfo, ModInfo, Types, Funcs, [], [], [], #{}};
        {error, _, Reason} ->
            {SrcInfo, none, [], [], [], [],
             [{unicode:characters_to_binary(Rel), exact, #{code => "KYLIX-FILE", line => 1, column => 1, message => lists:flatten(io_lib:format("beam read error: ~0tp", [Reason]))}, #{}}], #{}}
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
format_beam_fun_type(_) -> {[], ~s"unknown"}.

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
    lists:foldl(fun({_, ModInfo, _, _, _, _, _, _}, {Acc, Cols}) ->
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
    lists:foldl(fun({_, _, Ts, _, _, _, _, _}, Acc) ->
        lists:foldl(fun(T, A) ->
            A#{{T.module, T.name, T.arity} => T}
        end, Acc, Ts)
    end, #{}, Entries).

-spec merge_entities([raw_entry()]) -> {#{symbol_id() => function_info()}, [route_info()], [sql_info()], [found()]}.
merge_entities(Entries) ->
    {Funcs, RoutesRev, SqlsRev, DiagsRev} = lists:foldl(fun({_, _, _, Fs, Rs, Ss, Ds, _}, {FAcc, RAcc, SAcc, DAcc}) ->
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
    CallRefs = lists:append([lists:append([F.calls || F <- Fs]) || {_, _, _, Fs, _, _, _, _} <- Entries]),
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
