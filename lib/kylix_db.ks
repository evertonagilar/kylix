%% Database Query Provider & SQL dialect compiler (#166 Stages 3–4, RFC #181 Stage D).
%%
%% Implements both `kylix_query_provider` and `kylix_stream` behaviours on top of
%% `kylix_native_deps` and a pluggable driver adapter (`sqlx`, `odbc`, or custom test
%% adapter). Generates strictly parameterized SQL with dialect-specific placeholders
%% and validated/quoted identifiers — user values are never interpolated.
-module(kylix_db).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).

-export([
    connect/1, connect/2, close_conn/1, redact_conn/1,
    table/2, table/3,
    compile_sql/3, quote_ident/2, validate_ident/1,
    query_sql/3, exec_sql/3, transaction/2,
    %% kylix_query_provider callbacks
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks
    open/1, pull/1, message/2, close/1
]).

-export_type([conn/0, dialect/0, sql_plan/0]).

-enum dialect { postgres, sqlite, mysql, odbc }.

-type db_error() :: atom() | tuple().
-type db_param() :: atom() | number() | binary() | charlist() | boolean() | null | undefined | [db_param()] | map() | tuple().
-type db_state() :: #{worker := pid(), conn_id := non_neg_integer()} | map() | tuple() | atom().

-type conn() :: #{
    '__type__' := 'kylix_db_conn',
    url := binary(),
    dialect := dialect(),
    drivers := [atom()],
    adapter => module() | fun(),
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

-spec connect(binary() | charlist()) -> {ok, conn()} | {error, db_error()}.
connect(Url) -> connect(Url, #{}).

-spec connect(binary() | charlist(), map()) -> {ok, conn()} | {error, db_error()}.
connect(Url, Opts) when is_map(Opts) ->
    BinUrl = to_bin(Url),
    CompiledDrivers = case maps:find(drivers, Opts) of
        {ok, Ds} -> Ds;
        error -> embedded_drivers()
    end,
    case kylix_native_deps:check_url_allowed(BinUrl, CompiledDrivers) of
        {error, _} = Err -> Err;
        ok ->
            {ok, Scheme} = kylix_native_deps:parse_url_scheme(BinUrl),
            {ok, Driver} = kylix_native_deps:scheme_to_driver(Scheme),
            Base = #{
                '__type__' => 'kylix_db_conn',
                url => BinUrl,
                dialect => Driver,
                drivers => CompiledDrivers,
                policy => Opts?.policy ?? #{}
            },
            WithAdapter = case Opts?.adapter ?? none of
                none ->
                    case Driver === sqlite andalso kylix_db_port:is_available() of
                        true -> Base#{adapter => kylix_db_port};
                        false -> Base
                    end;
                Ad -> Base#{adapter => Ad}
            end,
            Final0 = case Opts?.state ?? none of
                none -> WithAdapter;
                St -> WithAdapter#{state => St}
            end,
            %% If adapter supports open_connection, verify real connection opening.
            case Final0?.adapter ?? none of
                none -> {ok, Final0};
                _ ->
                    case invoke_adapter_opt(Final0, open_connection, #{url => BinUrl, dialect => Driver}) of
                        {ok, ConnState} -> {ok, Final0#{state => ConnState}};
                        ok -> {ok, Final0};
                        {error, unsupported_op} -> {ok, Final0};
                        {error, _} = OpenErr -> OpenErr
                    end
            end
    end.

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
    case Conn?.adapter ?? none of
        none -> ok;
        _ ->
            case invoke_adapter_opt(Conn, close_connection, #{}) of
                ok -> ok;
                {error, unsupported_op} -> ok;
                {error, _} = Err -> Err
            end
    end.

-spec redact_conn(conn()) -> map().
redact_conn(Conn) when is_map(Conn) ->
    Conn#{url => kylix_native_deps:redact_url(Conn.url)}.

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

%% --- Explicit SQL escape hatch & transactions ---

-spec query_sql(conn(), binary() | charlist(), [db_param()]) -> {ok, [map()]} | {error, db_error()}.
query_sql(Conn, Sql, Params) when is_map(Conn), is_list(Params) ->
    SqlBin = (to_bin(Sql)).trim(),
    case SqlBin of
        <<>> -> {error, empty_sql};
        _ -> invoke_adapter(Conn, query, {SqlBin, Params})
    end.

-spec exec_sql(conn(), binary() | charlist(), [db_param()]) -> {ok, map()} | {error, db_error()}.
exec_sql(Conn, Sql, Params) when is_map(Conn), is_list(Params) ->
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

-spec invoke_adapter_opt(conn(), atom(), map() | tuple()) -> ok | {ok, map() | binary() | atom() | non_neg_integer()} | {error, db_error()}.
invoke_adapter_opt(Conn, Op, Payload) ->
    try invoke_adapter(Conn, Op, Payload)
    catch
        error:{case_clause, Op} -> {error, unsupported_op};
        error:function_clause -> {error, unsupported_op}
    end.

-spec invoke_adapter(conn(), atom(), map() | tuple()) -> ok | {ok, map() | [map()] | binary() | atom() | non_neg_integer()} | {ok, [map()], boolean()} | {error, db_error()}.
invoke_adapter(Conn, Op, Payload) ->
    case Conn?.adapter ?? none of
        none -> {error, {no_database_adapter, Conn.dialect}};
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
        {error, {no_database_adapter, _}} ->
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
    case query_sql(Conn, Sql, Params) of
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
    case Conn?.adapter ?? none of
        none -> ok;
        _ ->
            Payload = Cid === none ? #{} : #{cursor_id => Cid},
            _ = invoke_adapter(Conn, close_cursor, Payload),
            ok
    end.

-spec to_bin(atom() | binary() | charlist()) -> binary().
to_bin(A) when is_atom(A) -> atom_to_binary(A);
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
