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
