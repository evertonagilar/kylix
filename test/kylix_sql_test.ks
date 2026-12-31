%% Comprehensive test suite for Kylix SQL (-sql) & derived query types (#236).
%% Tests compile-time parsing/validation, polymorphic type-checking, lazy prepare,
%% per-connection caching, schema drift, SQL Injection, NULL/LEFT JOIN,
%% map & record materialization, DML/RETURNING, DDL and transactions on real SQLite.
-module(kylix_sql_test).

-export([run/0, contact/0, contact_rec/0]).

-include_lib("kylix/include/kylix_db.hrl").
-export_type([contact/0, contact_rec/0]).

-record contact_entity {
    id: pos_integer,
    name: string,
    phone: string | null = null
}.

%% --- Declarative -sql statements ---

-sql create_contacts :: {
    CREATE TABLE contacts (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        user_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        phone TEXT
    )
}.

-sql create_events :: {
    CREATE TABLE events (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        contact_id INTEGER NOT NULL,
        title TEXT NOT NULL,
        nr_fone TEXT
    )
}.

-sql insert_contact :: {
    INSERT INTO contacts (user_id, name, phone)
    VALUES (:user_id, :name, :phone)
}.

-sql insert_contact_returning :: #{
    INSERT INTO contacts (user_id, name, phone)
    VALUES (:user_id, :name, :phone)
    RETURNING id, name
}.

-sql insert_event :: {
    INSERT INTO events (contact_id, title, nr_fone)
    VALUES (:contact_id, :title, :nr_fone)
}.

-sql contact :: #{
    SELECT c.id, c.name, e.nr_fone AS telefone
    FROM contacts c
    LEFT JOIN events e ON e.contact_id = c.id
    WHERE c.user_id = :user_id
    ORDER BY c.id ASC
}.

-sql contact_rec :: #contact_entity{
    SELECT id, name, phone
    FROM contacts
    WHERE id = :id
}.

-sql contact_rec_default :: #contact_entity{
    SELECT id, name
    FROM contacts
    WHERE id = :id
}.

-sql contact_by_name :: #{
    SELECT id, name
    FROM contacts
    WHERE name = :name
    ORDER BY id ASC
}.

-sql contact_stats :: #{
    SELECT user_id, COUNT(*) AS total
    FROM contacts
    GROUP BY user_id
    ORDER BY user_id ASC
}.

-sql update_contact :: {
    UPDATE contacts
    SET name = :name,
        phone = :phone
    WHERE id = :id
}.

-sql delete_contact :: {
    DELETE FROM contacts
    WHERE id = :id
}.

-sql drop_events :: {
    DROP TABLE events
}.

-sql bad_type_table :: {
    CREATE TABLE contacts (
        id TEXT PRIMARY KEY,
        name INTEGER NOT NULL,
        phone TEXT
    )
}.

-sql insert_bad_type :: {
    INSERT INTO contacts (id, name, phone)
    VALUES (:id, :name, :phone)
}.

%% --- Typed helper functions verifying derived types ---

-spec list_contacts(kylix_db:conn(), integer()) -> {ok, [contact()]} | {error, kylix_db:db_error()}.
list_contacts(Db, UserId) ->
    kylix_db:query(Db, contact(), #{user_id => UserId}).

-spec find_contact_rec(kylix_db:conn(), integer()) -> {ok, [#contact_entity{}]} | {error, kylix_db:db_error()}.
find_contact_rec(Db, Id) ->
    kylix_db:query(Db, contact_rec(), #{id => Id}).

%% --- Test runner ---

-spec run() -> no_return().
run() ->
    Tests = [
        {"compile_time_static_validation", fun test_compile_time_validation/0},
        {"descriptor_pure_offline_no_io", fun test_descriptor_pure/0},
        {"dialect_compilation_and_params", fun test_dialect_compilation/0},
        {"sqlite_empty_and_prepare", fun test_sqlite_empty_and_prepare/0},
        {"sqlite_maps_left_join_null_and_agg", fun test_sqlite_maps_left_join/0},
        {"sqlite_records_and_defaults", fun test_sqlite_records/0},
        {"sqlite_dml_returning_and_tx", fun test_sqlite_dml_returning_tx/0},
        {"sqlite_sql_injection_protection", fun test_sql_injection/0},
        {"sqlite_schema_drift_and_conn_isolation", fun test_schema_drift_and_isolation/0},
        {"sqlite_incompatible_record_types", fun test_incompatible_record_types/0}
    ],
    Results = [run_one(Name, Fn) || {Name, Fn} <- Tests],
    Passed = length([ok || ok <- Results]),
    Total = length(Tests),
    io:format("kylix_sql: ~w of ~w passed~n", [Passed, Total]),
    case Passed === Total of
        true -> halt(0);
        false -> halt(1)
    end.

-spec run_one(erlang:string(), fun(() -> ok)) -> ok | fail.
run_one(Name, Fn) ->
    try
        ok = Fn(),
        io:format("  PASS ~s~n", [Name]),
        ok
    catch
        Class:Reason:Stack ->
            io:format("  FAIL ~s: ~p:~p~n~p~n", [Name, Class, Reason, Stack]),
            fail
    end.

%% 1. Compile-time static validation (offline, no DB required)
-spec test_compile_time_validation() -> ok.
test_compile_time_validation() ->
    %% SELECT * rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t1).\n-sql q :: #{ SELECT * FROM contacts }.\n", "t1.ks"),
    %% table.* rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t2).\n-sql q :: #{ SELECT c.* FROM contacts c }.\n", "t2.ks"),
    %% Duplicate column without alias rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t3).\n-sql q :: #{ SELECT c.id, e.id FROM contacts c JOIN events e ON e.id = c.id }.\n", "t3.ks"),
    %% Expression without AS alias rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t4).\n-sql q :: #{ SELECT COUNT(*) FROM contacts }.\n", "t4.ks"),
    %% Structural parameter in FROM / SET / ORDER BY / DDL rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t5).\n-sql q :: #{ SELECT id FROM :tbl }.\n", "t5.ks"),
    {error, {_, _, _}} = kylix_ks:string("-module(t6).\n-sql q :: { UPDATE contacts SET :col = 1 }.\n", "t6.ks"),
    {error, {_, _, _}} = kylix_ks:string("-module(t7).\n-sql q :: { CREATE TABLE :tbl (id INTEGER) }.\n", "t7.ks"),
    %% Multiple statements rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t8).\n-sql q :: #{ SELECT id FROM contacts; DROP TABLE contacts }.\n", "t8.ks"),
    %% Delimiter mismatch (SELECT in {}, UPDATE without RETURNING in #{})
    {error, {_, _, _}} = kylix_ks:string("-module(t9).\n-sql q :: { SELECT id FROM contacts }.\n", "t9.ks"),
    {error, {_, _, _}} = kylix_ks:string("-module(t10).\n-sql q :: #{ UPDATE contacts SET name = :n WHERE id = :id }.\n", "t10.ks"),
    %% Unknown target record rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t11).\n-sql q :: #missing_rec{ SELECT id FROM contacts }.\n", "t11.ks"),
    %% Record missing required field rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t12).\n-record r { id: integer, name: string }.\n-sql q :: #r{ SELECT id FROM contacts }.\n", "t12.ks"),
    %% Record extra unknown column rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t13).\n-record r { id: integer }.\n-sql q :: #r{ SELECT id, extra FROM contacts }.\n", "t13.ks"),
    %% Collision with existing function rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t14).\n-sql q :: #{ SELECT id FROM contacts }.\n-spec q() -> integer().\nq() -> 1.\n", "t14.ks"),
    %% Duplicate -sql name rejected
    {error, {_, _, _}} = kylix_ks:string("-module(t15).\n-sql q :: #{ SELECT id FROM contacts }.\n-sql q :: #{ SELECT name FROM contacts }.\n", "t15.ks"),
    %% SQL keywords remain contextual (usable as Kylix function/variable names outside -sql)
    {ok, _} = kylix_ks:string("-module(t16).\n-export([select/1]).\n-spec select(integer()) -> integer().\nselect(From) -> From + 1.\n", "t16.ks"),
    ok.

%% 2. Descriptor function is pure (no I/O, no DB connection)
-spec test_descriptor_pure() -> ok.
test_descriptor_pure() ->
    Desc = contact(),
    kylix_sql_descriptor = Desc.'__type__',
    select = Desc.kind,
    read = Desc.effect,
    map = Desc.result_mode,
    [user_id] = Desc.params,
    RetDesc = insert_contact_returning(),
    insert = RetDesc.kind,
    write = RetDesc.effect,
    true = RetDesc.has_returning,
    DdlDesc = create_contacts(),
    ddl = DdlDesc.kind,
    schema = DdlDesc.effect,
    command = DdlDesc.result_mode,
    ok.

%% 3. Dialect compilation & closed parameter validation
-spec test_dialect_compilation() -> ok.
test_dialect_compilation() ->
    Desc = update_contact(),
    {ok, SqlLite, [<<"Ana">>, <<"999">>, 7]} = kylix_db:compile_descriptor(sqlite, Desc, #{id => 7, name => <<"Ana">>, phone => <<"999">>}),
    true = binary:match(SqlLite, <<"?">>) !== nomatch,
    {ok, SqlPg, [<<"Ana">>, <<"999">>, 7]} = kylix_db:compile_descriptor(postgres, Desc, #{id => 7, name => <<"Ana">>, phone => <<"999">>}),
    true = binary:match(SqlPg, <<"$1">>) !== nomatch,
    true = binary:match(SqlPg, <<"$3">>) !== nomatch,
    %% Missing & unexpected params rejected
    {error, {missing_sql_param, phone}} = kylix_db:compile_descriptor(sqlite, Desc, #{id => 7, name => <<"Ana">>}),
    {error, {unexpected_sql_param, extra}} = kylix_db:compile_descriptor(sqlite, Desc, #{id => 7, name => <<"Ana">>, phone => <<"999">>, extra => 1}),
    %% Returning rejected on unsupported dialects
    {error, {unsupported_dialect_feature, mysql, returning}} = kylix_db:query(#{'__type__' => 'kylix_db_conn', url => <<"mysql://x">>, dialect => mysql, adapter => kylix_db_port}, insert_contact_returning(), #{user_id => 1, name => <<"A">>, phone => null}),
    ok.

%% 4. SQLite empty query + explicit prepare (never infers from first row, never executes)
-spec test_sqlite_empty_and_prepare() -> ok.
test_sqlite_empty_and_prepare() ->
    {ok, Db} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, _} = kylix_db:exec(Db, create_contacts()),
    {ok, _} = kylix_db:exec(Db, create_events()),
    %% Explicit prepare on empty table succeeds and resolves metadata without executing
    {ok, Prep} = kylix_db:prepare(Db, contact()),
    Cols = kylix_db:resolved_type(Prep),
    3 = length(Cols),
    [C1, C2, C3] = Cols,
    id = C1.name,
    name = C2.name,
    telefone = C3.name,
    true = C3.nullable,
    %% Empty query returns {ok, []}
    {ok, []} = list_contacts(Db, 42),
    %% Querying with prepared handle also works
    {ok, []} = kylix_db:query(Db, Prep, #{user_id => 42}),
    %% Mismatched API (query on command / exec on select) fails clearly at runtime too (compile-time rejects direct calls)
    {error, {invalid_descriptor_for_query, update_contact}} = apply(kylix_db, query, [Db, update_contact(), #{id => 1, name => <<"X">>, phone => null}]),
    {error, {invalid_descriptor_for_exec, contact}} = apply(kylix_db, exec, [Db, contact(), #{user_id => 1}]),
    ok = kylix_db:close_conn(Db),
    ok.

%% 5. Maps materialization, LEFT JOIN NULL, dot access & COUNT(*) aggregation
-spec test_sqlite_maps_left_join() -> ok.
test_sqlite_maps_left_join() ->
    {ok, Db} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, _} = kylix_db:exec(Db, create_contacts()),
    {ok, _} = kylix_db:exec(Db, create_events()),
    {ok, #{rows_affected := 1, last_insert_rowid := Id1}} = kylix_db:exec(Db, insert_contact(), #{user_id => 10, name => <<"Maria">>, phone => <<"111">>}),
    {ok, #{rows_affected := 1, last_insert_rowid := _Id2}} = kylix_db:exec(Db, insert_contact(), #{user_id => 10, name => <<"Joao">>, phone => null}),
    {ok, _} = kylix_db:exec(Db, insert_event(), #{contact_id => Id1, title => <<"Reuniao">>, nr_fone => <<"99999-0000">>}),
    {ok, Rows} = list_contacts(Db, 10),
    2 = length(Rows),
    [First, Second] = Rows,
    <<"Maria">> = First.name,
    <<"99999-0000">> = First.telefone,
    <<"Joao">> = Second.name,
    null = Second.telefone,
    %% Aggregation COUNT(*)
    {ok, [Stat]} = kylix_db:query(Db, contact_stats()),
    10 = Stat.user_id,
    2 = Stat.total,
    ok = kylix_db:close_conn(Db),
    ok.

%% 6. Record materialization (#contact_entity{}) with defaults
-spec test_sqlite_records() -> ok.
test_sqlite_records() ->
    {ok, Db} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, _} = kylix_db:exec(Db, create_contacts()),
    {ok, #{last_insert_rowid := Id1}} = kylix_db:exec(Db, insert_contact(), #{user_id => 1, name => <<"Carla">>, phone => <<"888">>}),
    {ok, [Rec]} = find_contact_rec(Db, Id1),
    #contact_entity{id = Id1, name = <<"Carla">>, phone = <<"888">>} = Rec,
    %% Omitted field with default uses record default (null)
    {ok, [RecDef]} = kylix_db:query(Db, contact_rec_default(), #{id => Id1}),
    #contact_entity{id = Id1, name = <<"Carla">>, phone = null} = RecDef,
    ok = kylix_db:close_conn(Db),
    ok.

%% 7. DML, INSERT ... RETURNING, UPDATE, DELETE & transactions (commit + rollback)
-spec test_sqlite_dml_returning_tx() -> ok.
test_sqlite_dml_returning_tx() ->
    {ok, Db} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, _} = kylix_db:exec(Db, create_contacts()),
    %% INSERT ... RETURNING materializes typed map
    {ok, [Created]} = kylix_db:query(Db, insert_contact_returning(), #{user_id => 5, name => <<"Pedro">>, phone => <<"555">>}),
    <<"Pedro">> = Created.name,
    Id = Created.id,
    true = is_integer(Id) andalso Id > 0,
    %% UPDATE & DELETE via exec/3
    {ok, #{rows_affected := 1}} = kylix_db:exec(Db, update_contact(), #{id => Id, name => <<"Pedro Silva">>, phone => <<"556">>}),
    {ok, [Updated]} = kylix_db:query(Db, contact_rec(), #{id => Id}),
    <<"Pedro Silva">> = Updated#contact_entity.name,
    %% Transaction rollback on {error, ...}
    {error, {tx_rolled_back, error, abort_now}} = kylix_db:transaction(Db, fun(Tx) ->
        {ok, _} = kylix_db:exec(Tx, update_contact(), #{id => Id, name => <<"RolledBack">>, phone => <<"000">>}),
        {error, abort_now}
    end),
    {ok, [AfterRb]} = kylix_db:query(Db, contact_rec(), #{id => Id}),
    <<"Pedro Silva">> = AfterRb#contact_entity.name,
    %% Delete
    {ok, #{rows_affected := 1}} = kylix_db:exec(Db, delete_contact(), #{id => Id}),
    {ok, []} = kylix_db:query(Db, contact_rec(), #{id => Id}),
    ok = kylix_db:close_conn(Db),
    ok.

%% 8. SQL Injection protection with real SQLite
-spec test_sql_injection() -> ok.
test_sql_injection() ->
    {ok, Db} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, _} = kylix_db:exec(Db, create_contacts()),
    Payload = <<"'; DROP TABLE contacts; --">>,
    Payload2 = <<"a' OR '1'='1">>,
    {ok, _} = kylix_db:exec(Db, insert_contact(), #{user_id => 1, name => Payload, phone => <<"123">>}),
    {ok, _} = kylix_db:exec(Db, insert_contact(), #{user_id => 1, name => <<"Alice">>, phone => <<"456">>}),
    %% Searching with injection payload matches only the literal row, never executes DROP or returns Alice
    {ok, [Hit]} = kylix_db:query(Db, contact_by_name(), #{name => Payload}),
    Payload = Hit.name,
    {ok, []} = kylix_db:query(Db, contact_by_name(), #{name => Payload2}),
    %% Table is still intact with 2 rows
    {ok, [Stat]} = kylix_db:query(Db, contact_stats()),
    2 = Stat.total,
    ok = kylix_db:close_conn(Db),
    ok.

%% 9. Schema drift detection & connection isolation
-spec test_schema_drift_and_isolation() -> ok.
test_schema_drift_and_isolation() ->
    {ok, Db1} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, Db2} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, _} = kylix_db:exec(Db1, create_contacts()),
    {ok, _} = kylix_db:exec(Db1, create_events()),
    %% Db1 prepares and caches contact()
    {ok, []} = list_contacts(Db1, 1),
    %% Db2 does NOT have tables: isolated cache must fail on Db2 without affecting Db1
    {error, _} = list_contacts(Db2, 1),
    %% Db1 still works
    {ok, []} = list_contacts(Db1, 1),
    %% Schema drift on Db1: drop events table -> cache invalidated -> next query fails cleanly
    {ok, _} = kylix_db:exec(Db1, drop_events()),
    {error, _} = list_contacts(Db1, 1),
    ok = kylix_db:close_conn(Db1),
    ok = kylix_db:close_conn(Db2),
    ok.

%% 10. Incompatible SQL types rejected during record materialization
-spec test_incompatible_record_types() -> ok.
test_incompatible_record_types() ->
    {ok, Db} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, _} = kylix_db:exec(Db, bad_type_table()),
    {ok, _} = kylix_db:exec(Db, insert_bad_type(), #{id => <<"not-an-int">>, name => 999, phone => <<"x">>}),
    {error, {record_field_type_mismatch, contact_entity, _, _}} = kylix_db:query(Db, contact_rec(), #{id => <<"not-an-int">>}),
    ok = kylix_db:close_conn(Db),
    ok.
