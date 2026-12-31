# Conformidade
Cada fixture tem regra rastreada em cases.term. Modos:
- run: traduz .ks pelo compilador real, compila Erlang gerado, executa run/0 somente na fixture sintética e compara resultado.
- lower: valida tradução .ks (não implica aceitação BEAM/runtime; PEG, proto e properties têm suites próprias).
- error: exige erro do tradutor, linha e fragmento de diagnóstico esperados; não passa por outro motivo.
- legacy: compila .erl diretamente, compara valor sem tradução .ks.

Executar em checkout isolado:
```sh
make test-spec
make test-ks test-types test-refine test-properties test-grammar test-proto test-query-provider test-stream test-semantic test-flash
make bootstrap test-compat
```
Para OTP oficial, configurar OTHER=/caminho/otp/bin/erl conforme Makefile. Runner valida EBNF estrutural, referências, duplicidades e inalcançáveis a partir das duas raízes; compara precedência do compilador. Não usa EBNF como parser independente de programas.
**Estado:** validação estrutural independente do arquivo EBNF efetuada; execução das suites ainda não efetuada (toolchain não instalado no ambiente de edição). Os casos não constituem cobertura integral; executar e confirmar fase/diagnósticos antes da homologação. Expandir valor inválido de enum no middle-end, propriedades cross-module, macros/OTP, todos os contextos de operadores, testes diferenciais e projetos reais pinados (Kaptain, KLink, KProxy, KNote). Fixtures não acessam dados externos.
