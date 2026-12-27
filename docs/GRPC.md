# gRPC e Protocol Buffers

O gRPC chama funções de outro programa pela rede, sobre [HTTP/2](HTTP2.md). O arquivo `.proto` diz quais funções existem e o formato das mensagens, e cada linguagem usa o mesmo arquivo. No Kylix ele é lido quando o programa começa: nenhum código é gerado.

## Um serviço

`loja.proto`:

```proto
syntax = "proto3";
package loja;

message Pedido { int64 id = 1; string item = 2; }
message Situacao { string texto = 1; }

service Loja {
  rpc PlaceOrder(Pedido) returns (Situacao);
  rpc Watch(Pedido) returns (stream Situacao);
}
```

`loja.ks`:

```erlang
-module(loja).
-export([run/0, place_order/1, watch/1]).

run() ->
    {ok, S} = kylix_protobuf:load(~"loja.proto"),
    kylix_grpc:serve([{S, loja}], #{port => 50051}).

place_order(#{item := ~""}) -> {error, invalid_argument, ~"falta o item"};
place_order(#{id := Id}) -> #{texto => ~f"pedido {{Id}} aceito"}.

watch(#{id := Id}) -> {stream, [{every, 1000}, {map, N -> #{texto => ~f"pedido {{Id}}, passo {{N}}"}}, {take, 5}]}.
```

`PlaceOrder` vira a função `place_order`. Uma mensagem é um mapa com os nomes do `.proto`. Onde ele diz `stream`, entra ou sai um fluxo do [`kylix_stream`](STREAM.md), e quem lê devagar segura quem produz.

| A função devolve | O cliente recebe |
|---|---|
| `Mapa` ou `{ok, Mapa}` | A mensagem |
| `{ok, Mapa, Metadados}` | A mensagem, e cabeçalhos seus |
| `{stream, Fluxo}` | Cada item, assim que fica pronto |
| `{error, Status, Texto}` | O erro, como `not_found` ou `permission_denied` |

Se a função falhar, o cliente recebe só `internal`, e o motivo vai para o log. Com dois argumentos, ela recebe também o contexto: `metadata`, `deadline`, `peer` e `method`.

| Opção de `serve/2` | O que faz |
|---|---|
| `port`, `ip` | Onde atende. A porta padrão é 50051; `0` escolhe uma livre |
| `tls` | `#{cert => Arquivo, key => Arquivo}` |
| `max_message` | A maior mensagem aceita. O padrão é 4 MB |
| `compress` | Com `true`, responde em gzip a quem aceita |
| `health` | Função que diz se o serviço pode trabalhar |
| `name` | Nome para `kylix_grpc:stop/1`, quando há mais de um |

Com `kylix_grpc:handlers([{S, loja}], #{})` na opção `handlers` do [`kylix_flash:run`](FLASH.md#o-servidor), o serviço atende na mesma porta de um site. Para chamadas que ficam mais de um minuto em silêncio, junte `cowboy => #{idle_timeout => infinity}`.

Uma chamada tem um processo só dela. Ele termina quando o prazo do cliente passa ou quando o cliente desiste.

**Kubernetes:** o serviço `grpc.health.v1.Health` já responde, e uma sonda `grpc:` funciona sem escrever nada.

## Cliente

```erlang
{ok, S} = kylix_protobuf:load(~"loja.proto"),
{ok, C} = kylix_grpc:connect(~"http://localhost:50051", S),
{ok, #{texto := T}} = kylix_grpc:call(C, ~"loja.Loja/PlaceOrder", #{id => 7, item => ~"chá"}, #{timeout => 1000}),
{error, {invalid_argument, _}} = kylix_grpc:call(C, ~"loja.Loja/PlaceOrder", #{id => 8}).
```

Vários processos podem usar a mesma conexão. As opções de `connect/3` são as do [`kylix_http2`](HTTP2.md), mais `max_message` e `metadata`. As de uma chamada são `timeout`, `metadata` e `compress`.

Quando um dos lados tem muitas mensagens:

```erlang
{ok, Call} = kylix_grpc:open(C, ~"loja.Loja/Watch"),
ok = kylix_grpc:send(Call, #{id => 7}),
ok = kylix_grpc:finish(Call),
kylix_stream:each(kylix_grpc:messages(Call), fun(#{texto := T}) -> io:format("~ts~n", [T]) end).
```

`next/1` lê uma mensagem por vez, `send/2` pode ser usado a qualquer momento, e `cancel/1` desiste.

## Só as mensagens

O `kylix_protobuf` serve também sem gRPC:

```erlang
Bytes = kylix_protobuf:encode(S, ~"loja.Pedido", #{id => 7}),
{ok, #{id := 7, item := ~""}} = kylix_protobuf:decode(S, ~"loja.Pedido", iolist_to_binary(Bytes)).
```

| No `.proto` | No Kylix |
|---|---|
| `string`, `bytes` | Binário. Em `string`, tem de ser UTF-8 |
| Inteiros, `bool`, `double`, `float` | Inteiro, `true` ou `false`, número com vírgula |
| `enum` | Átomo com o nome. Um número que o arquivo não conhece fica como número |
| `repeated`, `map` | Lista, mapa |
| Mensagem, `optional`, `oneof` | Só está no mapa se veio |
| Os outros campos | Sempre no mapa, com o valor padrão se não vieram |

Ao escrever, um campo que não existe ou um valor que não cabe é um erro que diz o caminho, como `{bad_field, [items, price], ~"x"}`. Os átomos vêm só do `.proto`, nunca dos bytes recebidos.

## Verificação

`make test-grpc` tem 28 provas, no Kylix e no Erlang oficial: os exemplos da documentação do Protocol Buffers, 3.000 mensagens estragadas ao acaso, os quatro tipos de chamada, prazo, desistência, 200 chamadas ao mesmo tempo, mensagens grandes demais, gzip e TLS.

`make test-grpc-others` tem 18 provas com outras implementações, e usa o Docker: os clientes `grpcurl` (Go) e `grpc_cli` (C++) com o nosso servidor, e o nosso cliente com o servidor `grpcbin` (Go).

## O que falta

- **Reflexão:** `grpcurl` e outros precisam do arquivo `.proto`, porque o servidor não o descreve.
- **`Watch` da verificação de saúde.** O Kubernetes usa só o `Check`.
- **proto2:** é lido, mas sem `group` nem extensões.
- **Novas tentativas e divisão de carga** no cliente.
- **Campos desconhecidos** são ignorados, e não voltam ao escrever a mensagem.
