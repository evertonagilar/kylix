# Chave e valor (`-kv`, `kylix_kv`)

Uma **store** guarda valores por chave, com tipos nos dois lados: caches, preferências, o estado de agentes, o inventário de um cluster, a deduplicação de pedidos. O programa diz os tipos. A configuração diz onde os valores ficam, e pode mudar sem mudar o programa.

O exemplo completo está em [`examples/estado`](../examples/estado): agentes, nós e preferências.

## 1. Declarar e usar

```erlang
-module(inventory).
-export([restock/2, missing/0]).

-type product :: #{
    name := string,
    price := float,
    stock := non_neg_integer
}.

-kv(products, string, product).

-spec restock(string(), pos_integer()) -> {ok, product()} | {error, kylix_kv:kv_error}.
restock(Id, N) ->
    kylix_kv:update(products, Id, P -> P#{stock := P.stock + N}).

-spec missing() -> [string()].
missing() -> [from P in products where P.stock === 0 select P.name].
```

`-kv(nome, Chave, Valor)` pode estar em qualquer módulo da aplicação, e todos os módulos da aplicação usam a store pelo nome. O nome é único na aplicação, também entre os `-configfile`.

- Os tipos têm nome e não têm argumentos: `string`, `integer`, um tipo do módulo, ou `outro:tipo`. Para `[string]`, declare um `-type`.
- `any`, `term` e `dynamic` são recusados: uma store diz o que tem.
- `products.name` não compila. Ler e escrever é sempre uma chamada, porque pode falhar.
- O átomo continua a existir entre aspas, `'products'`, com as mesmas regras de um [contexto](CONFIG.md).

O compilador recusa a chave ou o valor do tipo errado, e a biblioteca confere de novo, antes de gravar, o que ele não pôde ver. O que é lido também é conferido.

## 2. As operações

| Chamada | O que faz |
|---|---|
| `get(S, K)` | `{ok, V}` ou `{error, not_found}` |
| `get_versioned(S, K)` | `{ok, V, Versao}` |
| `exists(S, K)` | `{ok, true}` ou `{ok, false}` |
| `put(S, K, V)` | Grava |
| `put(S, K, V, #{if_absent => true})` | Cria; se já existe, `{error, conflict}` |
| `put(S, K, V, #{ttl => 60})` | Grava com fim em 60 segundos |
| `compare_and_set(S, K, Versao, V)` | Grava só se ninguém mudou desde aquela versão |
| `update(S, K, F)` | Lê, calcula e grava, sem perder a mudança de outro |
| `increment(S, K)`, `increment(S, K, N)` | O mesmo para uma store de inteiros; a chave que não existe começa em 0 |
| `delete(S, K)`, `delete(S, K, Versao)` | Apaga; a primeira aceita o que não existe |
| `scan(S, #{limit => 100, cursor => C})` | Uma página: `{ok, #{entries, next}}` |
| `entries(S)` | Todos os pares `{K, V}`, até `max-rows` |
| `watch(S)`, `change_of(S, Mensagem)`, `unwatch(S, W)` | As mudanças, onde o provider sabe avisar |
| `capabilities(S)` | O que o provider garante |

A função de `update/3` pode rodar mais de uma vez, quando outros mudam a mesma chave: ela só calcula, e não tem efeitos.

### Os erros

| Erro | O que se sabe |
|---|---|
| `not_found` | O provider respondeu: a chave não existe, ou o prazo dela acabou |
| `conflict` | Outro mudou antes |
| `unavailable` | O provider não respondeu, e **nada mudou** |
| `timeout` | Ninguém sabe se a mudança foi feita |
| `invalid_value`, `invalid_key` | Não é do tipo da store; em uma leitura, foi gravado com outro tipo |
| `full`, `too_large` | Não cabe |
| `unsupported` | Este provider não tem isso |

Um provider parado nunca é tomado por uma chave que não existe. Depois de um `timeout`, leia antes de repetir, ou use `compare_and_set`.

### O fim de um valor

O prazo é em segundos. `ttl` na configuração vale para os valores novos; `#{ttl => N}` na chamada vale para aquele. **Gravar de novo não prolonga**: o valor mantém o fim que tinha, a não ser que a chamada diga outro `ttl`. `#{ttl => none}` tira o fim. O que acabou não volta.

### Consultas

`from P in products` lê os valores, e `from {K, P} in kylix_kv:entries(products)` lê os pares. A consulta traz a store inteira e filtra no programa. Por isso há um limite, `max-rows` (10000): passar dele é o erro `{query_error, {too_many_rows, Nome}}`, e nunca um resultado pela metade. Para mais do que isso, percorra com `scan/2`.

Em uma página, o que outros gravam no meio pode aparecer ou não. O que fica lá o tempo todo aparece uma vez. Uma página pode vir com menos do que o limite: só `next => none` diz que acabou.

## 3. Onde os valores ficam

A configuração tem um campo do tipo `kylix_kv:config()`:

```erlang
-type app_config :: #{kv := kylix_kv:config()}.
-configfile(config, app_config).
```

```yaml
kv:
  products:
    provider: sqlite
    url: "${PRODUCTS_URL:sqlite://./data/products.db}"
  carts:
    provider: redis
    url: "${REDIS_URL}"
    password: "${REDIS_PASSWORD}"
    timeout: 2s
  hits:
    provider: memory
    ttl: 1h
  locks:
    provider: distributed
```

Todas as stores estão na seção. Uma que falta, uma que o programa não tem e uma opção que o provider não conhece são erros, antes de o programa começar. Sem um campo `kv` no tipo, todas ficam em memória.

As stores abrem depois que os arquivos são lidos e antes dos eventos `nome.loaded`, que já podem usá-las. Quem as abre é o módulo com o `-configfile` ou, sem ele, o que tem `main/1` ou `start/2`. Se uma não abre, o programa não começa e nenhuma fica aberta.

| Opção | Para | Padrão |
|---|---|---|
| `provider` | todos | obrigatória |
| `ttl` | todos | sem fim |
| `max-rows` | todos: o limite de uma consulta | 10000 |
| `namespace` | todos: separa stores no mesmo lugar | `aplicacao/nome` |
| `max-entries` | `memory`, `distributed` | 100000 |
| `url` | `sqlite`, `redis` | obrigatória |
| `username`, `password` | `redis` | |
| `timeout` | `redis` | 5s |

### O que cada provider garante

| | `memory` | `sqlite` | `redis` | `distributed` |
|---|---|---|---|---|
| Continua depois que o programa termina | não | sim | depende da instalação | enquanto a maioria das réplicas estiver no ar |
| Outro programa vê | não | o que abre o mesmo arquivo, no mesmo computador | sim | as réplicas da aplicação |
| O Kylix replica | não | não | não | sim |
| `watch` | sim | não | não | sim |
| Relógio do prazo | do processo, não anda para trás | do computador | do servidor | de quem lidera, não anda para trás |

Em todos, uma mudança de uma chave é atômica, e quem lê depois da resposta vê o valor novo. Não há transação de várias chaves.

- **`memory`**: se o processo que guarda a tabela morre, a store responde `unavailable`. Uma tabela vazia diria que nada existiu.
- **`sqlite`**: as tabelas são `kylix_kv` e `kylix_kv_version`, criadas pela biblioteca. O arquivo pode ser o da aplicação.
- **`redis`**: pede o Redis 6.2 ou mais novo, com `maxmemory-policy noeviction`: um servidor que descarta chaves pode descartar a contagem das versões. `rediss://` usa TLS e confere o certificado. Um cluster do Redis não é aceito. O Kylix não promete durabilidade: `capabilities/1` responde `durable => false`.
- **`distributed`**: cada réplica tem tudo na memória, e uma mudança vale quando a maioria a tem. Sem a maioria, a resposta é `unavailable`. Quem são as réplicas é dito no ambiente, e sem isso o programa é uma réplica só: [CLUSTER.md](CLUSTER.md).

Trocar o provider não leva os dados. Para levar, abra os dois, leia com `scan/2` e grave.

### Limites

Uma chave tem até 1 KB e um valor até 1 MB, já codificados. Uma página tem até 1000 pares. Quem usa `watch` e deixa acumular 10000 mensagens recebe `overflow` e para de receber: leia a store de novo.

O valor é gravado no formato externo do Erlang, com um byte que diz a versão do formato. A leitura não cria átomos nem funções, e confere o tipo: um valor gravado por uma versão antiga do programa, com outro tipo, é `invalid_value`.

As senhas não aparecem nas mensagens de erro. Os valores ficam sem cifra: não guarde segredos em uma store.

## 4. Escrever um provider

Um módulo com `-behaviour(kylix_kv_provider)` recebe chaves e valores como bytes, e o nome dele vai em `provider:`. As regras de uma mudança, versão, condição e prazo, estão em `kylix_kv_provider:decide/4`. O provider lê o valor, pergunta a `decide/4` e grava a resposta sem ninguém no meio. Assim todos se comportam do mesmo modo. `test/kylix_kv_test.ks` tem os testes que servem para qualquer um.

## 5. Nos testes

```erlang
ok = kylix_kv:open(my_tests, [{inventory, 'products'}], none)
```

abre a store em memória, sem configuração, e `kylix_kv:close(my_tests)` a fecha. `make test-kv` roda os testes da biblioteca, `make test-kv-redis` os roda com um Redis em um contêiner, e `make test-cluster` testa as réplicas do `distributed`.
