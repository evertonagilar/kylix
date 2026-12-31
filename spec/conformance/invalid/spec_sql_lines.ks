%% What -sql generates does not move the lines of the module: the error below is of line 21.
-module(spec_sql_lines).
-export([run/0]).

-sql notes_of :: #{
    SELECT id, title,
           body
    FROM notes
    WHERE owner = :owner
    ORDER BY id
}.
-sql drop_note :: {
    DELETE FROM notes
    WHERE id = :id
}.

-spec run() -> [string()].
run() ->
    _ = notes_of(),
    _ = drop_note(),
    [keep(12)].

-spec keep(string()) -> string().
keep(Name) -> Name.
