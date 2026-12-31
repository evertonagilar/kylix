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
**Estado:** suíte consolidada na issue #212 com 38 casos executáveis/verificáveis (16 `run`, 1 `lower`, 18 `error`, 2 `mid_error`, 1 `legacy`) e integrada ao alvo `make test`. No toolchain Kylix (`main` pós #207/#208/#209/#210/#211/#215), todas as suítes (`test-spec`, `test-ks`, `test-types`, `test-refine`, `test-properties`, `test-grammar`, `test-proto`, `test-query-provider`, `test-stream`, `test-semantic`, `test-flash`, `bootstrap`, `test-compat`) passam; no Erlang/OTP 29 oficial (`OTHER`), `test-spec` executa 36 casos completos e registra explicitamente `NOT RUN` para os 2 casos `mid_error` que dependem de `kylix_mid`. Projetos reais validados na tradução `.ks` e testes: Kaptain, KLink, KNote e KProxy (`b958b17`). Fixtures não acessam dados externos.
