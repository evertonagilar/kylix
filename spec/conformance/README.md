# Conformidade
Cada fixture tem regra rastreada em cases.term. Modos:
- run: traduz .ks pelo compilador real, compila Erlang gerado, executa run/0 somente na fixture sintética e compara resultado.
- lower: valida tradução .ks (não implica aceitação BEAM/runtime; PEG, proto e properties têm suites próprias).
- error: exige erro do tradutor, linha e fragmento de diagnóstico esperados; não passa por outro motivo.
- mid_error: traduz .ks e exige rejeição do middle-end (`kylix_mid`) na linha esperada (no `OTHER` sem `kylix_mid`, valida apenas o lowering).
- legacy: compila .erl diretamente, compara valor sem tradução .ks.

Executar em checkout isolado:
```sh
make test-spec
make test-ks test-types test-refine test-properties test-grammar test-proto test-query-provider test-stream test-semantic test-flash
make bootstrap test-compat
```
Para OTP oficial, configurar OTHER=/caminho/otp/bin/erl conforme Makefile. Runner valida EBNF estrutural, referências, duplicidades e inalcançáveis a partir das duas raízes; compara precedência do compilador. Não usa EBNF como parser independente de programas.
**Estado:** revisão técnica executada no toolchain Kylix e Erlang/OTP 29 (`OTHER`) sobre `bcd8d596779d17ac0060a9e97d9d353bfca92d98`. `make test-spec` passa integralmente em Kylix e OTP 29; `make bootstrap` e `make test-compat` (20/20) passam. Suítes pré-existentes na base `main` apresentam falhas independentes da spec (regime estrito `#165` em fixtures antigas de `test-types`, `test-properties`, `test-refine`, `test-proto`, `test-stream`, `test-query-provider`; regressão de gramática/flash; submódulos em `test-semantic`). Projetos reais validados na tradução `.ks`: Kaptain (`c3ad07b`), KLink (`de0bbc3`), KNote (`c254116`) passam; KProxy (`f763e74`) usa `term()` anterior ao `#165`. Expandir cobertura de valor inválido de enum no middle-end, propriedades cross-module, macros/OTP e testes diferenciais antes da homologação final. Fixtures não acessam dados externos.
