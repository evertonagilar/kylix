-module(showcase_16).
-export([main/1]).

-spec main([charlist()]) -> ok.
main(_) ->
    Tab = ets:new(pods, [set]),
    defer ets:delete(Tab),
    true = ets:insert(Tab, [{api, #{cpu => 4}},
                            {web, #{cpu => 2}},
                            {git, #{cpu => 8}}]),
    Wanted = api,
    Selection = [from {Id, Pod} in ets(Tab)
                 where Id === Wanted
                 select Pod.cpu],
    [4] = Selection,
    io:format("~p~n", [Selection]).
