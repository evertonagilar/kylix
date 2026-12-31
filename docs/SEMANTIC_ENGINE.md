# Kylix Semantic Engine

O **Kylix Semantic Engine** expõe o conhecimento semântico do compilador — módulos, funções, contratos `-spec`, tipos, rotas `-route`, referências, dependências, diagnósticos estruturados, efeitos, contratos comportamentais e contratos de mailbox — como uma interface única, determinística e somente leitura para humanos, IDEs, CI e agentes de IA.

> Épico: [kylix#188](https://github.com/evertonagilar/kylix/issues/188) · Guias dedicados: [DIAGNOSTICOS.md](DIAGNOSTICOS.md) · [MCP.md](MCP.md)

## Módulos

| Fase | Issue | Módulo | Responsabilidade |
|---|---|---|---|
| 1 | #189 | `lib/kylix_semantic.ks` + `kylix_ks:facts/1,2` | Snapshot semântico, símbolos, tipos, rotas `-route`, grafo de referências e leitura pura de BEAM (`KSpc`/`abstract_code`/`exports`) |
| 2 | #190 | `lib/kylix_diag.ks` | Diagnósticos estruturados com códigos `KYLIX-*` estáveis, ranges 1-based, redaction de segredos, `fixes` com SHA-256, renderização humana e JSON |
| 3 | #191 | `lib/kylix_semantic_provider.ks` | `-behaviour(kylix_query_provider)` sobre snapshots (`modules`, `functions`, `types`, `references`, `calls`, `dependencies`, `routes`, `diagnostics`) |
| 4 | #192 | `lib/kylix_semantic_cli.ks` | CLI `inspect`, `impact`, `explain` e `check` com saída humana e `--format=json`, travessia reversa com detecção de ciclos |
| 5 | #193 | `lib/kylix_semantic_mcp.ks` | Servidor MCP local (JSON-RPC 2.0 sobre stdio), somente leitura, allowlist fixa de tools e sem criação arbitrária de átomos |
| 6 | #194 | `lib/kylix_effects.ks` | Análise conservadora monotônica de efeitos em 3 eixos (`effects`, `determinism`, `totality`) com fixpoint limitado sobre o grafo |
| 7 | #195 | `lib/kylix_contracts.ks` | Verificador de contratos relacionais `requires`/`ensures` sobre parâmetros nomeados e `Result` (contraexemplo constante, escopo, pureza) |
| 8 | #196 | `lib/kylix_mailbox.ks` | Modelo e verificador de `pid(MsgType)` / contratos de mailbox com fronteiras explícitas `typed | untyped | unknown` |

## Princípios

1. **Fonte única de verdade:** reaproveita `kylix_ks` e chunks BEAM (`exports`, `KSpc`, `abstract_code`, `attributes`). Não cria segundo parser nem segunda álgebra de tipos.
2. **Incerteza explícita:** distingue `declared`, `proven`, `inferred`, `resolved` e `unknown`. Chamadas dinâmicas (`apply/2,3`, `Var:F`, `M:Var`) e BEAMs sem metadados nunca são tratados como provados.
3. **Somente leitura e seguro:** não executa código do projeto, não chama `M:module_info/1`, não abre rede, ignora `.env`, `.pem`, `.key`, `.db`, `build/`, `_build/`, `node_modules/`, `deps/` e symlinks fora da raiz.
4. **Sem nova sintaxe definitiva nas Fases 6–8:** a análise e as APIs (`kylix_effects`, `kylix_contracts`, `kylix_mailbox`) estão prontas e testadas; as diretivas `-effect`, `requires`/`ensures` e `-mailbox`/`pid(T)` permanecem como proposta aguardando revisão/aprovação do mantenedor antes de alterar a gramática `.ks`.

## Exemplos de uso

### Snapshot semântico (#189)
```erlang
{ok, Snap} = kylix_semantic:project("."),
{ok, Fn}   = kylix_semantic:function(Snap, {knote_web, get_note, 1}),
{ok, Refs} = kylix_semantic:references(Snap, {knote_web, get_note, 1}),
Routes     = kylix_semantic:routes(Snap).
```

### Diagnósticos estruturados (#190)
```erlang
Diag  = kylix_diag:from_ks_error({12, 4, "function foo/1 must have a -spec"}, "src/foo.ks"),
Human = kylix_diag:render_human(Diag),
Json  = kylix_diag:to_json(Diag).
```

### Query Provider (#191)
```erlang
Desc = kylix_semantic_provider:source(Snap, routes),
GetRoutes = kylix_semantic_provider:query(Snap, routes, #{method => get}).
```

### CLI (#192)
```erlang
{0, Json} = kylix_semantic_cli:run(["inspect", "s_api:create/1", ".", "--format=json"]).
{0, Json} = kylix_semantic_cli:run(["impact", "s_util:trim/1", ".", "--format=json"]).
{0, Json} = kylix_semantic_cli:run(["explain", "s_api:create/1", ".", "--format=json"]).
{0, Json} = kylix_semantic_cli:run(["check", ".", "--format=json"]).
```

### MCP local somente leitura (#193)
```erlang
%% Via stdio (JSON-RPC 2.0):
kylix_semantic_mcp:serve("/caminho/autorizado/do/projeto").
```
Tools expostas: `semantic_project`, `semantic_inspect`, `semantic_impact`, `semantic_explain`, `semantic_diagnostics`, `semantic_references`, `semantic_check`.

### Efeitos (#194), Contratos (#195) e Mailbox (#196)
```erlang
{ok, Eff} = kylix_effects:function_effects(Snap, {s_api, create, 1}),
{error, _} = kylix_effects:check_declared(Snap, {s_api, create, 1}, pure).

C = kylix_contracts:new({event, make_interval, 2}, ['Start', 'Finish'],
    [{op, '<', {var, 'Start'}, {var, 'Finish'}}],
    [{op, '===', {field, {var, 'Result'}, start}, {var, 'Start'}}]),
{error, _} = kylix_contracts:check_call(C, #{'Start' => 20, 'Finish' => 10}).

Mbox = kylix_mailbox:register({counter, loop, 1}, {union, [{lit, increment}, {tuple, [{lit, add}, integer]}]}, typed),
{error, _} = kylix_mailbox:check_send(Mbox, {add, <<"10">>}, false).
```

## Fluxo recomendado para agentes de IA

Antes de alterar código em um projeto Kylix:

1. **Validar estado atual:** `kylix semantic check [root] --format=json` (ou tool MCP `semantic_check`).
2. **Avaliar impacto antes de editar:** `kylix semantic impact mod:fun/arity [root] --format=json` (identifica chamadores diretos, transitivos, ciclos e `unknown_count`).
3. **Inspecionar contrato e evidências:** `kylix semantic inspect mod:fun/arity [root] --format=json` e `explain`.
4. **Tratar `unknown` com cautela:** chamadas dinâmicas (`apply`, `Var:F`, `M:Var`) e BEAMs sem metadados nunca significam "sem impacto" ou "função pura".

### Códigos de saída da CLI

| Código | Significado |
|---|---|
| `0` | Comando executado com sucesso (inclusive `check` — inspecione `status` e `diagnostics` no JSON) |
| `1` | Erro de projeto inválido, símbolo malformado ou símbolo não encontrado |
| `2` | Uso/argumentos inválidos |

## Testes

```sh
make test-semantic
```

Executa `test/kylix_semantic_test.ks` e `test/kylix_semantic_suite_test.ks`, validando fixtures sintéticas e projetos reais (`knote`, `klink`, `kaptain`, `kcri`, `kcenter`).
