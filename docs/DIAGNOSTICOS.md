# Diagnósticos Estruturados (`kylix_diag`)

O módulo [kylix_diag.ks](../lib/kylix_diag.ks) define o formato único de diagnóstico estruturado do Kylix Semantic Engine ([kylix#190](https://github.com/evertonagilar/kylix/issues/190)), compartilhado por compilador, CLI e servidor MCP.

## Estrutura do diagnóstico (`diagnostic()`)

```json
{
  "schema_version": 1,
  "code": "KYLIX-TYPE-ARG",
  "severity": "error",
  "phase": "type",
  "message": "argument 2 of b:add/2 expects integer(), but it is binary()",
  "file": "a.ks",
  "range": { "start": { "line": 6, "column": 1 }, "end": { "line": 6, "column": 25 } },
  "symbol": "a:f/0",
  "expected": "integer()",
  "actual": "binary()",
  "certainty": "proven",
  "related": [ { "symbol": "b:add/2", "kind": "contract", "file": "b.ks", "line": 4, "column": 1 } ],
  "fixes": [
    {
      "kind": "manual",
      "message": "Validate or convert the value before the call",
      "file": "",
      "range": null,
      "replacement": null,
      "content_hash": null
    }
  ],
  "snapshot_id": "7431d232…"
}
```

- `range` começa em 1 e conta caracteres, não bytes. Nos erros do tradutor o lugar é exato. Nos erros de tipo só a linha é conhecida, e o `range` cobre a linha inteira.
- `expected` e `actual` vêm do verificador de tipos. Sem evidência, são `null`.
- `related` aponta o contrato (`-spec`) da função de que o erro trata, quando ela está no projeto.

## De onde vem o código

Quem encontra o erro dá o código; nada é deduzido da mensagem pronta:

| Origem | Como |
|---|---|
| Tradutor (`kylix_ks`) | O código é do formato do erro, escrito em `fail/3`. Um nome do programa não o altera. `kylix_ks:translate/3` devolve `#{code, line, column, message}` |
| Tipos (`kylix_mid`) | `describe_error/1` descreve o erro: código, função e os dois tipos |
| `epp`, `erl_parse`, `erl_lint` | Pelo módulo que o emitiu |

O compilador para no primeiro erro de tradução de um módulo. Os outros módulos continuam a ser conferidos, e a análise fica `partial`.

## Catálogo de códigos (`kylix_diag:catalog/0`)

| Código | Fase | Severidade | Significado |
|---|---|---|---|
| `KYLIX-SPEC-MISSING` | `type` | `error` | Função pública ou privada sem `-spec` obrigatória (`#165`) |
| `KYLIX-TYPE-FORBIDDEN` | `type` | `error` | Uso direto de `any()` ou `term()` em contrato `.ks` (`#165`) |
| `KYLIX-TYPE-UNKNOWN` | `type` | `error` | Tipo que não foi declarado, ou com o número errado de argumentos |
| `KYLIX-TYPE-ARG` | `type` | `error` | Argumento incompatível com o contrato da função chamada |
| `KYLIX-TYPE-STRING-BOUNDARY` | `type` | `error` | `string()` UTF-8 passada onde a API OTP exige `charlist()` |
| `KYLIX-TYPE-RETURN` | `type` | `error` | Valor retornado incompatível com a `-spec` declarada |
| `KYLIX-TYPE-FIELD` | `type` | `error` | Valor incompatível com o tipo de um campo de registro |
| `KYLIX-TYPE-OPERATOR` | `type` | `error` | Operando sem o tipo que o operador ou a construção espera |
| `KYLIX-TYPE-PATTERN` | `type` | `error` | Padrão que nunca casa com o valor |
| `KYLIX-TYPE-REFINED` | `refinement` | `error` | Valor ou predicado em desacordo com um tipo refinado (`where`) |
| `KYLIX-TYPE-MISSING-CLAUSE` | `type` | `warning` | Falta cláusula para um valor que o tipo permite |
| `KYLIX-REF-UNDEFINED` | `resolve` | `error` | Chamada de uma função que não existe |
| `KYLIX-ENUM-INVALID` | `parse` | `error` | `-enum` malformado |
| `KYLIX-KV-INVALID` | `resolve` | `error` | `-kv` malformado, ou uma store onde ela não pode estar (`#253`) |
| `KYLIX-SESSION-INVALID` | `resolve` | `error` | `-session` malformada, ou um campo que a sessão não tem (`#255`) |
| `KYLIX-CONTEXT-INVALID` | `resolve` | `error` | `-configfile` malformado, ou um contexto onde ele não pode estar (`#251`, `#252`) |
| `KYLIX-PROPERTY-INVALID` | `parse` | `error` | Propriedade de tipo ou registro malformada (`#185`) |
| `KYLIX-ROUTE-INLINE` | `parse` | `error` | Sintaxe inline de rota removida; usar `-route` no topo (`#187`) |
| `KYLIX-ROUTE-INVALID` | `resolve` | `error` | `-route` malformado, duplicado ou handler inexistente |
| `KYLIX-SEC-MISSING-POLICY` | `resolve` | `error` | Rota sem política em módulo protegido (`#200`) |
| `KYLIX-SEC-UNKNOWN-POLICY` | `resolve` | `error` | Rota com política que o módulo não declara (`#200`) |
| `KYLIX-SEC-INVALID-PRINCIPAL` | `resolve` | `error` | Tipo de principal desconhecido em `-policy` (`#200`) |
| `KYLIX-SEC-INVALID-ATTR` | `parse` | `error` | `-auth` ou `-policy` malformado (`#200`) |
| `KYLIX-SQL-REMOVED-API` | `resolve` | `error` | API de SQL textual removida; usar `-sql`, Kylix Query, `kylix_db_migration` ou a API administrativa (`#239`) |
| `KYLIX-SQL-INVALID` | `parse` | `error` | Declaração `-sql` inválida |
| `KYLIX-SYNTAX` | `parse` | `error` | Construção do Kylix escrita de um modo que não tem significado |
| `KYLIX-PARSE-ERROR` | `parse` | `error` | Erro de sintaxe no scan ou parse |
| `KYLIX-FILE` | `build` | `error` | Fonte ou módulo que não pode ser lido |
| `KYLIX-INCLUDE` | `build` | `warning` | Arquivo de include ausente: os tipos do módulo não foram conferidos |
| `KYLIX-LINT` | `lint` | `error` | Erro das regras do Erlang: variável, função ou registro não definido, entre outros |
| `KYLIX-LINT-WARNING` | `lint` | `warning` | Aviso do compilador Erlang |
| `KYLIX-PERF-LOOP` | `lint` | `warning` | Construção que percorre um valor inteiro a cada volta de um laço |
| `KYLIX-E0401` | `build` | `error` | URL de banco dinâmica ou driver nativo ausente (`#166`) |
| `KYLIX-REF-UNKNOWN` | `resolve` | `warning` | Referência dinâmica ou não resolvida estaticamente |
| `KYLIX-EFFECT-MISMATCH` | `effect` | `error` | Efeito declarado não cobre efeitos observados/transitivos (`#194`) |
| `KYLIX-CONTRACT-FALSE` | `contract` | `error` | Pré ou pós-condição comprovadamente falsa (`#195`) |
| `KYLIX-MAILBOX-MISMATCH` | `mailbox` | `error` | Mensagem incompatível com o contrato de mailbox (`#196`) |
| `KYLIX-DIAG-GENERAL` | `lint` | `warning` | Diagnóstico geral do compilador ou motor semântico |

## Redaction de segredos

`kylix_diag:redact_text/1` é aplicado automaticamente a `message`, `expected`, `actual` e `fixes`:
- URLs com credenciais (`scheme://user:pass@host`) → `scheme://user:<redacted>@host`;
- pares `password=`, `passwd=`, `secret=`, `token=`, `api_key=` (ou `:`) → `<redacted>`.

## Uso

```erlang
{error, E} = kylix_ks:translate(Text, "src/foo.ks", #{}),
Diag  = kylix_diag:from_error(E, "src/foo.ks", #{certainty => proven}),
Human = kylix_diag:render_human(Diag),
Json  = kylix_diag:to_json(Diag),
Only  = kylix_diag:filter([Diag], #{severity => error, phase => type}).
```

O projeto inteiro, com os tipos e as chamadas entre módulos:

```erlang
{ok, Snap} = kylix_semantic:project(".", #{check => true}),
Snap.diagnostics.
```

## Correções

`kylix_diag:make_fix/4` guarda o SHA-256 do texto que a correção viu. `kylix_diag:apply_fix/2` devolve o texto alterado e não grava nada:

| Resposta | Quando |
|---|---|
| `{ok, Text}` | O texto é o mesmo e o `range` existe |
| `{error, stale}` | O texto mudou depois da sugestão |
| `{error, bad_range}` | O `range` não existe no texto |
| `{error, manual}` | A correção é só um conselho |

Hoje o compilador só emite conselhos (`manual`).
