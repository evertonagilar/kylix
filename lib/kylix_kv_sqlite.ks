%% The provider sqlite of -kv: a file of this computer, that is there after the program ends. The table is of Kylix, so the file may
%% be the one of the application.
%%
%% One process has the connection, and a change is one transaction. Another program with the same file waits for it, and sees it.
-module(kylix_kv_sqlite).
-behaviour(kylix_kv_provider).
-behaviour(gen_server).
-export([options/0, open/1, close/1, capabilities/0, read/2, change/3, scan/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-include("kylix_db.hrl").

-type key() :: kylix_kv_provider:key().
-type entry() :: kylix_kv_provider:entry().
-type reason() :: kylix_kv_provider:reason().
-type conn() :: kylix_db:conn().
-type state() :: #{url := string(), namespace := binary(), conn := conn() | none}.
-type request() :: {read, key()} | {change, key(), kylix_kv_provider:change()} | {scan, key() | none, pos_integer()}.
-type answer() :: {ok, entry()} | {ok, kylix_kv_provider:version()} | {ok, [{key(), entry()}], key() | none} | {error, reason()}.

-define(CALL_MS, 30000).
-define(SWEEP_MS, 60000).

%% Not a migration: the history of the migrations of this file is of the application.
-sql create_entries :: {
    CREATE TABLE IF NOT EXISTS kylix_kv (
        namespace TEXT NOT NULL,
        key TEXT NOT NULL,
        value TEXT NOT NULL,
        version INTEGER NOT NULL,
        expires INTEGER,
        PRIMARY KEY (namespace, key)
    ) WITHOUT ROWID
}.
-sql create_expires :: { CREATE INDEX IF NOT EXISTS kylix_kv_expires ON kylix_kv (namespace, expires) WHERE expires IS NOT NULL }.
-sql create_versions :: { CREATE TABLE IF NOT EXISTS kylix_kv_version (namespace TEXT PRIMARY KEY, last INTEGER NOT NULL) WITHOUT ROWID }.
-sql entry_of :: #{ SELECT value, version, expires FROM kylix_kv WHERE namespace = :namespace AND key = :key }.
-sql write_entry :: {
    INSERT INTO kylix_kv (namespace, key, value, version, expires) VALUES (:namespace, :key, :value, :version, :expires)
    ON CONFLICT (namespace, key) DO UPDATE SET value = excluded.value, version = excluded.version, expires = excluded.expires
}.
-sql delete_entry :: { DELETE FROM kylix_kv WHERE namespace = :namespace AND key = :key }.
-sql delete_expired :: { DELETE FROM kylix_kv WHERE namespace = :namespace AND expires <= :now }.
-sql page_of :: #{
    SELECT key, value, version, expires FROM kylix_kv
    WHERE namespace = :namespace AND key > :after AND (expires IS NULL OR expires > :now) ORDER BY key LIMIT :limit
}.
%% The versions of a store only grow, also when it is empty.
-sql count_version :: {
    INSERT INTO kylix_kv_version (namespace, last) VALUES (:namespace, 1) ON CONFLICT (namespace) DO UPDATE SET last = last + 1
}.
-sql last_version :: #{ SELECT last FROM kylix_kv_version WHERE namespace = :namespace }.

-spec options() -> [atom()].
options() -> [url].

-spec capabilities() -> kylix_kv_provider:capabilities().
capabilities() -> #{durable => true, shared => false, replicated => false, watch => false}.

-spec open(kylix_kv_provider:options()) -> {ok, pid()} | {error, string()}.
open(#{url := Url} = Options) when is_binary(Url) ->
    case string:prefix(Url, "sqlite:") of
        nomatch -> {error, "url: an address as sqlite://./data/store.db"};
        _ ->
            {ok, Pid} = gen_server:start(?MODULE, #{url => Url, namespace => Options.namespace, conn => none}, []),
            case gen_server:call(Pid, open, ?CALL_MS) of
                ok -> {ok, Pid};
                {error, Why} -> gen_server:stop(Pid), {error, Why}
            end
    end;
open(_) -> {error, "url: it is needed, as sqlite://./data/store.db"}.

-spec close(pid()) -> ok.
close(Pid) -> try gen_server:stop(Pid) catch exit:_ -> ok end.

-spec read(pid(), key()) -> {ok, entry()} | {error, reason()}.
read(Pid, Key) -> asked(Pid, {read, Key}).

-spec change(pid(), key(), kylix_kv_provider:change()) -> {ok, kylix_kv_provider:version()} | {error, reason()}.
change(Pid, Key, Change) -> asked(Pid, {change, Key, Change}).

-spec scan(pid(), key() | none, pos_integer()) -> {ok, [{key(), entry()}], key() | none} | {error, reason()}.
scan(Pid, After, Limit) -> asked(Pid, {scan, After, Limit}).

-spec asked(pid(), request()) -> dynamic().
asked(Pid, Request) ->
    try gen_server:call(Pid, Request, ?CALL_MS)
    catch
        exit:{noproc, _} -> {error, unavailable};
        exit:_ -> {error, timeout}
    end.

%% ------------------------------------------------------------------
%% The process
%% ------------------------------------------------------------------

-spec init(state()) -> {ok, state()}.
init(S) ->
    %% So that the connection is closed with this process.
    process_flag(trap_exit, true),
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, S}.

-spec handle_call(open | request(), gen_server:from(), state()) -> {reply, ok | answer() | {error, string()}, state()}.
handle_call(open, _, S) ->
    case opened(S) of
        {ok, Conn} -> {reply, ok, S#{conn := Conn}};
        {error, Why} -> {reply, {error, unicode:characters_to_binary(io_lib:format("the database does not open: ~0tp", [Why]))}, S}
    end;
handle_call(Request, From, #{conn := none} = S) ->
    %% What is only in memory was lost with the connection, and an empty one would say that nothing was ever there.
    case is_memory(S) ? {error, lost} : opened(S) of
        {ok, Conn} -> handle_call(Request, From, S#{conn := Conn});
        {error, _} -> {reply, {error, unavailable}, S}
    end;
handle_call(Request, _, #{conn := Conn} = S) ->
    case done(Request, Conn, S.namespace) of
        {failed, Certain, Why} ->
            logger:error("kylix_kv_sqlite: ~0tp", [Why]),
            {reply, {error, Certain}, checked(S)};
        Answer -> {reply, Answer, S}
    end.

-spec handle_cast(Msg, state()) -> {noreply, state()} when Msg :: atom().
handle_cast(_, S) -> {noreply, S}.

-spec handle_info(Msg, state()) -> {noreply, state()} | {stop, Why, state()} when Msg :: tuple() | sweep, Why :: atom() | tuple().
handle_info(sweep, #{conn := Conn} = S) ->
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    _ = Conn =/= none andalso kylix_db:exec(Conn, delete_expired(), #{namespace => S.namespace, now => now_ms()}),
    {noreply, S};
handle_info({'EXIT', _, Why}, S) -> {stop, Why, S};
handle_info(_, S) -> {noreply, S}.

-spec terminate(Why, state()) -> ok when Why :: atom() | tuple().
terminate(_, #{conn := none}) -> ok;
terminate(_, #{conn := Conn}) ->
    _ = kylix_db:close_conn(Conn),
    ok.

-spec is_memory(state()) -> boolean().
is_memory(#{url := Url}) -> kylix_db:sqlite_path(Url) === memory.

-spec opened(state()) -> {ok, conn()} | {error, kylix_db:db_error()}.
opened(#{url := Url} = S) ->
    Options = is_memory(S) ? #{} : #{journal_mode => wal, busy_timeout => 5000},
    maybe
        {ok, Conn} ?= kylix_db:connect(#datasource{url = Url, sqlite = Options}),
        try
            [ran(kylix_db:exec(Conn, Create)) || Create <- [create_entries(), create_expires(), create_versions()]],
            {ok, Conn}
        catch error:{database, Why} ->
            _ = kylix_db:close_conn(Conn),
            {error, Why}
        end
    end.

%% After a failure, a connection that does not answer is closed, and the next request opens another one.
-spec checked(state()) -> state().
checked(#{conn := Conn} = S) ->
    case kylix_db:ping(Conn) of
        ok -> S;
        _ ->
            _ = kylix_db:close_conn(Conn),
            S#{conn := none}
    end.

%% ------------------------------------------------------------------
%% The rows
%% ------------------------------------------------------------------

%% The clock is the one of the computer: the file may be read after it starts again.
-spec now_ms() -> integer().
now_ms() -> erlang:system_time(millisecond).

-spec done(request(), conn(), binary()) -> answer() | {failed, reason(), Why} when Why :: kylix_db:db_error().
done({read, Key}, Conn, Namespace) ->
    try kylix_kv_provider:live(found(Conn, Namespace, Key), now_ms()) of
        none -> {error, not_found};
        Entry -> {ok, Entry}
    catch error:{database, Why} -> {failed, unavailable, Why}
    end;
done({scan, After, Limit}, Conn, Namespace) ->
    Params = #{namespace => Namespace, 'after' => After === none ? "" : text(After), now => now_ms(), limit => Limit},
    case kylix_db:query(Conn, page_of(), Params) of
        {ok, Rows} ->
            Entries = [{base64:decode(R.key, #{mode => urlsafe}), entry(R)} || R <- Rows],
            {ok, Entries, length(Rows) < Limit ? none : element(1, lists:last(Entries))};
        {error, Why} -> {failed, unavailable, Why}
    end;
done({change, Key, Change}, Conn, Namespace) ->
    case kylix_db:transaction(Conn, Tx -> changed(Tx, Namespace, Key, Change)) of
        {ok, Version} -> {ok, Version};
        {error, {tx_rolled_back, error, {database, Why}}} -> {failed, unavailable, Why};
        {error, {tx_rolled_back, error, Why}} when is_atom(Why) -> {error, Why};
        %% Without the answer to the commit nobody knows.
        {error, {commit_failed, Why}} -> {failed, timeout, Why};
        {error, Why} -> {failed, unavailable, Why}
    end.

-spec changed(conn(), binary(), key(), kylix_kv_provider:change()) -> kylix_kv_provider:version() | {error, reason()}.
changed(Conn, Namespace, Key, Change) ->
    %% The first thing is a write: another program with this file waits here, and not after it has read.
    ran(kylix_db:exec(Conn, count_version(), #{namespace => Namespace})),
    [#{last := Next}] = rows(kylix_db:query(Conn, last_version(), #{namespace => Namespace})),
    case kylix_kv_provider:decide(found(Conn, Namespace, Key), Change, now_ms(), Next) of
        {write, #{value := Value, version := Version, expires := Expires}} ->
            ran(kylix_db:exec(Conn, write_entry(), #{namespace => Namespace, key => text(Key), value => base64:encode(Value), version => Version,
                expires => Expires === none ? null : Expires})),
            Version;
        delete ->
            ran(kylix_db:exec(Conn, delete_entry(), #{namespace => Namespace, key => text(Key)})),
            0;
        nothing -> 0;
        {error, Why} -> {error, Why}
    end.

-spec found(conn(), binary(), key()) -> entry() | none.
found(Conn, Namespace, Key) ->
    case rows(kylix_db:query(Conn, entry_of(), #{namespace => Namespace, key => text(Key)})) of
        [Row] -> entry(Row);
        [] -> none
    end.

-spec entry(map()) -> entry().
entry(#{value := Value, version := Version, expires := Expires}) ->
    #{value => base64:decode(Value), version => Version, expires => is_integer(Expires) ? Expires : none}.

%% The helper takes only text.
-spec text(key()) -> binary().
text(Key) -> base64:encode(Key, #{mode => urlsafe}).

-spec rows({ok, [R]} | {error, kylix_db:db_error()}) -> [R].
rows({ok, Rows}) -> Rows;
rows({error, Why}) -> error({database, Why}).

-spec ran({ok, kylix_db:exec_result()} | {error, kylix_db:db_error()}) -> ok.
ran({ok, _}) -> ok;
ran({error, Why}) -> error({database, Why}).
