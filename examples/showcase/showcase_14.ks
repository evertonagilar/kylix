-module(showcase_14).
-export([main/1]).
-enum calculation_failure { worker_failed, timed_out }.

-spec worker(pid(), reference(), [integer()]) -> ok.
worker(Parent, Ref, Values) ->
    Parent ! {Ref, Values.sum()},
    ok.

-spec calculate([integer()]) -> {ok, integer()} | {error, calculation_failure()}.
calculate(Values) ->
    Parent = self(),
    Ref = make_ref(),
    {Pid, Monitor} = spawn_monitor(fun() -> worker(Parent, Ref, Values) end),
    receive
        {Ref, Result} ->
            erlang:demonitor(Monitor, [flush]),
            {ok, Result};
        {'DOWN', Monitor, process, Pid, _Reason} -> {error, worker_failed}
    after 1000 ->
        exit(Pid, kill),
        erlang:demonitor(Monitor, [flush]),
        {error, timed_out}
    end.

-spec main([charlist()]) -> ok.
main(_) ->
    Result = calculate([12, 18, 30]),
    {ok, 60} = Result,
    io:format("~p~n", [Result]).
