# A linguagem `.ks`

Um arquivo `.ks` é Erlang com formas mais curtas de escrever. Antes de compilar, o Kylix o traduz para Erlang comum, que também roda no Erlang/OTP 27 ou mais novo, sem nada do Kylix instalado. Para ver o resultado, use `kylix erl arquivo.ks`.

Quatro regras valem para tudo que está aqui:

1. **O `.erl` continua Erlang puro.** Só o `.ks` tem estas formas, e os dois tipos de arquivo podem estar no mesmo programa.
2. **Todo Erlang vale em um `.ks`.** Dá para renomear um `.erl` e mudar aos poucos.
3. **As linhas não mudam.** Um erro de compilação ou um rastro de pilha aponta para a linha do `.ks`.
4. **Você só usa o que quiser.** O que não for usado não entra no programa.

| Forma | Vira |
| :--- | :--- |
| `~f"Olá, {{Nome}}!"`, `~h"<b>{{Nome}}</b>"` | um binário, com os valores convertidos |
| `A != B`, `A !== B`, `A === B` | `A =/= B`, `A =/= B`, `A =:= B` |
| `P.nome`, `Json."nome"` | `map_get(nome, P)`, `map_get(<<"nome"/utf8>>, Json)` |
| `P?.cidade`, `P.porta ?? 8080` | `undefined` se não houver; um valor padrão |
| `f(X -> X * 2)` | `f(fun(X) -> X * 2 end)` |
| `Lista.map(F).sum()` | `lists:sum(lists:map(F, Lista))` |
| `[from X in L where X > 0 select X]` | `[X \|\| X <- L, X > 0]` |
| `grammar ... end.` | `-grammar("""...""")` |

Os textos `~f` e `~h`, com os formatos como `{{Preco:.2f}}`, estão em [ARQUITETURA.md](ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang).

## 1. Comparações

`===` é "exatamente igual", `!==` e `!=` são "diferente". Eles comparam também o tipo: `1 != 1.0` é verdadeiro. O `==` e o `/=` do Erlang, que tratam `1` e `1.0` como iguais, continuam existindo.

```erlang
pode_entrar(U) when U.ativo andalso U.papel != visitante -> U.tentativas < 5;
pode_entrar(_) -> false.
```

`&&`, `||` e `<=` não foram incluídos, porque já têm outro significado em Erlang. Use `andalso`, `orelse` e `=<`.

## 2. Campos de mapas

```erlang
Cidade = Pessoa.endereco.cidade,        %% chaves que são átomos
Nome   = Json."user"."name",            %% chaves que são textos, como as de json:decode/1
Porta  = Config.porta ?? 8080,          %% o padrão, se faltar
Rua    = Pessoa?.endereco?.rua ?? ~"?"  %% nem o endereço precisa existir
```

- **`.campo`** exige que a chave exista. Sem ela, o erro é `{badkey, campo}`. É aceito em guardas.
- **`?.campo`** dá `undefined` se a chave faltar, ou se o que vem antes for `undefined` ou `null`. Se o que vem antes não for um mapa, continua sendo um erro.
- **`A ?? B`** dá `B` quando `A` é `undefined`, `null` ou um campo que falta. `null` conta porque é assim que o JSON escreve a ausência.
- **`??` une só os dois valores ao lado dele:** `P.frete ?? 0 + 10` é `(P.frete ?? 0) + 10`.
- **`B` só é calculado se for preciso.** `P.id ?? error(sem_id)` funciona.
- **`?.` e `??` não valem em guardas**, porque viram chamadas de função.

O campo pode vir depois de qualquer valor: `buscar(Id).nome`, `(Lista ++ Outra).size()`.

## 3. Funções curtas

Dentro de `( )`, `[ ]` ou `{ }`, uma variável seguida de `->` começa uma função:

```erlang
lists:map(X -> X * 2, Numeros)
lists:foldl((X, Soma) -> X + Soma, 0, Numeros)
lists:map({Nome, _} -> Nome, Pares)
Dobro = (X -> X * 2)
```

O corpo é uma expressão só, até a próxima vírgula. Para mais de uma, ou várias cláusulas, use o `fun ... end` de sempre.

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
| Lista | `map` `filter` `flatmap` `foreach` `fold(Inicio, F)` `any` `all` `find` `partition` `sort()` `sort(F)` `sort_by(F)` `group_by(F)` `unique` `reverse` `sum` `max` `min` `first` `last` `nth` `take` `drop` `append` `zip` `enumerate` `join(Separador)` `contains` `size` `length` `is_empty` `to_map` |
| Texto (binário ou lista) | `trim` `uppercase` `lowercase` `split(Separador)` `replace(De, Para)` `starts_with` `ends_with` `slice` `to_integer` `to_binary` |
| Só binário | `contains` `to_float` `to_list` `size` (bytes) `length` (caracteres) `is_empty` |
| Mapa | `map` `filter` `foreach` `fold` `keys` `values` `get(Chave)` `get(Chave, Padrao)` `put` `remove` `merge` `with` `without` `has_key` `size` `is_empty` `to_list` |
| Número | `abs` `round` `clamp(Min, Max)` `to_float` `to_binary`; inteiros: `is_even` `is_odd` `times(F)` |
| Tupla | `size` `to_list` |

- `find`, `first` e `last` dão `undefined` quando não há nada.
- `join` aceita o mesmo que o `~f`: textos, números e átomos. O resultado é um binário.
- Em mapas, a função de `map`, `filter` e `foreach` recebe a chave e o valor: `M.filter((_, V) -> V > 0)`.
- **Um número escrito direto precisa de parênteses:** `(120).clamp(0, 100)`. O Erlang lê `120.c` como um número malformado.
- **Uma função guardada em um mapa** se chama com parênteses: `(P.funcao)(1)`.
- Um texto entre aspas é uma lista para o Erlang. `"abc".size()` funciona, mas `"abc".contains("b")` procura um elemento da lista. Prefira `~"abc"`.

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
    Pedido = pedido_helper:novo(~"Ana", 25.0)
        .adicionar(~"Teclado", 300.0)
        .adicionar(~"Mouse", 120.0)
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

O delimitador diz o que a consulta produz:

```erlang
#{from K => V in Mapa where V > 0 select K => V * 2}              %% um mapa
#{from P in Pedidos groupby P.categoria select P.total}           %% #{livros => [80, 45], ...}
<<from <<C>> in Texto where C != $\s select <<C>>>>               %% um binário
```

Uma consulta simples vira a compreensão que você escreveria à mão, com o mesmo custo. `orderby`, `groupby`, `limit` e `offset` trabalham sobre a lista já pronta.

### Tabelas ETS

`ets(Tabela)` consulta uma tabela, sem trazê-la inteira para o processo:

```erlang
[from {Id, P} in ets(pedidos) where Id === Procurado select P]
[from {{Cliente, _}, P} in ets(pedidos) where Cliente === ana andalso P.total > 100 select P]
```

O padrão e as condições simples (uma variável do padrão comparada com um valor ou com outra variável) são resolvidos pela tabela. Quando elas dizem a chave, ou o começo dela, a leitura vai direto ao lugar certo. As outras condições são verificadas depois, sobre o que veio. Com `orelse`, tudo é verificado depois.

## 7. Gramáticas

O bloco `grammar ... end.` põe um leitor no módulo, sem aspas nem `-compile`. A sintaxe das regras está em [GRAMATICA.md](GRAMATICA.md).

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

## Quanto custa

Tempo por elemento, medido em 25/12/2026:

| | Kylix | Erlang oficial |
| :--- | ---: | ---: |
| `lists:map(F, L)` e `L.map(F)` | igual | igual |
| `[X * 2 \|\| X <- L]` | 16 ns | 8 ns |
| `[from X in L select X * 2]`, em uma linha | 15 ns | 8 ns |
| a mesma, em várias linhas | 33 ns | 7 ns |
| `maps:get(b, M, X)` | 37 ns | 8 ns |
| `M.b ?? X` | 43 ns | 9 ns |
| `abs(X)` e `X.abs()` | 45 e 60 ns | 11 e 9 ns |
