-module(showcase_06).
-export([main/1]).

-spec main([charlist()]) -> ok.
main(_) ->
    Desired = #{"api", "web", "worker"},
    Actual  = #{"api", "web", "debug"},

    Missing = Desired except Actual,
    Unexpected = Actual except Desired,
    Present = Desired intersect Actual,

    #{"worker" := []} = Missing,
    #{"debug" := []} = Unexpected,
    #{"api" := [], "web" := []} = Present,
    io:format("~p~n", [#{missing => Missing, unexpected => Unexpected,
                        present => Present}]).
