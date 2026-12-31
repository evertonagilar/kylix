%% Test suite for compile-time native feature resolver, lockfile, and runtime cache (#166).
-module(kylix_native_deps_test).
-export([run/0]).

-spec run() -> ok.
run() ->
    Tmp = ~f"/tmp/kylix_nd_test_{{os:getpid()}}_{{erlang:unique_integer([positive])}}",
    ok = filelib:ensure_dir(filename:join(Tmp, "x")),
    try
        Tests = [
            {no_db_zero_features, fun test_no_db_zero_features/0},
            {literal_postgres_only, fun test_literal_postgres_only/0},
            {constant_propagation, fun test_constant_propagation/0},
            {datasource_record, fun test_datasource_record/0},
            {redact_url, fun test_redact_url/0},
            {multiple_drivers_and_config, fun test_multiple_drivers_and_config/0},
            {dynamic_unresolved_fails, fun test_dynamic_unresolved_fails/0},
            {unknown_driver_and_scheme, fun test_unknown_driver_and_scheme/0},
            {incompatible_target_fails, fun test_incompatible_target_fails/0},
            {odbc_external_contract, fun test_odbc_external_contract/0},
            {runtime_url_guard_and_redact, fun test_runtime_url_guard_and_redact/0},
            {lockfile_and_offline, fun() -> test_lockfile_and_offline(Tmp) end},
            {runtime_cache_lifecycle, fun() -> test_runtime_cache_lifecycle(Tmp) end}
        ],
        lists:foreach(fun({Name, Fn}) ->
            Fn(),
            io:format("  ok ~s~n", [Name])
        end, Tests),
        io:format("native_deps: ~B of ~B passed~n", [length(Tests), length(Tests)]),
        halt(0)
    after
        cleanup_dir(Tmp)
    end.

-spec test_no_db_zero_features() -> ok.
test_no_db_zero_features() ->
    {ok, []} = kylix_native_deps:analyze_source("app.ks", "-module(app).\nf(X) -> X + 1.\n"),
    {ok, #{drivers := [], features := [], self_contained := true}} = kylix_native_deps:resolve([], #{}),
    ok.

-spec test_literal_postgres_only() -> ok.
test_literal_postgres_only() ->
    Src = "-module(app).\nconn() -> db:connect(\"postgres://user:secret@localhost/empresa\").\n",
    {ok, [F]} = kylix_native_deps:analyze_source("app.ks", Src),
    %% Credentials stripped from finding!
    "postgres://[REDACTED]@localhost/empresa" = F.url,
    {ok, #{drivers := [postgres], features := [<<"db-postgres">>], self_contained := true}} =
        kylix_native_deps:resolve([F], #{}),
    ok.

-spec test_constant_propagation() -> ok.
test_constant_propagation() ->
    Src = "-module(app).\n-define(DB_URL, \"sqlite:///var/data/app.db\").\nconn() -> db:connect(?DB_URL).\n"
          "other() ->\n  Url = \"mysql://root:pw@db/main\",\n  kylix_db:connect(Url).\n",
    {ok, Findings} = kylix_native_deps:analyze_source("app.ks", Src),
    {ok, #{drivers := [mysql, sqlite], features := [<<"db-mysql">>, <<"db-sqlite">>]}} =
        kylix_native_deps:resolve(Findings, #{}),
    ok.

%% The address is in the datasource: inside the call, in another line, or in a variable.
-spec test_datasource_record() -> ok.
test_datasource_record() ->
    Src = "-module(app).\nconn() ->\n    kylix_db:connect(#datasource{\n        sqlite = #{busy_timeout => 1},\n        url = \"sqlite:///var/{x}.db\"\n    }).\n"
          "other() ->\n  S = #datasource{url = \"mysql://root:pw@db/main\", policy = #{}},\n  %% kylix_db:connect(Nothing)\n  kylix_db:connect(S).\n"
          "last(Url) -> kylix_db:connect(#datasource{url = Url}).\n",
    {ok, [#{line := 3, driver := sqlite}, #{line := 10, driver := mysql, url := "mysql://[REDACTED]@db/main"}, #{line := 11, kind := dynamic, expr := "Url"}]} =
        kylix_native_deps:analyze_source("app.ks", Src),
    ok.

-spec test_redact_url() -> ok.
test_redact_url() ->
    "postgres://[REDACTED]@h/x" = kylix_native_deps:redact_url("postgres://u:p@ss/w@h/x"),
    "postgres://h/x?sslmode=require&password=[REDACTED]&a=1" = kylix_native_deps:redact_url("postgres://h/x?sslmode=require&password=abc&a=1"),
    "sqlite:///a@b.db" = kylix_native_deps:redact_url("sqlite:///a@b.db"),
    ok.

-spec test_multiple_drivers_and_config() -> ok.
test_multiple_drivers_and_config() ->
    Src = "-module(app).\nconn() -> db:connect(os:getenv(\"DATABASE_URL\")).\n",
    {ok, [F]} = kylix_native_deps:analyze_source("app.ks", Src),
    dynamic = F.kind,
    {ok, #{drivers := [postgres, sqlite], features := [<<"db-postgres">>, <<"db-sqlite">>]}} =
        kylix_native_deps:resolve([F], #{drivers => [postgres, sqlite]}),
    ok.

-spec test_dynamic_unresolved_fails() -> ok.
test_dynamic_unresolved_fails() ->
    Src = "-module(app).\nconn() -> db:connect(os:getenv(\"DATABASE_URL\")).\n",
    {ok, [F]} = kylix_native_deps:analyze_source("app.ks", Src),
    {error, {unresolved_driver, 'KYLIX-E0401', "app.ks", 2, _} = Err} =
        kylix_native_deps:resolve([F], #{}),
    Msg = kylix_native_deps:format_error(Err),
    true = Msg.contains("KYLIX-E0401"),
    ok.

-spec test_unknown_driver_and_scheme() -> ok.
test_unknown_driver_and_scheme() ->
    {error, {unknown_driver, 'KYLIX-E0402', _}} = kylix_native_deps:resolve([], #{drivers => [oracle_magic]}),
    Src = "-module(app).\nconn() -> db:connect(\"bogusdb://localhost/x\").\n",
    {ok, [F]} = kylix_native_deps:analyze_source("app.ks", Src),
    {error, {unknown_driver, 'KYLIX-E0402', "app.ks", 2, "bogusdb"}} =
        kylix_native_deps:resolve([F], #{}),
    ok.

-spec test_incompatible_target_fails() -> ok.
test_incompatible_target_fails() ->
    {error, {incompatible_target, 'KYLIX-E0403', postgres, "wasm32-unknown-unknown"}} =
        kylix_native_deps:resolve([], #{drivers => [postgres], target => "wasm32-unknown-unknown"}),
    ok.

-spec test_odbc_external_contract() -> ok.
test_odbc_external_contract() ->
    {ok, #{drivers := [odbc], self_contained := false, external_deps := [Ext]}} =
        kylix_native_deps:resolve([], #{drivers => [odbc]}),
    false = Ext.self_contained,
    [<<"libodbc.so">>] = Ext.libs,
    {error, {external_dependency_required, 'KYLIX-E0405', odbc, _}} =
        kylix_native_deps:resolve([], #{drivers => [odbc], require_self_contained => true}),
    {error, {missing_external_lib, 'KYLIX-E0406', odbc, [<<"libodbc.so">>]}} =
        kylix_native_deps:resolve([], #{drivers => [odbc], verify_external => true, external_libs => []}),
    {ok, #{self_contained := false}} =
        kylix_native_deps:resolve([], #{drivers => [odbc], verify_external => true, external_libs => [<<"libodbc.so">>]}),
    ok.

-spec test_runtime_url_guard_and_redact() -> ok.
test_runtime_url_guard_and_redact() ->
    ok = kylix_native_deps:check_url_allowed("postgres://u:p@localhost/db", [postgres]),
    ok = kylix_native_deps:check_url_allowed("sqlite::memory:", [sqlite]),
    ok = kylix_native_deps:check_url_allowed("sqlite:knote.db", [sqlite]),
    {error, {driver_not_compiled, sqlite, "sqlite", [postgres]}} =
        kylix_native_deps:check_url_allowed("sqlite::memory:", [postgres]),
    {error, {driver_not_compiled, mysql, "mysql", [postgres]}} =
        kylix_native_deps:check_url_allowed("mysql://u:p@localhost/db", [postgres]),
    "postgres://[REDACTED]@host:5432/db" = kylix_native_deps:redact_url("postgres://admin:topsecret@host:5432/db"),
    ok.

-spec test_lockfile_and_offline(binary()) -> ok.
test_lockfile_and_offline(Tmp) ->
    {ok, Res} = kylix_native_deps:resolve([], #{drivers => [postgres, sqlite]}),
    LockPath = filename:join(Tmp, "kylix.lock"),
    ok = kylix_native_deps:write_lock(LockPath, Res),
    {ok, Lock} = kylix_native_deps:read_lock(LockPath),
    %% Locked build succeeds with matching lockfile
    {ok, _} = kylix_native_deps:resolve([], #{drivers => [postgres, sqlite], locked => true, lock => Lock}),
    %% Locked build fails when lockfile missing or drifted
    {error, {missing_lockfile, 'KYLIX-E0404'}} =
        kylix_native_deps:resolve([], #{drivers => [postgres], locked => true, lock => none}),
    {error, {lock_mismatch, 'KYLIX-E0404', _, _}} =
        kylix_native_deps:resolve([], #{drivers => [postgres], locked => true, lock => Lock}),
    %% Offline build fails when feature unavailable, passes when present
    {error, {offline_missing_dependency, 'KYLIX-E0404', [<<"db-sqlite">>]}} =
        kylix_native_deps:resolve([], #{drivers => [postgres, sqlite], offline => true, offline_features => [<<"db-postgres">>]}),
    {ok, _} =
        kylix_native_deps:resolve([], #{drivers => [postgres, sqlite], offline => true, offline_features => [<<"db-postgres">>, <<"db-sqlite">>]}),
    ok.

-spec test_runtime_cache_lifecycle(binary()) -> ok.
test_runtime_cache_lifecycle(Tmp) ->
    CacheRoot = filename:join(Tmp, "cache"),
    Spec1 = #{
        vm_version => "1.0.5",
        abi => "beam-otp29",
        target => "x86_64-unknown-linux-gnu",
        features => [<<"db-sqlite">>, <<"db-postgres">>],
        lock_digest => "abc123",
        toolchain => "rustc-1.85",
        profile => "release"
    },
    %% Normalized feature order produces identical cache key
    Spec2 = Spec1#{features => [<<"db-postgres">>, <<"db-sqlite">>]},
    K1 = kylix_native_deps:cache_key(Spec1),
    K1 = kylix_native_deps:cache_key(Spec2),
    %% Changed ABI / features / lock / toolchain invalidates key
    true = K1 !== kylix_native_deps:cache_key(Spec1#{abi => "beam-otp30"}),
    true = K1 !== kylix_native_deps:cache_key(Spec1#{features => [<<"db-postgres">>]}),
    true = K1 !== kylix_native_deps:cache_key(Spec1#{lock_digest => "def456"}),
    true = K1 !== kylix_native_deps:cache_key(Spec1#{toolchain => "rustc-1.86"}),
    %% Miss before publish, hit after atomic publish
    {miss, not_found} = kylix_native_deps:cache_lookup(Spec1, CacheRoot),
    Payload = <<"fake-runtime-binary-bytes">>,
    {ok, K1, Dir} = kylix_native_deps:cache_publish(Spec1, Payload, CacheRoot, #{app => "demo"}),
    {hit, Payload, Man} = kylix_native_deps:cache_lookup(Spec2, CacheRoot),
    K1 = Man.key,
    %% Corruption detected by SHA-256 verification
    ok = file:write_file(filename:join(Dir, "runtime.bin"), <<"tampered-bytes">>),
    {miss, corrupt} = kylix_native_deps:cache_lookup(Spec1, CacheRoot),
    ok.

-spec cleanup_dir(binary() | charlist()) -> ok.
cleanup_dir(Dir) ->
    case file:list_dir(Dir) of
        {ok, Entries} ->
            lists:foreach(fun(E) ->
                Full = filename:join(Dir, E),
                case filelib:is_dir(Full) of
                    true -> cleanup_dir(Full);
                    false -> _ = file:delete(Full)
                end
            end, Entries),
            _ = file:del_dir(Dir);
        _ -> ok
    end.
