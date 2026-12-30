-module(showcase_09).
-export([main/1]).

main(_) ->
    io:format("~p~n", [run()]).

run() ->
    Requests = [#{status => 200},
                #{status => 503},
                #{status => 500},
                #{status => 503}],

    Requests.filter(R -> R.status >= 500)
            .map(R -> R.status)
            .tally().
