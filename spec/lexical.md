# Léxico e notação

## Notação EBNF

Cada linha de kylix.ebnf declara uma produção `nome = expressão ;`, salvo linhas de comentário iniciadas por #. Terminais têm aspas duplas, nomes sem aspas são referências. Vírgula concatena; | significa alternativa não ordenada; [ ] opcional; { } repetição zero ou mais; ( ) agrupamento. Pontuação entre aspas é literal. A EBNF descreve superfície e associação; não define a ordem de escolhas de um parser PEG. Para reconhecer `"-enum"` e outros atributos, o scanner vê `-` e o nome, não uma nova classe universal de token. A raiz moderna não inclui as formas legadas explicitamente separadas. Uma forma prevista nesta gramática pode necessitar uma condição semântica e contextual adicional.

## LEX-001 — caracteres e tokens base

Arquivos .ks são texto Unicode; o tradutor trabalha com o scanner Erlang e formas/tokens agrupados. Enunciados de léxico compartilhado referem-se à [referência Erlang](https://www.erlang.org/doc/system/reference_manual.html) da versão OTP em uso. Espaços, tabs, quebras de linha e comentários % são trivia, mas algumas extensões observam adjacência. Não inventar regex que seja mais restritiva que o scanner Unicode. Identificadores de variáveis e átomos seguem classes do OTP, incluindo átomos entre aspas simples e escapes; nomes de variáveis começam com maiúscula ou underscore conforme léxico OTP.

| Terminal de classe EBNF | Definição / fronteira |
| --- | --- |
| <atom-identifier>, <quoted-atom>, <variable>, <integer>, <float>, <character> | Tokens do scanner Erlang (including base-N inteiros, separadores, escapes) |
| <string>, <triple-string> | Literais de aspas duplas, concatenáveis de acordo com OTP; triples segundo indentação OTP 27+; semântica Kylix binário UTF-8 |
| <interpolated-format-string>, <interpolated-html-string> | Sigils ~f/~h, delimitadores reconhecidos e interpolação {{expressão}}, formato opcional :fmt; triples; escaping HTML apenas no ~h |
| <regex-sigil>, <otp-sigil> | ~r com flags suportadas; demais sigils herdados apenas conforme scanner e compatibilidade |
| <contextual-field-name> | Palavra reconhecida como chave/segmento no contexto após ponto mesmo se reservada em expressão (cf. User.end) |
| <prelude-atom> | ok, error, true, false, undefined, none, null, eof, nomatch, infinity, normal, shutdown em posição de tipo (#180) |
| <spaced-question>, <spaced-colon> | ? e : com espaço dos dois lados no ternário; sem espaço pertencem a macros/chamada remota ou outras formas |
| <adjacent-bracket> | `[` imediatamente após receptor; a existência de espaços distingue lista/expressão da indexação |
| <adjacent-brace> | `{` imediatamente após receptor de record tipado (`Rec{field = Val}`); sem adjacência é expressão separada |
| <peg-literal>, <peg-class> | Literais e classes do lexer próprio de PEG; gramática.md; preservam escapes e negação de classe |
| <otp-preprocessor-form>, <macro-invocation> | Formas -define/-include/-ifdef etc. e invocação de macro ?NAME/args; o pré-processador e a configuração de includes têm precedência de reconhecimento contextual |
| <other-attribute-name>, <otp-attribute-terms> | Atributos e termos da gramática OTP que não conflitam com declarações Kylix dedicadas; atributos não podem contornar as restrições do perfil |
| <otp-fun-type>, <otp-bitstring-type-segments>, <otp-expression-extension> | Pontos externos da gramática OTP quando a forma não é substituída por Kylix; não representam texto arbitrário ou permissão de usar sintaxe removida. Interseções e novas forms OTP exigem teste no ambiente alvo. |
| <eof> | Fim de entrada após trivia |

LEX-002: palavras como from, yield, lazy, where e in são reconhecidas no contexto; não transformar todas em palavras globalmente reservadas. Aspas simples preservam átomos, aspas duplas binários em .ks. @ e classes no corpo PEG têm léxico próprio; o texto desse bloco não é um mapa Erlang.

LEX-003: diagrama de tokenização de campo e terminações: `M.name` é acesso; `M."name"` chave string; `M[2]` adjacente; `M [2]` não é a mesma construção. Considere os tokens de pontuação de ponto final e acesso separadamente, strings/triples e nesting antes de desmembrar interpolação. O lexer de sintaxe de PEG mantém profundidade e escapes em classes/strings. 

LEX-004: `~"abc"` e `~i"..."` foram removidos; `"abc"` representa binário; não introduzir `&&`, `||` como operadores booleanos ou `<=` como operador de comparação (sintaxe já possui outros usos); use andalso, orelse e =<. Strings contêm UTF-8 válido; bytes arbitrários use binary(). O código de fontes utiliza arquivo/linhas originais para diagnósticos; não prometer coluna idêntica após lowering em todos os casos.

Evidência: lib/kylix_ks.ks (scan/1, grammar/1, scan_peg_body/3, tokenização, infix); docs/SINTAX_SUGAR.md; test/kylix_ks_test.erl (values, mistakes, lines, native_ast). A EBNF não substitui erl_scan nem epp. A validação de formas especiais requer o compilador, em especial macros, sigils e adjacência.
