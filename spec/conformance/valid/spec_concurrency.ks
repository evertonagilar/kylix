-module(spec_concurrency).
-export([run/0]).
-spec worker(pid()) -> ok.
worker(Parent) ->
    receive
        {ping, N} -> Parent ! {pong, N + 1}, ok
    after 1000 ->
        ok
    end.
-spec run() -> integer().
run() ->
    Self = self(),
    Pid = spawn(fun() -> worker(Self) end),
    Pid ! {ping, 41},
    receive
        {pong, V} -> V
    after 1000 ->
        0
    end.
