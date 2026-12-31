-module(showcase_20).
-export([main/1, progresso/1]).
-route({"/progresso", [get], progresso}).

-spec progresso(request()) -> response().
progresso(_) ->
    {events, [{every, 1000},
              {map, N -> #{percent => N * 20}},
              {take, 5}]}.

-spec main([charlist()]) -> ok.
main(_) ->
    {ok, 8090} = kylix_flash:run(?MODULE, #{ip => {127,0,0,1}, port => 8090}),
    timer:sleep(infinity).
