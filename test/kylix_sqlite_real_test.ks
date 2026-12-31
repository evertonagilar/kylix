%% Real SQLite integration tests via SQLx native helper (kylix-db-helper, #166, #236, #239).
%% Zero mocks: runs real SQLite in-memory (sqlite::memory:), persistent file with restart,
%% typed connect options, versioned migrations (ordering, idempotency, checksum, triggers,
%% rollback, concurrent startup, out-of-order, duplicates), online backup & validated restore,
%% diagnostics, ping, Kylix Query eager & lazy, and standalone `kylix build` executable with
%% bundled migrations running from an empty directory.
-module(kylix_sqlite_real_test).

-export([run/0]).

-include_lib("kylix/include/kylix_db.hrl").

-sql create_notes :: {
    CREATE TABLE notes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        title TEXT NOT NULL,
        body TEXT,
        archived INTEGER NOT NULL DEFAULT 0
    )
}.

-sql insert_note :: {
    INSERT INTO notes (title, body, archived)
    VALUES (:title, :body, :archived)
}.

-sql note_body_by_title :: #{
    SELECT body
    FROM notes
    WHERE title = :title
}.

-sql count_notes :: #{
    SELECT COUNT(*) AS cnt
    FROM notes
}.

-sql create_contacts :: {
    CREATE TABLE contacts (
        id INTEGER PRIMARY KEY,
        name TEXT NOT NULL
    )
}.

-sql insert_contact :: {
    INSERT INTO contacts (name)
    VALUES (:name)
}.

-sql select_audit_logs :: #{
    SELECT msg
    FROM audit_logs
    ORDER BY id ASC
}.

-sql count_items :: #{
    SELECT COUNT(*) AS cnt
    FROM items
}.

-sql left_behind :: #{
    SELECT name
    FROM sqlite_master
    WHERE name = 'left_behind'
}.

%% The number of the process too: without it, what a run that failed left in /tmp comes back in the next one.
-spec temp(charlist()) -> charlist().
temp(Name) ->
    lists:flatten(io_lib:format("/tmp/kylix_~ts_~ts_~w", [Name, os:getpid(), erlang:unique_integer([positive])])).

-spec run() -> ok.
run() ->
    Tests = [
        {"sqlite_memory_crud_query_and_tx", fun test_sqlite_memory/0},
        {"sqlite_persistent_file_restart", fun test_sqlite_persistent_file/0},
        {"sqlite_connect_options_and_diagnostics", fun test_connect_options_and_diagnostics/0},
        {"sqlite_backup_and_restore", fun test_backup_and_restore/0},
        {"sqlite_migrations_full_lifecycle", fun test_migrations_full_lifecycle/0},
        {"sqlite_migrations_concurrent_startup", fun test_migrations_concurrent_startup/0},
        {"sqlite_standalone_executable_empty_dir", fun test_sqlite_standalone_executable/0}
    ],
    Results = [run_one(Name, F) || {Name, F} <- Tests],
    Passed = length([ok || ok <- Results]),
    Total = length(Tests),
    io:format("kylix_sqlite_real_test: ~w of ~w passed~n", [Passed, Total]),
    case Passed =:= Total of
        true -> ok;
        false -> error({failed, Total - Passed})
    end.

-spec run_one(erlang:string(), fun(() -> ok)) -> ok | fail.
run_one(Name, F) ->
    try
        ok = F(),
        io:format("  ok ~ts~n", [Name]),
        ok
    catch
        C:R:St ->
            io:format("  FAIL ~ts: ~p:~p~n~p~n", [Name, C, R, St]),
            fail
    end.

%% 1. Real sqlite::memory: CRUD via -sql, SQL injection parameter safety, Kylix Query eager & lazy, real tx commit/rollback
-spec test_sqlite_memory() -> ok.
test_sqlite_memory() ->
    {ok, DB} = kylix_db:connect(#datasource{url = "sqlite::memory:", sqlite = #{foreign_keys => true, busy_timeout => 5000, journal_mode => wal}}),
    defer kylix_db:close_conn(DB),

    ok = kylix_db:ping(DB),
    {ok, _} = kylix_db:exec(DB, create_notes()),

    %% Parameterized insert including SQL injection payload treated strictly as data
    EvilTitle = "'; DROP TABLE notes; --",
    {ok, #{rows_affected := 1}} = kylix_db:exec(DB, insert_note(), #{title => "Alpha", body => "First note", archived => 0}),
    {ok, #{rows_affected := 1}} = kylix_db:exec(DB, insert_note(), #{title => "Beta", body => null, archived => 1}),
    {ok, #{rows_affected := 1}} = kylix_db:exec(DB, insert_note(), #{title => EvilTitle, body => "Safe payload", archived => 0}),

    %% Eager Kylix Query against real SQLite table
    NotesTable = kylix_db:table(DB, "notes"),
    Active = [from N in NotesTable
              where N.archived === 0
              orderby N.title
              select #{title => N.title, body => N.body}],
    [#{title := EvilTitle, body := "Safe payload"}, #{title := "Alpha", body := "First note"}] = Active,

    %% Lazy incremental streaming with early take
    Lazy = lazy from N in NotesTable limit 1 select N.title,
    {ok, ["Alpha"]} = kylix_stream:to_list(Lazy),

    %% NULL preservation
    {ok, [#{body := null}]} = kylix_db:query(DB, note_body_by_title(), #{title => "Beta"}),

    %% Real transaction commit
    {ok, committed} = kylix_db:transaction(DB, fun(Tx) ->
        {ok, #{rows_affected := 1}} = kylix_db:exec(Tx, insert_note(), #{title => "Gamma", body => "In tx", archived => 0}),
        committed
    end),
    {ok, [#{cnt := 4}]} = kylix_db:query(DB, count_notes()),

    %% Real transaction rollback on {error, _} return
    {error, {tx_rolled_back, error, abort_me}} = kylix_db:transaction(DB, fun(Tx) ->
        {ok, #{rows_affected := 1}} = kylix_db:exec(Tx, insert_note(), #{title => "ShouldRollback", body => "No", archived => 0}),
        {error, abort_me}
    end),
    {ok, [#{cnt := 4}]} = kylix_db:query(DB, count_notes()),

    %% Real transaction rollback on exception
    {error, {tx_rolled_back, error, boom}} = kylix_db:transaction(DB, fun(Tx) ->
        {ok, #{rows_affected := 1}} = kylix_db:exec(Tx, insert_note(), #{title => "ShouldAlsoRollback", body => "No", archived => 0}),
        error(boom)
    end),
    {ok, [#{cnt := 4}]} = kylix_db:query(DB, count_notes()),
    ok.

%% 2. Persistent SQLite file: write -> close -> reopen -> verify persistence
-spec test_sqlite_persistent_file() -> ok.
test_sqlite_persistent_file() ->
    DbFile = temp(~s"sqlite_persist") ++ ~s".db",
    defer file:delete(DbFile),
    defer file:delete(DbFile ++ ~s"-wal"),
    defer file:delete(DbFile ++ ~s"-shm"),

    Url = unicode:characters_to_binary(~s"sqlite://" ++ DbFile),
    {ok, DB1} = kylix_db:connect(#datasource{url = Url}),
    {ok, _} = kylix_db:exec(DB1, create_contacts()),
    {ok, _} = kylix_db:exec(DB1, insert_contact(), #{name => "Ada Lovelace"}),
    ok = kylix_db:close_conn(DB1),

    %% Reopen fresh connection and verify data persisted
    {ok, DB2} = kylix_db:connect(#datasource{url = Url}),
    defer kylix_db:close_conn(DB2),
    Names = [from C in kylix_db:table(DB2, "contacts") select C.name],
    ["Ada Lovelace"] = Names,
    ok.

%% 3. Typed connect options, integrity_check and diagnose
-spec test_connect_options_and_diagnostics() -> ok.
test_connect_options_and_diagnostics() ->
    DbFile = temp(~s"sqlite_diag") ++ ~s".db",
    defer file:delete(DbFile),
    defer file:delete(DbFile ++ ~s"-wal"),
    defer file:delete(DbFile ++ ~s"-shm"),

    Url = unicode:characters_to_binary(~s"sqlite://" ++ DbFile),
    {ok, DB} = kylix_db:connect(#datasource{url = Url, sqlite = #{foreign_keys => true, busy_timeout => 7500, journal_mode => wal, synchronous => normal}}),
    defer kylix_db:close_conn(DB),

    {ok, #{ok := true, status := "ok"}} = kylix_db:integrity_check(DB),
    {ok, Diag} = kylix_db:diagnose(DB),
    true = Diag.ok,
    sqlite = Diag.dialect,
    true = Diag.foreign_keys,
    "wal" = Diag.journal_mode,
    7500 = Diag.busy_timeout,
    [] = Diag.migrations,
    true = Diag.file_bytes >= 0,
    ok.

%% 4. Online consistent backup & validated restore (including error cases)
-spec test_backup_and_restore() -> ok.
test_backup_and_restore() ->
    %% Letters with accents, and what a URL would take for something else.
    Dir = temp(~s"sqlite_bk"),
    Base = Dir ++ "/anotações 100% ok?".to_charlist(),
    ok = filelib:ensure_path(Dir),
    defer file:del_dir_r(Dir),
    DbFile = Dir ++ ~s"/src.db",
    BackupFile = Base ++ ~s"_backup.db",
    TargetFile = Dir ++ ~s"/restored.db",
    BadFile = Base ++ ~s"_corrupt.db",

    Url = unicode:characters_to_binary(~s"sqlite://" ++ DbFile),
    {ok, DB} = kylix_db:connect(#datasource{url = Url}),
    {ok, _} = kylix_db:exec(DB, create_contacts()),
    {ok, _} = kylix_db:exec(DB, insert_contact(), #{name => "Grace Hopper"}),
    {ok, #{bytes := Bytes}} = kylix_db:backup(DB, BackupFile),
    true = Bytes > 0,
    %% The name in the disk is the one that was asked for, and nothing else was left there
    ["anotações 100% ok?_backup.db", "src.db"] =
        [unicode:characters_to_binary(F) || {ok, Fs} <- [file:list_dir(Dir)], F <- lists:sort(Fs), not lists:member($-, F)],
    %% An existing backup is kept, unless asked; and never over the database itself, not even through a link
    {error, {destination_exists, _}} = kylix_db:backup(DB, BackupFile),
    {ok, #{bytes := Bytes}} = kylix_db:backup(DB, BackupFile, #{overwrite => true}),
    {error, {backup_same_file, _}} = kylix_db:backup(DB, DbFile, #{overwrite => true}),
    LinkFile = Dir ++ ~s"/link.db",
    ok = file:make_symlink(DbFile, LinkFile),
    {error, {backup_same_file, _}} = kylix_db:backup(DB, LinkFile, #{overwrite => true}),
    ok = kylix_db:close_conn(DB),

    %% Restore into target file
    {ok, #{bytes := RBytes}} = kylix_db:restore(BackupFile, TargetFile),
    true = RBytes > 0,
    {ok, RDB} = kylix_db:connect(#datasource{url = unicode:characters_to_binary(~s"sqlite://" ++ TargetFile)}),
    ["Grace Hopper"] = [from C in kylix_db:table(RDB, "contacts") select C.name],
    ok = kylix_db:close_conn(RDB),

    %% Error cases: missing backup, same file, :memory:, corrupt backup
    {error, {backup_not_found, _}} = kylix_db:restore(Base ++ ~s"_missing.db", TargetFile),
    {error, {restore_same_file, _}} = kylix_db:restore(BackupFile, BackupFile),
    {error, cannot_restore_memory_db} = kylix_db:restore(BackupFile, ":memory:"),
    {error, {destination_exists, _}} = kylix_db:restore(BackupFile, TargetFile),
    ok = file:write_file(BadFile, "not a sqlite database file at all"),
    {error, {invalid_backup, not_a_sqlite_database}} = kylix_db:restore(BadFile, TargetFile, #{overwrite => true}),
    %% For SQLite an empty file is an empty database: it would erase everything
    ok = file:write_file(BadFile, <<>>),
    {error, {invalid_backup, not_a_sqlite_database}} = kylix_db:restore(BadFile, TargetFile, #{overwrite => true}),
    %% The header is right, and the rest was cut
    {ok, Whole} = file:read_file(BackupFile),
    ok = file:write_file(BadFile, binary:part(Whole, 0, byte_size(Whole) div 2)),
    {error, _} = kylix_db:restore(BadFile, TargetFile, #{overwrite => true}),
    %% Target must still be intact after failed corrupt restore!
    {ok, RDB2} = kylix_db:connect(#datasource{url = unicode:characters_to_binary(~s"sqlite://" ++ TargetFile)}),
    ["Grace Hopper"] = [from C in kylix_db:table(RDB2, "contacts") select C.name],
    {ok, _} = kylix_db:exec(RDB2, insert_contact(), #{name => "Only in the target"}),
    %% Open: refused. Closed: replaced, without the log of the old one.
    {error, {restore_target_in_use, _}} = kylix_db:restore(BackupFile, TargetFile, #{overwrite => true}),
    2 = length([from C in kylix_db:table(RDB2, "contacts") select C.name]),
    ok = kylix_db:close_conn(RDB2),
    {ok, _} = kylix_db:restore(BackupFile, TargetFile, #{overwrite => true}),
    {ok, RDB3} = kylix_db:connect(#datasource{url = unicode:characters_to_binary(~s"sqlite://" ++ TargetFile)}),
    ["Grace Hopper"] = [from C in kylix_db:table(RDB3, "contacts") select C.name],
    ok = kylix_db:close_conn(RDB3),
    %% Nothing half done is left
    {ok, Left} = file:list_dir(Dir),
    [] = [F || F <- Left, lists:suffix(~s".tmp", F)],
    ok.

%% 5. Versioned migrations: ordering (V2 < V10), complex triggers/semicolons, idempotency,
%%    upgrade, checksum mismatch, duplicate version, invalid filename, out-of-order & rollback
-spec test_migrations_full_lifecycle() -> ok.
test_migrations_full_lifecycle() ->
    Dir = temp(~s"mig"),
    DbFile = Dir ++ ~s"/app.db",
    MigDir = Dir ++ ~s"/migrations",
    ok = filelib:ensure_path(MigDir),
    defer file:del_dir_r(Dir),

    %% V001: table + trigger with BEGIN ...; END; + semicolon inside string literal + comments
    V1 = "-- initial schema; with comment\n"
         "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);\n"
         "CREATE TABLE audit_logs (id INTEGER PRIMARY KEY AUTOINCREMENT, msg TEXT NOT NULL);\n"
         "CREATE TRIGGER items_after_insert AFTER INSERT ON items\n"
         "BEGIN\n"
         "    INSERT INTO audit_logs (msg) VALUES ('inserted; ' || NEW.name);\n"
         "END;\n",
    V2 = "INSERT INTO items (name) VALUES ('from_v2;ok');\n",
    V10 = "INSERT INTO items (name) VALUES ('from_v10');\n",
    ok = file:write_file(filename:join(MigDir, ~s"V001__init.sql"), V1),
    ok = file:write_file(filename:join(MigDir, ~s"V2__seed.sql"), V2),
    ok = file:write_file(filename:join(MigDir, ~s"V10__more.sql"), V10),

    Url = unicode:characters_to_binary(~s"sqlite://" ++ DbFile),
    {ok, DB} = kylix_db:connect(#datasource{url = Url}),
    defer kylix_db:close_conn(DB),

    %% First apply: deterministic numeric order V001 -> V2 -> V10
    {ok, Rep1} = kylix_db_migration:apply(DB, MigDir),
    ["V001__init.sql", "V2__seed.sql", "V10__more.sql"] = Rep1.applied,
    [] = Rep1.skipped,
    "V10__more.sql" = Rep1.current_version,

    %% Trigger ran for both V2 and V10 inserts
    {ok, [#{msg := "inserted; from_v2;ok"}, #{msg := "inserted; from_v10"}]} = kylix_db:query(DB, select_audit_logs()),

    %% Idempotent re-run
    {ok, Rep2} = kylix_db_migration:apply(DB, MigDir),
    [] = Rep2.applied,
    ["V001__init.sql", "V2__seed.sql", "V10__more.sql"] = Rep2.skipped,

    %% Status & history
    {ok, #{pending := [], current_version := "V10__more.sql"}} = kylix_db_migration:status(DB, MigDir),
    {ok, Hist} = kylix_db_migration:history(DB),
    3 = length(Hist),

    %% Out-of-order migration rejected by default
    ok = file:write_file(filename:join(MigDir, ~s"V5__late.sql"), "INSERT INTO items (name) VALUES ('late');\n"),
    {error, {out_of_order_migration, "V5__late.sql", 5, 10}} = kylix_db_migration:apply(DB, MigDir),
    ok = file:delete(filename:join(MigDir, ~s"V5__late.sql")),

    %% Failing migration rolls back atomically (statement 1 rolled back when statement 2 fails)
    V11Bad = "INSERT INTO items (name) VALUES ('should_rollback');\n"
             "INSERT INTO nonexistent_table (x) VALUES (1);\n",
    ok = file:write_file(filename:join(MigDir, ~s"V11__broken.sql"), V11Bad),
    {error, {migration_failed, "V11__broken.sql", execute, _}} = kylix_db_migration:apply(DB, MigDir),
    {ok, [#{cnt := 2}]} = kylix_db:query(DB, count_items()),
    ok = file:delete(filename:join(MigDir, ~s"V11__broken.sql")),

    %% A script with its own COMMIT or ROLLBACK would escape the transaction: refused, and nothing of it is left
    lists:foreach(fun(Control) ->
        V12 = filename:join(MigDir, ~s"V12__control.sql"),
        ok = file:write_file(V12, <<"CREATE TABLE left_behind (x);\n", Control/binary, ";\nCREATE TABLE left_behind_2 (x);\n">>),
        {error, {migration_failed, "V12__control.sql", execute, {db_error, Why}}} = kylix_db_migration:apply(DB, MigDir),
        true = Why.contains("cannot control the transaction"),
        {ok, []} = kylix_db:query(DB, left_behind()),
        ok = file:delete(V12)
    end, ["COMMIT", "END", "ROLLBACK", "COMMIT; BEGIN", "ROLLBACK; BEGIN"]),
    {ok, Hist} = kylix_db_migration:history(DB),

    %% Applied, and then renamed: it does not run again
    ok = file:rename(filename:join(MigDir, ~s"V10__more.sql"), filename:join(MigDir, ~s"V10__other.sql")),
    {error, {migration_renamed, "V10__more.sql", "V10__other.sql"}} = kylix_db_migration:apply(DB, MigDir),
    ok = file:delete(filename:join(MigDir, ~s"V10__other.sql")),
    {ok, #{missing := ["V10__more.sql"], pending := []}} = kylix_db_migration:status(DB, MigDir),
    ok = file:write_file(filename:join(MigDir, ~s"V10__more.sql"), V10),

    %% A wrong folder is not a database without migrations
    {error, {migration_location_not_found, _}} = kylix_db_migration:apply(DB, MigDir ++ ~s"_wrong"),
    {error, {migration_location_not_found, _}} = kylix_db_migration:apply(DB, "db/none", #{app => stdlib}),

    %% Asking for the status does not write
    {ok, Fresh} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    {ok, #{applied := [], current_version := none}} = kylix_db_migration:status(Fresh, MigDir),
    {ok, #{schema_version := 0, migrations := []}} = kylix_db:diagnose(Fresh),
    ok = kylix_db:close_conn(Fresh),

    %% Checksum mismatch rejected without altering history
    ok = file:write_file(filename:join(MigDir, ~s"V2__seed.sql"), V2 ++ "-- tampered\n"),
    {error, {migration_checksum_mismatch, "V2__seed.sql", _, _}} = kylix_db_migration:apply(DB, MigDir),
    ok = file:write_file(filename:join(MigDir, ~s"V2__seed.sql"), V2),

    %% Duplicate version number rejected
    ok = file:write_file(filename:join(MigDir, ~s"V002__dup.sql"), "SELECT 1;\n"),
    {error, {duplicate_migration_version, 2, _, _}} = kylix_db_migration:discover(MigDir),
    ok = file:delete(filename:join(MigDir, ~s"V002__dup.sql")),

    %% Invalid filename rejected
    ok = file:write_file(filename:join(MigDir, ~s"bad_name.sql"), "SELECT 1;\n"),
    {error, {invalid_migration_filename, "bad_name.sql"}} = kylix_db_migration:discover(MigDir),
    ok.

%% 6. Concurrent startup race safety on shared SQLite file
-spec test_migrations_concurrent_startup() -> ok.
test_migrations_concurrent_startup() ->
    Dir = temp(~s"mig_conc"),
    DbFile = Dir ++ ~s"/shared.db",
    MigDir = Dir ++ ~s"/migrations",
    ok = filelib:ensure_path(MigDir),
    defer file:del_dir_r(Dir),

    ok = file:write_file(filename:join(MigDir, ~s"V001__init.sql"),
        "CREATE TABLE items (id INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL);\n"
        "INSERT INTO items (name) VALUES ('only_once');\n"),

    Url = unicode:characters_to_binary(~s"sqlite://" ++ DbFile),
    Parent = self(),
    Pids = [spawn(fun() ->
        Res = case kylix_db:connect(#datasource{url = Url, sqlite = #{busy_timeout => 10000}}) of
            {ok, C} ->
                Applied = kylix_db_migration:apply(C, MigDir),
                _ = kylix_db:close_conn(C),
                Applied;
            {error, _} = NotOpen -> NotOpen
        end,
        Parent ! {mig_done, self(), Res}
    end) || _ <- lists:seq(1, 8)],
    Results = [receive {mig_done, P, R} -> R after 30000 -> timeout end || P <- Pids],
    [] = [R || R <- Results, not is_tuple(R) orelse element(1, R) =/= ok],
    %% Only one of them did it
    [["V001__init.sql"]] = [Rep.applied || {ok, Rep} <- Results, Rep.applied =/= []],

    {ok, CheckConn} = kylix_db:connect(#datasource{url = Url}),
    defer kylix_db:close_conn(CheckConn),
    {ok, [#{cnt := 1}]} = kylix_db:query(CheckConn, count_items()),
    ok.

%% 7. Standalone `kylix build` executable with bundled SQLite helper & bundled migrations running from an empty directory
-spec test_sqlite_standalone_executable() -> ok.
test_sqlite_standalone_executable() ->
    Dir = temp(~s"sqlite_app"),
    EmptyDir = temp(~s"sqlite_empty"),
    ok = filelib:ensure_path(filename:join([Dir, ~s"src", ~s"main", ~s"kylix"])),
    ok = filelib:ensure_path(filename:join([Dir, ~s"src", ~s"main", ~s"resources", ~s"db", ~s"migration"])),
    ok = filelib:ensure_path(EmptyDir),
    defer file:del_dir_r(Dir),
    defer file:del_dir_r(EmptyDir),

    AppSrc = "{application, sqlitedemo, [{description, \"sqlite demo\"}, {vsn, \"0.1.0\"}, {registered, []}, {applications, [kernel, stdlib, kylix]}, {modules, []}]}.\n",
    ok = file:write_file(filename:join([Dir, ~s"src", ~s"main", ~s"kylix", ~s"sqlitedemo.app.src"]), AppSrc),

    MigSql = "CREATE TABLE t (k TEXT NOT NULL);\n",
    ok = file:write_file(filename:join([Dir, ~s"src", ~s"main", ~s"resources", ~s"db", ~s"migration", ~s"V001__init.sql"]), MigSql),

    %% With the same path in the folder where it runs: the program uses what it brings
    ok = filelib:ensure_path(filename:join([EmptyDir, ~s"db", ~s"migration"])),
    ok = file:write_file(filename:join([EmptyDir, ~s"db", ~s"migration", ~s"V001__intruder.sql"]), "CREATE TABLE intruder (x);\n"),

    MainKs = "-module(sqlitedemo).\n"
             "-export([main/1]).\n"
             "-include_lib(\"kylix/include/kylix_db.hrl\").\n"
             "-sql insert_k :: { INSERT INTO t (k) VALUES (:k) }.\n"
             "-spec main([charlist()]) -> ok.\n"
             "main(_) ->\n"
             "    {ok, DB} = kylix_db:connect(#datasource{url = \"sqlite::memory:\"}),\n"
             "    {ok, #{applied := [\"V001__init.sql\"]}} = kylix_db_migration:apply(DB, \"db/migration\"),\n"
             "    {ok, _} = kylix_db:exec(DB, insert_k(), #{k => \"knote-ok\"}),\n"
             "    [Val] = [from R in kylix_db:table(DB, \"t\") select R.k],\n"
             "    ok = kylix_db:close_conn(DB),\n"
             "    io:format(\"~ts~n\", [Val]).\n",
    ok = file:write_file(filename:join([Dir, ~s"src", ~s"main", ~s"kylix", ~s"sqlitedemo.ks"]), MainKs),

    KylixBin = filename:join([code:root_dir(), ~s"bin", ~s"kylix"]),
    {0, _BuildOut} = run_cmd(KylixBin, [~s"build"], Dir),
    Exe = filename:join([Dir, ~s"build", ~s"sqlitedemo"]),
    true = filelib:is_regular(Exe),

    %% Run standalone binary from empty dir — zero external sqlite or manual helper!
    {0, Out} = run_cmd(Exe, [], EmptyDir),
    "knote-ok" = string:trim(Out),
    ok.

-spec run_cmd(charlist(), [charlist()], charlist()) -> {integer(), binary()}.
run_cmd(Exe, Args, Cwd) ->
    Port = open_port({spawn_executable, Exe}, [
        {args, Args},
        {cd, Cwd},
        binary,
        exit_status,
        stderr_to_stdout
    ]),
    collect_port(Port, []).

-spec collect_port(port(), [binary()]) -> {integer(), binary()}.
collect_port(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect_port(Port, [Data | Acc]);
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(lists:reverse(Acc))}
    after 60000 ->
        try port_close(Port) catch _:_ -> ok end,
        {124, <<"timeout">>}
    end.
