-module(showcase_21).
-export([main/1, contador/1]).

main(_) ->
    {ok, 8090} = kylix_flash:run(?MODULE,
        #{ip => {127,0,0,1}, port => 8090}),
    timer:sleep(infinity).

contador(_) socket "/contador" ->
    {ok, 0}.

contador.text(_Text, N) ->
    New = N + 1,
    {send, #{count => New}, New}.
