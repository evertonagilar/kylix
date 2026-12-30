-module(showcase_16).
-export([main/1]).

main(_) ->
    Tab = ets:new(pods, [set]),
    ets:insert(Tab, [{api, #{cpu => 4}},
                     {web, #{cpu => 2}},
                     {git, #{cpu => 8}}]),
    Wanted = api,
    Selection = [from {Id, Pod} in ets(Tab)
                 where Id === Wanted
                 select Pod.cpu],
    io:format("~p~n", [Selection]),
    ets:delete(Tab).
