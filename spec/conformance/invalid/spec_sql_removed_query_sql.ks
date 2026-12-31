-module(spec_sql_removed_query_sql).
-spec run(kylix_db:conn()) -> {ok, [map()]} | {error, kylix_db:db_error()}.
run(Conn) ->
    kylix_db:query_sql(Conn, "SELECT 1", []).
