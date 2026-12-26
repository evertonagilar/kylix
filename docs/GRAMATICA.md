# Gramáticas e templates

O Kylix traz dois módulos para quem precisa ler uma linguagem ou montar textos: `kylix_grammar` e `kylix_template`. Eles ficam em [`lib/`](../lib), fora do compilador e da VM, e formam a aplicação `kylix`, que já vem instalada. Os fontes são `.ks`, que viram Erlang comum, e por isso também funcionam no Erlang oficial.

## Uma gramática em um módulo

```erlang
-module(conf).
-compile({parse_transform, kylix_grammar}).
-grammar("""
conf      <- _ Ds:directive* => Ds ;
directive <- N:name As:arg* B:(";" _ => none / "{" _ Ds:directive* "}" _ => Ds) => node(N, As, B) ;

name "the name of a directive" <- <[a-z_]+> _ ;
arg "an argument"              <- <[^ \t\r\n;{}]+> _ ;
_                              <- ([ \t\r\n] / "#" [^\n]*)* ;
""").

node(N, As, none) -> {N, As};
node(N, As, Block) -> {N, As, Block}.
```

O módulo ganha e exporta duas funções:

- `conf:parse(Texto)` começa pela primeira regra.
- `conf:parse(Regra, Texto)` começa pela regra indicada.

As duas devolvem `{ok, Valor}` ou `{error, Erro}`. O texto tem de ser lido até o fim.

```erlang
1> conf:parse("server { listen 80; }").
{ok,[{<<"server">>,[],[{<<"listen">>,[<<"80">>]}]}]}
```

As ações são expressões Erlang e chamam as funções do próprio módulo. Um erro na gramática ou em uma ação aparece na compilação, com a linha do arquivo.

**Em um `.ks`**, escreva `grammar` em uma linha, as regras, e `end.` em outra. Não são precisos as aspas nem o `-compile`. As ações continuam sendo Erlang comum.

**Em um arquivo próprio**, use `-grammar_file("conf.kg").` no lugar de `-grammar`. O caminho é relativo ao do fonte, e os erros mostram o nome e a linha do `.kg`. Dois comandos ajudam enquanto ela é escrita:

```bash
kylix grammar check conf.kg                          # está bem escrita?
kylix grammar test conf.kg "server { listen 80; }"   # o que ela lê, sem as ações
```

O `check` não vê as funções chamadas pelas ações, que estão no módulo. O `test` aceita no fim o nome da regra por onde começar.

## Sintaxe

Uma regra é `nome <- expressão ;`. O nome começa com letra minúscula ou `_`. `%` inicia um comentário.

| Escrita | Significado | Valor |
|---|---|---|
| `"texto"` ou `'texto'` | esse texto | o binário |
| `[a-z_]`, `[^;]` | um caractere da lista, ou fora dela | o código do caractere |
| `.` | um byte qualquer | o byte |
| `regra` | o que a regra diz | o valor da regra |
| `A B` | um depois do outro | veja abaixo |
| `A / B` | `A`; se não servir, `B` | o da que serviu |
| `A*`, `A+` | repetição, zero ou uma vez no mínimo | lista |
| `A?` | opcional | o valor, ou `undefined` |
| `!A`, `&A` | exige que `A` não venha, ou que venha, sem consumir nada | nenhum |
| `<A>` | o texto lido por `A` | binário, sem cópia se for longo |
| `(A)` | agrupa | o de `A` |
| `@` | marca o lugar, para erros posteriores | uma marca |
| `Nome:A` | dá um nome ao valor, para a ação | |
| `=> Erlang` | a ação: calcula o valor da alternativa | o resultado |
| `=> funcao/2` | chama a função com as partes que têm valor, na ordem | o resultado |

- **Sem ação**, uma sequência vale a lista das partes com valor. Textos fixos, `!`, `&` e regras com nome começado por `_` ficam de fora. Se sobrar uma parte só, o valor é o dela.
- **`=> funcao/N`** recebe o que a sequência valeria sem ação, uma parte em cada argumento. `<- name arg* block => directive/3` equivale a `<- A:name B:arg* C:block => directive(A, B, C)`. Se o número não bater, é erro de compilação.
- **A escolha é ordenada.** Vale a primeira alternativa que servir, então a mais longa vem antes: `"<=" / "<"`.
- **A ação termina** no primeiro `;`, `/` ou `)` em que a expressão está completa. Uma divisão precisa de parênteses: `=> (A / 2)`.
- **Escapes** nos textos e nas listas: `\n`, `\r`, `\t`, `\0`, `\xHH`, e `\` antes de qualquer outro caractere.
- **UTF-8.** `.` e `[^x]` leem bytes, o que serve bem dentro de `<...>`. Uma lista com caracteres fora do ASCII, como `[é€]`, lê caracteres inteiros.

O compilador da gramática recusa o que nunca funcionaria: regra que não existe ou está repetida, regra que chama a si mesma antes de ler algo (recursão à esquerda) e repetição de algo que pode ser vazio.

## Erros

```erlang
2> {error, E} = conf:parse("server {\n  listen 80\n}").
3> io:put_chars(kylix_grammar:format("kproxy.conf", E)).
kproxy.conf:3:1: expected an argument, ";" or "{", found "}"
    }
    ^
```

O erro é um mapa com `line`, `column`, `message`, `source` (a linha do texto), `expected` e `found`. Ele aponta o lugar mais distante a que a leitura chegou, que quase sempre é onde está o engano.

**Dê nome às regras.** O texto depois do nome, como em `name "the name of a directive"`, entra na mensagem no lugar das partes da regra. As regras com nome começado por `_` nunca aparecem.

**Erros que só o programa conhece**, como uma diretiva que não existe, usam o mesmo formato. Guarde a marca do `@` na ação e chame `error_at`:

```erlang
%% directive <- At:@ N:name ...  => {At, N, ...}
kylix_grammar:error_at(Texto, At, ["unknown directive ", N])
```

**Custo.** O leitor não anota nada enquanto lê. Se ele falhar, a gramática é percorrida outra vez, devagar, só para explicar o erro.

## Gramática em tempo de execução

```erlang
ok = kylix_grammar:load(calc, "soma <- A:num \"+\" B:num => A + B ; num <- N:<[0-9]+> => binary_to_integer(N) ;").
{ok, 5} = calc:parse("2+3").
```

- `load(Módulo, Texto)` cria e carrega o módulo. `compile(Módulo, Texto)` só devolve o `.beam`.
- Um erro vem como `{error, [{Linha, Mensagem}]}`.
- O nome do módulo é um átomo, que nunca é liberado. Use nomes fixos.
- As ações são código Erlang. Não carregue gramáticas de quem você não confia.

## Templates

```erlang
{ok, T} = kylix_template:render("Olá {{Name}}, {{length(Items)}} itens", #{name => "Ana", items => [1, 2]}).
```

- **`{{Expressão}}`** aceita qualquer expressão Erlang. A variável `Name` é a chave `name` do mapa. Falta de valor ou erro de sintaxe volta como `{error, Erro}`, com o lugar. Chaves e textos dentro da expressão podem ter `}}`, como em `{{map_get(a, #{a => #{b => 1}})}}`.
- **`render/2`** serve para um texto usado uma vez. Não cria módulo.
- **`prepare(Texto)`** lê o texto uma vez e devolve `{ok, Fun}`. `Fun(Valores)` devolve o mesmo que `render/2`. Não cria módulo nem precisa do compilador, o que serve a programas pequenos.
- **`load(Módulo, Texto)`** cria um módulo com `render(Valores)`, para um texto usado muitas vezes.
- O resultado é `iodata`, e nada é escapado para HTML. Para escapar cada valor, passe `html` como último argumento: `render(Texto, Valores, html)`, e o mesmo em `prepare`, `compile` e `load`. `{safe, Valor}` entra como está.

Para textos com `$nome` ou `${nome}`, como os do nginx:

```erlang
{ok, F} = kylix_template:vars("http://$host$uri", [<<"host">>, <<"uri">>]).
F(#{<<"host">> => <<"a.b">>, <<"uri">> => <<"/x">>}).
```

A lista diz quais nomes existem, e um nome fora dela é erro na criação, e não durante o uso. `$$` é um `$`.

## Desempenho

Medido em um processo, com arquivos de 1,5 a 2 MB, em MB/s:

| | Kylix | Erlang oficial |
|---|---|---|
| gramática de um subconjunto do `nginx.conf` | 15,5 | 21,4 |
| gramática de JSON | 6,5 | 9,6 |

`kylix_grammar_test:speed()` repete a medida. `make test-grammar` testa as bibliotecas no Kylix e no Erlang oficial, e compara a gramática de JSON com o módulo `json` do OTP em milhares de textos com defeitos.
