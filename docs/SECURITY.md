# Kylix Security

Fundação declarativa e tipada de autenticação, autorização e gestão de identidades do Kylix (épico `#198`).

## Separação de contratos (`#199`)

Autenticação, autorização de recurso e administração de identidades são contratos independentes:

| Módulo | Responsabilidade |
|---|---|
| `kylix_security` | Enums fechados (`principal_kind`, `authn_error`, `denial_reason`, `authorization_error`, `identity_error`), tipos (`subject`, `principal`, `decision`, `policy_spec`, `authorization_context`), avaliação declarativa fail-closed, anti-forjamento de `principal`, registro allowlisted de providers, execução com timeout, auditoria e redação de segredos. |
| `kylix_authenticator` | Behaviour de validação de credenciais (`init/1`, `close/1`, `capabilities/1`, `authenticate/3` e callbacks opcionais de login/callback/logout). |
| `kylix_authorizer` | Behaviour de decisão de autorização (`authorize/1` puro ou `init/1`, `close/1`, `authorize/2` com estado). |
| `kylix_identity_manager` | Behaviour opcional de administração de usuários e grupos com caller explícito (`get_user/2`, `list_users/2`, `create_user/3`, `disable_user/3`, `list_groups/2`, `set_membership/4`). |
| `kylix_oauth2` | Provider `oauth2` único (`#201`): validação estrita JWT (`HS256`/`RS256`/`ES256`, rejeição de `alg=none`, checagem de `iss`/`aud`/`exp`/`nbf`), introspecção opaca RFC 7662 e validação de discovery RFC 8414 / OIDC. |
| `kylix_local_auth` | Authenticator e Identity Manager local (`#203`): senhas com KDF versionado `pbkdf2-sha256` (salt CSPRNG, comparação em tempo constante), sessões opacas server-side com hash SHA-256, rate limiting e controle de acesso administrativo. |

## Invariantes de segurança

- **Identidade composta:** `subject` exige `issuer` + `id` (nunca email mutável); `same_subject/2` exige igualdade de ambos.
- **Enums fechados (`#180`):** `principal_kind` aceita somente `user | service | agent | service_account`. Parsing de entrada externa usa catálogo fechado (`parse_principal_kind/1`), nunca conversão arbitrária de string para átomo.
- **Anti-forjamento:** `principal` só é considerado verificado quando emitido por `principal_from_claims/2` no middleware/authenticator confiável. `strip_forged_principal/1` remove campos forjados pelo cliente.
- **Fail-closed:** ausência de credencial, erro de provider, timeout, exceção ou retorno fora do contrato nunca viram `allow`. Listas de `roles` e `permissions` em políticas exigem **todos** os itens por padrão.
- **Redação:** `redact/1` remove recursivamente `authorization`, `token`, `password`, `client_secret`, `cookie`, `api_key`, `private_key` e similares antes de logs ou auditoria.

## DSL declarativa e integração fail-closed ao Kylix Flash (`#200`)

Módulos web protegidos declaram segurança no cabeçalho usando a gramática normativa do Kylix (`spec/kylix.ebnf`):

```erlang
-module(my_api).
-auth(#{default => deny}).

-policy({notes_read, #{
    principals => [user, agent],
    permissions => ["notes:read"]
}}).

-route(#{path => "/healthz", methods => [get], handler => healthz, policy => public}).
-route(#{path => "/notes", methods => [get], handler => notes, policy => notes_read}).
```

- **Validação em compilação (`lib/kylix_ks.ks`):** `-auth`, `-policy` e `-route` precisam estar no cabeçalho antes das funções; `-auth` aceita apenas `default => deny`; `-policy` rejeita nomes reservados (`public`, `deny`), chaves desconhecidas e valores fora do enum fechado `principal_kind` (`user | service | agent | service_account`); em módulos protegidos toda rota exige `policy` explícita e declarada.
- **Execução fail-closed (`lib/kylix_flash.ks`):** antes de qualquer hook `-before`, `f.before`, upgrade WebSocket ou handler, o Flash remove `principal` forjado, autentica via `authenticator` configurado (com timeout), anexa o `principal` verificado (`Req.principal()`) e avalia a política. Credencial ausente/inválida/expirada retorna `401 Unauthorized` (`WWW-Authenticate: Bearer`), acesso negado retorna `403 Forbidden`, e indisponibilidade ou erro de provider/authorizer retorna `503 Service Unavailable`, sem executar `-before` nem o handler.

## Auditoria (`#204`)

O Semantic Engine lê as rotas e as políticas do fonte, sem executar o programa e sem consultar um provedor de identidade:

```sh
kylix semantic query routes policy=public --select=method,path,handler
kylix semantic query policies "permissions~=clusters:delete" --select=id,routes
kylix semantic query security without_policy=1
kylix semantic impact policy:clusters:cluster_admin    # rotas, handlers e callback
kylix semantic check                                   # rota sem política, política desconhecida
```

- Um callback de outro repositório aparece como `unresolved`: não está no projeto, mas pode existir.
- Só o que está escrito no fonte é conhecido. Se um grupo não existe no provedor de identidade, a auditoria não tem como saber.
- Ausência de erro não prova que a aplicação é segura.
- Usuários, tokens, senhas e arquivos de ambiente não são lidos nem mostrados.

As mesmas consultas, pela linguagem, estão em [SEMANTIC_ENGINE.md](SEMANTIC_ENGINE.md).

## Validação

```sh
make test-security
make test-spec
make test-flash
```
