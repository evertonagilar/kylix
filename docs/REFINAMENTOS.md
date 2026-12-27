# Tipos com condição: `where`, `is` e `is not`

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

Isto cobre duas das quatro partes da [issue 126](https://github.com/evertonagilar/kylix/issues/126). O que falta está [no fim](#o-que-ainda-não-existe).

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
Text  = Config is deployment() ? ~"ok" : ~"erro".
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

## Argumentos de uma `-spec`

Só os argumentos com um tipo que tem `where`, direto ou por dentro, são conferidos. Uma `-spec` comum continua como era: nada muda em um programa que não usa `where`.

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

**Listas são olhadas só na entrada do módulo.** Conferir `[port()]` percorre a lista. Se isso acontecesse a cada chamada, uma função recursiva ficaria quadrática. Por isso a conferência completa fica nas chamadas que vêm de fora; as de dentro do módulo olham só o que não depende do tamanho: que é uma lista, os limites dos números, os campos de um record.

**O resultado é conferido só ao compilar.** Conferir durante a execução tiraria a última chamada do lugar, e um laço passaria a guardar a pilha. Para os testes de um programa, `-check_results(true).` no módulo liga essa conferência.

**Construir não confere.** `#server{port = 0}` com um valor constante gera aviso ao compilar, mas a expressão continua valendo: o Erlang permite montar um record aos poucos. O que garante é a entrada da função, ou um `is`.

## Ao compilar

O verificador de tipos ([TIPOS.md](TIPOS.md)) compara cada constante com o tipo escrito, em argumentos, resultados, campos de records e nos valores padrão deles:

```text
app.ks:12:20: Warning: port of argument 1 of configure/1 is 70000, and that is not port() where Value in 1..65535
app.ks:4:24: Warning: field cpu of the record server is 150, and that is not percentage() where Value in 0..100
```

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

O compilador aproveita a conferência: depois dela, `Port + 1` já sabe que é um inteiro e não testa de novo. A conferência em si não é retirada quando quem chama já provou o valor.

## Como foi feito

Tudo está na tradução do `.ks` ([`lib/kylix_ks.ks`](../lib/kylix_ks.ks), seções dos tipos) e no verificador ([`src/kylix_mid.ks`](../src/kylix_mid.ks), *Constants that a type refuses*). A VM não mudou, e o resultado roda no Erlang/OTP 27 ou mais novo.

1. **O tipo vira uma forma.** Nomes, parâmetros, macros e `u8()` são resolvidos, também os de um `.hrl` e os de outros módulos: do `.ks` ao lado, ou do `.beam`.
2. **O predicado vira uma expressão que nunca falha.** Antes de cada parte que poderia falhar entra o que ela precisa: `element(1, Value) === a` ganha `tuple_size(Value) >= 1`. Sem isso, a negação de uma guarda que falhou não seria verdadeira, e um valor errado passaria.
3. **Da forma saem três coisas.** O tipo do Erlang mais próximo, que o Dialyzer entende (`1..65535`; onde não há um, o tipo base); a expressão para guardas; e, no fim do módulo, as funções `'~is T'/1`, que respondem sim ou não, e `'~type T'/1`, que dizem onde está o erro. Um tipo recursivo vira uma função recursiva.
4. **A função ganha uma cláusula antes das suas**, com a condição invertida: `listen(V@1) when not is_integer(V@1) orelse V@1 < 1 orelse V@1 > 65535 -> error(...)`. As cláusulas do programa ficam como estavam. Se um argumento é uma lista, `f` confere tudo e chama `'f.body'`, para onde vão as chamadas de dentro do módulo.
5. **O predicado vai com o módulo**, no atributo `kylix_type`. É dele que o verificador e os outros módulos leem a condição.

Quem muda um tipo deve recompilar os módulos que o usam, como com um `.hrl`.

`make test-refine` compara 45 tipos com funções de referência sobre 1.600 valores cada, no corpo e em guardas, no Kylix e no Erlang oficial. Confere também os erros, os caminhos e o que é recusado ao compilar.

## Decisões

| Decisão | Motivo |
| :--- | :--- |
| `where` só em `-type` | Dá nome à condição, e o nome aparece no erro |
| Valor simples, sem marca | Uma marca mudaria igualdade, ETS e a conversa com programas em Erlang |
| Só guardas no predicado | Não têm efeito e terminam sempre. Funções comuns ficam para outra issue |
| Só a `-spec` com `where` confere | Uma `-spec` comum do Erlang nunca foi uma promessa durante a execução |
| Chave a mais em um mapa não é do tipo | É o sentido do Erlang e do Dialyzer |

## O que ainda não existe

1. Conversões com `as` e o tipo `json()`.
2. Argumentos com nome: `connect(Host, Timeout := 1000)`.
3. Parâmetros que são valores (`fixed_binary(32)`), funções comuns no predicado e provas entre expressões, como `(Id + 1) band 16#FFFF` caber em `u16()`.
