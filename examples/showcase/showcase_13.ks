-module(showcase_13).
-export([main/1]).

main([Path]) ->
    {ok, Ref} = kylix_events:watch(
        Path, [close_write, moved_to]),
    defer kylix_events:unwatch(Ref),
    Result = receive
        {file_event, Ref, Event, Name}
          when Event in [close_write, moved_to] ->
            {changed, Name}
    after 5000 -> timeout
    end,
    io:format("~p~n", [Result]).
