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

## SEM-CONTEXT-001 — contextos e `-configfile` (#251, #252)
`-configfile(nome, tipo).` e `-configfile(nome, tipo, "arquivo").` declaram um **contexto**: um valor imutável, lido de um arquivo da pasta de recursos antes de o programa começar, que qualquer módulo da aplicação lê pelo nome. Sem o terceiro argumento, o arquivo é `application.yaml`.
```erlang
-module(shop).
-export([main/1]).
-type app_config :: #{server := #{host := string, port := pos_integer}}.
-configfile(config, app_config).
-spec main([charlist()]) -> ok.
main(_) -> io:format("~ts:~w~n", [config.server.host, config.server.port]).
```
- Só um módulo da aplicação declara: o que tem `main/1`, ou `start/2` com `-behaviour(application)`. O nome desse módulo identifica a aplicação. Vários `-configfile` nele são aceitos, com nomes diferentes. `principal` e `session` são nomes do Kylix.
- O tipo é do próprio módulo, sem argumentos: um mapa ou record com as chaves conhecidas, ou uma lista deles. `map()`, no tipo ou dentro dele, é erro.
- O arquivo é relativo à pasta de recursos, sem `..`, com a extensão `.yaml`, `.yml` ou `.json`. `idle-timeout` no arquivo é `idle_timeout` no tipo; o resto do nome é exato.
- **Leitura**: o nome de um contexto em uma expressão é o valor dele, com o tipo declarado: `config.server.port`, `#{server := S} = config`, `from S in config.services`. Um campo que o tipo não tem é erro de compilação.
- **O átomo continua a existir**: `'config'`, entre aspas, é o átomo, e a chave de um mapa ou de um record, uma chamada `config(...)`, `config:f()` e o nome de um tipo não mudam. Sem aspas em um pattern, ou em uma guarda, o nome é erro. `principal` sozinho é um átomo; só `principal.campo` lê quem pede.
- **Início**: todos os arquivos são lidos, convertidos e validados; depois rodam os eventos `nome.loaded(Valor)`, na ordem das declarações; depois todos os contextos são publicados, de uma vez. Uma falha em qualquer etapa para o programa e não publica nada. O evento é opcional, responde `ok` e não lê ainda o contexto.
- Ler um contexto que não foi publicado é o erro `{no_context, {Aplicacao, Nome}}`, e `principal.campo` fora de um pedido autenticado é `{no_context, principal}`.
- Nada escreve em um contexto. Os módulos de outra aplicação não veem o nome: para eles, é um átomo. Em `.erl` não há contextos.

Evidência: `lib/kylix_ks.ks` (`contexts/2`), `lib/kylix_config.ks` (`start/4`), `lib/kylix_context.ks`, `vm/kylix_bif.rs` (`context_value`), `docs/CONFIG.md`, `test/kylix_context_test.ks` e os casos `spec_context*`.

## SEM-KV-001 — stores de chave e valor (`-kv`) (#253)
`-kv(nome, Chave, Valor).` declara uma **store**: valores por chave, com os dois tipos conhecidos, que qualquer módulo da aplicação usa pelo nome nas funções de `kylix_kv`.
```erlang
-module(shop).
-export([price/1]).
-type product :: #{name := string, price := float}.
-kv(products, string, product).
-spec price(string()) -> {ok, float()} | {error, kylix_kv:kv_error}.
price(Id) -> maybe {ok, P} ?= kylix_kv:get(products, Id), {ok, P.price} end.
```
- Qualquer módulo da aplicação declara. O nome é único entre as stores e os contextos da aplicação. `principal` e `session` são nomes do Kylix.
- Cada tipo é um nome sem argumentos: do módulo, de outro módulo (`mod:t`) ou do Erlang. `any`, `term` e `dynamic` são erro. Os tipos do próprio módulo passam a ser exportados.
- O nome em uma expressão é a descrição da store, de tipo `kylix_kv:store(Chave, Valor)`: a chave e o valor errados são erro de compilação. `nome.campo` é erro. Sem aspas em um pattern, ou em uma guarda, o nome é erro; `'nome'` é o átomo, com as mesmas exceções de `SEM-CONTEXT-001`.
- `from X in nome` e `join X in nome` leem os valores: é `kylix_kv:rows(nome)`, que falha com `{query_error, {too_many_rows, Nome}}` acima do limite.
- **Início**: abre as stores o módulo com `-configfile` ou, sem ele, cada um com `main/1`, ou com `start/2` e `-behaviour(application)`. A ordem é ler e validar os arquivos, abrir as stores, rodar os eventos, publicar os contextos. Uma falha fecha o que abriu e para o programa. Usar uma store que ninguém abriu é o erro `{no_store, {Modulo, Nome}}`.
- **Onde ficam**: o campo `kv`, de tipo `kylix_kv:config()`, do tipo de um `-configfile`. Sem o campo, em memória. Com ele, uma store que falta na seção ou que não existe na aplicação é erro no início.
- Em `.erl` não há stores.

Evidência: `lib/kylix_ks.ks` (`own_stores/1`, `startup/3`), `lib/kylix_kv.ks`, `lib/kylix_kv_provider.ks`, [KV.md](../docs/KV.md), `test/kylix_kv_test.ks` e os casos `spec_kv*`.

## SEM-SESSION-001 — a sessão de quem entrou (`-session`, `session`) (#255)
`-session(tipo).` diz o que a aplicação guarda na sessão de quem entrou pelo navegador. `session` é o valor dela, um record do Kylix com o tipo em `data`.
```erlang
-module(shop).
-export([theme/0, choose/1]).
-type user_session :: #{theme => string}.
-session(user_session).
-spec theme() -> string().
theme() -> session.data?.theme ?? "light".
-spec choose(string()) -> ok | {error, kylix_session:session_error()}.
choose(Theme) -> kylix_session:update(#{theme => Theme}).
```
- Só um módulo da aplicação declara, uma vez, e qualquer módulo usa. O tipo é do próprio módulo, sem argumentos: um mapa de chaves conhecidas, todas opcionais (`=>`). Ele passa a ser exportado.
- O record é `#session{id, subject, created_at, expires_at, last_accessed, data}`. Um módulo que usa `session.campo` ou `#session{...}` o recebe do compilador; se já tem um record `session` seu e lê a sessão, é erro. Um campo que não existe é erro.
- Com uma `-session` na aplicação, `session` em uma expressão é o valor. Em um pattern ou em uma guarda é erro, com as exceções de `SEM-CONTEXT-001`, e `'session'` é o átomo. Sem ela, `session` sozinho é o átomo, e só `session.campo` lê, sem nada em `data`.
- `kylix_session:update(Mapa)` troca as chaves do mapa nos dados e mantém as outras. O argumento é do tipo declarado. Sem `-session`, é erro de compilação.
- A sessão existe onde `principal` existe, se quem pediu entrou com uma sessão. Fora disso, ler, mudar e encerrar são o erro `{no_context, session}`.
- Em `.erl` não há `session`.

Evidência: `lib/kylix_ks.ks` (`own_session/1`, `session_record/4`, `accessor/3`), `lib/kylix_session.ks`, `lib/kylix_flash.ks` (`in_name_of/2`), `vm/kylix_bif.rs` (`bif_context`), [SECURITY.md](../docs/SECURITY.md#sessões-255), `test/kylix_session_test.ks` e os casos `spec_session*`.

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

## SEM-SQL-002 — consolidação do SQL nativo e remoção da API textual pública (#239)
SQL escrito em código de aplicação `.ks` deve usar declarações `-sql` (`kylix_db:query/2,3`, `kylix_db:exec/2,3`, `kylix_db:prepare/2`) ou Kylix Query (`kylix_db:table/2,3`).
- `kylix_db:query_sql/3` e `kylix_db:exec_sql/3` foram removidas da API pública, sem aliases depreciados, flags de compatibilidade ou módulo público equivalente de SQL arbitrário.
- Chamadas diretas, referências `fun kylix_db:query_sql/3` / `fun kylix_db:exec_sql/3` e `apply(kylix_db, query_sql|exec_sql, ...)` estaticamente resolvíveis são rejeitadas em tempo de compilação (`lib/kylix_ks.ks` e `src/kylix_mid.ks`) com diagnóstico orientando o uso de `-sql`, Kylix Query, `kylix_db_migration` ou APIs administrativas tipadas.
- Chamadas dinâmicas indiretas também falham em runtime (`undef`): `kylix_db` não exporta as primitivas textuais que `-sql`, Query Provider, migrações e operações administrativas usam.
- Visibilidade real: o contrato dos adaptadores (`db_exec/3`, em `kylix_db_port` ou no módulo da opção `adapter`) e o callback `kylix_db:execute/3` do Query Provider são exportados, porque outros módulos os chamam, e recebem SQL já montado. São infraestrutura, e não API de aplicação; o compilador ainda não recusa que uma aplicação os chame. Não há sandbox de runtime contra código hostil na VM.
- Diagnóstico estável: `KYLIX-SQL-REMOVED-API`.
- Migrações versionadas em arquivos `.sql` (`src/main/resources/db/migration/V<num>__<desc>.sql`) são gerenciadas por `kylix_db_migration:apply/2,3`, `status/2,3`, `history/1`, `discover/1,2` (execução via `exec_script` do driver, sem divisão ingênua por `;`). Cada uma é atômica no SQLite, com o seu registro no histórico; um script não pode controlar a transação.
- Operações administrativas e configuração de conexão usam contratos tipados (`kylix_db:connect/1` com `#datasource{}`, `ping/1`, `integrity_check/1`, `backup/2,3`, `restore/2,3`, `diagnose/1`), reportando `{error, {unsupported_driver_feature, Dialect, Feature}}` quando uma operação não é suportada pelo driver.

Evidência: `spec/kylix.ebnf`, `lib/kylix_ks.ks` (`sql_preprocess/1`, `expand_sql_forms/3`, `sql_lex/3`, `sql_parse/3`, `check_removed_api/4`), `src/kylix_mid.ks` (`instantiated_spec/4`, `exists/4`), `lib/kylix_db.ks` (`query/2,3`, `exec/2,3`, `prepare/2`, `connect/2`, `ping/1`, `integrity_check/1`, `backup/2,3`, `restore/2,3`, `diagnose/1`), `lib/kylix_db_migration.ks`, `lib/kylix_db_port.ks`, `native/kylix-db-helper/src/main.rs`, `test/kylix_sql_test.ks`, `test/kylix_db_test.ks`, `test/kylix_sqlite_real_test.ks`, `test/kylix_spec_test.erl`.
