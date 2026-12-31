%%%-------------------------------------------------------------------
%%% Comprehensive test suite for Kylix Semantic Engine Phases 2-8:
%%% #190 (diagnostics), #191 (query provider), #192 (CLI),
%%% #193 (MCP server), #194 (effects), #195 (contracts), #196 (mailbox).
%%% Covers all 8 provider sources, all 7 MCP tools, human & JSON CLI
%%% output, edge cases, and real ecosystem projects.
%%%-------------------------------------------------------------------
-module(kylix_semantic_suite_test).
-export([run/0, run/1]).

-spec run() -> ok.
run() -> run(".").

-spec run(string() | erlang:string()) -> ok.
run(Root0) ->
    Root = is_binary(Root0) ? unicode:characters_to_list(Root0) : Root0,
    Tmp = filename:join(~s"/tmp", ~s"kylix_sem_suite_" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = filelib:ensure_dir(filename:join(Tmp, ~s"x")),
    try
        Proj = make_fixture(Tmp),
        {ok, Snap} = kylix_semantic:project(Proj),
        test_diag(Snap),
        test_provider(Snap),
        test_cli(Proj),
        test_mcp(Proj),
        test_effects(Snap),
        test_contracts(),
        test_mailbox(Snap),
        test_real_projects(Root),
        io:format("semantic_suite: ALL PASSED (#190-#196)~n"),
        ok
    after
        rm_rf(Tmp)
    end.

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

-spec make_fixture(erlang:string()) -> erlang:string().
make_fixture(Tmp) ->
    Proj = filename:join(Tmp, ~s"app"),
    ok = filelib:ensure_dir(filename:join(Proj, ~s"x")),
    ok = file:write_file(filename:join(Proj, ~s"s_api.ks"), <<
        "-module(s_api).\n"
        "-auth(#{default => deny}).\n"
        "-policy({notes_write, #{principals => [user], permissions => [\"notes:write\"]}}).\n"
        "-route(#{path => \"/healthz\", methods => [get], handler => healthz, policy => public}).\n"
        "-route(#{path => \"/notes\", methods => [post], handler => create, policy => notes_write}).\n"
        "-export([healthz/1, create/1]).\n"
        "-spec healthz(binary()) -> binary().\n"
        "healthz(_) -> \"ok\".\n"
        "-spec create(binary()) -> binary().\n"
        "create(Title) -> s_svc:save(Title).\n"
    >>),
    ok = file:write_file(filename:join(Proj, ~s"s_svc.ks"), <<
        "-module(s_svc).\n"
        "-export([save/1, pure_add/2, dyn_call/2, cyc_a/1, cyc_b/1, spawn_worker/0]).\n"
        "-spec save(binary()) -> binary().\n"
        "save(Title) ->\n"
        "    Clean = s_util:trim(Title),\n"
        "    _ = file:write_file(\"/tmp/nope\", Clean),\n"
        "    Clean.\n"
        "-spec pure_add(integer(), integer()) -> integer().\n"
        "pure_add(A, B) -> A + B.\n"
        "-spec dyn_call(atom(), [integer()]) -> integer().\n"
        "dyn_call(Fn, Args) -> apply(s_svc, Fn, Args).\n"
        "-spec cyc_a(integer()) -> integer().\n"
        "cyc_a(N) -> s_svc:cyc_b(N).\n"
        "-spec cyc_b(integer()) -> integer().\n"
        "cyc_b(N) -> s_svc:cyc_a(N).\n"
        "-spec spawn_worker() -> pid().\n"
        "spawn_worker() ->\n"
        "    P = spawn(fun() -> ok end),\n"
        "    _ = erlang:send(P, ping),\n"
        "    P.\n"
    >>),
    ok = file:write_file(filename:join(Proj, ~s"s_util.ks"), <<
        "-module(s_util).\n"
        "-export([trim/1, missing_spec/0]).\n"
        "-spec trim(binary()) -> binary().\n"
        "trim(B) -> kylix_string:trim(B).\n"
        "missing_spec() -> ok.\n"
    >>),
    Proj.

%% #190
-spec test_diag(kylix_semantic:project_snapshot()) -> ok.
test_diag(Snap) ->
    true = length(kylix_diag:catalog()) >= 10,
    D1 = kylix_diag:from_ks_error({12, 4, "function foo/1 must have a -spec"}, "src/foo.ks"),
    true = D1.code === "KYLIX-SPEC-MISSING",
    true = D1.phase === type,
    true = D1.severity === error,
    Human = kylix_diag:render_human(D1),
    true = binary:match(Human, "KYLIX-SPEC-MISSING") =/= nomatch,
    %% Classify other key families
    DRoute = kylix_diag:from_ks_error({3, 1, "inline route syntax on foo/1 was removed"}, "src/r.ks"),
    true = DRoute.code === "KYLIX-ROUTE-INLINE",
    DForb = kylix_diag:from_ks_error({2, 9, "any() is not allowed in .ks"}, "src/t.ks"),
    true = DForb.code === "KYLIX-TYPE-FORBIDDEN",
    DChar = kylix_diag:from_ks_error({5, 10, "expected charlist()"}, "src/s.ks"),
    true = DChar.code === "KYLIX-TYPE-STRING-BOUNDARY",
    DDb = kylix_diag:from_ks_error({1, 1, "E0401 dynamic database url"}, "src/db.ks"),
    true = DDb.code === "KYLIX-E0401",
    DSql = kylix_diag:from_ks_error({4, 14, "kylix_db:query_sql/3 was removed; declare a native -sql query"}, "src/db.ks"),
    true = DSql.code === "KYLIX-SQL-REMOVED-API",
    [_] = DSql.fixes,
    DSec1 = kylix_diag:from_ks_error({3, 1, "-route /x in protected module requires an explicit policy"}, "src/sec.ks"),
    true = DSec1.code === "KYLIX-SEC-MISSING-POLICY",
    DSec2 = kylix_diag:from_ks_error({3, 1, "invalid principal_kind servce in -policy principals"}, "src/sec.ks"),
    true = DSec2.code === "KYLIX-SEC-INVALID-PRINCIPAL",
    %% Bearer redaction
    RedBearer = kylix_diag:redact_text("Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.secret"),
    true = binary:match(RedBearer, "eyJhbGciOiJIUzI1NiJ9") =:= nomatch,
    %% JSON roundtrip
    JsonBin = kylix_diag:to_json(D1),
    Decoded = json:decode(JsonBin),
    true = maps:get(<<"code">>, Decoded) === <<"KYLIX-SPEC-MISSING">>,
    %% Secret redaction
    Red = kylix_diag:redact_text("postgres://admin:supersecret@db.local/app token=abc123 api_key:xyz789"),
    true = binary:match(Red, "supersecret") =:= nomatch,
    true = binary:match(Red, "abc123") =:= nomatch,
    true = binary:match(Red, "xyz789") =:= nomatch,
    true = binary:match(Red, "<redacted>") =/= nomatch,
    %% Fix with SHA-256 content precondition
    Fix = kylix_diag:make_fix(suggested, "Add spec", "a.ks",
        #{range => #{start => #{line => 1, column => 1}, 'end' => #{line => 1, column => 1}},
          replacement => "-spec f() -> ok.\n",
          content => <<"f() -> ok.\n">>}),
    true = byte_size(Fix.content_hash) === 64,
    %% Semantic diagnostics integration
    [SD | _] = [kylix_diag:from_semantic_diag(D, unicode:characters_to_binary(Snap.snapshot_id)) || D <- Snap.diagnostics],
    true = SD.code === "KYLIX-SPEC-MISSING",
    true = length(kylix_diag:filter([D1, SD], #{code => "KYLIX-SPEC-MISSING"})) === 2,
    true = kylix_diag:filter([D1], #{severity => warning}) === [],
    ok.

%% #191
-spec test_provider(kylix_semantic:project_snapshot()) -> ok.
test_provider(Snap) ->
    %% All 8 sources execute cleanly through the provider contract
    Sources = [modules, functions, types, references, calls, dependencies, routes, diagnostics],
    lists:foreach(fun(Kind) ->
        Desc = kylix_semantic_provider:source(Snap, Kind),
        true = kylix_query_provider:is_source(Desc),
        {ok, Meta} = kylix_semantic_provider:describe(Desc, #{}),
        true = Meta.bounded === finite,
        true = Meta.replayable === replayable,
        {ok, Plan, [], _} = kylix_semantic_provider:plan(Desc, [], #{}),
        {ok, Pipe} = kylix_semantic_provider:execute(Plan, [], #{}),
        {ok, Rows} = kylix_stream:to_list(Pipe),
        true = is_list(Rows)
    end, Sources),
    Caps = kylix_semantic_provider:capabilities(#{}),
    true = Caps.filter === true,
    %% Filtered queries & differential check against snapshot routes
    Missing = kylix_semantic_provider:query(Snap, functions, #{spec_status => missing}),
    true = length(Missing) === 1,
    Routes = kylix_semantic_provider:query(Snap, routes, #{method => post}),
    true = length(Routes) === 1,
    PubRoutes = kylix_semantic_provider:query(Snap, routes, #{policy => public}),
    true = length(PubRoutes) === 1,
    ProtRoutes = kylix_semantic_provider:query(Snap, routes, #{policy => notes_write}),
    true = length(ProtRoutes) === 1,
    Empty = kylix_semantic_provider:query(Snap, routes, #{method => delete}),
    true = Empty === [],
    Diags = kylix_semantic_provider:query(Snap, diagnostics, #{code => <<"KYLIX-SPEC-MISSING">>}),
    true = length(Diags) === 1,
    ok.

%% #192
-spec test_cli(erlang:string()) -> ok.
test_cli(Proj) ->
    %% JSON mode
    {0, OutInspect} = kylix_semantic_cli:run(["inspect", "s_api:create/1", Proj, "--format=json"]),
    InspMap = json:decode(OutInspect),
    true = maps:get(<<"symbol">>, InspMap) === <<"s_api:create/1">>,
    true = length(maps:get(<<"routes">>, InspMap)) === 1,
    %% Human mode for all 4 commands + error
    {0, HInsp} = kylix_semantic_cli:run(["inspect", "s_api:create/1", Proj]),
    true = binary:match(HInsp, "Fonte:") =/= nomatch,
    true = binary:match(HInsp, "POST /notes") =/= nomatch,
    {0, HImp} = kylix_semantic_cli:run(["impact", "s_util:trim/1", Proj]),
    true = binary:match(HImp, "[direto] s_svc:save/1") =/= nomatch,
    true = binary:match(HImp, "[transitivo d=2] s_api:create/1") =/= nomatch,
    {0, HExp} = kylix_semantic_cli:run(["explain", "s_api:create/1", Proj]),
    true = binary:match(HExp, "spec_status:") =/= nomatch,
    {0, HChk} = kylix_semantic_cli:run(["check", Proj]),
    true = binary:match(HChk, "check: errors") =/= nomatch,
    %% Impact JSON verification
    {0, OutImpact} = kylix_semantic_cli:run(["impact", "s_util:trim/1", Proj, "--format=json"]),
    ImpMap = json:decode(OutImpact),
    Direct = maps:get(<<"direct_dependents">>, ImpMap),
    Trans = maps:get(<<"transitive_dependents">>, ImpMap),
    true = lists:any(fun(I) -> maps:get(<<"symbol">>, I) === <<"s_svc:save/1">> end, Direct),
    true = lists:any(fun(I) -> maps:get(<<"symbol">>, I) === <<"s_api:create/1">> end, Trans),
    %% Cycle does not infinite loop
    {0, _} = kylix_semantic_cli:run(["impact", "s_svc:cyc_a/1", Proj, "--format=json"]),
    %% Explain & Check JSON
    {0, OutExp} = kylix_semantic_cli:run(["explain", "s_api:create/1", Proj, "--format=json"]),
    true = is_list(maps:get(<<"evidence">>, json:decode(OutExp))),
    {0, OutChk} = kylix_semantic_cli:run(["check", Proj, "--format=json"]),
    ChkMap = json:decode(OutChk),
    true = maps:get(<<"status">>, ChkMap) === <<"errors">>,
    true = maps:get(<<"diagnostic_count">>, ChkMap) >= 1,
    %% Unknown symbol -> exit code 1 (human & json)
    {1, HErr} = kylix_semantic_cli:run(["inspect", "s_api:nope/9", Proj]),
    true = binary:match(HErr, "error:") =/= nomatch,
    %% Bad usage -> exit code 2
    {2, _} = kylix_semantic_cli:run(["bogus"]),
    ok.

%% #193
-spec test_mcp(erlang:string()) -> ok.
test_mcp(Proj) ->
    %% initialize & ping
    InitResp = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}">>)),
    true = maps:is_key(<<"protocolVersion">>, maps:get(<<"result">>, InitResp)),
    PingResp = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}">>)),
    true = maps:get(<<"result">>, PingResp) === #{},
    %% tools/list exposes all 7 read-only tools
    ListResp = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}">>)),
    Tools = maps:get(<<"tools">>, maps:get(<<"result">>, ListResp)),
    true = length(Tools) === 7,
    %% Exercise ALL 7 tools
    Calls = [
        {<<"semantic_project">>, <<"{}">>, <<"module_count">>},
        {<<"semantic_inspect">>, <<"{\"symbol\":\"s_api:create/1\"}">>, <<"symbol">>},
        {<<"semantic_impact">>, <<"{\"symbol\":\"s_util:trim/1\",\"max_depth\":3}">>, <<"direct_dependents">>},
        {<<"semantic_explain">>, <<"{\"symbol\":\"s_api:create/1\"}">>, <<"evidence">>},
        {<<"semantic_diagnostics">>, <<"{\"severity\":\"error\"}">>, <<"diagnostics">>},
        {<<"semantic_references">>, <<"{\"symbol\":\"s_svc:save/1\"}">>, <<"outgoing">>},
        {<<"semantic_check">>, <<"{}">>, <<"status">>}
    ],
    lists:foreach(fun({ToolName, ArgsJson, ExpectKey}) ->
        Req = iolist_to_binary([
            <<"{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"">>,
            ToolName, <<"\",\"arguments\":">>, ArgsJson, <<"}}">>
        ]),
        Resp = json:decode(kylix_semantic_mcp:handle_line(Proj, Req)),
        Result = maps:get(<<"result">>, Resp),
        true = maps:get(<<"isError">>, Result) === false,
        SC = maps:get(<<"structuredContent">>, Result),
        true = maps:is_key(ExpectKey, SC)
    end, Calls),
    %% unknown tool -> isError true
    BadTool = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":11,\"method\":\"tools/call\",\"params\":{\"name\":\"shell_exec\",\"arguments\":{}}}">>)),
    true = maps:get(<<"isError">>, maps:get(<<"result">>, BadTool)) === true,
    %% malformed JSON -> -32700 parse error
    ParseErr = json:decode(kylix_semantic_mcp:handle_line(Proj, <<"{not json">>)),
    true = maps:get(<<"code">>, maps:get(<<"error">>, ParseErr)) === -32700,
    %% invalid params -> -32602
    ParamErr = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"tools/call\",\"params\":{}}">>)),
    true = maps:get(<<"code">>, maps:get(<<"error">>, ParamErr)) === -32602,
    %% unknown method -> -32601
    MethErr = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"fs/write\"}">>)),
    true = maps:get(<<"code">>, maps:get(<<"error">>, MethErr)) === -32601,
    %% oversized line (> 1 MB) -> -32600
    Big = binary:copy(<<"a">>, 1048600),
    BigErr = json:decode(kylix_semantic_mcp:handle_line(Proj, Big)),
    true = maps:get(<<"code">>, maps:get(<<"error">>, BigErr)) === -32600,
    %% notification -> noreply
    noreply = kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}">>),
    ok.

%% #194
-spec test_effects(kylix_semantic:project_snapshot()) -> ok.
test_effects(Snap) ->
    %% Pure function
    {ok, PureSum} = kylix_effects:function_effects(Snap, {s_svc, pure_add, 2}),
    true = PureSum.pure === true,
    true = PureSum.effects === [],
    {ok, verified} = kylix_effects:check_declared(Snap, {s_svc, pure_add, 2}, pure),
    %% Direct filesystem_write effect
    {ok, SaveSum} = kylix_effects:function_effects(Snap, {s_svc, save, 1}),
    true = filesystem_write in SaveSum.effects,
    true = SaveSum.pure === false,
    {error, _} = kylix_effects:check_declared(Snap, {s_svc, save, 1}, pure),
    {ok, verified} = kylix_effects:check_declared(Snap, {s_svc, save, 1}, [filesystem_write]),
    %% Transitive effect: s_api:create/1 -> s_svc:save/1 -> file:write_file
    {ok, CreateSum} = kylix_effects:function_effects(Snap, {s_api, create, 1}),
    true = filesystem_write in CreateSum.effects,
    %% Process spawn & send detected
    {ok, SpawnSum} = kylix_effects:function_effects(Snap, {s_svc, spawn_worker, 0}),
    true = process_spawn in SpawnSum.effects,
    true = process_send in SpawnSum.effects,
    %% Mutual recursion terminates cleanly in fixpoint
    {ok, _} = kylix_effects:function_effects(Snap, {s_svc, cyc_a, 1}),
    %% Dynamic apply -> unknown, rejected as pure
    {ok, DynSum} = kylix_effects:function_effects(Snap, {s_svc, dyn_call, 2}),
    true = unknown in DynSum.effects,
    true = DynSum.pure === false,
    {error, _} = kylix_effects:check_declared(Snap, {s_svc, dyn_call, 2}, pure),
    %% Explain returns callers
    {ok, #{callers := Callers}} = kylix_effects:explain(Snap, {s_svc, save, 1}),
    true = {s_api, create, 1} in Callers,
    %% Newly added Kylix/OTP modules classified
    {known, [network], non_deterministic, partial} = kylix_effects:known_effects(kylix_http_query, json, 1),
    {known, [network], non_deterministic, partial} = kylix_effects:known_effects(kylix_k8s_query, pods, 1),
    {known, [process_send], non_deterministic, partial} = kylix_effects:known_effects(gen_server, call, 2),
    ok.

%% #195
-spec test_contracts() -> ok.
test_contracts() ->
    %% make_interval(Start, Finish) requires Start < Finish ensures Result.start === Start andalso Result.finish === Finish
    C = kylix_contracts:new({event, make_interval, 2}, ['Start', 'Finish'],
        [{op, '<', {var, 'Start'}, {var, 'Finish'}}],
        [{op, 'andalso',
          {op, '===', {field, {var, 'Result'}, start}, {var, 'Start'}},
          {op, '===', {field, {var, 'Result'}, finish}, {var, 'Finish'}}}]),
    ok = kylix_contracts:validate_scope(C),
    %% Constant counterexample rejected
    {error, #{code := <<"KYLIX-CONTRACT-FALSE">>, reason := precondition_false}} =
        kylix_contracts:check_call(C, #{'Start' => 20, 'Finish' => 10}),
    %% Proven true on valid constants
    {ok, proven} = kylix_contracts:check_call(C, #{'Start' => 10, 'Finish' => 20}),
    %% Unknown runtime args -> runtime_check_required
    {ok, runtime_check_required} = kylix_contracts:check_call(C, #{'Start' => 10}),
    %% Postcondition verified & violated
    {ok, proven} = kylix_contracts:check_return(C, #{'Start' => 10, 'Finish' => 20}, #{start => 10, finish => 20}),
    {error, #{reason := postcondition_false}} =
        kylix_contracts:check_return(C, #{'Start' => 10, 'Finish' => 20}, #{start => 10, finish => 99}),
    %% byte_size predicate
    CB = kylix_contracts:new({proto, frame, 1}, ['Data'],
        [{op, '>', {byte_size, {var, 'Data'}}, {lit, 0}}], []),
    {ok, proven} = kylix_contracts:check_call(CB, #{'Data' => <<"ok">>}),
    {error, #{reason := precondition_false}} = kylix_contracts:check_call(CB, #{'Data' => <<>>}),
    %% Pure deterministic call allowed in validate_scope
    CP = kylix_contracts:new({m, f, 1}, ['X'], [{call, lists, length, [{var, 'X'}]}], []),
    ok = kylix_contracts:validate_scope(CP),
    %% Non-boolean predicate rejected
    CNB = kylix_contracts:new({m, f, 1}, ['X'], [{var, 'X'}], []),
    {error, #{reason := non_boolean_predicate}} = kylix_contracts:check_call(CNB, #{'X' => 42}),
    %% Out-of-scope variable rejected
    BadScope = kylix_contracts:new({m, f, 1}, ['X'], [{var, 'Y'}], []),
    {error, #{reason := unbound_variable}} = kylix_contracts:validate_scope(BadScope),
    %% Impure predicate rejected
    BadImpure = kylix_contracts:new({m, f, 1}, ['X'], [{call, file, write_file, [{var, 'X'}]}], []),
    {error, #{reason := impure_predicate}} = kylix_contracts:validate_scope(BadImpure),
    ok.

%% #196
-spec test_mailbox(kylix_semantic:project_snapshot()) -> ok.
test_mailbox(Snap) ->
    CounterMsg = {union, [
        {lit, increment},
        {lit, reset},
        {lit, stop},
        {tuple, [{lit, add}, integer]}
    ]},
    C = kylix_mailbox:register({counter, loop, 1}, CounterMsg, typed),
    {ok, accepted} = kylix_mailbox:check_send(C, increment, false),
    {ok, accepted} = kylix_mailbox:check_send(C, {add, 10}, false),
    {error, #{code := <<"KYLIX-MAILBOX-MISMATCH">>}} = kylix_mailbox:check_send(C, {add, <<"10">>}, false),
    {error, #{code := <<"KYLIX-MAILBOX-MISMATCH">>}} = kylix_mailbox:check_send(C, {add, 1, 2}, false),
    {error, #{code := <<"KYLIX-MAILBOX-MISMATCH">>}} = kylix_mailbox:check_send(C, <<"hello">>, false),
    %% UTF-8 string vs invalid binary
    true = kylix_mailbox:matches_type(<<"café"/utf8>>, string),
    false = kylix_mailbox:matches_type(<<255>>, string),
    %% Untyped / unknown OTP boundaries remain explicitly unchecked
    {ok, unchecked_boundary} = kylix_mailbox:check_send(untyped, <<"anything">>, true),
    {ok, unchecked_boundary} = kylix_mailbox:check_send(unknown, <<"anything">>, true),
    true = kylix_mailbox:boundary(C) === typed,
    true = kylix_mailbox:boundary(untyped) === untyped,
    %% Analyze extracts real spawn & erlang:send sites from fixture snapshot
    #{spawns := Spawns, sends := Sends} = kylix_mailbox:analyze(Snap),
    true = length(Spawns) >= 1,
    true = length(Sends) >= 1,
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
                io:format("  [check:~s] [NOT RUN] submodule not initialized (~s); run: git submodule update --init --recursive~n", [Name, Dir]),
                not_run;
            _ ->
                {T, {0, Out}} = timer:tc(fun() -> kylix_semantic_cli:run([~s"check", Dir, ~s"--format=json"]) end),
                Map = json:decode(Out),
                io:format("  [check:~s] [PASS] modules=~p functions=~p routes=~p unknown=~p diags=~p time=~.1fms~n",
                    [Name, maps:get(<<"module_count">>, Map), maps:get(<<"function_count">>, Map),
                     maps:get(<<"route_count">>, Map), maps:get(<<"unknown_count">>, Map),
                     maps:get(<<"diagnostic_count">>, Map), T / 1000.0]),
                true = maps:get(<<"module_count">>, Map) > 0,
                true = maps:get(<<"function_count">>, Map) > 0,
                passed
        end
    end, [~s"knote", ~s"klink", ~s"kaptain", ~s"kcri", ~s"kcenter"]),
    Ran = length([X || X <- Results, X === passed]),
    Skipped = length([X || X <- Results, X === not_run]),
    io:format("  real_projects check summary: ~p passed, ~p not_run~n", [Ran, Skipped]),
    ok.
