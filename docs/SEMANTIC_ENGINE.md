# Kylix Semantic Engine

O **Kylix Semantic Engine** expõe o conhecimento semântico do compilador — módulos, funções, contratos `-spec`, tipos, rotas `-route`, referências, dependências, diagnósticos estruturados, efeitos, contratos comportamentais e contratos de mailbox — como uma interface única, determinística e somente leitura para humanos, IDEs, CI e agentes de IA.

> Épico: [kylix#188](https://github.com/evertonagilar/kylix/issues/188) · Guias dedicados: [DIAGNOSTICOS.md](DIAGNOSTICOS.md) · [MCP.md](MCP.md)

## Módulos

| Fase | Issue | Módulo | Responsabilidade |
|---|---|---|---|
| 1 | #189 | `lib/kylix_semantic.ks` + `kylix_ks:facts/1,2` | Snapshot semântico, símbolos, tipos, rotas `-route`, grafo de referências e leitura pura de BEAM (`KSpc`/`abstract_code`/`exports`) |
| 2 | #190 | `lib/kylix_diag.ks` + `lib/kylix_check.ks` | A compilação em memória do projeto, e os diagnósticos estruturados com códigos `KYLIX-*` estáveis, ranges 1-based, redaction de segredos, `fixes` com SHA-256, renderização humana e JSON |
| 3 | #191 | `lib/kylix_semantic_provider.ks` | `-behaviour(kylix_query_provider)` sobre snapshots (`modules`, `functions`, `types`, `references`, `calls`, `dependencies`, `routes`, `policies`, `security`, `contexts`, `stores`, `sessions`, `sqls`, `tests`, `diagnostics`) |
| 4 | #192 | `lib/kylix_semantic_cli.ks` | CLI `inspect`, `impact`, `explain`, `check`, `diff` e `query` com saída humana e `--format=json`, travessia reversa com detecção de ciclos |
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

### Conferir o projeto (#190)

`check => true` compila os módulos em memória, com os tipos e as chamadas entre eles, e não deixa nada no projeto. Os erros são os de `kylix build`:

```erlang
{ok, Snap} = kylix_semantic:project(".", #{check => true}),
[kylix_diag:render_human(D) || D <- Snap.diagnostics].
```

Sem essa opção, o snapshot só tem os erros de leitura e as funções sem `-spec`. Se falta um include, como o de uma dependência que não foi baixada, os tipos daquele módulo não são conferidos: o diagnóstico é `KYLIX-INCLUDE` e a análise fica `partial`.

### Consultas (#191)

`kylix_semantic_provider:open/1` dá as fontes como campos, para o Kylix Query:

```erlang
{ok, Project} = kylix_semantic_provider:open("."),

%% Funções sem contrato
[from F in Project.functions where F.origin === authored andalso F.spec_status === missing select F.id],

%% Quem chama o repositório
[from C in Project.calls where C.callee === "knote_repo:create_note/3" select #{caller => C.caller, line => C.line}],

%% O contrato dos handlers das rotas
[from R in Project.routes join F in Project.functions on R.handler === F.id
 where F.spec_status === missing select {R.path, F.id}],

%% As rotas que uma permissão protege (#204)
[from P in Project.policies where "clusters:delete" in P.permissions select #{name => P.name, routes => P.routes}].
```

- Uma chamada que não foi resolvida tem `callee => none` e `certainty => unknown`.
- `Project.tests` tem os módulos de teste e o que cada um chama. `coverage` é sempre `unknown`: só a execução dos testes diz o que eles cobrem.
- `Project.security` diz o que foi declarado: módulos protegidos, rotas públicas, negadas ou sem política, e os providers chamados. Ausência de erro não prova que o módulo é seguro.
- O `where` de uma consulta é uma função e corre sobre as linhas. Um filtro que é dado, `{eq, Campo, Valor}`, é feito na fonte, que não monta as linhas dos outros módulos.

### CLI (#192)

```sh
kylix semantic check                                  # o que o compilador diz, sem build
kylix semantic inspect knote_web:get_note/1
kylix semantic impact knote_repo:create_note/3        # dependentes, rotas e testes alcançados
kylix semantic impact policy:kaptain_identity_api:rbac_admin
kylix semantic diff ../antes .                        # contratos, tipos e rotas que mudaram
kylix semantic query functions module=knote_web spec_status=missing --select=id,line --order=line
```

A aridade pode faltar quando só há uma função com o nome. `diff` compara duas pastas do mesmo projeto, por exemplo um `git worktree` da revisão anterior. Todos aceitam `--format=json`.

### MCP local somente leitura (#193)
```erlang
%% Via stdio (JSON-RPC 2.0):
kylix_semantic_mcp:serve("/caminho/autorizado/do/projeto").
```
Tools expostas: `semantic_project`, `semantic_inspect`, `semantic_impact`, `semantic_explain`, `semantic_diagnostics`, `semantic_references`, `semantic_query`, `semantic_check`. Limites e configuração em [MCP.md](MCP.md).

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
| `0` | Comando executado com sucesso; no `check`, nenhum erro (pode haver avisos em `diagnostics`) |
| `1` | Erro de projeto inválido, símbolo malformado ou símbolo não encontrado |
| `2` | Uso/argumentos inválidos |
| `3` | O `check` foi feito e encontrou erros. O resultado sai no stdout, como no `0` |

## Testes

```sh
make test-semantic
```

Executa `test/kylix_semantic_test.ks` e `test/kylix_semantic_suite_test.ks`, validando fixtures sintéticas e projetos reais (`knote`, `klink`, `kaptain`, `kcri`, `kcenter`).
