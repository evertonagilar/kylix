# Operadores
SYN-OP-001: catálogo de `kylix_ks:infix_info/1` no SHA base, números maiores ligam primeiro. L esquerda, R direita. Prefixos, calls/postfix, macros e blocos são estágios próprios. Comparação encadeada não tem semântica automática matemática: apply conforme lowering e restrições de tipo/OTP.
| Nível | Operadores | Associação |
| ---: | --- | --- |
| 18 | ?= | R (contexto maybe/defaults próprios) |
| 20 | =, ! | R |
| 25 | ? : | R |
| 30 | orelse | L |
| 40 | andalso | L |
| 50 | ==, /=, =<, <, >=, >, =:=, =/=, in, not in, is, as | L |
| 55 | union, union all, except, except all | L |
| 57 | intersect, intersect all | L |
| 60 | ++, -- | R |
| 62 | .., ..< | L |
| 65 | ?? | R |
| 70 | +, -, bor, bxor, bsl, bsr, or, xor | L |
| 80 | *, /, div, rem, band, and | L |
Aliases === → =:=, != e !== → =/= antes de associação. == compara números cross-type conforme Erlang. ?: exige espaços, só avalia ramo escolhido, condição boolean, não guard. ?? fallback lazy para ausência/undefined/null. Range inclusivo/exclusivo à direita. 
```erlang
A + B * C                  %% A + (B * C)
P.frete ?? 0 + 10          %% (P.frete ?? 0) + 10
0..N - 1                   %% 0..(N - 1)
ListaA union ListaB intersect ListaC
Cond ? A : Outra ? B : C   %% Cond ? A : (Outra ? B : C)
```
Nível 18 de ?= inferior a match: produção maybe-match separada, com validação contextual pelo compilador. Pontos de binding (catch, postfix etc.) herdados precisam testes diferenciais; não afirmar equivalência total com a tabela. Evidência: `lib/kylix_ks.ks` (`infix_operators/0` e `infix_info/1`); `test/kylix_ks_test.erl:native_ast/0`. O runner `test/kylix_spec_test.erl` valida bidirecionalmente o catálogo desta tabela contra `kylix_ks:infix_operators/0` e `kylix_ks:infix_info/1` (#228).
