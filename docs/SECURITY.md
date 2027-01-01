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
| `kylix_cli_login` | O login de uma pessoa em um programa de terminal, pelo navegador, com o token em um arquivo só dela. |
| `kylix_keycloak` | O provider `keycloak` de administração: usuários e grupos de um realm, pela API de administração dele. |
| `kylix_kauth` | O provider `kauth_admin` de administração: as pessoas e os grupos do KAuth. |
| `kylix_ldap` | Pessoas e grupos de um LDAP ou Active Directory, com a senha conferida nele. |
| `kylix_auth` | Escolhe o provider pela seção `security` do `application.yaml`. |
| `kylix_oauth2` | Provider `oauth2` único (`#201`), para EMSBus, Keycloak e KAuth: token JWT ou introspecção. |
| `kylix_issuer` | O servidor de autorização: metadados (RFC 8414 e OpenID Connect), chaves e pedidos por TLS. |
| `kylix_jwt` | Assinar e verificar JWT (RFC 7515 a 7519) com `crypto` e `public_key` do OTP. |
| `kylix_login` | Os endereços `/auth/...` do login em um navegador, o cookie e a conferência da origem (`#202`). |
| `kylix_oidc` | O OpenID Connect desse login. |
| `kylix_session` | As sessões, de quem entra por um servidor de identidade ou com as contas locais, em memória, SQLite, Redis ou nas réplicas da aplicação (`#255`). |
| `kylix_local_auth` | Provider `local` (`#203`): contas, grupos e sessões de um programa autônomo. |
| `kylix_oauth2_server` | As regras de um servidor de autorização, para quem emite tokens: o KAuth. |
| `kylix_local_store` | O SQLite dessas contas, com as migrações e a permissão do arquivo. |
| `kylix_password` | Como uma senha é guardada (PBKDF2-HMAC-SHA256) e quantas são conferidas por vez. |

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
- **O que um `authorizer` recebe:** além do principal e da política, `request` tem `method`, `path`, `args` (o que a rota leu no caminho, igual ao que o handler recebe), `query` e `upgrade` (o pedido abre um WebSocket). Assim uma regra que depende do recurso não precisa interpretar o caminho de novo.
- **A página da recusa:** com `-errorhandler({403, Função})`, e o mesmo para 401 e 503, a aplicação escreve o corpo. `Req.denied` tem `reason` e `principal` (`none` se ninguém foi identificado). O status e o `WWW-Authenticate` continuam os do Flash.
- **O que fica aberto:** um stream ou um WebSocket confere a cada 25 segundos quem pediu e a política. Se a credencial acabou ou a permissão foi tirada, ele termina.

## Quem pede: `principal` (`#251`)

Em um pedido autenticado, qualquer função lê quem pede, sem receber o `Req`:

```erlang
-spec current_user_id() -> string().
current_user_id() -> principal.subject.id.
```

O tipo é `kylix_security:principal()`, e um campo que ele não tem não compila. O Flash põe o principal que o provider verificou antes do handler, e o tira depois, também quando o handler falha: o processo que atende o pedido seguinte da mesma conexão começa sem ninguém. Vale também para cada parte de uma resposta em pedaços e para cada evento de um WebSocket.

- Fora de um pedido autenticado, em uma rota `public` inclusive, a leitura é o erro `{no_context, principal}`: falha fechada.
- Um processo que o handler cria **não** herda o principal. Passe a ele o que ele precisa.
- Só o Flash escreve. Outra chamada de `kylix_context:bind/1` é o erro `not_allowed`. Isso impede um engano ou um atalho, e não um módulo hostil na mesma VM.
- `principal` sozinho continua a ser um átomo; só `principal.campo` lê.

Ler o principal não autoriza nada: quem decide é a `-policy`.

## Provider `oauth2` (`#201`)

```yaml
security:
  authentication:
    provider: oauth2
    issuer: "${AUTH_ISSUER}"
    audience: loja-api
```

```erlang
#{"security" := Security} = kylix_config:load(loja),
{ok, Authenticator} = kylix_auth:start(Security),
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
| `client-id`, `client-secret` | | A credencial desta API na introspecção e no login pelo navegador. |
| `browser-login` e as opções dele | | Veja [Login pelo navegador](#login-pelo-navegador-202). |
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

## Provider `local` (`#203`)

Contas, grupos e sessões guardados pelo próprio programa, para uma instalação autônoma: sem servidor de banco, de identidade ou cluster. É uma escolha da configuração, e nunca o que se usa quando um servidor de identidade não responde. Não emite tokens para outros programas; isso é do KAuth.

```yaml
security:
  authentication:
    provider: local
  identity-management:
    provider: local
  storage:
    driver: sqlite
    path: "${IDENTITY_DB_PATH}"
  authorization:
    provider: policy
```

```erlang
{ok, Authenticator} = kylix_auth:start(Security),
{ok, Accounts} = kylix_auth:accounts(Authenticator),
{ok, #{token := Token}} = kylix_local_auth:login(Accounts, "ana", Password, #{remote_addr => Address}).
```

**A primeira conta.** Não há usuário nem senha padrão. O programa oferece um comando que chama `kylix_local_auth:bootstrap_terminal(Accounts)`, que pede o nome e a senha no terminal, sem mostrá-la. Sem terminal, ele recusa. Só funciona enquanto não existe nenhuma conta, e de duas chamadas simultâneas só uma cria.

```erlang
main(["create-admin"]) -> {ok, _} = kylix_local_auth:bootstrap_terminal(accounts());
```

**Opções**

| Opção | Padrão | O que é |
|---|---|---|
| `storage.driver`, `storage.path` | obrigatórias | `sqlite` com o arquivo, separado do banco da aplicação, ou `memory`, que é para testes: as contas acabam com o programa. |
| `issuer` | `kylix:local` | O emissor no `subject` das contas. |
| `kdf-iterations` | `600000` | Iterações do PBKDF2-HMAC-SHA256: o que a OWASP recomenda, e também o mínimo em arquivo. |
| `kdf-workers`, `kdf-queue` | metade dos processadores, `64` | Quantas senhas são conferidas por vez e quantas esperam. As outras recebem `unavailable`. |
| `password-min` | `15` | Caracteres. É o que o NIST SP 800-63B pede quando a senha é o único fator; o mínimo aceito é 8. |
| `session.*` | | O tempo de uma [sessão](#sessões-255) e onde ela fica. |
| `browser-login` | | `form` liga o [login pelo navegador](#login-pelo-navegador-202). |

**Funções**

| Para quê | Funções de `kylix_local_auth` |
|---|---|
| Entrar | `login/4` (senha e sessão), `verify_login/3,4` (só a senha), `change_password/4` |
| Sessão | `verify_session/2`, `rotate_session/2`, `revoke_session/2`, `create_session/2` |
| Administrar | `create_user/3`, `disable_user/3`, `enable_user/3`, `set_password/4`, `set_membership/4`, `set_roles/4`, `set_permissions/4`, `revoke_user_sessions/3` |
| Consultar | `get_user/2`, `list_users/2`, `list_groups/2`, `list_audit/3` |
| Guardar | `backup/3` |

**Garantias**

- Cada senha tem o seu salt, e as iterações ficam junto do hash. Se `kdf-iterations` aumentar, o hash é refeito no próximo login da pessoa.
- As sessões ficam no arquivo das contas, a não ser que `session.provider` diga outro lugar, e continuam depois de reiniciar o programa.
- Trocar a senha ou desabilitar a conta encerra todas as sessões dela, na mesma transação e onde quer que as sessões estejam. Grupos e papéis são lidos a cada requisição, então uma mudança vale na hora.
- Nome errado, senha errada e conta desabilitada têm a mesma resposta e custam o mesmo trabalho.
- Em um minuto, são aceitas 5 senhas erradas para uma conta vindas de um endereço, 50 para uma conta e 50 de um endereço. O limite por conta é maior para que um estranho não tranque o dono. O endereço é o da conexão; cabeçalhos não contam.
- Só quem tem o papel `admin` ou a permissão `identity:admin` administra, e isso é conferido no banco na hora da mudança. A última conta que administra não pode ser desabilitada nem perder o direito.
- Cada mudança e o seu registro de auditoria são uma transação só: valem os dois, ou nenhum. Ficam os 100.000 registros mais novos.
- `Ana` e `ana`, ou `José` escrito de duas formas em Unicode, são a mesma conta.
- O arquivo é criado com modo `0600`, em uma pasta `0700`. Se outros usuários da máquina puderem lê-lo, o programa não inicia.

**Limites**

- Não há segundo fator, recuperação de senha por e-mail nem LDAP. Quem esqueceu a senha recebe outra de um administrador (`set_password/4`). Se o único administrador esquecer a sua, a saída é restaurar um backup.
- A contagem de senhas erradas fica na memória e recomeça com o programa. Atrás de um proxy, o endereço é o do proxy, e o limite por endereço vale para todos os que passam por ele.
- O arquivo é de uma máquina. Para várias réplicas, use um servidor de identidade e o provider `oauth2`.
- O backup tem os hashes das senhas: `backup/3` o cria com modo `0600`, e guardá-lo bem é de quem o copia. Para restaurar, pare o programa e ponha a cópia no lugar do arquivo, sem os `-wal` e `-shm` antigos.

**Em produção:** ponha o arquivo em um disco local do serviço, com um usuário só dele; sirva o login por HTTPS; crie um segundo administrador; faça backup.

Medido em uma máquina de 16 threads: um login leva 52 ms, e conferir uma sessão, 0,1 ms. Com 40 logins ao mesmo tempo e 2 workers, conferir uma sessão continuou em 0,1 ms na mediana e 1,8 ms no percentil 99.

## Login em um programa de terminal (`kylix_cli_login`)

O programa abre a página do servidor de identidade no navegador e recebe a volta em uma porta de `127.0.0.1`, aberta só durante o login (RFC 8252, código de autorização com PKCE). A senha nunca passa pelo programa.

```erlang
{ok, Login} = kylix_cli_login:login(#{issuer => Issuer, client_id => "loja-cli"}, fun(Url) -> io:put_chars([Url, "\n"]) end),
ok = kylix_cli_login:save(File, Login),
{ok, #{token := Token}} = kylix_cli_login:token(File),
{ok, _} = kylix_cli_login:logout(File).
```

- **No servidor de identidade**, crie um cliente público, sem segredo, com o endereço de retorno `http://127.0.0.1/auth/callback` em qualquer porta.
- `token/1` renova o token que está no fim. Vários processos podem pedir ao mesmo tempo: um renova, e os outros esperam.
- `logout/1` apaga os tokens do arquivo e revoga o *refresh token* no servidor. O token de acesso já emitido vale até expirar para quem só confere a assinatura.
- **O arquivo** tem modo `0600`, em uma pasta `0700`, e é recusado se outros usuários puderem lê-lo. Os tokens ficam nele sem criptografia: quem é esse usuário, ou `root`, consegue lê-los. O chaveiro do sistema não é usado.
- O navegador precisa estar na mesma máquina do programa.

## As regras de um servidor de autorização (`kylix_oauth2_server`)

O outro lado do provider `oauth2`: quem emite os tokens. O módulo tem só as regras do OAuth 2.0 e do OpenID Connect, sem banco e sem páginas. Ele lê e confere o que foi pedido e faz e confere os tokens. Guardar os códigos e as chaves, e falar com a pessoa, é do programa. O [KAuth](https://github.com/evertonagilar/kauth) é feito com ele.

```erlang
case kylix_oauth2_server:authorization(QueryString, fun clients:find/1) of
    {ok, Asked} -> ...;                                          %% login, consentimento e o código
    {error, {page, Error, Why}} -> ...;                          %% o cliente não é conhecido: ninguém é redirecionado
    {error, {redirect, To, Error, _}} -> ir(kylix_oauth2_server:answer(To, Issuer, [{"error", atom_to_binary(Error)}]))
end.
```

| Função | O que faz |
|---|---|
| `authorization/2` | Confere um pedido a `/authorize`: cliente, endereço de retorno, PKCE, escopo, `resource`, `prompt`, `max_age` |
| `answer/3` | O endereço de volta ao cliente, com `state` e `iss` (RFC 9207) |
| `fields/1`, `credential/2`, `is_authentic/2` | Os campos de um formulário, quem o cliente diz ser e se é mesmo ele |
| `exchange/1`, `granted/4`, `is_verifier/2` | O que é trocado em `/token`, o escopo permitido e o PKCE |
| `access_token/3`, `id_token/3`, `verified/4` | Os dois tokens. Um nunca é aceito no lugar do outro |
| `metadata/2` | O documento de descoberta |

- **O perfil é o da RFC 9700:** código de autorização sempre com PKCE `S256`, `client_credentials` e *refresh token*. Não há *implicit*, nem senha enviada pelo cliente.
- **O endereço de retorno é comparado inteiro.** A exceção é a porta de `127.0.0.1` e `[::1]`, só para clientes sem segredo (RFC 8252). `localhost` e curingas são recusados no registro (`is_redirect_uri/1`).
- **Um parâmetro repetido é recusado**, e um escopo que o cliente não pode pedir é um erro, em vez de ser ignorado.

## Um banco SQLite com um dono (`kylix_db_owner`)

Uma transação é da conexão inteira: ninguém pode ler ou gravar no meio dela. `kylix_db_owner` é o processo que tem a conexão e executa um trabalho por vez. As contas do provider `local` e o KAuth usam o mesmo.

```erlang
{ok, Db} = kylix_db_owner:start_link({file, "data/app.db"}, Conn -> kylix_db_migration:apply(Conn, "db/migration")),
{ok, Pedidos} = kylix_db_owner:read(Db, Conn -> pedidos(Conn)),
{ok, _} = kylix_db_owner:change(Db, Conn -> gravado(Conn, Pedido)).
```

- O arquivo nasce com modo `0600`, antes de o SQLite o abrir. Um que todos possam ler é recusado (`insecure_file`).
- Em `change/2`, `{error, Motivo}` desfaz tudo e é a resposta. Não chame `read/2` nem `change/2` de dentro de um trabalho: use a conexão que ele recebeu.
- Uma falha do banco responde `{error, unavailable}`, e o próximo trabalho abre o arquivo de novo.

## Administrar as contas do servidor de identidade

O OAuth 2.0 autentica, mas não cria nem desabilita contas: cada servidor tem uma API própria para isso. `kylix_auth:manager/1` escolhe quem fala com ela, pela seção `identity-management`. O endereço vem do mesmo `issuer` que autentica, então nunca é o de outro servidor.

```yaml
security:
  authentication:
    provider: oauth2
    issuer: https://sso.example.com/realms/loja
    audience: loja-api
  identity-management:
    provider: keycloak
    client-id: loja-admin
    client-secret: "${IDENTITY_CLIENT_SECRET}"
```

```erlang
{ok, Authenticator} = kylix_auth:start(maps:remove("identity-management", Security)),
{ok, #{module := Manager, state := Realm}} = kylix_auth:manager(Security),
{ok, #{items := [Ana]}} = Manager:list_users(Realm, #{name => "ana"}),
ok = Manager:disable_user(Realm, Caller, Ana.id).
```

O servidor de identidade só conhece o cliente, e não quem pediu. Antes de chamar, o programa confere se a pessoa pode, e registra. Com `kylix_local_auth`, as funções são as mesmas sobre as contas do próprio programa, e recebem o nome da conta no lugar do `id`.

### Com o KAuth (`kauth_admin`)

Registre no KAuth um cliente só para isto, com os escopos de que o programa precisa:

```yaml
id: loja-identity
type: confidential
grant-types: [client_credentials]
audiences: [kauth-admin]
scopes: [users.read, users.write, groups.read, groups.write]
```

| Opção | Padrão | O que é |
|---|---|---|
| `client-id`, `client-secret` | obrigatórias | O cliente acima. |
| `timeout` | `5000` | Milissegundos de cada pedido. |

- `create_user/3` recebe `username` e, se quiser, `first_name` e `last_name`. O KAuth não guarda e-mail, e `email` é `invalid_argument`. O registro volta com `invitation`, o endereço onde a pessoa escolhe a senha. Ele vale uma vez e não aparece de novo.
- `set_membership/4` troca todos os grupos da pessoa. Se um grupo tem direitos no seu programa, isto os dá: peça mais de quem pode fazê-lo.
- A conta de quem administra o KAuth não muda por aqui: a resposta é `forbidden`.
- Se o KAuth não responde, a resposta é `unavailable`, e não se sabe se a mudança foi feita. Repetir não faz dois: `create_user/3` diz `already_exists`, e as outras dão o mesmo resultado.

### Com o Keycloak (`keycloak`)

| Opção | Padrão | O que é |
|---|---|---|
| `client-id`, `client-secret` | obrigatórias | Um cliente do realm com conta de serviço, só para isto. |
| `group-names` | `path` | O que os tokens têm nos grupos: `path`, como `/empresa/loja`, ou `name`, só `loja`. Segue o *Full group path* do mapper de grupos. |
| `timeout` | `5000` | Milissegundos de cada pedido. |

Dê à conta de serviço só os papéis de `realm-management` que o programa precisa: `view-users` e `query-groups` para ler, e `manage-users` para criar e desabilitar. `capabilities/1` responde pelo que ela tem de verdade.

- `create_user/3` recebe `username` e, se quiser, `email`, `first_name` e `last_name`. Nenhuma senha passa pelo programa: a conta nasce sem ela, e a pessoa a escolhe pelos meios do Keycloak.
- `disable_user/3` encerra também as sessões no Keycloak. Um JWT já emitido vale até expirar para quem só confere a assinatura.

## As pessoas de um diretório (`kylix_ldap`)

`kylix_ldap` procura uma pessoa em um LDAP ou Active Directory, confere a senha no próprio diretório e lê os grupos. Ele só lê. É para quem guarda as identidades, como o KAuth: uma aplicação comum usa o provider `oauth2`.

```erlang
{ok, Directory} = kylix_ldap:open(#{
    url => "ldaps://ldap.example.com",
    base_dn => "dc=example,dc=com",
    bind_dn => "cn=reader,dc=example,dc=com",
    bind_password => Secret
}),
{ok, #{id := Id, username := Name, groups := Groups}} = kylix_ldap:authenticate(Directory, "ana", Password),
{ok, Now} = kylix_ldap:find(Directory, Id).
```

| Opção | Padrão | O que é |
|---|---|---|
| `url` | obrigatória | `ldaps://host[:porta]`, ou `ldap://` com `start_tls`. Sem TLS, só `127.0.0.1` ou `localhost` |
| `start_tls` | `false` | TLS sobre a porta comum. Se o diretório recusa, a senha não é enviada |
| `cacertfile` | as autoridades do sistema | Quem assina o certificado. O certificado e o nome são sempre conferidos |
| `base_dn`, `group_base_dn` | obrigatória, a mesma | Onde estão as pessoas e os grupos |
| `bind_dn`, `bind_password` | obrigatórias | Uma conta que só lê |
| `login_attribute`, `id_attribute`, `name_attribute` | `uid`, `entryUUID`, `cn` | No Active Directory: `sAMAccountName`, `objectGUID` e `displayName` |
| `member_attribute`, `object_class` | `member`, `person` | O que diz quem está em um grupo, e o que é uma pessoa |
| `timeout` | `5000` | Milissegundos de cada passo |

- **O que a pessoa digita é um valor do protocolo**, e não parte de um texto de filtro ou de DN. `*` e `)(uid=*` são nomes que não existem.
- **Uma senha vazia é recusada aqui.** Muitos diretórios respondem "sim" a ela.
- **`id` não muda** quando a pessoa troca de nome. Guarde-o, e não o DN. Um que não é texto, como `objectGUID`, vem como `hex:...`.
- **Grupos dentro de grupos** contam, até 8 níveis e 500 grupos. Mais do que isso é erro, e não uma lista pela metade. Os DN vêm na forma de `canonical_dn/1`, própria para comparar.
- **`unavailable` não é "senha errada".** O diretório não respondeu, ou respondeu algo que não serve: dois com o mesmo nome, um desvio para outro servidor. Nunca deixe a pessoa entrar por outro caminho.
- Limite as tentativas com `kylix_local_auth:limited/4`. No máximo 16 pedidos correm ao mesmo tempo.

`make test-ldap` testa com um OpenLDAP. Com o Active Directory ainda não houve teste: o que há dele foi simulado.

## Login pelo navegador (`#202`)

Uma pessoa entra pelo navegador, e as requisições seguintes têm uma sessão. A aplicação não escreve rotas de login: com `browser-login`, o Flash responde em `/auth/...` e entrega o principal às rotas, como faria com um token. As duas formas valem juntas: uma API continua recebendo `Authorization: Bearer`, sem ser redirecionada.

Com um servidor de identidade (OpenID Connect, código de autorização com PKCE):

```yaml
security:
  authentication:
    provider: oauth2
    issuer: "${AUTH_ISSUER}"
    audience: loja-api
    browser-login: oidc
    client-id: loja
    client-secret: "${AUTH_CLIENT_SECRET}"
    redirect-uri: https://loja.example.com/auth/callback
  session:
    idle-timeout: 30m
    absolute-timeout: 8h
```

Com as contas do próprio programa, a senha é pedida em uma página da aplicação, que tem uma rota pública:

```yaml
security:
  authentication:
    provider: local
    browser-login: form
  storage:
    driver: sqlite
    path: "${IDENTITY_DB_PATH}"
  session:
    login-page: /login
```

```html
<form method="post" action="/auth/login">
  <input name="username" autocomplete="username">
  <input name="password" type="password" autocomplete="current-password">
  <input name="next" type="hidden" value="{{ next }}">
  <button>Entrar</button>
</form>
```

| Endereço | O que faz |
|---|---|
| `GET /auth/login?next=/notas` | Vai para o servidor de identidade, ou para a `login-page`, e depois volta para `next`. |
| `POST /auth/login` | Só com `form`: `username`, `password` e `next`, de um formulário ou em JSON. Um erro volta para a `login-page` com `?error=invalid_credentials` ou `unavailable`; em JSON, é 401 ou 503. |
| `GET /auth/callback` | A volta do servidor de identidade. |
| `GET /auth/session` | `{"user": {"id", "issuer", "kind", "name", "groups", "roles", "permissions"}}`, ou 401. |
| `POST /auth/logout` | Encerra a sessão, ou responde 503 e deixa o cookie se não conseguiu encerrá-la. Um formulário segue para a saída do servidor de identidade; com `Accept: application/json`, a resposta é `{"redirect": endereço ou null}`. |

Uma rota da aplicação em um desses endereços é erro no início (`reserved_route`). Quem abre uma página protegida sem ter entrado vai para o login; um `fetch` ou outro programa recebe 401.

| Opção | Padrão | O que é |
|---|---|---|
| `browser-login` | | `oidc` no `oauth2`; `form` no `local`. |
| `redirect-uri` | obrigatória em `oidc` | O endereço registrado no servidor, terminado em `/auth/callback`. HTTPS, ou HTTP só nesta máquina. |
| `post-logout-redirect-uri` | | Para onde o servidor devolve quem saiu. |
| `scope` | `openid profile` | Precisa ter `openid`. |
| `session.cookie-name` | `kylix_session` | Para dois programas no mesmo endereço. |
| `session.login-page` | `/login` | Só com `form`. |
| `session.origin` | | Só com `form`: `https://loja.example.com`, se um proxy recebe o HTTPS ou muda o `Host`. Com `oidc`, vem de `redirect-uri`. |

**Garantias**

- O navegador recebe um texto aleatório de 256 bits em um cookie `HttpOnly` e `SameSite=Lax`. Com HTTPS, ele é `Secure` e tem o prefixo `__Host-`. Os tokens do servidor ficam no programa, e nunca vão para o navegador, um log ou uma página. A única exceção é o ID token no endereço de saída, que o OpenID Connect pede.
- `state`, `nonce` e o segredo do PKCE são novos a cada login, valem 10 minutos e uma vez, e ficam presos ao navegador que começou. Do ID token são conferidos assinatura, `iss`, `aud`, `azp`, `exp`, `iat`, `nonce` e `at_hash`; do retorno, o `iss` da RFC 9207.
- O access token é conferido com as mesmas regras de um que chega no cabeçalho, inclusive a audiência. Assim, uma pessoa tem os mesmos direitos pelos dois caminhos.
- Cada login cria uma sessão nova e encerra a anterior daquele navegador.
- Uma requisição com o cookie que não seja `GET`, `HEAD` ou `OPTIONS`, ou que abra um WebSocket, precisa vir de uma página do mesmo endereço (`Sec-Fetch-Site`, ou `Origin` nos navegadores antigos). Senão recebe 403, sem executar o handler. Por isso, não mude nada em um `GET`.
- `next` só aceita um caminho deste mesmo endereço.
- O access token é renovado perto do fim, uma vez só, mesmo com muitas requisições ao mesmo tempo. Se o servidor recusa, a sessão acaba. Se ele não responde, a sessão vale enquanto o token valer; depois, a resposta é 503 até ele voltar.
- Quem sai deixa de receber o que estava aberto. Um WebSocket confere a sessão a cada 25 segundos e fecha com o código 1008. Um stream a confere antes de mandar uma parte, se já passaram 25 segundos da última vez.
- Uma resposta a quem entrou pelo cookie leva `Cache-Control: no-store`, a não ser que a aplicação diga outra coisa.

**Limites**

- Sem `session.provider`, as sessões do `oidc` ficam na memória: acabam com o programa, e com várias réplicas cada navegador precisa ir sempre à mesma. Com `redis` ou `distributed`, qualquer réplica atende.
- Sair encerra a sessão deste programa e, se o servidor oferecer, o refresh token e a sessão de lá. Sair em outra aplicação não encerra a daqui: não há back-channel logout. Com `token-validation: introspection`, isso é visto na requisição seguinte.
- Não há token exchange (RFC 8693): para chamar outra API em nome da pessoa, o token dela precisa já ter a audiência dessa API (veja abaixo). O ID token não serve para isso.
- O EMSBus não oferece OpenID Connect, então não atende `browser-login`.

### Chamar outra API em nome da pessoa

Um painel que mostra os dados de outra API deve chamá-la com a credencial de quem está na página, e não com uma do próprio painel: assim quem decide é a outra API, para cada pessoa.

```erlang
orders(Req) ->
    Delegated = kylix_flash:delegated(Req),
    case Delegated("orders-api") of
        {ok, Token} -> ask_orders(Token);
        {error, Why} -> refused(Why)
    end.
```

O resultado é o access token da sessão, renovado se for preciso, e só se o servidor de identidade o fez também para essa audiência. `other_audience` diz que não fez: no Keycloak, falta um *audience mapper* no cliente. `no_session` é de quem não entrou pelo navegador com um servidor de identidade, e `unavailable`, de um servidor que não responde. O que `delegated/1` devolve é uma função, que pode ir para outro processo e não mostra o token se for impressa. O token não vai para a página, o JavaScript nem o log.

### Rotas de uma biblioteca

Em uma aplicação protegida toda rota tem uma política, e uma sem ela impede o início (`missing_policy`). As rotas que vêm de uma biblioteca, como as do `kylix_rpc`, recebem a da opção `security.default`, que é o nome de uma `-policy` ou `deny`:

```erlang
kylix_rpc:run(Interface, #{authenticator => Authenticator, modules => [shop_web], security => #{default => signed_in}}).
```

## Sessões (`#255`)

Quem entra pelo navegador tem uma sessão, e a aplicação pode guardar dados nela. Um módulo da aplicação diz quais:

```erlang
-type user_session :: #{theme => string, cart => [string]}.
-session(user_session).
```

Todas as chaves são opcionais (`=>`), porque uma sessão começa vazia. Em uma função que atende uma requisição autenticada, qualquer módulo da aplicação lê e muda a sessão:

```erlang
-spec theme() -> string().
theme() -> session.data?.theme ?? "light".

-spec choose(string()) -> ok | {error, kylix_session:session_error()}.
choose(Theme) -> kylix_session:update(#{theme => Theme}).
```

| Nome | O que é |
|---|---|
| `session.id` | Um nome para o log. Não é o token e não abre nada. |
| `session.subject` | Quem entrou: `issuer` e `id`, como em `principal.subject`. |
| `session.created_at`, `session.expires_at`, `session.last_accessed` | Em milissegundos desde 1970. |
| `session.data` | O que a aplicação guarda, com o tipo da `-session`. |

`session` é um record, `#session{}`, que o Kylix dá aos módulos que o usam. Um campo que não existe e um valor de outro tipo são erros de compilação.

- `kylix_session:update/1` troca as chaves que recebe e mantém as outras. Duas requisições ao mesmo tempo, cada uma com a sua chave, não perdem nada. Os dados têm até 64 KB.
- `kylix_session:revoke/0` encerra a sessão. A requisição atual termina, e a próxima com esse cookie é de ninguém.
- Os erros são `not_found` (a sessão acabou no meio), `unavailable` (nada mudou), `timeout` (não se sabe), `full`, `too_large` e `invalid_data`.
- Fora de uma requisição com sessão, em um processo que o handler cria ou com um token no cabeçalho, ler `session` é o erro `{no_context, session}`.
- Um WebSocket ou um stream vê os dados de quando começou, e o que ele mesmo mudar.
- Se uma versão nova do programa muda o tipo, os dados que não servem mais começam vazios, e a sessão continua.

### Onde as sessões ficam

```yaml
security:
  session:
    provider: redis
    url: "${REDIS_URL}"
    password: "${REDIS_PASSWORD}"
    idle-timeout: 30m
    absolute-timeout: 8h
```

| Opção | Padrão | O que é |
|---|---|---|
| `session.idle-timeout`, `session.absolute-timeout` | `30m`, `8h` | O tempo desde o último uso e desde o login. |
| `session.provider` | | `memory`, `sqlite`, `redis`, `distributed` ou o nome de um módulo, como em [KV.md](KV.md). Sem ele, as sessões do `oauth2` ficam em memória, e as do `local`, com as contas. |
| `session.url`, `session.username`, `session.password`, `session.timeout`, `session.max-entries` | | As do provider. |
| `session.namespace` | o emissor, e o `client-id` no `oauth2` | Separa as aplicações que usam o mesmo servidor. Todas as réplicas têm o mesmo. |

Com `redis` ou `distributed`, qualquer réplica atende qualquer navegador, e sair em uma encerra em todas. O `distributed` não precisa de nenhum servidor: as sessões ficam na memória das réplicas, e acabam quando todas param ([CLUSTER.md](CLUSTER.md)).

**Garantias**

- O token tem 256 bits aleatórios e só está no cookie. O provider recebe o SHA-256 dele e um texto cifrado (AES-256-GCM) com uma chave que vem do token. Quem copia o banco não entra, e não lê os tokens do servidor de identidade nem os dados.
- Uma sessão que acabou e uma que nunca existiu têm a mesma resposta. O prazo não depende de limpeza.
- Uma pessoa tem no máximo 20 sessões. A mais antiga sai.
- O access token é renovado por uma réplica só, e as outras usam a resposta dela.
- Se o provider não responde, uma rota protegida responde 503. Sair também: a pessoa não é avisada de que saiu se a sessão pode estar lá.
- O último uso é gravado no máximo uma vez por minuto, ou por décimo do `idle-timeout`, para uma leitura não virar uma gravação.

As sessões não são uma store de `-kv`: a aplicação não as lista nem as lê pela chave.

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
make test-ldap          # OpenLDAP de verdade, em um contêiner só do teste
make test-spec
make test-flash
```
