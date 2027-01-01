# Inventário e compatibilidade
Base `4a8a037` (pós #206–#215, #199–#201, #203, #229, #230) + #228. T = teste executado e aprovado; A = evidência por leitura de código/docs/testes; L = legado aceito; R = removido; P = proposta pendente; D = discrepância/limitação conhecida.
| Família | Estado | Evidência |
| --- | --- | --- |
| Unicode strings, regex, multiline/interpolação | T | #153/#177, `test-ks`, `test-spec` |
| .ks strict specs, flag removida | T | #165/#209, `test-ks`, `test-types`, `test-spec` |
| Enum/type moderno | T | #180/#207, `test-ks`, `test-spec` (incl. `mid_error` de enum inválido) |
| -type nome() legado | L/T | #180, `test-spec`; não usar para ocultar erro moderno |
| Refinements, checker de tipos | T/D | #165/#130/#209, `src/kylix_mid.ks`, `test-types` (70/70), `test-refine`, `test-spec` |
| Dot/índice, maps, patterns, records | T | #150/#152/#154/#172/#175/#176, `test-ks`, `test-spec` |
| Typed Properties | T | #185/#208, `docs/PROPERTIES.md`, `test-properties`, `test-spec` |
| Defaults, named, short fun, defer, safecall, match else | T | #129/#173/#174, `test-ks`, `test-spec` |
| Precedência | T | `infix_info/1`, `native_ast`, `test-spec` |
| Query, provider, lazy, for/yield | T | #155/#178/#181/#210, `test-query-provider` (18/18), `test-stream` (19/19), `test-spec` |
| Binary/proto/fixed size | T | #113/#179/#130/#215, `test-proto`, `test-compat` (21/21), `test-spec` |
| -grammar nomeada | T | #170/#210, `test-grammar` (17/17), `test-spec` |
| grammar ... end. e grammar_file anônimo | L | `docs/SINTAX_SUGAR.md` |
| -route tupla/lista inicial | T | #187/#207/#210, `test-ks`, `test-flash` (24/24), `test-spec` |
| inline route, -strict_types, ~"...", ~i"..." | R/T | `test-spec` (casos negativos rastreados) |
| -auth/-policy/-route map e contratos Security | T | #199–#201, #203, #229, #230 (`lib/kylix_ks.ks`, `lib/kylix_flash.ks`, `lib/kylix_security*.ks`, `test-security`, `test-spec`) |
| `-configfile`, contextos e `principal.campo` | T | #251/#252 (`lib/kylix_ks.ks`, `lib/kylix_config.ks`, `lib/kylix_context.ks`, VM, `test-context`, `test-spec` casos `SEM-CONTEXT-001`) |
| `-session` e `session.campo` | T | #255 (`lib/kylix_ks.ks`, `lib/kylix_session.ks`, `test-session`, `test-session-redis`, `test-security`, `test-spec` casos `SEM-SESSION-001`) |
| `-kv` e `kylix_kv` (memória, SQLite, Redis, réplicas) | T | #253 (`lib/kylix_ks.ks`, `lib/kylix_kv*.ks`, `lib/kylix_redis.ks`, `test-kv`, `test-kv-redis`, `test-spec` casos `SEM-KV-001`). O provider `distributed` é #254 (`lib/kylix_cluster*.ks`, `lib/kylix_consensus.ks`, `test-cluster`) |
| Kylix SQL (`-sql`), tipos derivados, migrações e admin tipado | T | #236/#239 (`lib/kylix_ks.ks`, `src/kylix_mid.ks`, `lib/kylix_db.ks`, `lib/kylix_db_migration.ks`, `lib/kylix_db_port.ks`, `native/kylix-db-helper`, `test-sql`, `test-db`, `test-sqlite`, `test-spec`) |
| `kylix_db:query_sql/3`, `kylix_db:exec_sql/3` | R/T | #239 (`lib/kylix_ks.ks`, `src/kylix_mid.ks`, `test-spec` casos negativos `SEM-SQL-002`) |
| Semantic facts/diag/CLI/MCP | T | #189–193/#211, `test-semantic` (com `[NOT RUN]` explícito sem submódulos) |
| APIs efeitos/contratos/mailbox | A | #194–196, `docs/SEMANTIC_ENGINE.md` |
| -effect/requires/ensures/-mailbox/pid(T) como sintaxe nova | P | `docs/SEMANTIC_ENGINE.md` princípio 4 |
| Config/DB/YAML/HTTP | T (interfaces), capacidades variáveis | #182/#166/#181; não são gramática |
| OTP forms/macros/processos | T/D | `test-compat` (21/21), `bootstrap`, `test-spec` (`spec_macros_otp`, `spec_concurrency`) |
## Lacunas
TIPOS.md descreve regime .erl/avisos; `check_strict_contracts` e `type_errors` em `.ks` são a norma vigente. No Erlang/OTP oficial (`OTHER`), casos `mid_error` reportam `NOT RUN` para a etapa semântica do `kylix_mid`. A EBNF referencia formas OTP especiais explicitamente (`lexical.md`); não é transcrição completa de `epp` e de todos os releases OTP. Fases futuras pendentes (ex.: cliente web OIDC `#202`, auditoria declarativa de segurança no Semantic Engine `#204`, sintaxes novas de `#194–#196`, Typestate `#220`, unidades `#222`, Confidential Types `#226`) só passam a norma após implementação, testes de conformidade e aceite.
