-module(spec_sql_removed_exec_sql).
-spec run(kylix_db:conn()) -> {ok, map()} | {error, kylix_db:db_error()}.
run(Conn) ->
    kylix_db:exec_sql(Conn, "DELETE FROM notes", []).
