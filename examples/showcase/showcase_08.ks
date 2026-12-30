-module(showcase_08).
-export([main/1]).

main(_) ->
    io:format("~p~n", [run()]).

run() ->
    Pod = #{"metadata" => #{"name" => "api-7c9"}},
    #{"metadata"."name" := Name} = Pod,
    Phase = Pod?."status"?."phase" ?? "Pending",
    Node = Pod?."spec"?."nodeName" ??
        "não agendado",

    #{name => Name, phase => Phase,
      node => Node}.
