# Inventário e compatibilidade
Base bcd8d596779d17ac0060a9e97d9d353bfca92d98. A = evidência por leitura de código/docs/testes (não executados nesta edição); L = legado aceito; R = removido; P = proposta pendente; D = discrepância/limitação a confirmar. T (teste executado) só se registra depois de executar.
| Família | Estado base | Evidência |
| --- | --- | --- |
| Unicode strings, regex, multiline/interpolação | A | #153/#177, ks values/lines, test-string |
| .ks strict specs, flag removida | A | #165 check_strict_contracts/reject_strict_types_flag |
| Enum/type moderno | A | #180 expand_enum_form/normalize_short_toks/test-ks |
| -type nome() legado | L | #180; não usar para ocultar erro moderno |
| Refinements, checker de tipos | A/D | #165/#130, src/kylix_mid.ks, test-types/test-refine, limites |
| Dot/índice, maps, patterns, records | A | #150/#152/#154/#172/#175/#176, test-ks |
| Typed Properties | A | #185 docs/PROPERTIES, test-properties |
| Defaults, named, short fun, defer, safecall, match else | A | #129/#173/#174, test-ks/test-named |
| Precedência | A | infix_info/1, native_ast |
| Query, provider, lazy, for/yield | A | #155/#178/#181, test-query-provider/test-stream |
| Binary/proto/fixed size | A | #113/#179/#130, test-proto |
| -grammar nomeada | A | #170, test-grammar |
| grammar ... end. e grammar_file anônimo | L | docs/SINTAX_SUGAR |
| -route tupla/lista inicial | A | #187, test-ks/test-flash |
| inline route, -strict_types, ~"...", ~i"..." | R | compiler diagnostics/mistakes, test-spec |
| -auth/-policy/-route map | P | #198–200, não incluir na norma vigente |
| Semantic facts/diag/CLI/MCP | A | #189–193, test-semantic |
| APIs efeitos/contratos/mailbox | A | #194–196, docs/SEMANTIC_ENGINE |
| -effect/requires/ensures/-mailbox/pid(T) como sintaxe nova | P | docs/SEMANTIC_ENGINE princípio 4 |
| Config/DB/YAML/HTTP | A (interfaces), capacidades variáveis | #182/#166/#181; não são gramática |
| OTP forms/macros/processos | A/D | test-compat/test-otp/test-dist; ampliar corpus |
## Lacunas
TIPOS.md descreve regime .erl/avisos; check_strict_contracts e type_errors em .ks são mais recentes. Alguns exemplos antigos sem specs/term() e uniões de átomos não são referência moderna. #165 e #180 tratam unificação; verificar nomes curtos, aliases e enum no checker. Não corrigir por suposição. Contextos de macros, termo/pattern, ternário, selectors e função/união requerem ampliação de corpus. A EBNF referencia formas OTP especiais explicitamente (lexical.md); não é transcrição completa de epp e de todos os releases OTP. Testar projetos reais e registrar SHA/resultados. Até isso, edição candidata. Propostas futuras só viram norma após implementação e aceite.
