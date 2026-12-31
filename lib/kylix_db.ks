%% Database Query Provider & SQL dialect compiler (#166 Stages 3–4, RFC #181 Stage D).
%%
%% A connection is opened with the record datasource, of include/kylix_db.hrl (#246).
%% Implements both `kylix_query_provider` and `kylix_stream` behaviours on top of
%% `kylix_native_deps` and a pluggable driver adapter (`sqlx`, `odbc`, or custom test
%% adapter). Generates strictly parameterized SQL with dialect-specific placeholders
%% and validated/quoted identifiers — user values are never interpolated.
-module(kylix_db).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).
-type_helper(datasource).

-export([
    from_map/1,
    connect/1, close_conn/1, redact_conn/1,
    valid_db_url/1, datasource/1, sqlite_path/1,
    table/2, table/3,
    compile_sql/3, quote_ident/2, validate_ident/1,
    transaction/2,
    %% Kylix SQL (-sql) typed query / command / prepare API (#236, #239)
    query/2, query/3, exec/2, exec/3, prepare/2,
    compile_descriptor/3, resolved_type/1,
    %% Typed administrative & diagnostic operations (#239)
    ping/1, integrity_check/1, backup/2, backup/3, restore/2, restore/3,
    diagnose/1,
    %% kylix_query_provider callbacks
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks
    open/1, pull/1, message/2, close/1
]).

-export_type([
    conn/0, dialect/0, journal_mode/0, synchronous_mode/0,
    db_url/0, credential/0, sqlite_options/0, adapter/0, datasource/0, db_config/0, overwrite_opts/0, sql_plan/0, db_error/0,
    sql_scalar/0, sql_value/0, sql_param/0,
    sql_query/2, sql_command/1, exec_result/0, prepared_sql/2,
    integrity_report/0, backup_info/0, restore_info/0,
    migration_entry/0, db_diagnostics/0
]).

-include_lib("kernel/include/file.hrl").
-include("kylix_db.hrl").

%% connect/1 looks at the datasource by itself: what is wrong is an error with a reason, that never shows a password.
-checks(off).

-enum dialect { postgres, sqlite, mysql, odbc }.
-enum journal_mode { wal, delete, truncate, persist, memory, off }.
-enum synchronous_mode { off, normal, full, extra }.

%% The form of an address, whatever the database: who knows its parameters is the driver.
-type db_url() :: string() where valid_db_url(Value).
-type credential() :: string().

-type sqlite_options() :: #{
    foreign_keys => boolean(),
    busy_timeout => non_neg_integer(),
    journal_mode => journal_mode(),
    synchronous => synchronous_mode()
}.

%% A module with db_exec/3, or a function as it.
-type adapter() :: module() | fun().
-type datasource() :: #datasource{}.

%% The block datasource: of application.yaml, as kylix_config reads it, or after X as T, that has atoms for keys.
-type db_config() :: #{string() | atom() => string() | integer() | boolean() | null | #{string() | atom() => string() | integer() | boolean() | null}}.

%% Of backup/3 and restore/3: without it, a file that is already there is kept.
-type overwrite_opts() :: #{overwrite => boolean()}.

-type integrity_report() :: #{
    ok := boolean(),
    status := binary(),
    details := [binary()]
}.

-type backup_info() :: #{
    path := binary(),
    bytes := non_neg_integer(),
    created_at := binary()
}.

-type restore_info() :: #{
    source := binary(),
    target := binary(),
    bytes := non_neg_integer(),
    restored_at := binary()
}.

-type migration_entry() :: #{
    version := binary(),
    checksum := binary(),
    applied_at := binary()
}.

-type db_diagnostics() :: #{
    dialect := dialect(),
    ok := boolean(),
    integrity := binary(),
    integrity_details := [binary()],
    foreign_keys := boolean(),
    journal_mode := binary(),
    busy_timeout := non_neg_integer(),
    schema_version := integer(),
    file_bytes := non_neg_integer(),
    migrations := [migration_entry()],
    checked_at := binary()
}.

-type db_error() :: atom() | tuple().
-type sql_scalar() :: integer() | float() | unicode:unicode_binary() | binary() | boolean().
-type sql_value() :: sql_scalar() | null.
-type sql_param() :: sql_value() | undefined | atom().
-type db_param() :: atom() | number() | binary() | charlist() | boolean() | null | undefined | [db_param()] | map() | tuple().
-type db_state() :: #{worker := pid(), conn_id := non_neg_integer()} | map() | tuple() | atom().

-type sql_proj_meta() :: #{
    name := atom(),
    sql_name := binary(),
    nullable := true | false | unknown,
    static_type := pending | integer | non_neg_integer | float | string | binary | boolean | null
}.

-type sql_query(Row, Params) :: #{
    '__type__' := kylix_sql_descriptor,
    id := {module(), atom(), binary()},
    module := module(),
    name := atom(),
    kind := select | insert | update | delete,
    effect := read | write,
    result_mode := map | record,
    target_record := atom(),
    record_info := none | #{fields := [atom()], types := #{atom() => binary()}},
    has_returning := boolean(),
    projections := [sql_proj_meta()],
    params := [atom()],
    tables := [binary()],
    sql_parts := [binary() | {param, atom()}],
    span := #{file := binary(), line := pos_integer(), column := pos_integer()},
    record_builder => fun((map()) -> Row),
    row_phantom => Row,
    params_phantom => Params
}.

-type sql_command(Params) :: #{
    '__type__' := kylix_sql_descriptor,
    id := {module(), atom(), binary()},
    module := module(),
    name := atom(),
    kind := insert | update | delete | ddl,
    effect := write | schema,
    result_mode := command,
    target_record := none,
    record_info := none,
    has_returning := false,
    projections := [],
    params := [atom()],
    tables := [binary()],
    sql_parts := [binary() | {param, atom()}],
    span := #{file := binary(), line := pos_integer(), column := pos_integer()},
    params_phantom => Params
}.

-type exec_result() :: #{
    rows_affected := non_neg_integer(),
    last_insert_rowid => integer() | null
}.

-type resolved_col() :: #{
    name := atom(),
    sql_name := binary(),
    decl_type := binary(),
    resolved_type := integer | non_neg_integer | float | string | binary | boolean | null | unknown,
    nullable := true | false | unknown
}.

-type prepared_sql(Row, Params) :: #{
    '__type__' := kylix_prepared_sql,
    descriptor := sql_query(Row, Params) | sql_command(Params),
    dialect := dialect(),
    sql := binary(),
    schema_version := integer(),
    columns := [resolved_col()],
    param_count := non_neg_integer(),
    row_phantom => Row,
    params_phantom => Params
}.

-type conn() :: #{
    '__type__' := 'kylix_db_conn',
    %% Without credentials: those go only to the driver.
    url := binary(),
    dialect := dialect(),
    adapter := adapter(),
    state => db_state(),
    policy => kylix_query_provider:policy()
}.

-type sql_plan() :: #{
    dialect := dialect(),
    table := binary(),
    sql := binary(),
    params := [db_param()],
    pushed := kylix_query_provider:logical_plan(),
    residual := kylix_query_provider:logical_plan()
}.

%% --- Connection & table descriptors ---

%% What connect/1 asks of an address before looking for its driver: a scheme, something after it, and no control characters.
%% It opens nothing, and does not know the parameters of each database.
-spec valid_db_url(string()) -> boolean().
valid_db_url(Url) ->
    re:run(Url, "^[A-Za-z][A-Za-z0-9+.-]*:/{0,3}[^/\\x00-\\x20\\x7f][^\\x00-\\x1f\\x7f]*$", [dollar_endonly, {capture, none}]) === match.

%% The driver comes from the scheme of the url, and has to be in the program. The error never has a credential.
-spec connect(datasource()) -> {ok, conn()} | {error, db_error()}.
connect(#datasource{url = Url} = Source) ->
    maybe
        ok ?= check_fields(Source),
        {ok, Driver} ?= driver_of(Url),
        {ok, OpenOpts} ?= validate_sqlite_options(Driver, Source#datasource.sqlite),
        {ok, FullUrl} ?= with_credentials(Driver, Url, Source#datasource.username, Source#datasource.password),
        {ok, Adapter} ?= adapter_of(Driver, Source#datasource.adapter),
        %% The directory of a new SQLite file is made here. If it cannot be, opening the file says why.
        ok ?= Driver === sqlite ? ensure_sqlite_parent_dir(Url) : ok,
        Conn = #{
            '__type__' => 'kylix_db_conn',
            url => kylix_native_deps:redact_url(Url),
            dialect => Driver,
            adapter => Adapter,
            policy => Source#datasource.policy
        },
        case invoke_adapter_opt(Conn, open_connection, OpenOpts#{url => FullUrl, dialect => Driver}) of
            {ok, State} -> {ok, Conn#{state => State}};
            ok -> {ok, Conn};
            {error, unsupported_op} -> {ok, Conn};
            {error, _} = Err -> Err
        end
    end.

%% A value that came from outside was not seen by the compiler.
-spec check_fields(datasource()) -> ok | {error, db_error()}.
check_fields(#datasource{url = Url, username = User, password = Password, sqlite = Options, policy = Policy}) ->
    if
        not is_binary(Url) -> {error, {invalid_datasource, url}};
        User =/= undefined, not is_binary(User) -> {error, {invalid_datasource, username}};
        Password =/= undefined, not is_binary(Password) -> {error, {invalid_datasource, password}};
        not is_map(Options) -> {error, {invalid_datasource, sqlite}};
        not is_map(Policy) -> {error, {invalid_datasource, policy}};
        true ->
            case valid_db_url(Url) of
                true -> ok;
                false -> {error, {invalid_database_url, kylix_native_deps:redact_url(Url)}}
            end
    end.

-spec driver_of(db_url()) -> {ok, dialect()} | {error, db_error()}.
driver_of(Url) ->
    maybe
        ok ?= kylix_native_deps:check_url_allowed(Url, embedded_drivers()),
        {ok, Scheme} = kylix_native_deps:parse_url_scheme(Url),
        kylix_native_deps:scheme_to_driver(Scheme)
    end.

%% Without who talks to the database there is no connection to return.
-spec adapter_of(dialect(), adapter() | undefined) -> {ok, adapter()} | {error, db_error()}.
adapter_of(sqlite, undefined) ->
    kylix_db_port:is_available() ? {ok, kylix_db_port} : {error, {driver_unavailable, sqlite}};
adapter_of(Driver, undefined) -> {error, {driver_unavailable, Driver}};
adapter_of(_, Adapter) when is_function(Adapter, 3) -> {ok, Adapter};
adapter_of(Driver, Adapter) when is_atom(Adapter) ->
    _ = code:ensure_loaded(Adapter),
    erlang:function_exported(Adapter, db_exec, 3) ? {ok, Adapter} : {error, {driver_unavailable, Driver}};
adapter_of(_, _) -> {error, {invalid_datasource, adapter}}.

%% username and password are for the driver, that reads them in the url. In both places, which one is right is not known.
-spec with_credentials(dialect(), db_url(), credential() | undefined, credential() | undefined) -> {ok, binary()} | {error, db_error()}.
with_credentials(_, Url, undefined, undefined) -> {ok, Url};
with_credentials(sqlite, _, _, _) -> {error, {unsupported_driver_feature, sqlite, credentials}};
with_credentials(_, _, undefined, _) -> {error, {invalid_datasource, username}};
with_credentials(_, Url, User, Password) ->
    case kylix_native_deps:has_credentials(Url) of
        true -> {error, {conflicting_credentials, kylix_native_deps:redact_url(Url)}};
        false ->
            [Scheme, Rest] = binary:split(Url, <<"://">>),
            Secret = Password === undefined ? <<>> : <<":", (uri_string:quote(Password))/binary>>,
            {ok, <<Scheme/binary, "://", (uri_string:quote(User))/binary, Secret/binary, "@", Rest/binary>>}
    end.

-spec validate_sqlite_options(dialect(), sqlite_options()) -> {ok, sqlite_options()} | {error, db_error()}.
validate_sqlite_options(Driver, Options) ->
    Bad = [K || K := V <- maps:iterator(Options, ordered), not valid_sqlite_option(K, V)],
    case {maps:keys(Options), Bad} of
        {[], _} -> {ok, Options};
        {[Option | _], _} when Driver =/= sqlite -> {error, {unsupported_driver_feature, Driver, Option}};
        {_, []} -> {ok, Options};
        {_, [Option | _]} -> {error, {invalid_db_option, Option, maps:get(Option, Options)}}
    end.

-spec valid_sqlite_option(atom(), sql_param()) -> boolean().
valid_sqlite_option(foreign_keys, V) -> is_boolean(V);
valid_sqlite_option(busy_timeout, V) -> is_integer(V) andalso V >= 0 andalso V =< 300000;
valid_sqlite_option(journal_mode, V) -> V in [wal, delete, truncate, persist, memory, off];
valid_sqlite_option(synchronous, V) -> V in [off, normal, full, extra];
valid_sqlite_option(_, _) -> false.

%% The block datasource: of application.yaml as the record, with the names of Spring Boot:
%%     datasource:
%%       url: ${DATABASE_URL:sqlite::memory:}
%%       username: ${DATABASE_USERNAME:}
%%       password: ${DATABASE_PASSWORD:}
%%       sqlite:
%%         busy-timeout: 5000
%% A key that is not known is an error, and an empty value is as one that is not there.
-spec datasource(db_config()) -> {ok, datasource()} | {error, db_error()}.
datasource(Config) when is_map(Config) ->
    Given = #{to_bin(K) => V || K := V <- Config, V !== null, V !== ""},
    maybe
        [] ?= [K || K <- lists:sort(maps:keys(Given)), K not in ["url", "username", "password", "sqlite"]],
        {url, Url} ?= {url, maps:get("url", Given, none)},
        true ?= is_binary(Url) orelse {error, {invalid_datasource, url}},
        {ok, Options} ?= sqlite_config(maps:get("sqlite", Given, #{})),
        Source = #datasource{
            url = Url,
            username = config_text(maps:get("username", Given, undefined)),
            password = config_text(maps:get("password", Given, undefined)),
            sqlite = Options
        },
        ok ?= check_fields(Source),
        {ok, Source}
    else
        [Unknown | _] -> {error, {unknown_datasource_key, Unknown}};
        {error, _} = Err -> Err
    end;
datasource(_) -> {error, {invalid_datasource, datasource}}.

%% The conversion of a map to the type datasource(), as in a -configfile.
-spec from_map(db_config()) -> {ok, datasource()} | {error, db_error()}.
from_map(Config) -> datasource(Config).

%% YAML reads a password as 1234 as a number.
-spec config_text(string() | integer() | undefined) -> string() | undefined.
config_text(N) when is_integer(N) -> integer_to_binary(N);
config_text(Text) -> Text.

-spec sqlite_config(#{string() | atom() => string() | integer() | boolean() | null}) -> {ok, sqlite_options()} | {error, db_error()}.
sqlite_config(Config) when is_map(Config) ->
    Read = [sqlite_config_entry(to_bin(K), V) || K := V <- maps:iterator(Config, ordered), V !== null, V !== ""],
    case [Err || {error, _} = Err <- Read] of
        [Err | _] -> Err;
        [] -> validate_sqlite_options(sqlite, maps:from_list(Read))
    end;
sqlite_config(_) -> {error, {invalid_datasource, sqlite}}.

-spec sqlite_config_entry(string(), string() | integer() | boolean()) -> {atom(), sql_param()} | {error, db_error()}.
sqlite_config_entry("foreign-keys", V) -> {foreign_keys, one_of(V, [true, false])};
sqlite_config_entry("busy-timeout", V) when is_binary(V) ->
    case string:to_integer(V) of
        {N, <<>>} when is_integer(N) -> {busy_timeout, N};
        _ -> {busy_timeout, V}
    end;
sqlite_config_entry("busy-timeout", V) -> {busy_timeout, V};
sqlite_config_entry("journal-mode", V) -> {journal_mode, one_of(V, [wal, delete, truncate, persist, memory, off])};
sqlite_config_entry("synchronous", V) -> {synchronous, one_of(V, [off, normal, full, extra])};
sqlite_config_entry(K, _) -> {error, {unknown_datasource_key, <<"sqlite.", K/binary>>}}.

%% The atom of a text, only among these. YAML reads off as false.
-spec one_of(string() | integer() | boolean(), [atom()]) -> atom() | string() | integer().
one_of(false, Known) -> false in Known ? false : off;
one_of(V, Known) when is_binary(V) ->
    case [K || K <- Known, atom_to_binary(K) === V] of
        [K] -> K;
        [] -> V
    end;
one_of(V, _) -> V.

-spec ensure_sqlite_parent_dir(binary()) -> ok.
ensure_sqlite_parent_dir(Url) ->
    case sqlite_path(Url) of
        memory -> ok;
        {file, Path} ->
            %% If it cannot be made, opening the file says why.
            _ = filelib:ensure_dir(chars(Path)),
            ok
    end.

%% The file of a SQLite address.
-spec sqlite_path(db_url()) -> memory | {file, binary()}.
sqlite_path(Url) ->
    Lower = unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(Url))),
    case Lower of
        <<"sqlite::memory:">> -> memory;
        <<"sqlite://:memory:">> -> memory;
        _ ->
            Rest = case Url of
                <<"sqlite://", R/binary>> -> R;
                <<"sqlite:", R/binary>> -> R;
                _ -> Url
            end,
            %% As SQLx reads it: options after the '?', and %XX in the path.
            [Path | _] = binary:split(Rest, <<"?">>),
            {file, uri_string:percent_decode(Path)}
    end.

%% The URL of a file, whatever is in its name.
-spec sqlite_url(binary()) -> binary().
sqlite_url(Path) ->
    Escaped = binary:replace(binary:replace(Path, <<"%">>, <<"%25">>, [global]), <<"?">>, <<"%3F">>, [global]),
    <<"sqlite://", Escaped/binary>>.

-spec embedded_drivers() -> [atom()].
embedded_drivers() ->
    Manifests = filelib:wildcard(filename:join([code:root_dir(), ~s"lib", ~s"*", ~s"priv", ~s"kylix_db_drivers.term"])),
    case Manifests of
        [File | _] ->
            case file:consult(File) of
                {ok, [#{drivers := Ds}]} when is_list(Ds) -> Ds;
                _ -> maps:keys(kylix_native_deps:known_drivers())
            end;
        [] -> maps:keys(kylix_native_deps:known_drivers())
    end.

-spec close_conn(conn()) -> ok | {error, db_error()}.
close_conn(Conn) when is_map(Conn) ->
    case invoke_adapter_opt(Conn, close_connection, #{}) of
        ok -> ok;
        {error, unsupported_op} -> ok;
        {error, _} = Err -> Err
    end.

-spec redact_conn(conn()) -> map().
redact_conn(Conn) when is_map(Conn) ->
    maps:without([state], Conn).

-spec table(conn(), binary() | charlist() | atom()) -> kylix_query_provider:source_descriptor().
table(Conn, Table) -> table(Conn, Table, #{}).

-spec table(conn(), binary() | charlist() | atom(), map()) -> kylix_query_provider:source_descriptor().
table(Conn, Table, Opts) when is_map(Conn), is_map(Opts) ->
    TableBin = to_bin(Table),
    kylix_query_provider:source(?MODULE, {table, Conn, TableBin, Opts}, #{
        schema => Opts?.schema ?? json,
        bounded => finite,
        replayable => replayable,
        ordering => unordered,
        policy => maps:merge(Conn?.policy ?? #{}, Opts?.policy ?? #{}),
        name => TableBin
    }).

%% --- Identifier validation & dialect quoting ---

-spec validate_ident(binary() | charlist() | atom()) -> {ok, binary()} | {error, db_error()}.
validate_ident(Ident) ->
    Bin = to_bin(Ident),
    case re:run(Bin, "^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z_][A-Za-z0-9_]*)?$", [{capture, none}]) of
        match -> {ok, Bin};
        nomatch -> {error, {invalid_identifier, Bin}}
    end.

-spec quote_ident(dialect(), binary() | charlist() | atom()) -> {ok, binary()} | {error, db_error()}.
quote_ident(Dialect, Ident) ->
    case validate_ident(Ident) of
        {ok, Bin} ->
            Q = Dialect === mysql ? <<"`">> : <<"\"">>,
            Parts = binary:split(Bin, <<".">>, [global]),
            Quoted = iolist_to_binary(lists:join(<<".">>, [<<Q/binary, P/binary, Q/binary>> || P <- Parts])),
            {ok, Quoted};
        {error, _} = Err -> Err
    end.

%% --- Parameterized SQL compiler (conservative pushdown) ---

-spec compile_sql(dialect(), binary() | charlist() | atom(), kylix_query_provider:logical_plan()) ->
    {ok, sql_plan()} | {error, db_error()}.
compile_sql(Dialect, Table, Ops) ->
    case quote_ident(Dialect, Table) of
        {error, _} = Err -> Err;
        {ok, QTable} ->
            {PushFilters, ResFilters, PushProj, ResProj, PushSort, ResSort, PushLimit, ResLimit, PushOffset, ResOffset, PushDistinct, ResOther} =
                partition_ops(Ops),
            Residual0 = ResFilters ++ ResProj ++ ResSort ++ ResOffset ++ ResLimit ++ ResOther,
            %% Never push LIMIT/OFFSET if a residual local filter remains
            HasResFilter = ResFilters !== [],
            {EffLimit, ExtraLimit} = HasResFilter ? {none, PushLimit} : {PushLimit, none},
            {EffOffset, ExtraOffset} = HasResFilter ? {none, PushOffset} : {PushOffset, none},
            %% Build SELECT clause
            case build_select(Dialect, PushProj, PushDistinct, HasResFilter) of
                {error, _} = Err -> Err;
                {ok, SelectSql, SelectPushed} ->
                    case build_where(Dialect, PushFilters, 1, [], []) of
                        {error, _} = Err -> Err;
                        {ok, WhereSql, WhereParams, NextIdx} ->
                            case build_order(Dialect, PushSort) of
                                {error, _} = Err -> Err;
                                {ok, OrderSql} ->
                                    {LimitSql, P1, NextIdx1} = build_limit(Dialect, EffLimit, NextIdx, WhereParams),
                                    {OffsetSql, P2, _NextIdx2} = build_offset(Dialect, EffOffset, NextIdx1, P1),
                                    Sql = iolist_to_binary([
                                        SelectSql, <<" FROM ">>, QTable,
                                        WhereSql, OrderSql, LimitSql, OffsetSql
                                    ]),
                                    Pushed = PushFilters ++ SelectPushed ++ PushSort ++
                                             (PushDistinct ? [{'distinct', strict}] : []) ++
                                             (EffOffset === none ? [] : [EffOffset]) ++
                                             (EffLimit === none ? [] : [EffLimit]),
                                    Residual = Residual0 ++
                                               (ExtraOffset === none ? [] : [ExtraOffset]) ++
                                               (ExtraLimit === none ? [] : [ExtraLimit]),
                                    {ok, #{
                                        dialect => Dialect,
                                        table => to_bin(Table),
                                        sql => Sql,
                                        params => lists:reverse(P2),
                                        pushed => Pushed,
                                        residual => Residual
                                    }}
                            end
                    end
            end
    end.

-spec partition_ops(kylix_query_provider:logical_plan()) -> {kylix_query_provider:logical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:logical_plan(), none | {'limit', non_neg_integer()}, kylix_query_provider:logical_plan(), none | {'offset', non_neg_integer()}, kylix_query_provider:logical_plan(), boolean(), kylix_query_provider:logical_plan()}.
partition_ops(Ops) ->
    {PF, RF, PP, RP, PS, RS, PL, RL, PO, RO, PD, Oth} = lists:foldl(fun(Op, {PF0, RF0, PP0, RP0, PS0, RS0, PL0, RL0, PO0, RO0, PD0, Oth0}) ->
        case Op of
            {'filter', Pred} ->
                case is_sql_pred(Pred) of
                    true -> {[Op | PF0], RF0, PP0, RP0, PS0, RS0, PL0, RL0, PO0, RO0, PD0, Oth0};
                    false -> {PF0, [Op | RF0], PP0, RP0, PS0, RS0, PL0, RL0, PO0, RO0, PD0, Oth0}
                end;
            {'project', Cols} when is_list(Cols) ->
                case lists:all(fun is_col_name/1, Cols) of
                    true -> {PF0, RF0, [Op], RP0, PS0, RS0, PL0, RL0, PO0, RO0, PD0, Oth0};
                    false -> {PF0, RF0, PP0, [Op | RP0], PS0, RS0, PL0, RL0, PO0, RO0, PD0, Oth0}
                end;
            {'project', _} ->
                {PF0, RF0, PP0, [Op | RP0], PS0, RS0, PL0, RL0, PO0, RO0, PD0, Oth0};
            {'sort', Keys} when is_list(Keys) ->
                case lists:all(fun({C, D}) -> is_col_name(C) andalso (D === asc orelse D === desc); (_) -> false end, Keys) of
                    true -> {PF0, RF0, PP0, RP0, [Op], RS0, PL0, RL0, PO0, RO0, PD0, Oth0};
                    false -> {PF0, RF0, PP0, RP0, PS0, [Op | RS0], PL0, RL0, PO0, RO0, PD0, Oth0}
                end;
            {'limit', N} when is_integer(N), N >= 0 ->
                {PF0, RF0, PP0, RP0, PS0, RS0, Op, RL0, PO0, RO0, PD0, Oth0};
            {'offset', N} when is_integer(N), N >= 0 ->
                {PF0, RF0, PP0, RP0, PS0, RS0, PL0, RL0, Op, RO0, PD0, Oth0};
            {'distinct', strict} ->
                {PF0, RF0, PP0, RP0, PS0, RS0, PL0, RL0, PO0, RO0, true, Oth0};
            _ ->
                {PF0, RF0, PP0, RP0, PS0, RS0, PL0, RL0, PO0, RO0, PD0, [Op | Oth0]}
        end
    end, {[], [], [], [], [], [], none, [], none, [], false, []}, Ops),
    {lists:reverse(PF), lists:reverse(RF), PP, lists:reverse(RP), PS, lists:reverse(RS),
     PL, RL, PO, RO, PD, lists:reverse(Oth)}.

-spec is_col_name(binary() | charlist() | atom()) -> boolean().
is_col_name(C) when is_binary(C); is_list(C); is_atom(C) ->
    case validate_ident(C) of {ok, _} -> true; _ -> false end;
is_col_name(_) -> false.

-spec is_sql_pred(tuple() | atom()) -> boolean().
is_sql_pred({Op, Col, _}) when Op in [eq, neq, gt, gte, lt, lte] -> is_col_name(Col);
is_sql_pred({Op, Col}) when Op in [is_null, is_not_null] -> is_col_name(Col);
is_sql_pred({'in', Col, Vals}) when is_list(Vals) -> is_col_name(Col);
is_sql_pred({'and', Cs}) when is_list(Cs), Cs !== [] -> lists:all(fun is_sql_pred/1, Cs);
is_sql_pred(_) -> false.

-spec build_select(dialect(), kylix_query_provider:logical_plan(), boolean(), boolean()) -> {ok, binary(), kylix_query_provider:logical_plan()} | {error, db_error()}.
build_select(_Dialect, _Proj, Distinct, true) ->
    %% Keep all columns when residual local filters need fields not yet projected
    Prefix = Distinct ? <<"SELECT DISTINCT *">> : <<"SELECT *">>,
    {ok, Prefix, []};
build_select(_Dialect, [], Distinct, false) ->
    Prefix = Distinct ? <<"SELECT DISTINCT *">> : <<"SELECT *">>,
    {ok, Prefix, []};
build_select(Dialect, [{'project', Cols} = Op], Distinct, false) ->
    case quote_all(Dialect, Cols, []) of
        {ok, QCols} ->
            Prefix = Distinct ? <<"SELECT DISTINCT ">> : <<"SELECT ">>,
            {ok, iolist_to_binary([Prefix, lists:join(<<", ">>, QCols)]), [Op]};
        {error, _} = Err -> Err
    end.

-spec quote_all(dialect(), [binary() | charlist() | atom()], [binary()]) -> {ok, [binary()]} | {error, db_error()}.
quote_all(_Dialect, [], Acc) -> {ok, lists:reverse(Acc)};
quote_all(Dialect, [C | Rest], Acc) ->
    case quote_ident(Dialect, C) of
        {ok, QC} -> quote_all(Dialect, Rest, [QC | Acc]);
        {error, _} = Err -> Err
    end.

-spec build_where(dialect(), kylix_query_provider:logical_plan(), pos_integer(), [binary()], [db_param()]) -> {ok, binary(), [db_param()], pos_integer()} | {error, db_error()}.
build_where(_Dialect, [], Idx, [], Params) ->
    {ok, <<>>, Params, Idx};
build_where(_Dialect, [], Idx, Clauses, Params) ->
    {ok, iolist_to_binary([<<" WHERE ">>, lists:join(<<" AND ">>, lists:reverse(Clauses))]), Params, Idx};
build_where(Dialect, [{'filter', Pred} | Rest], Idx, Clauses, Params) ->
    case compile_pred(Dialect, Pred, Idx, Params) of
        {ok, Sql, NextIdx, NextParams} ->
            build_where(Dialect, Rest, NextIdx, [Sql | Clauses], NextParams);
        {error, _} = Err -> Err
    end.

-spec compile_pred(dialect(), tuple(), pos_integer(), [db_param()]) -> {ok, binary(), pos_integer(), [db_param()]} | {error, db_error()}.
compile_pred(Dialect, {'and', Cs}, Idx, Params) ->
    compile_and(Dialect, Cs, Idx, [], Params);
compile_pred(Dialect, {is_null, Col}, Idx, Params) ->
    case quote_ident(Dialect, Col) of
        {ok, QC} -> {ok, <<QC/binary, " IS NULL">>, Idx, Params};
        Err -> Err
    end;
compile_pred(Dialect, {is_not_null, Col}, Idx, Params) ->
    case quote_ident(Dialect, Col) of
        {ok, QC} -> {ok, <<QC/binary, " IS NOT NULL">>, Idx, Params};
        Err -> Err
    end;
compile_pred(Dialect, {'in', Col, []}, Idx, Params) ->
    case quote_ident(Dialect, Col) of
        {ok, _} -> {ok, <<"1 = 0">>, Idx, Params};
        Err -> Err
    end;
compile_pred(Dialect, {'in', Col, Vals}, Idx, Params) ->
    case quote_ident(Dialect, Col) of
        {ok, QC} ->
            {Phs, NextIdx, NextParams} = lists:foldl(fun(V, {PA, I, VA}) ->
                {[placeholder(Dialect, I) | PA], I + 1, [V | VA]}
            end, {[], Idx, Params}, Vals),
            Sql = iolist_to_binary([QC, <<" IN (">>, lists:join(<<", ">>, lists:reverse(Phs)), <<")">>]),
            {ok, Sql, NextIdx, NextParams};
        Err -> Err
    end;
compile_pred(Dialect, {Op, Col, Val}, Idx, Params) ->
    case quote_ident(Dialect, Col) of
        {ok, QC} ->
            OpSql = case Op of
                eq -> <<"=">>;
                neq -> <<"<>">>;
                gt -> <<">">>;
                gte -> <<">=">>;
                lt -> <<"<">>;
                lte -> <<"<=">>
            end,
            Ph = placeholder(Dialect, Idx),
            {ok, iolist_to_binary([QC, <<" ">>, OpSql, <<" ">>, Ph]), Idx + 1, [Val | Params]};
        Err -> Err
    end.

-spec compile_and(dialect(), [tuple()], pos_integer(), [binary()], [db_param()]) -> {ok, binary(), pos_integer(), [db_param()]} | {error, db_error()}.
compile_and(_Dialect, [], Idx, Acc, Params) ->
    {ok, iolist_to_binary(lists:join(<<" AND ">>, lists:reverse(Acc))), Idx, Params};
compile_and(Dialect, [C | Rest], Idx, Acc, Params) ->
    case compile_pred(Dialect, C, Idx, Params) of
        {ok, Sql, NextIdx, NextParams} -> compile_and(Dialect, Rest, NextIdx, [Sql | Acc], NextParams);
        Err -> Err
    end.

-spec build_order(dialect(), kylix_query_provider:logical_plan()) -> {ok, binary()} | {error, db_error()}.
build_order(_Dialect, []) -> {ok, <<>>};
build_order(Dialect, [{'sort', Keys}]) ->
    case build_order_items(Dialect, Keys, []) of
        {ok, Items} -> {ok, iolist_to_binary([<<" ORDER BY ">>, lists:join(<<", ">>, Items)])};
        Err -> Err
    end.

-spec build_order_items(dialect(), [{binary() | charlist() | atom(), asc | desc}], [binary()]) -> {ok, [binary()]} | {error, db_error()}.
build_order_items(_Dialect, [], Acc) -> {ok, lists:reverse(Acc)};
build_order_items(Dialect, [{Col, Dir} | Rest], Acc) ->
    case quote_ident(Dialect, Col) of
        {ok, QC} ->
            DirBin = Dir === desc ? <<"DESC">> : <<"ASC">>,
            build_order_items(Dialect, Rest, [<<QC/binary, " ", DirBin/binary>> | Acc]);
        Err -> Err
    end.

-spec build_limit(dialect(), none | {'limit', non_neg_integer()}, pos_integer(), [db_param()]) -> {binary(), [db_param()], pos_integer()}.
build_limit(_Dialect, none, Idx, Params) -> {<<>>, Params, Idx};
build_limit(Dialect, {'limit', N}, Idx, Params) ->
    Ph = placeholder(Dialect, Idx),
    {<<" LIMIT ", Ph/binary>>, [N | Params], Idx + 1}.

-spec build_offset(dialect(), none | {'offset', non_neg_integer()}, pos_integer(), [db_param()]) -> {binary(), [db_param()], pos_integer()}.
build_offset(_Dialect, none, Idx, Params) -> {<<>>, Params, Idx};
build_offset(Dialect, {'offset', N}, Idx, Params) ->
    Ph = placeholder(Dialect, Idx),
    {<<" OFFSET ", Ph/binary>>, [N | Params], Idx + 1}.

-spec placeholder(dialect(), pos_integer()) -> binary().
placeholder(postgres, N) -> ~f"${{N}}";
placeholder(_, _N) -> <<"?">>.

%% --- Internal SQL execution primitives (private infrastructure; never exported) & transactions ---

-spec raw_query(conn(), binary() | charlist(), [db_param()]) -> {ok, [map()]} | {error, db_error()}.
raw_query(Conn, Sql, Params) when is_map(Conn), is_list(Params) ->
    SqlBin = (to_bin(Sql)).trim(),
    case SqlBin of
        <<>> -> {error, empty_sql};
        _ -> invoke_adapter(Conn, query, {SqlBin, Params})
    end.

-spec raw_exec(conn(), binary() | charlist(), [db_param()]) -> {ok, map()} | {error, db_error()}.
raw_exec(Conn, Sql, Params) when is_map(Conn), is_list(Params) ->
    SqlBin = string:trim(to_bin(Sql)),
    case SqlBin of
        <<>> -> {error, empty_sql};
        _ -> invoke_adapter(Conn, exec, {SqlBin, Params})
    end.

-spec transaction(conn(), fun((conn()) -> R)) -> {ok, R} | {error, db_error()} when R :: term().
transaction(Conn, Fun) when is_map(Conn), is_function(Fun, 1) ->
    case invoke_adapter(Conn, begin_tx, #{}) of
        {ok, TxState} ->
            TxConn = Conn#{state => TxState},
            try Fun(TxConn) of
                {error, Why} ->
                    _ = invoke_adapter(TxConn, rollback, #{reason => {error_return, Why}}),
                    {error, {tx_rolled_back, error, Why}};
                Res ->
                    case invoke_adapter(TxConn, commit, #{}) of
                        ok -> {ok, Res};
                        {ok, _} -> {ok, Res};
                        {error, CommitErr} ->
                            _ = invoke_adapter(TxConn, rollback, #{reason => {commit_failed, CommitErr}}),
                            {error, {commit_failed, CommitErr}}
                    end
            catch
                Class:Reason ->
                    _ = invoke_adapter(TxConn, rollback, #{reason => {Class, Reason}}),
                    {error, {tx_rolled_back, Class, Reason}}
            end;
        {error, _} = Err -> Err
    end.

-spec invoke_adapter_opt(conn(), atom(), map() | tuple()) -> ok | {ok, {hit, map()} | map() | binary() | atom() | non_neg_integer()} | {error, db_error()}.
invoke_adapter_opt(Conn, Op, Payload) ->
    try invoke_adapter(Conn, Op, Payload)
    catch
        error:{case_clause, Op} -> {error, unsupported_op};
        error:function_clause -> {error, unsupported_op}
    end.

-spec invoke_adapter(conn(), atom(), map() | tuple()) -> ok | {ok, {hit, map()} | map() | [map()] | binary() | atom() | non_neg_integer()} | {ok, [map()], boolean()} | {error, db_error()}.
invoke_adapter(Conn, Op, Payload) ->
    case Conn.adapter of
        Fn when is_function(Fn, 3) -> Fn(Conn, Op, Payload);
        Mod when is_atom(Mod) -> Mod:db_exec(Conn, Op, Payload)
    end.

%% --- kylix_query_provider callbacks ---

-spec describe(kylix_query_provider:source_descriptor(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:source_metadata()}.
describe(Src, _Context) ->
    {table, Conn, Table, _Opts} = kylix_query_provider:args_of(Src),
    {ok, #{
        name => Table,
        schema => Src.schema,
        bounded => finite,
        replayable => replayable,
        ordering => unordered,
        estimated_cardinality => unknown,
        remote => true,
        dialect => Conn.dialect
    }}.

-spec capabilities(kylix_query_provider:source_metadata()) -> kylix_query_provider:capabilities().
capabilities(_Meta) ->
    (kylix_query_provider:default_capabilities())#{
        filter => true,
        project => true,
        sort => true,
        distinct => true,
        offset => true,
        limit => true
    }.

-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:physical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}
    | {error, db_error()}.
plan(Src, LogicalOps, _Context) ->
    {table, Conn, Table, _Opts} = kylix_query_provider:args_of(Src),
    case compile_sql(Conn.dialect, Table, LogicalOps) of
        {ok, SqlPlan} ->
            {ok, {sql_exec, Conn, SqlPlan}, SqlPlan.residual,
             #{ordered => lists:any(fun({'sort', _}) -> true; (_) -> false end, SqlPlan.pushed),
               distinct => lists:any(fun({'distinct', _}) -> true; (_) -> false end, SqlPlan.pushed),
               bounded => lists:any(fun({'limit', _}) -> true; (_) -> false end, SqlPlan.pushed)}};
        {error, _} = Err -> Err
    end.

-spec execute(kylix_query_provider:physical_plan(), [db_param()], kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()} | {error, db_error()}.
execute({sql_exec, Conn, SqlPlan}, _BoundParams, _Ctx) ->
    {ok, [{?MODULE, {cursor, Conn, SqlPlan.sql, SqlPlan.params}}]};
execute(#{'__type__' := kylix_query_source} = Src, _BoundParams, _Ctx) ->
    {table, Conn, Table, _Opts} = kylix_query_provider:args_of(Src),
    case compile_sql(Conn.dialect, Table, []) of
        {ok, SqlPlan} -> {ok, [{?MODULE, {cursor, Conn, SqlPlan.sql, SqlPlan.params}}]};
        {error, _} = Err -> Err
    end.

%% --- kylix_stream callbacks (incremental cursor delivery with opaque cursor_id and close hook) ---

-record state {
    conn: map = #{},
    cursor_id: term = none,
    batch_size: pos_integer = 64,
    rows: [map] | none = none,
    eof: boolean = false,
    sql: binary = <<>>,
    params: [term] = []
}.

-spec open(map() | tuple()) -> {ok, #state{}} | {error, db_error()}.
open({cursor, Conn, Sql, Params}) ->
    BatchSize = maps:get(batch_size, Conn?.policy ?? #{}, 64),
    case invoke_adapter_opt(Conn, open_cursor, #{sql => Sql, params => Params, batch_size => BatchSize}) of
        {ok, CursorId} ->
            {ok, #state{conn = Conn, cursor_id = CursorId, batch_size = BatchSize, rows = [], eof = false, sql = Sql, params = Params}};
        {error, unsupported_op} ->
            {ok, #state{conn = Conn, cursor_id = none, batch_size = BatchSize, rows = none, eof = false, sql = Sql, params = Params}};
        {error, _} = Err -> Err
    end.

-spec pull(#state{}) -> kylix_stream:answer().
pull(#state{cursor_id = Cid, rows = [Row | Rest]} = S) when Cid =/= none ->
    {items, [Row], S#state{rows = Rest}};
pull(#state{cursor_id = Cid, rows = [], eof = true}) when Cid =/= none ->
    done;
pull(#state{cursor_id = Cid, rows = [], eof = false, conn = Conn, batch_size = BS} = S) when Cid =/= none ->
    case invoke_adapter(Conn, fetch_cursor, #{cursor_id => Cid, batch_size => BS}) of
        {ok, [], true} -> done;
        {ok, [First | Rest], Eof} -> {items, [First], S#state{rows = Rest, eof = Eof}};
        {ok, []} -> done;
        {ok, [First | Rest]} -> {items, [First], S#state{rows = Rest, eof = false}};
        {error, _} = Err -> Err
    end;
pull(#state{rows = none, conn = Conn, sql = Sql, params = Params} = S) ->
    case raw_query(Conn, Sql, Params) of
        {ok, []} -> done;
        {ok, [First | Rest]} -> {items, [First], S#state{rows = Rest}};
        {error, _} = Err -> Err
    end;
pull(#state{rows = []}) ->
    done;
pull(#state{rows = [Row | Rest]} = S) ->
    {items, [Row], S#state{rows = Rest}}.

-spec message(db_param(), #state{}) -> ignore.
message(_, _) -> ignore.

-spec close(#state{}) -> ok.
close(#state{conn = Conn, cursor_id = Cid}) ->
    Payload = Cid === none ? #{} : #{cursor_id => Cid},
    _ = invoke_adapter(Conn, close_cursor, Payload),
    ok.

-spec to_bin(atom() | binary() | charlist()) -> binary().
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).


%% ===================================================================
%% Kylix SQL (-sql) — prepare, lazy cache, dialect compile & materialization (#236)
%% ===================================================================

-spec query(conn(), sql_query(Row, #{}) | prepared_sql(Row, #{})) -> {ok, [Row]} | {error, db_error()}.
query(Conn, DescOrPrep) ->
    query(Conn, DescOrPrep, #{}).

-spec query(conn(), sql_query(Row, Params) | prepared_sql(Row, Params), Params) -> {ok, [Row]} | {error, db_error()}.
query(Conn, #{'__type__' := kylix_prepared_sql, descriptor := Desc}, Params) ->
    run_query(Conn, Desc, Params);
query(Conn, Desc, Params) ->
    run_query(Conn, Desc, Params).

%% The contract of query/3 has no commands, and a call that the compiler did not see may bring one.
-spec run_query(conn(), map(), map()) -> {ok, [Row]} | {error, db_error()} when Row :: term().
run_query(_Conn, #{'__type__' := kylix_sql_descriptor, result_mode := command, name := Name}, _Params) ->
    {error, {invalid_descriptor_for_query, Name}};
run_query(Conn, #{'__type__' := kylix_sql_descriptor} = Desc, Params) when is_map(Conn), is_map(Params) ->
    case is_valid_descriptor(Desc) of
        false -> {error, {invalid_sql_descriptor, Desc}};
        true ->
            Dialect = Conn.dialect,
            case check_dialect_capabilities(Dialect, Desc) of
                {error, _} = Err -> Err;
                ok ->
                    case compile_descriptor(Dialect, Desc, Params) of
                        {error, _} = Err -> Err;
                        {ok, SqlBin, BoundParams} ->
                            case ensure_prepared(Conn, Desc, SqlBin) of
                                {error, _} = Err -> Err;
                                {ok, Prep} ->
                                    case raw_query(Conn, SqlBin, BoundParams) of
                                        {error, _} = Err -> Err;
                                        {ok, RawRows} -> materialize_rows(Desc, Prep, RawRows)
                                    end
                            end
                    end
            end
    end;
run_query(_Conn, Other, _Params) ->
    {error, {invalid_sql_descriptor, Other}}.

-spec exec(conn(), sql_command(#{}) | prepared_sql(map(), #{})) -> {ok, exec_result()} | {error, db_error()}.
exec(Conn, DescOrPrep) ->
    exec(Conn, DescOrPrep, #{}).

-spec exec(conn(), sql_command(Params) | prepared_sql(map(), Params), Params) -> {ok, exec_result()} | {error, db_error()}.
exec(Conn, #{'__type__' := kylix_prepared_sql, descriptor := Desc}, Params) ->
    exec(Conn, Desc, Params);
exec(_Conn, #{'__type__' := kylix_sql_descriptor, result_mode := Mode, name := Name}, _Params) when Mode === map; Mode === record ->
    {error, {invalid_descriptor_for_exec, Name}};
exec(Conn, #{'__type__' := kylix_sql_descriptor} = Desc, Params) when is_map(Conn), is_map(Params) ->
    case is_valid_descriptor(Desc) of
        false -> {error, {invalid_sql_descriptor, Desc}};
        true ->
            Dialect = Conn.dialect,
            case compile_descriptor(Dialect, Desc, Params) of
                {error, _} = Err -> Err;
                {ok, SqlBin, BoundParams} ->
                    case raw_exec(Conn, SqlBin, BoundParams) of
                        {error, _} = Err -> Err;
                        {ok, Res} ->
                            case Desc.effect of
                                schema -> _ = invoke_adapter_opt(Conn, cache_clear, #{}), ok;
                                _ -> ok
                            end,
                            {ok, normalize_exec_result(Res)}
                    end
            end
    end;
exec(_Conn, Other, _Params) ->
    {error, {invalid_sql_descriptor, Other}}.

-spec prepare(conn(), sql_query(Row, Params) | sql_command(Params)) -> {ok, prepared_sql(Row, Params)} | {error, db_error()}.
prepare(Conn, #{'__type__' := kylix_sql_descriptor} = Desc) when is_map(Conn) ->
    case is_valid_descriptor(Desc) of
        false -> {error, {invalid_sql_descriptor, Desc}};
        true ->
            Dialect = Conn.dialect,
            case check_dialect_capabilities(Dialect, Desc) of
                {error, _} = Err -> Err;
                ok ->
                    SqlBin = compile_sql_template(Dialect, Desc.sql_parts),
                    do_prepare(Conn, Desc, SqlBin)
            end
    end;
prepare(_Conn, Other) ->
    {error, {invalid_sql_descriptor, Other}}.

-spec is_valid_descriptor(map()) -> boolean().
is_valid_descriptor(#{
    '__type__' := kylix_sql_descriptor,
    id := {Mod, Name, _Hash},
    module := Mod,
    name := Name,
    kind := Kind,
    effect := Effect,
    result_mode := Mode,
    params := Params,
    sql_parts := Parts
}) when is_atom(Mod), is_atom(Name),
        Kind in [select, insert, update, delete, ddl],
        Effect in [read, write, schema],
        Mode in [map, record, command],
        is_list(Params), is_list(Parts), Parts !== [] ->
    lists:all(fun is_atom/1, Params) andalso lists:all(fun is_valid_sql_part/1, Parts);
is_valid_descriptor(_) ->
    false.

-spec is_valid_sql_part(T) -> boolean() when T :: term().
is_valid_sql_part(B) when is_binary(B) -> true;
is_valid_sql_part({param, A}) when is_atom(A) -> true;
is_valid_sql_part(_) -> false.

-spec resolved_type(prepared_sql(_Row, _Params)) -> [resolved_col()].
resolved_type(#{'__type__' := kylix_prepared_sql, columns := Cols}) ->
    Cols.

-spec check_dialect_capabilities(dialect(), map()) -> ok | {error, db_error()}.
check_dialect_capabilities(Dialect, #{has_returning := true}) when Dialect === mysql; Dialect === odbc ->
    {error, {unsupported_dialect_feature, Dialect, returning}};
check_dialect_capabilities(_Dialect, _Desc) ->
    ok.

%% --- Parameter validation & dialect compilation (never interpolates values) ---

-spec compile_descriptor(dialect(), map(), map()) -> {ok, binary(), [db_param()]} | {error, db_error()}.
compile_descriptor(Dialect, #{params := ExpectedParams, sql_parts := Parts}, ParamsMap) when is_map(ParamsMap) ->
    case validate_param_keys(ExpectedParams, ParamsMap) of
        {error, _} = Err -> Err;
        ok ->
            case Dialect of
                postgres -> compile_parts_pg(Parts, ParamsMap, #{}, 1, [], []);
                _ -> compile_parts_qmark(Parts, ParamsMap, [], [])
            end
    end.

-spec validate_param_keys([atom()], map()) -> ok | {error, db_error()}.
validate_param_keys(Expected, ParamsMap) ->
    Missing = [K || K <- Expected, not maps:is_key(K, ParamsMap)],
    case Missing of
        [M | _] -> {error, {missing_sql_param, M}};
        [] ->
            Extra = [K || K <- maps:keys(ParamsMap), not lists:member(K, Expected)],
            case Extra of
                [E | _] -> {error, {unexpected_sql_param, E}};
                [] -> validate_param_values(maps:to_list(ParamsMap))
            end
    end.

-spec validate_param_values([{atom(), db_param()}]) -> ok | {error, db_error()}.
validate_param_values([]) -> ok;
validate_param_values([{K, V} | Rest]) ->
    case is_valid_sql_param(V) of
        true -> validate_param_values(Rest);
        false -> {error, {invalid_sql_param_type, K, V}}
    end.

-spec is_valid_sql_param(db_param()) -> boolean().
is_valid_sql_param(V) when is_integer(V); is_float(V); is_binary(V); is_boolean(V) -> true;
is_valid_sql_param(null) -> true;
is_valid_sql_param(undefined) -> true;
is_valid_sql_param(V) when is_atom(V) -> true;
is_valid_sql_param(_) -> false.

-spec compile_parts_qmark([binary() | {param, atom()}], map(), [binary()], [db_param()]) -> {ok, binary(), [db_param()]}.
compile_parts_qmark([], _Params, SqlAcc, ValAcc) ->
    {ok, iolist_to_binary(lists:reverse(SqlAcc)), lists:reverse(ValAcc)};
compile_parts_qmark([{param, Name} | Rest], Params, SqlAcc, ValAcc) ->
    Val = maps:get(Name, Params),
    compile_parts_qmark(Rest, Params, [<<"?">> | SqlAcc], [Val | ValAcc]);
compile_parts_qmark([Chunk | Rest], Params, SqlAcc, ValAcc) ->
    compile_parts_qmark(Rest, Params, [Chunk | SqlAcc], ValAcc).

-spec compile_parts_pg([binary() | {param, atom()}], map(), #{atom() => pos_integer()}, pos_integer(), [binary()], [db_param()]) -> {ok, binary(), [db_param()]}.
compile_parts_pg([], _Params, _IdxMap, _NextIdx, SqlAcc, ValAcc) ->
    {ok, iolist_to_binary(lists:reverse(SqlAcc)), lists:reverse(ValAcc)};
compile_parts_pg([{param, Name} | Rest], Params, IdxMap, NextIdx, SqlAcc, ValAcc) ->
    case maps:find(Name, IdxMap) of
        {ok, Idx} ->
            Ph = ~f"${{Idx}}",
            compile_parts_pg(Rest, Params, IdxMap, NextIdx, [Ph | SqlAcc], ValAcc);
        error ->
            Ph = ~f"${{NextIdx}}",
            Val = maps:get(Name, Params),
            compile_parts_pg(Rest, Params, IdxMap#{Name => NextIdx}, NextIdx + 1, [Ph | SqlAcc], [Val | ValAcc])
    end;
compile_parts_pg([Chunk | Rest], Params, IdxMap, NextIdx, SqlAcc, ValAcc) ->
    compile_parts_pg(Rest, Params, IdxMap, NextIdx, [Chunk | SqlAcc], ValAcc).

-spec compile_sql_template(dialect(), [binary() | {param, atom()}]) -> binary().
compile_sql_template(postgres, Parts) ->
    {SqlBin, _, _} = lists:foldl(fun
        ({param, Name}, {Acc, IdxMap, NextIdx}) ->
            case maps:find(Name, IdxMap) of
                {ok, Idx} -> {[~f"${{Idx}}" | Acc], IdxMap, NextIdx};
                error -> {[~f"${{NextIdx}}" | Acc], IdxMap#{Name => NextIdx}, NextIdx + 1}
            end;
        (Chunk, {Acc, IdxMap, NextIdx}) ->
            {[Chunk | Acc], IdxMap, NextIdx}
    end, {[], #{}, 1}, Parts),
    iolist_to_binary(lists:reverse(SqlBin));
compile_sql_template(_Dialect, Parts) ->
    iolist_to_binary([case P of {param, _} -> <<"?">>; Chunk -> Chunk end || P <- Parts]).

%% --- Lazy prepare, per-connection cache & schema drift detection ---

-spec ensure_prepared(conn(), map(), binary()) -> {ok, map()} | {error, db_error()}.
ensure_prepared(Conn, #{id := DescId} = Desc, SqlBin) ->
    CacheKey = {DescId, Conn.dialect},
    case invoke_adapter_opt(Conn, cache_get, #{key => CacheKey}) of
        {ok, {hit, #{schema_version := CachedVer} = CachedPrep}} ->
            case invoke_adapter_opt(Conn, schema_version, #{}) of
                {ok, CurVer} when CurVer === CachedVer ->
                    {ok, CachedPrep};
                {ok, _ChangedVer} ->
                    _ = invoke_adapter_opt(Conn, cache_clear, #{}),
                    do_prepare(Conn, Desc, SqlBin);
                {error, unsupported_op} ->
                    {ok, CachedPrep};
                {error, _} = Err -> Err
            end;
        _ ->
            do_prepare(Conn, Desc, SqlBin)
    end.

-spec do_prepare(conn(), map(), binary()) -> {ok, map()} | {error, db_error()}.
do_prepare(Conn, #{id := DescId, projections := Projs} = Desc, SqlBin) ->
    Dialect = Conn.dialect,
    case invoke_adapter_opt(Conn, prepare, #{sql => SqlBin}) of
        {ok, #{columns := RawCols, param_count := PCount, schema_version := SVer}} ->
            case resolve_columns(Projs, RawCols, Desc) of
                {error, _} = Err -> Err;
                {ok, ResolvedCols} ->
                    Prep = #{
                        '__type__' => kylix_prepared_sql,
                        descriptor => Desc,
                        dialect => Dialect,
                        sql => SqlBin,
                        schema_version => SVer,
                        columns => ResolvedCols,
                        param_count => PCount
                    },
                    _ = invoke_adapter_opt(Conn, cache_put, #{key => {DescId, Dialect}, value => Prep}),
                    {ok, Prep}
            end;
        {error, unsupported_op} ->
            ResolvedCols = [#{
                name => P.name,
                sql_name => P.sql_name,
                decl_type => <<>>,
                resolved_type => P.static_type === pending ? unknown : P.static_type,
                nullable => P.nullable
            } || P <- Projs],
            {ok, #{
                '__type__' => kylix_prepared_sql,
                descriptor => Desc,
                dialect => Dialect,
                sql => SqlBin,
                schema_version => 0,
                columns => ResolvedCols,
                param_count => length(Desc.params)
            }};
        {error, _} = Err -> Err
    end.

-spec resolve_columns([sql_proj_meta()], [map()], map()) -> {ok, [resolved_col()]} | {error, db_error()}.
resolve_columns([], _RawCols, _Desc) ->
    {ok, []};
resolve_columns(Projs, RawCols, #{name := Name}) when length(Projs) !== length(RawCols) ->
    {error, {schema_mismatch, Name, column_count_mismatch, length(Projs), length(RawCols)}};
resolve_columns(Projs, RawCols, #{name := Name}) ->
    resolve_columns_pair(Projs, RawCols, Name, []).

-spec resolve_columns_pair([sql_proj_meta()], [map()], atom(), [resolved_col()]) -> {ok, [resolved_col()]} | {error, db_error()}.
resolve_columns_pair([], [], _Name, Acc) ->
    {ok, lists:reverse(Acc)};
resolve_columns_pair([Proj | PRest], [RCol | RRest], Name, Acc) ->
    ExpectedLower = unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(Proj.sql_name))),
    ActualName = maps:get(<<"name">>, RCol, <<>>),
    ActualLower = unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(ActualName))),
    case ExpectedLower === ActualLower of
        false ->
            {error, {schema_mismatch, Name, column_name_mismatch, Proj.sql_name, ActualName}};
        true ->
            DeclBin = maps:get(<<"decl_type">>, RCol, <<>>),
            DbNull = maps:get(<<"nullable">>, RCol, null),
            ResolvedT = case Proj.static_type of
                pending -> parse_sql_decl_type(DeclBin);
                ST -> ST
            end,
            Nullable = case Proj.nullable of
                true -> true;
                false -> false;
                unknown ->
                    case DbNull of
                        true -> true;
                        false -> false;
                        _ -> unknown
                    end
            end,
            Col = #{
                name => Proj.name,
                sql_name => Proj.sql_name,
                decl_type => DeclBin,
                resolved_type => ResolvedT,
                nullable => Nullable
            },
            resolve_columns_pair(PRest, RRest, Name, [Col | Acc])
    end.

-spec parse_sql_decl_type(binary()) -> integer | float | string | binary | boolean | unknown.
parse_sql_decl_type(Bin) ->
    Upper = unicode:characters_to_binary(string:uppercase(unicode:characters_to_list(Bin))),
    case Upper of
        <<>> -> unknown;
        <<"NULL">> -> unknown;
        _ ->
            case binary:match(Upper, [<<"INT">>]) of
                nomatch ->
                    case binary:match(Upper, [<<"CHAR">>, <<"CLOB">>, <<"TEXT">>]) of
                        nomatch ->
                            case binary:match(Upper, [<<"BLOB">>]) of
                                nomatch ->
                                    case binary:match(Upper, [<<"REAL">>, <<"FLOA">>, <<"DOUB">>, <<"NUM">>, <<"DEC">>]) of
                                        nomatch ->
                                            case binary:match(Upper, [<<"BOOL">>]) of
                                                nomatch -> unknown;
                                                _ -> boolean
                                            end;
                                        _ -> float
                                    end;
                                _ -> binary
                            end;
                        _ -> string
                    end;
                _ -> integer
            end
    end.

%% --- Row materialization & runtime type validation (zero dynamic atoms) ---

-spec materialize_rows(map(), map(), [map()]) -> {ok, [map() | tuple()]} | {error, db_error()}.
materialize_rows(Desc, Prep, RawRows) ->
    materialize_rows_loop(Desc, Prep.columns, RawRows, []).

-spec materialize_rows_loop(map(), [resolved_col()], [map()], [map() | tuple()]) -> {ok, [map() | tuple()]} | {error, db_error()}.
materialize_rows_loop(_Desc, _Cols, [], Acc) ->
    {ok, lists:reverse(Acc)};
materialize_rows_loop(Desc, Cols, [RawRow | Rest], Acc) ->
    case materialize_one_map(Cols, RawRow, Desc, #{}) of
        {error, _} = Err -> Err;
        {ok, RowMap} ->
            case Desc.result_mode of
                map ->
                    materialize_rows_loop(Desc, Cols, Rest, [RowMap | Acc]);
                record ->
                    case validate_record_row(Desc, RowMap) of
                        {error, _} = Err -> Err;
                        ok ->
                            Builder = maps:get(record_builder, Desc),
                            try Builder(RowMap) of
                                Rec -> materialize_rows_loop(Desc, Cols, Rest, [Rec | Acc])
                            catch
                                _:Reason -> {error, {record_materialization_failed, Desc.target_record, Reason}}
                            end
                    end
            end
    end.

-spec materialize_one_map([resolved_col()], map(), map(), map()) -> {ok, map()} | {error, db_error()}.
materialize_one_map([], _RawRow, _Desc, Acc) ->
    {ok, Acc};
materialize_one_map([#{name := AtomKey, sql_name := SqlKey, resolved_type := RT, nullable := Nullable} | Rest], RawRow, Desc, Acc) ->
    case find_raw_col(SqlKey, AtomKey, RawRow) of
        error ->
            {error, {missing_result_column, Desc.name, SqlKey}};
        {ok, Val} ->
            case check_sql_value(Val, RT, Nullable) of
                ok -> materialize_one_map(Rest, RawRow, Desc, Acc#{AtomKey => Val});
                {error, Reason} -> {error, {column_type_mismatch, Desc.name, AtomKey, Reason}}
            end
    end.

-spec find_raw_col(binary(), atom(), map()) -> {ok, sql_value()} | error.
find_raw_col(SqlKey, AtomKey, RawRow) ->
    case maps:find(SqlKey, RawRow) of
        {ok, V} -> {ok, V};
        error ->
            case maps:find(AtomKey, RawRow) of
                {ok, V} -> {ok, V};
                error ->
                    Lower = unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(SqlKey))),
                    find_raw_col_ci(maps:to_list(RawRow), Lower)
            end
    end.

-spec find_raw_col_ci([{binary() | atom(), sql_value()}], binary()) -> {ok, sql_value()} | error.
find_raw_col_ci([], _Lower) -> error;
find_raw_col_ci([{K, V} | Rest], Lower) ->
    KLower = unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(to_bin(K)))),
    case KLower === Lower of
        true -> {ok, V};
        false -> find_raw_col_ci(Rest, Lower)
    end.

-spec check_sql_value(sql_value(), atom(), true | false | unknown) -> ok | {error, tuple()}.
check_sql_value(null, _RT, false) -> {error, {unexpected_null}};
check_sql_value(null, _RT, _) -> ok;
check_sql_value(V, unknown, _) ->
    is_valid_sql_param(V) ? ok : {error, {invalid_sql_value, V}};
check_sql_value(V, non_neg_integer, _) when is_integer(V), V >= 0 -> ok;
check_sql_value(V, integer, _) when is_integer(V) -> ok;
check_sql_value(V, float, _) when is_float(V); is_integer(V) -> ok;
check_sql_value(V, string, _) when is_binary(V) -> ok;
check_sql_value(V, binary, _) when is_binary(V) -> ok;
check_sql_value(V, boolean, _) when is_boolean(V); V === 0; V === 1 -> ok;
check_sql_value(V, Expected, _) -> {error, {expected, Expected, got, V}}.

-spec validate_record_row(map(), map()) -> ok | {error, db_error()}.
validate_record_row(#{target_record := RecName, record_info := #{types := RecTypes}}, RowMap) ->
    validate_record_fields(maps:to_list(RowMap), RecName, RecTypes);
validate_record_row(_, _) -> ok.

-spec validate_record_fields([{atom(), sql_value()}], atom(), #{atom() => binary()}) -> ok | {error, db_error()}.
validate_record_fields([], _RecName, _RecTypes) -> ok;
validate_record_fields([{Field, Val} | Rest], RecName, RecTypes) ->
    TypeSpec = maps:get(Field, RecTypes, <<"sql_value">>),
    case check_record_field_type(Val, TypeSpec) of
        ok -> validate_record_fields(Rest, RecName, RecTypes);
        {error, Why} -> {error, {record_field_type_mismatch, RecName, Field, Why}}
    end.

-spec check_record_field_type(sql_value(), binary()) -> ok | {error, tuple()}.
check_record_field_type(null, TypeSpec) ->
    case binary:match(TypeSpec, [<<"null">>, <<"undefined">>, <<"sql_value">>]) of
        nomatch -> {error, {expected, TypeSpec, got, null}};
        _ -> ok
    end;
check_record_field_type(V, TypeSpec) ->
    case binary:match(TypeSpec, [<<"sql_value">>, <<"term">>, <<"any">>]) of
        nomatch ->
            Matches = (is_integer(V) andalso (binary:match(TypeSpec, [<<"integer">>, <<"number">>, <<"pos_integer">>, <<"non_neg_integer">>, <<"neg_integer">>]) !== nomatch))
                orelse (is_float(V) andalso (binary:match(TypeSpec, [<<"float">>, <<"number">>]) !== nomatch))
                orelse (is_binary(V) andalso (binary:match(TypeSpec, [<<"string">>, <<"binary">>, <<"unicode">>]) !== nomatch))
                orelse (is_boolean(V) andalso (binary:match(TypeSpec, [<<"boolean">>]) !== nomatch)),
            case Matches of
                true ->
                    case binary:match(TypeSpec, [<<"pos_integer">>]) !== nomatch andalso is_integer(V) andalso V =< 0 of
                        true -> {error, {expected, TypeSpec, got, V}};
                        false ->
                            case binary:match(TypeSpec, [<<"non_neg_integer">>]) !== nomatch andalso is_integer(V) andalso V < 0 of
                                true -> {error, {expected, TypeSpec, got, V}};
                                false -> ok
                            end
                    end;
                false -> {error, {expected, TypeSpec, got, V}}
            end;
        _ -> ok
    end.

-spec normalize_exec_result(map()) -> exec_result().
normalize_exec_result(Res) when is_map(Res) ->
    Rows = maps:get(rows_affected, Res, maps:get(<<"rows_affected">>, Res, 0)),
    case maps:find(last_insert_rowid, Res) of
        {ok, Id} -> #{rows_affected => Rows, last_insert_rowid => Id};
        error ->
            case maps:find(<<"last_insert_rowid">>, Res) of
                {ok, Id} -> #{rows_affected => Rows, last_insert_rowid => Id};
                error -> #{rows_affected => Rows}
            end
    end.

%% ===================================================================
%% Typed Administrative & Diagnostic Operations (#239)
%% ===================================================================

%% Lightweight connection health check (portable across SQL dialects).
-spec ping(conn()) -> ok | {error, db_error()}.
ping(Conn) when is_map(Conn) ->
    case raw_query(Conn, <<"SELECT 1 AS ok">>, []) of
        {ok, [_ | _]} -> ok;
        {ok, []} -> {error, ping_failed};
        {error, _} = Err -> Err
    end.

%% SQLite integrity verification (`PRAGMA integrity_check`).
%% It reads the whole file: the time of a query is not enough for a large one, nor for its backup.
-spec patient(conn()) -> conn().
patient(#{state := #{timeout := _} = State} = Conn) -> Conn#{state => State#{timeout => infinity}};
patient(Conn) -> Conn.

-spec integrity_check(conn()) -> {ok, integrity_report()} | {error, db_error()}.
integrity_check(#{dialect := sqlite} = Conn) ->
    case raw_query(patient(Conn), <<"PRAGMA integrity_check">>, []) of
        {error, _} = Err -> Err;
        {ok, Rows} ->
            Details = [to_bin(maps:get(<<"integrity_check">>, R, <<"unknown">>)) || R <- Rows],
            Status = case Details of [First | _] -> First; [] -> <<"empty">> end,
            {ok, #{ok => Details =:= [<<"ok">>], status => Status, details => Details}}
    end;
integrity_check(#{dialect := Dialect}) ->
    {error, {unsupported_driver_feature, Dialect, integrity_check}}.

%% Consistent online SQLite backup: `VACUUM INTO ?` to a file beside the destination, integrity
%% verification and rename. An existing destination is kept, unless `overwrite => true`. SQLite only.
-spec backup(conn(), binary() | charlist()) -> {ok, backup_info()} | {error, db_error()}.
backup(Conn, DestPath) ->
    backup(Conn, DestPath, #{}).

-spec backup(conn(), binary() | charlist(), overwrite_opts()) -> {ok, backup_info()} | {error, db_error()}.
backup(#{dialect := sqlite} = Conn, DestPath, Opts) when is_map(Opts) ->
    Dest = (to_bin(DestPath)).trim(),
    Source = sqlite_path(Conn.url),
    case check_destination(Dest, Opts) of
        {error, _} = Err -> Err;
        ok ->
            case Source =/= memory andalso same_file(element(2, Source), Dest) of
                true -> {error, {backup_same_file, Dest}};
                false -> write_backup(Conn, Dest, stage_path(Dest))
            end
    end;
backup(#{dialect := Dialect}, _DestPath, _Opts) ->
    {error, {unsupported_driver_feature, Dialect, backup}}.

-spec write_backup(conn(), binary(), binary()) -> {ok, backup_info()} | {error, db_error()}.
write_backup(Conn, Dest, Stage) ->
    Done = case raw_exec(patient(Conn), <<"VACUUM INTO ?">>, [Stage]) of
        {error, _} = Err -> Err;
        {ok, _} ->
            case verify_sqlite_file(Stage) of
                {error, _} = Err -> Err;
                ok -> rename(Stage, Dest)
            end
    end,
    case Done of
        ok -> {ok, #{path => Dest, bytes => file_bytes(Dest), created_at => now_iso()}};
        {error, _} -> _ = file:delete(chars(Stage)), Done
    end.

%% Puts a verified backup in the place of a database that is closed. SQLite only.
%%
%% Close the connections to TargetPath before, and open them again after. An existing target is kept,
%% unless `overwrite => true`. The backup is copied beside the target, and the copy is verified and
%% renamed: in a failure the target is as it was. A target in WAL mode that another connection still
%% has open is refused with restore_target_in_use; in the other modes SQLite does not tell.
-spec restore(binary() | charlist(), binary() | charlist()) -> {ok, restore_info()} | {error, db_error()}.
restore(BackupPath, TargetPath) ->
    restore(BackupPath, TargetPath, #{}).

-spec restore(binary() | charlist(), binary() | charlist(), overwrite_opts()) -> {ok, restore_info()} | {error, db_error()}.
restore(BackupPath, TargetPath, Opts) when is_map(Opts) ->
    Backup = (to_bin(BackupPath)).trim(),
    Target = (to_bin(TargetPath)).trim(),
    IsMemory = Backup === <<":memory:">> orelse Target === <<":memory:">>,
    case not IsMemory andalso filelib:is_regular(chars(Backup)) of
        false when IsMemory -> {error, cannot_restore_memory_db};
        false -> {error, {backup_not_found, Backup}};
        true ->
            case same_file(Backup, Target) of
                true -> {error, {restore_same_file, Target}};
                false ->
                    case check_destination(Target, Opts) of
                        {error, _} = Err -> Err;
                        ok -> write_restore(Backup, Target, stage_path(Target))
                    end
            end
    end.

-spec write_restore(binary(), binary(), binary()) -> {ok, restore_info()} | {error, db_error()}.
write_restore(Backup, Target, Stage) ->
    Done = case file:copy(chars(Backup), chars(Stage)) of
        {error, CopyErr} -> {error, {copy_failed, CopyErr}};
        {ok, _} ->
            case verify_sqlite_file(Stage) of
                {error, _} = Err -> Err;
                ok ->
                    case release_target(Target) of
                        {error, _} = Err -> Err;
                        ok -> rename(Stage, Target)
                    end
            end
    end,
    case Done of
        ok -> {ok, #{source => Backup, target => Target, bytes => file_bytes(Target), restored_at => now_iso()}};
        {error, _} -> _ = file:delete(chars(Stage)), Done
    end.

%% Leaving the WAL mode takes a lock that nobody else may have, and puts the log into the file: after it,
%% no -wal of the old database is left for SQLite to apply to the new one.
-spec release_target(binary()) -> ok | {error, db_error()}.
release_target(Target) ->
    Wal = <<Target/binary, "-wal">>,
    case filelib:is_regular(chars(Target)) andalso filelib:is_regular(chars(Wal)) of
        false -> ok;
        true ->
            case connect(#datasource{url = sqlite_url(Target), sqlite = #{journal_mode => delete, busy_timeout => 1000}}) of
                {ok, Conn} -> _ = close_conn(Conn), ok;
                {error, Reason} ->
                    case is_locked(Reason) of
                        true -> {error, {restore_target_in_use, Target}};
                        false ->
                            %% A damaged database is what a restore is for: its log goes away with it.
                            _ = file:delete(chars(Wal)),
                            _ = file:delete(chars(<<Target/binary, "-shm">>)),
                            ok
                    end
            end
    end.

-spec is_locked(db_error()) -> boolean().
is_locked({db_error, Text}) when is_binary(Text) -> binary:match(Text, <<"locked">>) =/= nomatch;
is_locked(_) -> false.

%% SQLite takes an empty file for an empty database, and that is never a backup: the header is asked for.
-spec verify_sqlite_file(binary()) -> ok | {error, db_error()}.
verify_sqlite_file(Path) ->
    case has_sqlite_header(Path) of
        false -> {error, {invalid_backup, not_a_sqlite_database}};
        true ->
            case connect(#datasource{url = sqlite_url(Path), sqlite = #{journal_mode => delete}}) of
                {error, Reason} -> {error, {invalid_backup, Reason}};
                {ok, Conn} ->
                    defer close_conn(Conn),
                    case integrity_check(Conn) of
                        {ok, #{ok := true}} -> ok;
                        {ok, #{details := Details}} -> {error, {integrity_check_failed, Details}};
                        {error, Reason} -> {error, {invalid_backup, Reason}}
                    end
            end
    end.

-spec has_sqlite_header(binary()) -> boolean().
has_sqlite_header(Path) ->
    case file:open(chars(Path), [read, raw, binary]) of
        {error, _} -> false;
        {ok, File} ->
            defer file:close(File),
            file:read(File, 16) =:= {ok, <<"SQLite format 3", 0>>}
    end.

-spec check_destination(binary(), overwrite_opts()) -> ok | {error, db_error()}.
check_destination(Path, _Opts) when Path === <<>>; Path === <<":memory:">> ->
    {error, {invalid_database_path, Path}};
check_destination(Path, Opts) ->
    case maps:get(overwrite, Opts, false) of
        false ->
            case filelib:is_file(chars(Path)) of
                true -> {error, {destination_exists, Path}};
                false -> ensure_dir(Path)
            end;
        true -> ensure_dir(Path);
        Other -> {error, {invalid_db_option, overwrite, Other}}
    end.

-spec ensure_dir(binary()) -> ok | {error, db_error()}.
ensure_dir(Path) ->
    case filelib:ensure_dir(chars(Path)) of
        ok -> ok;
        {error, Reason} -> {error, {create_folder_failed, Path, Reason}}
    end.

%% By the number of the file, so that a link does not deceive it.
-spec same_file(binary(), binary()) -> boolean().
same_file(A, B) ->
    case {file:read_file_info(chars(A)), file:read_file_info(chars(B))} of
        {{ok, #file_info{major_device = Device, inode = Inode}}, {ok, #file_info{major_device = Device, inode = Inode}}} -> true;
        _ -> filename:absname(chars(A)) =:= filename:absname(chars(B))
    end.

%% In the same folder, so that the rename is one step.
-spec stage_path(binary()) -> binary().
stage_path(Path) ->
    <<Path/binary, ".", (list_to_binary(os:getpid()))/binary, "-", (integer_to_binary(erlang:unique_integer([positive])))/binary, ".tmp">>.

-spec rename(binary(), binary()) -> ok | {error, db_error()}.
rename(From, To) ->
    case file:rename(chars(From), chars(To)) of
        ok -> ok;
        {error, Reason} -> {error, {rename_failed, To, Reason}}
    end.

-spec file_bytes(binary()) -> non_neg_integer().
file_bytes(Path) -> filelib:file_size(chars(Path)).

-spec chars(binary()) -> charlist().
chars(Path) -> unicode:characters_to_list(Path).

%% Generic typed diagnostics (integrity, PRAGMAs, schema_version, file size, migration history).
-spec diagnose(conn()) -> {ok, db_diagnostics()} | {error, db_error()}.
diagnose(#{dialect := sqlite} = Conn) ->
    try
        Integrity = value(integrity_check(Conn)),
        {ok, #{
            dialect => sqlite,
            ok => Integrity.ok,
            integrity => Integrity.status,
            integrity_details => Integrity.details,
            foreign_keys => pragma(Conn, <<"PRAGMA foreign_keys">>) === 1,
            journal_mode => to_bin(pragma(Conn, <<"PRAGMA journal_mode">>)),
            busy_timeout => pragma(Conn, <<"PRAGMA busy_timeout">>),
            schema_version => pragma(Conn, <<"PRAGMA schema_version">>),
            file_bytes => case sqlite_path(Conn.url) of memory -> 0; {file, Path} -> file_bytes(Path) end,
            migrations => applied_migrations(Conn),
            checked_at => now_iso()
        }}
    catch
        throw:{diagnose_failed, Reason} -> {error, Reason}
    end;
diagnose(#{dialect := Dialect}) ->
    {error, {unsupported_driver_feature, Dialect, diagnose}}.

-spec value({ok, T} | {error, db_error()}) -> T when T :: term().
value({ok, Value}) -> Value;
value({error, Reason}) -> throw({diagnose_failed, Reason}).

%% The only value of the only row.
-spec pragma(conn(), binary()) -> sql_value().
pragma(Conn, Sql) ->
    [Row] = value(raw_query(Conn, Sql, [])),
    [Value] = maps:values(Row),
    Value.

-spec applied_migrations(conn()) -> [migration_entry()].
applied_migrations(Conn) ->
    case value(raw_query(Conn, <<"SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'schema_migrations'">>, [])) of
        [] -> [];
        _ ->
            [#{version => to_bin(V), checksum => to_bin(C), applied_at => to_bin(A)}
                || #{<<"version">> := V, <<"checksum">> := C, <<"applied_at">> := A}
                    <- value(raw_query(Conn, <<"SELECT version, checksum, applied_at FROM schema_migrations ORDER BY version ASC">>, []))]
    end.

-spec now_iso() -> binary().
now_iso() ->
    iolist_to_binary(calendar:system_time_to_rfc3339(os:system_time(second), [{offset, ~s"Z"}])).
