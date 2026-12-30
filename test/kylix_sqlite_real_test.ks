%% Real SQLite integration tests via SQLx native helper (kylix-db-helper, #166).
%% Zero mocks: runs real SQLite in-memory (sqlite::memory:), persistent file with restart,
%% parameterized SQL injection resistance, real transactions/rollbacks, Kylix Query eager & lazy,
%% and a standalone `kylix build` executable running from an empty directory.
-module(kylix_sqlite_real_test).

-export([run/0]).

-spec run() -> ok.
run() ->
    Tests = [
        {"sqlite_memory_crud_query_and_tx", fun test_sqlite_memory/0},
        {"sqlite_persistent_file_restart", fun test_sqlite_persistent_file/0},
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

%% 1. Real sqlite::memory: CRUD, SQL injection parameter safety, Kylix Query eager & lazy, real tx commit/rollback
-spec test_sqlite_memory() -> ok.
test_sqlite_memory() ->
    {ok, DB} = kylix_db:connect("sqlite::memory:"),
    defer kylix_db:close_conn(DB),

    {ok, _} = kylix_db:exec_sql(DB,
        "CREATE TABLE notes (id INTEGER PRIMARY KEY AUTOINCREMENT, title TEXT NOT NULL, body TEXT, archived INTEGER NOT NULL DEFAULT 0)", []),

    %% Parameterized insert including SQL injection payload treated strictly as data
    EvilTitle = "'; DROP TABLE notes; --",
    {ok, #{rows_affected := 1}} = kylix_db:exec_sql(DB,
        "INSERT INTO notes (title, body, archived) VALUES (?, ?, ?)", ["Alpha", "First note", 0]),
    {ok, #{rows_affected := 1}} = kylix_db:exec_sql(DB,
        "INSERT INTO notes (title, body, archived) VALUES (?, ?, ?)", ["Beta", null, 1]),
    {ok, #{rows_affected := 1}} = kylix_db:exec_sql(DB,
        "INSERT INTO notes (title, body, archived) VALUES (?, ?, ?)", [EvilTitle, "Safe payload", 0]),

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
    {ok, [#{"body" := null}]} = kylix_db:query_sql(DB, "SELECT body FROM notes WHERE title = ?", ["Beta"]),

    %% Real transaction commit
    {ok, committed} = kylix_db:transaction(DB, fun(Tx) ->
        {ok, #{rows_affected := 1}} = kylix_db:exec_sql(Tx,
            "INSERT INTO notes (title, body, archived) VALUES (?, ?, ?)", ["Gamma", "In tx", 0]),
        committed
    end),
    {ok, [#{"cnt" := 4}]} = kylix_db:query_sql(DB, "SELECT COUNT(*) AS cnt FROM notes", []),

    %% Real transaction rollback on {error, _} return
    {error, {tx_rolled_back, error, abort_me}} = kylix_db:transaction(DB, fun(Tx) ->
        {ok, #{rows_affected := 1}} = kylix_db:exec_sql(Tx,
            "INSERT INTO notes (title, body, archived) VALUES (?, ?, ?)", ["ShouldRollback", "No", 0]),
        {error, abort_me}
    end),
    {ok, [#{"cnt" := 4}]} = kylix_db:query_sql(DB, "SELECT COUNT(*) AS cnt FROM notes", []),

    %% Real transaction rollback on exception
    {error, {tx_rolled_back, error, boom}} = kylix_db:transaction(DB, fun(Tx) ->
        {ok, #{rows_affected := 1}} = kylix_db:exec_sql(Tx,
            "INSERT INTO notes (title, body, archived) VALUES (?, ?, ?)", ["ShouldAlsoRollback", "No", 0]),
        error(boom)
    end),
    {ok, [#{"cnt" := 4}]} = kylix_db:query_sql(DB, "SELECT COUNT(*) AS cnt FROM notes", []),
    ok.

%% 2. Persistent SQLite file: write -> close -> reopen -> verify persistence
-spec test_sqlite_persistent_file() -> ok.
test_sqlite_persistent_file() ->
    DbFile = unicode:characters_to_list(~f"/tmp/kylix_sqlite_persist_{{erlang:unique_integer([positive])}}.db"),
    defer file:delete(DbFile),
    defer file:delete(DbFile ++ ~s"-wal"),
    defer file:delete(DbFile ++ ~s"-shm"),

    Url = unicode:characters_to_binary(~s"sqlite://" ++ DbFile),
    {ok, DB1} = kylix_db:connect(Url),
    {ok, _} = kylix_db:exec_sql(DB1, "CREATE TABLE contacts (id INTEGER PRIMARY KEY, name TEXT NOT NULL)", []),
    {ok, _} = kylix_db:exec_sql(DB1, "INSERT INTO contacts (name) VALUES (?)", ["Ada Lovelace"]),
    ok = kylix_db:close_conn(DB1),

    %% Reopen fresh connection and verify data persisted
    {ok, DB2} = kylix_db:connect(Url),
    defer kylix_db:close_conn(DB2),
    Names = [from C in kylix_db:table(DB2, "contacts") select C.name],
    ["Ada Lovelace"] = Names,
    ok.

%% 3. Standalone `kylix build` executable with bundled SQLite helper running from an empty directory
-spec test_sqlite_standalone_executable() -> ok.
test_sqlite_standalone_executable() ->
    Dir = unicode:characters_to_list(~f"/tmp/kylix_sqlite_app_{{erlang:unique_integer([positive])}}"),
    EmptyDir = unicode:characters_to_list(~f"/tmp/kylix_sqlite_empty_{{erlang:unique_integer([positive])}}"),
    ok = filelib:ensure_path(filename:join([Dir, ~s"src", ~s"main", ~s"kylix"])),
    ok = filelib:ensure_path(EmptyDir),
    defer file:del_dir_r(Dir),
    defer file:del_dir_r(EmptyDir),

    AppSrc = "{application, sqlitedemo, [{description, \"sqlite demo\"}, {vsn, \"0.1.0\"}, {registered, []}, {applications, [kernel, stdlib, kylix]}, {modules, []}]}.\n",
    ok = file:write_file(filename:join([Dir, ~s"src", ~s"main", ~s"kylix", ~s"sqlitedemo.app.src"]), AppSrc),

    MainKs = "-module(sqlitedemo).\n"
             "-export([main/1]).\n"
             "-spec main([charlist()]) -> ok.\n"
             "main(_) ->\n"
             "    {ok, DB} = kylix_db:connect(\"sqlite::memory:\"),\n"
             "    {ok, _} = kylix_db:exec_sql(DB, \"CREATE TABLE t (k TEXT)\", []),\n"
             "    {ok, _} = kylix_db:exec_sql(DB, \"INSERT INTO t (k) VALUES (?)\", [\"knote-ok\"]),\n"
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
