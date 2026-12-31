# Conformidade
Cada fixture tem regra rastreada em cases.term. Modos:
- run: traduz .ks pelo compilador real, compila Erlang gerado, executa run/0 somente na fixture sintética e compara resultado.
- lower: valida tradução .ks (não implica aceitação BEAM/runtime; PEG, proto e properties têm suites próprias).
- error: exige erro do tradutor, linha e fragmento de diagnóstico esperados; não passa por outro motivo.
- mid_error: traduz .ks e exige rejeição do middle-end (`kylix_mid`) na linha esperada (no `OTHER` sem `kylix_mid`, valida lowering e reporta explicitamente `NOT RUN` para a etapa semântica).
- legacy: compila .erl diretamente, compara valor sem tradução .ks.

Executar em checkout isolado:
```sh
make test-spec
make test-ks test-types test-refine test-properties test-grammar test-proto test-query-provider test-stream test-semantic test-flash
make bootstrap test-compat
```
Para OTP oficial, configurar OTHER=/caminho/otp/bin/erl conforme Makefile. Runner valida EBNF estrutural, referências, duplicidades e inalcançáveis a partir das duas raízes; compara precedência do compilador e reporta a contagem separada por modalidade (`run`, `lower`, `error`, `mid_error`, `mid_not_run`, `legacy`). Não usa EBNF como parser independente de programas.
**Estado:** suíte sincronizada na issue #228 com 147 produções EBNF e 42 casos executáveis/verificáveis (16 `run`, 2 `lower`, 21 `error`, 2 `mid_error`, 1 `legacy`), incluindo a verificação bidirecional do catálogo de 43 operadores (`spec/operators.md` ↔ `kylix_ks:infix_operators/0`) e os 4 casos da DSL de Segurança (`#200`). No toolchain Kylix (`main` pós `#229`/`#230`), `test-spec` executa os 42/42 casos completos (`mid_not_run=0`); no Erlang/OTP 29 oficial (`OTHER`), executa 40 casos completos e registra explicitamente `NOT RUN (no kylix_mid)` para os 2 casos `mid_error` dependentes de `kylix_mid`. As contagens reais por modalidade são sempre reportadas dinamicamente pelo runner. Fixtures não acessam dados externos.
