# kylix_stream

Dados que chegam aos poucos, passam por etapas e saem no ritmo de quem os usa. Fica em [`lib/kylix_stream.ks`](../lib/kylix_stream.ks) e roda no Kylix e no Erlang oficial.

```erlang
%% Quantas linhas de um arquivo de qualquer tamanho têm "error"
{ok, N} = kylix_stream:fold(
    [{file, "/var/log/syslog"}, lines, {filter, L -> binary:match(L, "error") =/= nomatch}],
    fun(_, N) -> N + 1 end, 0).
```

Um fluxo é uma lista: primeiro a fonte, depois os passos. **Nada é lido antes de alguém pedir.** Um arquivo maior que a memória passa em pedaços, e um leitor lento faz o outro lado da conexão esperar.

## Usar

| Função | Efeito |
|---|---|
| `fold(Fluxo, F, Acc)` | Percorre tudo no seu processo: `{ok, Acc}` ou `{error, Motivo}`. Um erro de `F` é uma exceção sua, e o fluxo é fechado antes |
| `each(Fluxo, F)`, `to_list(Fluxo)` | O mesmo, para cada item e para uma lista |
| `start(Fluxo)` | Começa e devolve `{Pid, Ref}` |
| `ask(S, N)` | Pede mais N itens. Só então eles chegam, como mensagens |
| `next(S)` | Pede um item e espera: `{ok, Item}`, `done` ou `{error, Motivo}` |
| `stop(S)` | Fecha tudo. Depois dela não chega mais nada |
| `share(Fluxo)`, `unshare(Pid)` | Um fluxo para vários leitores, pela fonte `{shared, Pid}` |

Com `ask/2`, em um `gen_server` por exemplo:

```erlang
{stream, Ref, Itens}                    %% nunca mais do que foi pedido
{'DOWN', Ref, process, _, normal}       %% acabou
{'DOWN', Ref, process, _, Motivo}       %% falhou
```

O fim chega uma vez, sempre por último, mesmo se o fluxo for morto. O que veio antes de uma falha da fonte é entregue antes dela. Quem pediu 10 itens de uma fonte com 10 só descobre o fim ao pedir de novo.

## Fontes

| Fonte | O que entrega |
|---|---|
| `{file, Caminho}` | Os bytes, em pedaços de 64 KB |
| `{follow, Caminho}` | O mesmo, e depois o que for acrescentado, como `tail -f`, até o arquivo perder o nome. Só no Kylix |
| `{list, L}` | Os itens de uma lista |
| `{unfold, F, Estado}` | O que `F` faz: `{Item, Estado}` ou `done` |
| `{every, Ms}` | 1, 2, 3… Os que ninguém pediu a tempo não são criados |
| `{tcp, Socket}` | O que chega. O socket tem de ser seu, passivo e em modo `binary`; o fluxo passa a ser o dono e o fecha |
| `{tcp, Host, Porta}` | O mesmo, conectando antes |
| `{program, Caminho, Args}` | O que o programa escreve. Um código diferente de 0 é uma falha |
| `{inbox, Inicio, Ler}` | Mensagens. `Inicio()` roda no processo do fluxo e pede os avisos; `Ler(Mensagem)` devolve `{ok, Item}`, `ignore` ou `done` |
| `{merge, [Fluxo]}` | Vários ao mesmo tempo, cada um na sua ordem |
| `{retry, Vezes, Ms, Fluxo}` | Recomeça do início após uma falha, esperando o dobro a cada vez. Um item entregue zera a conta |
| `{Modulo, Args}` | Uma fonte sua, com o *behaviour* `kylix_stream`: `open/1`, `pull/1`, `message/2` e `close/1` |

## Passos

| Passo | Efeito |
|---|---|
| `{map, F}`, `{filter, F}`, `{expand, F}` | Troca cada item, escolhe itens, faz vários de um |
| `{scan, F, Acc}` | O acumulado até cada item |
| `{take, N}`, `{drop, N}` | Os primeiros N, ou todos menos eles. `take` fecha a fonte |
| `lines`, `{lines, Max}` | Linhas, sem o `\n`. Uma com mais de 1 MB (ou `Max`) é uma falha, e não memória que cresce |
| `{split, F}` | Registros de qualquer formato. `F(Bytes)` devolve `{Completos, Resto}`. Se sobrar algo no fim, o último item é `{rest, Bytes}` |
| `{buffer, N}`, `{buffer, N, Ms}` | Listas de até N itens, ou do que veio em `Ms` |
| `{debounce, Ms}` | Só o último, quando nada mais chega por `Ms` |
| `{throttle, Ms}` | No máximo um a cada `Ms`; os outros são descartados |
| `{timeout, Ms}` | Falha com `timeout` se quem pediu esperar mais do que isso, também quando a função de um `unfold` fica parada |
| `{queue, N, Politica}` | O que fazer com uma fonte que não espera (abaixo) |

## Fontes que não esperam

Um arquivo ou uma conexão espera. Uma mensagem de `inbox` já chegou. Se ninguém pede, ela fica guardada até o limite, que sem `queue` é de 1000:

| Política | Quando passa do limite |
|---|---|
| `fail` (padrão) | O fluxo acaba com `{overflow, N}` |
| `drop_old` | Perde os mais antigos |
| `drop_new` | Perde os mais novos |

Uma perda nunca é silenciosa: no lugar dos itens perdidos vem `{lost, Quantos}`.

Recarregar a configuração uma vez só, depois que o editor terminar:

```erlang
kylix_stream:each(
    [{inbox, fun() -> kylix_events:watch("/etc/app", [close_write, moved_to]) end,
             fun({file_event, _, _, _}) -> {ok, mudou}; (_) -> ignore end},
     {debounce, 200}],
    fun(_) -> recarregar() end).
```

## O que saber antes de usar

- **O limite é em itens, e não em bytes.** `fold` e `each` mantêm até 200 itens adiantados. Se cada um for grande, peça menos: `kylix_stream:each(Fluxo, F, #{ahead => 4})`.
- **O texto de um item pode segurar o pedaço de onde veio.** Uma linha é uma parte dos 64 KB lidos. Para guardar poucas por muito tempo, use `{map, fun binary:copy/1}`.
- **`{program, _, _}`: o programa espera só no Kylix.** A VM para de ler quando o processo está atrasado. No Erlang oficial, o que o programa escreve se acumula.
- **`{tcp, Socket}` é só para o início de um fluxo**, e não dentro de `merge` ou `retry`.
- **Uma falha em um passo** encerra o fluxo com o mesmo motivo que um processo teria, `{Erro, Pilha}`, e os itens do mesmo pedaço se perdem.
- **`share`:** cada leitor recebe a partir de quando chegou, e o mais lento dita o ritmo de todos.

## Como foi feito

Cada fluxo é **um processo com todos os passos**, e não um por passo. Os itens passam em grupos pelas funções. `merge`, `retry` e `share` usam um fluxo dentro do outro, com o mesmo pedido de itens.

O processo só lê da fonte quando deve itens e não tem nenhum pronto. Enquanto ninguém pede, ele não tira da caixa de mensagens o que a fonte mandou. É ali que a VM vê o atraso e deixa de ler o programa. Um socket usa `{active, once}`, então o TCP segura quem envia.

O processo vigia quem o começou e fecha tudo se ele terminar.

## Medidas

Arquivo de 105 MB com 2,5 milhões de linhas, `KYLIX_TARGET=8MB`:

| | Tempo |
|---|---:|
| Ler tudo | 0,02 s |
| Contar as linhas com `lines` | 0,30 s |
| O mesmo, com `map` e `filter` | 0,43 s |
| Contar as linhas com `file:read_line/1` | 1,12 s |

O processo inteiro ocupou no máximo 16 MB, dos quais cerca de 14 já ocupava antes de começar.

O primeiro uso real é o Kaptain, que lê o registro de mudanças em disco ao iniciar. Com um registro de 13 MB e alvo de 8 MB, a partida caiu de 215 para 90 ms. Com 128 MB de alvo, o pico de memória caiu de 27,8 para 17,6 MB, e o tempo subiu de 57 para 82 ms.

Os testes são `make test-stream`.
