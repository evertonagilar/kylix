-module(spec_control).
-export([run/0]).
-spec safe_inc(integer()) -> {ok, integer()} | {error, atom()}.
safe_inc(N) safecall -> N + 1.
-spec run() -> {{ok, integer()}, [integer()]}.
run() ->
    {ok, V} = safe_inc(41) else _ -> {{ok, 0}, []},
    {safe_inc(V - 1), [1, 2, 3].map(X -> X * 2)}.
