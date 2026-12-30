-module(showcase_06).
-export([main/1]).

main(_) ->
    io:format("~p~n", [run()]).

run() ->
    Desired = #{"api", "web", "worker"},
    Actual  = #{"api", "web", "debug"},

    #{missing => (Desired except Actual),
      unexpected => (Actual except Desired),
      present => (Desired intersect Actual)}.
