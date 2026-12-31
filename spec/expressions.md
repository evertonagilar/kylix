# Expressões e padrões
SEM-EXPR-001: valores imutáveis; = é pattern match. Método sobre receptor resolve local, -use_helper, builtin; se nenhum, erro. Fun contida no mapa usa (P.fun)(Arg). O compilador usa tipo estático ou dispatch suportado. 
```erlang
Name = User.name,
City = User?.address?.city ?? "unknown",
Count = Counts[key],
Byte = Bin[0],
Cell = Matrix[2][3].
```
Campo obrigatório falha badkey; ?. retorna undefined para ausência/undefined/null, não receptor inválido. ?? avalia default só se necessário. Índices: listas/tuplas base 1, binário base 0, mapas chave exata; receptor e índice avaliados uma vez. Safe ?[I] retorna ausência também fora de faixa. Chaves .campo atômicas em map comum, binárias em JSON estaticamente conhecido. Em um tipo de chaves de texto cujo valor é um mapa comum, como #{binary() => #{first := atom()}}, só o primeiro nível tem chaves binárias: M[K].first e M.a.first usam o átomo first; aspas explícitas string; record tipado usa layout. Guardas só aceitam lowerings guard-safe, ?. e ?? não.
SEM-MAP-001:
```erlang
M2 = M#{count += 1, cfg.port := 443},
Selected = #{M[name, age], active => true},
WithoutSecret = #{M[~password, ~token]},
#{FirstName, age := Age} = User.
```
Update imutável, campos intermediários existentes; operadores compostos leem valor antigo; duplicatas/conflitos falham. Composição rasa esquerda→direita, última prevalece. Seletores de composição diferentes do índice, não misturar inclusão/exclusão. #{a,b} set v2 map com [] em cada chave; entradas soltas de map vs set resolvidas pelo tipo inferido/esperado, ambiguidade rejeitada. M[] é seletor vazio no contexto de projeção, índice vazio inválido. Pattern shorthand liga snake_case, rejeita _/_Nome, caminhos são patterns de mapas aninhados raw. Mismatch = badmatch; case tenta cláusula; comprehension descarta. EBNF aproxima pattern por expression; regras semânticas não aceitam efeitos/expressões arbitrárias em patterns.
SEM-FLOW-001: fun curta (X -> X * 2) em delimitador, corpo uma expressão; fun ... end para várias. in de faixa compara limites, lista igualdade exata, map/set keys, binário substring; faixa sozinha 5..1 vazia. Guard membership literal/faixa conforme compilador. Match else avalia Expr uma vez, resto apenas se sucesso; else próprio escopo; match final retorna valor casado; maybe else superior continua OTP. defer expr, resto: executa no fim do trecho LIFO mesmo exceção, não kill irrecuperável; não acumular em loop. safecall na primeira cláusula transforma normal em {ok,V}, conserva ok/error já envoltos, captura falhas; falta de cláusula continua exceção.
SEM-BINARY-001: binary { "GET ", Path, 13, 10 } monta binário/bytes/iodata em ordem; inteiro fora 0..255 ou fragmento inadequado falha. .bytes() bytes, não ponto de código; string iteration usa pontos de código. Bit syntax para bits/proto. 
Evidência: docs/SINTAX_SUGAR.md e lib/kylix_ks.ks; test/kylix_ks_test.erl values/mistakes/whole.
