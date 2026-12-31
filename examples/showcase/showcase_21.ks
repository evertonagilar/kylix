-module(showcase_21).
-export([main/1, contador/1]).
-route({"/contador", [socket], contador}).

-spec contador(request()) -> {ok, non_neg_integer()}.
contador(_) -> {ok, 0}.

-spec 'contador.text'(binary(), non_neg_integer()) -> {send, #{count := pos_integer()}, pos_integer()}.
contador.text(_Text, N) ->
    New = N + 1,
    {send, #{count => New}, New}.

-spec main([charlist()]) -> ok.
main(_) ->
    {ok, 8090} = kylix_flash:run(?MODULE, #{ip => {127,0,0,1}, port => 8090}),
    timer:sleep(infinity).
