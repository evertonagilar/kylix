%%%-------------------------------------------------------------------
%%% Comprehensive test suite for Kylix Semantic Engine Phases 2-8:
%%% #190 (diagnostics), #191 (query provider), #192 (CLI),
%%% #193 (MCP server), #194 (effects), #195 (contracts), #196 (mailbox).
%%% Covers all 12 provider sources, all 8 MCP tools, human & JSON CLI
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
        test_diag(Snap, Root),
        test_check(Tmp),
        test_security_audit(Tmp),
        test_contexts(Tmp),
        test_provider(Snap),
        test_cli(Proj),
        test_mcp(Proj),
        test_command(Proj),
        test_remember(Proj),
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
-spec test_diag(kylix_semantic:project_snapshot(), erlang:string()) -> ok.
test_diag(Snap, Root) ->
    true = length(kylix_diag:catalog()) >= 10,
    %% The code comes with the error, from who found it
    D1 = first("-module(m).\n-export([f/0]).\nf() -> ok.\n"),
    true = D1.code === "KYLIX-SPEC-MISSING",
    true = D1.phase === type,
    true = D1.severity === error,
    true = binary:match(kylix_diag:render_human(D1), "KYLIX-SPEC-MISSING") =/= nomatch,
    [begin
        {ok, Text} = file:read_file(filename:join([Root, "spec/conformance/invalid", ~f"spec_{{File}}.ks"])),
        D = first(Text),
        {File, Code} = {File, D.code}
    end || {Code, Files} <- [
        {"KYLIX-SPEC-MISSING", ["no_spec"]},
        {"KYLIX-TYPE-FORBIDDEN", ["vague_type", "strict_flag"]},
        {"KYLIX-TYPE-UNKNOWN", ["bad_type", "implicit_atoms", "param_type_arity"]},
        {"KYLIX-TYPE-STRING-BOUNDARY", ["charlist"]},
        {"KYLIX-ENUM-INVALID", ["duplicate_enum", "empty_enum", "enum_bad_member"]},
        {"KYLIX-ROUTE-INLINE", ["route_inline"]},
        {"KYLIX-ROUTE-INVALID", ["route_empty"]},
        {"KYLIX-SEC-MISSING-POLICY", ["security_missing_policy"]},
        {"KYLIX-SEC-UNKNOWN-POLICY", ["security_unknown_policy"]},
        {"KYLIX-SEC-INVALID-PRINCIPAL", ["security_bad_principal"]},
        {"KYLIX-SQL-INVALID", ["sql_dup_col", "sql_multi_stmt", "sql_param_from", "sql_star"]},
        {"KYLIX-SQL-REMOVED-API", ["sql_removed_apply", "sql_removed_exec_sql", "sql_removed_fun_ref", "sql_removed_query_sql"]},
        {"KYLIX-SYNTAX", ["guard_safe", "lazy_sort", "proto_var_size"]}
    ], File <- Files],
    Head = "-module(m).\n-export([f/1]).\n",
    "KYLIX-SEC-INVALID-ATTR" = (first([Head, "-auth(#{default => allow}).\n-spec f(ok) -> ok.\nf(X) -> X.\n"])).code,
    "KYLIX-PARSE-ERROR" = (first([Head, "-spec f(ok) -> ok.\nf(X) -> \"a.\n"])).code,
    %% A name of the program does not change the code
    DName = first([Head, "-type t :: sql_route_policy | integer.\n-spec f(ok) -> ok.\nf(_) -> ok.\n"]),
    true = DName.code === "KYLIX-TYPE-UNKNOWN",
    %% All that is emitted is in the catalog, once
    Codes = [E.code || E <- kylix_diag:catalog()],
    true = length(Codes) === length(lists:usort(Codes)),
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
    {ok, <<"-spec f() -> ok.\nf() -> ok.\n">>} = kylix_diag:apply_fix(Fix, <<"f() -> ok.\n">>),
    {error, stale} = kylix_diag:apply_fix(Fix, <<"f() -> no.\n">>),
    {error, manual} = kylix_diag:apply_fix(hd(D1.fixes), <<"f() -> ok.\n">>),
    %% The columns are of characters, and not of bytes
    Accents = <<"%% ação\nf(\"é\", x)."/utf8>>,
    Range = fun(Line, From, To) -> #{start => #{line => Line, column => From}, 'end' => #{line => Line, column => To}} end,
    {ok, <<"%% ação\nf(\"é\", y)."/utf8>>} = kylix_diag:apply_fix(kylix_diag:make_fix(applicable, "", "a", #{range => Range(2, 8, 9), replacement => "y", content => Accents}), Accents),
    {error, bad_range} = kylix_diag:apply_fix(kylix_diag:make_fix(applicable, "", "a", #{range => Range(2, 8, 99), replacement => "y", content => Accents}), Accents),
    {error, bad_range} = kylix_diag:apply_fix(kylix_diag:make_fix(applicable, "", "a", #{range => Range(9, 1, 1), replacement => "y", content => Accents}), Accents),
    %% Semantic diagnostics integration
    [SD | _] = Snap.diagnostics,
    true = SD.symbol === "s_util:missing_spec/0",
    true = SD.range === #{start => #{line => 5, column => 1}, 'end' => #{line => 5, column => 13}},
    true = SD.code === "KYLIX-SPEC-MISSING",
    true = length(kylix_diag:filter([D1, SD], #{code => "KYLIX-SPEC-MISSING"})) === 2,
    true = kylix_diag:filter([D1], #{severity => warning}) === [],
    ok.

-spec first(iodata()) -> kylix_diag:diagnostic().
first(Text) ->
    case kylix_ks:translate(iolist_to_binary(Text), "m.ks", #{}) of
        {error, E} -> kylix_diag:from_error(E, "m.ks", #{certainty => proven});
        {ok, _} -> error({no_error_in, iolist_to_binary(Text)})
    end.

%% The check compiles the modules, and the calls between them too (#190, #192)
-spec test_check(erlang:string()) -> ok.
test_check(Tmp) ->
    Dir = filename:join(Tmp, ~s"check"),
    Write = fun(Name, Text) -> ok = file:write_file(filename:join(Dir, Name), Text) end,
    ok = filelib:ensure_path(Dir),
    Write(~s"a.ks", "-module(a).\n-export([f/0, g/0, h/0]).\n-behaviour(b).\n-spec f() -> integer().\nf() -> b:add(1, \"dois\").\n-spec g() -> integer().\ng() ->\n    b:nope(1).\n-spec h() -> string().\nh() -> 1.\n"),
    Write(~s"b.ks", "-module(b).\n-export([add/2]).\n-callback f() -> integer().\n-spec add(integer(), integer()) -> integer().\nadd(A, B) -> A + B.\n"),
    {ok, Snap} = kylix_semantic:project(Dir, #{check => true}),
    [Arg, Undefined, Return] = Snap.diagnostics,
    {"KYLIX-TYPE-ARG", "a:f/0", "integer()", "binary()"} = {Arg.code, Arg.symbol, Arg.expected, Arg.actual},
    [#{symbol := "b:add/2", kind := "contract", file := "b.ks", line := 5}] = Arg.related,
    {"KYLIX-REF-UNDEFINED", "a:g/0", #{line := 8, column := 5}} = {Undefined.code, Undefined.symbol, Undefined.range.start},
    {"KYLIX-TYPE-RETURN", "a:h/0"} = {Return.code, Return.symbol},
    %% The same twice, and nothing left in the project
    {ok, Again} = kylix_semantic:project(Dir, #{check => true}),
    true = Again.diagnostics === Snap.diagnostics,
    {ok, [~s"a.ks", ~s"b.ks"]} = case file:list_dir(Dir) of {ok, Names} -> {ok, lists:sort(Names)} end,
    %% Corrected, it is as the build
    Write(~s"a.ks", "-module(a).\n-export([f/0]).\n-behaviour(b).\n-spec f() -> integer().\nf() -> b:add(1, 2).\n"),
    {ok, Right} = kylix_semantic:project(Dir, #{check => true}),
    [] = Right.diagnostics,
    true = Right.snapshot_id =/= Snap.snapshot_id,
    %% The revision before against this one
    Before = filename:join(Tmp, ~s"before"),
    ok = filelib:ensure_path(Before),
    ok = file:write_file(filename:join(Before, ~s"b.ks"), "-module(b).\n-export([add/2]).\n-spec add(integer(), float()) -> float().\nadd(A, B) -> A + B.\n"),
    {ok, Diff} = kylix_semantic_cli:diff(Before, Dir),
    #{"functions" := #{"added" := ["a:f/0"], "removed" := [], "contract_changed" := [#{"symbol" := "b:add/2"}]}, "dependents" := ["a:f/0"], "files_changed" := ["a.ks", "b.ks"]} = Diff,
    ok.

%% The policies of a project as Kaptain: one shared by routes, callbacks here, in another module and in none, and a module
%% whose route has no policy (#204)
-spec test_security_audit(erlang:string()) -> ok.
test_security_audit(Tmp) ->
    Dir = filename:join(Tmp, ~s"audit"),
    ok = filelib:ensure_path(Dir),
    Write = fun(Name, Text) -> ok = file:write_file(filename:join(Dir, Name), Text) end,
    Handler = fun(Name) -> ~f"-spec {{Name}}(kylix_request:request()) -> kylix_response:response().\n{{Name}}(R) -> R.json(#{ok => true}).\n" end,
    Write(~s"clusters.ks", ["-module(clusters).\n-export([list/1, remove/1, watch/1, health/1, closed/1, own/1]).\n-auth(#{default => deny}).\n"
        "-policy({cluster_admin, #{principals => [user, service_account], roles => [\"admin\"], permissions => [\"clusters:read\", \"clusters:delete\"], authorize => {rules, tenant}}}).\n"
        "-policy({cluster_owner, #{authorize => own}}).\n-policy({elsewhere, #{authorize => {not_here, allow}}}).\n"
        "-route(#{path => \"/clusters\", methods => [get, delete], handler => remove, policy => cluster_admin}).\n"
        "-route(#{path => \"/clusters/watch\", methods => [get], handler => watch, policy => cluster_admin}).\n"
        "-route(#{path => \"/mine\", methods => [get], handler => list, policy => cluster_owner}).\n"
        "-route(#{path => \"/healthz\", methods => [get], handler => health, policy => public}).\n"
        "-route(#{path => \"/closed\", methods => [get], handler => closed, policy => deny}).\n",
        [Handler(N) || N <- ["list", "remove", "watch", "health", "closed"]],
        "-spec own(#{atom() => atom()}) -> allow.\nown(_) -> allow.\n"]),
    Write(~s"rules.ks", "-module(rules).\n-export([tenant/1]).\n-spec tenant(#{atom() => atom()}) -> allow.\ntenant(_) -> allow.\n"),
    Write(~s"open.ks", ["-module(open).\n-export([a/1, b/1]).\n-auth(#{default => deny}).\n-route({\"/a\", [get], a}).\n", Handler("a"), "-spec b(string()) -> kylix_oauth2:id().\nb(_) -> \"Bearer abc.def.ghi\".\n"]),
    Write(~s".env", "PASSWORD=segredo\n"),
    {ok, Project} = kylix_semantic_provider:open(Dir, #{check => true}),
    [{"clusters:cluster_admin", ["GET /clusters", "DELETE /clusters", "GET /clusters/watch"], "rules:tenant/1", resolved}] =
        [from P in Project.policies where "clusters:delete" in P.permissions select {P.id, P.routes, P.callback, P.resolution}],
    [{cluster_owner, "clusters:own/1", resolved}, {elsewhere, "not_here:allow/1", unresolved}] =
        [from P in Project.policies where P.roles === [] order by P.name select {P.name, P.callback, P.resolution}],
    [#{public := 1, denied := 1, without_policy := 0, routes := 6}] = [from M in Project.security where M.module === clusters select M],
    [#{protected := true, without_policy := 1}] = [from M in Project.security where M.module === open select M],
    [{"KYLIX-SEC-MISSING-POLICY", "open.ks", 4}] = [from D in Project.diagnostics where D.phase === resolve select {D.code, D.file, D.line}],
    {ok, #{"handlers" := ["clusters:remove/1", "clusters:watch/1"], "callback" := #{"symbol" := "rules:tenant/1", "certainty" := "resolved"}}} =
        kylix_semantic_cli:impact(Dir, "policy:clusters:cluster_admin"),
    %% Nothing of the text of the sources or of the environment comes out
    All = iolist_to_binary([json:encode(element(2, kylix_semantic_provider:search(Project.snapshot, #{"source" => Of, "limit" => 200})))
        || Of <- ["modules", "functions", "calls", "routes", "policies", "security", "diagnostics"]]),
    [nomatch = binary:match(All, Secret) || Secret <- ["segredo", "abc.def"]],
    ok.

%% A -configfile and who reads it. What the file has does not come out.
-spec test_contexts(erlang:string()) -> ok.
test_contexts(Tmp) ->
    Dir = filename:join(Tmp, ~s"contexts"),
    Write = fun(Name, Text) -> File = filename:join(Dir, Name), ok = filelib:ensure_dir(File), ok = file:write_file(File, Text) end,
    Write(~s"src/main/kylix/shop.ks", ["-module(shop).\n-export([main/1]).\n-type app_config :: #{server := #{port := pos_integer}, password := string}.\n-type limits :: #{max := pos_integer}.\n",
        "-configfile(config, app_config).\n-configfile(limits, limits, \"limits.json\").\n-spec 'config.loaded'(app_config()) -> ok.\nconfig.loaded(_) -> ok.\n-spec main([charlist()]) -> ok.\nmain(_) -> ok.\n"]),
    Write(~s"src/main/kylix/shop_web.ks", "-module(shop_web).\n-export([port/0]).\n-type item :: #{name := string}.\n-kv(items, string, item).\n-kv(times, kylix_duration:duration(), integer).\n-type kept :: #{theme => string}.\n-session(kept).\n-spec port() -> pos_integer().\nport() -> _ = kylix_kv:get(items, \"a\"), config.server.port.\n"),
    Write(~s"src/main/resources/application.yaml", "server:\n  port: 8080\npassword: segredo\n"),
    {ok, Project} = kylix_semantic_provider:open(Dir, #{check => true}),
    [] = [from D in Project.diagnostics select {D.code, D.file, D.line, D.message}],
    [{"shop:config", app_config, "application.yaml", true, 5}, {"shop:limits", limits, "limits.json", false, 6}] =
        [from C in Project.contexts order by C.name select {C.id, C.type, C.resource, C.hook, C.line}],
    [{"shop_web:items", "string()", "item()", 4}, {"shop_web:times", "kylix_duration:duration()", "integer()", 5}] = [from C in Project.stores order by C.name select {C.id, C.key, C.value, C.line}],
    [{"shop_web", kept, 7}] = [from C in Project.sessions select {C.id, C.type, C.line}],
    {ok, Found} = kylix_semantic_provider:search(Project.snapshot, #{"source" => "contexts"}),
    nomatch = binary:match(iolist_to_binary(json:encode(Found)), "segredo"),
    Write(~s"src/main/kylix/shop_web.ks", "-module(shop_web).\n-export([port/0]).\n-spec port() -> pos_integer().\nport() -> config.server.prt.\n"),
    {ok, Wrong} = kylix_semantic_provider:open(Dir, #{check => true}),
    [{"KYLIX-CONTEXT-INVALID", 4}] = [from D in Wrong.diagnostics select {D.code, D.line}],
    ok.

%% #191
-spec test_provider(kylix_semantic:project_snapshot()) -> ok.
test_provider(Snap) ->
    %% All of the sources execute cleanly through the provider contract
    Sources = [modules, functions, types, references, calls, dependencies, routes, policies, security, contexts, stores, sessions, sqls, tests, diagnostics],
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
    %% The queries of the language, over the fields of the project
    Project = kylix_semantic_provider:sources(Snap),
    ["missing_spec"] = [from F in Project.functions where F.origin === authored andalso F.spec_status === missing select atom_to_binary(F.name)],
    [{"/healthz", get}, {"/notes", post}] = [from R in Project.routes order by R.path select {R.path, R.method}],
    ["s_api:create/1"] = [from C in Project.calls where C.callee === "s_svc:save/1" select C.caller],
    [{"/notes", declared}] = [from R in Project.routes join F in Project.functions on R.handler === F.id where R.policy =/= public select {R.path, F.spec_status}],
    [#{name := notes_write, routes := ["POST /notes"]}] = [from P in Project.policies where "notes:write" in P.permissions select #{name => P.name, routes => P.routes}],
    [#{protected := true, public := 1, denied := 0, without_policy := 0}] = [from M in Project.security select M],
    {ok, [_]} = kylix_stream:to_list(lazy from F in Project.functions where F.module === s_util limit 1),
    %% The condition that is data is done at the source, and gives the same
    Functions = kylix_semantic_provider:source(Snap, functions),
    {ok, Narrow, [], _} = kylix_semantic_provider:plan(Functions, [{filter, {eq, module, s_svc}}, {filter, {eq, arity, 1}}], #{}),
    {ok, Pipe} = kylix_semantic_provider:execute(Narrow, [], #{}),
    {ok, Narrowed} = kylix_stream:to_list(Pipe),
    true = Narrowed === [from F in Project.functions where F.module === s_svc andalso F.arity === 1 select F],
    %% And who asks with data
    Page = kylix_semantic_provider:search(Snap, #{"source" => "functions", "where" => [#{"field" => "module", "value" => "s_svc"}], "select" => ["name"], "order_by" => ["name"], "limit" => 4}),
    {ok, #{"total" := 6, "rows" := [#{"name" := "cyc_a"}, _, _, _], "next_cursor" := Cursor}} = Page,
    {ok, #{"rows" := [_, _], "next_cursor" := null}} = kylix_semantic_provider:search(Snap, #{"source" => "functions", "where" => [#{"field" => "module", "value" => "s_svc"}], "limit" => 4, "cursor" => Cursor}),
    {error, #{"error" := "stale_cursor"}} = kylix_semantic_provider:search(Snap#{snapshot_id := ~s"other"}, #{"source" => "functions", "cursor" => Cursor}),
    [{error, #{"error" := Wrong}} = kylix_semantic_provider:search(Snap, Request) || {Wrong, Request} <- [
        {"unknown_source", #{"source" => "files"}}, {"unknown_source", #{}},
        {"unknown_field", #{"source" => "functions", "select" => ["body"]}},
        {"unknown_field", #{"source" => "functions", "where" => [#{"field" => "body", "value" => 1}]}},
        {"unknown_op", #{"source" => "functions", "where" => [#{"field" => "name", "op" => "apply", "value" => 1}]}},
        {"invalid_where", #{"source" => "functions", "where" => ["halt()"]}},
        {"invalid_limit", #{"source" => "functions", "limit" => 100000}},
        {"invalid_cursor", #{"source" => "functions", "cursor" => 1}}]],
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
    {3, HChk} = kylix_semantic_cli:run(["check", Proj]),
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
    {3, OutChk} = kylix_semantic_cli:run(["check", Proj, "--format=json"]),
    ChkMap = json:decode(OutChk),
    true = maps:get(<<"status">>, ChkMap) === <<"errors">>,
    true = maps:get(<<"diagnostic_count">>, ChkMap) >= 1,
    %% A policy: who it protects
    {0, OutPolicy} = kylix_semantic_cli:run(["impact", "policy:s_api:notes_write", Proj, "--format=json"]),
    #{"handlers" := ["s_api:create/1"], "routes" := [#{"path" := "/notes", "method" := "post"}], "callback" := null} = json:decode(OutPolicy),
    {1, _} = kylix_semantic_cli:run(["impact", "policy:s_api:nope", Proj]),
    %% Without the arity
    {0, _} = kylix_semantic_cli:run(["inspect", "s_api:create", Proj]),
    %% The rows of a source
    {0, OutQuery} = kylix_semantic_cli:run(["query", "routes", "policy!=public", "--select=path", ~f"--root={{unicode:characters_to_binary(Proj)}}", "--format=json"]),
    #{"rows" := [#{"path" := "/notes"}], "total" := 1} = json:decode(OutQuery),
    {2, _} = kylix_semantic_cli:run(["query", "routes", "--write=x"]),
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
    %% tools/list exposes all 8 read-only tools
    ListResp = json:decode(kylix_semantic_mcp:handle_line(Proj,
        <<"{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/list\"}">>)),
    Tools = maps:get(<<"tools">>, maps:get(<<"result">>, ListResp)),
    true = length(Tools) === 8,
    %% Exercise ALL 8 tools
    Calls = [
        {<<"semantic_project">>, <<"{}">>, <<"module_count">>},
        {<<"semantic_inspect">>, <<"{\"symbol\":\"s_api:create/1\"}">>, <<"symbol">>},
        {<<"semantic_impact">>, <<"{\"symbol\":\"s_util:trim/1\",\"max_depth\":3}">>, <<"direct_dependents">>},
        {<<"semantic_explain">>, <<"{\"symbol\":\"s_api:create/1\"}">>, <<"evidence">>},
        {<<"semantic_diagnostics">>, <<"{\"severity\":\"error\"}">>, <<"diagnostics">>},
        {<<"semantic_references">>, <<"{\"symbol\":\"s_svc:save/1\"}">>, <<"outgoing">>},
        {<<"semantic_query">>, <<"{\"source\":\"routes\",\"where\":[{\"field\":\"policy\",\"value\":\"public\"}]}">>, <<"rows">>},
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
    %% The arguments follow the schema of the tool
    [begin
        #{"error" := #{"code" := -32602}} = json:decode(kylix_semantic_mcp:handle_line(Proj, ~f"{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/call\",\"params\":{\"name\":\"{{Tool}}\",\"arguments\":{{Args}}}}"))
    end || {Tool, Args} <- [{"semantic_inspect", "{}"}, {"semantic_inspect", "{\"symbol\":1}"}, {"semantic_impact", "{\"symbol\":\"a:b/1\",\"max_depth\":99}"},
        {"semantic_project", "{\"root\":\"/etc\"}"}, {"semantic_query", "{\"source\":\"files\"}"}, {"semantic_query", "{\"source\":\"routes\",\"where\":[{\"fun\":\"halt\"}]}"}, {"semantic_check", "[]"}]],
    test_mcp_session(Proj),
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

%% A whole conversation: the version, a request cancelled, two at the same time and the end of the input.
-spec test_mcp_session(erlang:string()) -> ok.
test_mcp_session(Proj) ->
    Table = ets:new(answers, [public, duplicate_bag]),
    Lines = [
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"semantic_check\"}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":2}}",
        "",
        "not json",
        "{\"jsonrpc\":\"2.0\",\"id\":\"três\",\"method\":\"tools/call\",\"params\":{\"name\":\"semantic_inspect\",\"arguments\":{\"symbol\":\"s_api:create/1\"}}}",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"ping\"}"
    ],
    Next = atomics:new(1, []),
    ok = kylix_semantic_mcp:serve(Proj, #{
        read => fun() -> N = atomics:add_get(Next, 1, 1), N =< length(Lines) ? lists:nth(N, Lines) : eof end,
        write => fun(Line) -> ets:insert(Table, {answer, json:decode(Line)}), ok end}),
    Answers = [A || {_, A} <- ets:tab2list(Table)],
    [1, 4, null, "três"] = lists:sort([map_get("id", A) || A <- Answers]),
    [#{"result" := #{"protocolVersion" := "2025-06-18"}}] = [A || #{"id" := 1} = A <- Answers],
    ok.

%% The installed command, in the folder of the project: the root is "." and the requests come from a pipe.
-spec test_command(erlang:string()) -> ok.
test_command(Proj) ->
    Kylix = filename:join([code:root_dir(), "bin", "kylix"]),
    case filelib:is_regular(Kylix) of
        false -> io:format("  [command] [NOT RUN] there is no ~ts~n", [Kylix]);
        true ->
            Run = fun(Command) -> unicode:characters_to_binary(os:cmd(unicode:characters_to_list(~f"cd {{unicode:characters_to_binary(Proj)}} && {{Command}}"))) end,
            #{"diagnostics" := [#{"file" := "s_util.ks", "code" := "KYLIX-SPEC-MISSING"}]} = json:decode(Run(~f"{{Kylix}} semantic check --format=json")),
            #{"diagnostic_count" := 1} = json:decode(Run(~f"{{Kylix}} semantic check ../app --format=json")),
            [Found, "3"] = string:split(string:trim(Run(~f"{{Kylix}} semantic check --format=json 2> /dev/null; echo \" $?\"")), " ", trailing),
            #{"status" := "errors", "error_count" := 1} = json:decode(string:trim(Found)),
            {_, _} = binary:match(Run(~f"{{Kylix}} semantic explain s_api:create/1"), "Explicação de s_api:create/1"),
            Request = ~s"{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/call\",\"params\":{\"name\":\"semantic_inspect\",\"arguments\":{\"symbol\":\"s_api:create/1\"}}}",
            #{"id" := 7, "result" := #{"structuredContent" := #{"file" := "s_api.ks"}}} = json:decode(Run(~f"echo '{{Request}}' | {{Kylix}} semantic mcp")),
            ok
    end.

%% What is kept answers the same as what is made: with nothing changed, and after a source is changed, added and removed, or a
%% header, that the check reads.
-spec test_remember(erlang:string()) -> ok.
test_remember(Proj) ->
    New = filename:join(Proj, "s_new.ks"),
    Header = filename:join(Proj, "s_new.hrl"),
    Same = fun() ->
        {ok, Kept} = kylix_semantic:project(Proj, #{check => true}),
        {ok, Made} = kylix_semantic:project(Proj, #{check => true, beam_paths => []}),
        true = Kept === Made,
        {ok, Again} = kylix_semantic:project(Proj, #{check => true}),
        true = Again === Kept,
        Kept
    end,
    Me = self(),
    {_, Ref} = spawn_monitor(fun() ->
        ok = kylix_semantic:remember(),
        First = Same(),
        ok = file:write_file(Header, "-define(ANSWER, 1).\n"),
        ok = file:write_file(New, "-module(s_new).\n-export([a/0]).\n-include(\"s_new.hrl\").\n\n-spec a() -> integer().\na() -> ?ANSWER.\n"),
        Second = Same(),
        true = is_map_key(s_new, Second.modules) andalso Second.snapshot_id !== First.snapshot_id,
        ok = file:write_file(Header, "-define(ANSWER, not_a_number).\n"),
        Third = Same(),
        true = length(Third.diagnostics) === length(Second.diagnostics) + 1,
        ok = file:delete(New),
        ok = file:delete(Header),
        true = (Same()).snapshot_id === First.snapshot_id,
        Me ! remembered
    end),
    receive {'DOWN', Ref, process, _, normal} -> receive remembered -> ok end; {'DOWN', Ref, process, _, Why} -> error(Why) end.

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
