# Listas por tabela

Estado: **implementado**, no módulo `list` de [kylix_vm.rs](../vm/kylix_vm.rs). As medições são de 24/12/2026.

## Objetivo

Listas que ocupam menos memória que as do Erlang, sem coletor de lixo e com poucas escritas em contadores. O programa Erlang não percebe diferença.

## A ideia

Uma lista é uma corrente de **pedaços** de até 256 bytes. Cada pedaço tem uma linha numa tabela, com o contador de referências e o endereço dos dados.

- **O valor** de uma lista tem 8 bytes: a linha do pedaço e quantos elementos dele faltam. `tl` subtrai 1 e não aloca nada.
- **Os elementos** ficam do último para o primeiro. Pôr um na frente é escrever na próxima posição livre.
- **A cauda** do pedaço aponta para o pedaço seguinte, ou é `[]`. Em `[a | b]`, ela é o `b`.
- **Só a linha sabe o endereço.** Por isso a VM pode mover os dados sem procurar quem os usa.

## O tamanho de um pedaço

| Pedaço | Quando | Memória além da linha de 16 bytes |
|---|---|---|
| Na linha | 1 termo, ou texto de até 8 letras, sem cauda | Nenhuma |
| Exato | Lista pronta, ou que cresce devagar | A cauda e os elementos, de 16 em 16 bytes |
| Com folga | Lista que cresce depressa | 64 bytes e depois 256 |

- **Texto** é o pedaço em que todo elemento vai de 0 a 255, com 1 byte cada. Cabem 248.
- **Outros elementos** ocupam 8 bytes, e cabem 31. O tipo fica nos 4 bits mais altos. Floats e inteiros com mais de 60 bits vão para um bloco próprio de 16 bytes.

## O tempo decide

- **Crescer.** Se o pedaço enche na mesma vez de um processo em que ganhou seu tamanho, ou na seguinte, recebe folga. Se demora mais, recebe o tamanho exato.
- **Apertar.** Uma vez por segundo, a VM olha pelo menos um quarto da tabela. O pedaço que parou de crescer passa ao tamanho exato.
- **Mover.** Na mesma passada, os blocos que restam em páginas com menos da metade em uso mudam de página, e as páginas vazias voltam aos pools. A função `memory::sparse` diz quais são.

Isso não é um GC: nada é procurado para saber se está vivo. O contador já diz.

## Quem pode alterar

- **Um só dono.** `[H | T]` retira o elemento sem mexer no contador dele, e `[X | T]` escreve no mesmo pedaço.
- **Vários donos.** `[X | T]` ainda escreve no mesmo pedaço se `T` termina na posição livre e `X` é um número, um átomo ou outro valor sem contador. Os outros donos não veem o que está depois dos elementos deles. Nos demais casos, `X` ganha um pedaço novo com `T` na cauda.

## Concatenação

`A ++ B` percorre os pedaços de A, não os elementos:

- Os que só A usa ficam onde estão, e apenas o último muda: recebe os elementos de um B pequeno, ou B como cauda.
- Os que outros também usam são copiados inteiros.

## Resultados

Bytes por lista, medidos no processo, já com 9 bytes da lista que guarda todas elas:

| Lista | Em construção | Em repouso | Erlang, calculado |
|---|---|---|---|
| 1 número | 28 | 28 | 32 |
| 2 números | 93 | 61 | 48 |
| 5 números | 96 | 80 | 96 |
| 10 números | 293 | 132 | 176 |
| 30 números | 312 | 312 | 496 |
| 100 números | 1.196 | 1.261 | 1.616 |
| 5 letras | 32 | 32 | 96 |
| 30 letras | 119 | 103 | 496 |
| 100 letras | 377 | 231 | 1.616 |

Tempo. "Antes" é a VM com uma célula por elemento, sem JIT, medida quando as listas mudaram. As outras duas colunas são de 26/12/2026, com o Kylix 1.0.4 e o OTP 29.2.1, na mesma máquina:

| Operação | Antes | Kylix 1.0.4 | Erlang 29 |
|---|---|---|---|
| `A ++ B`, 1000 + 1000 | 17 µs | 1,9 µs | 0,9 µs |
| `Acc ++ [X]`, 10.000 vezes | 919 ms | 7,2 ms | 45 ms |
| Ler uma lista de 1000 | 17,5 µs | 2,0 µs | 0,8 µs |
| Criar, mapear e somar, 1 elemento | 142 ns | 27 ns | 6 ns |
| Idem, 1 milhão, por elemento | 75 ns | 12 ns | 13 ns |

Parte do ganho na leitura não vem das listas. O interpretador gravava um termo em partes e o lia de uma vez, e o processador esperava a cada passo. Agora ele move os termos em duas metades de 8 bytes.

A outra parte vem do compilador, que deixou de criar um quadro na pilha para funções que não chamam ninguém. O laço de leitura caiu de 11 instruções para 4. O JIT, que veio depois, reduziu o resto. Ver [Registradores e quadro na pilha](ARQUITETURA.md#registradores-e-quadro-na-pilha) e [Quadros com contador](ARQUITETURA.md#64-quadros-com-contador).

## Limites

1. **A tabela não encolhe.** As linhas livres são reaproveitadas, mas não mudam de lugar, porque os valores guardam o número delas. Cada página de 4 KB da tabela tem a sua lista de linhas livres, e as novas saem de uma página até ela encher. Com uma só lista para a tabela toda, cada lista nova tocaria uma página qualquer.
2. **Listas de 2 números** gastam mais que no Erlang.
3. **Folga por alguns segundos.** Muitas listas de 6 a 20 números criadas de uma vez ocupam 256 bytes cada até a passada que as aperta.
4. **Um núcleo.** Com várias threads, a tabela precisaria ser dividida entre elas.

## O protótipo

[listas_prototipo.rs](listas_prototipo.rs) é o programa em que as ideias foram testadas, antes da VM. Ele tem formas que ficaram de fora: páginas, índice de pedaços para `++` e memória de endereços. A corrente de pedaços faz o mesmo trabalho com menos código.

## O que já existe

| Ideia | Trabalho anterior |
|---|---|
| Vários elementos por bloco | [Unrolling Lists](https://www.cs.princeton.edu/~appel/papers/unrolling-lists.pdf), [VList](https://infoscience.epfl.ch/server/api/core/bitstreams/de048e3d-b67c-4e09-bc24-36b9c3a132fe/content), [CDR coding](https://en.wikipedia.org/wiki/CDR_coding) |
| Alterar no lugar com um só dono | [Counting Immutable Beans](https://arxiv.org/pdf/1908.05647), [Perceus](https://www.microsoft.com/en-us/research/wp-content/uploads/2020/11/perceus-tr-v4.pdf) |
| Mover dados por meio de uma tabela | [Alaska](https://arxiv.org/abs/2405.00038) |

Uma pesquisa rápida não encontrou o ritmo de uso decidindo a forma da lista, nem a junção de tudo isso em um só desenho. Ela leu resumos, não os artigos inteiros, e não prova que seja inédito.
