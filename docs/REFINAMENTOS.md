# Tipos com condição e conversões: `where`, `is` e `as`

Um tipo do Erlang diz de que natureza é um valor. No `.ks`, ele também pode dizer quais valores servem:

```erlang
-type port()       :: u16() where Value in 1..65535.
-type percentage() :: u8()  where Value in 0..100.

-spec listen(port()) -> {ok, socket()}.
listen(Port) -> gen_tcp:listen(Port, []).
```

A assinatura passa a valer de verdade:

- `listen(70000)` é avisado **ao compilar**: `argument 1 of listen/1 is 70000, and that is not port() where Value in 1..65535`;
- um valor que só se conhece durante a execução é conferido **na entrada da função**;
- `X is port()` responde se um valor é do tipo, no corpo e em guardas.

Isto cobre três das quatro partes da [issue 126](https://github.com/evertonagilar/kylix/issues/126). O que falta está [no fim](#o-que-ainda-não-existe).

## Declarar

```erlang
-type privileged_port() :: port() where Value < 1024.                 %% parte de outro tipo
-type even()            :: integer() where Value rem 2 === 0.
-type username()        :: binary() where byte_size(Value) in 3..32.
-type operation()       :: atom() where Value in [add, subtract].
-type non_empty(T)      :: [T] where Value != [].

-type deployment() :: #{min := non_neg_integer(), max := pos_integer(), replicas := non_neg_integer()}
    where Value.min =< Value.max andalso Value.replicas in Value.min..Value.max.
```

`Value` é o valor testado. Ele só existe dentro do predicado: uma variável `Value` do programa é outra.

O predicado aceita o que uma guarda aceita, com as formas curtas do `.ks` (`in`, `===`, `Value.campo`, `is`). Macros sem argumentos também valem. Uma função comum é recusada, com a linha:

```text
rede.ks:7:30: valid/1 is not for a guard, and the predicate of a type has only what a guard has
```

**O tipo base vem primeiro.** Em `1.5 is percentage()` a resposta é `false`, mesmo com `1.5` entre 0 e 100, porque `u8()` é inteiro. **Um predicado que falha é falso:** `hd(Value) === 1` com uma lista vazia não gera erro, só diz que o valor não é do tipo.

O valor não muda. `80` continua sendo o inteiro 80: é igual, tem o mesmo hash e vai para o ETS, para outro nó e para um programa em Erlang do mesmo jeito.

## Testar: `is` e `is not`

```erlang
configure(Port) when Port is port() -> {ok, Port};
configure(_) -> {error, invalid_port}.

Valid = [P || P <- Ports, P is port()],
Text  = Config is deployment() ? "ok" : "erro".
```

O tipo pode ser qualquer um: `X is integer()`, `X is [port()]`, `X is #server{}`, `X is calendar:datetime()`, `X is (atom() | port())`. Uma união precisa dos parênteses. O valor à esquerda é calculado uma vez só.

| Situação | Resposta |
| :--- | :--- |
| Mapa com uma chave que o tipo não tem | `false`, como no Erlang. Para aceitar outras, acrescente `any() => any()` |
| Lista com outro fim, como `[1 \| 2]`, em `[integer()]` | `false` |
| `X is list()` e `X is [any()]` | O mesmo que `is_list(X)`: o fim da lista não é olhado |
| Tipo de função, `fun((A) -> B)` | Só o número de argumentos é conferido |
| Tipo de outro módulo fora do `-export_type` | Erro ao compilar |

**Em uma guarda** só cabe o que o Erlang permite ali. Um tipo que precisa olhar cada elemento, como `[port()]`, é recusado ao compilar. `is not` também é recusado quando o predicado pode falhar, como o `length/1` de uma lista malformada. No corpo os dois funcionam.

## Converter: `as`

```erlang
Port   = "8080" as port().                                    %% 8080
Listen = os:getenv("PORT".to_charlist(), "8080".to_charlist()) as port().
Config = Text as deployment().                                %% de um texto JSON para o mapa do tipo
Time   = {"infinity" as timeout(), "50" as timeout()}.        %% {infinity, 50}
```

`X as tipo()` é o valor convertido, ou o erro `badtype` com o caminho até o que não serviu. Um valor que já é do tipo não muda, e **o resultado é sempre do tipo**, com a condição dele.

`as` junta menos que as contas, como o `is`: `1 + X as port()` converte a soma. Para converter só o `X`, escreva `1 + (X as port())`. Em guardas ele não existe: use `is`.

O que é convertido, sem perder nada pelo caminho:

| Para | De |
| :--- | :--- |
| inteiro | texto (`"80"`, charlist) e número decimal inteiro (`80.0`). `80.5` é erro |
| decimal | texto e inteiro que cabe exato |
| binário | átomo, número e charlist do Erlang. `undefined` e `null` são erro: são a falta de um valor |
| `string()` | binário UTF-8 válido, átomo, número e charlist |
| `charlist()` | `string()`, binário, átomo e número |
| átomo | texto. Só entre os escritos no tipo ou, em `atom()`, entre os que já existem: nenhum é criado |
| mapa | mapa, campo a campo. Uma chave em texto vira o átomo que o tipo pede |
| record | mapa ou record. O campo que falta fica com o valor padrão, se ele for do tipo |
| tupla | tupla, ou lista do mesmo tamanho, porque JSON não tem tuplas |
| lista | lista, elemento a elemento |
| união | a única alternativa que aceita o valor. Se duas dão valores diferentes, é erro, com `ambiguous => true` |

**Um texto só é lido como JSON quando o tipo tem partes** (mapa, lista, tupla ou record), e só no valor todo: um texto dentro do documento continua sendo um texto.

Fora do `as`, nada é convertido. `listen("8080")` continua sendo um erro.

### Conversões do seu tipo

São as funções `from_binary/1`, `from_integer/1`, `from_float/1`, `from_atom/1`, `from_list/1`, `from_map/1` e `from_tuple/1` do módulo que tem a `-type_helper` do tipo:

```erlang
-module(money).
-type_helper(money).
-export([from_binary/1]).
-export_type([money/0]).
-type money() :: {money, Cents :: non_neg_integer()}.

from_binary(Text) ->                                  %% "12.50" as money:money()
    case Text.split(".") of
        [A, <<B:2/binary>>] -> {money, binary_to_integer(A) * 100 + binary_to_integer(B)};
        _ -> {error, not_money}
    end.
```

A função devolve o valor, `{ok, Valor}` ou `{error, Motivo}`. O motivo, ou o erro que ela der, vai em `reason`.

## JSON como tipo: `json()`

`json()` é um binário com um documento JSON válido. Para o Erlang e para o Dialyzer é um `binary()`; um tipo `json()` do seu módulo tem preferência.

```erlang
"{\"a\": 1}" is json()              %% true: o texto todo é lido
#{a => 1} as json()                %% "{\"a\":1}"
"abc" as json()                    %% erro: não é JSON

-spec publish(topic(), json()) -> ok.
publish(Topic, Doc) -> ...

publish(votes, #{vote => cats})    %% o mapa é convertido ali
publish(votes, Text)               %% o texto é conferido na entrada
```

**Um texto nunca é convertido para JSON.** Ele já é um documento ou é um erro. Se dependesse do conteúdo, `"5"` viraria o número 5 e `"abc"` viraria um texto, e quem envia os dados escolheria qual. Para um texto como valor, use `Text.to_json()`.

**A conversão sem `as` só acontece onde se vê, ao compilar, que o valor é um mapa ou uma lista:** escrito na chamada, ou em uma variável que recebeu um na mesma função. Vale para os argumentos de funções do módulo e de outro `.ks` da mesma pasta, e para a última expressão de uma função que devolve `json()`. Nos outros casos, escreva `as json()`.

No Flash, [`Req.json(vote())`](FLASH.md#o-pedido) lê o corpo, converte e responde 400 sozinho, com o campo errado.

## Argumentos de uma `-spec`

Só os argumentos com um tipo que tem `where` ou `json()`, direto ou por dentro, são conferidos. Uma `-spec` comum continua como era: nada muda em um programa que não usa `where`.

```erlang
-record(server, {port = 8080 :: port(), cpu = 80 :: percentage()}).

-spec configure(#server{}) -> ok.
configure(Config) -> ...
```

Um valor errado para a função na entrada, antes de escolher a cláusula:

```erlang
1> configure(#server{port = Port}).       %% com Port = 0
** exception error: {badtype,#{argument => 1,
                               path => [port],
                               type => <<"port() where Value in 1..65535">>,
                               value => 0}}
```

`path` é o caminho até o valor errado: nomes de campos e chaves, e posições em listas e tuplas. No lugar de `value` pode vir `missing => true`, uma chave que falta, ou `unknown => true`, uma que sobra. Com `safecall`, a função devolve `{error, {badtype, ...}}`.

Os valores padrão também podem ficar na assinatura: `Port :: port() ?= 443`. Um padrão constante que não é do tipo é um erro ao compilar. Veja [Valores padrão](SINTAX_SUGAR.md#valores-padrão-).

**Listas são olhadas só na entrada do módulo.** Conferir `[port()]` percorre a lista. Um `json()` também é lido inteiro. Se isso acontecesse a cada chamada, uma função recursiva ficaria quadrática. Por isso a conferência completa fica nas chamadas que vêm de fora; as de dentro do módulo olham só o que não depende do tamanho: que é uma lista, os limites dos números, os campos de um record.

**O resultado é conferido só ao compilar.** Conferir durante a execução tiraria a última chamada do lugar, e um laço passaria a guardar a pilha. Para desenvolver e testar, o modo `full`, abaixo, liga essa conferência.

**Construir não confere.** `#server{port = 0}` com um valor constante gera aviso ao compilar, mas a expressão continua valendo: o Erlang permite montar um record aos poucos. O que garante é a entrada da função, ou um `is`.

## Modos de conferência

A verificação ao compilar está sempre ligada. O que o programa confere enquanto roda tem três modos:

| Modo | Confere | Para |
| :--- | :--- | :--- |
| `full` | argumentos e resultados | desenvolver e testar |
| `on` (padrão) | argumentos | produção |
| `off` | nada das `-spec` | desempenho, em código já testado |

```bash
kylix build --checks off -o servidor servidor.ks     # o programa inteiro
kylix erl --checks full -o build/test src/*.ks       # só traduzir
```

`-checks(off).` em um módulo vale para ele, e vem antes da opção do comando. Assim dá para tirar a conferência só de um módulo muito chamado, ou garantir com `-checks(on)` a de um que recebe dados de fora. As dependências de `-depends` ficam sempre com o modo delas.

`X is T`, `X as T` e `Req.json(T)` não mudam em nenhum modo: são parte do que o programa faz. Por isso, quem valida a entrada com eles pode usar `off` no resto sem abrir uma falha.

O ganho depende do tipo. Uma porta custa 9 ns por chamada; um record com três, 79; uma lista, 2,4 ns por elemento.

## Ao compilar

O verificador de tipos ([TIPOS.md](TIPOS.md)) compara cada constante com o tipo escrito, em argumentos, resultados, campos de records e nos valores padrão deles:

```text
app.ks:12:20: Warning: port of argument 1 of configure/1 is 70000, and that is not port() where Value in 1..65535
app.ks:4:24: Warning: field cpu of the record server is 150, and that is not percentage() where Value in 0..100
```

Um texto escrito no programa também é comparado, com um `where` de guarda (`byte_size(Value) in 3..32`), com as funções puras da biblioteca padrão e com as de um tipo da própria biblioteca do Kylix, como `kylix_db:db_url()`. Uma função do seu programa nunca roda durante a compilação: o tipo dela é conferido na execução.

Só há aviso quando o erro é certo. O que não é constante é conferido na execução. Com `erlc +type_errors` o aviso impede a compilação.

## Com `-proto`

Um campo pode ter um tipo com condição. A largura vem do tipo base, e os bytes não mudam:

```erlang
-type ipv4_version() :: bits(4) where Value === 4.
-proto(ipv4_prefix, {version = 4 :: ipv4_version(), ihl = 5 :: bits(4), length :: u16()}).
```

Ler um pacote **não** garante a condição: `<<#ipv4_prefix{version = V}/proto>>` casa com qualquer valor de 4 bits. Use `V is ipv4_version()`, ou passe o record a uma função cuja `-spec` pede `#ipv4_prefix{}`.

## Quanto custa

Medido em 26/12/2026, por chamada, com 5 ns do laço de teste no Erlang oficial e 27 ns no Kylix:

| | Kylix | Erlang oficial |
| :--- | ---: | ---: |
| `f(Port)` sem conferir | 27 ns | 5 ns |
| com a guarda escrita à mão | 31 ns | 5 ns |
| com `-spec f(port())` | 36 ns | 5 ns |
| `#server{}` com três `port()`: sem e com | 30 e 109 ns | 4 e 4 ns |
| `[port()]`, 1.000 elementos, por elemento: sem e com | 2,4 e 4,8 ns | 0,8 e 1,6 ns |

| `8080 as port()` e `"8080" as port()` | 7 e 40 ns | 5 e 11 ns |
| `X is json()`, com 55 bytes e com 84 KB | 0,14 e 35 µs | 0,29 e 269 µs |
| um mapa de três campos: `json:decode/1` e `Text as pod()` | 1,4 e 2,4 µs | 0,2 e 0,4 µs |

O compilador aproveita a conferência: depois dela, `Port + 1` já sabe que é um inteiro e não testa de novo. A conferência em si não é retirada quando quem chama já provou o valor.

## Como foi feito

Tudo está na tradução do `.ks` ([`lib/kylix_ks.ks`](../lib/kylix_ks.ks), seções dos tipos) e no verificador ([`src/kylix_mid.ks`](../src/kylix_mid.ks), *Constants that a type refuses*). O resultado roda no Erlang/OTP 27 ou mais novo.

1. **O tipo vira uma forma.** Nomes, parâmetros, macros e `u8()` são resolvidos, também os de um `.hrl` e os de outros módulos: do `.ks` ao lado, ou do `.beam`.
2. **O predicado vira uma expressão que nunca falha.** Antes de cada parte que poderia falhar entra o que ela precisa: `element(1, Value) === a` ganha `tuple_size(Value) >= 1`. Sem isso, a negação de uma guarda que falhou não seria verdadeira, e um valor errado passaria.
3. **Da forma saem três coisas.** O tipo do Erlang mais próximo, que o Dialyzer entende (`1..65535`; onde não há um, o tipo base); a expressão para guardas; e, no fim do módulo, as funções `'~is T'/1`, que respondem sim ou não, e `'~type T'/1`, que dizem onde está o erro. Um tipo recursivo vira uma função recursiva.
4. **A função ganha uma cláusula antes das suas**, com a condição invertida: `listen(V@1) when not is_integer(V@1) orelse V@1 < 1 orelse V@1 > 65535 -> error(...)`. As cláusulas do programa ficam como estavam. Se um argumento é uma lista, `f` confere tudo e chama `'f.body'`, para onde vão as chamadas de dentro do módulo.
5. **O predicado vai com o módulo**, no atributo `kylix_type`. É dele que o verificador e os outros módulos leem a condição.

6. **`as` vira a função `'~as T'/1`**, que chama `'~to T'/1`: `{ok, Valor}` ou onde está o erro. Há uma por tipo, feita da mesma forma dos testes. Assim um tipo recursivo também se converte, e o Flash usa a mesma função para responder 400.
7. **O JSON é conferido pela VM**, em `kylix_helper:json/1`, sem criar nenhum valor. No Erlang oficial essa função não existe, e o módulo usa `json:decode/3` com funções que não guardam nada. A resposta é a mesma: os testes comparam as duas com `json:decode/1` em 7.500 documentos alterados ao acaso.

Quem muda um tipo deve recompilar os módulos que o usam, como com um `.hrl`.

`make test-refine` compara 45 tipos com funções de referência sobre 1.600 valores cada, no corpo e em guardas, no Kylix e no Erlang oficial. Confere também os erros, os caminhos e o que é recusado ao compilar.

## Decisões

| Decisão | Motivo |
| :--- | :--- |
| `where` só em `-type` | Dá nome à condição, e o nome aparece no erro |
| Valor simples, sem marca | Uma marca mudaria igualdade, ETS e a conversa com programas em Erlang |
| Só guardas no predicado | Não têm efeito e terminam sempre. Funções comuns ficam para outra issue |
| Só a `-spec` com `where` confere | Uma `-spec` comum do Erlang nunca foi uma promessa durante a execução |
| Conversões são funções da `-type_helper` | Já existia, e uma sintaxe própria para declarar conversões diria o mesmo |
| `json()` é um binário, e não uma lista de partes | Pode ser comparado, guardado e testado com `is`. Juntar as partes custa de 20 a 25% do tempo de montar o documento |
| Sem uma marca de "já conferido" no binário | Era a ideia inicial. Com a conferência na VM a 0,4 ns por byte, não compensa |
| Chave a mais em um mapa não é do tipo | É o sentido do Erlang e do Dialyzer |

## Extensões de refinamento (`#130`)

### Parâmetros de valor (`fixed_binary(N)`)

Tipos refinados aceitam parâmetros inteiros/atômicos estáticos no predicado `where`:

```erlang
-type fixed_binary(N) :: binary() where byte_size(Value) === N.

-spec hash(fixed_binary(32)) -> ok.
hash(_) -> ok.
```

O parâmetro `N` precisa estar vinculado a um valor constante na aplicação do tipo (ex: `fixed_binary(32)`). Variáveis não vinculadas são rejeitadas ao compilar.

### Mapas fechados com até 5 campos opcionais em guardas

Em guardas Erlang (`when X is cfg()`), mapas fechados suportam verificação exata com até **5 campos opcionais** (`=>`). Com 6 ou mais campos opcionais, a verificação continua funcionando normalmente no corpo da função (`X is cfg()`), mas é recusada em guarda para evitar explosão combinatória ($2^N$).

### Funções puras nos predicados `where`

Além de expressões de guarda, predicados `where` aceitam funções verificadas como puras e terminantes:

```erlang
-type email() :: string() where is_valid_email(Value).
-type proj_name() :: string() where Value.starts_with("proj_") andalso byte_size(Value) in 6..32.
-type slug_str() :: string() where match(slug, Value).
```

Política conservadora:
- **Permitidas:** funções puras da biblioteca padrão (`kylix_string`, `string:is_empty/length`, `lists:member/prefix/suffix`, `binary:match`, `maps:is_key/size`, `re:run`), validadores `-grammar` (`match/2,3`) e funções locais/vizinhas não-recursivas cuja análise estática não encontra efeitos colaterais.
- **Rejeitadas ao compilar:** I/O, rede, processo/dicionário (`io:*`, `file:*`, `os:*`, `ets:*`, `put/2`, `receive`, `!`), funções recursivas e chamadas externas não verificáveis.
- **De outro módulo:** a função é a do módulo do tipo, seja quem for que o use, e por isso ele precisa exportá-la. `X is kylix_db:db_url()` chama `kylix_db:valid_db_url/1`.
- **Semântica:** o tipo base é sempre conferido antes; o retorno é testado estritamente com `=:= true`; exceções em runtime resultam em `false` (em `is`) ou `{badtype, ...}` (em `as`/contratos). Predicados com funções comuns são recusados em guardas Erlang (use no corpo).

### Provas estáticas entre expressões (`kylix_mid`)

O verificador de tipos em `src/kylix_mid.ks` propaga intervalos inteiros conservadores para `band` com máscara constante não-negativa, `rem` com divisor constante positivo, `bsr`, `+` e `-`:

```erlang
-spec next_id(u16()) -> u16().
next_id(Id) -> (Id + 1) band 16#FFFF.  %% provado em 0..65535 sem avisos
```

## Veja também

- [Kylix Typed Properties (`docs/PROPERTIES.md`)](PROPERTIES.md): `getter/1`, `setter/2` e propriedades calculadas (`::`) em mapas e records integradas ao pipeline de `as` e `where`.
