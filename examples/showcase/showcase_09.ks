-module(showcase_09).
-export([main/1]).
-include_lib("kylix/include/kylix_db.hrl").

-sql create_requests :: {
    CREATE TABLE requests (status INTEGER NOT NULL)
}.
-sql insert_request :: {
    INSERT INTO requests (status) VALUES (:status)
}.
-sql error_summary :: #{
    SELECT status, COUNT(*) AS total
    FROM requests
    WHERE status >= :minimum
    GROUP BY status
    ORDER BY status ASC
}.

-spec main([charlist()]) -> ok.
main(_) ->
    {ok, Db} = kylix_db:connect(#datasource{url = "sqlite::memory:"}),
    defer kylix_db:close_conn(Db),
    {ok, _} = kylix_db:exec(Db, create_requests()),
    [{ok, #{rows_affected := 1}} = kylix_db:exec(Db, insert_request(), #{status => S})
     || S <- [200, 503, 500, 503]],

    {ok, Rows} = kylix_db:query(Db, error_summary(), #{minimum => 500}),
    [#{status := 500, total := 1}, #{status := 503, total := 2}] = Rows,
    io:format("~p~n", [Rows]).
