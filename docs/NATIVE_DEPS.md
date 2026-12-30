# Dependências nativas e cache de runtimes (`#166`)

O módulo [`lib/kylix_native_deps.ks`](../lib/kylix_native_deps.ks) implementa o resolver genérico de recursos nativos em tempo de compilação, o lockfile determinístico e o cache endereçado por conteúdo para runtimes Kylix — compartilhável entre drivers de banco de dados (`postgres`, `sqlite`, `mysql`, `odbc`) e futuros providers da RFC [`#181`](QUERY_PROVIDERS.md).

## 1. Drivers conhecidos

| ID | Backend | Esquemas | Feature nativa | Auto-contido |
|---|---|---|---|---|
| `postgres` | `sqlx` | `postgres://`, `postgresql://` | `db-postgres` | sim |
| `sqlite` | `sqlx` | `sqlite://` | `db-sqlite` | sim |
| `mysql` | `sqlx` | `mysql://`, `mariadb://` | `db-mysql` | sim |
| `odbc` | `odbc-api` | `odbc://` | `db-odbc` | **não** (requer `libodbc.so`) |

Aplicações sem chamadas `db:connect/1` ou `kylix_db:connect/1` resolvem para `features => []` e mantêm o runtime mínimo.

## 2. Inferência estática e diagnósticos

`analyze_source/2` e `analyze_file/1` extraem URLs literais e constantes (`Var = "postgres://..."`, `-define(DB_URL, "sqlite://...")`), removendo credenciais (`user:pass@` → `[REDACTED]`) antes de qualquer relatório.

| Código | Motivo |
|---|---|
| `KYLIX-E0401` | URL dinâmica sem lista finita de drivers declarados na configuração do projeto |
| `KYLIX-E0402` | Driver desconhecido ou esquema de URL não suportado |
| `KYLIX-E0403` | Driver incompatível com o `target` especificado |
| `KYLIX-E0404` | Lockfile ausente (`locked => true`), divergência de digest ou dependência ausente em `offline => true` |
| `KYLIX-E0405` | Build exige `require_self_contained => true`, mas o driver (ex.: `odbc`) depende de bibliotecas externas |
| `KYLIX-E0406` | Biblioteca externa obrigatória ausente para o target (`verify_external => true`) |

Em execução, `check_url_allowed(Url, CompiledDrivers)` rejeita URLs cujo esquema esteja fora do conjunto compilado.

## 3. Lockfile e cache de runtimes

- `write_lock/2` e `read_lock/1` gravam/leem `kylix.lock` com `drivers`, `features`, `target`, `lock_digest` (SHA-256) e `self_contained` — sem credenciais.
- `cache_key/1` gera a chave SHA-256 sobre `vm_version`, `abi`, `target`, `features` (ordenadas e únicas), `lock_digest`, `toolchain`, `profile`, `flags` e `native_deps` — nunca sobre texto de consulta ou credenciais.
- `cache_publish/4` grava artefato e manifesto de forma atômica (arquivo temporário + `rename`).
- `cache_lookup/2` verifica chave e SHA-256 antes do reuso, devolvendo `{miss, corrupt}` ou `{miss, manifest_mismatch}` para disparar reconstrução limpa.

## 4. Testes

```bash
make test-native-deps
```

Executa as 11 suítes de `test/kylix_native_deps_test.ks` na VM Kylix e no Erlang/OTP oficial.
