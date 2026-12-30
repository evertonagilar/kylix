# Verificação de tipos ao compilar

O compilador do Kylix encontra erros de tipo e laços lentos enquanto compila, sem uma ferramenta à parte. Funciona com `erlc`, `rebar3` e `compile:file/2`, e não muda a sintaxe do Erlang nem o código gerado.

```erlang
-spec somar(integer(), integer()) -> integer().
somar(A, B) -> A + B.

total() -> somar(10, <<"20">>).
```

```text
loja.erl:6:22: Warning: argument 2 of somar/2 expects integer(), but it is binary()
```

As mensagens são em inglês, como as do `erlc`.

## O que é verificado

| Etapa | O que encontra | Origem |
| :--- | :--- | :--- |
| Leitura e `erl_lint` | Sintaxe, variável ou função local inexistente, `-spec` malformada, variável não usada | O próprio OTP |
| Avisos do otimizador | Cláusula que nunca é alcançada, valor construído e não usado, conta que sempre falha | O próprio OTP. O Kylix executa essas etapas só pelos avisos |
| Tipos | A tabela abaixo | `src/kylix_mid.ks`, seção *Type Checking* |
| Desempenho | Laços que ficam lentos quando os dados crescem ([seção própria](#avisos-de-desempenho)) | `src/kylix_mid.ks`, seção *Slow Constructions* |

A etapa de tipos encontra:

| Erro | Exemplo |
| :--- | :--- |
| Argumento de tipo errado | `maps:get(a, [{a, 1}])` |
| Função que não existe em um módulo do OTP | `lists:zip4(A, B, C, D)` |
| Operador com o tipo errado | `<<"a">> ++ "b"` |
| Resultado diferente do que a `-spec` promete | `-spec f() -> binary().` com `f() -> ok.` |
| Padrão que nunca casa | `ok = file:read_file(Nome)` |
| Campo de record com o tipo errado | `#user{name = "Ana"}`, com `name :: binary()` |
| Constante fora da faixa ou da condição do tipo | `f(70000)`, com `-spec f(1..65535)`, ou um tipo com [`where`](REFINAMENTOS.md) |
| Parte de um binário com o tipo errado | `<<(atom_to_list(X))/binary>>` |
| Gerador que não é lista | `[X \|\| X <- {1, 2}]` |
| Fun chamada com outro número de argumentos | `F(1)` depois de `is_function(F, 2)` |

## Quando avisa

**Só há aviso quando os dois tipos não têm nenhum valor em comum.** O que não é conhecido vale `any()` e não gera aviso. Por isso um módulo sem nenhuma `-spec` compila em silêncio, a não ser que o erro seja certo.

Uma `-spec` errada também gera aviso, mesmo que o programa funcione. Nesse caso a correção é na `-spec`.

## Avisos de desempenho

O compilador também aponta construções corretas, mas cujo tempo cresce com o quadrado dos dados: com o dobro dos elementos, o laço leva quatro vezes mais.

```erlang
copiar([H | T], Acc) -> copiar(T, Acc ++ [H]);
copiar([], Acc) -> Acc.
```

```text
loja.erl:4:39: Warning: this '++' copies all of Acc in each turn of the loop: use [X | Acc], and lists:reverse/1 at the end
```

Medido em 25/12/2026, no mesmo computador:

| Elementos | `Acc ++ [H]`, Kylix | `Acc ++ [H]`, Erlang oficial | `[H \| Acc]` e `lists:reverse/1`, Kylix |
| ---: | ---: | ---: | ---: |
| 1.000 | 0,07 ms | 0,77 ms | 0,01 ms |
| 10.000 | 6,8 ms | 74 ms | 0,15 ms |
| 20.000 | 26,7 ms | 346 ms | 0,29 ms |

| O que é apontado | Em vez disso |
| :--- | :--- |
| `Acc ++ X` ou `lists:append(Acc, X)`, em que `Acc` é o acumulador | `[X \| Acc]`, e `lists:reverse/1` no fim. Se `X` é uma lista, `lists:reverse(X, Acc)` |
| `f(T) ++ [H]`, sobre o resultado da própria função | Um acumulador |
| `<<X/binary, Acc/binary>>`, com o acumulador no fim | Guardar as partes em uma lista e chamar `iolist_to_binary/1` no fim. `<<Acc/binary, X/binary>>` é rápido e não gera aviso |
| `length(L)` ou `lists:last(L)`, de uma lista que segue para a próxima volta ou vem de fora do laço | Calcular uma vez antes do laço, manter um contador, ou usar um padrão: `[_ \| _]` em vez de `length(L) > 0` |
| `lists:nth(I, L)`, com `I` variável, nas mesmas condições | Percorrer a própria lista, ou usar uma tupla ou um mapa |

**O que conta como laço:** uma função, ou `fun` com nome, que termina chamando a si mesma; a `fun` passada a `lists:foldl/3`, `lists:map/2`, `maps:fold/3` e semelhantes; e uma *comprehension*.

**O que não gera aviso**, para que cada um mereça atenção:

- Percorrer uma lista escrita no próprio código, que é curta.
- `length/1` em um laço que espera mensagens.
- Uma chamada que só preenche um valor padrão, como `f(L, undefined) -> f(L, length(L))`.
- `lists:member/2`, `lists:keyfind/3` e `--` dentro de um laço. Também percorrem a lista, mas costumam ser usados com listas curtas de propósito.

O compilador não sabe o tamanho dos dados. Em uma lista que nunca passa de dez elementos, a construção apontada é aceitável. Para desligar, use `nowarn_performance` no módulo ou no projeto, ou `-dialyzer({nowarn_function, f/1})` na função.

## Casos que faltam

Com a opção `warn_missing_clauses`, o compilador diz quais formas do valor nenhuma cláusula aceita. É o `-Wincomplete-patterns` do Haskell.

```erlang
-spec f(start | stop | {send, binary()}) -> ok.
f(start) -> ok;
f({send, _}) -> ok.
```

```text
loja.erl:4:1: Warning: no clause for 'stop'
```

- As formas são as que um padrão distingue: cada átomo, cada tupla por tamanho e primeiro elemento, `[]`, lista com elementos, binário, inteiro, float e mapa. Uma forma só é apontada se **nenhuma** cláusula pode aceitá-la, considerando também as guardas.
- O tipo tem de ser conhecido: em uma função, só com `-spec`; em um `case`, pelo tipo da expressão.
- Uma cláusula sozinha não gera aviso: é uma afirmação, como em `ok = f()`.
- O aviso não faz a compilação falhar, nem com `type_errors`.

**Por que não vem ligada.** Em Erlang é normal deixar um caso inesperado encerrar o processo. Em 26/12/2026, os módulos do `stdlib` e do `compiler` do OTP deram 115 avisos, quase todos desse tipo. O código do próprio Kylix deu 5, nenhum deles um defeito. Ela é útil em um módulo que precisa tratar todas as mensagens ou comandos de um tipo: ligue só nele, com `-compile(warn_missing_clauses).`

## Opções

Valem na linha de comando (`erlc +type_errors`), no `erl_opts` do `rebar3` e em `-compile(...)`.

| Opção | Efeito |
| :--- | :--- |
| *(nenhuma)* | Erros de tipo saem como avisos |
| `type_errors` | Erros de tipo fazem a compilação falhar. É a recomendada para projetos novos |
| `nowarn_types` | Desliga a etapa de tipos |
| `nowarn_performance` | Desliga os avisos de desempenho |
| `warn_missing_clauses` | Liga os avisos de [casos que faltam](#casos-que-faltam) |
| `nowarn_core` | Desliga os avisos do otimizador |
| `warnings_as_errors` | Igual ao oficial. **Não conta os avisos de tipo nem os de desempenho**, para que um projeto que já a usa não deixe de compilar por causa do Kylix |
| `type_debug` | Um defeito do verificador interrompe a compilação, em vez de ser ignorado. Para quem trabalha nele |

Um aviso de desempenho nunca faz a compilação falhar, nem com `type_errors`: o programa está certo.

`-dialyzer({nowarn_function, f/1})` silencia a função aqui também. Chamadas protegidas por `erlang:function_exported/3` não geram o aviso de função inexistente.

Quando o otimizador e os tipos encontram o mesmo erro na mesma linha, sai só o aviso do otimizador. Com `type_errors` saem os dois.

## Como funciona

1. `compile.erl`, do OTP, lê o arquivo e executa o `erl_lint`. Depois chama `kylix_beam:warnings/2`.
2. `kylix_mid:type_warnings/2` recebe o programa já lido, com `-spec`, `-type` e a coluna de cada expressão.
3. Cada função é examinada uma vez. Os argumentos começam com o tipo da `-spec`, ou `any()`. Padrões e guardas estreitam os tipos em cada cláusula, e o que uma cláusula já aceitou sai das seguintes.
4. O tipo do resultado vale para quem chama a função, mesmo sem `-spec`.

**A álgebra de tipos é a do Dialyzer** (`erl_types` e `erl_bif_types`, do OTP). Ela já conhece as BIFs e representa todos os tipos do Erlang, então o Kylix não tem uma segunda versão para manter.

**Funções de outros módulos.** Na inferência da sintaxe `.ks`, `types_in/1` procura primeiro o fonte irmão (`.ks`, depois `.erl`), depois o bloco `KSpc` e, por fim, `abstract_code` do `.beam`. `KSpc` contém as `-spec` exportadas, tipos, records, `kylix_type`, helpers, origem e hash da interface; é metadado de compilação e não afeta a execução. Assim, módulos `.ks` compilados sem `debug_info` ainda propagam seus contratos. Sem `KSpc` nem `abstract_code`, a chamada permanece desconhecida (`any()`), sem inventar um tipo.

**Tipagem obrigatória em `.ks`.** Em todo módulo `.ks`, sem flags ou diretivas, toda função nomeada (pública ou privada) exige `-spec`; `any()` e `term()` diretos em `-spec`, `-type`, `-opaque` e `-record` são recusados (polimorfismo paramétrico como `when T :: term()` é preservado); tipos vagos sem forma (`list()`, `map()`, `tuple()`) emitem aviso; e `-compile(type_errors).` é ativado automaticamente. A diretiva antiga `-strict_types(on/off).` e a flag `--strict-types` foram removidas e são rejeitadas com erro de migração. Arquivos `.erl` permanecem Erlang puro e não são afetados.

**Tipos recursivos.** Um tipo que contém a si mesmo é aberto até 6 níveis. Só isso não basta: a árvore do próprio compilador tem dezenas de formas, várias com mais de uma expressão dentro, e a cada nível o tamanho se multiplica por todas elas. Por isso há também um limite de tamanho, de 5000 palavras por tipo (`fit/2`). O tipo que passa dele perde os níveis mais fundos, que viram `any()`. Isso pode esconder um erro muito fundo, mas não cria avisos falsos. Antes do limite, compilar `kylix_front.ks` com as suas `-spec` não terminava; com ele, a verificação custa 0,4 s.

**Desempenho.** Esta parte não usa tipos: olha só a forma do código. `tails/2` lista as expressões que podem ser a última de cada cláusula, junto com o que é calculado antes delas. Se a última é uma chamada à própria função, cada argumento é comparado com o padrão que ocupa a mesma posição. Ela funciona sem o Dialyzer instalado. Ler e examinar os 562 arquivos do RabbitMQ leva cerca de 1 s, com seis processos no Erlang oficial.

**Custo.** Em 10 módulos da `stdlib`, 2,9 s sem avisos, 3,3 s com os tipos e 5,1 s com tudo. Quem compila sem pedir avisos, como um programa que gera código durante a execução, não paga nada. Os blocos `KSpc` e o Dialyzer aumentaram a árvore do OTP de 56 para 59 MB.

## O que já encontrou

Medido em 25/12/2026, sobre código que não foi escrito para o Kylix:

| Código | Arquivos | Tipos | Desempenho |
| :--- | ---: | ---: | ---: |
| OTP 29 | 931 | cerca de 270 | 125 |
| RabbitMQ 4.4.2 e dependências | 562 | 92 | 61 |
| CouchDB 3.5.4 e dependências | 547 | 82 | 14 |

A maior parte dos avisos de tipo são `-spec` que não descrevem o que a função faz. Alguns são defeitos do programa:

- **CouchDB, `mem3_util.erl`:** quando a espera por uma réplica vence, chama `demonitor(Pid, [flush])` com o pid, e não com a referência. A chamada falha, e o processo não é encerrado.
- **RabbitMQ, `rabbit_file.erl`:** `filename_as_a_directory/1` compara a última letra do nome com o texto `"/"`. Nunca é igual, e uma barra a mais é sempre acrescentada.

O único aviso indevido que a revisão encontrou, o de `function_exported/3`, foi corrigido. A revisão do OTP foi por amostra.

Os avisos de desempenho foram lidos um a um, e quase todos apontam uma repetição real, em geral sobre listas curtas. Alguns podem pesar com muitos dados:

- **OTP, `ssh_sftp.erl`:** a listagem de um diretório remoto copia tudo o que já recebeu a cada resposta do servidor.
- **CouchDB, `couch_httpd_multipart.erl`:** para cada réplica que espera um anexo, percorre a lista de partes duas vezes.
- **RabbitMQ, `rabbit_fifo.erl`:** quando um nó cai, as ações de cada processo dele são somadas com `Acc ++ X`.
- **Kylix, `kylix_front.ks`:** textos escritos em sequência (`"a" "b"`) eram juntados assim. Foi corrigido.

Um aviso indevido conhecido ficou: em `snmpa_mib_data_tttn.erl`, a função completa a lista e chama a si mesma uma única vez.

## Limites

- **Desempenho.** Só laços dentro de uma função. Duas funções que se chamam em círculo, ou um acumulador dentro de um record, não são examinados.
- **Mensagens.** O que chega em um `receive` é `any()`.
- **Chamadas dinâmicas.** `apply/3` e `M:F()` com nomes variáveis não são verificadas.
- **Recursão.** Uma função sem `-spec` que chama a si mesma vale `any()` nessa chamada. O Dialyzer repete a análise até o tipo estabilizar, e por isso encontra erros que dependem de várias funções sem `-spec`.
- **Tipos amplos demais.** Se a `-spec` diz `integer() | atom()` e só `integer()` serve, não há aviso, porque existe um valor em comum.

## Dialyzer e Typer

Os dois comandos estão em `build/otp/bin` e dão a mesma saída que os oficiais. Há um cuidado: o Dialyzer precisa do fonte guardado nos `.beam`, e os do OTP do Kylix não o levam, para ocupar menos espaço. O PLT precisa ser criado a partir dos `.beam` de um Erlang oficial:

```bash
dialyzer --build_plt --output_plt otp.plt -r /usr/local/lib/erlang/lib/{erts,kernel,stdlib}-*/ebin
dialyzer --no_check_plt --plt otp.plt meu.beam
```

Criar o PLT só do `erts` usa cerca de 80 MB. Com os 128 MB que o `dialyzer` tem por padrão leva 9 s; com 8 MB termina com o mesmo resultado, mas leva 138 s.

## Testes

`make test-types` compara linha, coluna e texto de cada tipo de aviso, confirma que código correto não gera nenhum e verifica as opções. Com `OTHER=` apontando para um `erl` oficial, exige também que os avisos do `erlc` e a saída do Dialyzer e do Typer sejam iguais aos de lá.

## Próximos passos

- **Código mais rápido: medido, e não compensa hoje.** Onde o tipo é certo, a VM não precisaria testá-lo de novo. Em 25/12/2026, um laço que atualiza um record foi montado com e sem o teste do record: 16,6 ns por volta nos dois casos. Os testes de tipo são 1 de cada 7 operações nesse laço, e o processador os adianta sem custo visível. A ideia volta a valer se um dia o Kylix gerar código de máquina.
