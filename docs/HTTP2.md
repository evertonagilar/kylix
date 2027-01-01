# HTTP/2: servidor e cliente

O HTTP/2 leva muitos pedidos ao mesmo tempo em uma conexão só, e cada corpo pode ir e vir aos poucos, nos dois sentidos.

## Servidor

Um site do [`kylix_flash`](FLASH.md) já fala HTTP/2:

- com `tls`, para o cliente que pedir (navegadores, `curl`, gRPC);
- sem TLS, para o cliente que já sabe disso, como `curl --http2-prior-knowledge`.

Nada muda nas rotas. Uma resposta pode começar antes do fim do pedido:

```erlang
eco(Req) post "/eco" -> {stream, Req.incoming() ++ [{map, D -> D.string:uppercase()}]}.
```

Cada parte volta assim que chega.

## Cliente

`kylix_http2` precisa do `cowlib` no programa (o Cowboy já o traz).

```erlang
{ok, C} = kylix_http2:connect("https://api.exemplo.br"),
{ok, R} = kylix_http2:request(C, "GET", "/pedidos/7", [{"accept", "application/json"}]),
200 = R.status,
Pedido = R.body.from_json().
```

Vários processos podem usar a mesma conexão ao mesmo tempo.

| Opção de `connect/2` | O que faz |
|---|---|
| `tls` | Opções do `ssl`, como `#{cacertfile => "ca.pem"}`. O certificado do servidor é sempre conferido |
| `timeout` | Prazo para abrir a conexão. O padrão é 10 s |
| `window` | Quanto de um corpo pode chegar antes de alguém ler. O padrão é 256 KB por pedido |
| `ping` | De quanto em quanto tempo perguntar se o servidor está vivo. O padrão é 30 s |

`http://` usa HTTP/2 sem TLS. Um servidor que não fala HTTP/2 dá `{error, not_http2}`.

### Corpos aos poucos

```erlang
{ok, S} = kylix_http2:open(C, "POST", "/envio", [{"content-type", "text/csv"}]),
ok = kylix_http2:send(S, Parte1),
ok = kylix_http2:send(S, Parte2),
ok = kylix_http2:finish(S),
{ok, 200, Cabecalhos} = kylix_http2:answer(S),
{ok, Dados} = kylix_http2:next(S).       % depois done
```

| Função | O que faz |
|---|---|
| `open(C, Metodo, Caminho, Cabecalhos)` | Começa um pedido. Se o servidor não aceita mais um agora, espera a vez |
| `send(S, Dados)` | Envia uma parte. Só volta quando há espaço para outra |
| `finish(S)` | O corpo do pedido acabou |
| `answer(S, Prazo)` | `{ok, Status, Cabecalhos}` |
| `next(S, Prazo)` | `{ok, Dados}`, `done` ou `{error, Motivo}` |
| `trailers(S)` | Os cabeçalhos que vêm depois do corpo, como os do gRPC |
| `body(S)` | O corpo como fonte de um [`kylix_stream`](STREAM.md) |
| `cancel(S)` | Desiste do pedido e avisa o servidor. Use também ao terminar, para liberar o que a conexão guarda dele |
| `info(C)` | Quantos pedidos estão abertos e quanto há na memória |

Um prazo que acaba dá `{error, timeout}` e nada se perde: pergunte de novo.

- **Quem lê devagar segura só o próprio servidor.** Os outros pedidos da conexão seguem.
- **Um pedido é do processo que o abriu.** Se ele termina, o pedido é cancelado. A conexão termina com quem chamou `connect`.
- **`{error, refused_stream}`** diz que o servidor não chegou a fazer o pedido. Pode ser repetido em outra conexão.

## Limites

- Não há reconexão automática nem HTTP/1.1. Para HTTP/1.1, use o `httpc` do Erlang.
- O cliente recusa o que o servidor empurra sem pedido (*server push*) e não envia *trailers*.
- WebSocket sobre HTTP/2 não foi feito.

## O que foi testado

- **Servidor:** os 146 casos do [h2spec](https://github.com/summerwind/h2spec), a ferramenta de conformidade da RFC 9113 e da RFC 7541: `make test-h2spec`.
- **Cliente e servidor:** `make test-http2`, no Kylix e no Erlang oficial. Conversa nos dois sentidos, 300 pedidos ao mesmo tempo, 32 MB em cada sentido com menos de 16 MB na memória (contando os dois lados), cancelamento, prazos, certificados, janela de 10 bytes, servidor que sai no meio, que erra ou que se cala.
- **Fora do Kylix:** o `curl` envia 400 MB em 1,5 s, na mesma máquina.

## Por dentro

As regras do protocolo são do `cow_http2_machine`, do `cowlib`, a mesma máquina de estados do Cowboy: ela não toca na rede, só recebe quadros e diz o que fazer. O `kylix_http2` cuida do resto, em dois processos por conexão.

- **A conexão** lê o socket e atende os pedidos por mensagens. Nunca espera.
- **O escritor** só grava no socket. Se os dois lados gravassem ao mesmo tempo no processo que lê, com os buffers cheios, nenhum continuaria.

A memória tem três freios:

| Onde | Limite |
|---|---|
| O que chega de um pedido | A janela dele. Ela é devolvida ao servidor a cada oitavo lido com `next`. Até 01/01/2027 era a cada metade, e com distância só metade da janela andava |
| O que sai de um pedido | `send` espera enquanto houver 64 KB dele na fila |
| O que sai da conexão | `send` espera enquanto houver 256 KB no escritor |

A janela da conexão, de 1 MB, é devolvida assim que os dados chegam. Por isso um pedido parado não para os outros.

O Gun, que o `kylix_flash:connect` usa para WebSocket, não serviu aqui: ele não avisa quando a janela de envio abre, e o que se envia se acumula na memória dele.

No servidor, o `kylix_flash` muda estas opções do Cowboy:

| Opção | Cowboy | `kylix_flash` | Por quê |
|---|---|---|---|
| `stream_window_data_threshold` | 16 KB | 0 | Um cliente com janela menor nunca receberia o corpo |
| `max_stream_buffer_size` | 8 MB | 256 KB (64 KB no gRPC) | É o que fica na memória para um cliente que lê devagar |
| `max_connection_buffer_size` | 16 MB | 25 MB (6,4 MB no gRPC) | Os 100 pedidos juntos. Com um limite menor, oito leitores lentos param todos os outros da conexão |
| `connection_window_margin_size` | 64 KB | 1 MB | Menos idas e voltas para renovar a janela |
| `stream_handlers` | `cowboy_stream_h` | mais o `kylix_flow` | Os dois casos abaixo |
| `max_received_frame_rate` | 10 mil em 10 s | 1 milhão em 10 s | Com o limite dele, quem envia mais de 16 MB por segundo é desconectado |

`Req.incoming()` entrega o que chegou, a partir de 1 byte. Antes juntava 64 KB ou esperava 5 s, o que travaria uma conversa. O modo `auto` do Cowboy 2.22 não serve: se o fim do corpo chega vazio quando ninguém está lendo, a leitura seguinte nunca termina.

### O que o `kylix_flow` faz

**1. Uma conversa não para as outras.** A conexão tem uma janela, que é o total de bytes que o outro lado ainda pode enviar em todos os pedidos somados. O Cowboy a renova por uma conta só: soma o que cada leitor pediu e desconta tudo o que chega. Assim, os dados de um pedido apagam da conta o que os outros tinham pedido. Se um pedido que ninguém lê gasta o resto da janela, quem espera dados em outro pedido fica parado até o prazo da leitura, que é de 5 segundos.

O defeito apareceu no KLink, um projeto que leva muitas conexões dentro de uma só. O `kylix_flow` é um *stream handler* do Cowboy. Quando chegam dados e há outro pedido esperando, ele repete o pedido de quem espera, e a janela é renovada. Um pedido que ninguém lê continua parando na própria janela.

| 8 conversas de gRPC, 5 MB em cada sentido | Tempo da última |
|---|---|
| Antes | 20,6 s |
| Depois | 1,3 s |

| Uma pergunta por vez, ao lado de 20 conversas que ninguém lê | Maior espera |
|---|---|
| Só com a margem de 1 MB | 4996 ms |
| Com o `kylix_flow` | 59 ms |

**2. O fim de um corpo não se perde.** Um corpo enviado aos poucos termina com um quadro vazio. Se a janela do cliente acaba exatamente no último byte, esse quadro fica para sempre na fila do `cowlib`, e o cliente espera sem fim. Acontece também no Erlang oficial, até a versão 2.24 do `cowlib` ([#135](https://github.com/evertonagilar/kylix/issues/135)). As janelas que os programas usam são múltiplas de 1024 ou de 65535. Quando o total enviado chega a um desses tamanhos, o `kylix_flow` segura o último byte por até 20 ms, e o fim sai junto com ele. A janela da *conexão*, que as respostas grandes de um mesmo cliente dividem, não é visível dali: se ela está em zero quando um corpo enviado aos poucos termina, o fim ainda pode se perder. Quem sabe o tamanho evita isso mandando o fim com a última parte, como fazem uma resposta inteira do `kylix_flash`, o `kylix_http2:request` e o KProxy.

**3. Quem escolhe uma janela a recebe de volta aos poucos.** O Cowboy só renova a janela de um pedido quando ela acaba por completo. Quem envia um corpo grande manda uma janela, para e espera uma ida e volta da rede. Com `initial_stream_window_size` e `stream_window_margin_size` nas opções do Cowboy, o `kylix_flow` a renova a cada margem lida. `stream_window_update_threshold` precisa ser a diferença entre as duas. O que ninguém lê não é renovado, então a janela continua sendo o limite de memória de um leitor parado. Use isso em um servidor que recebe muito de longe:

```erlang
cowboy => #{initial_stream_window_size => 524288, stream_window_margin_size => 65536, stream_window_update_threshold => 458752}
```

Do segundo item resta um caso: um cliente que não lê, com a janela acabada, e um corpo cujo fim só é conhecido mais de 20 ms depois do último pedaço.
