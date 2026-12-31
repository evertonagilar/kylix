# Banco de dados e compilador SQL (`#166`, `#181`)

O módulo [`lib/kylix_db.ks`](../lib/kylix_db.ks) implementa o **Database Query Provider** (Estágio D da RFC [`#181`](QUERY_PROVIDERS.md)) e o compilador de dialeto SQL parametrizado (`#166`), sobre um adaptador plugável (`sqlx`, `odbc` ou adaptador de teste).

## 1. Uso com Kylix Query

```erlang
-include_lib("kylix/include/kylix_db.hrl").

{ok, Conn} = kylix_db:connect(#datasource{url = "sqlite:///dados/empresa.db"}),

Pods = kylix_db:table(Conn, "pods"),

Active = [from P in Pods
          where P.active === true
          orderby P.name
          select P.name].
```

Para leitura em cursor via [`kylix_stream`](STREAM.md):

```erlang
Rows = lazy from P in kylix_db:table(Conn, "pods")
       limit 10
       select P.name,
{ok, First10} = kylix_stream:to_list(Rows).
```

## 2. Dialetos, placeholders e segurança

| Dialeto | Placeholders | Aspas de identificador |
|---|---|---|
| `postgres` | `$1`, `$2`, ... | `"schema"."tabela"` |
| `sqlite` | `?` | `"tabela"` |
| `mysql` | `?` | `` `schema`.`tabela` `` |
| `odbc` | `?` | `"schema"."tabela"` |

- **Parâmetros vinculados sempre:** valores do usuário nunca são interpolados no SQL.
- **Validação estrita de identificadores:** nomes fora de `^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)?$` retornam `{error, {invalid_identifier, Ident}}`.
- **Pushdown conservador:** quando há filtro residual local, `kylix_db:compile_sql/3` mantém `SELECT *` (para preservar colunas necessárias ao residual) e move `LIMIT`/`OFFSET` para o residual local.
- **Política remota:** com `policy = #{allow_local => false}` no `#datasource{}`, predicados não traduzíveis são recusados sem varredura da tabela.
- **Guarda de runtime:** `connect/1` usa `kylix_native_deps:check_url_allowed/2` para rejeitar esquemas fora do conjunto de drivers compilados.

## 3. Transações (sem SQL textual público, `#239`)

As antigas funções `kylix_db:query_sql/3` e `kylix_db:exec_sql/3` foram removidas da API pública de aplicação. SQL escrito em módulos `.ks` usa exclusivamente declarações `-sql` (`kylix_db:query/2,3`, `kylix_db:exec/2,3`) ou Kylix Query (`kylix_db:table/2,3`):

```erlang
-sql active_items :: #{
    SELECT id
    FROM items
    WHERE active = :active
}.

{ok, Res} = kylix_db:transaction(Conn, fun(Tx) ->
    kylix_db:query(Tx, active_items(), #{active => true})
end).
```

Exceções ou retornos `{error, Reason}` dentro da função disparam `ROLLBACK` automático e devolvem `{error, {tx_rolled_back, Class, Reason}}`. Chamadas a `kylix_db:query_sql/3` ou `kylix_db:exec_sql/3` são rejeitadas em tempo de compilação com diagnóstico orientando a alternativa nativa.

## 4. Driver nativo SQLite via SQLx (`kylix-db-helper`)

O backend nativo SQLite é fornecido pelo binário auxiliar externo `native/kylix-db-helper` (~1,7 MB, SQLx + SQLite bundled, compilado fora da VM preservando zero crates em `vm/`), integrado via Erlang Port binário (`lib/kylix_db_port.ks`):

- **Zero configuração para SQLite:** `#datasource{url = "sqlite::memory:"}` e `#datasource{url = "sqlite:///caminho/app.db"}` selecionam `kylix_db_port` automaticamente.
- **`sqlite::memory:` persistente na sessão:** mantém uma única conexão persistente na vida do processo worker, permitindo que todas as requisições HTTP (ex: KNote) compartilhem o mesmo banco em memória.
- **Empacotamento condicional no `kylix build`:** `kylix-db-helper` e o manifesto `priv/kylix_db_drivers.term` só são embutidos no executável quando a aplicação importa `kylix_db`. Aplicações sem banco permanecem leves.
- **Streaming incremental:** `open_cursor` / `fetch_cursor` / `close_cursor` com `cursor_id` opaco e fechamento imediato em `eof` ou `limit`/`take` antecipado.

## 5. Kylix SQL (`-sql`) e tipos derivados (`#236`)

Consultas e comandos SQL podem ser declarados diretamente no cabeçalho do módulo com `-sql`, sem ORM, DTO obrigatório ou `-schema`:

```erlang
-sql contact :: #{
    SELECT c.id, c.name, e.nr_fone AS telefone
    FROM contacts c
    LEFT JOIN events e ON e.contact_id = c.id
    WHERE c.user_id = :user_id
}.

-spec list_contacts(kylix_db:conn(), integer()) ->
    {ok, [contact()]} | {error, kylix_db:db_error()}.
list_contacts(Db, UserId) ->
    kylix_db:query(Db, contact(), #{user_id => UserId}).
```

- **Maps tipados (`#{ ... }`):** gera automaticamente o tipo derivado `contact/0` com shape fechado (chaves átomo estáticas, dot access `Row.telefone`, zero criação dinâmica de átomos) e valida parâmetros nomeados `:user_id` em compile-time e runtime.
- **Records tipados (`#record{ ... }`):** valida colunas contra o `-record` alvo em compile-time e materializa registros respeitando defaults e validação de tipos.
- **Comandos DML/DDL (`{ ... }`):** executados com `kylix_db:exec/2,3` retornando `{ok, #{rows_affected := N, last_insert_rowid => Id}}`. DML com `RETURNING` usa `#{ ... }` ou `#record{ ... }` mantendo `effect => write`.
- **Preparação preguiçosa e cache:** na primeira execução (ou via `kylix_db:prepare(Db, contact())`), o driver SQLite executa `describe` (`sqlite3_prepare_v2`) sem rodar o comando nem inferir da primeira linha, armazena metadados no cache isolado da conexão e invalida automaticamente quando `PRAGMA schema_version` muda.

## 6. Migrações versionadas (`kylix_db_migration`, `#239`)

Migrações SQL versionadas seguem o layout padrão `src/main/resources/db/migration/V<num>__<descricao>.sql` (empacotadas em `/@kylix/priv/db/migration` pelo `kylix build`):

```erlang
{ok, Report} = kylix_db_migration:apply(Conn, "db/migration").
{ok, Status} = kylix_db_migration:status(Conn, "db/migration").
{ok, History} = kylix_db_migration:history(Conn).
```

Uma biblioteca, que não tem recursos próprios no programa que a usa, dá os scripts pelo nome e pelo texto: `kylix_db_migration:apply(Conn, "minha_lib", #{scripts => [{"V1__inicio.sql", Sql}]})`.

- Ordenação numérica determinística (`V2` antes de `V10`), rejeição de nomes inválidos e versões duplicadas.
- Histórico persistente em `schema_migrations (version, checksum, applied_at)` com SHA-256 dos bytes do arquivo: reexecução idempotente, falha explícita em checksum divergente e política `out_of_order => false` por padrão. Todos os arquivos são comparados com o histórico antes de a primeira migração rodar.
- Uma migração já aplicada que mudou de nome é um erro (`migration_renamed`), e não roda de novo. As que estão no banco e não nos arquivos aparecem em `missing`, no `status/2`.
- A pasta vem, nesta ordem: do próprio caminho, se for absoluto; do `priv` das aplicações, onde o `kylix build` põe os recursos; de `src/main/resources`; e da pasta atual. O que houver na pasta atual não toma o lugar do que o programa traz. A opção `app => nome` escolhe a aplicação, se mais de uma tiver a mesma pasta. Uma pasta que não existe é um erro (`migration_location_not_found`).
- Execução transacional por migração no SQLite (`BEGIN IMMEDIATE` com rechecagem contra corrida de startups concorrentes) usando o executor multi-statement do driver (`exec_script`, suportando triggers, comentários e `;` em strings). Um script com `COMMIT` ou `ROLLBACK` próprios é recusado e desfeito.
- O SQLite ignora `PRAGMA foreign_keys` dentro de uma transação: uma migração que recria uma tabela referenciada por outras precisa de uma conexão aberta com `foreign_keys => false`.
- Nenhuma execução automática durante compilação ou `prepare/2`.

## 7. A fonte de dados: `#datasource{}` (`#246`)

`connect/1` recebe um `#datasource{}`, o registro que a biblioteca distribui em `kylix/include/kylix_db.hrl`. Os nomes são os do Spring Boot. Ele é só a configuração: a conexão é o `conn()` que `connect/1` devolve.

| Campo | O que é |
|---|---|
| `url` | O endereço. O esquema (`sqlite:`, `postgres://`) escolhe o driver |
| `username`, `password` | As credenciais, fora da URL. Com credenciais também na URL, o resultado é `{error, {conflicting_credentials, _}}` |
| `sqlite` | O que só o SQLite tem: `foreign_keys`, `busy_timeout`, `journal_mode`, `synchronous`. Com outro banco é um erro |
| `policy` | O que uma consulta remota pode fazer aqui |
| `adapter` | Só para extensões e testes: um módulo com `db_exec/3`, ou uma função igual. Não desliga nenhuma conferência |

O endereço passa por três conferências:

1. **A forma**, em qualquer banco: um esquema, algo depois dele e nenhum caractere de controle. Um texto escrito no código é conferido ao compilar, e o que vem de fora, em `connect/1`. Os parâmetros não são conhecidos aqui: um nome novo passa.
2. **O driver**, pelo esquema. Um que não está no programa é `driver_not_compiled` ou `unsupported_database_scheme`. Se ninguém fala com esse banco, `driver_unavailable`: nunca uma conexão que não existe. Hoje só o SQLite tem driver; os outros estão na `#186`.
3. **O driver**, ao abrir: os parâmetros, o arquivo, a senha.

A senha vai só para o driver. O `conn()` e os erros têm a URL sem ela.

No `application.yaml`:

```yaml
datasource:
  url: ${DATABASE_URL:sqlite::memory:}
  username: ${DATABASE_USERNAME:}
  password: ${DATABASE_PASSWORD:}
  sqlite:
    busy-timeout: 5000
```

`kylix_db:datasource/1` converte esse bloco, lido por [`kylix_config`](CONFIG.md), no registro. Uma chave desconhecida é um erro, e um valor vazio é como se não estivesse lá:

```erlang
{ok, Source} = kylix_db:datasource(Config."datasource"),
{ok, Conn} = kylix_db:connect(Source).
```

## 8. Operações administrativas tipadas (`#239`)

```erlang
{ok, Conn} = kylix_db:connect(#datasource{
    url = Url,
    sqlite = #{foreign_keys => true, busy_timeout => 5000, journal_mode => wal}
}),
ok = kylix_db:ping(Conn),
{ok, Integrity} = kylix_db:integrity_check(Conn),
{ok, Diag} = kylix_db:diagnose(Conn),
{ok, Backup} = kylix_db:backup(Conn, DestPath),
ok = kylix_db:close_conn(Conn),
{ok, Restore} = kylix_db:restore(DestPath, TargetPath, #{overwrite => true}).
```

| Operação | Escopo | Observações |
|---|---|---|
| `connect/1` (`foreign_keys`, `busy_timeout`, `journal_mode`, `synchronous`) | SQLite | Validado antes de abrir a conexão, e o modo do journal é conferido depois; `:memory:` não tem WAL, e fica no seu modo |
| `ping/1` | Portável | Health check leve (`SELECT 1`) |
| `integrity_check/1`, `diagnose/1` | SQLite | Integridade, PRAGMAs, `schema_version`, tamanho e histórico de migrações. Só lê, e uma falha do banco volta como erro |
| `backup/2,3` | SQLite | Consistente, com o banco em uso (`VACUUM INTO ?` ao lado do destino, verificação e troca de nome). Recusa o próprio banco como destino |
| `restore/2,3` | SQLite | Trabalha com arquivos: feche antes as conexões ao destino, e abra de novo depois. Copia, confere a cópia e troca; se falhar, o destino fica como estava |

- Um destino que já existe é mantido (`destination_exists`), a menos que se peça `#{overwrite => true}`.
- `restore` recusa um destino em modo WAL que ainda esteja aberto (`restore_target_in_use`). Nos outros modos o SQLite não informa isso: a responsabilidade de fechar é da aplicação.

Drivers ainda sem suporte real (ex.: PostgreSQL/MySQL/ODBC antes da `#186`) retornam `{error, {unsupported_driver_feature, Dialect, Feature}}`, também para uma opção do SQLite em `connect/2`.

## 9. Testes

```bash
make test-db       # Suítes do provider/dialeto SQL, transações e rejeição de descritores inválidos (VM Kylix + Erlang/OTP oficial)
make test-sqlite   # Integração real contra SQLite (:memory:, arquivo, opções, migrações, backup/restore, diagnóstico e executável standalone)
make test-sql      # Suíte Kylix SQL (-sql): parser, tipos derivados, SQLite real, SQL Injection, records, DML/RETURNING, DDL e schema drift
```
