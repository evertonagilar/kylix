%% Where the local accounts and their sessions are: a SQLite database of their own, apart from the one of the application (#203).
%%
%% One process has the connection, and runs one piece of work at a time: a transaction is of the whole connection, and nobody may
%% read or write in the middle of it. If the database goes away, the work fails and the next one opens it again. What was in
%% memory is lost then, so that one is not opened again.
%%
%% Here there are only rows. Who may do what is with kylix_local_auth.
-module(kylix_local_store).
-behaviour(gen_server).
-export([start_link/1, stop/1, read/2, change/2]).
-export([find/2, find_id/2, count/1, all/1, insert/2, set_password/4, replace_password/4, set_enabled/4, grants/2, set_grants/5, admins/1]).
-export([add_session/2, session/3, touch/3, drop_session/2, drop_sessions/2, purge/3, note/2, notes/3, backup/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export_type([store/0, place/0, account/0, grant/0, session/0, note/0]).

-include("kylix_db.hrl").
-include_lib("kernel/include/file.hrl").

-type store() :: pid().
-type place() :: memory | {file, binary()}.
-type conn() :: kylix_db:conn().
-type account() :: #{id := binary(), username := binary(), display_name := binary(), kind := binary(), enabled := boolean(), password_hash := binary()}.
-type grant() :: group | role | permission.
%% Times are in seconds.
-type session() :: #{token_hash := binary(), account_id := binary(), created_at := integer(), expires_at := integer()}.
-type note() :: #{at := integer(), actor := binary(), action := binary(), target := binary(), detail := binary()}.
-type state() :: #{place := place(), conn := conn() | none}.

-define(CALL_MS, 30000).
%% The oldest notes go away after these.
-define(MAX_NOTES, 100000).

-sql count_accounts :: #{ SELECT COUNT(*) AS total FROM accounts }.
-sql all_accounts :: #{ SELECT id, username, display_name, kind, enabled, password_hash FROM accounts ORDER BY username_key }.
-sql account_by_name :: #{ SELECT id, username, display_name, kind, enabled, password_hash FROM accounts WHERE username_key = :key }.
-sql account_by_id :: #{ SELECT id, username, display_name, kind, enabled, password_hash FROM accounts WHERE id = :id }.
-sql insert_account :: {
    INSERT INTO accounts (id, username, username_key, display_name, kind, enabled, password_hash, created_at, updated_at)
    VALUES (:id, :username, :key, :display_name, :kind, 1, :password_hash, :now, :now)
}.
-sql update_password :: { UPDATE accounts SET password_hash = :password_hash, revision = revision + 1, updated_at = :now WHERE id = :id }.
-sql upgrade_password :: { UPDATE accounts SET password_hash = :password_hash WHERE id = :id AND password_hash = :old }.
-sql update_enabled :: { UPDATE accounts SET enabled = :enabled, revision = revision + 1, updated_at = :now WHERE id = :id }.
-sql touch_account :: { UPDATE accounts SET revision = revision + 1, updated_at = :now WHERE id = :id }.
-sql grants_of :: #{ SELECT type, name FROM grants WHERE account_id = :id ORDER BY type, name }.
-sql delete_grants :: { DELETE FROM grants WHERE account_id = :id AND type = :type }.
-sql insert_grant :: { INSERT OR IGNORE INTO grants (account_id, type, name) VALUES (:id, :type, :name) }.
-sql enabled_admins :: #{
    SELECT DISTINCT a.id FROM accounts a JOIN grants g ON g.account_id = a.id
    WHERE a.enabled = 1 AND ((g.type = 'role' AND g.name = 'admin') OR (g.type = 'permission' AND g.name = 'identity:admin'))
}.
-sql insert_session :: {
    INSERT INTO sessions (token_hash, account_id, created_at, seen_at, expires_at) VALUES (:token_hash, :account_id, :created_at, :created_at, :expires_at)
}.
-sql session_account :: #{
    SELECT a.id, a.username, a.display_name, a.kind, a.enabled, a.password_hash, s.created_at, s.seen_at, s.expires_at
    FROM sessions s JOIN accounts a ON a.id = s.account_id WHERE s.token_hash = :token_hash
}.
-sql see_session :: { UPDATE sessions SET seen_at = :now WHERE token_hash = :token_hash }.
-sql delete_session :: { DELETE FROM sessions WHERE token_hash = :token_hash }.
-sql delete_sessions :: { DELETE FROM sessions WHERE account_id = :id }.
-sql delete_ended :: { DELETE FROM sessions WHERE expires_at <= :now OR seen_at <= :idle_since }.
-sql delete_excess :: {
    DELETE FROM sessions WHERE account_id = :id AND token_hash NOT IN
        (SELECT token_hash FROM sessions WHERE account_id = :id ORDER BY created_at DESC, rowid DESC LIMIT :keep)
}.
-sql insert_note :: { INSERT INTO notes (at, actor, action, target, detail) VALUES (:at, :actor, :action, :target, :detail) }.
-sql delete_notes :: { DELETE FROM notes WHERE id <= (SELECT MAX(id) FROM notes) - :keep }.
-sql last_notes :: #{ SELECT at, actor, action, target, detail FROM notes ORDER BY id DESC LIMIT :limit OFFSET :offset }.

%% What is here is never changed: a new version is a new script.
-spec scripts() -> [{binary(), binary()}].
scripts() -> [{"V1__local_accounts.sql", """
    CREATE TABLE accounts (
        id TEXT PRIMARY KEY,
        username TEXT NOT NULL,
        username_key TEXT NOT NULL UNIQUE,
        display_name TEXT NOT NULL,
        kind TEXT NOT NULL,
        enabled INTEGER NOT NULL CHECK (enabled IN (0, 1)),
        password_hash TEXT NOT NULL,
        revision INTEGER NOT NULL DEFAULT 1,
        created_at INTEGER NOT NULL,
        updated_at INTEGER NOT NULL
    );
    CREATE TABLE grants (
        account_id TEXT NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
        type TEXT NOT NULL CHECK (type IN ('group', 'role', 'permission')),
        name TEXT NOT NULL,
        PRIMARY KEY (account_id, type, name)
    );
    CREATE TABLE sessions (
        token_hash TEXT PRIMARY KEY,
        account_id TEXT NOT NULL REFERENCES accounts (id) ON DELETE CASCADE,
        created_at INTEGER NOT NULL,
        seen_at INTEGER NOT NULL,
        expires_at INTEGER NOT NULL
    );
    CREATE INDEX sessions_account ON sessions (account_id);
    CREATE TABLE notes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        at INTEGER NOT NULL,
        actor TEXT NOT NULL,
        action TEXT NOT NULL,
        target TEXT NOT NULL,
        detail TEXT NOT NULL
    );
    """}].

%% ------------------------------------------------------------------
%% The process
%% ------------------------------------------------------------------

-spec start_link(place()) -> {ok, store()} | {error, atom()}.
start_link(Place) ->
    %% A place that cannot be opened is an answer, and not the end of who asked.
    case gen_server:start_link(?MODULE, Place, []) of
        {ok, Pid} ->
            case gen_server:call(Pid, open, ?CALL_MS) of
                ok -> {ok, Pid};
                {error, Why} ->
                    gen_server:stop(Pid),
                    {error, Why}
            end;
        {error, _} -> {error, unavailable}
    end.

-spec stop(store()) -> ok.
stop(Store) -> gen_server:stop(Store).

%% Work that only reads. An error of the database is unavailable: the reason goes to the log, without the values.
-spec read(store(), fun((conn()) -> R)) -> {ok, R} | {error, unavailable}.
read(Store, Work) -> asked(Store, {read, Work}).

%% Work in a transaction: {error, Why} undoes it, and is the answer.
-spec change(store(), fun((conn()) -> R | {error, Why})) -> {ok, R} | {error, Why | unavailable} when Why :: atom().
change(Store, Work) -> asked(Store, {change, Work}).

-spec asked(store(), {read | change, fun((conn()) -> R)}) -> {ok, R} | {error, atom()}.
asked(Store, Request) ->
    try gen_server:call(Store, Request, ?CALL_MS)
    catch exit:_ -> {error, unavailable}
    end.

-spec init(place()) -> {ok, state()}.
init(Place) ->
    %% So that the connection is closed with this process.
    process_flag(trap_exit, true),
    {ok, #{place => Place, conn => none}}.

-spec handle_call(open | {read | change, fun((conn()) -> R)}, gen_server:from(), state()) -> {reply, ok | {ok, R} | {error, atom()}, state()}.
handle_call(open, _, #{conn := none, place := Place} = S) ->
    case opened(Place) of
        {ok, Conn} -> {reply, ok, S#{conn := Conn}};
        {error, Why} -> {reply, {error, Why}, S}
    end;
handle_call(Request, From, #{conn := none, place := {file, _}} = S) ->
    case handle_call(open, From, S) of
        {reply, ok, S1} -> handle_call(Request, From, S1);
        {reply, {error, _}, _} -> {reply, {error, unavailable}, S}
    end;
handle_call(_, _, #{conn := none} = S) -> {reply, {error, unavailable}, S};
handle_call({Kind, Work}, _, #{conn := Conn} = S) ->
    case Kind === read ? got(Conn, Work) : kylix_db:transaction(Conn, Work) of
        {ok, Result} -> {reply, {ok, Result}, S};
        {error, {tx_rolled_back, error, {database, Why}}} -> {reply, {error, unavailable}, failed(Why, S)};
        {error, {tx_rolled_back, error, Why}} when is_atom(Why) -> {reply, {error, Why}, S};
        {error, Why} -> {reply, {error, unavailable}, failed(Why, S)}
    end.

-spec handle_cast(Msg, state()) -> {noreply, state()} when Msg :: atom().
handle_cast(_, S) -> {noreply, S}.

-spec handle_info(Msg, state()) -> {noreply, state()} | {stop, Why, state()} when Msg :: tuple(), Why :: atom() | tuple().
handle_info({'EXIT', _, Why}, S) -> {stop, Why, S};
handle_info(_, S) -> {noreply, S}.

-spec terminate(Why, state()) -> ok when Why :: atom() | tuple().
terminate(_, #{conn := none}) -> ok;
terminate(_, #{conn := Conn}) ->
    _ = kylix_db:close_conn(Conn),
    ok.

-spec got(conn(), fun((conn()) -> R)) -> {ok, R} | {error, kylix_db:db_error()}.
got(Conn, Work) ->
    try {ok, Work(Conn)}
    catch error:{database, Why} -> {error, Why}
    end.

-spec failed(kylix_db:db_error(), state()) -> state().
failed(Why, #{conn := Conn, place := Place} = S) ->
    logger:error("kylix_local_store: ~0tp", [Why]),
    case kylix_db:ping(Conn) of
        ok -> S;
        _ ->
            _ = kylix_db:close_conn(Conn),
            Place === memory andalso logger:error("kylix_local_store: the accounts in memory are lost"),
            S#{conn := none}
    end.

%% ------------------------------------------------------------------
%% The file
%% ------------------------------------------------------------------

-spec opened(place()) -> {ok, conn()} | {error, atom()}.
opened(memory) -> connected("sqlite::memory:", #{foreign_keys => true});
opened({file, Path}) ->
    case private(Path) of
        ok -> connected(~f"sqlite://{{Path}}", #{foreign_keys => true, journal_mode => wal, busy_timeout => 5000});
        {error, _} = Err -> Err
    end.

-spec connected(kylix_db:db_url(), kylix_db:sqlite_options()) -> {ok, conn()} | {error, unavailable | invalid_storage}.
connected(Url, Options) ->
    case kylix_db:connect(#datasource{url = Url, sqlite = Options}) of
        {error, Why} ->
            logger:error("kylix_local_store: ~0tp", [Why]),
            {error, unavailable};
        {ok, Conn} ->
            case kylix_db_migration:apply(Conn, "kylix_local_store", #{scripts => scripts()}) of
                {ok, _} -> {ok, Conn};
                %% Of another program, or of a newer version of this one.
                {error, Why} ->
                    logger:error("kylix_local_store: ~0tp", [Why]),
                    _ = kylix_db:close_conn(Conn),
                    {error, invalid_storage}
            end
    end.

%% The file has the hashes of the passwords: it is made only for its owner, before SQLite sees it, and the files that SQLite puts
%% beside it take its mode. One that everybody may read is refused, and not changed. The group may, as in a volume of Kubernetes.
-spec private(binary()) -> ok | {error, insecure_file | unavailable}.
private(Path) ->
    case file:read_file_info(Path) of
        {ok, #file_info{mode = Mode}} when Mode band 8#007 =/= 0 -> {error, insecure_file};
        {ok, _} -> ok;
        {error, enoent} ->
            Folder = filename:dirname(Path),
            maybe
                ok ?= filelib:is_dir(Folder) ? ok : made(Folder),
                {ok, File} ?= file:open(Path, [write, exclusive, raw]),
                Changed = file:change_mode(Path, 8#600),
                _ = file:close(File),
                ok ?= Changed
            else
                _ -> {error, unavailable}
            end;
        {error, _} -> {error, unavailable}
    end.

-spec made(file:filename_all()) -> ok | {error, atom()}.
made(Folder) ->
    case filelib:ensure_path(Folder) of
        ok -> file:change_mode(Folder, 8#700);
        {error, Why} -> {error, Why}
    end.

%% ------------------------------------------------------------------
%% The rows. To be used in read/2 and change/2.
%% ------------------------------------------------------------------

-spec rows({ok, [R]} | {error, kylix_db:db_error()}) -> [R].
rows({ok, Rows}) -> Rows;
rows({error, Why}) -> error({database, Why}).

-spec done({ok, kylix_db:exec_result()} | {error, kylix_db:db_error()}) -> non_neg_integer().
done({ok, #{rows_affected := N}}) -> N;
done({error, Why}) -> error({database, Why}).

%% Two names that a person takes for the same one are the same account.
-spec key(binary()) -> binary().
key(Username) -> unicode:characters_to_nfkc_binary(string:casefold(unicode:characters_to_nfkc_binary(Username))).

-spec count(conn()) -> non_neg_integer().
count(Conn) ->
    [Row] = rows(kylix_db:query(Conn, count_accounts())),
    Row.total.

-spec all(conn()) -> [account()].
all(Conn) -> [account(R) || R <- rows(kylix_db:query(Conn, all_accounts()))].

-spec find(conn(), Username :: binary()) -> {ok, account()} | error.
find(Conn, Username) -> one(rows(kylix_db:query(Conn, account_by_name(), #{key => key(Username)}))).

-spec find_id(conn(), Id :: binary()) -> {ok, account()} | error.
find_id(Conn, Id) -> one(rows(kylix_db:query(Conn, account_by_id(), #{id => Id}))).

-spec one([map()]) -> {ok, account()} | error.
one([Row]) -> {ok, account(Row)};
one([]) -> error.

-spec account(map()) -> account().
account(#{id := Id, username := Username, display_name := Name, kind := Kind, enabled := Enabled, password_hash := Hash}) ->
    #{id => Id, username => Username, display_name => Name, kind => Kind, enabled => Enabled === 1, password_hash => Hash}.

-spec insert(conn(), account()) -> ok.
insert(Conn, #{id := Id, username := Username, display_name := Name, kind := Kind, password_hash := Hash}) ->
    done(kylix_db:exec(Conn, insert_account(), #{id => Id, username => Username, key => key(Username), display_name => Name, kind => Kind,
        password_hash => Hash, now => erlang:system_time(second)})),
    ok.

-spec set_password(conn(), Id :: binary(), Hash :: binary(), Now :: integer()) -> ok.
set_password(Conn, Id, Hash, Now) ->
    done(kylix_db:exec(Conn, update_password(), #{id => Id, password_hash => Hash, now => Now})),
    ok.

%% The same password with a newer hash: not if it was changed in the meantime.
-spec replace_password(conn(), Id :: binary(), Old :: binary(), New :: binary()) -> ok.
replace_password(Conn, Id, Old, New) ->
    done(kylix_db:exec(Conn, upgrade_password(), #{id => Id, old => Old, password_hash => New})),
    ok.

-spec set_enabled(conn(), Id :: binary(), boolean(), Now :: integer()) -> ok.
set_enabled(Conn, Id, Enabled, Now) ->
    done(kylix_db:exec(Conn, update_enabled(), #{id => Id, enabled => Enabled ? 1 : 0, now => Now})),
    ok.

-spec grants(conn(), Id :: binary()) -> #{group := [binary()], role := [binary()], permission := [binary()]}.
grants(Conn, Id) ->
    Rows = rows(kylix_db:query(Conn, grants_of(), #{id => Id})),
    Of = fun(Type) -> [R.name || R <- Rows, R.type === Type] end,
    #{group => Of("group"), role => Of("role"), permission => Of("permission")}.

-spec set_grants(conn(), Id :: binary(), grant(), [binary()], Now :: integer()) -> ok.
set_grants(Conn, Id, Type0, Names, Now) ->
    Type = atom_to_binary(Type0),
    done(kylix_db:exec(Conn, delete_grants(), #{id => Id, type => Type})),
    [done(kylix_db:exec(Conn, insert_grant(), #{id => Id, type => Type, name => N})) || N <- Names],
    done(kylix_db:exec(Conn, touch_account(), #{id => Id, now => Now})),
    ok.

%% The enabled accounts that manage the others.
-spec admins(conn()) -> [binary()].
admins(Conn) -> [R.id || R <- rows(kylix_db:query(Conn, enabled_admins()))].

-spec add_session(conn(), session()) -> ok.
add_session(Conn, Session) ->
    done(kylix_db:exec(Conn, insert_session(), Session)),
    ok.

%% The account of a session that did not end.
-spec session(conn(), TokenHash :: binary(), #{now := integer(), idle_since := integer()}) ->
    {ok, account(), #{created_at := integer(), seen_at := integer(), expires_at := integer()}} | {error, expired | not_found}.
session(Conn, TokenHash, #{now := Now, idle_since := IdleSince}) ->
    case rows(kylix_db:query(Conn, session_account(), #{token_hash => TokenHash})) of
        [#{created_at := Created, seen_at := Seen, expires_at := Expires} = Row] when Expires > Now, Seen > IdleSince ->
            {ok, account(Row), #{created_at => Created, seen_at => Seen, expires_at => Expires}};
        [_] -> {error, expired};
        [] -> {error, not_found}
    end.

-spec touch(conn(), TokenHash :: binary(), Now :: integer()) -> ok.
touch(Conn, TokenHash, Now) ->
    done(kylix_db:exec(Conn, see_session(), #{token_hash => TokenHash, now => Now})),
    ok.

-spec drop_session(conn(), TokenHash :: binary()) -> ok.
drop_session(Conn, TokenHash) ->
    done(kylix_db:exec(Conn, delete_session(), #{token_hash => TokenHash})),
    ok.

-spec drop_sessions(conn(), Id :: binary()) -> ok.
drop_sessions(Conn, Id) ->
    done(kylix_db:exec(Conn, delete_sessions(), #{id => Id})),
    ok.

%% The ones that ended, of everybody, and the oldest of this account when it has more than Keep.
-spec purge(conn(), #{now := integer(), idle_since := integer()}, {Id :: binary(), Keep :: non_neg_integer()}) -> ok.
purge(Conn, Times, {Id, Keep}) ->
    done(kylix_db:exec(Conn, delete_ended(), Times)),
    done(kylix_db:exec(Conn, delete_excess(), #{id => Id, keep => Keep})),
    ok.

-spec note(conn(), note()) -> ok.
note(Conn, Note) ->
    done(kylix_db:exec(Conn, insert_note(), Note)),
    done(kylix_db:exec(Conn, delete_notes(), #{keep => ?MAX_NOTES})),
    ok.

%% The newest first.
-spec notes(conn(), Limit :: pos_integer(), Offset :: non_neg_integer()) -> [note()].
notes(Conn, Limit, Offset) -> rows(kylix_db:query(Conn, last_notes(), #{limit => Limit, offset => Offset})).

%% A copy with everything, only for its owner: it is made in a folder that nobody else opens, and then takes its place.
-spec backup(conn(), Path :: binary()) -> ok | {error, already_exists | unavailable}.
backup(Conn, Path) ->
    Folder = <<Path/binary, ".making">>,
    case {file:read_link_info(Path), file:make_dir(Folder)} of
        {{error, enoent}, ok} ->
            defer file:del_dir_r(Folder),
            copied(Conn, Folder, Path);
        {_, Made} ->
            _ = Made === ok andalso file:del_dir(Folder),
            {error, already_exists}
    end.

-spec copied(conn(), Folder :: binary(), Path :: binary()) -> ok | {error, unavailable}.
copied(Conn, Folder, Path) ->
    Made = <<Folder/binary, "/copy.db">>,
    maybe
        ok ?= file:change_mode(Folder, 8#700),
        {ok, _} ?= kylix_db:backup(Conn, Made),
        ok ?= file:change_mode(Made, 8#600),
        ok ?= file:rename(Made, Path)
    else
        {error, Why} ->
            logger:error("kylix_local_store: backup: ~0tp", [Why]),
            {error, unavailable}
    end.
