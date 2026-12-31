# Declarações

## SEM-FUNCTION-001 — módulo e contratos
Um módulo declara `-module(nome).`, funções públicas com -export([nome/aridade]) e tipos com -export_type([nome/aridade]). Cláusulas da mesma função terminam em ;, última em ponto. Diretivas OTP e macros seguem a gramática referenciada. Atributos dedicados têm gramática e contexto próprios.
Todo .ks escrito pelo autor possui -spec para funções públicas e privadas. Ausência é erro; funções auxiliares geradas pelo compilador têm tratamento próprio. -strict_types e opção strict_types foram removidas (#165); o tradutor injeta -compile(type_errors). .erl continua Erlang puro.
```erlang
-module(counter).
-export([next/1]).
-spec next(non_neg_integer()) -> pos_integer().
next(N) -> N + 1.
```
Não usar term()/any(), flags permissivas ou forma legada para ocultar defeito. Uma cláusula sem spec é inválida na edição atual, mesmo privada. Spec não prova todas as propriedades de execução.

## SEM-CALL-001 — defaults e argumentos nomeados
```erlang
-spec range(First :: integer(), Last :: integer() ?= First + 2) -> [integer()].
range(First, Last) -> First..Last.
```
Defaults ?= só nos últimos parâmetros, primeira cláusula ou spec única, não nas duas. Avaliados a cada chamada, podem referir anteriores. Aridades extras não podem colidir com funções escritas. Exportar aridades chamadas externamente; chamada por nome resolve nome do spec (ou primeira cláusula com defaults), pode usar aridade máxima exportada. Nome público é contrato. `range(Last := 3, First := 1)` reordena após avaliar valores na ordem escrita, defaults no módulo chamado. Posicionais primeiro. Nome repetido/desconhecido ou obrigatório ausente falha; apply, fun variável e método não aceitam argumentos nomeados. Resolução externa usa source/BEAM com metadata; não adivinhar.

## SEM-ROUTE-001 — rotas
Forma atual #187: -route({"/healthz", [get], healthz}). ou lista não vazia de tuplas. Antes das funções. Path começa /; parâmetros <nome>, <string:nome>, <int:nome>, <path:nome> com fechamento. Handler local aridade 1 existente e exportado (export_all também reconhecido). Métodos get/post/put/patch/delete/head/options/socket não vazios; socket sozinho. Path normalizado+método duplicado é erro, mesmo nomes de parâmetros distintos. Inline removido. Não confundir com futura -route map e Security (#200).
```erlang
-module(health).
-route({"/healthz", [get], healthz}).
-export([healthz/1]).
-spec healthz(request()) -> response().
healthz(_) -> "ok".
```
Eventos handler.before(Req), etc. geram funções com ponto; catálogo de eventos/aridades em FLASH.md. Tipos/helpers web são contextualizados. -route não concede segurança.
## Segurança declarativa (`-auth`, `-policy`, `-route` em mapa) (#200)
- `-auth(#{default => deny}).` declara escopo protegido no cabeçalho do módulo (antes de qualquer função); apenas `default => deny` é aceito.
- `-policy({Nome, #{...}}).` declara uma política nomeada no cabeçalho; `public` e `deny` são reservados. Chaves permitidas: `authenticated`, `principals` (catálogo fechado `user | service | agent | service_account`), `roles`, `permissions`, `authorizer`, `authorize`. Chaves desconhecidas são erro de compilação.
- `-route(#{path => "...", methods => [...], handler => ..., policy => ...}).` amplia `-route` com política explícita. Em módulos protegidos, toda rota exige `policy` (`public`, `deny` ou política declarada); omissão ou referência desconhecida é erro de compilação e startup fail-closed no `kylix_flash`.

Evidência: lib/kylix_ks.ks:routes/1, validate_route_attrs/2, reject_inline_routes/1, check_strict_contracts/4; lib/kylix_flash.ks:app/2, enforce_security/3; docs/FLASH.md, docs/SECURITY.md e SINTAX_SUGAR.md; test/kylix_ks_test.erl, test/kylix_security_dsl_test.ks.

## SEM-SQL-001 — declarações SQL nativas (`-sql`) (#236)
A declaração `-sql nome :: <bloco>.` define SQL declarativo no cabeçalho do módulo com palavras-chave SQL estritamente contextuais (nunca reservadas globalmente):
- `#{ SELECT ... }` (ou DML com `RETURNING`) gera o tipo de linha derivado `nome/0` (mapa fechado com campos conhecidos; colunas cujo tipo depende do SGBD usam `kylix_db:sql_value()`, sem `any()`/`term()`), a função descritora pura `nome/0` (`kylix_db:sql_query(nome(), Params)`) e o atributo `-kylix_sql(...)`.
- `#record{ SELECT ... }` valida projeções contra os campos do `-record` alvo em compile-time, respeitando defaults e validação de tipos na materialização.
- `{ INSERT | UPDATE | DELETE | CREATE | ALTER | DROP ... }` gera um descritor de comando (`kylix_db:sql_command(Params)`), com efeito classificado (`write` ou `schema`).

Regras obrigatórias:
- Um único statement por declaração `-sql`; múltiplos statements separados por `;` são erro de compilação.
- `SELECT *` e `tabela.*` são rejeitados em projeções tipadas; colunas/aliases duplicados e expressões sem `AS alias` são erro de compilação.
- Parâmetros nomeados `:param` são vinculados exclusivamente pelo driver (nunca interpolados) e proibidos em posições estruturais (`FROM`, `JOIN`, `INTO`, `UPDATE`, `SET`, `AS`, `ORDER BY` direction, DDL).
- Sem `-schema` obrigatório e sem conexão ao banco em compile-time: a preparação preguiçosa (`kylix_db:query/2,3`, `exec/2,3` ou `prepare/2`) resolve metadados no SGBD real (sem inferir da primeira linha) com cache isolado por conexão e detecção de schema drift.

Evidência: `spec/kylix.ebnf`, `lib/kylix_ks.ks` (`sql_preprocess/1`, `expand_sql_forms/3`, `sql_lex/3`, `sql_parse/3`), `src/kylix_mid.ks` (`instantiated_spec/4`), `lib/kylix_db.ks` (`query/2,3`, `exec/2,3`, `prepare/2`), `lib/kylix_db_port.ks`, `native/kylix-db-helper/src/main.rs`, `test/kylix_sql_test.ks`, `test/kylix_spec_test.erl`.
