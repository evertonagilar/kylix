# kylix_reconcile

Biblioteca para programas que levam um conjunto de coisas ao estado desejado: controladores, sincronizadores, operadores do Kubernetes. Fica em [`lib/kylix_reconcile.ks`](../lib/kylix_reconcile.ks), na aplicação `kylix`, e também funciona no Erlang oficial. Não depende de nenhum outro programa.

Você escreve como ajustar **uma** coisa. A biblioteca decide quando.

```erlang
-module(copias).
-behaviour(kylix_reconcile).
-export([init/1, keys/1, event/2, reconcile/2]).

init(Pasta) -> {ok, Pasta}.
keys(Pasta) -> {ok, Nomes} = file:list_dir(Pasta), Nomes.
event({mudou, Nome}, _) -> [Nome];
event(_, _) -> [].

reconcile(Nome, Pasta) ->
    case file:copy(filename:join(Pasta, Nome), filename:join("/copia", Nome)) of
        {ok, _} -> ok;
        {error, enoent} -> file:delete(filename:join("/copia", Nome)), ok;
        {error, Why} -> {error, Why}
    end.
```

```erlang
{ok, P} = kylix_reconcile:start_link(copias, "/dados", #{workers => 2}),
P ! {mudou, "a.txt"}.
```

## O que o módulo define

| Função | Quando é chamada | Devolve |
|---|---|---|
| `init(Args)` | Na partida, no processo da biblioteca. É o lugar de pedir avisos | `{ok, Ctx}` ou `{stop, Motivo}` |
| `keys(Ctx)` | Na partida e em cada releitura | Todas as chaves |
| `event(Mensagem, Ctx)` | A cada mensagem recebida | As chaves que ela atinge |
| `reconcile(Chave, Ctx)` | Quando é a vez da chave, em um processo próprio | `ok`, `{again, Ms}` ou `{error, Motivo}` |

A chave é qualquer termo. **O aviso só diz que algo pode ter mudado:** `reconcile/2` precisa ler o estado atual. Assim, um aviso repetido não faz mal.

## O que a biblioteca garante

- **Junta avisos.** Cem avisos da mesma chave antes da vez dela dão uma execução só.
- **Uma vez por chave.** A mesma chave nunca roda duas vezes ao mesmo tempo. Se chegar um aviso durante a execução, ela roda mais uma vez em seguida.
- **Falha isolada.** Exceção, saída ou `{error, _}` contam como falha só daquela chave, que tenta de novo depois de uma espera. A espera dobra a cada falha e volta ao início no primeiro sucesso.
- **Aviso encurta a espera.** Uma mudança posterior dá a vez na hora. Se o aviso chegou durante a execução que falhou, a espera continua, porque ele pode ter sido causado por ela.
- **Parada, não gasta CPU.** Não há verificação periódica, a não ser que você peça com `resync` ou `{again, Ms}`.

## Opções

| Opção | Padrão | Significado |
|---|---|---|
| `workers` | 4 | Chaves que rodam ao mesmo tempo |
| `delay` | 10 | Quantos ms um aviso espera por outros |
| `min_backoff`, `max_backoff` | 100, 30000 | Espera depois da primeira falha, e a maior |
| `resync` | `infinity` | Intervalo em ms entre duas leituras de `keys/1` |
| `on_error` | escreve no `logger` | `fun(Chave, Motivo, Falhas)` |

## Outras funções

- `add(P, Chave)` dá a vez a uma chave, e `resync(P)`, a todas.
- `settle(P)` espera até não haver nada para fazer agora. Serve para testes. O que aguarda um tempo não conta.
- `info(P)` devolve quantas chaves estão na fila, rodando, falhando e aguardando, e o total de execuções.

O Kaptain usa a biblioteca em todos os seus controladores e no agendador.
