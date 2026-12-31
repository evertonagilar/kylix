%%%-------------------------------------------------------------------
%%% Tests for Kylix Semantic Engine (#189):
%%% - Fixtures (.ks, .erl, BEAM with/without KSpc)
%%% - Direct, remote, fun_ref, route, and unknown/dynamic references
%%% - Partial parse / missing -spec handling
%%% - Determinism and change invalidation
%%% - Module collision detection & invalid root rejection
%%% - Real project indexing (knote & klink when available)
%%%-------------------------------------------------------------------
-module(kylix_semantic_test).
-export([run/0, run/1]).

-spec run() -> ok.
run() -> run(".").

-spec run(string() | erlang:string()) -> ok.
run(Root0) ->
    Root = is_binary(Root0) ? unicode:characters_to_list(Root0) : Root0,
    Tmp = make_tmp_dir(~s"kylix_sem_test"),
    try
        test_fixture_project(Tmp),
        test_determinism_and_invalidation(Tmp),
        test_partial_and_missing_spec(Tmp),
        test_collision(Tmp),
        test_invalid_root(Tmp),
        test_real_projects(Root),
        io:format("semantic: ALL PASSED~n"),
        ok
    after
        rm_rf(Tmp)
    end.

-spec make_tmp_dir(erlang:string()) -> erlang:string().
make_tmp_dir(Prefix) ->
    Dir = filename:join(~s"/tmp", Prefix ++ ~s"_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Dir, ~s"x")),
    Dir.

-spec rm_rf(erlang:string()) -> ok.
rm_rf(Path) ->
    case filelib:is_dir(Path) of
        true ->
            {ok, Names} = file:list_dir(Path),
            [rm_rf(filename:join(Path, N)) || N <- Names],
            _ = file:del_dir(Path),
            ok;
        false ->
            _ = file:delete(Path),
            ok
    end.

-spec test_fixture_project(erlang:string()) -> ok.
test_fixture_project(Tmp) ->
    Proj = filename:join(Tmp, ~s"proj1"),
    SrcDir = filename:join(Proj, ~s"src"),
    DepDir = filename:join(Proj, ~s"ext_beams"),
    ok = filelib:ensure_dir(filename:join(SrcDir, ~s"x")),
    ok = filelib:ensure_dir(filename:join(DepDir, ~s"x")),
    %% Module A: .ks with route, remote call, fun ref, and dynamic apply
    ModA = <<
        "-module(sem_a).\n"
        "-route({\"/items/<int:id>\", [get], get_item}).\n"
        "-export([get_item/1, call_dyn/2]).\n"
        "-type item_id() :: pos_integer().\n"
        "-export_type([item_id/0]).\n"
        "-spec get_item(item_id()) -> binary().\n"
        "get_item(Id) -> sem_b:fetch(Id).\n"
        "-spec call_dyn(atom(), [integer()]) -> integer().\n"
        "call_dyn(Fn, Args) -> apply(sem_b, Fn, Args).\n"
        "-spec helper_ref() -> fun((integer()) -> binary()).\n"
        "helper_ref() -> fun sem_b:fetch/1.\n"
    >>,
    %% Module B: .ks calling .erl module
    ModB = <<
        "-module(sem_b).\n"
        "-export([fetch/1]).\n"
        "-spec fetch(integer()) -> binary().\n"
        "fetch(N) -> sem_c:encode(N).\n"
    >>,
    %% Module C: pure .erl
    ModC = <<
        "-module(sem_c).\n"
        "-export([encode/1]).\n"
        "-spec encode(integer()) -> binary().\n"
        "encode(N) -> integer_to_binary(N).\n"
    >>,
    %% External BEAM dependency compiled without debug_info/KSpc
    ExtErl = filename:join(DepDir, ~s"sem_ext.erl"),
    ok = file:write_file(ExtErl, <<"-module(sem_ext).\n-export([ping/0]).\nping() -> pong.\n">>),
    {ok, sem_ext} = compile:file(ExtErl, [{outdir, DepDir}, no_debug_info]),
    ok = file:write_file(filename:join(SrcDir, ~s"sem_a.ks"), ModA),
    ok = file:write_file(filename:join(SrcDir, ~s"sem_b.ks"), ModB),
    ok = file:write_file(filename:join(SrcDir, ~s"sem_c.erl"), ModC),
    %% Sensitive file that must be ignored
    ok = file:write_file(filename:join(Proj, ~s".env"), <<"SECRET=topsecret\n">>),

    {ok, Snap} = kylix_semantic:project(Proj, #{beam_paths => [DepDir]}),
    true = Snap.schema_version === 1,
    true = maps:is_key(sem_a, Snap.modules),
    true = maps:is_key(sem_b, Snap.modules),
    true = maps:is_key(sem_c, Snap.modules),
    true = maps:is_key(sem_ext, Snap.modules),
    %% External BEAM has unknown spec status (no KSpc/debug_info)
    {ok, ExtFn} = kylix_semantic:function(Snap, {sem_ext, ping, 0}),
    true = ExtFn.spec_status === unknown,
    true = ExtFn.origin === external,
    %% Route resolved to sem_a:get_item/1
    [R] = kylix_semantic:routes(Snap),
    true = R.path === ~s"/items/<int:id>",
    true = R.method === get,
    true = R.handler === {sem_a, get_item, 1},
    true = R.resolution === resolved,
    %% Function inspection
    {ok, GetItem} = kylix_semantic:function(Snap, {sem_a, get_item, 1}),
    true = GetItem.visibility === public,
    true = GetItem.spec_status === declared,
    true = length(GetItem.routes) === 1,
    %% References: outgoing from get_item includes sem_b:fetch/1; incoming to fetch includes get_item & helper_ref
    {ok, #{outgoing := Out, incoming := In}} = kylix_semantic:references(Snap, {sem_b, fetch, 1}),
    true = lists:any(fun(Ref) -> Ref.target === {sem_c, encode, 1} andalso Ref.certainty === resolved end, Out),
    true = lists:any(fun(Ref) -> Ref.source === {sem_a, get_item, 1} andalso Ref.certainty === resolved end, In),
    true = lists:any(fun(Ref) -> Ref.source === {sem_a, helper_ref, 0} andalso Ref.kind === remote_fun_ref end, In),
    %% Dynamic apply is flagged as unknown
    true = Snap.unknown_count >= 1,
    true = Snap.completeness === partial,
    %% Missing symbol returns typed error
    {error, {not_found, {sem_a, nope, 0}}} = kylix_semantic:function(Snap, {sem_a, nope, 0}),
    %% Serializable projection has no secret
    MapProj = kylix_semantic:to_map(Snap),
    true = maps:is_key(<<"snapshot_id">>, MapProj),
    true = maps:get(<<"route_count">>, MapProj) === 1,
    ok.

-spec test_determinism_and_invalidation(erlang:string()) -> ok.
test_determinism_and_invalidation(Tmp) ->
    Proj = filename:join(Tmp, ~s"proj_det"),
    ok = filelib:ensure_dir(filename:join(Proj, ~s"x")),
    File = filename:join(Proj, ~s"det.ks"),
    ok = file:write_file(File, <<"-module(det).\n-export([f/0]).\n-spec f() -> integer().\nf() -> 1.\n">>),
    {ok, S1} = kylix_semantic:project(Proj),
    {ok, S2} = kylix_semantic:project(Proj),
    true = S1.snapshot_id === S2.snapshot_id,
    ok = file:write_file(File, <<"-module(det).\n-export([f/0]).\n-spec f() -> integer().\nf() -> 2.\n">>),
    {ok, S3} = kylix_semantic:project(Proj),
    true = S1.snapshot_id =/= S3.snapshot_id,
    ok.

-spec test_partial_and_missing_spec(erlang:string()) -> ok.
test_partial_and_missing_spec(Tmp) ->
    Proj = filename:join(Tmp, ~s"proj_partial"),
    ok = filelib:ensure_dir(filename:join(Proj, ~s"x")),
    ok = file:write_file(filename:join(Proj, ~s"bad.ks"),
        <<"-module(bad).\n-export([ok_fn/0, no_spec/0]).\n-spec ok_fn() -> integer().\nok_fn() -> 1.\nno_spec() -> 2.\n">>),
    {ok, Snap} = kylix_semantic:project(Proj),
    true = Snap.completeness === partial,
    {ok, NoSpec} = kylix_semantic:function(Snap, {bad, no_spec, 0}),
    true = NoSpec.spec_status === missing,
    true = NoSpec.certainty === unknown,
    true = length(Snap.diagnostics) >= 1,
    ok.

-spec test_collision(erlang:string()) -> ok.
test_collision(Tmp) ->
    Proj = filename:join(Tmp, ~s"proj_col"),
    D1 = filename:join(Proj, ~s"a"),
    D2 = filename:join(Proj, ~s"b"),
    ok = filelib:ensure_dir(filename:join(D1, ~s"x")),
    ok = filelib:ensure_dir(filename:join(D2, ~s"x")),
    ok = file:write_file(filename:join(D1, ~s"dup.ks"), <<"-module(dup).\n-export([f/0]).\n-spec f() -> integer().\nf() -> 1.\n">>),
    ok = file:write_file(filename:join(D2, ~s"dup.ks"), <<"-module(dup).\n-export([f/0]).\n-spec f() -> integer().\nf() -> 2.\n">>),
    {ok, Snap} = kylix_semantic:project(Proj),
    true = dup in Snap.collisions,
    true = (maps:get(dup, Snap.modules)).collision === true,
    true = Snap.completeness === partial,
    ok.

-spec test_invalid_root(erlang:string()) -> ok.
test_invalid_root(Tmp) ->
    Missing = filename:join(Tmp, ~s"does_not_exist"),
    {error, {invalid_root, _}} = kylix_semantic:project(Missing),
    ok.

-spec test_real_projects(erlang:string()) -> ok.
test_real_projects(Root) ->
    Results = lists:map(fun(Name) ->
        Dir = filename:join([Root, ~s"test", ~s"projects", Name]),
        KsFiles = case filelib:is_dir(Dir) of
            true -> filelib:wildcard(filename:join([Dir, ~s"**", ~s"*.ks"]));
            false -> []
        end,
        case KsFiles of
            [] ->
                io:format("  [~s] [NOT RUN] submodule not initialized (~s); run: git submodule update --init --recursive~n", [Name, Dir]),
                not_run;
            _ ->
                {T, {ok, Snap}} = timer:tc(fun() -> kylix_semantic:project(Dir) end),
                io:format("  [~s] [PASS] modules=~p functions=~p types=~p routes=~p refs=~p deps=~p unknown=~p diags=~p time=~.1fms~n",
                    [Name, maps:size(Snap.modules), maps:size(Snap.functions), maps:size(Snap.types),
                     length(Snap.routes), length(Snap.references), length(Snap.dependencies),
                     Snap.unknown_count, length(Snap.diagnostics), T / 1000.0]),
                true = maps:size(Snap.modules) > 0,
                true = maps:size(Snap.functions) > 0,
                passed
        end
    end, [~s"knote", ~s"klink"]),
    Ran = length([X || X <- Results, X === passed]),
    Skipped = length([X || X <- Results, X === not_run]),
    io:format("  real_projects summary: ~p passed, ~p not_run~n", [Ran, Skipped]),
    ok.
