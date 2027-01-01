%% One process that has a SQLite database, and runs one piece of work at a time: a transaction is of the whole connection, and nobody
%% may read or write in the middle of it.
%%
%%     {ok, Db} = kylix_db_owner:start_link({file, "data/app.db"}, Conn -> kylix_db_migration:apply(Conn, "db/migration")),
%%     {ok, Total} = kylix_db_owner:read(Db, Conn -> total(Conn)),
%%     {ok, _} = kylix_db_owner:change(Db, Conn -> added(Conn, Item)).
%%
%% If the database goes away, the work fails and the next one opens it again. What was in memory is lost then, so that one is not
%% opened again.
-module(kylix_db_owner).
-behaviour(gen_server).
-export([start_link/2, stop/1, read/2, change/2, rows/1, done/1, backup/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export_type([owner/0, place/0]).

-include("kylix_db.hrl").
-include_lib("kernel/include/file.hrl").

-type owner() :: pid().
-type place() :: memory | {file, binary()}.
-type conn() :: kylix_db:conn().
%% Makes the tables that are not there.
-type migrate() :: fun((conn()) -> {ok, kylix_db_migration:migration_report()} | {error, kylix_db_migration:migration_error()}).
-type state() :: #{place := place(), migrate := migrate(), conn := conn() | none}.

-define(CALL_MS, 30000).

-spec start_link(place(), migrate()) -> {ok, owner()} | {error, atom()}.
start_link(Place, Migrate) ->
    %% A place that cannot be opened is an answer, and not the end of who asked.
    case gen_server:start_link(?MODULE, {Place, Migrate}, []) of
        {ok, Pid} ->
            case gen_server:call(Pid, open, ?CALL_MS) of
                ok -> {ok, Pid};
                {error, Why} ->
                    gen_server:stop(Pid),
                    {error, Why}
            end;
        {error, _} -> {error, unavailable}
    end.

-spec stop(owner()) -> ok.
stop(Owner) -> gen_server:stop(Owner).

%% Work that only reads. An error of the database is unavailable: the reason goes to the log, without the values.
-spec read(owner(), fun((conn()) -> R)) -> {ok, R} | {error, unavailable}.
read(Owner, Work) -> asked(Owner, {read, Work}).

%% Work in a transaction: {error, Why} undoes it, and is the answer.
-spec change(owner(), fun((conn()) -> R | {error, Why})) -> {ok, R} | {error, Why | unavailable} when Why :: atom().
change(Owner, Work) -> asked(Owner, {change, Work}).

-spec asked(owner(), {read | change, fun((conn()) -> R)}) -> {ok, R} | {error, atom()}.
asked(Owner, Request) ->
    try gen_server:call(Owner, Request, ?CALL_MS)
    catch exit:_ -> {error, unavailable}
    end.

%% For the work of read/2 and change/2: the rows, or the end of the work.
-spec rows({ok, [R]} | {error, kylix_db:db_error()}) -> [R].
rows({ok, Rows}) -> Rows;
rows({error, Why}) -> error({database, Why}).

%% How many rows were changed.
-spec done({ok, kylix_db:exec_result()} | {error, kylix_db:db_error()}) -> non_neg_integer().
done({ok, #{rows_affected := N}}) -> N;
done({error, Why}) -> error({database, Why}).

-spec init({place(), migrate()}) -> {ok, state()}.
init({Place, Migrate}) ->
    %% So that the connection is closed with this process.
    process_flag(trap_exit, true),
    {ok, #{place => Place, migrate => Migrate, conn => none}}.

-spec handle_call(open | {read | change, fun((conn()) -> R)}, gen_server:from(), state()) -> {reply, ok | {ok, R} | {error, atom()}, state()}.
handle_call(open, _, #{conn := none} = S) ->
    case opened(S) of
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
    logger:error("kylix_db_owner: ~0tp", [Why]),
    case kylix_db:ping(Conn) of
        ok -> S;
        _ ->
            _ = kylix_db:close_conn(Conn),
            Place === memory andalso logger:error("kylix_db_owner: what was in memory is lost"),
            S#{conn := none}
    end.

%% ------------------------------------------------------------------
%% The file
%% ------------------------------------------------------------------

-spec opened(state()) -> {ok, conn()} | {error, atom()}.
opened(#{place := memory, migrate := Migrate}) -> connected("sqlite::memory:", #{foreign_keys => true}, Migrate);
opened(#{place := {file, Path}, migrate := Migrate}) ->
    case private(Path) of
        ok -> connected(~f"sqlite://{{Path}}", #{foreign_keys => true, journal_mode => wal, busy_timeout => 5000}, Migrate);
        {error, _} = Err -> Err
    end.

-spec connected(kylix_db:db_url(), kylix_db:sqlite_options(), migrate()) -> {ok, conn()} | {error, unavailable | invalid_storage}.
connected(Url, Options, Migrate) ->
    case kylix_db:connect(#datasource{url = Url, sqlite = Options}) of
        {error, Why} ->
            logger:error("kylix_db_owner: ~0tp", [Why]),
            {error, unavailable};
        {ok, Conn} ->
            case Migrate(Conn) of
                {ok, _} -> {ok, Conn};
                %% Of another program, or of a newer version of this one.
                {error, Why} ->
                    logger:error("kylix_db_owner: ~0tp", [Why]),
                    _ = kylix_db:close_conn(Conn),
                    {error, invalid_storage}
            end
    end.

%% The file is made only for its owner, before SQLite sees it, and the files that SQLite puts beside it take its mode. One that
%% everybody may read is refused, and not changed. The group may, as in a volume of Kubernetes.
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
            logger:error("kylix_db_owner: backup: ~0tp", [Why]),
            {error, unavailable}
    end.
