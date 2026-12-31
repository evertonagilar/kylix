%% Standard-library versioned SQL migration manager (Flyway-inspired, #239).
%%
%% Discovers versioned `.sql` resources (`V<num>__<description>.sql`) in the first of these that exists:
%%   1. Location itself, when it is an absolute path
%%   2. `priv/<Location>` of the applications: of the one in the option `app`, or of the only one that
%%      has it. `kylix build` puts there what is in `src/main/resources`
%%   3. `src/main/resources/<Location>` of the current folder: a project that was not built
%%   4. Location in the current folder
%% The current folder comes last: what is in it does not take the place of what the program brings.
%%
%% Guarantees:
%%   - Deterministic numeric version ordering (`V2` < `V10`)
%%   - Duplicate version & invalid filename rejection
%%   - A folder that does not exist is an error, and not a database without migrations
%%   - A migration that was applied and changed its name is an error, and does not run again
%%   - Out-of-order migration protection (`out_of_order => false` by default)
%%   - SHA-256 byte checksum verification against `schema_migrations`
%%   - Per-migration transactional atomicity on SQLite (`BEGIN IMMEDIATE`),
%%     including in-transaction re-check to prevent concurrent startup races
%%   - Native driver script execution (`exec_script`, no naive `;` splitting). A script that has its own
%%     COMMIT or ROLLBACK is refused, and undone
-module(kylix_db_migration).

-compile({no_auto_import, [apply/2, apply/3]}).

-export([
    apply/2, apply/3,
    status/2, status/3,
    history/1,
    discover/1, discover/2
]).

-export_type([
    migration_file/0,
    applied_migration/0,
    migration_opts/0,
    migration_report/0,
    migration_status/0,
    migration_error/0
]).

-type migration_file() :: #{
    version := binary(),
    version_num := pos_integer(),
    description := binary(),
    path := binary(),
    sql := binary(),
    checksum := binary()
}.

-type applied_migration() :: #{
    version := binary(),
    checksum := binary(),
    applied_at := binary()
}.

%% scripts: the name and the text of each one, in the place of a folder. For a library, that has no resources of its own in the
%% programs that use it; Location is then only a name.
-type migration_opts() :: #{
    app => atom(),
    scripts => [{binary(), binary()}],
    out_of_order => boolean()
}.

-type migration_report() :: #{
    location := binary(),
    applied := [binary()],
    skipped := [binary()],
    total := non_neg_integer(),
    current_version := binary() | none
}.

%% missing: applied to the database, but not among the files. A newer version of the program was here.
-type migration_status() :: #{
    location := binary(),
    applied := [applied_migration()],
    pending := [binary()],
    missing := [binary()],
    current_version := binary() | none
}.

-type migration_error() ::
    {migration_checksum_mismatch, binary(), binary(), binary()}
    | {migration_renamed, binary(), binary()}
    | {migration_location_not_found, binary()}
    | {ambiguous_migration_location, binary(), [binary()]}
    | {duplicate_migration_version, pos_integer(), binary(), binary()}
    | {invalid_migration_filename, binary()}
    | {out_of_order_migration, binary(), pos_integer(), pos_integer()}
    | {migration_failed, binary(), atom(), kylix_db:db_error()}
    | {unsupported_driver_feature, kylix_db:dialect(), atom()}
    | {migration_read_failed, binary(), atom()}
    | kylix_db:db_error().

%% --- Declarative -sql statements for schema_migrations history ---

-sql create_history_table :: {
    CREATE TABLE IF NOT EXISTS schema_migrations (
        version TEXT PRIMARY KEY,
        checksum TEXT NOT NULL,
        applied_at TEXT NOT NULL
    )
}.

-sql find_history_table :: #{
    SELECT name
    FROM sqlite_master
    WHERE type = 'table' AND name = 'schema_migrations'
}.

-sql select_history :: #{
    SELECT version, checksum, applied_at
    FROM schema_migrations
    ORDER BY version ASC
}.

-sql select_checksum :: #{
    SELECT checksum
    FROM schema_migrations
    WHERE version = :version
}.

-sql insert_history :: {
    INSERT INTO schema_migrations (version, checksum, applied_at)
    VALUES (:version, :checksum, :applied_at)
}.

%% --- Public API ---

-spec apply(kylix_db:conn(), binary() | charlist()) -> {ok, migration_report()} | {error, migration_error()}.
apply(Conn, Location) ->
    apply(Conn, Location, #{}).

-spec apply(kylix_db:conn(), binary() | charlist(), migration_opts()) -> {ok, migration_report()} | {error, migration_error()}.
apply(#{dialect := sqlite} = Conn, Location0, Opts) when is_map(Opts) ->
    Location = to_bin(Location0),
    case discover(Location, Opts) of
        {error, _} = Err -> Err;
        {ok, Files} ->
            case ensure_history_table(Conn) of
                {error, _} = Err -> Err;
                ok ->
                    case history(Conn) of
                        {error, _} = Err -> Err;
                        {ok, Applied} ->
                            %% All of them are compared before the first one runs.
                            case check_history(Files, Applied, maps:get(out_of_order, Opts, false)) of
                                {error, _} = Err -> Err;
                                {ok, Pending} -> apply_pending(Conn, Location, Files, Pending)
                            end
                    end
            end
    end;
apply(#{dialect := Dialect}, _Location, _Opts) ->
    {error, {unsupported_driver_feature, Dialect, migrations}}.

%% Only reads: the history table is made by apply.
-spec status(kylix_db:conn(), binary() | charlist()) -> {ok, migration_status()} | {error, migration_error()}.
status(Conn, Location) ->
    status(Conn, Location, #{}).

-spec status(kylix_db:conn(), binary() | charlist(), migration_opts()) -> {ok, migration_status()} | {error, migration_error()}.
status(#{dialect := sqlite} = Conn, Location0, Opts) when is_map(Opts) ->
    Location = to_bin(Location0),
    case discover(Location, Opts) of
        {error, _} = Err -> Err;
        {ok, Files} ->
            case history(Conn) of
                {error, _} = Err -> Err;
                {ok, Applied} ->
                    InDatabase = [A.version || A <- Applied],
                    InFiles = [F.version || F <- Files],
                    {ok, #{
                        location => Location,
                        applied => Applied,
                        pending => InFiles -- InDatabase,
                        missing => InDatabase -- InFiles,
                        current_version => current_version_of(Applied)
                    }}
            end
    end;
status(#{dialect := Dialect}, _Location, _Opts) ->
    {error, {unsupported_driver_feature, Dialect, migrations}}.

-spec history(kylix_db:conn()) -> {ok, [applied_migration()]} | {error, migration_error()}.
history(#{dialect := sqlite} = Conn) ->
    case kylix_db:query(Conn, find_history_table(), #{}) of
        {error, _} = Err -> Err;
        {ok, []} -> {ok, []};
        {ok, _} ->
            case kylix_db:query(Conn, select_history(), #{}) of
                {error, _} = Err -> Err;
                {ok, Rows} ->
                    {ok, sort_applied([#{
                        version => to_bin(R.version),
                        checksum => to_bin(R.checksum),
                        applied_at => to_bin(R.applied_at)
                    } || R <- Rows])}
            end
    end;
history(#{dialect := Dialect}) ->
    {error, {unsupported_driver_feature, Dialect, migrations}}.

-spec discover(binary() | charlist()) -> {ok, [migration_file()]} | {error, migration_error()}.
discover(Location) ->
    discover(Location, #{}).

-spec discover(binary() | charlist(), migration_opts()) -> {ok, [migration_file()]} | {error, migration_error()}.
discover(_Location, #{scripts := Scripts}) -> checked_scripts([{Name, Name, Sql} || {Name, Sql} <- Scripts], #{}, []);
discover(Location0, Opts) when is_map(Opts) ->
    Location = to_bin(Location0),
    case find_folder(unicode:characters_to_list(Location), Opts) of
        [Dir] -> parse_and_validate_files([filename:join(Dir, F) || F <- filelib:wildcard(~s"*.sql", Dir)]);
        [] -> {error, {migration_location_not_found, Location}};
        Many -> {error, {ambiguous_migration_location, Location, [to_bin(D) || D <- Many]}}
    end.

%% --- Internal execution ---

-spec ensure_history_table(kylix_db:conn()) -> ok | {error, migration_error()}.
ensure_history_table(Conn) ->
    case kylix_db:exec(Conn, create_history_table(), #{}) of
        {ok, _} -> ok;
        {error, Reason} -> {error, {migration_failed, <<"schema_migrations">>, init, Reason}}
    end.

%% The files that are not in the database, in order.
-spec check_history([migration_file()], [applied_migration()], boolean()) -> {ok, [migration_file()]} | {error, migration_error()}.
check_history(Files, Applied, OutOfOrder) ->
    ByNumber = maps:from_list([{N, A} || A <- Applied, {ok, N, _} <- [parse_migration_filename(A.version)]]),
    Last = lists:max([0 | maps:keys(ByNumber)]),
    Errors = [E || F <- Files, {error, _} = E <- [check_file(F, maps:find(F.version_num, ByNumber), Last, OutOfOrder)]],
    case Errors of
        [First | _] -> First;
        [] -> {ok, [F || F <- Files, not maps:is_key(F.version_num, ByNumber)]}
    end.

-spec check_file(migration_file(), {ok, applied_migration()} | error, non_neg_integer(), boolean()) -> ok | {error, migration_error()}.
check_file(#{version := V, checksum := C}, {ok, #{version := V, checksum := C}}, _Last, _OutOfOrder) -> ok;
check_file(#{version := V, checksum := New}, {ok, #{version := V, checksum := Old}}, _Last, _OutOfOrder) ->
    {error, {migration_checksum_mismatch, V, Old, New}};
check_file(#{version := New}, {ok, #{version := Old}}, _Last, _OutOfOrder) -> {error, {migration_renamed, Old, New}};
check_file(#{version := V, version_num := N}, error, Last, false) when N < Last -> {error, {out_of_order_migration, V, N, Last}};
check_file(_File, error, _Last, _OutOfOrder) -> ok.

-spec apply_pending(kylix_db:conn(), binary(), [migration_file()], [migration_file()]) -> {ok, migration_report()} | {error, migration_error()}.
apply_pending(Conn, Location, Files, Pending) ->
    case apply_each(Conn, Pending, []) of
        {error, _} = Err -> Err;
        {ok, Applied} ->
            case history(Conn) of
                {error, _} = Err -> Err;
                {ok, Now} ->
                    {ok, #{
                        location => Location,
                        applied => Applied,
                        skipped => [F.version || F <- Files] -- Applied,
                        total => length(Files),
                        current_version => current_version_of(Now)
                    }}
            end
    end.

-spec apply_each(kylix_db:conn(), [migration_file()], [binary()]) -> {ok, [binary()]} | {error, migration_error()}.
apply_each(_Conn, [], Done) -> {ok, lists:reverse(Done)};
apply_each(Conn, [#{version := Version, sql := Sql, checksum := Checksum} | Rest], Done) ->
    case apply_one_tx(Conn, Version, Sql, Checksum) of
        {ok, applied} -> apply_each(Conn, Rest, [Version | Done]);
        {ok, skipped} -> apply_each(Conn, Rest, Done);
        {error, _} = Err -> Err
    end.

-spec apply_one_tx(kylix_db:conn(), binary(), binary(), binary()) ->
    {ok, applied | skipped} | {error, migration_error()}.
apply_one_tx(Conn, Version, SqlBin, Checksum) ->
    TxRes = kylix_db:transaction(Conn, fun(Tx) ->
        %% Re-check inside BEGIN IMMEDIATE transaction to serialize concurrent startups.
        case kylix_db:query(Tx, select_checksum(), #{version => Version}) of
            {ok, [#{checksum := Existing0}]} ->
                Existing = to_bin(Existing0),
                case Existing =:= Checksum of
                    true -> skipped;
                    false -> {error, {migration_checksum_mismatch, Version, Existing, Checksum}}
                end;
            {ok, []} ->
                case exec_migration_script(Tx, SqlBin) of
                    {error, ScriptErr} ->
                        {error, {migration_failed, Version, execute, ScriptErr}};
                    {ok, _} ->
                        case kylix_db:exec(Tx, insert_history(), #{
                            version => Version,
                            checksum => Checksum,
                            applied_at => now_iso()
                        }) of
                            {ok, _} -> applied;
                            {error, HistErr} ->
                                {error, {migration_failed, Version, record_history, HistErr}}
                        end
                end;
            {error, CheckErr} ->
                {error, {migration_failed, Version, check_history, CheckErr}}
        end
    end),
    case TxRes of
        {ok, applied} -> {ok, applied};
        {ok, skipped} -> {ok, skipped};
        {error, {tx_rolled_back, error, {migration_checksum_mismatch, _, _, _} = CkErr}} ->
            {error, CkErr};
        {error, {tx_rolled_back, error, {migration_failed, _, _, _} = MigErr}} ->
            {error, MigErr};
        {error, Reason} ->
            {error, {migration_failed, Version, transaction, Reason}}
    end.

-spec exec_migration_script(kylix_db:conn(), binary()) -> {ok, map()} | {error, kylix_db:db_error()}.
exec_migration_script(#{adapter := Mod} = Conn, SqlBin) when is_atom(Mod) ->
    Mod:db_exec(Conn, exec_script, #{sql => SqlBin});
exec_migration_script(#{adapter := Fn} = Conn, SqlBin) when is_function(Fn, 3) ->
    Fn(Conn, exec_script, #{sql => SqlBin}).

%% --- Discovery, parsing & ordering ---

-spec find_folder(charlist(), migration_opts()) -> [charlist()].
find_folder(Location, Opts) ->
    case filename:pathtype(Location) of
        absolute -> folders([Location]);
        _ ->
            case folders([filename:join(D, Location) || D <- priv_folders(Opts)]) of
                [] -> lists:sublist(folders([filename:join(~s"src/main/resources", Location), Location]), 1);
                Found -> Found
            end
    end.

-spec folders([charlist()]) -> [charlist()].
folders(Dirs) -> [D || D <- Dirs, filelib:is_dir(D) orelse filelib:wildcard(~s"*.sql", D) =/= []].

-spec priv_folders(migration_opts()) -> [charlist()].
priv_folders(#{app := App}) ->
    case code:priv_dir(App) of
        {error, _} -> [];
        Dir -> [Dir]
    end;
priv_folders(_) ->
    %% In an executable, the applications are in the folder lib of the root.
    Loaded = [Dir || {App, _, _} <- application:loaded_applications(), Dir <- priv_folders(#{app => App})],
    lists:usort([filename:absname(D) || D <- Loaded ++ filelib:wildcard(filename:join([code:root_dir(), ~s"lib", ~s"*", ~s"priv"]))]).

-spec parse_and_validate_files([charlist()]) -> {ok, [migration_file()]} | {error, migration_error()}.
parse_and_validate_files(Paths) ->
    Read = [{unicode:characters_to_binary(filename:basename(P)), unicode:characters_to_binary(P), file:read_file(P)} || P <- Paths],
    case [{Name, Reason} || {Name, _, {error, Reason}} <- Read] of
        [{Name, Reason} | _] -> {error, {migration_read_failed, Name, Reason}};
        [] -> checked_scripts([{Name, Path, Sql} || {Name, Path, {ok, Sql}} <- Read], #{}, [])
    end.

-spec checked_scripts([{Name :: binary(), Path :: binary(), Sql :: binary()}], #{pos_integer() => binary()}, [migration_file()]) ->
    {ok, [migration_file()]} | {error, migration_error()}.
checked_scripts([], _Seen, Acc) ->
    {ok, lists:sort(fun(A, B) -> A.version_num =< B.version_num end, Acc)};
checked_scripts([{Name, Path, Sql} | Rest], Seen, Acc) ->
    case parse_migration_filename(Name) of
        {error, _} = Err -> Err;
        {ok, Number, _} when is_map_key(Number, Seen) ->
            {error, {duplicate_migration_version, Number, map_get(Number, Seen), Name}};
        {ok, Number, Desc} ->
            Entry = #{
                version => Name,
                version_num => Number,
                description => Desc,
                path => Path,
                sql => Sql,
                checksum => sha256_hex(Sql)
            },
            checked_scripts(Rest, Seen#{Number => Name}, [Entry | Acc])
    end.

-spec parse_migration_filename(binary()) -> {ok, pos_integer(), binary()} | {error, migration_error()}.
parse_migration_filename(BaseBin) ->
    case re:run(BaseBin, "^V([0-9]+)__([A-Za-z0-9_.-]+)\\.sql$", [{capture, all_but_first, binary}]) of
        {match, [NumBin, Desc]} ->
            VerNum = binary_to_integer(NumBin),
            case VerNum > 0 of
                true -> {ok, VerNum, Desc};
                false -> {error, {invalid_migration_filename, BaseBin}}
            end;
        nomatch ->
            {error, {invalid_migration_filename, BaseBin}}
    end.

-spec sort_applied([applied_migration()]) -> [applied_migration()].
sort_applied(Entries) ->
    lists:sort(fun(A, B) ->
        NA = case parse_migration_filename(A.version) of {ok, N1, _} -> N1; _ -> 0 end,
        NB = case parse_migration_filename(B.version) of {ok, N2, _} -> N2; _ -> 0 end,
        case NA =:= NB of
            true -> A.version =< B.version;
            false -> NA < NB
        end
    end, Entries).

-spec current_version_of([applied_migration()]) -> binary() | none.
current_version_of([]) -> none;
current_version_of(Applied) -> (lists:last(Applied)).version.

-spec sha256_hex(binary()) -> binary().
sha256_hex(Bin) ->
    (binary:encode_hex(crypto:hash(sha256, Bin))).lower().

-spec now_iso() -> binary().
now_iso() ->
    iolist_to_binary(calendar:system_time_to_rfc3339(os:system_time(second), [{offset, ~s"Z"}])).

-spec to_bin(binary() | charlist() | atom()) -> binary().
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
