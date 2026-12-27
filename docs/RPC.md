# Programas de outras linguagens

O `kylix_rpc` deixa um programa em Python, JavaScript, Go ou qualquer outra linguagem chamar funções do Kylix e ouvir os seus fluxos. Usa padrões que essas linguagens já têm: [JSON-RPC 2.0](https://www.jsonrpc.org/specification) por HTTP e por WebSocket, e *server-sent events*. Para um contrato escrito em um arquivo `.proto`, veja o [gRPC](GRPC.md).

```erlang
-module(estoque).
-export([run/0, ver/1, precos/1]).

-type busca() :: #{item := binary(), limite => 1..100}.

run() ->
    kylix_rpc:run(#{
        methods => #{~"estoque.ver" => fun ?MODULE:ver/1},
        topics => #{~"precos" => fun ?MODULE:precos/1}
    }, #{port => 8080}).

ver(P) -> #{item := Item} = P as busca(), #{item => Item, resta => 3}.
precos(_) -> [{every, 1000}, {map, N -> #{preco => N}}].
```

```sh
curl -d '{"jsonrpc":"2.0","id":1,"method":"estoque.ver","params":{"item":"chá"}}' http://localhost:8080/rpc
curl -N http://localhost:8080/topics/precos
```

**Só existe o que está nesses dois mapas.** Um nome que vem de fora nunca escolhe um módulo, uma função ou um processo, e nunca vira átomo.

## Endereços

| Endereço | O que faz |
|---|---|
| `POST /rpc` | Uma chamada, ou uma lista com até 100. Só avisos, sem `id`, dão 204 |
| WebSocket em `/rpc` | Chamadas e assinaturas. Cada resposta sai quando fica pronta |
| `GET /topics/<nome>` | Os itens de um tópico, para o `EventSource` do navegador. A consulta vira os parâmetros |

Pelo WebSocket, `subscribe` começa a ouvir um tópico, e `unsubscribe` para:

```text
→ {"jsonrpc":"2.0","id":1,"method":"subscribe","params":{"topic":"precos","params":{}}}
← {"jsonrpc":"2.0","id":1,"result":1}
← {"jsonrpc":"2.0","method":"event","params":{"subscription":1,"data":{"preco":1}}}
→ {"jsonrpc":"2.0","id":2,"method":"unsubscribe","params":{"subscription":1}}
```

Se o tópico acabar, vem `end`, com `ok` falso quando foi por um erro. O JSON-RPC não define assinaturas: estes nomes são do Kylix.

## As funções

Uma função de método recebe os parâmetros, um mapa ou uma lista, e devolve o valor da resposta. Com dois argumentos, recebe também quem chamou, que vem de `auth`.

| O que acontece | O cliente recebe |
|---|---|
| Devolve um valor | `result` |
| Devolve `{error, Código, Texto}` ou `{error, Código, Texto, Dados}` | Esse erro |
| `P as tipo()` não serve | -32602, com o caminho e o tipo esperado |
| Nenhuma cláusula aceita os parâmetros | -32602 |
| Falha | -32603, sem detalhes. O motivo vai para o log |
| Passa do prazo | -32000, e o processo dela termina |

Uma função de tópico devolve um [fluxo](STREAM.md). O próximo item só é pedido depois de o anterior sair, então um cliente lento faz a fonte esperar.

## Opções

`run/2` recebe a interface e as opções do [`kylix_flash:run/2`](FLASH.md#o-servidor), como `port` e `tls`. Com `modules => [Módulo]`, o mesmo servidor atende também as rotas de um site.

| Chave da interface | O que faz |
|---|---|
| `methods`, `topics` | O nome e a função de cada um |
| `auth` | `fun(Req)` que devolve `{ok, Quem}`, ou uma resposta como `{401, ~"não"}`. Vale para os três endereços. Sem ela, todos entram |
| `timeout` | O tempo de uma chamada, em milissegundos. O padrão é 30 segundos |
| `max_connections` | Quantos WebSockets e tópicos ao mesmo tempo. O padrão é 10.000; além disso, 503 |

Outros limites: 1 MB por pedido, 32 chamadas ao mesmo tempo e 32 assinaturas por conexão. Com 32 chamadas em andamento, a conexão para de ler até uma terminar. Quando o cliente cai, as chamadas e os fluxos dele terminam. O navegador só abre o WebSocket de outro site se `origins` deixar.

## Verificação

`make test-rpc` tem 12 grupos de provas, no Kylix e no Erlang oficial, com os exemplos da especificação. `make test-rpc-others` usa o `curl` e o `websocat`, este com o Docker.
