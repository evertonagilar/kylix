# Banco de dados e compilador SQL (`#166`, `#181`)

O módulo [`lib/kylix_db.ks`](../lib/kylix_db.ks) implementa o **Database Query Provider** (Estágio D da RFC [`#181`](QUERY_PROVIDERS.md)) e o compilador de dialeto SQL parametrizado (`#166`), sobre um adaptador plugável (`sqlx`, `odbc` ou adaptador de teste).

## 1. Uso com Kylix Query

```erlang
{ok, Conn} = kylix_db:connect("postgres://localhost/empresa", #{
    drivers => [postgres],
    adapter => MeuAdaptador
}),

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
- **Política remota:** com `policy => #{allow_local => false}`, predicados não traduzíveis são recusados sem varredura da tabela.
- **Guarda de runtime:** `connect/2` usa `kylix_native_deps:check_url_allowed/2` para rejeitar esquemas fora do conjunto de drivers compilados.

## 3. Escape hatch e transações

```erlang
{ok, Res} = kylix_db:transaction(Conn, fun(Tx) ->
    kylix_db:query_sql(Tx, "SELECT id FROM items WHERE active = $1", [true])
end).
```

Exceções ou retornos `{error, Reason}` dentro da função disparam `ROLLBACK` automático e devolvem `{error, {tx_rolled_back, Class, Reason}}`.

## 4. Driver nativo SQLite via SQLx (`kylix-db-helper`)

O backend nativo SQLite é fornecido pelo binário auxiliar externo `native/kylix-db-helper` (~1,7 MB, SQLx + SQLite bundled, compilado fora da VM preservando zero crates em `vm/`), integrado via Erlang Port binário (`lib/kylix_db_port.ks`):

- **Zero configuração para SQLite:** `kylix_db:connect("sqlite::memory:")` e `kylix_db:connect("sqlite:///caminho/app.db")` selecionam `kylix_db_port` automaticamente.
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

## 6. Testes

```bash
make test-db       # 8 suítes do provider/dialeto SQL (VM Kylix + Erlang/OTP oficial)
make test-sqlite   # 3 suítes de integração real contra SQLite (:memory:, arquivo persistente e executável standalone em diretório vazio)
make test-sql      # Suíte Kylix SQL (-sql): parser, tipos derivados, SQLite real, SQL Injection, records, DML/RETURNING, DDL e schema drift
```
