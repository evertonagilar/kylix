-module(showcase_04).
-export([main/1]).

main([Path]) ->
    {ok, N} = kylix_stream:fold(
        [{file, Path}, lines,
         {filter, L ->
             binary:match(L, ~"error") =/= nomatch}],
        fun(_, Acc) -> Acc + 1 end, 0),
    io:format("~p~n", [N]).
