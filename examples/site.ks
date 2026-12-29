-module(site).
-export([main/1, inicio/1, soma/1]).

main(_) ->
    Opcoes = #{ip => {127, 0, 0, 1}, port => 8090},
    kylix_flash:run(?MODULE, Opcoes),
    timer:sleep(infinity).

inicio(_) get "/" -> ~h"<h1>Olá, Kylix!</h1>".
soma(Req) get "/soma/<int:a>/<int:b>" ->
    #{soma => Req.args.a + Req.args.b}.
