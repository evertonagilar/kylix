# Proposta: aplicações web em Kylix

**Estado: desenho aprovado em 26/12/2026, em implementação.** O andamento está na issue #118. Reúne o desenho das rotas, dos eventos, do envio em pedaços e dos métodos do pedido. O que existe hoje está em [FLASH.md](FLASH.md).

## O resultado

```erlang
-module(vote).
-export([index/1, health/1]).

index(Req) get "/" -> page(Req, 200, voter(Req), chosen(Req));
index(Req) post ->
    Vote = Req.form()?."vote",
    Vote in [~"a", ~"b"] orelse Req.abort(400),
    Voter = voter(Req),
    case votes_queue:publish(#{voter_id => Voter, vote => Vote, time => os:system_time(microsecond)}.to_json()) of
        {ok, _} -> page(Req, 200, Voter, Vote);
        {error, _} -> page(Req, 503, Voter, chosen(Req), "Your vote was not received. Please try again.")
    end.

health(_) get "/health" -> votes_queue:connected() ? ~"ok\n" : {503, ~"no RabbitMQ\n"}.
```

Tudo vira Erlang comum. O `-route` continua valendo, em `.ks` e em `.erl`, e o `-export` continua sendo escrito por quem faz o módulo.

## 1. Rotas junto da função

Depois dos argumentos vêm os métodos HTTP e o caminho:

```erlang
item(#{method := M, args := #{id := Id}}) get, delete "/item/<int:id>" -> ...
healthz(_) get "/healthz", "/livez", "/readyz" -> ~"ok".
```

- O caminho vai na primeira cláusula e vale para todas. As outras dizem só o método.
- Uma cláusula sem diretiva atende qualquer método da função, como em Erlang.
- Com a diretiva, o método não pode ser um valor fixo no padrão. `index(#{method := ~"GET"}) post` não compila. Receber o método em uma variável pode.
- Faltou a função no `-export`, ou o método não existe: erro de compilação.
- `kylix_flash:routes(Modulo)` lista todas as rotas.

O compilador gera o `-route` logo depois do `-module`, porque o Erlang não aceita esse atributo entre funções.

## 2. Eventos

Um evento de uma rota tem o nome da função, um ponto e o nome do evento. Os do módulo inteiro são atributos.

```
-before → healthz.before → healthz → healthz.after → -after → envio → healthz.close
```

| Evento | Recebe | Devolve |
|---|---|---|
| `f.before(Req)`, `-before(g)` | o pedido | `ok`, `{ok, Req}` com dados a mais, ou uma resposta, que encerra ali |
| `f.after(Resposta, Req)`, `-after(g)` | a resposta e o pedido | a resposta, alterada ou não |
| `f.close(Motivo, Req)` | `done`, `gone` (o cliente desistiu) ou `{error, E}` | nada |

```erlang
-before(autorizar).

autorizar(Req) -> Req.session()?."user" === undefined ? {401, ~"entre primeiro"} : ok.
healthz.after(Resposta, _) -> Resposta.add_header(~"Cache-Control", ~"no-store").
```

- Em todos, **o que aconteceu vem primeiro**, e o pedido ou o estado vem por último, como em um `gen_server`.
- `after` roda sempre, também depois de um 401 ou de um 500.
- `after` roda antes do primeiro byte. Pode mudar o status e os cabeçalhos.
- `after` é palavra reservada: em `.erl`, o atributo é `-'after'(g)`.

**Não há um `gen_server` em uma rota comum.** O Cowboy cria um processo por pedido, e estes eventos são chamadas em sequência nele. Um `gen_server` atenderia um pedido de cada vez.

## 3. Envio e recebimento em pedaços

Quando os dados vão em um sentido só, usa-se um fluxo do [kylix_stream](STREAM.md):

```erlang
%% Para o cliente: como kubectl logs -f
logs(#{args := #{name := Nome}}) get "/pods/<name>/log" -> {stream, [{follow, arquivo(Nome)}]}.

%% Do cliente: um arquivo de qualquer tamanho
enviar(Req) put "/arquivos/<name>" ->
    {ok, F} = file:open(destino(Req), [write, raw]),
    defer file:close(F),
    ok = kylix_stream:each(Req.incoming(), Pedaco -> ok = file:write(F, Pedaco)),
    201.
```

| Resposta | Envia |
|---|---|
| `{stream, Fluxo}` | Os bytes, à medida que o cliente os lê |
| `{events, Fluxo}` | Um evento do navegador (`EventSource`) por item |
| `{json, Valor}` | JSON. Um mapa sozinho já é JSON; uma lista precisa disto, porque também pode ser um texto |

- Hoje `body` lê tudo para a memória, com limite de 1 MB por padrão. `incoming` lê aos poucos.
- Um erro no meio do envio não vira 500, porque o 200 já foi. A conexão é cortada, e `close` recebe `{error, E}`.

## 4. WebSocket

Aqui há um processo que vive muito e guarda estado, como um `gen_server`:

```erlang
conversa(#{args := #{id := Id}}) socket "/salas/<int:id>/chat" -> salas:entrar(Id, self()), {ok, Id}.

conversa.text(Texto, Id) -> salas:dizer(Id, Texto), {ok, Id}.
conversa.info({sala, Texto}, Id) -> {send, Texto, Id}.
conversa.timeout(Id) -> {close, Id}.
conversa.close(_, Id) -> salas:sair(Id, self()).
```

| Evento | Quando |
|---|---|
| `text(Texto, Estado)`, `binary(Bytes, Estado)` | Chegou uma mensagem do cliente |
| `info(Mensagem, Estado)` | Chegou uma mensagem de outro processo |
| `timeout(Estado)` | Nada chegou no tempo pedido |
| `close(Motivo, Estado)` | A conexão acabou |

| Resposta | Efeito |
|---|---|
| `{ok, Estado}` | Continua |
| `{ok, Estado, 30_000}` | Continua, e chama `timeout` se nada chegar em 30 s, como no `gen_server` |
| `{send, Mensagem, Estado}` | Envia |
| `{stream, Fluxo, Estado}` | Envia aos poucos, e continua recebendo |
| `{close, Estado}` | Encerra |

A próxima mensagem só é lida quando o evento anterior termina. Quem envia rápido demais espera, e a memória não cresce. `kubectl exec` e `kubectl cp` usam WebSocket e cabem nesta forma: a entrada chega em `binary` e a saída vai em `{stream, ...}`.

O mesmo formato serviria para o cliente, com o Gun por baixo. É o que o klink precisa.

## 5. Métodos do pedido e da resposta

| Do `Req` | |
|---|---|
| Ler | `form()`, `json()`, `body()`, `session()`, `header(Nome)`, `cookie(Nome)` |
| Ler aos poucos | `incoming()` |
| Responder | `reply(Status, Corpo)`, `render(Modelo, Valores)`, `redirect(Url)`, `abort(Status)`, `url_for(Funcao)` |

| Da resposta | |
|---|---|
| Alterar | `status(S)`, `add_header(Nome, Valor)`, `set_session(Mapa)`, `set_cookie(Nome, Valor)`, `delete_cookie(Nome)` |

- São `-type_helper`, em dois módulos novos, `kylix_request` e `kylix_response`. As funções de hoje em `kylix_flash` continuam.
- Em um módulo com rotas, o compilador os inclui sem `-use_helper`.
- `Req.method` é um dado que já está lá. `Req.form()` faz um trabalho.
- Uma função do próprio módulo tem preferência sobre um método. O compilador avisa quando os nomes coincidem.
- `kylix_request:new(post, "/", #{form => #{~"vote" => ~"a"}})` cria um pedido para testes sem servidor.

## 6. JSON

O módulo `json` do OTP continua sendo quem faz o trabalho. Os tipos ganham dois métodos, no estilo de `to_integer` e `to_map`:

```erlang
#{nome => ~"Ana", idade => 30}.to_json()     %% ~"{\"nome\":\"Ana\",\"idade\":30}", a ordem das chaves pode variar
~"{\"a\": 1}".from_json()                    %% #{~"a" => 1}
Req.json()                                   %% o corpo do pedido; se for inválido, responde 400
```

- O resultado é igual ao de `json:encode/1` e `json:decode/1`. Um texto inválido é uma exceção, como em `to_integer`.
- Valem as regras do `json`: `"abc"`, sem o `~`, é uma lista de números; `undefined` vira o texto `"undefined"`, e o nulo é `null`; uma tupla, como uma data, é um erro.
- Já funciona hoje: `Mapa.json:encode()`.

## Decisões

1. **Aplicação ociosa:** `-idle({30_000, dormir})` fica para depois, junto com os pods que dormem no Kaptain.
2. **Pedido que demora demais:** o limite vale para o módulo inteiro, é uma opção do `run` e responde 503. Um fluxo e um `socket` não contam: neles, demorar é normal.
3. **`'__type__'` no JSON:** `to_json` tira a marca.
4. **HTTPS:** uma opção do `run`, `tls => #{cert => ..., key => ...}`, com HTTP/2 quando o navegador aceitar.

## Ordem

1. **Feito.** O defeito do `HEAD`, que existe hoje: a função recebe `method` como `HEAD`, e uma que só aceita `GET` responde 500.
2. **Feito.** `to_json` e `from_json`.
3. **Feito.** Rotas junto da função, e os métodos do `Req` e da resposta.
4. **Feito.** `before`, `after`, `close`, HTTPS e o limite de tempo.
5. **Feito.** `{stream, ...}`, `{events, ...}` e `incoming`.
6. **Feito.** `socket`.
7. **Feito.** O cliente de WebSocket, com o Gun: `kylix_flash:connect`.

**Como validar:** reescrever o `vote.ks` e o `result.ks` da votação, as 31 rotas e o `kubectl exec` do Kaptain. O código precisa ficar menor e mais claro. Medir o custo por pedido e a memória por WebSocket, com alvo de 8 MB.
