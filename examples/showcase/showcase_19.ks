-module(showcase_19).
-export([main/1]).

main(_) ->
    State = #{config => #{port => 80, tls => false},
              stats => #{requests => 100, errors => 2}},
    Next = State#{
        config.port := 443,
        config.tls := true,
        stats.requests += 1,
        stats.errors += 1},
    io:format("~p -> ~p~n",
        [State.stats.errors, Next.stats.errors]),
    io:format("~p~n", [Next.config]).
