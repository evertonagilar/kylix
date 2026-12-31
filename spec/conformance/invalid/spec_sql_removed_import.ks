-module(spec_sql_removed_import).
-import(kylix_db, [query_sql/3]).
-spec run(kylix_db:conn()) -> {ok, [map()]} | {error, kylix_db:db_error()}.
run(Conn) ->
    query_sql(Conn, "SELECT 1", []).
