%%%-------------------------------------------------------------------
%%% Comprehensive test suite for Kylix Semantic Engine Phases 2-8:
%%% #190 (diagnostics), #191 (query provider), #192 (CLI),
%%% #193 (MCP server), #194 (effects), #195 (contracts), #196 (mailbox).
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
        test_real_knote(Root),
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
        "-route({\"/notes\", [post], create}).\n"
        "-export([create/1]).\n"
        "-spec create(binary()) -> binary().\n"
        "create(Title) -> s_svc:save(Title).\n"
    >>),
    ok = file:write_file(filename:join(Proj, ~s"s_svc.ks"), <<
        "-module(s_svc).\n"
        "-export([save/1, pure_add/2, dyn_call/2, cyc_a/1, cyc_b/1]).\n"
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
    %% JSON roundtrip
    JsonBin = kylix_diag:to_json(D1),
    Decoded = json:decode(JsonBin),
    true = maps:get(<<"code">>, Decoded) === <<"KYLIX-SPEC-MISSING">>,
    %% Secret redaction
    Red = kylix_diag:redact_text("postgres://admin:supersecret@db.local/app token=abc123"),
    true = binary:match(Red, "supersecret") =:= nomatch,
    true = binary:match(Red, "abc123") =:= nomatch,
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
    Desc = kylix_semantic_provider:source(Snap, functions),
    true = kylix_query_provider:is_source(Desc),
    {ok, Meta} = kylix_semantic_provider:describe(Desc, #{}),
    true = Meta.bounded === finite,
    true = Meta.replayable === replayable,
    Caps = kylix_semantic_provider:capabilities(Meta),
    true = Caps.filter === true,
    {ok, Plan, [], _} = kylix_semantic_provider:plan(Desc, [], #{}),
    {ok, Pipe} = kylix_semantic_provider:execute(Plan, [], #{}),
    {ok, AllFns} = kylix_stream:to_list(Pipe),
    true = length(AllFns) === maps:size(Snap.functions),
    %% Filtered queries
    Missing = kylix_semantic_provider:query(Snap, functions, #{spec_status => missing}),
    true = length(Missing) === 1,
    Routes = kylix_semantic_provider:query(Snap, routes, #{method => post}),
    true = length(Routes) === 1,
    Empty = kylix_semantic_provider:query(Snap, routes, #{method => delete}),
    true = Empty === [],
    ok.

%% #192
-spec test_cli(erlang:string()) -> ok.
test_cli(Proj) ->
    {0, OutInspect} = kylix_semantic_cli:run(["inspect", "s_api:create/1", Proj, "--format=json"]),
    InspMap = json:decode(OutInspect),
    true = maps:get(<<"symbol">>, InspMap) === <<"s_api:create/1">>,
    true = length(maps:get(<<"routes">>, InspMap)) === 1,
    %% Impact: s_util:trim/1 -> s_svc:save/1 (direct) -> s_api:create/1 (transitive)
    {0, OutImpact} = kylix_semantic_cli:run(["impact", "s_util:trim/1", Proj, "--format=json"]),
    ImpMap = json:decode(OutImpact),
    Direct = maps:get(<<"direct_dependents">>, ImpMap),
    Trans = maps:get(<<"transitive_dependents">>, ImpMap),
    true = lists:any(fun(I) -> maps:get(<<"symbol">>, I) === <<"s_svc:save/1">> end, Direct),
    true = lists:any(fun(I) -> maps:get(<<"symbol">>, I) === <<"s_api:create/1">> end, Trans),
    %% Cycle does not infinite loop
    {0, _} = kylix_semantic_cli:run(["impact", "s_svc:cyc_a/1", Proj, "--format=json"]),
    %% Explain & Check
    {0, OutExp} = kylix_semantic_cli:run(["explain", "s_api:create/1", Proj, "--format=json"]),
    true = is_list(maps:get(<<"evidence">>, json:decode(OutExp))),
    {0, OutChk} = kylix_semantic_cli:run(["check", Proj, "--format=json"]),
    ChkMap = json:decode(OutChk),
    true = maps:get(<<"status">>, ChkMap) === <<"errors">>,
    true = maps:get(<<"diagnostic_count">>, ChkMap) >= 1,
    %% Unknown symbol -> exit code 1
    {1, _} = kylix_semantic_cli:run(["inspect", "s_api:nope/9", Proj, "--format=json"]),
    %% Bad usage -> exit code 2
    {2, _} = kylix_semantic_cli:run(["bogus"]),
    ok.

%% #193
-spec test_mcp(erlang:string()) -> ok.
test_mcp(Proj) ->
    %% initialize
    InitResp = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}">>)),
    true = maps:is_key(<<"protocolVersion">>, maps:get(<<"result">>, InitResp)),
    %% tools/list
    ListResp = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}">>)),
    Tools = maps:get(<<"tools">>, maps:get(<<"result">>, ListResp)),
    true = length(Tools) >= 7,
    %% tools/call semantic_inspect matches CLI
    CallResp = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"semantic_inspect\",\"arguments\":{\"symbol\":\"s_api:create/1\"}}}">>)),
    SC = maps:get(<<"structuredContent">>, maps:get(<<"result">>, CallResp)),
    true = maps:get(<<"symbol">>, SC) === <<"s_api:create/1">>,
    true = maps:get(<<"isError">>, maps:get(<<"result">>, CallResp)) === false,
    %% unknown tool -> isError true
    BadTool = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{\"name\":\"shell_exec\",\"arguments\":{}}}">>)),
    true = maps:get(<<"isError">>, maps:get(<<"result">>, BadTool)) === true,
    %% malformed JSON -> -32700 parse error
    ParseErr = json:decode(kylix_semantic_mcp:handle_line(Proj, <<"{not json">>)),
    true = maps:get(<<"code">>, maps:get(<<"error">>, ParseErr)) === -32700,
    %% unknown method -> -32601
    MethErr = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"fs/write\"}">>)),
    true = maps:get(<<"code">>, maps:get(<<"error">>, MethErr)) === -32601,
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
    %% Dynamic apply -> unknown, rejected as pure
    {ok, DynSum} = kylix_effects:function_effects(Snap, {s_svc, dyn_call, 2}),
    true = unknown in DynSum.effects,
    true = DynSum.pure === false,
    {error, _} = kylix_effects:check_declared(Snap, {s_svc, dyn_call, 2}, pure),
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
    {error, #{code := <<"KYLIX-MAILBOX-MISMATCH">>}} = kylix_mailbox:check_send(C, <<"hello">>, false),
    %% Untyped / unknown OTP boundaries remain explicitly unchecked
    {ok, unchecked_boundary} = kylix_mailbox:check_send(untyped, <<"anything">>, true),
    {ok, unchecked_boundary} = kylix_mailbox:check_send(unknown, <<"anything">>, true),
    true = kylix_mailbox:boundary(C) === typed,
    true = kylix_mailbox:boundary(untyped) === untyped,
    _ = kylix_mailbox:analyze(Snap),
    ok.

-spec test_real_knote(erlang:string()) -> ok.
test_real_knote(Root) ->
    KnoteDir = filename:join([Root, ~s"test", ~s"projects", ~s"knote"]),
    case filelib:is_dir(KnoteDir) of
        false -> ok;
        true ->
            {0, Out} = kylix_semantic_cli:run([~s"check", KnoteDir, ~s"--format=json"]),
            Map = json:decode(Out),
            true = maps:get(<<"route_count">>, Map) > 0,
            true = maps:get(<<"function_count">>, Map) > 0,
            ok
    end.
