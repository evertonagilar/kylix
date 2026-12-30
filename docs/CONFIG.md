# Kylix Config (`#182`)

`kylix_config` e `kylix_env` fornecem configuração externalizada idiomática para aplicações Kylix: um arquivo `application.yaml` interno (empacotado como `priv/application.yaml` via VFS), sobreposição por variáveis de ambiente do processo e envfile YAML opcional, com binding tipado direto via [Typed Properties (`docs/PROPERTIES.md`)](PROPERTIES.md).

---

## 1. Uso idiomático com Typed Properties (`#185`)

`src/main/resources/application.yaml`:

```yaml
application:
  name: KNote
  banner: "${application.name} ready"
server:
  host: "${KNOTE_HOST:127.0.0.1}"
  port: "${KNOTE_PORT:8080}"
database:
  driver: sqlite
  path: "${KNOTE_DB_PATH:./data/knote.db}"
logging:
  level: "${KNOTE_LOG_LEVEL:info}"
```

No código `.ks`:

```erlang
-type port_num() :: integer() where Value in 1..65535.
-enum db_driver { sqlite, postgres }.
-enum log_level { debug, info, warn, error }.

-type server_config :: #{
    host := string { setter(_, V) -> V.trim() },
    port := port_num
}.

-type application_config :: #{
    application := #{name := string, banner => string},
    server := server_config,
    database := #{driver := db_driver, path := string},
    logging := #{level := log_level}
}.

start(Args) ->
    Config = kylix_config:load(knote, #{args => Args}) as application_config(),
    Port   = Config.server.port,
    Host   = Config.server.host,
    DbPath = Config.database.path,
    ...
```

- `kylix_config:load(App)` / `load(App, Opts)`: fail-fast — lê `code:priv_dir(App)/application.yaml`, resolve placeholders e retorna um mapa imutável (ou levanta `{config_error, Reason}`).
- `kylix_config:load_safe(App, Opts)`: retorna `{ok, Config} | {error, Reason}`.
- `kylix_config:from_yaml(YamlBin, Opts)`: função pura para testes com mapa `env => #{...}` injetado.

---

## 2. Precedência e envfile YAML opcional

Ordem de precedência estrita:

1. **Variável de ambiente do processo** (`os:getenv()` snapshot — nunca muta o processo com `os:putenv/2`).
2. **Envfile YAML opcional** passado via `--envfile=local.yaml`, `--envfile local.yaml` ou `#{envfile => "local.yaml"}`.
3. **Default do placeholder** em `application.yaml` (`${VAR:default}`).

Regras importantes:
- Uma variável definida com string vazia (`""`) conta como **presente** (nunca é substituída automaticamente pelo default nem pelo envfile).
- O envfile é um **mapa YAML plano `NOME: "valor"`** (chaves `[A-Za-z_][A-Za-z0-9_]*`, valores estritamente string para não corromper códigos como `"00123"`). Mapas aninhados, listas, `null`, tags, múltiplos documentos ou chaves duplicadas são rejeitados.
- Se `--envfile` for passado e o arquivo não existir ou estiver malformado, a inicialização falha imediatamente.

---

## 3. Placeholders, referências internas e escapes

| Expressão | Comportamento |
|---|---|
| `${PORT:8080}` | Usa `PORT` do ambiente/envfile; se ausente, `"8080"` |
| `${SECRET}` | Obrigatório; falha com `{missing_env_var, Path, <<"SECRET">>}` se ausente |
| `${BASE_URL:https://localhost:8443}` | O primeiro `:` separa chave e default (URLs com `:` preservadas) |
| `${OPTIONAL:}` | Default string vazia `""` |
| `${application.name}` | Referência interna a outra propriedade do documento (com detecção de ciclos) |
| `${missing.path:fallback}` | Referência interna com fallback |
| `\${VAR}` (single-quoted YAML) ou `$${VAR}` | Produz `${VAR}` literal sem expandir |

---

## 4. Segurança, origens e redaction

- O YAML é decodificado primeiro pelo parser seguro [lib/kylix_yaml.ks](../lib/kylix_yaml.ks) (chaves UTF-8 binárias, zero criação de átomos).
- Valores vindos do ambiente ou envfile são tratados **estritamente como literais** — nunca são re-parseados como YAML nem têm novos `${...}` expandidos.
- Limites configuráveis: `max_bytes` (4 MiB), `max_depth` (32), `max_expansions` (1000), `max_value_bytes` (64 KiB).
- `kylix_config:load_with_origins/2` / `from_yaml_with_origins/2` retornam a origem de cada campo (`literal`, `{environment, Var}`, `{envfile, Var}`, `{default, Var}`, `{property_ref, Path}`, `{interpolated, [...]}`) sem expor valores.
- `kylix_config:redact(Config, SensitivePaths)` mascara caminhos sensíveis declarados pela aplicação com `<<"***REDACTED***">>` para logs e inspeção.

---

## 5. Comparação com Spring Boot Externalized Configuration

| Recurso | Spring Boot | Kylix Config |
|---|---|---|
| Arquivo interno | `src/main/resources/application.yaml` | `src/main/resources/application.yaml` (`priv/application.yaml`) |
| Placeholders | `${VAR}` e `${VAR:default}` | `${VAR}`, `${VAR:default}`, `${a.b}` (ref interna), `\${...}` / `$${...}` |
| Binding tipado | `@ConfigurationProperties` (reflexão) | `Config = kylix_config:load(App) as app_config()` (estático, `#185`) |
| Relaxed binding / profiles / SpEL | Sim | Não na v1 (chaves exatas, sem eval de expressões) |

Veja a suíte completa de testes em [test/kylix_config_test.ks](../test/kylix_config_test.ks) (`make test-config`).
