# Diagnósticos Estruturados (`kylix_diag`)

O módulo [kylix_diag.ks](../lib/kylix_diag.ks) define o formato único de diagnóstico estruturado do Kylix Semantic Engine ([kylix#190](https://github.com/evertonagilar/kylix/issues/190)), compartilhado por compilador, CLI e servidor MCP.

## Estrutura do diagnóstico (`diagnostic()`)

```json
{
  "schema_version": 1,
  "code": "KYLIX-SPEC-MISSING",
  "severity": "error",
  "phase": "type",
  "message": "function foo/1 must have a -spec",
  "file": "src/foo.ks",
  "range": {
    "start": { "line": 12, "column": 4 },
    "end": { "line": 12, "column": 4 }
  },
  "symbol": null,
  "expected": null,
  "actual": null,
  "certainty": "proven",
  "related": [],
  "fixes": [
    {
      "kind": "manual",
      "message": "Add a concrete -spec annotation (avoid direct any()/term())",
      "file": "",
      "replacement": null,
      "content_hash": null
    }
  ],
  "snapshot_id": null
}
```

## Catálogo de códigos (`kylix_diag:catalog/0`)

| Código | Fase | Severidade | Significado |
|---|---|---|---|
| `KYLIX-SPEC-MISSING` | `type` | `error` | Função pública ou privada sem `-spec` obrigatória (`#165`) |
| `KYLIX-TYPE-FORBIDDEN` | `type` | `error` | Uso direto de `any()` ou `term()` em contrato `.ks` (`#165`) |
| `KYLIX-TYPE-ARG` | `type` | `error` | Argumento incompatível com o contrato da função chamada |
| `KYLIX-TYPE-STRING-BOUNDARY` | `type` | `error` | `string()` UTF-8 passada onde a API OTP exige `charlist()` |
| `KYLIX-TYPE-RETURN` | `type` | `error` | Valor retornado incompatível com a `-spec` declarada |
| `KYLIX-ROUTE-INLINE` | `parse` | `error` | Sintaxe inline de rota removida; usar `-route` no topo (`#187`) |
| `KYLIX-ROUTE-INVALID` | `resolve` | `error` | `-route` malformado, duplicado ou handler inexistente |
| `KYLIX-PARSE-ERROR` | `parse` | `error` | Erro de sintaxe no scan ou parse |
| `KYLIX-E0401` | `build` | `error` | URL de banco dinâmica ou driver nativo ausente (`#166`) |
| `KYLIX-SQL-REMOVED-API` | `resolve` | `error` | API de SQL textual removida; usar `-sql`, Kylix Query, `kylix_db_migration` ou a API administrativa (`#239`) |
| `KYLIX-REF-UNKNOWN` | `resolve` | `warning` | Referência dinâmica ou não resolvida estaticamente |
| `KYLIX-EFFECT-MISMATCH` | `effect` | `error` | Efeito declarado não cobre efeitos observados/transitivos (`#194`) |
| `KYLIX-CONTRACT-FALSE` | `contract` | `error` | Pré ou pós-condição comprovadamente falsa (`#195`) |
| `KYLIX-MAILBOX-MISMATCH` | `mailbox` | `error` | Mensagem incompatível com o contrato de mailbox (`#196`) |
| `KYLIX-DIAG-GENERAL` | `lint` | `warning`/`error` | Diagnóstico geral do compilador ou motor semântico |

## Redaction de segredos

`kylix_diag:redact_text/1` é aplicado automaticamente a `message`, `expected`, `actual` e `fixes`:
- URLs com credenciais (`scheme://user:pass@host`) → `scheme://user:<redacted>@host`;
- pares `password=`, `passwd=`, `secret=`, `token=`, `api_key=` (ou `:`) → `<redacted>`.

## Uso

```erlang
Diag  = kylix_diag:from_ks_error({12, 4, "function foo/1 must have a -spec"}, "src/foo.ks"),
Human = kylix_diag:render_human(Diag),
Json  = kylix_diag:to_json(Diag),
Only  = kylix_diag:filter([Diag], #{severity => error, phase => type}).
```

Sugestões de correção criadas via `kylix_diag:make_fix/4` incluem `content_hash` (SHA-256 do conteúdo original) e nunca são aplicadas automaticamente.
