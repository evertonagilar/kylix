%% Uma aplicação com várias réplicas e os mesmos dados em todas, sem um banco de fora (docs/CLUSTER.md).
%%
%%   curl -X PUT -d "um valor" localhost:8080/itens/a
%%   curl localhost:8080/itens/a
%%
%% kubernetes.yaml a instala com três réplicas.
-module(grupo).
-export([main/1, item/1, pronto/1, estado/1]).

-type app_config :: #{kv := kylix_kv:config()}.
-configfile(config, app_config).
-kv(itens, string, string).

-route({"/itens/<chave>", [get, put, delete], item}).
-route({"/pronto", [get], pronto}).
-route({"/estado", [get], estado}).

-spec main([charlist()]) -> ok.
main(_) ->
    {ok, _} = kylix_flash:run(?MODULE, #{port => 8080, ip => {0, 0, 0, 0}}),
    receive stop -> ok end.

-spec item(kylix_flash:request()) -> kylix_flash:response().
item(#{method := "GET", args.chave := Chave}) ->
    case kylix_kv:get(itens, Chave) of
        {ok, Valor} -> Valor;
        {error, Porque} -> erro(Porque)
    end;
item(#{method := "PUT", args.chave := Chave} = Req) -> feito(kylix_kv:put(itens, Chave, Req.body()));
item(#{method := "DELETE", args.chave := Chave}) -> feito(kylix_kv:delete(itens, Chave)).

-spec feito(ok | {error, kylix_kv:kv_error}) -> kylix_flash:response().
feito(ok) -> {204, ""};
feito({error, Porque}) -> erro(Porque).

%% Sem a maioria do grupo ninguém sabe a resposta, e 503 não é o mesmo que 404.
-spec erro(kylix_kv:kv_error) -> kylix_flash:response().
erro(not_found) -> {404, "não existe\n"};
erro(Porque) when Porque =:= unavailable; Porque =:= timeout -> {503, ~f"{{Porque}}\n"};
erro(Porque) -> {400, ~f"{{Porque}}\n"}.

%% O Kubernetes só manda pedidos a um pod que tem tudo.
-spec pronto(kylix_flash:request()) -> kylix_flash:response().
pronto(_) -> kylix_cluster:is_ready() ? "sim\n" : {503, "ainda não\n"}.

-spec estado(kylix_flash:request()) -> kylix_flash:response().
estado(_) -> case kylix_cluster:status() of none -> {503, "sem grupo\n"}; Estado -> {json, Estado} end.
