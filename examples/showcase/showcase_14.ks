-module(showcase_14).
-export([main/1]).

main(_) ->
    io:format("~p~n", [run()]).

run() ->
    Parent = self(),
    Ref = make_ref(),
    spawn(fun() ->
        Total = [12, 18, 30].sum(),
        Parent ! {Ref, Total}
    end),
    receive
        {Ref, Value} -> Value
    after 1000 -> timeout
    end.
