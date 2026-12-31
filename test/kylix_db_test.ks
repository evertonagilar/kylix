%% Test suite for kylix_db SQL dialect compiler & Database Query Provider (#166, #181 Stage D).
-module(kylix_db_test).
-export([run/0]).

-sql select_item_id :: #{
    SELECT id
    FROM items
}.

-spec run() -> ok.
run() ->
    Tests = [
        {postgres_dialect_and_params, fun test_postgres_dialect_and_params/0},
        {sqlite_and_mysql_dialects, fun test_sqlite_and_mysql_dialects/0},
        {injection_and_identifier_safety, fun test_injection_and_identifier_safety/0},
        {partial_pushdown_and_residuals, fun test_partial_pushdown_and_residuals/0},
        {remote_policy_and_explain, fun test_remote_policy_and_explain/0},
        {runtime_driver_guard, fun test_runtime_driver_guard/0},
        {transactions_commit_rollback, fun test_transactions_commit_rollback/0},
        {query_and_cursor_lifecycle, fun test_query_and_cursor_lifecycle/0}
    ],
    lists:foreach(fun({Name, Fn}) ->
        Fn(),
        io:format("  ok ~s~n", [Name])
    end, Tests),
    io:format("db: ~B of ~B passed~n", [length(Tests), length(Tests)]),
    halt(0).

-spec test_postgres_dialect_and_params() -> ok.
test_postgres_dialect_and_params() ->
    Ops = [
        {'filter', {eq, "namespace", "production"}},
        {'filter', {'in', "phase", ["Running", "Pending"]}},
        {'filter', {is_not_null, "node_name"}},
        {'project', ["name", "phase"]},
        {'sort', [{"name", asc}]},
        {'distinct', strict},
        {'limit', 10},
        {'offset', 20}
    ],
    {ok, Plan} = kylix_db:compile_sql(postgres, "public.pods", Ops),
    <<"SELECT DISTINCT \"name\", \"phase\" FROM \"public\".\"pods\" "
      "WHERE \"namespace\" = $1 AND \"phase\" IN ($2, $3) AND \"node_name\" IS NOT NULL "
      "ORDER BY \"name\" ASC LIMIT $4 OFFSET $5">> = Plan.sql,
    ["production", "Running", "Pending", 10, 20] = Plan.params,
    [] = Plan.residual,
    ok.

-spec test_sqlite_and_mysql_dialects() -> ok.
test_sqlite_and_mysql_dialects() ->
    Ops = [
        {'filter', {gte, "age", 18}},
        {'project', ["id", "name"]},
        {'sort', [{"id", desc}]},
        {'limit', 5}
    ],
    {ok, Sq} = kylix_db:compile_sql(sqlite, "users", Ops),
    <<"SELECT \"id\", \"name\" FROM \"users\" WHERE \"age\" >= ? ORDER BY \"id\" DESC LIMIT ?">> = Sq.sql,
    [18, 5] = Sq.params,
    {ok, My} = kylix_db:compile_sql(mysql, "app.users", Ops),
    <<"SELECT `id`, `name` FROM `app`.`users` WHERE `age` >= ? ORDER BY `id` DESC LIMIT ?">> = My.sql,
    [18, 5] = My.params,
    ok.

-spec test_injection_and_identifier_safety() -> ok.
test_injection_and_identifier_safety() ->
    Hostile = "production'; DROP TABLE pods; --",
    {ok, Plan} = kylix_db:compile_sql(postgres, "pods", [{'filter', {eq, "namespace", Hostile}}]),
    <<"SELECT * FROM \"pods\" WHERE \"namespace\" = $1">> = Plan.sql,
    [Hostile] = Plan.params,
    {error, {invalid_identifier, _}} = kylix_db:compile_sql(postgres, "pods; DROP TABLE x", []),
    {error, {invalid_identifier, _}} = kylix_db:quote_ident(postgres, "name; --"),
    {error, {invalid_identifier, _}} = kylix_db:quote_ident(postgres, "a OR 1=1"),
    {ok, SafeProj} = kylix_db:compile_sql(postgres, "pods", [{'project', ["name; --"]}]),
    <<"SELECT * FROM \"pods\"">> = SafeProj.sql,
    [{'project', ["name; --"]}] = SafeProj.residual,
    {ok, SafeF} = kylix_db:compile_sql(postgres, "pods", [{'filter', {eq, "a OR 1=1", 1}}]),
    <<"SELECT * FROM \"pods\"">> = SafeF.sql,
    [{'filter', {eq, "a OR 1=1", 1}}] = SafeF.residual,
    ok.

-spec test_partial_pushdown_and_residuals() -> ok.
test_partial_pushdown_and_residuals() ->
    LocalFn = fun(R) -> R end,
    Ops = [
        {'filter', {eq, "namespace", "prod"}},
        {'filter', {local_only, LocalFn}},
        {'project', ["name"]},
        {'limit', 5}
    ],
    {ok, Plan} = kylix_db:compile_sql(postgres, "pods", Ops),
    %% Must keep SELECT * (for residual filter) and move LIMIT into residual!
    <<"SELECT * FROM \"pods\" WHERE \"namespace\" = $1">> = Plan.sql,
    ["prod"] = Plan.params,
    true = lists:any(fun({'limit', 5}) -> true; (_) -> false end, Plan.residual),
    true = lists:any(fun({'filter', {local_only, _}}) -> true; (_) -> false end, Plan.residual),
    false = lists:any(fun({'limit', _}) -> true; (_) -> false end, Plan.pushed),
    ok.

-spec test_remote_policy_and_explain() -> ok.
test_remote_policy_and_explain() ->
    {ok, Conn} = kylix_db:connect("postgres://admin:topsecret@db.local/empresa", #{policy => #{allow_local => false}}),
    #{url := "postgres://[REDACTED]@db.local/empresa"} = kylix_db:redact_conn(Conn),
    Table = kylix_db:table(Conn, "pods"),
    {error, {unsupported_plan, kylix_db, residual_on_remote, _}} =
        kylix_query_provider:plan_query(Table, [{'filter', {local_only, fun(X) -> X end}}], #{}),
    {ok, Ex} = kylix_query_provider:explain(
        Table,
        [{'filter', {eq, "namespace", "production"}}, {'limit', 10}],
        #{params => ["production"]}),
    true = Ex.contains("postgres"),
    true = Ex.contains("remote"),
    true = Ex.contains("bound parameter types: string"),
    false = Ex.contains("topsecret"),
    ok.

-spec test_runtime_driver_guard() -> ok.
test_runtime_driver_guard() ->
    {error, {driver_not_compiled, mysql, "mysql", [postgres]}} =
        kylix_db:connect("mysql://u:p@localhost/db", #{drivers => [postgres]}),
    {ok, _} = kylix_db:connect("postgres://u:p@localhost/db", #{drivers => [postgres]}),
    ok.

-spec test_transactions_commit_rollback() -> ok.
test_transactions_commit_rollback() ->
    Log = atomics:new(3, []), %% 1=begin, 2=commit, 3=rollback
    Adapter = fun(_Conn, Op, _Payload) ->
        case Op of
            begin_tx -> atomics:add(Log, 1, 1), {ok, tx_1};
            commit -> atomics:add(Log, 2, 1), ok;
            rollback -> atomics:add(Log, 3, 1), ok;
            query -> {ok, [#{"id" => 1}]}
        end
    end,
    {ok, Conn} = kylix_db:connect("sqlite:///tmp/test.db", #{adapter => Adapter}),
    {ok, ok_val} = kylix_db:transaction(Conn, fun(Tx) ->
        {ok, [#{id := 1}]} = kylix_db:query(Tx, select_item_id()),
        ok_val
    end),
    {1, 1, 0} = {atomics:get(Log, 1), atomics:get(Log, 2), atomics:get(Log, 3)},
    %% Rollback on exception
    {error, {tx_rolled_back, error, boom}} = kylix_db:transaction(Conn, fun(_Tx) -> error(boom) end),
    {2, 1, 1} = {atomics:get(Log, 1), atomics:get(Log, 2), atomics:get(Log, 3)},
    %% Rollback on {error, Reason} return (never accidentally commits errors!)
    {error, {tx_rolled_back, error, constraint_violation}} = kylix_db:transaction(Conn, fun(_Tx) -> {error, constraint_violation} end),
    {3, 1, 2} = {atomics:get(Log, 1), atomics:get(Log, 2), atomics:get(Log, 3)},
    %% SQLx short forms sqlite::memory: and sqlite:knote.db accepted
    {ok, MemConn} = kylix_db:connect("sqlite::memory:", #{drivers => [sqlite], adapter => Adapter}),
    sqlite = MemConn.dialect,
    {ok, ShortConn} = kylix_db:connect("sqlite:knote.db", #{drivers => [sqlite], adapter => Adapter}),
    sqlite = ShortConn.dialect,
    %% Forged/plain string descriptors rejected at runtime; removed query_sql/exec_sql not exported
    {error, {invalid_sql_descriptor, _}} = erlang:apply(kylix_db, query, [Conn, "SELECT 1", #{}]),
    {error, {invalid_sql_descriptor, _}} = erlang:apply(kylix_db, query, [Conn, #{'__type__' => kylix_sql_descriptor, sql_parts => []}, #{}]),
    false = erlang:function_exported(kylix_db, query_sql, 3),
    false = erlang:function_exported(kylix_db, exec_sql, 3),
    %% Invalid connect options rejected at runtime
    {error, {invalid_db_option, busy_timeout, -1}} = erlang:apply(kylix_db, connect, ["sqlite::memory:", #{busy_timeout => -1, adapter => Adapter}]),
    {error, {invalid_db_option, journal_mode, invalid_mode}} = erlang:apply(kylix_db, connect, ["sqlite::memory:", #{journal_mode => invalid_mode, adapter => Adapter}]),
    %% Unsupported driver features reported explicitly
    {error, {unsupported_driver_feature, postgres, foreign_keys}} =
        kylix_db:connect("postgres://localhost/db", #{drivers => [postgres], adapter => Adapter, foreign_keys => true}),
    {ok, PgConn} = kylix_db:connect("postgres://localhost/db", #{drivers => [postgres], adapter => Adapter}),
    {error, {unsupported_driver_feature, postgres, integrity_check}} = kylix_db:integrity_check(PgConn),
    {error, {unsupported_driver_feature, postgres, backup}} = kylix_db:backup(PgConn, "/tmp/pg.bak"),
    {error, {unsupported_driver_feature, postgres, diagnose}} = kylix_db:diagnose(PgConn),
    ok.

-spec test_query_and_cursor_lifecycle() -> ok.
test_query_and_cursor_lifecycle() ->
    Closes = atomics:new(1, []),
    Fetches = atomics:new(1, []),
    Rows = [
        #{"name" => "api", "active" => true},
        #{"name" => "old", "active" => false},
        #{"name" => "web", "active" => true}
    ],
    Adapter = fun(_Conn, Op, Payload) ->
        case Op of
            open_cursor -> {ok, cur_42};
            fetch_cursor ->
                #{cursor_id := cur_42} = Payload,
                Step = atomics:add_get(Fetches, 1, 1),
                case Step of
                    1 -> {ok, [hd(Rows)], false};
                    2 -> {ok, tl(Rows), true};
                    _ -> {ok, [], true}
                end;
            query -> {ok, Rows};
            close_cursor ->
                case Payload of #{cursor_id := cur_42} -> atomics:add(Closes, 1, 1); _ -> ok end,
                ok
        end
    end,
    {ok, Conn} = kylix_db:connect("postgres://localhost/empresa", #{adapter => Adapter}),
    Table = kylix_db:table(Conn, "pods"),
    %% Direct Kylix Query with incremental cursor_id delivery
    Active = [from P in Table where P.active === true orderby P.name select P.name],
    ["api", "web"] = Active,
    %% Early take on lazy stream closes exact cursor_id without fetching remaining pages
    atomics:put(Fetches, 1, 0),
    Lazy = lazy from P in Table limit 1 select P.name,
    {ok, ["api"]} = kylix_stream:to_list(Lazy),
    1 = atomics:get(Fetches, 1),
    true = atomics:get(Closes, 1) >= 2,
    ok.
