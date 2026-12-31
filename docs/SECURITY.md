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

## Invariantes de segurança

- **Identidade composta:** `subject` exige `issuer` + `id` (nunca email mutável); `same_subject/2` exige igualdade de ambos.
- **Enums fechados (`#180`):** `principal_kind` aceita somente `user | service | agent | service_account`. Parsing de entrada externa usa catálogo fechado (`parse_principal_kind/1`), nunca conversão arbitrária de string para átomo.
- **Anti-forjamento:** `principal` só é considerado verificado quando emitido por `principal_from_claims/2` no middleware/authenticator confiável. `strip_forged_principal/1` remove campos forjados pelo cliente.
- **Fail-closed:** ausência de credencial, erro de provider, timeout, exceção ou retorno fora do contrato nunca viram `allow`. Listas de `roles` e `permissions` em políticas exigem **todos** os itens por padrão.
- **Redação:** `redact/1` remove recursivamente `authorization`, `token`, `password`, `client_secret`, `cookie`, `api_key`, `private_key` e similares antes de logs ou auditoria.

## Validação

```sh
make test-security
```

> Nota: este módulo entrega os contratos centrais (`#199`). A DSL `-auth`/`-policy`/`-route` (`#200`), os providers `oauth2` (`#201`) e local (`#203`) e a auditoria no Semantic Engine (`#204`) são entregues nas issues seguintes do épico `#198`.
