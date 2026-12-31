# A linguagem `.ks`

Um arquivo `.ks` é Erlang com formas mais curtas de escrever. Antes de compilar, o Kylix o traduz para Erlang comum, que também roda no Erlang/OTP 27 ou mais novo, sem nada do Kylix instalado. Para ver o resultado, use `kylix erl arquivo.ks`.

Quatro regras valem para tudo que está aqui:

1. **O `.erl` continua Erlang puro.** Só o `.ks` tem estas formas, e os dois tipos de arquivo podem estar no mesmo programa.
2. **Todo Erlang vale em um `.ks`.** Dá para renomear um `.erl` e mudar aos poucos.
3. **As linhas não mudam.** Um erro de compilação ou um rastro de pilha aponta para a linha do `.ks`.
4. **Você só usa o que quiser.** O que não for usado não entra no programa.

| Forma | Vira |
| :--- | :--- |
| `"Olá"`, `~f"Olá, {{Nome}}!"`, `~h"<b>{{Nome}}</b>"`, `~r"^[a-z]+$"` | binário UTF-8 (`string()`); `~r` produz `{regex, Pattern, Opts}` |
| `[H \| T] = "Olá"`, `"a" ++ "b"`, `[from C in S select C]` | padrão/concatenação/iteração por ponto de código UTF-8 |
| `A != B`, `A !== B`, `A === B` | `A =/= B`, `A =/= B`, `A =:= B` |
| `P.nome`, `Json."nome"` | `map_get(nome, P)`, `map_get(<<"nome"/utf8>>, Json)` |
| `P?.cidade`, `P.porta ?? 8080` | `undefined` se não houver; um valor padrão |
| `X in 1..10`, `Papel not in [a, b]` | `(X >= 1 andalso X =< 10)`, `(Papel =/= a andalso Papel =/= b)` |
| `-type porta() :: u16() where Value > 0.` | `-type porta() :: 1..65535.`, e a conferência dos argumentos das `-spec` que o usam |
| `X is porta()`, `X is not porta()` | o teste do tipo: `(is_integer(X) andalso X >= 1 andalso X =< 65535)` |
| `Cond ? A : B` | `case Cond of true -> A; false -> B end` |
| `f(X, Y ?= 1) -> ...` | `f(X) -> f(X, 1).`, antes de `f/2` |
| `-spec f(X :: a(), Y :: b() ?= 1) -> c().` | a `-spec` do Erlang, e `f(X) -> f(X, 1).` com a sua |
| `f(Y := 2, X := 1)` | `f(1, 2)`, com os nomes da `-spec` |
| `defer file:close(F), ...` | `try ... after file:close(F) end` |
| `-route({"/", [get], index}).` | declaração obrigatória de rota no cabeçalho, validada em compilação ([FLASH.md](FLASH.md#rotas)) |
| `index.before(Req) -> ...` | a função `'index.before'/1`, um [evento](FLASH.md#eventos) de `index` |
| `f(X) safecall -> ...` | `{ok, Valor}` ou `{error, Motivo}`, sem exceções |
| `M#{n += 1, cfg.porta := 80}` | `M#{n := map_get(n, M) + 1, cfg := (map_get(cfg, M))#{porta := 80}}` |
| `#{a.b := X, "k"."v" := Y}` | `#{a := #{b := X}, <<"k"/utf8>> := #{<<"v"/utf8>> := Y}}` |
| `#{a, b}` | `#{a => [], b => []}`, um conjunto do módulo `sets` |
| `f(X -> X * 2)` | `f(fun(X) -> X * 2 end)` |
| `Lista.map(F).sum()` | `lists:sum(lists:map(F, Lista))` |
| `[from X in L where X > 0 select X]` | `[X \|\| X <- L, X > 0]` ([QUERY.md](QUERY.md), [QUERY_PROVIDERS.md](QUERY_PROVIDERS.md)) |
| `grammar ... end.`, `-grammar(nome, {...}).` | `-grammar("""...""")` / gramáticas nomeadas com `parse/2,3` e `match/2,3` |
| `<<#p{id = Id}/proto, R/binary>>` | `<<_:8, Id:32, R/binary>>`, com os tamanhos de um `-proto(p, {tipo :: u8(), id :: u32()})` |

Os textos `~f` e `~h`, com os formatos como `{{Preco:.2f}}`, estão em [ARQUITETURA.md](ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang).

### Strings UTF-8, `string()` e `kylix_string`

No `.ks`, literais entre aspas duplas (`"Olá"`) são **binários UTF-8** (`<<"Olá"/utf8>>`). Em `.erl`, nada muda (continuam listas de inteiros). Para expressões regulares, use `~r"padrao"` (com flags opcionais como `~r"abc"im`); para charlists explícitas de APIs legadas do OTP, use `.to_charlist()` ou `unicode:characters_to_list/1`.

- **Tipo semântico `string()`:** representa um binário UTF-8 válido (distinto de `binary()` para bytes arbitrários e de `charlist()` para listas de inteiros). `X is string()` valida UTF-8 (acelerado em Rust na VM Kylix via `kylix_helper:is_utf8/1`).
- **Fronteira `string()` vs `charlist()` com OTP (`#165`):** chamadas em `.ks` a APIs OTP que exigem estritamente `charlist()` e rejeitam binários (`os:cmd/1`, `os:find_executable/1,2`, `inet:parse_ipv4_address/1`, `inet:parse_ipv6_address/1`, `inet:parse_ipv4strict_address/1`, `inet:parse_ipv6strict_address/1`, `inet:parse_address/1`, `inet:getaddr/2`, `filelib:wildcard/1,2` e `erlang:list_to_{integer,float,atom,existing_atom,binary,tuple}`) geram erro em compilação quando o primeiro argumento é estaticamente `string()` ou `binary()`, indicando o uso de `.to_charlist()` ou `binary_to_*`. Funções locais com o mesmo nome não são afetadas.
- **Sequências e operadores:** quando o valor é estaticamente conhecido como `string()`, `[H | T]` casa o primeiro ponto de código (como `string()` de 1 ponto de código) e o resto; `"prefixo" ++ Rest` casa prefixo; `A ++ B` concatena binários; `[from C in Texto select C]` itera pontos de código sem alocar charlist intermediária.
- **API `kylix_string`:** métodos sobre `string()` resolvem automaticamente para `kylix_string` sem import obrigatório, com índices base 0 em pontos de código e fim exclusivo em `substring(Inicio, Fim)`:
  - *Inspeção:* `length`, `byte_size`, `grapheme_length`, `graphemes`, `is_empty`, `is_blank`, `char_at`, `contains`, `starts_with`, `ends_with`, `equals_ignore_case`, `compare_to`, `index_of`, `last_index_of`, `matches`.
  - *Transformação:* `upper`, `lower`, `capitalize`, `trim`, `trim_start`, `trim_end`, `substring`, `replace`, `replace_all`, `replace_first`, `repeat`, `concat`, `split`, `lines`, `words`, `indent`.
  - *Complementares e conversões:* `reverse`, `first`, `last`, `tail`, `take`, `drop`, `pad_start`, `pad_end`, `count`, `normalize`, `chars`, `code_points`, `join`, `to_charlist`, `to_integer`, `to_float`, `to_binary`, `to_atom`, `to_existing_atom`.
- **Aceleração Rust na VM:** na VM Kylix, as operações quentes de `kylix_string` (`length`, `char_at`, `substring`, `starts_with`, `ends_with`, `index_of`, `last_index_of`, `trim*`, `upper`/`lower` ASCII, `reverse`, `replace*`, `lines`, `words`, `count`, `take`, `drop`, `first`, `last`, `tail`) e `kylix_helper:is_utf8/1` executam em fast paths Rust com fatias zero-copy (com proteção contra retenção de buffers grandes) e fallback automático para Erlang/OTP acima de 1 MiB ou em casos especiais Unicode — atingindo **9,1x de ganho geométrico** sobre o OTP 29 nos benchmarks (`test/kylix_string_bench.ks`).

### Strings multilinha interpoladas: `~f"""..."""` e `~h"""..."""` (`#177`)

`~f` e `~h` aceitam aspas triplas (`"""..."""`), ideais para gerar scripts, YAML, SQL e HTML preservando indentação, aspas internas e números de linha:

```erlang
Body = ~f"""
    #!{{EscriptBin}}
    %%! -noinput -pa {{BuildDir}}
    main(Args) -> kutils:start_escript(escript:script_name(), Args).

    """,
```

- **Indentação:** segue a regra do OTP 27+ para strings com aspas triplas — os espaços/tabs da linha do `"""` de fechamento são removidos automaticamente do início de cada linha.
- **Quebra de linha final:** a quebra de linha imediatamente antes do `"""` de fechamento não entra no binário; para incluir `\n` ao final de scripts gerados, deixe uma linha em branco antes do `"""`.
- **Aspas, escapes e UTF-8:** aspas duplas internas (`"..."`), diretivas (`%%!`, `#!`) e caracteres UTF-8 não precisam de escape; escapes `\n`, `\t`, `\x{...}` continuam suportados em `~f` e `~h`.
- **Preservação de linhas:** cada linha do texto permanece na mesma linha no `.erl` gerado, mantendo diagnósticos e stacktraces alinhados com o `.ks`.

## 1. Comparações

`===` é "exatamente igual", `!==` e `!=` são "diferente". Eles comparam também o tipo: `1 != 1.0` é verdadeiro. O `==` e o `/=` do Erlang, que tratam `1` e `1.0` como iguais, continuam existindo.

```erlang
pode_entrar(U) when U.ativo andalso U.papel != visitante -> U.tentativas < 5;
pode_entrar(_) -> false.
```

`&&`, `||` e `<=` não foram incluídos, porque já têm outro significado em Erlang. Use `andalso`, `orelse` e `=<`.

### Faixas e `in`

```erlang
classificar(Nota) when Nota in 9..10  -> excelente;
classificar(Nota) when Nota in 7..<9  -> bom;           %% de 7 até antes de 9
classificar(Nota) when Nota in 0..<7  -> recuperacao.

autorizar(Papel) when Papel in [admin, editor] -> ok;
autorizar(_) -> {error, negado}.

Permitido = Id not in Bloqueados,
Paginas   = (1..Total).map(P -> ~f"/pagina/{{P}}")
```

| À direita do `in` | O que verifica |
| :--- | :--- |
| `A..B`, `A..<B` | Se está entre os dois. `8.5 in 7..9` é verdadeiro |
| Lista | Se é um dos elementos. `8.5 in [7, 8, 9]` é falso |
| Mapa ou conjunto | Se é uma das chaves |
| Binário / `string()` | Se o texto contém o outro: `"erro" in Mensagem` |

- **Em guardas,** o que vem depois do `in` precisa estar escrito ali: uma faixa, uma lista ou um conjunto. Uma variável com a lista não é aceita, porque o Erlang não permite.
- **Uma faixa sozinha é a lista dos números.** `5..1` é a lista vazia. Para chamar uma função, use parênteses: `(1..3).sum()`.
- **As contas vêm antes:** `0..N - 1` é `0..(N - 1)`, e `X + 1 in 1..5` é `(X + 1) in 1..5`.
- `"b" in "abc"` é verdadeiro (ambos são `string()` UTF-8).
- Em uma `-define`, uma faixa só vale depois do `in`, porque `1..7` ali pode ser um tipo.

### Escolha: `Cond ? A : B`

```erlang
Rotulo = Pedido.pago ? "Pago" : "Pendente",
Frete  = Total > 100 ? 0 : Peso > 10 ? 40 : 15
```

- **O `?` e o `:` precisam de espaço dos dois lados.** Sem eles, `?B` é uma macro e `a:b()`, uma função de um módulo.
- A condição precisa ser `true` ou `false`. Outro valor é um erro, como em um `case`.
- Só a parte escolhida é calculada. Não vale em guardas.
- Para dar um formato ao resultado em um `~f`, use parênteses: `{{(A ? 1 : 2):.2f}}`.

## 2. Campos de mapas

```erlang
Cidade = Pessoa.endereco.cidade,        %% chaves que são átomos
Nome   = Json."user"."name",            %% chaves que são textos, como as de json:decode/1
Porta  = Config.porta ?? 8080,          %% o padrão, se faltar
Rua    = Pessoa?.endereco?.rua ?? "?"   %% nem o endereço precisa existir
```

- **`.campo`** exige que a chave exista. Sem ela, o erro é `{badkey, campo}`. É aceito em guardas.
- **Resolução estática de chaves JSON (`#152`):** quando o valor é estaticamente tipado como objeto JSON (`json()`, `json:decode_value()`, alias para `#{string() => ...}` ou elemento de `[json()]` em `-spec`, padrões ou `from ... in`), propriedades sem aspas (`Node.metadata.name`, `Node?.metadata?.name`, `Node#{metadata.name := V}` e `#{metadata.name := N} = Node`) são resolvidas em tempo de compilação como chaves binárias UTF-8 (`<<"metadata"/utf8>>`), sem busca dinâmica nem conversão de dados. Se a especificação diz que os valores são mapas comuns (`#{string() => #{first := atom()}}` ou `#{string() => map()}`), só o primeiro nível tem chaves de texto: `Tabela[Chave].first` usa o átomo. Em mapas comuns, sem tipo ou em uniões ambíguas (`json() | map()`), o comportamento padrão de chave átomo é mantido; para acessar explicitamente uma chave átomo em um objeto JSON, use `maps:get(chave, Valor)`.
- **`?.campo`** dá `undefined` se a chave faltar, ou se o que vem antes for `undefined` ou `null`. Se o que vem antes não for um mapa, continua sendo um erro.
- **`A ?? B`** dá `B` quando `A` é `undefined`, `null` ou um campo que falta. `null` conta porque é assim que o JSON escreve a ausência.
- **`??` une só os dois valores ao lado dele:** `P.frete ?? 0 + 10` é `(P.frete ?? 0) + 10`.
- **`B` só é calculado se for preciso.** `P.id ?? error(sem_id)` funciona.
- **`?.` e `??` não valem em guardas**, porque viram chamadas de função.

O campo pode vir depois de qualquer valor: `buscar(Id).nome`, `(Lista ++ Outra).size()`.

### Acesso indexado: `Valor[Chave]` e `Valor?[Chave]` (`#172`)

```erlang
Total   = Counts[O],                 %% mapa: map_get(O, Counts)
Segundo = Numbers[2],                %% lista (base 1): lists:nth(2, Numbers)
Celula  = Matrix[2][3],              %% encadeado, com despacho estático
Byte    = Bin[0],                    %% binário (base 0): binary:at(Bin, 0)
Seguro  = Counts[O] ?? 0,            %% chave ausente -> valor padrão
Opcional = User?[city]?[name] ?? "?" %% propaga undefined/null e índice fora da faixa
```

- **Sem espaço antes de `[`:** `Counts[O]` é indexação; `atom [1, 2]` (com espaço) não é interpretado como indexação, evitando ambiguidade com literais de lista e macros.
- **Bases de índice consistentes com as APIs do Erlang:** listas e tuplas são **1-based** (`lists:nth/2`, `element/2`); binários são **0-based** (`binary:at/2`); mapas usam a chave exata (preservando chaves binárias em JSON).
- **Despacho estático:** quando o tipo do receptor é conhecido em compilação (por `-spec`, literal ou propagação), gera diretamente `map_get/2`, `lists:nth/2`, `element/2` ou `binary:at/2` (em guardas, `map_get/2` e `element/2` são válidos diretamente). Para tipos desconhecidos ou `json()`, despacha em `'~at'/2` (ou `'~at_opt'/2` para `?[...]` e `[...] ?? Default`).
- **Avaliação única:** tanto o receptor quanto o índice são avaliados exatamente uma vez.
- **Erros estritos e negativos:** `X[]`, `X[1, 2]`, `X[A | B]` e compreensões `X[A || ...]` são rejeitados em compilação com diagnóstico preciso. Em execução, chave/índice ausente em `X[I]` lança `{badkey, K}`, `badarg`, `function_clause` ou `{badindex, C, I}`.

### Mudar um campo

### Records modernos (`#175`)

```erlang
-record state {
    next: pos_integer = 1,
    blanks: non_neg_integer = 0,
    start: boolean = true
}.

-spec avancar(#state{}) -> #state{}.
avancar(S) when S.start ->
    S{next = S.next + 1, blanks += 1}.
```

- **Declaração:** `-record nome { campo: tipo = padrao, ... }.` reduz diretamente para `-record(nome, { campo = padrao :: tipo(), ... }).`, preservando o layout de tupla do Erlang, valores padrão, compatibilidade com Dialyzer e a sintaxe clássica `-record(nome, { ... }).`.
- **Acesso a campo sem `#nome`:** quando o tipo do valor é estaticamente conhecido como `#nome{}` (por `-spec`, construção `#nome{}` ou padrão `#nome{}`), `Valor.campo` gera `Valor#nome.campo` (válido inclusive em guardas), sem adivinhação em tempo de execução. Em mapas, JSON ou valores de tipo desconhecido, `.campo` continua acessando mapa/JSON.
- **Atualização imutável sem `#nome`:** quando o tipo é estaticamente conhecido como `#nome{}`, `Valor{campo = Novo, cont += 1}` gera `Valor#nome{...}`. Se o tipo do record não for estaticamente conhecido, o compilador rejeita `Valor{...}` com erro explícito (sem adivinhação em runtime).

```erlang
Estado#{visitas += 1, saldo -= Valor, itens ++= [Novo]}
Estado#{cfg.porta := 8080, cfg.tls.ativo := true, stats.erros += 1}
R#pedido{total *= 2, cliente.nome := Nome}               %% em records também
```

- **`+=`, `-=`, `*=` e `++=`** leem o campo e gravam o resultado. O campo precisa existir: sem ele, o erro é `{badkey, visitas}`.
- **`a.b.c := V`** muda um mapa dentro de outro. O último campo aceita `:=`, `=>` e os operadores acima. Os do caminho precisam existir.
- **O caminho começa por um átomo ou texto entre aspas** (`M#{"metadata"."name" := Nome}`). `M#{P.id := 1}` continua sendo a chave que está em `P.id`.
- **Cada campo aparece uma vez,** e os caminhos com o mesmo começo ficam juntos. Dois `n += 1` no mesmo `#{...}` são um erro de compilação, porque o segundo partiria do valor antigo.
- **É a forma mais rápida.** Se ninguém mais usa o mapa antigo, a VM muda o valor no lugar: 32 ns, contra 52 de `maps:update_with/3`. No Erlang oficial, 72 e 54.

### Casar campos por caminho

### Bindings implícitos em padrões de records e mapas (`#176`)

Em contextos de padrão (cabeçalhos de função, `case`, `=`, `?=`, consultas `from ... in` e compreensões), variáveis isoladas dentro de `#record{...}` ou `#{...}` ligam automaticamente o campo correspondente em `snake_case`:

```erlang
show(P, #how{Visible, Tabs}) -> ...          %% #how{visible = Visible, tabs = Tabs}
#{Name, Age, Email} = Person,                %% #{name := Name, age := Age, email := Email} = Person
#{FirstName, age := A} = User,               %% mistura explícito e implícito
g(#{FirstName, UserID}) -> ...               %% em json(): <<"first_name"/utf8>> := FirstName, <<"user_id"/utf8>> := UserID
```

- **Restrito a contextos de padrão:** em expressões, `#{a, b}` e `#{X, Y}` continuam sendo literais de conjunto (`#{a => [], b => []}`).
- **Conversão de nomes:** `Visible` → `visible`, `FirstName` → `first_name`, `UserID` → `user_id`, `HTTPStatus` → `http_status`. Variáveis iniciadas por `_` (`_` ou `_Nome`) são rejeitadas com erro de compilação.
- **Variáveis já ligadas e guardas:** seguem a semântica padrão do Erlang (`Name = "Ana", #{Name} = User` compara o campo `name` com `Name`).

Em qualquer padrão — atribuição, `case`, cabeçalho de função, `fun`, `maybe` ou compreensões — um caminho separado por `.` se desdobra em padrões de mapas aninhados nativos do Erlang:

```erlang
#{cliente.endereco.cidade := Cidade} = Pedido,

Capacity = #{Name => All ||
    #{"metadata"."name" := Name,
      "status"."capacity" := All} <- Nodes},

may(#{environ."kaptain.secure" := true} = Req) -> ...
```

- **Sem `map_get` nem custo extra.** O código gerado é o mesmo padrão aninhado que você escreveria à mão: chave ausente ou intermediário que não seja mapa dá `badmatch` em `=`, tenta a próxima cláusula em `case`/função e descarta o elemento em `<-`.
- **Átomos e textos:** segmentos sem aspas são átomos; entre aspas são binários UTF-8. Os dois podem se misturar (`environ."PATH_INFO"`).
- **Chaves dinâmicas continuam iguais:** um caminho estático começa por átomo ou texto. `#{P.id := V}` continua usando o valor de `P.id` como chave.
- **Prefixos e sobreposições:** caminhos com o mesmo prefixo são agrupados mesmo quando não estão lado a lado (`#{a.x := X, b := B, a.y := Y}` vira `#{a := #{x := X, y := Y}, b := B}`). Misturar um intermediário com um subcaminho preserva as duas restrições com `=`: `#{cliente := C, cliente.nome := N}` vira `#{cliente := #{nome := N} = C}`.
- **Conflitos impossíveis** são recusados ao compilar, como `#{cliente := 42, cliente.nome := N}` ou `#{a.b := 1, a.b := 2}`.

## 3. Funções curtas

Dentro de `( )`, `[ ]` ou `{ }`, uma variável ou padrão de tupla, lista ou mapa seguido de `->` começa uma função:

```erlang
lists:map(X -> X * 2, Numeros)
lists:foldl((X, Soma) -> X + Soma, 0, Numeros)
lists:map({Nome, _} -> Nome, Pares)
Nodes.map(#{"metadata"."name" := Nome} -> Nome)
Dobro = (X -> X * 2)
```

O corpo é uma expressão só, até a próxima vírgula. Para mais de uma, ou várias cláusulas, use o `fun ... end` de sempre.

### Valores padrão: `?=`

```erlang
-export([conectar/1, conectar/2, conectar/3]).

conectar(Host, Porta ?= 5432, Limite ?= 5000) ->
    gen_tcp:connect(Host, Porta, [], Limite).
```

`conectar(Host)` usa os dois padrões, e `conectar(Host, 5433)`, só o último. São funções comuns, e por isso cada uma que for usada de fora entra no `-export`.

- Os argumentos com padrão são os últimos. Em uma função de várias cláusulas, os padrões ficam na primeira e valem para todas, como em um acumulador:

  ```erlang
  contar([], N ?= 0)  -> N;
  contar([_ | T], N) -> contar(T, N + 1).      %% contar(Lista) começa de 0
  ```

- O padrão é calculado a cada chamada, e pode usar um argumento anterior: `f(Inicio, Fim ?= Inicio + 10)`.
- Se `conectar/1` já existir no módulo, é um erro de compilação.

Em uma função com `-spec`, os padrões podem ficar nela, junto do nome e do tipo de cada argumento:

```erlang
-spec conectar(
    Host   :: binary(),
    Porta  :: porta()       ?= 5432,
    Limite :: pos_integer() ?= 5000
) -> {ok, socket()} | {error, term()}.
conectar(Host, Porta, Limite) -> ...
```

- Servem para todas as cláusulas, e as funções geradas (`conectar/1` e `conectar/2`) ganham a sua `-spec`. Se a `-spec` tem variáveis de tipo ou `when`, elas ficam sem.
- Um padrão usa os nomes da `-spec`, e não os das cláusulas: `Fim :: integer() ?= Inicio + 10`. Um nome que vem depois é um erro.
- Os padrões ficam na `-spec` ou na cláusula, não nas duas. Uma `-spec` com mais de uma cláusula não os aceita.
- Se o tipo tem uma [condição](#9-tipos-com-condição-e-conversões-where-is-e-as), um padrão constante que não serve é um erro ao compilar.

### Argumentos com nome

```erlang
conectar("db.local", Limite := 1000)               %% a porta fica com o seu padrão
conectar(Limite := 1000, Host := "db.local")       %% em qualquer ordem
estoque:reservar(Item, Quantidade := 2)            %% função de outro módulo
lists:seq(From := 1, To := 10)                     %% e do Erlang/OTP
```

Os nomes são os da `-spec`. Sem ela, valem os da primeira cláusula, se tiver `?=`.

- Os argumentos sem nome vêm primeiro, na ordem da função.
- Os valores são calculados na ordem em que estão escritos. Os padrões, depois, no módulo da função.
- Nome que não existe, repetido, ou argumento obrigatório ausente: erro ao compilar, com a linha.
- O tradutor lê os nomes de outro módulo no `.ks` ou `.erl` ao lado, ou no `.beam`. Um `.beam` precisa ter sido compilado com `debug_info`, a não ser para as funções com `?=`.
- Basta exportar a função com todos os argumentos. Com `-export([conectar/3])`, `conectar(Host, Limite := 1000)` funciona de fora.
- `apply`, uma função em uma variável (`F(X)`) e `Valor.funcao()` só aceitam argumentos por posição.
- Trocar o nome de um argumento de uma função pública quebra quem a chama por nome.

Custa o mesmo que uma chamada comum. Quando um padrão do meio é omitido, há mais uma chamada: a uma função `'conectar/3'`, gerada ao lado, que preenche os que faltam.

### Fechar o que foi aberto: `defer`

```erlang
copiar(Origem, Destino) ->
    {ok, De} = file:open(Origem, [read, binary]),
    defer file:close(De),
    {ok, Para} = file:open(Destino, [write]),
    defer file:close(Para),
    file:copy(De, Para).
```

O que está no `defer` é feito quando o resto da função termina, com ou sem erro. O último a ser aberto é o primeiro a ser fechado, e o resultado da função não muda.

- **Vale até o fim do trecho em que está.** Dentro de um `case`, é feito no fim daquela cláusula, e não da função. As variáveis criadas depois do `defer` também só valem até ali.
- É uma expressão só. Para mais de uma, use `defer begin ... end`.
- **Não use em um laço de servidor,** como `loop(S) -> defer ..., loop(S)`. O resto nunca termina, e a memória cresce a cada volta.
- Se o processo for morto com `exit(Pid, kill)`, o `defer` não é feito. Arquivos e sockets o Erlang fecha sozinho nesse caso.

### Casamento com `else` e falha antecipada (`#173`)

```erlang
open(File) ->
    {ok, Input} = kutils:open(File) else {error, Why} -> kutils:die(File, Why),
    defer kutils:close(Input),
    read(Input).
```

Para múltiplas cláusulas de falha, use chaves `else { ... }`:

```erlang
load(File) ->
    {ok, Bin} = file:read_file(File) else {
        {error, enoent} -> <<>>;
        {error, Why}    -> error({read_failed, Why})
    },
    parse(Bin).
```

- **Semântica:** seguido de `, Resto`, reduz para `case Expr of Pat -> Resto; ElseClauses end`. Como última expressão do corpo, retorna o próprio valor casado (`case Expr of Pat = Match -> Match; ElseClauses end`).
- **Avaliação única e escopo:** `Expr` é avaliada uma única vez. Variáveis de `Pat` só existem no restante do corpo; variáveis do `else` só existem no ramo `else`. Valores que não casam nem `Pat` nem `else` lançam `{case_clause, Valor}`.
- **Integração com `defer`:** um `defer` declarado antes executa também se o ramo `else` for tomado; um `defer` declarado depois só executa se `Pat` casar.
- **Compatibilidade com `maybe`:** dentro de `maybe ... else ... end`, o `else` no nível de topo continua pertencendo ao `maybe` do Erlang.
- **Erros negativos:** `Pat = Expr else` sem `->` ou `else {}` vazio falham em compilação na linha e coluna do `else`.

### Erros como resultado: `safecall`

```erlang
ler_numero(Texto) safecall -> binary_to_integer(Texto).

ler_numero("12"),      %% {ok, 12}
ler_numero("a")        %% {error, badarg}
```

Uma função com `safecall` devolve sempre `{ok, Valor}` ou `{error, Motivo}`. Se ela já devolver um dos dois, o resultado passa como está. Outros valores são embrulhados: `ok` vira `{ok, ok}`.

- Escreva `safecall` só na primeira cláusula. Vale para todas.
- Um padrão que não casa também vira um erro: `{ok, B} = file:read_file(Nome)` dá `{error, {badmatch, {error, enoent}}}`.
- Se nenhuma cláusula servir aos argumentos, continua sendo uma exceção, porque o engano é de quem chamou.
- **Use onde o erro vem de fora,** como ler um arquivo ou um texto recebido. O lugar do erro no código se perde, e um defeito do programa, como uma função que não existe, também vira `{error, undef}`. No resto, deixe o processo falhar e o supervisor reiniciá-lo.
- **Não use em uma função que responde uma rota do `kylix_flash`.** O `abort` é uma exceção, e deixaria de funcionar. Use nas funções que ela chama.

## 4. Funções depois do valor

`Valor.funcao(Argumentos)` chama uma função com o valor como primeiro argumento. Assim a leitura segue a ordem do que acontece:

```erlang
resumo(Pedidos) ->
    Pedidos
        .filter(P -> P.status === pago)
        .map(P -> P.total)
        .sum()
        .em_reais().            %% em_reais/1, deste módulo
```

Qual função é chamada se decide nesta ordem:

1. **Uma função do próprio módulo**, com esse nome e um argumento a mais.
2. **Um dos módulos de `-use_helper`**, descritos na próxima seção.
3. **As que os tipos do Erlang já têm**, na tabela abaixo.
4. **Nenhuma:** erro de compilação. Um `.trin()` digitado errado não compila.

Para chamar uma função de um módulo qualquer, escreva o módulo: `Texto.string:trim()`, `Lista.lists:keysort(2)`. O valor entra no lugar certo mesmo nas funções de `lists` e `maps` que o esperam por último.

| Tipo | Funções |
| :--- | :--- |
| Lista | `map` `filter` `flatmap` `foreach` `fold(Inicio, F)` `any` `all` `find` `partition` `sort()` `sort(F)` `sort_by(F)` `group_by(F)` `unique` `reverse` `sum` `max` `min` `first` `last` `nth` `take` `drop` `append` `zip` `enumerate` `join(Separador)` `contains` `size` `length` `is_empty` `to_map` `compact` `tally` `chunk(N)` `count(F)` `min_by(F)` `max_by(F)` `to_set` |
| `string()` / binário | Todos os métodos de `kylix_string` (`length`, `byte_size`, `is_empty`, `is_blank`, `char_at`, `contains`, `starts_with`, `ends_with`, `index_of`, `last_index_of`, `matches`, `upper`, `lower`, `capitalize`, `trim*`, `substring`, `replace*`, `split`, `lines`, `words`, `reverse`, `take`, `drop`, `pad_*`, `count`, `normalize`, `to_charlist`, `to_integer`, `to_float`, `to_atom`...) além de `from_json()`, `size` (bytes), `to_list` |
| Mapa | `map` `filter` `foreach` `fold` `keys` `values` `get(Chave)` `get(Chave, Padrao)` `put` `remove` `merge` `with` `without` `has_key` `size` `is_empty` `to_list` |
| Número | `abs` `round` `clamp(Min, Max)` `to_float` `to_binary`; inteiros: `is_even` `is_odd` `times(F)` |
| Tupla | `size` `to_list` |
| Conjunto | `union` `intersect` `diff` `add` `remove` `is_subset` `has_key` `keys` `size` `is_empty` |
| Qualquer um | `tap(F)` `then(F)` `to_json()` |

- `find`, `first` e `last` dão `undefined` quando não há nada.
- `compact` tira `undefined` e `null`, `tally` conta quantas vezes cada valor aparece, e `chunk(N)` divide em partes de `N`.
- `tap(F)` chama `F` com o valor e devolve o próprio valor, o que serve para mostrar algo no meio do caminho. `then(F)` devolve o que `F` devolver: `Pedido.total().then(T -> ~f"R$ {{T:.2f}}")`.
- `to_json` e `from_json` usam o módulo `json` do OTP, e dão o mesmo que `json:encode/1` e `json:decode/1`. Em `.ks`, `"abc"` já é um binário UTF-8 e serializa diretamente como string JSON; `undefined` vira o texto `"undefined"` (o nulo é `null`), e uma tupla é um erro. A única diferença: a marca `'__type__'` de um [tipo seu](#5-seus-tipos--type_helper) não vai para o texto.
- `join` aceita o mesmo que o `~f`: textos, números e átomos. O resultado é um binário.
- Em mapas, a função de `map`, `filter` e `foreach` recebe a chave e o valor: `M.filter((_, V) -> V > 0)`.
- **Um número escrito direto precisa de parênteses:** `(120).clamp(0, 100)`. O Erlang lê `120.c` como um número malformado.
- **Uma função guardada em um mapa** se chama com parênteses: `(P.funcao)(1)`.

### Composição, projeção e exclusão de mapas (`#154`)

Sem operador spread (`...`), você pode compor mapas, projetar ou excluir chaves e sobrescrever campos em uma única expressão `#{...}`, além dos métodos `Mapa.select(Chaves)` e `Mapa.exclude(Chaves)`:

```erlang
Config = #{Options, Tls, Base[ip, prefix], port => 443},
SemSegredo = #{User[~password, ~token], active => true},
Dinamico = #{User.select(Fields), role => admin}.
```

- **Mesclagem rasa da esquerda para a direita:** a última entrada prevalece; todas as expressões são avaliadas uma vez na ordem escrita.
- **Projeção e exclusão:** `Mapa[a, b]` gera `maps:with([a, b], Mapa)`; `Mapa[~a, ~b]` gera `maps:without([a, b], Mapa)`; `Mapa[]` gera `maps:with([], Mapa)` (valida que é mapa e produz `#{}`). Misturar inclusão e exclusão (`~`) no mesmo colchete é erro de compilação.
- **Chaves JSON:** quando o receptor é estaticamente `json()` (conforme `#152`), seletores sem aspas como `Deployment[~status]` e `Deployment.metadata[name, namespace]` usam chaves binárias UTF-8.
- **Resolução entre composição de mapas e conjuntos (`sets` v2):**
  - Presença de `=>` ou seletor `[...]` indica composição de mapa (e é erro se o contexto exigir `sets:set()`).
  - Apenas entradas soltas `#{A, B}`: segue o tipo de retorno esperado (`map()` → composição; `sets:set(...)` → conjunto de mapas); sem tipo esperado, entradas todas comprovadamente `map()`/`json()` fazem composição, entradas não-mapa fazem conjunto (`#{a, b}`), e misturas ambíguas geram erro de compilação pedindo anotação explícita.

### Conjuntos

`#{a, b}` é um conjunto, no formato do módulo `sets` do Erlang:

```erlang
Permissoes = #{admin, editor},
editor in Permissoes,                      %% true
Permissoes.add(auditor).diff(#{admin}),    %% #{editor, auditor}
#{P.cidade || P <- Pessoas}                %% as cidades, sem repetição
```

**Para o Erlang, um conjunto é um mapa com `[]` em cada chave,** e nada distingue um do outro. Por isso `.map`, `.filter` e `.to_list` recebem ou devolvem pares, e `json:encode/1` escreve um objeto. Para ter a lista dos elementos, use `.keys()`. Em um padrão, escreva `#{a := _}`. E `#{?PARES}`, só com macros, continua sendo um mapa.

## 5. Seus tipos: `-type_helper`

Um módulo com `-type_helper(tipo)` diz o que os valores desse tipo sabem fazer. O tipo pode ser do Erlang (`list`, `binary`, `integer`, `map`...) ou seu. Um valor de um tipo seu é um mapa com a chave `'__type__'`, ou um record com esse nome.

```erlang
-module(pedido_helper).
-type_helper(pedido).
-export([novo/2, adicionar/3, subtotal/1, total/1, pagar/1]).

novo(Cliente, Frete) ->
    #{'__type__' => pedido, cliente => Cliente, frete => Frete, itens => [], status => aberto}.

adicionar(Self, Nome, Preco) ->
    Self#{itens => [#{nome => Nome, preco => Preco} | Self.itens]}.

pagar(Self) when Self.status === aberto -> Self#{status => pago}.

subtotal(Self) -> Self.itens.map(I -> I.preco).sum().
total(Self)    -> Self.subtotal() + Self.frete.
```

Quem usa declara quais quer:

```erlang
-module(loja).
-use_helper([pedido_helper]).
-export([exemplo/0]).

exemplo() ->
    Pedido = pedido_helper:novo("Ana", 25.0)
        .adicionar("Teclado", 300.0)
        .adicionar("Mouse", 120.0)
        .pagar(),
    ~f"{{Pedido.cliente}}: R$ {{Pedido.total():.2f}}".     %% <<"Ana: R$ 445.00">>
```

Nada muda de valor no lugar: `adicionar` devolve um pedido novo, e o anterior continua como era. O pedido é um mapa comum, que pode ir em mensagens e ficar em tabelas ETS.

**Vários tipos com a mesma função.** Se `pedido_helper` e `fatura_helper` têm `total/1`, a escolha é feita pelo valor, e uma lista pode misturar os dois:

```erlang
-use_helper([pedido_helper, fatura_helper]).

fechar_mes(Contas) -> Contas.map(C -> C.total()).sum().
```

O Erlang gerado mostra a escolha:

```erlang
'.total'(#{'__type__' := fatura} = S) -> fatura_helper:total(S);
'.total'(#{'__type__' := pedido} = S) -> pedido_helper:total(S).
```

- Se só um tipo tem a função, ela é chamada direto, sem escolha.
- Se dois módulos servem ao mesmo tipo, vale o último da lista. Um módulo seu também pode trocar uma função da tabela acima.
- O arquivo do helper é procurado na pasta do `.ks`, e depois entre os módulos instalados. Passe-o também ao `kylix build`.
- Dentro do próprio helper, o que ele exporta vale só para o tipo dele. As outras funções do módulo valem para qualquer valor.
- `Self.campo` é para mapas. Em um record, use `Self#pedido.campo`.

## 6. Consultas: `from ... select`

Uma consulta é uma compreensão escrita na ordem em que se lê: de onde vêm os dados, quais servem e o que sai.

```erlang
[from P in Pedidos
 where P.status === pago
 let Total = P.subtotal + P.frete
 where Total >= 100
 orderby Total desc, P.cliente
 limit 10
 select #{cliente => P.cliente, total => Total}]
```

| Parte | O que faz |
| :--- | :--- |
| `from X in Lista` | De onde vêm os dados. Pode haver várias: `from P in Ps, C in Cs`. `X` pode ser um padrão, e o que não casar fica de fora |
| `where Condição` | Quais servem |
| `let Nome = Valor` | Dá um nome a um valor |
| `orderby A, B desc` | A ordem. `asc` é o padrão |
| `groupby Chave` | Junta os que têm a mesma chave. Só em `#{from ...}` |
| `offset N`, `limit N` | Pula os primeiros, e quantos ficam |
| `select Valor` | O que sai. É sempre a última parte |

O delimitador e o `select` dizem o que a consulta produz:

```erlang
#{from K => V in Mapa where V > 0 select K => V * 2}              %% um mapa
#{from Node in Nodes select Node."metadata"."name"}               %% um conjunto (sets v2: #{Chave => []})
#{from P in Pedidos groupby P.categoria select P.total}           %% #{livros => [80, 45], ...}
<<from <<C>> in Texto where C != $\s select <<C>>>>               %% um binário
```

Em `#{from ...}`, `select Chave => Valor` ou `select Valor by Chave` (ou `#{from U in Users by U.id}`) gera uma *map comprehension* nativa (em chaves repetidas, prevalece o último valor produzido) e `select Valor` gera um conjunto na representação `sets` v2 (`#{Valor => [] || ...}`), eliminando duplicatas. Com padrões por caminho:

```erlang
Capacity = #{
    from #{"metadata"."name" := Name, "status"."capacity" := All} in Nodes
    select All by Name
}.
```

### Kylix Query (`#155`): `join`, `exists`, `group by ... into`, `having`, `distinct` e operações de conjuntos

As consultas suportam a forma de duas palavras (`order by`, `group by`), deduplicação, junções, subconsultas existenciais, agrupamento com agregações e operações de conjuntos:

```erlang
%% JOINs (join / inner join / left join / right join / full join / cross join) e EXISTS
[from P in Pods
 left join N in Nodes on P.node == N.name
 where not exists (from B in Blocked where B.name == P.name)
 order by P.name asc
 select distinct #{pod => P.name, cpu => N?.cpu ?? 0}]

%% GROUP BY ... INTO, HAVING e agregações de grupo (key, items, count, sum, avg, min, max, first, last, any, all)
[from C in Containers
 group by C.node into G
 having G.sum(X -> X.cpu) >= 7
 order by G.sum(X -> X.cpu) desc
 select #{node => G.key(), cpu => G.sum(X -> X.cpu), cnt => G.count()}]

%% UNION / INTERSECT / EXCEPT (com opcional ALL em listas; precedência SQL: intersect > union/except)
[from X in A select X union all from Y in B select Y]
#{from X in Prod select X.name except from Y in Homolog select Y.name}
Resultado = ListaA union ListaB intersect ListaC.
```

Uma consulta simples vira a compreensão que você escreveria à mão, com o mesmo custo. `orderby` e `groupby` trabalham sobre a lista já pronta. Um `limit` sem `orderby` para a busca quando já tem o que precisa: os 10 primeiros de 100 mil saem em 1 µs.

### Geradores (`for ... yield`) e consultas preguiçosas (`lazy from`) (`#178`)

Geradores nativos e consultas `lazy from` produzem diretamente um *pipeline* de [`kylix_stream`](STREAM.md) com *pull*, *backpressure* e memória limitada (sem alterar as consultas ansiosas `[from ... select ...]`):

```erlang
%% Faixa preguiçosa em memória O(1) — não aloca lista de 1 milhão de elementos
Stream = for N in 1..1000000 do yield N * 2 end,
{ok, [2, 4, 6, 8]} = kylix_stream:to_list(Stream ++ [{take, 4}]),

%% Múltiplos yields por iteração (com suporte a case/if/defer)
Multi = for X in Lista do
    case X > 0 of
        true -> yield X, yield X * 10;
        false -> ok
    end
end,

%% Consulta preguiçosa sobre arquivo, fluxo infinito ou cursor customizado
Erros = lazy from Line in file:lines(Path)
        where Line.contains("ERROR")
        limit 20
        select Line,
{ok, Primeiros20} = kylix_stream:to_list(Erros).
```

- **Integração direta com `kylix_stream`:** aceita listas, faixas (`A..B`, `A..<B` como `{unfold, ...}` O(1)), `file:lines(Path)` (`[{file, Path}, lines]`), qualquer fonte/pipeline de `kylix_stream` (inclusive fluxos infinitos `{unfold, ...}`, `{every, Ms}` e cursores de banco de dados `{Modulo, Args}`).
- **Geradores aninhados / produto cartesiano:** `lazy from X in S1, Y in S2 select {X, Y}` expande cada item de `S1` sob demanda via `{expand, ...}`.
- **Garantia de memória limitada:** `limit N` (`{take, N}`) fecha a fonte assim que `N` itens são entregues. Cláusulas que exigem materialização completa (`orderby`, `groupby`, `join`, `having`, `distinct`) são rejeitadas em compilação em `lazy from` — materialize explicitamente com `kylix_stream:to_list/1` ou use `[from ...]`.
- **Compatibilidade:** os átomos `for`, `yield` e `lazy` continuam funcionando normalmente fora dessas formas.

### Tabelas ETS

### Construção e projeção binária: `binary { ... }` e `.bytes()` (`#179`)

```erlang
%% Montagem de fragmentos (binários, bytes 0..255 e iodata), em ordem esquerda -> direita
Msg = binary { "GET ", Path, " HTTP/1.1\r\n", [<<"Host: ">>, Host, 13, 10] },

%% Projeção sobre bytes de um binário (funde .bytes() diretamente em <<C>> <= P, sem lista intermediária)
show(P, #how{Visible, Tabs}) ->
    binary {
        from C in P.bytes()
        select C === $\t ? (Tabs ? "^I" : "\t") : Visible ? visible(C) : <<C>>
    }.
```

- **Bytes vs pontos de código UTF-8:** `Bin.bytes()` opera sobre bytes (`0..255`); fora de `binary { ... }`, retorna `binary:bin_to_list(Bin)`. Para pontos de código UTF-8, use `.code_points()` ou `[from C in Texto select C]`.
- **Fusão sem alocação intermediária:** `from C in P.bytes()` dentro de `binary { ... }` compila diretamente para o gerador binário nativo `<<C>> <= P` da BEAM.
- **Tipos de fragmento aceitos:** `binary()`, inteiros `0..255` (como 1 byte) e listas `iodata()` (achatadas com `iolist_to_binary/1`). Inteiros fora de `0..255` ou outros termos lançam `{badbin, Valor}`.
- **Compatibilidade:** a sintaxe de bits clássica `<<...>>` e `-proto` continuam intactos para controle em nível de bits.

`ets(Tabela)` consulta uma tabela, sem trazê-la inteira para o processo:

```erlang
[from {Id, P} in ets(pedidos) where Id === Procurado select P]
[from {{Cliente, _}, P} in ets(pedidos) where Cliente === ana andalso P.total > 100 select P]
```

O padrão e as condições simples (uma variável do padrão comparada com um valor ou com outra variável) são resolvidos pela tabela. Quando elas dizem a chave, ou o começo dela, a leitura vai direto ao lugar certo. As outras condições são verificadas depois, sobre o que veio. Com `orelse`, tudo é verificado depois.

## 7. Gramáticas

Em um `.ks`, você pode declarar uma ou mais gramáticas nomeadas com `-grammar(nome, { ... }).` (ou `-grammar_file(nome, "arquivo.kg").`), e também usar repetições limitadas (`{n}`, `{min,max}`, `{min,}`):

```erlang
-module(validacao).
-export([ler_pin/1, validar_pin/1]).

-grammar(pin, {
    code <- <[0-9]{4}> ;
}).

ler_pin(Txt)     -> parse(pin, Txt).   %% {ok, <<"1234">>} | {error, Erro}
validar_pin(Txt) -> match(pin, Txt).   %% ok | {error, Erro} (sem executar ações)
```

O bloco legado `grammar ... end.` continua funcionando para gramáticas anônimas únicas no módulo:

```erlang
-module(conf).

grammar
    conf      <- _ directive* ;
    directive <- name arg* block => directive/3 ;
    block     <- ";" _ => none
               / "{" _ Ds:directive* "}" _ => Ds ;

    name "the name of a directive" <- <[a-z_]+> _ ;
    arg  "an argument"             <- <[^ \t\r\n;{}]+> _ ;
    _                              <- ([ \t\r\n] / "#" [^\n]*)* ;
end.

directive(Nome, Args, none)  -> {Nome, Args};
directive(Nome, Args, Bloco) -> {Nome, Args, Bloco}.
```

`grammar` e `end.` ficam sozinhos na linha, sem espaço antes. As ações dentro do bloco são Erlang comum. Uma gramática grande pode ficar em um arquivo próprio, com `-grammar_file("conf.kg").`, e ser conferida antes de compilar:

```bash
kylix grammar check conf.kg
kylix grammar test conf.kg "server { listen 80; }"
```

## 8. Cabeçalhos binários: `-proto`

Um record em que cada campo tem um tamanho em bits. Serve para ler e escrever protocolos sem repetir a posição dos campos:

```erlang
-proto(pacote, {versao = 1 :: u8(), id :: u32(), marcas = 0 :: u8()}).

ler(<<#pacote{versao = 1, id = Id}/proto, Resto/binary>>) -> {Id, Resto}.
escrever(Id) -> <<#pacote{id = Id}/proto>>.        %% um Id que não cabe em 32 bits é um erro
```

Os tipos, a ordem dos bytes e os protos de outros módulos estão em [PROTO.md](PROTO.md).

## 9. Tipos com condição e conversões: `where`, `is` e `as`

### Tipos de função simplificados (`#174`)

Em `-type`, `-opaque`, `-spec`, `-callback` e `-record`, tipos de função podem ser escritos sem o envoltório `fun((...) -> ...)`:

```erlang
-type where() :: {At :: non_neg_integer(), Length :: non_neg_integer()}.
-type find()  :: (Data: binary, From: non_neg_integer) -> where | nomatch.
-type cb()    :: (path, json) -> term.
-type opt()   :: ((integer) -> ok) | none.
```

- **Equivalência exata:** traduz diretamente para `fun((Data :: binary(), From :: non_neg_integer()) -> where() | nomatch)`, preservando 100% de compatibilidade com Dialyzer, `kylix erl` e a sintaxe antiga `fun((...) -> ...)`.
- **Parâmetros nomeados:** aceita `Nome: Tipo` e `Nome :: Tipo`.
- **Tipos sem parênteses vs átomos literais:** nomes de tipos embutidos (`binary`, `integer`, `non_neg_integer`, `string`, `json`, `term`, etc.), tipos remotos (`mod:tipo`) e tipos 0-ários declarados no módulo (`where`, `path`) são resolvidos como tipos (`where()`). Átomos que não são tipos (`nomatch`, `ok`, `error`, `none`, `undefined`) permanecem átomos literais. Usar um tipo parametrizado sem argumentos (`box` quando existe `-type box(T)`) gera erro de compilação.
- **Precedência de união:** `|` tem precedência menor que o corpo de retorno (`(A: binary) -> where | nomatch` retorna `where() | nomatch`). Para unir um tipo de função com outro tipo, use parênteses: `((integer) -> ok) | none`.

### Enums declarados (`-enum`) e tipos estritos sem `()` (`#180`)

Para eliminar erros silenciosos de digitação em tipos e evitar colisões entre tipos e átomos literais:

```erlang
-enum part_kind { string, int, path }.
-type part :: binary | {part_kind, atom}.
-type resultado :: {ok, part} | {error, 'motivo_externo'} | none.
```

- **`-enum nome { membro1, membro2, ... }.`** declara um conjunto fechado de símbolos e traduz diretamente para `-type nome() :: membro1 | membro2 | ... .` (zero custo em runtime, 100% compatível com Dialyzer e `warn_missing_clauses`). Membros duplicados ou enum vazio falham em compilação.
- **`-type nome :: ...` e `-opaque nome :: ...` (sem `()`):** todo identificador solto em posição de tipo resolve para um tipo (`binary`, `string`, `part`, `part_kind`, `mod:tipo`).
- **Controle de declaração (anti-typo):** em `-type nome :: ...` / `-opaque nome :: ...`, qualquer identificador solto que **não** seja um tipo embutido, um `-type`/`-enum` declarado no módulo nem um átomo universal do prelúdio BEAM (`ok`, `error`, `true`, `false`, `undefined`, `none`, `null`, `eof`, `nomatch`, `infinity`, `normal`, `shutdown`) gera erro de compilação. Para átomos literais externos do OTP, use aspas simples explícitas (`'static'`, `'done'`).
- **Compatibilidade:** a sintaxe clássica `-type nome() :: ...` e arquivos `.erl` permanecem intactos.

```erlang
-type porta() :: u16() where Value in 1..65535.

-spec abrir(porta()) -> ok.
abrir(Porta) -> ...                       %% abrir(0) para na entrada e diz por quê

config(P) when P is porta() -> {ok, P};
config(_) -> {error, porta_invalida}.

Porta = "8080" as porta(),                %% 8080, ou um erro que diz por quê
Voto  = Texto as voto(),                  %% de JSON para o mapa do tipo
Doc   = #{opcao => gatos} as json().      %% "{\"opcao\":\"gatos\"}"
```

Um valor constante errado é avisado ao compilar, e os outros são conferidos na entrada da função. O guia está em [REFINAMENTOS.md](REFINAMENTOS.md).

## Quanto custa

Tempo por elemento ou por chamada, medido em 26/12/2026 com o Kylix 1.0.5 em desenvolvimento:

| | Kylix | Erlang oficial |
| :--- | ---: | ---: |
| `lists:map(F, L)` e `L.map(F)`, com a função em uma variável | 12 ns | 8 ns |
| `L.map(X -> X * 2)`, `[X * 2 \|\| X <- L]` e a consulta `select` | 6 ns | 5 ns |
| `(1..N).map(X -> X * 2).sum()` | 7 ns | 7 ns |
| `L.filter(X -> X rem 3 !== 0).map(X -> X * 2).sum()` | 10 ns | 4 ns |
| o mesmo com `lists:filter/2`, `lists:map/2` e `lists:sum/1` | 24 ns | 9 ns |
| `maps:get(b, M, X)` e `M.b ?? X` | 17 e 20 ns | 5 ns |
| `M#{n += 1}`, com 32 chaves | 32 ns | 72 ns |
| `abs(X)` e `X.abs()` | 9 ns | 5 ns |
| `X in 3..9`, `X in [5, 6, 7]`, `A ? b : c` | igual ao escrito à mão | igual |
| `lists:member(X, L)` e `X in L` | 16 ns | 6 ns |

As medidas de uma chamada incluem 5 ns do próprio laço de teste, nos dois. Com `KYLIX_TARGET=8MB`, `lists:map/2` sobre 100 mil elementos leva 90 ns por elemento: a recursão dela guarda todos eles na pilha, que não cabe na memória. `L.map(X -> ...)` e a compreensão não têm esse custo.

**Cadeias são um laço só.** `.filter(X -> ...).map(Y -> ...)` não monta uma lista por etapa: cada elemento passa por todas as funções antes do seguinte. Em uma lista de 100 mil elementos, `L.map(F).map(G)` com as funções escritas ali é 16 vezes mais rápido do que em duas listas. Se mais de uma das funções tem efeitos (enviar mensagem, gravar, chamar outra função), a cadeia continua em etapas, na ordem escrita.

## O que ficou de fora

| Ideia | Motivo |
| :--- | :--- |
| Macros como as do Elixir | Mudam o que o código significa. Os casos úteis já têm uma forma própria |
| Classes com estado que muda | Quebra o modelo de processos do Erlang. Mapas, `-type_helper` e `gen_server` cobrem o uso |
| `?=` em mapas, "só se a chave faltar" | `case M of #{K := V} -> ...; _ -> ... end` diz o mesmo e custa 31 ns |
| `\|>` com `_` | `Valor.funcao()` já dá a mesma ordem de leitura |
| `#{nome:, idade:}` | Esconde a ligação entre a chave `nome` e a variável `Nome` |
| Nomes com `?` e `!` no fim | São as macros e o envio de mensagens do Erlang |
| `endscope`, em que a função que abre um recurso diz quem o fecha | Quem lê a chamada não vê que algo será fechado. E o tradutor não tem como saber se o recurso ainda será usado, guardado em um processo ou devolvido. O `defer` faz o mesmo à vista. Para arquivos `raw`, a VM do Kylix já fecha sozinha o que ninguém mais usa, mas o Erlang oficial não: o `defer` continua sendo a forma certa |
| Operadores com outro sentido, modelos e apelidos de módulos | Escondem o que é chamado |
| `0 =< X < 10` | `X in 0..<10` |
| `7...9`, sem o último | Um ponto a mais passa despercebido. Use `7..<9` |
| `L[1:5]` | Listas começam em 1 e binários em 0. Use `take`, `drop` e `slice` |
| `with`, e funções sem `()` | Escondem de onde vem um campo, e que há código sendo executado |
| `pub` | O `-export` no começo do módulo mostra tudo que ele oferece |

## Veja também

- [Kylix Typed Properties (`docs/PROPERTIES.md`)](PROPERTIES.md): `getter/1`, `setter/2` e propriedades calculadas (`::`) em mapas e records nativos.
