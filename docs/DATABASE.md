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

Exceções dentro da função disparam `ROLLBACK` automático e devolvem `{error, {tx_rolled_back, Class, Reason}}`.

## 4. Testes

```bash
make test-db
```

Executa as 8 suítes em `test/kylix_db_test.ks` na VM Kylix e no Erlang/OTP oficial.
