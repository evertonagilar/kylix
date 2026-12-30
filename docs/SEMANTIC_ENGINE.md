# Kylix Semantic Engine

O **Kylix Semantic Engine** (`kylix_semantic`) expõe os fatos semânticos do compilador — módulos, funções, contratos `-spec`, tipos, rotas `-route`, referências/chamadas e dependências — como um snapshot determinístico e somente leitura, reutilizável por humanos, ferramentas, IDEs e agentes de IA.

> Épico arquitetural: [kylix#188](https://github.com/evertonagilar/kylix/issues/188) · Fase 1: [kylix#189](https://github.com/evertonagilar/kylix/issues/189)

## Princípios

1. **Fonte única de verdade:** reaproveita `kylix_ks` (`scan/1`, `grammar/1`, `forms/2`, `tree/1`, `parse_route_attr/2`) e os chunks BEAM (`exports`, `KSpc`, `abstract_code`, `attributes`). Não cria segundo parser nem segunda álgebra de tipos.
2. **Incerteza explícita:** distingue origem (`authored`, `generated`, `imported`, `external`) e certeza (`declared`, `resolved`, `unknown`). Chamadas dinâmicas (`apply/2,3`, `M:Var(...)`, `Var:F(...)`) e dependências BEAM sem `KSpc`/`abstract_code` são reportadas como `unknown`.
3. **Somente leitura e seguro:** não executa código do projeto, não chama `M:module_info/1`, não abre rede e ignora `.env`, `.pem`, `.key`, `.db`, `build/`, `_build/`, `node_modules/`, `deps/` e symlinks que apontem para fora da raiz.
4. **Determinístico:** `snapshot_id` é um SHA-256 derivado de `schema_version`, versão do compilador, `KYLIX_TARGET` e hashes dos arquivos indexados.

## API (`lib/kylix_semantic.ks`)

```erlang
{ok, Snap} = kylix_semantic:project("."),
{ok, Mod}  = kylix_semantic:module(Snap, knote_web),
{ok, Fn}   = kylix_semantic:function(Snap, {knote_web, get_note, 1}),
{ok, Refs} = kylix_semantic:references(Snap, {knote_web, get_note, 1}),
Routes     = kylix_semantic:routes(Snap),
Summary    = kylix_semantic:to_map(Snap).
```

### Opções de `kylix_semantic:project/2`

| Opção | Padrão | Descrição |
|---|---|---|
| `beam_paths` | `[]` | Pastas ou arquivos `.beam` externos a inspecionar via `beam_lib:chunks/3` |
| `include_tests` | `true` | Inclui arquivos sob `test/` |
| `include_deps` | `false` | Descobre `.beam` em `build/deps` e `deps/` |

### Extração de fatos no compilador (`lib/kylix_ks.ks`)

```erlang
{ok, Facts} = kylix_ks:facts("src/meu_modulo.ks").
{ok, Facts} = kylix_ks:facts_string(Source, "meu_modulo.ks", #{}).
```

Quando um arquivo `.ks` contém erro de sintaxe ou função sem `-spec`, `facts/1,2` preserva os fatos coletados e registra os problemas em `errors` com `completeness => partial` (o compilador normal continua rejeitando falta de `-spec` conforme `#165`).

## Testes

```sh
make test-semantic
```

Executa `test/kylix_semantic_test.ks` cobrindo:
- fixtures `.ks`, `.erl` e `.beam` sem `KSpc`/`debug_info`;
- rotas `-route`, chamadas locais, remotas, `fun M:F/A` e `apply` dinâmico (`unknown`);
- determinismo e invalidação de `snapshot_id`;
- análise parcial com `-spec` ausente;
- colisão de módulos homônimos e raiz inválida;
- indexação real read-only de `knote` e `klink` (quando presentes em `test/projects/`).

## Limitações da Fase 1 (`#189`)

- Inferência de tipos refinados/fluxo completo e efeitos colaterais serão conectados nas fases `#194`–`#196`.
- Diagnósticos estruturados com códigos estáveis e sugestões verificáveis entram na `#190`.
- `Project.functions`/`Query Provider` entram na `#191`; CLI (`inspect`/`impact`/`explain`/`check`) na `#192`; MCP local na `#193`.
- A extração inicial de `calls` percorre o corpo da função após `->` a partir da árvore de tokens do `kylix_ks`; chamadas indiretas por variáveis ou `fun` passadas como argumento são marcadas como `unknown` ou não expandidas.
