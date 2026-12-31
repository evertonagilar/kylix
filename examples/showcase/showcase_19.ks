-module(showcase_19).
-export([main/1]).

-type state :: #{
    config := #{port := integer, tls := boolean},
    stats := #{requests := non_neg_integer, errors := non_neg_integer}
}.

-spec record_error(state()) -> state().
record_error(State) ->
    State#{
        config.port := 443,
        config.tls := true,
        stats.requests += 1,
        stats.errors += 1
    }.

-spec main([charlist()]) -> ok.
main(_) ->
    State = #{config => #{port => 80, tls => false},
              stats => #{requests => 100, errors => 2}},
    Next = record_error(State),
    2 = State.stats.errors,
    3 = Next.stats.errors,
    101 = Next.stats.requests,
    io:format("~p -> ~p~n~p~n",
              [State.stats.errors, Next.stats.errors, Next.config]).
