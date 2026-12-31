# Kylix Config (`#182`)

`kylix_config` e `kylix_env` fornecem configuração externalizada idiomática para aplicações Kylix: um arquivo `application.yaml` interno (empacotado como `priv/application.yaml` via VFS), sobreposição por variáveis de ambiente do processo e envfile YAML opcional, com binding tipado direto via [Typed Properties (`docs/PROPERTIES.md`)](PROPERTIES.md).

---

## 1. `-configfile`: o arquivo vira um nome (`#251`, `#252`)

`src/main/resources/application.yaml`:

```yaml
application:
  name: KNote
server:
  host: "${KNOTE_HOST:127.0.0.1}"
  port: "${KNOTE_PORT:8080}"
  idle-timeout: 30m
datasource:
  url: "${KNOTE_DATABASE_URL:sqlite://./data/knote.db}"
logging:
  level: "${KNOTE_LOG_LEVEL:info}"
```

O módulo que tem `main/1` diz o tipo e o nome:

```erlang
-module(knote).
-export([main/1]).

-type port_num() :: pos_integer() where Value =< 65535.
-enum log_level { debug, info, warning, error }.
-type app_config :: #{
    application := #{name := string},
    server := #{host := string, port := port_num(), idle_timeout => kylix_duration:duration()},
    datasource := kylix_db:datasource(),
    logging := #{level := log_level()}
}.

-configfile(config, app_config).

-spec main([charlist()]) -> ok.
main(_Args) -> knote_web:start().
```

Qualquer módulo da aplicação lê pelo nome, sem import, sem parâmetro e sem chamada:

```erlang
-module(knote_web).
-export([start/0]).

-spec start() -> ok.
start() ->
    #{host := Host, port := Port} = config.server,
    {ok, Db} = kylix_db:connect(config.datasource),
    ...
```

`config.server.prt` não compila: o compilador conhece o tipo. Um campo opcional usa os operadores de sempre: `config.server?.idle_timeout ?? 1800`.

### As formas

| Declaração | Lê |
|---|---|
| `-configfile(config, app_config).` | `application.yaml` |
| `-configfile(limits, resource_limits, "limits.yaml").` | `limits.yaml` |
| `-configfile(services, service_config, "services.json").` | `services.json` |

Uma aplicação pode ter vários, todos no mesmo módulo: o de `main/1`, ou o de `start/2` com `-behaviour(application)`. Os arquivos ficam em `src/main/resources`, e o `kylix build` os guarda no programa. Se faltar um deles, o `kylix build` para. `kylix run` e um programa sem build os procuram na mesma pasta do projeto.

### O que acontece no início

1. Todos os arquivos são lidos, e os `${...}` são resolvidos.
2. Cada um é convertido para o seu tipo: enums, números, durações (`30m`), `datasource`, refinamentos e setters. Uma chave que o tipo não tem é erro. `idle-timeout` no arquivo é `idle_timeout` no tipo.
3. Rodam os eventos `nome.loaded`, na ordem das declarações.
4. Todos os valores são publicados juntos, e `main/1` começa. Ele recebe os argumentos sem o `--envfile`.

Se uma etapa falha, nada é publicado e `main/1` não roda. A mensagem diz o arquivo, o caminho e o que era esperado, e nunca o valor:

```
knote: application.yaml: server.port: expected port_num() where Value =< 65535
```

O evento é opcional. Ele recebe o valor pronto e serve para o que depende dele antes do resto:

```erlang
-spec 'config.loaded'(app_config()) -> ok.
config.loaded(#{logging := #{level := Level}}) ->
    logger:set_module_level([knote, knote_web], Level).
```

Para recusar a configuração, o evento falha: `error("KNOTE_DB_PATH não existe mais: use KNOTE_DATABASE_URL")`. Um texto é mostrado como está, então não ponha nele um segredo. De qualquer outro erro só aparece o tipo.

O que o evento fez fora do programa não é desfeito se um evento seguinte falhar. O arquivo não é lido de novo depois do início.

### O nome e o átomo

`config` em uma expressão é o contexto. O átomo continua a existir, entre aspas: `'config'`. A chave de um mapa, `#{config => 1}`, a função `config(X)` e o módulo `config:f()` não mudam. Em um pattern ou em uma guarda, o nome sem aspas não compila, para que ninguém leia uma coisa pensando em outra; na guarda, ponha antes o valor em uma variável.

Os módulos de outra aplicação da mesma VM não veem o nome. Isso evita enganos, e não protege de código hostil: a VM não é uma sandbox entre módulos.

### Um componente que é uma aplicação do OTP

O módulo com `-behaviour(application)` declara do mesmo jeito. Os contextos são publicados antes de `start/2`, e uma nova partida da aplicação lê os arquivos de novo.

### Nos testes

Os módulos de `src/test` leem os contextos da aplicação pelo nome, como os outros. Quem os publica é o `main/1` da aplicação, por exemplo com `knote:main([~s"help"])`. Para ler de novo, com outro `--envfile`, chame antes `kylix_config:remove(knote)`. Um módulo de teste também pode ter o seu próprio `-configfile`.

### As stores de chave e valor

Um campo `kv := kylix_kv:config()` diz onde fica cada store de `-kv`: [KV.md](KV.md).

### Sem `-configfile`

`kylix_config:load/1,2` devolve o mapa como está no arquivo, com textos como chaves. Serve para quem precisa de um arquivo cujo nome só se conhece na execução:

```erlang
Raw = kylix_config:load(knote, #{args => Args, file => File}),
Config = Raw as app_config(),
```

- `load/1,2` levanta `{config_error, Reason}`; `load_safe/1,2` responde `{ok, Config} | {error, Reason}`.
- `from_yaml/1,2` é pura, para testes, com `env => #{...}`.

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
| Binding tipado | `@ConfigurationProperties` (reflexão) | `-configfile(config, app_config).` (conferido na compilação) |
| Acesso | Injeção de um bean | `config.server.port`, em qualquer módulo da aplicação |
| Depois de carregar | `@PostConstruct`, eventos | `config.loaded(Config)` |
| Relaxed binding | Sim | Só `-` por `_`: `idle-timeout` é `idle_timeout` |
| Profiles / SpEL | Sim | Não |

Os testes estão em [test/kylix_config_test.ks](../test/kylix_config_test.ks) (`make test-config`) e em [test/kylix_context_test.ks](../test/kylix_context_test.ks) (`make test-context`). Como a VM guarda os contextos: [ARQUITETURA.md](ARQUITETURA.md#89-contextos-a-configuração-e-quem-pede).
