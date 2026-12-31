-module(spec_query_advanced).
-export([run/0]).
-spec run() -> {[integer()], boolean()}.
run() ->
    Allowed = [2, 4, 6],
    Filtered = [from X in [1, 2, 3, 4]
                where exists(from A in Allowed where A === X)
                select X],
    Both = ([1, 2, 3] union [3, 4]) intersect [2, 4],
    {Filtered, Both =:= [2, 4]}.
