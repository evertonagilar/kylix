-module(showcase_13).
-export([main/1]).

-spec main([charlist()]) -> ok.
main([Path]) ->
    {ok, Ref} = kylix_events:watch(Path, [close_write, moved_to]),
    defer kylix_events:unwatch(Ref),
    io:format("watching: ~ts~n", [Path]),
    Result = receive
        {file_event, Ref, Event, Name}
          when Event in [close_write, moved_to] ->
            {changed, Name}
    after 5000 -> timeout
    end,
    io:format("~p~n", [Result]);
main(_) ->
    io:format("usage: showcase_13 DIRECTORY~n").
