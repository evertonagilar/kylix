# Kylix Query Providers

Arquitetura comum de fontes declarativas para o Kylix Query (RFC `#181`, coordenada com `#166`, `#155` e `#178`).

```text
   Kylix Query (lista / mapa / YAML / JSON / SQL / custom / lazy from)
                                |
                   Parser e inferência (#152/#171)
                                |
            +-------------------+-------------------+
            |                                       |
   fast path nativo                      kylix_query_provider
  (list, range, string,                  describe / capabilities /
   binary, set, ets)                     plan / execute / explain
                                                    |
                                  +-----------------+-----------------+
                                  |                 |                 |
                             kylix_yaml        kylix_json       db / custom
                             (multi-doc,       (OTP json,       (SQL pushdown,
                              ** glob)          ** glob)         paged stream)
                                  |                 |                 |
                                  +-----------------+-----------------+
                                                    |
                                        kylix_stream:pipeline()
                                    (demanda, backpressure, close)
```

## 1. Contrato `-behaviour(kylix_query_provider)`

O módulo [`lib/kylix_query_provider.ks`](../lib/kylix_query_provider.ks) separa planejamento de execução:

- `describe(Source, Context) -> {ok, SourceMetadata} | {error, Reason}` *(opcional)* — retorna esquema, limitação (`finite | unbounded | unknown`), ordem, `remote` e dialeto, sem abrir conexões de rede na compilação.
- `capabilities(Metadata) -> Capabilities` *(opcional)* — declara operadores suportados (`filter`, `project`, `limit`, `offset`, `sort`, `group`, `having`, `join`, `distinct`, `set_op`, `pushdown_limit_after_filter`).
- `plan(Source, LogicalSubplan, Context) -> {ok, PhysicalPlan, ResidualPlan, Guarantees} | {unsupported, Reason} | {error, Reason}` *(opcional)* — separa operações aplicadas na origem das residuais locais.
- `execute(PhysicalPlan, BoundParameters, Context) -> {ok, kylix_stream:pipeline()} | {error, Reason}` — retorna um pipeline compatível com [`kylix_stream`](STREAM.md).

### Regras conservadoras de segurança do planner

- **Sem `LIMIT` antes de filtro residual:** `plan_query/3` move automaticamente qualquer `limit` empurrado para o residual local quando permanece um `filter` residual.
- **Sem varredura remota silenciosa:** quando `Metadata.remote === true` e `Policy.allow_local === false`, qualquer operação residual ou `{unsupported, Reason}` falha com `{error, {unsupported_plan, Mod, ...}}`.
- **Orçamento explícito em `collect/2`:** aplica `max_rows` (padrão `100000`) e `max_bytes` (padrão `64 MiB`), e recusa fontes `unbounded` sem limite finito.
- **Sem vazamento de segredos:** `explain/3` e erros passam por `redact/1`, mascarando chaves contendo `password`, `passwd`, `secret`, `token`, `authorization`, `api_key` e `apikey`.

## 2. Criando um provider customizado

Não é necessário alterar a gramática do compilador. Basta implementar `execute/3` (e opcionalmente `describe/2`, `capabilities/1`, `plan/3`):

```erlang
-module(inventory).
-behaviour(kylix_query_provider).
-export([source/1, execute/3]).

source(Rows) ->
    kylix_query_provider:source(?MODULE, Rows, #{schema => json, name => "inventory"}).

execute(Src, _BoundParams, _Context) ->
    {ok, [{list, kylix_query_provider:args_of(Src)}]}.
```

Uso em qualquer consulta:

```erlang
Names = [from R in inventory:source(Rows)
         where R."active" === true
         select R."name"].
```

Para fontes paginadas ou contínuas, implemente `-behaviour(kylix_stream)` (`open/1`, `pull/1`, `message/2`, `close/1`) e retorne `{ok, [{?MODULE, Args}]}` em `execute/3`. Um exemplo completo executável (incluindo stub de provider SQL remoto para `#166`) está em [`test/kylix_query_provider_test.ks`](../test/kylix_query_provider_test.ks).

## 3. Providers incluídos

| Módulo | API | Segurança / limites |
|---|---|---|
| `kylix_yaml` | `decode/1,2`, `decode_all/1,2`, `read/1,2`, `read_all/1,2`, `file/1,2`, `files/1,2`, `expand_glob/2` | Chaves binárias UTF-8 (zero criação de átomos), rejeita chaves duplicadas e tags `!`/`!!`, limites `max_bytes` (16 MiB), `max_docs` (10.000), `max_depth` (64), `max_files` (10.000), glob `**` determinístico sem shell e com proteção contra ciclos de symlink. Opção `provenance => true` anexa `path` e `index` sem sobrescrever campos do documento. |
| `kylix_json` | `decode/1`, `encode/1`, `read/1`, `read_docs/1,2`, `file/1,2`, `files/1,2` | Mantém o módulo `json` do OTP intacto; aplica `max_bytes`, glob `**` determinístico e opção `provenance => true`. |
| `kylix_csv` | `decode/1,2`, `read/1,2`, `file/1,2`, `files/1,2` | Parser RFC 4180 com suporte a BOM UTF-8, aspas/escapes `""`, quebras de linha em campos, delimitador configurável, `parse_numbers => true \| false` (padrão `false`), chaves binárias UTF-8, `max_bytes`/`max_rows`/`max_files`, glob `**` e `provenance => true`. |
| `kylix_http_query` | `json/1,2`, `get_json/1,2`, `next_link/1`, `redact_url/1`, `redact_headers/1` | Provider remoto (`remote => true`) sobre `inets`/`httpc` + `ssl` sem dependências externas; exige status `2xx`, suporta `items_path` (ex.: `<<"items">>` para envelopes Kubernetes/REST), paginação `Link: rel="next"` ou callback `next_page`, limites `timeout`/`max_bytes`/`max_pages`, rejeição com `allow_local => false` e redação de URL/headers sensíveis. |
| `kylix_k8s_query` | `connect/1,2`, `pods/1,2`, `deployments/1,2`, `services/1,2`, `resource/2,3`, `watch/2,3`, `build_url/3`, `redact_conn/1` | Provider Kubernetes read-only (`remote => true`, zero `kubectl`); paginação por token `continue` separada do `limit` lógico, pushdown conservador de `label_selector`/`field_selector`, tratamento de `410 Gone`, `watch/2,3` marcado `unbounded`/`one_shot` (somente `lazy from`) e redação de bearer tokens. |
| `kylix_db` | `connect/1,2`, `table/2,3`, `compile_sql/3`, `quote_ident/2`, `query/2,3`, `exec/2,3`, `transaction/2`, `backup/2,3`, `restore/2,3`, `diagnose/1` | Provider SQL parametrizado (`remote => true`, [DATABASE.md](DATABASE.md)); dialetos `postgres` (`$1`), `sqlite`/`mysql`/`odbc` (`?`), validação estrita de identificadores, pushdown conservador (sem `LIMIT` antes de filtro residual, `SELECT *` com residual), guarda de runtime via `kylix_native_deps`, declarações `-sql` nativas, migrações em `kylix_db_migration`, transações com `ROLLBACK` automático e adaptador plugável. |

## 4. `explain/3` (sem execução)

```erlang
{ok, PlanText} = kylix_query_provider:explain(
    SqlSrc,
    [{'filter', {eq, "namespace", "production"}}, {'limit', 10}],
    #{params => ["production"]}
).
```

Saída:

```text
Scan pods (postgres) [remote]
  provider: my_sql_provider
  schema: json
  pushed: Filter({eq,"namespace","production"}), Limit(10)
  residual: none
  bound parameter types: string
```

## 5. Integração com `#166` (bancos de dados)

O futuro provider SQLx/ODBC (`#166`) implementa este mesmo behaviour:

- `split_filter/2` divide listas de conjunções (`AND`) entre predicados empurrados para SQL e residuais locais (sem quebrar `OR`).
- Valores ficam sempre em parâmetros vinculados (`$1`, `?`), nunca interpolados no texto SQL.
- A resolução de dependências nativas (features Cargo, cache por ABI/target e lockfile) permanece isolada do contrato de consultas.

## 6. Testes

```bash
make test-query-provider
```

Executa as 15 suítes em `test/kylix_query_provider_test.ks` tanto na **VM Kylix** quanto no **Erlang/OTP oficial**.
