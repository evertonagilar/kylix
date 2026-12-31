-module(showcase_03).
-auth(#{default => deny}).
-policy({administrar, #{principals => [user], permissions => ["votes:admin"]}}).
-route(#{path => "/healthz", methods => [get], handler => health, policy => public}).
-route(#{path => "/voto", methods => [post], handler => votar, policy => public}).
-route(#{path => "/admin", methods => [get], handler => admin, policy => administrar}).

-export([main/1, health/1, votar/1, admin/1]).

-enum opcao { gatos, cachorros }.
-type voto :: #{opcao := opcao, peso => 1..10}.

-spec health(request()) -> response().
health(_) -> "ok".

-spec votar(request()) -> response().
votar(Req) ->
    Voto = Req.json(voto()),
    {201, #{opcao => Voto.opcao, peso => Voto?.peso ?? 1}}.

-spec admin(request()) -> response().
admin(_) -> "administracao".

%% Local: no authenticator is configured, so /admin must remain inaccessible.
-spec main([charlist()]) -> ok.
main(_) ->
    {ok, 8090} = kylix_flash:run(?MODULE, #{ip => {127,0,0,1}, port => 8090}),
    timer:sleep(infinity).
