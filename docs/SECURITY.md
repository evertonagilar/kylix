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
| `kylix_auth` | Escolhe o provider pela seção `security.authentication` do `application.yaml`. |
| `kylix_oauth2` | Provider `oauth2` único (`#201`), para EMSBus, Keycloak e KAuth: token JWT ou introspecção. |
| `kylix_issuer` | O servidor de autorização: metadados (RFC 8414 e OpenID Connect), chaves e pedidos por TLS. |
| `kylix_jwt` | Assinar e verificar JWT (RFC 7515 a 7519) com `crypto` e `public_key` do OTP. |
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

## Provider `oauth2` (`#201`)

```yaml
security:
  authentication:
    provider: oauth2
    issuer: "${AUTH_ISSUER}"
    audience: loja-api
```

```erlang
#{"security" := #{"authentication" := Section}} = kylix_config:load(loja),
{ok, Authenticator} = kylix_auth:start(Section),
kylix_flash:run(loja_web, #{authenticator => Authenticator}).
```

Uma opção desconhecida, inválida ou que o modo escolhido não usa é erro no início, com o nome da opção e sem o valor. No código, `kylix_security:start_provider(authenticator, oauth2, #{...})` recebe as mesmas opções com `_` no lugar de `-`.

| Opção | Padrão | O que é |
|---|---|---|
| `issuer`, `audience` | obrigatórias | Comparados como texto exato. `audience` pode ser uma lista; basta um deles no token. |
| `token-validation` | `jwt` | `jwt`: a assinatura é verificada aqui. `introspection`: cada token é uma pergunta ao servidor (RFC 7662). |
| `algorithms` | `RS256`, `PS256`, `ES256` | O algoritmo do token só escolhe entre estes. |
| `token-types` | `at+jwt`, `jwt` | Só `at+jwt` exige o perfil da RFC 9068. O Keycloak usa `JWT`. |
| `jwks-uri` | do discovery | Para um servidor sem discovery. |
| `hs256-secret` | | Segredo compartilhado, de 32 bytes ou mais. Exclui as chaves públicas. |
| `client-id`, `client-secret` | | A credencial desta API na introspecção. |
| `introspection-uri`, `introspection-cache` | do discovery, `0` | O cache, em segundos, é a janela em que um token revogado ainda vale. |
| `groups-claim`, `roles-claim`, `permissions-claim` | `groups`, `roles`, `permissions` | Nome ou caminho, como `realm_access.roles`. `scope` é separado por espaços. |
| `role-map` | | Só os papéis desta tabela passam, com o nome novo. |
| `allowed-clients` | todos | Os clientes (`client_id` ou `azp`) que podem usar esta API. |
| `kind`, `client-kinds`, `kind-claim` | `user` | Um token não diz sozinho que é de um serviço: quem configura diz para quais clientes, ou em qual claim. |
| `clock-skew` | `60` | Segundos de diferença entre os relógios, até 300. |
| `cacertfile` | do sistema | A autoridade do servidor, em PEM. |
| `timeout`, `refresh`, `max-age`, `wait` | `5000` ms, `300` s, `3600` s, `10000` ms | Prazo de cada pedido; idade em que as chaves são pedidas de novo; idade em que deixam de valer se o servidor não responde; espera entre dois pedidos. |

**Perfis por servidor**

| Servidor | Configuração | Verificado |
|---|---|---|
| Keycloak | `roles-claim: realm_access.roles`. O cliente precisa do mapper de audiência. Na introspecção, `client-id` e `client-secret` de um cliente confidencial. | `make test-keycloak`, com o Keycloak 26.4 |
| KAuth | Hoje assina com segredo compartilhado: `hs256-secret` e `kind-claim: principal_kind`. | testes do KAuth |
| EMSBus | Não atende: o token é opaco, sem introspecção (RFC 7662), sem audiência e sem chaves. O provider recusa a configuração com `missing_introspection`. | leitura do código e teste com um servidor igual |

**Garantias**

- Só são consultados endereços da configuração e os que os metadados daquele issuer dão. `jku`, `jwk` e `x5u` de um token são ignorados. É sempre HTTPS com a autoridade e o nome conferidos; HTTP só quando o issuer é desta máquina. Redirecionamentos não são seguidos, e uma resposta tem prazo e até 256 KB.
- Uma chave desconhecida faz buscar as chaves de novo, uma vez a cada `wait`, qualquer que seja o número de tokens.
- ID token e refresh token do servidor não são aceitos no lugar do access token.
- Se o servidor não responde, o programa inicia, e os tokens são recusados com 503. Se ele responde algo errado, o programa não inicia.

**Limites**

- Um JWT vale até expirar: a revogação só é vista por introspecção. Quem rouba um token pode usá-lo; não há DPoP nem mTLS.
- O tipo do principal por `client-kinds` vale para todos os tokens do cliente, também os de uma pessoa que entrou por ele. Use clientes separados para serviços.
- Chaves RSA de 2048 bits ou mais, e EC P-256. Outras são ignoradas.

Custo medido com o Keycloak na mesma máquina, por token: 0,2 ms pela assinatura, 1,9 ms por introspecção e menos de 0,1 ms por introspecção com cache.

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
make test-keycloak      # Keycloak de verdade, em um contêiner só do teste
make test-spec
make test-flash
```
