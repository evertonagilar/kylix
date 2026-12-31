-module(showcase_04).
-export([main/1]).

-spec count_errors(file:filename_all()) -> non_neg_integer().
count_errors(Path) ->
    {ok, N} = kylix_stream:fold(
        [{file, Path}, lines,
         {filter, L -> case binary:match(L, "ERROR ") of
                           {0, 6} -> true;
                           _ -> false
                       end}],
        fun(_, Acc) -> Acc + 1 end, 0),
    N.

-spec main([charlist()]) -> ok.
main([]) ->
    N = count_errors("examples/showcase/fixtures/requests.log"),
    2 = N,
    io:format("errors: ~w~n", [N]);
main([Path]) ->
    io:format("errors: ~w~n", [count_errors(Path)]).
