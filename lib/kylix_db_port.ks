%% Native Erlang Port adapter for Kylix DB (SQLx SQLite helper, RFC #166).
%%
%% Speaks framed 4-byte big-endian JSON ({packet, 4}) to `kylix-db-helper`.
%% Automatically locates the helper via `code:priv_dir(kylix)/bin/kylix-db-helper`
%% (extracting atomically from /@kylix VFS to a 0700 temp executable when bundled).
%% Never blocks unrelated Kylix processes: only the caller waiting on Port I/O suspends.
-module(kylix_db_port).

-export([
    helper_path/0,
    is_available/0,
    db_exec/3
]).

-include_lib("kernel/include/file.hrl").

-define(DEFAULT_TIMEOUT, 30000).

-type db_error() :: atom() | {atom(), binary() | integer() | atom() | map() | list() | tuple()}.
-type json_scalar() :: null | boolean() | number() | binary().
-type db_result() ::
    ok
    | {ok, map() | [map()] | binary() | integer()}
    | {ok, [map()], boolean()}
    | {error, db_error()}.

-spec is_available() -> boolean().
is_available() ->
    case helper_path() of
        {ok, _} -> true;
        error -> false
    end.

-spec helper_path() -> {ok, charlist()} | error.
helper_path() ->
    case os:getenv(~s"KYLIX_DB_HELPER") of
        EnvPath when is_list(EnvPath), EnvPath =/= [] ->
            case filelib:is_regular(EnvPath) of
                true -> {ok, EnvPath};
                false -> error
            end;
        _ ->
            PrivDir = case code:priv_dir(kylix) of
                {error, _} -> filename:join([code:root_dir(), ~s"lib", ~s"kylix-1.0.5", ~s"priv"]);
                D -> D
            end,
            Cand = filename:join([PrivDir, ~s"bin", ~s"kylix-db-helper"]),
            case filelib:is_regular(Cand) of
                true -> materialize_executable(Cand);
                false ->
                    %% Fallback to build/kylix-db-helper during local repo tests
                    Local = filename:join([code:root_dir(), ~s"..", ~s"kylix-db-helper"]),
                    case filelib:is_regular(Local) of
                        true -> {ok, Local};
                        false -> error
                    end
            end
    end.

%% If Path lives inside the virtual /@kylix filesystem, extract once atomically to /tmp with 0700.
-spec materialize_executable(charlist()) -> {ok, charlist()} | error.
materialize_executable(Path) ->
    case lists:prefix(~s"/@kylix", Path) of
        false -> {ok, Path};
        true ->
            case file:read_file(Path) of
                {ok, Bin} ->
                    Tag = integer_to_list(byte_size(Bin)) ++ ~s"-" ++ integer_to_list(erlang:phash2(Bin, 1 bsl 32)),
                    TmpDir = case os:getenv(~s"TMPDIR") of
                        L when is_list(L), L =/= [] -> L;
                        _ -> ~s"/tmp"
                    end,
                    Dest = filename:join(TmpDir, ~s"kylix-db-helper-" ++ Tag),
                    case is_ours(Dest) of
                        true -> {ok, Dest};
                        false ->
                            Stage = Dest ++ ~s"." ++ integer_to_list(erlang:unique_integer([positive])),
                            case file:write_file(Stage, Bin) of
                                ok ->
                                    ok = file:change_mode(Stage, 8#700),
                                    case file:rename(Stage, Dest) of
                                        ok -> {ok, Dest};
                                        {error, _} ->
                                            _ = file:delete(Stage),
                                            case is_ours(Dest) of
                                                true -> {ok, Dest};
                                                false -> error
                                            end
                                    end;
                                {error, _} -> error
                            end
                    end;
                {error, _} -> error
            end
    end.

%% The name is known to everybody, and in /tmp anybody makes files: only a file of this user, that no other one can write, is run.
-spec is_ours(charlist()) -> boolean().
is_ours(Dest) ->
    case {file:read_link_info(Dest), file:read_file_info(~s"/proc/self")} of
        {{ok, #file_info{type = regular, uid = Uid, mode = Mode}}, {ok, #file_info{uid = Uid}}} -> Mode band 8#022 === 0;
        _ -> false
    end.

%% Adapter entrypoint called by kylix_db.
-spec db_exec(map(), atom(), Payload) -> db_result() when Payload :: term().
db_exec(_Conn, open_connection, #{url := Url} = OpenPayload) ->
    case helper_path() of
        error -> {error, {helper_not_found, <<"kylix-db-helper">>}};
        {ok, Exe} ->
            Parent = self(),
            Pid = spawn(fun() ->
                Port = open_port({spawn_executable, Exe}, [{packet, 4}, binary, use_stdio, exit_status]),
                Parent ! {port_ready, self(), Port},
                worker_loop(Port, #{})
            end),
            receive
                {port_ready, Pid, _Port} ->
                    Options = maps:with([foreign_keys, busy_timeout, journal_mode, synchronous], OpenPayload),
                    Limit = ?DEFAULT_TIMEOUT + maps:get(busy_timeout, OpenPayload, 0),
                    case rpc_call(Pid, Options#{<<"op">> => <<"open">>, <<"url">> => Url}, Limit) of
                        {ok, #{<<"conn_id">> := ConnId}} ->
                            {ok, #{worker => Pid, conn_id => ConnId, timeout => Limit}};
                        {error, _} = Err ->
                            Pid ! stop,
                            Err
                    end
            after 10000 ->
                exit(Pid, kill),
                {error, helper_start_timeout}
            end
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, close_connection, _Payload) ->
    Res = rpc_call(Pid, #{<<"op">> => <<"close">>, <<"conn_id">> => ConnId}),
    Pid ! stop,
    case Res of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId} = St}, query, {Sql, Params}) ->
    case rpc_call(Pid, #{<<"op">> => <<"query">>, <<"conn_id">> => ConnId, <<"sql">> => Sql, <<"params">> => encode_params(Params)}, limit(St)) of
        {ok, #{<<"rows">> := Rows}} -> {ok, Rows};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId} = St}, exec, {Sql, Params}) ->
    case rpc_call(Pid, #{<<"op">> => <<"exec">>, <<"conn_id">> => ConnId, <<"sql">> => Sql, <<"params">> => encode_params(Params)}, limit(St)) of
        {ok, Resp} ->
            {ok, #{
                rows_affected => maps:get(<<"rows_affected">>, Resp, 0),
                last_insert_rowid => maps:get(<<"last_insert_rowid">>, Resp, 0)
            }};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, exec_script, #{sql := Sql}) ->
    case rpc_call(Pid, #{<<"op">> => <<"exec_script">>, <<"conn_id">> => ConnId, <<"sql">> => Sql}, infinity) of
        {ok, Resp} ->
            {ok, #{
                rows_affected => maps:get(<<"rows_affected">>, Resp, 0),
                last_insert_rowid => maps:get(<<"last_insert_rowid">>, Resp, 0)
            }};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId} = St}, begin_tx, _Payload) ->
    case rpc_call(Pid, #{<<"op">> => <<"begin_tx">>, <<"conn_id">> => ConnId}, limit(St)) of
        {ok, _} -> {ok, St};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, commit, _Payload) ->
    case rpc_call(Pid, #{<<"op">> => <<"commit">>, <<"conn_id">> => ConnId}) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, rollback, _Payload) ->
    case rpc_call(Pid, #{<<"op">> => <<"rollback">>, <<"conn_id">> => ConnId}) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, open_cursor, #{sql := Sql, params := Params, batch_size := BS}) ->
    case rpc_call(Pid, #{<<"op">> => <<"open_cursor">>, <<"conn_id">> => ConnId, <<"sql">> => Sql, <<"params">> => encode_params(Params), <<"batch_size">> => BS}) of
        {ok, #{<<"cursor_id">> := Cid}} -> {ok, Cid};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, fetch_cursor, #{cursor_id := Cid, batch_size := BS}) ->
    case rpc_call(Pid, #{<<"op">> => <<"fetch_cursor">>, <<"conn_id">> => ConnId, <<"cursor_id">> => Cid, <<"batch_size">> => BS}) of
        {ok, #{<<"rows">> := Rows, <<"eof">> := Eof}} -> {ok, Rows, Eof};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, prepare, #{sql := Sql}) ->
    case rpc_call(Pid, #{<<"op">> => <<"prepare">>, <<"conn_id">> => ConnId, <<"sql">> => Sql}) of
        {ok, Resp} ->
            {ok, #{
                columns => maps:get(<<"columns">>, Resp, []),
                param_count => maps:get(<<"param_count">>, Resp, 0),
                schema_version => maps:get(<<"schema_version">>, Resp, 0)
            }};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, schema_version, _Payload) ->
    case rpc_call(Pid, #{<<"op">> => <<"schema_version">>, <<"conn_id">> => ConnId}) of
        {ok, #{<<"schema_version">> := Ver}} -> {ok, Ver};
        {error, _} = Err -> Err
    end;
db_exec(#{state := #{worker := Pid}}, cache_get, #{key := Key}) ->
    worker_cache_call(Pid, {cache_get, Key});
db_exec(#{state := #{worker := Pid}}, cache_put, #{key := Key, value := Val}) ->
    worker_cache_call(Pid, {cache_put, Key, Val});
db_exec(#{state := #{worker := Pid}}, cache_clear, _Payload) ->
    worker_cache_call(Pid, cache_clear);
db_exec(#{state := #{worker := Pid, conn_id := ConnId}}, close_cursor, #{cursor_id := Cid}) ->
    case rpc_call(Pid, #{<<"op">> => <<"close_cursor">>, <<"conn_id">> => ConnId, <<"cursor_id">> => Cid}) of
        {ok, _} -> ok;
        {error, _} = Err -> Err
    end;
db_exec(_Conn, close_cursor, _) ->
    ok;
db_exec(_Conn, Op, _Payload) ->
    {error, {unsupported_op, Op}}.

%% --- Port worker process (serializes requests per connection, non-blocking to other processes) ---

%% A connection waits for busy_timeout besides its time, and a script for as long as it takes.
-spec limit(map()) -> timeout().
limit(#{timeout := Limit}) -> Limit;
limit(_) -> ?DEFAULT_TIMEOUT.

-spec rpc_call(pid(), map()) -> {ok, map()} | {error, db_error()}.
rpc_call(Pid, ReqMap) -> rpc_call(Pid, ReqMap, ?DEFAULT_TIMEOUT).

-spec rpc_call(pid(), map(), timeout()) -> {ok, map()} | {error, db_error()}.
rpc_call(Pid, ReqMap, Limit) ->
    Ref = monitor(process, Pid),
    Pid ! {call, self(), Ref, ReqMap},
    receive
        {reply, Ref, Resp} ->
            demonitor(Ref, [flush]),
            Resp;
        {'DOWN', Ref, process, Pid, Reason} ->
            {error, {helper_down, Reason}}
    after Limit ->
        demonitor(Ref, [flush]),
        {error, helper_timeout}
    end.

-spec worker_cache_call(pid(), {cache_get, tuple()} | {cache_put, tuple(), map()} | cache_clear) ->
    ok | {ok, map() | atom() | tuple()} | {error, db_error()}.
worker_cache_call(Pid, Cmd) ->
    Ref = monitor(process, Pid),
    Pid ! {cache_cmd, self(), Ref, Cmd},
    receive
        {reply, Ref, Resp} ->
            demonitor(Ref, [flush]),
            Resp;
        {'DOWN', Ref, process, Pid, Reason} ->
            {error, {helper_down, Reason}}
    after ?DEFAULT_TIMEOUT ->
        demonitor(Ref, [flush]),
        {error, helper_timeout}
    end.

-spec worker_loop(port(), map()) -> ok.
worker_loop(Port, Cache) ->
    receive
        stop ->
            try port_close(Port) catch _:_ -> ok end,
            ok;
        {cache_cmd, From, Ref, {cache_get, Key}} ->
            Resp = case maps:find(Key, Cache) of
                {ok, Val} -> {ok, {hit, Val}};
                error -> {ok, miss}
            end,
            From ! {reply, Ref, Resp},
            worker_loop(Port, Cache);
        {cache_cmd, From, Ref, {cache_put, Key, Val}} ->
            Cache1 = case maps:size(Cache) >= 512 of
                true -> #{Key => Val};
                false -> Cache#{Key => Val}
            end,
            From ! {reply, Ref, ok},
            worker_loop(Port, Cache1);
        {cache_cmd, From, Ref, cache_clear} ->
            From ! {reply, Ref, ok},
            worker_loop(Port, #{});
        {call, From, Ref, ReqMap} ->
            Payload = iolist_to_binary(json:encode(ReqMap)),
            true = port_command(Port, Payload),
            Resp = receive
                {Port, {data, Bin}} ->
                    try json:decode(Bin) of
                        #{<<"ok">> := true} = Map -> {ok, Map};
                        #{<<"ok">> := false, <<"error">> := Msg} -> {error, {db_error, Msg}};
                        Other -> {error, {unexpected_helper_reply, Other}}
                    catch _:_ -> {error, invalid_helper_json}
                    end;
                {Port, {exit_status, Code}} ->
                    {error, {helper_exited, Code}}
                %% Without a limit here: the caller has its own, and a late reply must not be taken for that of the next call.
            end,
            From ! {reply, Ref, Resp},
            case Resp of
                {error, {helper_exited, _}} -> ok;
                _ -> worker_loop(Port, Cache)
            end;
        {Port, {exit_status, _Code}} ->
            ok
    end.

-spec encode_params([T]) -> [json_scalar()] when T :: term().
encode_params(Params) ->
    [encode_param(P) || P <- Params].

-spec encode_param(T) -> json_scalar() when T :: term().
encode_param(undefined) -> null;
encode_param(null) -> null;
encode_param(B) when is_boolean(B) -> B;
encode_param(N) when is_integer(N); is_float(N) -> N;
encode_param(B) when is_binary(B) -> B;
encode_param(A) when is_atom(A) -> atom_to_binary(A, utf8);
encode_param(L) when is_list(L) -> unicode:characters_to_binary(L);
encode_param(Other) -> unicode:characters_to_binary(io_lib:format("~tp", [Other])).
