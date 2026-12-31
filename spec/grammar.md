# Gramáticas PEG
SYN-PEG-001: #170 -grammar(nome, { regra <- expressão ; }). / -grammar_file(nome, "arquivo.kg"). Nome contém namespace, primeira regra inicial. Legacy grammar ... end. e grammar_file anônimo são compatíveis, não forma nova; não misturar anônima e nomeada. PEG sequência por justaposição e escolha ordenada /, literal, classe, ., @, captura <>, predicados &/!, Nome:regra, ?, *, +, {n}, {min,max}, {min,}, ação => expressão ou função/arity.
```erlang
-module(pin_validator).
-grammar(pin, { code <- <[0-9]{4}> ; }).
-export([validate/1]).
-spec validate(binary()) -> boolean().
validate(Txt) -> match(pin, Txt).
```
SEM-PEG-001: parse(Name, Text) retorna `{ok, Value} | {error, map()}` com ações; parse/3 seleciona regra; match/2,3 retorna `boolean()` (só reconhecimento sem ações). Nomes/funções duplicadas, referência inválida/ciclo sem progresso e repetição inválida exigem validação. Rótulo de erro opcional. A ordem de alternativa é significativa. Captura/UTF-8 e avanço bytes/classes são contrato lexer PEG específico, não EBNF do Kylix. Evidência docs/GRAMATICA.md, lib/kylix_grammar.ks rules/3, alternatives/2, sequence/3, primary/2, parse_repeat/3; test-grammar/test-ks. Ver ADR; não substituir parser .ks sem decisão e equivalência.
