%% Where the local accounts are: a SQLite database of their own, apart from the one of the application (#203).
%%
%% The connection is with kylix_db_owner. Here there are only rows. Who may do what is with kylix_local_auth.
-module(kylix_local_store).
-export([start_link/1, stop/1, read/2, change/2]).
-export([find/2, find_id/2, count/1, all/1, insert/2, set_password/4, replace_password/4, set_enabled/4, set_name/4, set_username/4, grants/2, set_grants/5, admins/1]).
-export([drop_sessions/2, note/2, notes/3]).
-export_type([store/0, place/0, account/0, grant/0, note/0]).

-type store() :: kylix_db_owner:owner().
-type place() :: kylix_db_owner:place().
-type conn() :: kylix_db:conn().
%% sessions_from: a session is of this account only while it has the same number (kylix_local_auth).
-type account() :: #{id := binary(), username := binary(), display_name := binary(), kind := binary(), enabled := boolean(), password_hash := binary(),
    sessions_from := pos_integer()}.
-type grant() :: group | role | permission.
%% Times are in seconds.
-type note() :: #{at := integer(), actor := binary(), action := binary(), target := binary(), detail := binary()}.

%% The oldest notes go away after these.
-define(MAX_NOTES, 100000).

-sql count_accounts :: #{ SELECT COUNT(*) AS total FROM accounts }.
-sql change_username :: { UPDATE accounts SET username = :username, username_key = :key, updated_at = :now WHERE id = :id }.
-sql all_accounts :: #{ SELECT id, username, display_name, kind, enabled, password_hash, sessions_from FROM accounts ORDER BY username_key }.
-sql account_by_name :: #{ SELECT id, username, display_name, kind, enabled, password_hash, sessions_from FROM accounts WHERE username_key = :key }.
-sql account_by_id :: #{ SELECT id, username, display_name, kind, enabled, password_hash, sessions_from FROM accounts WHERE id = :id }.
-sql insert_account :: {
    INSERT INTO accounts (id, username, username_key, display_name, kind, enabled, password_hash, created_at, updated_at)
    VALUES (:id, :username, :key, :display_name, :kind, 1, :password_hash, :now, :now)
}.
-sql update_password :: { UPDATE accounts SET password_hash = :password_hash, revision = revision + 1, updated_at = :now WHERE id = :id }.
-sql upgrade_password :: { UPDATE accounts SET password_hash = :password_hash WHERE id = :id AND password_hash = :old }.
-sql update_enabled :: { UPDATE accounts SET enabled = :enabled, revision = revision + 1, updated_at = :now WHERE id = :id }.
-sql update_name :: { UPDATE accounts SET display_name = :display_name, revision = revision + 1, updated_at = :now WHERE id = :id }.
-sql touch_account :: { UPDATE accounts SET revision = revision + 1, updated_at = :now WHERE id = :id }.
-sql grants_of :: #{ SELECT type, name FROM grants WHERE account_id = :id ORDER BY type, name }.
-sql delete_grants :: { DELETE FROM grants WHERE account_id = :id AND type = :type }.
-sql insert_grant :: { INSERT OR IGNORE INTO grants (account_id, type, name) VALUES (:id, :type, :name) }.
-sql enabled_admins :: #{
    SELECT DISTINCT a.id FROM accounts a JOIN grants g ON g.account_id = a.id
    WHERE a.enabled = 1 AND ((g.type = 'role' AND g.name = 'admin') OR (g.type = 'permission' AND g.name = 'identity:admin'))
}.
-sql end_sessions :: { UPDATE accounts SET sessions_from = sessions_from + 1 WHERE id = :id }.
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
    """},
    %% The sessions are with kylix_session (#255). The ones of before end.
    {"V2__sessions_apart.sql", """
    ALTER TABLE accounts ADD COLUMN sessions_from INTEGER NOT NULL DEFAULT 1;
    DROP TABLE sessions;
    """}].

-spec start_link(place()) -> {ok, store()} | {error, atom()}.
start_link(Place) -> kylix_db_owner:start_link(Place, Conn -> kylix_db_migration:apply(Conn, "kylix_local_store", #{scripts => scripts()})).

-spec stop(store()) -> ok.
stop(Store) -> kylix_db_owner:stop(Store).

-spec read(store(), fun((conn()) -> R)) -> {ok, R} | {error, unavailable}.
read(Store, Work) -> kylix_db_owner:read(Store, Work).

-spec change(store(), fun((conn()) -> R | {error, Why})) -> {ok, R} | {error, Why | unavailable} when Why :: atom().
change(Store, Work) -> kylix_db_owner:change(Store, Work).

%% ------------------------------------------------------------------
%% The rows. To be used in read/2 and change/2.
%% ------------------------------------------------------------------

%% Two names that a person takes for the same one are the same account.
-spec key(binary()) -> binary().
key(Username) -> unicode:characters_to_nfkc_binary(string:casefold(unicode:characters_to_nfkc_binary(Username))).

-spec count(conn()) -> non_neg_integer().
count(Conn) ->
    [Row] = kylix_db_owner:rows(kylix_db:query(Conn, count_accounts())),
    Row.total.

-spec all(conn()) -> [account()].
all(Conn) -> [account(R) || R <- kylix_db_owner:rows(kylix_db:query(Conn, all_accounts()))].

-spec find(conn(), Username :: binary()) -> {ok, account()} | error.
find(Conn, Username) -> one(kylix_db_owner:rows(kylix_db:query(Conn, account_by_name(), #{key => key(Username)}))).

-spec find_id(conn(), Id :: binary()) -> {ok, account()} | error.
find_id(Conn, Id) -> one(kylix_db_owner:rows(kylix_db:query(Conn, account_by_id(), #{id => Id}))).

-spec one([map()]) -> {ok, account()} | error.
one([Row]) -> {ok, account(Row)};
one([]) -> error.

-spec account(map()) -> account().
account(#{id := Id, username := Username, display_name := Name, kind := Kind, enabled := Enabled, password_hash := Hash, sessions_from := From}) ->
    #{id => Id, username => Username, display_name => Name, kind => Kind, enabled => Enabled === 1, password_hash => Hash, sessions_from => From}.

-spec insert(conn(), account()) -> ok.
insert(Conn, #{id := Id, username := Username, display_name := Name, kind := Kind, password_hash := Hash}) ->
    kylix_db_owner:done(kylix_db:exec(Conn, insert_account(), #{id => Id, username => Username, key => key(Username), display_name => Name, kind => Kind,
        password_hash => Hash, now => erlang:system_time(second)})),
    ok.

-spec set_password(conn(), Id :: binary(), Hash :: binary(), Now :: integer()) -> ok.
set_password(Conn, Id, Hash, Now) ->
    kylix_db_owner:done(kylix_db:exec(Conn, update_password(), #{id => Id, password_hash => Hash, now => Now})),
    ok.

%% The same password with a newer hash: not if it was changed in the meantime.
-spec replace_password(conn(), Id :: binary(), Old :: binary(), New :: binary()) -> ok.
replace_password(Conn, Id, Old, New) ->
    kylix_db_owner:done(kylix_db:exec(Conn, upgrade_password(), #{id => Id, old => Old, password_hash => New})),
    ok.

-spec set_enabled(conn(), Id :: binary(), boolean(), Now :: integer()) -> ok.
set_enabled(Conn, Id, Enabled, Now) ->
    kylix_db_owner:done(kylix_db:exec(Conn, update_enabled(), #{id => Id, enabled => Enabled ? 1 : 0, now => Now})),
    ok.

%% The name of another account is not taken.
-spec set_username(conn(), Id :: binary(), Username :: binary(), Now :: integer()) -> ok | {error, already_exists}.
set_username(Conn, Id, Username, Now) ->
    case find(Conn, Username) of
        {ok, #{id := Other}} when Other =/= Id -> {error, already_exists};
        _ -> kylix_db_owner:done(kylix_db:exec(Conn, change_username(), #{id => Id, username => Username, key => key(Username), now => Now})), ok
    end.

-spec set_name(conn(), Id :: binary(), DisplayName :: binary(), Now :: integer()) -> ok.
set_name(Conn, Id, Name, Now) ->
    kylix_db_owner:done(kylix_db:exec(Conn, update_name(), #{id => Id, display_name => Name, now => Now})),
    ok.

-spec grants(conn(), Id :: binary()) -> #{group := [binary()], role := [binary()], permission := [binary()]}.
grants(Conn, Id) ->
    Rows = kylix_db_owner:rows(kylix_db:query(Conn, grants_of(), #{id => Id})),
    Of = fun(Type) -> [R.name || R <- Rows, R.type === Type] end,
    #{group => Of("group"), role => Of("role"), permission => Of("permission")}.

-spec set_grants(conn(), Id :: binary(), grant(), [binary()], Now :: integer()) -> ok.
set_grants(Conn, Id, Type0, Names, Now) ->
    Type = atom_to_binary(Type0),
    kylix_db_owner:done(kylix_db:exec(Conn, delete_grants(), #{id => Id, type => Type})),
    [kylix_db_owner:done(kylix_db:exec(Conn, insert_grant(), #{id => Id, type => Type, name => N})) || N <- Names],
    kylix_db_owner:done(kylix_db:exec(Conn, touch_account(), #{id => Id, now => Now})),
    ok.

%% The enabled accounts that manage the others.
-spec admins(conn()) -> [binary()].
admins(Conn) -> [R.id || R <- kylix_db_owner:rows(kylix_db:query(Conn, enabled_admins()))].

%% With the change that is the reason of it, in one transaction: all of the sessions that there are end.
-spec drop_sessions(conn(), Id :: binary()) -> ok.
drop_sessions(Conn, Id) ->
    kylix_db_owner:done(kylix_db:exec(Conn, end_sessions(), #{id => Id})),
    ok.

-spec note(conn(), note()) -> ok.
note(Conn, Note) ->
    kylix_db_owner:done(kylix_db:exec(Conn, insert_note(), Note)),
    kylix_db_owner:done(kylix_db:exec(Conn, delete_notes(), #{keep => ?MAX_NOTES})),
    ok.

%% The newest first.
-spec notes(conn(), Limit :: pos_integer(), Offset :: non_neg_integer()) -> [note()].
notes(Conn, Limit, Offset) -> kylix_db_owner:rows(kylix_db:query(Conn, last_notes(), #{limit => Limit, offset => Offset})).
