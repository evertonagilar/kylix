-module(spec_lazy).
-export([run/0]).
-spec run() -> [integer()].
run() ->
    S = lazy from X in 1..10 where X > 2 andalso X < 7 select X * 2,
    {ok, L} = kylix_stream:to_list(S),
    L.
