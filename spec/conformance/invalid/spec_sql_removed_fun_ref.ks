-module(spec_sql_removed_fun_ref).
-spec run() -> fun((kylix_db:conn(), binary(), [kylix_db:db_param()]) -> {ok, [map()]} | {error, kylix_db:db_error()}).
run() ->
    fun kylix_db:query_sql/3.
