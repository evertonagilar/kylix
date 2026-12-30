-module(showcase_03).
-export([main/1, votar/1]).

main(_) ->
    {ok, 8090} = kylix_flash:run(?MODULE,
        #{ip => {127,0,0,1}, port => 8090}),
    timer:sleep(infinity).

-type voto() :: #{
    opcao := gatos | cachorros,
    peso => 1..10}.

votar(Req) post "/voto" ->
    Voto = Req.json(voto()),
    {201, #{opcao => Voto.opcao,
            peso => Voto?.peso ?? 1}}.
