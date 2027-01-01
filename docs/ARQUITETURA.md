# Manual de arquitetura do Kylix

Este manual explica o que é o Kylix, como ele transforma fontes `.ks` e `.erl` em bytecode, como a máquina virtual executa esse bytecode e por que as coisas foram feitas assim. Ele foi escrito para quem vai mexer no projeto pela primeira vez. É preciso saber programar e ler um pouco de Erlang. Não é preciso conhecer a BEAM nem Rust a fundo.

**Conteúdo**

1. [O que é o Kylix](#1-o-que-é-o-kylix)
2. [Conceitos necessários](#2-conceitos-necessários)
3. [Visão geral](#3-visão-geral)
4. [O compilador](#4-o-compilador)
5. [Um exemplo do início ao fim](#5-um-exemplo-do-início-ao-fim)
6. [A máquina virtual](#6-a-máquina-virtual)
7. [O interpretador e suas otimizações](#7-o-interpretador-e-suas-otimizações)
8. [BIFs, NIFs e as bibliotecas do OTP](#8-bifs-nifs-e-as-bibliotecas-do-otp)
9. [Como o projeto se constrói](#9-como-o-projeto-se-constrói)
10. [Testes](#10-testes)
11. [Tarefas comuns](#11-tarefas-comuns)
12. [Decisões e limites](#12-decisões-e-limites)
13. [Por onde começar a leitura](#13-por-onde-começar-a-leitura)

## 1. O que é o Kylix

O Kylix tem três partes. As duas primeiras funcionam juntas ou separadas:

- **Um compilador de Erlang**, escrito em Erlang. Ele gera arquivos `.beam`, o mesmo formato do compilador oficial. Os `.beam` rodam tanto no Erlang oficial quanto na VM do Kylix.
- **Uma máquina virtual**, a Kylix VM, escrita em Rust sem nenhuma dependência externa. Ela executa arquivos `.beam`, inclusive os gerados pelo `erlc` oficial.
- **Ferramentas e bibliotecas para escrever programas**, em `lib/`: o formato de fonte `.ks`, o comando `kylix`, que cria executáveis, o microframework web `kylix_flash`, a biblioteca de controladores `kylix_reconcile`, a de programas isolados `kylix_plan` e os geradores de leitores e de textos.

Um programa pode ser escrito em dois formatos, que convivem no mesmo projeto:

| | `.erl` | `.ks` |
| :--- | :--- | :--- |
| O que é | Erlang puro, igual ao do OTP | Erlang com três facilidades: `~f"..."`, `~h"..."` e `Mapa.campo` |
| Quem compila | `erlc`, `rebar3` e `kylix build`, no Kylix ou no Erlang oficial | `kylix build`. Para os outros, `kylix erl` o traduz para `.erl` |
| Quem usa | O compilador, o OTP, o ems-bus, o unb-servicos e as bibliotecas de fora | Programas novos: o kproxy, o kutils e o sistema de votação |

O `.ks` não é outra linguagem: a semântica é toda do Erlang, e a [seção 4.4](#44-fontes-ks-açúcares-que-viram-erlang) mostra a tradução. O alvo de compatibilidade é o Erlang/OTP 29, e a biblioteca padrão são os módulos originais do OTP, recompilados pelo próprio Kylix.

Quatro regras orientam o projeto:

| Regra | O que significa na prática |
| :--- | :--- |
| **Poucos arquivos** | O compilador tem 3 arquivos em `src/` e a VM tem 2 em `vm/`. Código novo entra nos arquivos existentes. |
| **Código original do OTP** | Se uma função do OTP é escrita em Erlang, a VM a executa. Só o que no OTP é escrito em C é reescrito em Rust. |
| **`.erl` é Erlang puro** | Nenhuma extensão entra no compilador. Os açúcares existem só em `.ks`, e o Erlang gerado compila em qualquer OTP 27 ou mais novo. |
| **Comparar com o oficial** | O comportamento correto é o do Erlang oficial. Quase todos os testes rodam o mesmo código nos dois lados e comparam. |

## 2. Conceitos necessários

Quem já conhece a BEAM pode pular esta seção.

| Termo | Significado |
| :--- | :--- |
| **OTP** | A distribuição oficial do Erlang: compilador, máquina virtual e bibliotecas (`stdlib`, `kernel` e outras). |
| **BEAM** | A máquina virtual oficial do Erlang, e também o nome do seu bytecode. |
| **ERTS** | A parte do OTP escrita em C que executa os programas. É o que a Kylix VM substitui. |
| **Termo** | Qualquer valor em Erlang: inteiro, átomo, tupla, lista, mapa, binário, função. Termos nunca mudam depois de criados. |
| **Átomo** | Um nome constante, como `ok` ou `error`. Internamente é um número que aponta para uma tabela de nomes. |
| **Processo** | Uma linha de execução leve do Erlang, com pilha e caixa de mensagens próprias. Não é um processo do sistema operacional. |
| **BIF** | Função embutida na máquina virtual, como `erlang:length/1`. |
| **NIF** | Função nativa que pertence a uma biblioteca, como as de `crypto`. |
| **ETS** | Tabelas em memória compartilhadas entre processos. |
| **ETF** | Formato binário para serializar termos, usado por `term_to_binary/1`. |
| **Sigil** | Prefixo que muda o sentido de um texto. `~b"..."` é do Erlang e cria um binário. `~f` e `~h` são do `.ks`. |
| **Chamada de cauda** | Chamada que é a última ação de uma função. Reaproveita o espaço da pilha, e por isso laços em Erlang são funções recursivas. |

### Os registradores da BEAM

O bytecode da BEAM usa registradores, e entender dois grupos basta para ler o resto do manual:

- **Registradores X** (`{x,0}`, `{x,1}`, ...) passam argumentos e devolvem resultados. O resultado de uma função fica sempre em `{x,0}`. Uma chamada pode sobrescrever todos eles.
- **Registradores Y** (`{y,0}`, `{y,1}`, ...) ficam na pilha e sobrevivem às chamadas. A função os reserva com `allocate` e os libera com `deallocate`.

Outros dois detalhes aparecem em qualquer listagem. `{f,8}` é um rótulo, o destino de um desvio. `{f,0}` numa operação quer dizer que não há desvio: se ela falhar, gera uma exceção.

## 3. Visão geral

```mermaid
flowchart TD
    KS["arquivo .ks"] --> TRAD["kylix_ks.ks<br/>troca os açúcares por Erlang"]
    TRAD -->|Erlang comum| FRONT
    ERL["arquivo .erl"] --> FRONT["kylix_front.ks<br/>lexer, pré-processador, parser"]
    FRONT -->|AST| MID["kylix_mid.ks<br/>simplificação para IR"]
    MID -->|IR| BEAMGEN["kylix_beam.ks<br/>gerador de código e assembler"]
    BEAMGEN --> BEAM["arquivo .beam"]
    BEAM --> OFICIAL["Erlang oficial"]
    BEAM --> LOADER["Kylix VM: loader"]
    LOADER --> INTERP["interpretador"]
    INTERP --> SCHED["escalonador de processos"]
    INTERP --> BIF["BIFs e NIFs em Rust"]
    OTP["módulos originais do OTP<br/>compilados pelo Kylix"] --> LOADER
```

| Caminho | Conteúdo |
| :--- | :--- |
| [`src/kylix_front.ks`](../src/kylix_front.ks) | Lexer, pré-processador, parser e ponte para `parse_transform` |
| [`src/kylix_mid.ks`](../src/kylix_mid.ks) | Transformação da árvore sintática em representação intermediária |
| [`src/kylix_beam.ks`](../src/kylix_beam.ks) | Gerador de código, assembler do arquivo `.beam` e linha de comando |
| [`lib/kylix_ks.ks`](../lib/kylix_ks.ks) | Tradução de `.ks` para Erlang (seção 4.4) |
| [`lib/kylix_build.ks`](../lib/kylix_build.ks) | O comando `kylix`: `build` cria executáveis e `erl` traduz fontes ([EXECUTAVEL.md](EXECUTAVEL.md)) |
| [`lib/`](../lib), os outros `.ks` | `kylix_grammar`, `kylix_template`, `kylix_flash`, `kylix_reconcile`, `kylix_plan`, `kylix_events`, `kylix_stream`, `kylix_http2`, `kylix_flow`, `kylix_protobuf`, `kylix_grpc`, `kylix_rpc`, `kylix_dns`, `kylix_service`, `kylix_hosts` e `kylix_cert`: leitores, textos, sites, controladores, programas isolados, avisos de arquivos, fluxos, HTTP/2 e nomes ([DNS.md](DNS.md), [GRAMATICA.md](GRAMATICA.md), [TEMPLATES.md](TEMPLATES.md), [FLASH.md](FLASH.md), [RECONCILE.md](RECONCILE.md), [PLANO.md](PLANO.md)) |
| [`src/kylix_boot.ks`](../src/kylix_boot.ks) | Inicialização do sistema dentro da VM. Não faz parte do compilador |
| [`src/kylix_helper.ks`](../src/kylix_helper.ks) | Ativa, desativa e lista helpers (seção 8.6). Não faz parte do compilador |
| [`vm/kylix_vm.rs`](../vm/kylix_vm.rs) | Termos, loader, processos, escalonador e interpretador |
| [`vm/kylix_bif.rs`](../vm/kylix_bif.rs) | Tudo o que no OTP é código C: BIFs, ETS, arquivos, rede, regex |
| [`wrapper/`](../wrapper) | Complemento do Compose usado por `make wrapper-ems-bus` |
| [`shim/compile.erl`](../shim/compile.erl) | Substituto do módulo `compile` do OTP, para usar o Kylix com `rebar3` |
| [`test/`](../test) | Suítes de teste. `test/otp/` guarda um arquivo de casos por módulo do OTP, e `test/projects/`, programas inteiros |

Tudo o que é Erlang no Kylix é escrito em `.ks`, inclusive o compilador e o próprio tradutor. A exceção é [`boot/kylix_ks.erl`](../boot/kylix_ks.erl), a semente: o tradutor da versão 1.0.1, em Erlang puro. Ela só serve para gerar o tradutor atual (seção 9) e não muda. Por isso, o fonte do tradutor, `lib/kylix_ks.ks`, só pode usar as formas que a semente conhece. O resto pode usar todas.

A sintaxe nova não deixou o compilador mais lento nem mudou o que ele gera: os 754 módulos do OTP compilados pela 1.0.1, com fontes `.erl`, e pela 1.0.2 têm os mesmos bytes. Vale a pena repetir essa comparação a cada mudança grande no compilador que não deva alterar o código gerado.

## 4. O compilador

A compilação é uma sequência de três etapas. Cada arquivo recebe o resultado do anterior e não conhece os demais. O ponto de entrada é `kylix_beam:compile_file/2`, que chama as três em ordem.

O formato de cada resultado está escrito em `-type`, no início do arquivo que o produz, e toda função dos fontes em `src/` tem a sua `-spec`:

| Tipo | O que descreve |
| :--- | :--- |
| `kylix_front:module_ast()`, `expr()`, `clause()` | A árvore que o front-end entrega |
| `kylix_mid:ir_module()`, `ir()`, `ir_pattern()`, `ir_guard()` | A IR. É a lista completa das formas que o gerador precisa tratar |
| `gen()`, `instr()`, `known()`, `registers()` em `kylix_beam.ks` | O estado do gerador, o bytecode antes dos registradores, o que os testes anteriores já provaram e a alocação |

Para entender ou mudar uma etapa, comece por esses tipos. Quem os confere é a seção 10.

Um arquivo `.ks` passa antes por uma tradução, de texto para texto, e chega ao front-end como Erlang comum. As três etapas não sabem que ele existe. A seção 4.4 trata dela.

### 4.1 Front-end: de texto a árvore

O `kylix_front.ks` faz quatro trabalhos:

1. **Lexer.** Separa o texto em tokens. Trata as novidades recentes da linguagem, como strings de aspas triplas (EEP-64), sigilos (EEP-66) e floats em outras bases (EEP-75).
2. **Pré-processador.** Resolve `-define`, `-include`, `-include_lib`, `-ifdef` e `-if`. Trabalha sobre tokens, não sobre texto.
3. **Parser.** Monta a árvore sintática (AST). As declarações usam descida recursiva, em que cada construção tem uma função que a reconhece. As expressões usam o método de Pratt, em que cada operador tem um número de precedência. A tabela de precedências está comentada junto de `parse_expr`.
4. **Ponte para `parse_transform`.** Algumas bibliotecas alteram a árvore durante a compilação, mas esperam o formato oficial. Quando o módulo pede isso, a AST do Kylix é convertida para o formato oficial, transformada e convertida de volta.

O arquivo de cada função também fica anotado: o de um `-include` ou de um `-file`, como o que o yecc e os templates escrevem, aparece no rastro de um erro no lugar do arquivo do módulo.

O resultado é um mapa com o nome do módulo, as exportações, os records e a lista de funções. Cada nó da árvore é uma tupla com o tipo e a linha, como `{var, 4, 'Acc'}`.

### 4.2 Middle-end: de árvore a IR

A linguagem tem muitas construções parecidas. O `kylix_mid.ks` reduz todas a um conjunto pequeno de formas, a representação intermediária (IR). Assim o gerador de código só precisa lidar com cerca de vinte casos.

| No código Erlang | Na IR |
| :--- | :--- |
| Várias cláusulas de uma função, `case`, `if` | Um único `case_e` com lista de cláusulas |
| `maybe ... else ... end` | `case_e` aninhados |
| Records tradicionais | Tuplas |
| `fun(X) -> ... end` | Uma função comum do módulo, mais `make_fun` com as variáveis capturadas |
| `[F(X) || X <- L]` | Uma função auxiliar recursiva que acumula o resultado. Como numa `fun`, só as variáveis de fora que ela usa entram como parâmetros: outra a mais ficaria viva até o fim do laço |
| Operador `A + B` | Chamada a `erlang:'+'` |

Duas transformações merecem atenção:

- **Variáveis viram números.** Cada variável recebe um número único dentro da função, em ordem de criação. Dois `X` em cláusulas diferentes passam a ser números diferentes, e o gerador não precisa mais pensar em escopo.
- **Funções anônimas são extraídas.** Uma `fun` dentro de `sum/2` vira uma função do módulo com nome como `'-sum/2-fun-0-'`. As variáveis externas que ela usa entram como parâmetros extras, no fim da lista. É o mesmo esquema de nomes do OTP, e por isso esses nomes aparecem em stack traces.

#### Funções pequenas no lugar das chamadas

Bibliotecas como `string` chamam a cada caractere uma função de poucas linhas. Montar a chamada custa mais do que o trabalho dela. `small_calls` copia as cláusulas dessas funções para o lugar da chamada, sem que nada mude para quem observa.

```erlang
append(C, S) when is_integer(C) -> [C | S];     % não falha: a cláusula é copiada
append(G, S) when is_list(G)    -> G ++ S.      % pode falhar: aqui continua a chamada
```

A regra que torna isso seguro: **só é copiado o que não pode falhar.** Uma cláusula que faz qualquer outra coisa, e o caso em que nenhuma cláusula serve, são a chamada original, com os mesmos argumentos. É ela que gera o erro. Mensagens, rastros de pilha e números de linha ficam iguais aos do OTP, e os testes comparam isso.

| Condição | Motivo |
| :--- | :--- |
| A função não é exportada | Um helper (seção 8.6) pode trocar as exportadas |
| Tem até 6 cláusulas e cerca de 280 palavras de IR, e pelo menos metade das cláusulas pode ser copiada | O código cresce: 6% nas bibliotecas do OTP |
| O módulo não tem `-on_load` nem `-nifs` | Uma biblioteca em C troca funções ao ser carregada |
| Não é uma função que termina chamando a si mesma | Em um laço, a cópia seria só um teste a mais por volta. Sem ela, somar uma lista ficou 13% mais rápido |

A cópia de uma chamada de cauda também está certa: quem chama por último já não aparece no rastro. Os nomes das funções copiadas ficam em `Módulo:module_info(compile)`, no item `inlined`. A opção `-compile(no_inline)` desliga tudo isso em um módulo.

#### Sem fun, sem lista, sem cópia

O `kylix_mid.ks` conhece o destino de muitas construções que, ao pé da letra, criariam algo só para jogar fora:

| No fonte | O que sai | Antes → agora (Erlang oficial) |
| :--- | :--- | ---: |
| `F = fun(X) -> ... end, F(1)`, e `(fun(X) -> ... end)(1)` | Uma chamada direta à função. Se todos os usos de `F` são chamadas, a fun nem é criada (`without_funs`) | 16 → 5 ns |
| `fun Laco(N) -> ... Laco(N - 1) end` | A chamada de dentro vai direto à função, sem outra fun a cada volta | laço com captura: 33 → 19 ms |
| `[... \|\| I <- lists:seq(A, B)]`, e `1..N` nos `.ks` | Um laço com contador. Argumentos inválidos seguem para a chamada original, que dá o erro de sempre | 9,1 → 3,9 ns (13,1) |
| `length([X \|\| ...])`, `[...] =:= []`, `.size()` de uma cadeia | Um laço que conta (`comp_kind`) | sem lista |
| `<< <<...>> \|\| ...>>` | Cada parte vai para o fim do mesmo binário, sem lista no meio | 204 → 110 ns (110) |
| Contas e textos só com constantes | O resultado, já pronto | |

`[...] =:= []` percorre tudo, mesmo que o primeiro elemento já dê a resposta. Parar antes esconderia um erro que o Erlang mostraria.

**Em um `receive` que espera uma referência recém-criada,** o compilador marca a posição da caixa de mensagens, como o OTP. A procura começa ali, e não na primeira mensagem: com 10 mil mensagens esperando, uma resposta leva 2,8 µs em vez de 12.750.

### 4.3 Back-end: de IR a bytecode

O `kylix_beam.ks` percorre a IR e emite instruções BEAM. A convenção central é simples: **o resultado de qualquer expressão fica em `{x,0}`**. As funções `gen_expr` têm uma cláusula para cada forma da IR.

#### Registradores e quadro na pilha

O gerador dá a cada valor um registrador próprio, sem se preocupar com quantos são nem com a pilha. Depois, `allocate_registers` transforma isso no código final, em passagens curtas:

| Passagem | O que faz |
| :--- | :--- |
| `reached`, `no_copies` | Tiram o código que nunca executa e os registradores que só repetem outro. Uma cópia não custa só uma instrução: é mais um dono do valor, que então não pode mudar no lugar (seção 7.2) |
| `known_facts` | Lembra o que os testes já descobriram. Se `X` já foi testado como tupla, a cláusula seguinte não pergunta de novo, e um desvio vai direto à primeira cláusula que ainda pode servir |
| `place_frames` | Decide onde o quadro nasce: só nos caminhos que chamam alguém, e o mais tarde possível. Uma função que não chama ninguém não tem quadro |
| `liveness` | De trás para frente, descobre que valores ainda serão lidos após cada instrução e quais atravessam uma chamada |
| `conflicts`, `color` | Valores necessários ao mesmo tempo não dividem registrador. Uma cópia tenta usar o mesmo da origem, e assim deixa de existir |
| `rewrite`, `clean` | Escrevem as instruções finais, sem cópias inúteis e sem saltos para a linha seguinte |
| `make_selects` | Troca quatro ou mais comparações seguidas por um `select_val` |

Um valor que atravessa uma chamada vai para a pilha (`{y,N}`). Os outros ficam em `{x,N}`. As marcas de `try` ocupam o fim do quadro, com a mais interna primeiro: ao procurar quem trata uma exceção, a VM percorre os registradores Y em ordem e encontra o tratador certo.

Os `.beam` também rodam no Erlang oficial, que tem coletor de lixo. Por isso as instruções que alocam informam quantos registradores X têm valor, e `fill` preenche os que estiverem vazios. Para não preencher à toa, `rewrite` leva a cada rótulo o que tem valor em todos os caminhos até ele. O `beam_validator` do OTP confere essas regras e é a melhor ferramenta para testar mudanças aqui (`make test-valid`). A opção `to_asm`, junto com `binary`, devolve o código no formato que ele lê. Um erro nessas regras não aparece na nossa VM, mas pode corromper a memória do Erlang oficial, e impede o `khepri` do RabbitMQ de extrair funções.

#### Técnicas de geração de código

- **Chamadas de cauda.** O parâmetro `IsTail` acompanha toda a geração e diz se a expressão é a última da função. Nesse caso a chamada vira `call_last`, que libera a pilha antes de saltar.
- **Resultado direto no destino.** Se o próximo passo só guardaria `{x,0}` em `{y,3}`, `move_result` altera a instrução anterior para escrever logo em `{y,3}`.
- **Leitura de binários compartilhada.** Se várias cláusulas começam pelos mesmos campos de um binário, eles são lidos uma vez só. Uma função recursiva que consome um binário recebe a posição de leitura (*match context*) em vez de um pedaço novo a cada volta. `context_params` descobre quais parâmetros aceitam isso. A posição recebida só vale para a primeira leitura: se um caminho já leu o parâmetro e outro precisa recomeçar do início sem saber onde ele começava, o parâmetro volta a ser um binário comum. `known_facts` guarda isso como `{started, V}`, que se soma quando dois caminhos se juntam.
- **Parâmetros que são sempre binários.** Em `f(<<D, R/bits>>, ...)`, o último caso da função costuma usar o binário inteiro. Se ele pudesse não ser um binário, os dois casos teriam de se juntar ali, e a posição de leitura se perderia. `binary_params` olha todas as chamadas a uma função não exportada. Começa supondo que os parâmetros são binários e retira os que alguma chamada desmente, até nada mudar. No `json` do OTP, isso tirou a criação de um pedaço de binário a cada dígito lido.
- **Comparação com uma cláusula para cada resposta.** `case A =:= B of true -> X; false -> Y end` vira um teste com desvio, como em um guard. Ninguém precisa do `true` nem do `false`.
- **Um mapa, uma instrução.** Alterar vários campos de um mapa ou record gera uma instrução com todos eles, com as chaves na ordem do OTP: a primeira que falta é a que aparece no erro.
- **Operadores como instruções.** `A + B` vira `gc_bif '+'`, e não uma chamada de função. A lista está em `is_inline_bif`.
- **Guards como testes.** `when X > 0` vira uma instrução de comparação com desvio, sem criar `true` ou `false`.

#### O arquivo `.beam`

O assembler converte as instruções em bytes. O arquivo é um contêiner IFF: uma sequência de blocos (*chunks*), cada um com nome de quatro letras.

| Chunk | Conteúdo |
| :--- | :--- |
| `AtU8` | Nomes dos átomos |
| `Code` | As instruções |
| `ImpT`, `ExpT`, `LocT` | Funções importadas, exportadas e locais |
| `FunT` | Funções anônimas |
| `LitT` | Constantes, como listas e tuplas fixas |
| `StrT` | Bytes usados na construção de binários |
| `Line` | Arquivo e linha de cada ponto do código |
| `Attr`, `CInf` | Atributos do módulo e informações de compilação |
| `Recs` | Definições de records nativos (EEP-79) |

A saída é **determinística**: o mesmo fonte sempre gera os mesmos bytes. Os testes de bootstrap dependem disso. O campo `CInf` registra `{version, "kylix-1.0.5"}`, útil para conferir quem compilou um arquivo.

O compilador também aceita arquivos `.S`, com instruções BEAM escritas à mão, usados para o módulo `prim_eval` do OTP.

### 4.4 Fontes `.ks`: açúcares que viram Erlang

Um arquivo `.ks` é Erlang com formas mais curtas de escrever. O guia de uso é [SINTAX_SUGAR.md](SINTAX_SUGAR.md); aqui está como a tradução funciona.

```erlang
saudacao(P) -> ~f"Olá, {{P.nome}}! Saldo: R$ {{P.saldo:.2f}}".     %% texto, em binário UTF-8
cartao(P)   -> ~h|<p class="nome">{{P.nome}}</p>|.                 %% {safe, Html}, com os valores escapados
cidade(P) when P.idade >= 18 -> P.endereco.cidade.                 %% map_get(cidade, map_get(endereco, P))
total(Ps)   -> Ps.map(P -> P.valor ?? 0).sum().                    %% '.sum'('.map'(Ps, fun(P) -> ... end))
caros(Ps)   -> [from P in Ps where P.valor > 9 select P.nome].     %% [map_get(nome, P) || P <- Ps, ...]
```

Um `-type` pode ter uma condição, `where`, e a tradução a transforma em testes: guardas, funções e uma cláusula na entrada de quem a pede na `-spec`. O mesmo caminho dá as conversões (`X as port()`) e o tipo `json()`, que a VM confere em `kylix_helper:json/1`. É a parte maior do arquivo, e está explicada em [REFINAMENTOS.md](REFINAMENTOS.md#como-foi-feito).

É o formato indicado para programas novos. O `.erl` serve para o que também é desenvolvido fora do Kylix, e os dois podem estar no mesmo programa.

O compilador não conhece nada disso. O `lib/kylix_ks.ks` transforma o texto em Erlang comum **antes** de qualquer compilador o ler:

```text
ola.ks ──kylix_ks──▶ ola.erl ──▶ kylix_beam (kylix build)
                             └─▶ qualquer Erlang/OTP 27 ou mais novo
```

| Decisão | Motivo |
| :--- | :--- |
| Extensão própria | O `.erl` continua Erlang puro: o OTP, o `rebar3`, o `erlc` e os editores não veem diferença |
| Traduzir texto em texto, e não a árvore | Comentários, macros e linhas ficam iguais. O Erlang oficial compila o mesmo arquivo, e os dois podem ser comparados |
| Só o fonte tem extensão nova | Um `.hrl` serve aos dois tipos de fonte, e as bibliotecas de fora já trazem os seus. Macros em um `.hrl` não podem usar os açúcares; as de um `.ks` podem |
| As funções de apoio vão dentro do módulo | O `.erl` gerado não precisa de nada do Kylix para rodar. Elas têm nomes que ninguém escreve, como `'~f'/1` e `'.map'/2`, e só entram as usadas |
| O tradutor não conhece tipos | `C.total()` escolhe pelo valor, durante a execução, em uma função visível no `.erl`. Descobrir o tipo antes exigiria o verificador do compilador, e o resultado dependeria dele |

`kylix build` aceita `.ks` junto com `.erl`. `kylix erl [-o pasta] arquivo.ks` grava o Erlang, por padrão em `build/erl/`. A primeira linha do arquivo gerado é uma marca, e sem ela o comando não grava por cima. `nome.ks` ao lado de um `nome.erl` escrito à mão é erro, porque seriam o mesmo módulo.

#### Como a tradução funciona

1. O `erl_scan` do OTP separa o texto em tokens, guardando o texto de cada um. Ele lê um sigil desconhecido como texto cru, e um `\"` o encerraria. Por isso `hide/3` põe um `~b`, do mesmo tamanho, no lugar de cada `~f` e `~h`, e `show/2` devolve os nomes.
2. `tree/1` junta em um grupo o que está entre `( )`, `[ ]`, `{ }`, `<< >>` e entre uma palavra como `case` e o seu `end`. O que não tem par, como em um pedaço de expressão dentro de uma macro, continua solto.
3. `routes/1` recolhe as rotas escritas junto das funções em um `-route`, logo depois do `-module`: o Erlang não aceita um atributo desses entre funções. Se a função atende mais de um método, cada cláusula ganha o seu no padrão, ou em uma guarda quando são vários ([FLASH.md](FLASH.md)). `protos/2` resolve os `-proto`: cada `/proto` vira a sintaxe de bits, e o record entra no corpo ([PROTO.md](PROTO.md)).
4. `named/1` põe por posição os [argumentos com nome](SINTAX_SUGAR.md#argumentos-com-nome). `names_in/1` acha os nomes: no `.ks` ao lado, no trecho de tipos do `.beam` ou no atributo `-kylix_args`, que só as funções exportadas com `?=` têm. Se um padrão do meio é omitido, a chamada vai para `'f/3'/3`, com `'~default'` no lugar do que falta, e é essa função que calcula os padrões. Ela existe se alguém do módulo a usa, ou se `f/3` é exportada e as outras aridades não bastam. Quando a ordem escrita não é a da função e mais de um valor pode ter efeito, os valores vão antes para variáveis.
   `defaults/3` escreve as funções que o `?=` pede, `safecall/1` envolve o corpo das cláusulas, `defers/2` põe o resto de um corpo em um `try`, e `infix/1` usa o parser estruturado nativo (`parse_ks_expr/3` → `ks_expr()` → `lower_ks_expr/3`) para resolver `? :`, comparações, `in` / `not in`, `is` / `is not` / `as`, operadores de conjunto (`union`, `except`, `intersect`) e faixas (`..`, `..<`). A tabela de precedência (`kylix_ks:infix_info/1`) é alinhada com a tabela Pratt de `kylix_front:infix_info/1` (com `? :` em 25 à direita, `in`/`is`/`as` em 50, `union`/`except` em 55, `intersect` em 57, `..`/`..<` em 62 e `??` em 65), preservando spans `{Linha, Coluna}`, diagnósticos precisos e tradução `kylix erl` para Erlang/OTP 27+ sem alterar o caminho rápido de arquivos `.erl`. O AST estruturado de expressões também pode ser inspecionado diretamente via `kylix_ks:parse_expr/1,2`. `infix/1` sabe o que está em uma guarda, onde `X in [a, b]` precisa virar comparações e `? :` ou faixas soltas são rejeitadas com erro na linha e coluna exatas.
5. `walk/4` percorre a árvore e copia tudo que não é açúcar, espaços e comentários inclusive. `operand/2` acha onde um valor começa e `after_it/4` segue o que vem depois dele: `.campo`, `.funcao(...)`, `?.`, `??`, `(...)`, `#{...}`.
6. Um texto vira um único binário, como `<<"Olá, "/utf8, ('~f'(map_get(nome, P)))/binary>>`. Ele é alocado uma vez, no tamanho certo.
7. As quebras de linha do texto original são mantidas, e o arquivo começa com `-file("ola.ks", 0)`. Assim os erros e o rastro de pilha apontam para a linha certa do `.ks`. A coluna não vale em linhas com açúcar, e o `kylix build` não a mostra.

#### Custo e conferência do código gerado

O Erlang gerado deve ser tão rápido quanto o escrito à mão e passar no Dialyzer. Quatro decisões vieram da reescrita do `kproxy` e do `kutils`:

| Decisão | Motivo |
| :--- | :--- |
| `X not in [a, b]` vira `X =/= a andalso X =/= b`, e não `not (...)` | Em uma guarda, cada `=/=` desvia direto. O `not` calcula um booleano antes, e o `ksort -k` ficava de 15 a 31% mais lento |
| `split`, `replace`, `starts_with` e `ends_with` de um binário usam o módulo `binary` | Os bytes bastam para achar um texto UTF-8 em outro. É mais rápido, e aceita binários que não são texto |
| As funções de apoio saem em um `-dialyzer({nowarn_function, ...})` | Elas aceitam vários tipos, e o programa usa um. Os avisos seriam sobre código que ninguém escreveu |
| Os conjuntos são tratados como mapas | O tipo do módulo `sets` é opaco, e o Dialyzer reclamaria de `is_map_key` |

O compilador também ajuda, inclusive em `.erl`: um `~"texto"` é uma constante do módulo, mesmo dentro de mapas, listas e tuplas (`const_bin/2`, em `kylix_mid.ks`). Antes ele era montado a cada uso, em 216 ns. Agora são 18 ns.

#### Cadeias em um laço só

`L.filter(F).map(G).sum()`, ao pé da letra, percorre três listas e monta duas. É a fusão que o GHC faz para o Haskell. O tradutor (`each/5`) junta as etapas quando as funções estão escritas ali, e o resultado é Erlang comum:

```erlang
Pedidos.filter(P -> P.pago).map(P -> P.total).sum()     %% em .ks
'.sum'([map_get(total, P) || P <- Pedidos, begin map_get(pago, P) end])
```

| Cadeia (ns por elemento, 26/12/2026) | 1.000 elementos | 100.000 elementos |
| :--- | ---: | ---: |
| `map` | 19 → 10 | 94 → 10 |
| `map.map` | 38 → 10 | 162 → 10 |
| `filter.map.sum` | 42 → 15 | 44 → 16 |

O ganho cresce com a lista porque as intermediárias não cabem no cache.

- **Efeitos.** No laço único, cada elemento passa por todas as funções antes do seguinte. Isso só não muda o programa se no máximo uma delas faz mais do que calcular. `is_pure/2` aceita operadores, campos, BIFs de guarda e as funções de `methods/2`. Se duas fazem mais, a cadeia continua em dois laços.
- **Erros.** Em uma *comprehension*, um filtro que é uma guarda e falha vale `false`. Com `begin ... end` ele deixa de ser guarda, e o erro aparece, como em `lists:filter/2`. Se uma função de cálculo falha, os efeitos dos elementos seguintes não chegam a acontecer.
- **Nomes.** `.filter(P -> ...).map(Q -> ...)` usa `P` nas duas. Se um corpo cita uma variável de fora com o nome de uma da cadeia, não há fusão.
- **`P <- [E]`** só dá um nome a um valor. O `kylix_mid` o compila sem lista e sem laço, como o compilador oficial: de 31 para 13 ns por elemento. Vale também para o `let` e o `select` das consultas, e para o Erlang comum.

#### Manter as linhas

Um açúcar que trocasse partes de lugar mudaria as linhas dos erros. Por isso:

- **O valor é sempre o primeiro argumento.** `L.map(F)` não vira `lists:map(F, L)`, que inverteria os dois, e sim `'.map'(L, F)`, uma função de apoio. Isso também mantém a ordem em que as partes são calculadas.
- **O `defer` fica onde está.** `defer E, Resto` vira `Defer@7@5 = fun() -> E end, try Resto after Defer@7@5() end`. Os números são a linha e a coluna.
- **O `select` fica no fim.** `[from X in L select E]`, em várias linhas, vira `[V@1 || X <- L, V@1 <- [E]]`. Em uma linha só, `E` vai para a frente, sem a variável.
- **`limit` e `offset`** são a exceção, porque ficam antes da lista. Eles têm de caber em uma linha.

#### O que não pode ser confundido

O Erlang já usa alguns dos mesmos sinais, e o tradutor não toca neles:

| Escrita | Em Erlang | Como se distingue |
| :--- | :--- | :--- |
| `X -> E` | cláusulas, e tipos como `fun((A) -> B)` | Só é função no começo de uma parte de `( )`, `[ ]` ou `{ }`. Fica de fora o que vem depois de `fun`, e o corpo de `-define(X, _ -> ok)` |
| `??X` | o texto de um argumento, em uma macro | `X` é um argumento da macro que está sendo definida |
| `from`, `select`, `in`... | átomos | Só contam logo depois de um valor completo, onde o Erlang não aceitaria um átomo. Em `fun in/3`, o `fun` não é um valor |
| `A ? B : C` | `"a" ?MACRO` e `modulo:funcao()` | O açúcar tem espaço dos dois lados de cada sinal |
| `1..10` | um tipo | Atributos ficam como estão, e em uma `-define` a faixa só conta depois do `in` |
| `#{a, b}` | `#{?PARES}`, com uma macro | Não é um conjunto se um dos elementos começa com uma macro, ou se há `=>` ou `:=` |
| `P.a:b(C)` | | Agora é `b(P, C)` do módulo `a`. Um módulo guardado em um mapa precisa de parênteses: `(P.a):b(C)` |

#### Consultas a tabelas

Em `from {K, V} in ets(T) where ...`, `match_spec/2` monta o padrão que a tabela recebe. Entram as condições que são uma variável do padrão, uma comparação e uma constante ou variável de fora, unidas por `andalso`. Uma igualdade vai para dentro do padrão, e as outras viram guardas. Com o começo da chave conhecido, a VM lê só aquele trecho da tabela (seção 6.1).

**As condições continuam também na consulta.** Assim o padrão só não pode deixar de fora uma linha que serve, e o que ele não sabe dizer vira `'_'`. É isso que torna seguro um valor como o átomo `'_'` ou `'$1'`, que em um padrão teria outro sentido.

#### `~f`, `~h` e `~i`

- **Os escapes são os do `~b`:** `\n`, `\"`, `\x{E9}`. Valem os mesmos delimitadores: `~h|...|` evita escapar as aspas do HTML, e `~h"""` serve para várias linhas.
- **A expressão termina no primeiro `}}` em que está completa.** `{{map_size(#{a => #{b => 1}})}}` funciona.
- **Para escrever `{{`,** use `{{\"{{\"}}`. Um `}}` solto é texto comum.
- **Valores aceitos:** binários, textos em lista, inteiros, floats e átomos. Uma lista de números é tratada como texto. Mapa, tupla, pid e UTF-8 inválido em lista geram erro, em vez de um texto errado.
- **`~h` escapa** `&`, `<`, `>`, `"` e `'`. `{safe, Html}` entra como está, e uma lista deles também: `{{[~h(<li>{{I}}</li>) || I <- Itens]}}`.
- **`~i` devolve a lista das partes,** `[~"Olá, ", Nome, ~"!"]`, sem juntar tudo em um binário. É para o que vai direto a um arquivo ou soquete.

**O que o `~h` não protege:** o endereço em `href="{{Url}}"`, que pode ser `javascript:...`; atributos sem aspas; e o conteúdo de `<script>` e `<style>`. O `~f` não serve para HTML nem SQL. Como segunda proteção, o [`kylix_flash`](FLASH.md) só responde `text/html` para `{safe, Html}`: um texto comum vai como `text/plain`.

#### Formatos: `{{Valor:formato}}`

| Formato | Resultado | Exemplo |
| :--- | :--- | :--- |
| `.2f` | Casas decimais, também para inteiros | `{{19.9:.2f}}` → `19.90` |
| `05d` | Zeros à esquerda, contando o sinal | `{{-42:05d}}` → `-0042` |
| `X`, `x`, `b`, `04X` | Bases 16 e 2 | `{{255:04X}}` → `00FF` |
| `<10`, `>10` | Largura mínima, com o texto à esquerda ou à direita | `{{Nome:<10}}` |
| `>10.2f` | Largura e formato juntos | `{{Preco:>10.2f}}` |
| `p` | Qualquer termo, como o `~tp` | `{{Mapa:p}}` |

Não há confusão com `modulo:funcao()`: `a:b` sem parênteses não é uma expressão em Erlang. A ordem das chaves de um mapa em `:p` pode diferir entre o Kylix e o OTP.

#### `Mapa.campo`

Vale depois de qualquer valor, em expressões e guardas, mas não em padrões. `R#pessoa.nome` continua sendo de records. A chave de `P.nome` é um átomo, e a de `P."nome"` é um binário, como as do `json:decode/1` do OTP.

#### Custo

Medido em 26/12/2026, com `~f"Olá, {{P.nome}}! {{P.idade + 1}} anos."`:

| | Kylix | Erlang oficial |
| :--- | ---: | ---: |
| `~f` | 77 ns | 14 ns |
| `~h`, com dois valores | 244 ns | 1.132 ns |
| `io_lib:format` e `unicode:characters_to_binary` | 4.551 ns | 856 ns |

`make test-ks` confere os valores, os erros e as linhas nos dois Erlangs. Também passa fontes do OTP pelo tradutor, que não pode mudar nenhum caractere deles (`KS_ALL=1` usa todos, 690). O custo dos outros açúcares está no [guia](SINTAX_SUGAR.md#quanto-custa).

## 5. Um exemplo do início ao fim

As saídas abaixo são reais, do próprio projeto. O programa soma os elementos de uma lista. Ele não usa nenhum açúcar, então o texto seria o mesmo em `demo.erl` e em `demo.ks`:

```erlang
-module(demo).
-export([sum/2]).

sum([H | T], Acc) -> sum(T, Acc + H);
sum([], Acc) -> Acc.
```

**0. Tradução** (só em `.ks`). Uma função com açúcares, como esta:

```erlang
total(P) -> ~f"{{P.nome}}: {{sum(P.itens, 0)}}".
```

chega ao front-end assim, com a função `'~f'/1` acrescentada no fim do módulo:

```erlang
total(P) -> <<('~f'(map_get(nome, P)))/binary, ": "/utf8, ('~f'(sum(map_get(itens, P), 0)))/binary>>.
```

Daqui em diante não há diferença entre os dois formatos. Os próximos passos seguem a função `sum/2`.

**1. AST** (saída do front-end). É a estrutura do texto, com nomes e linhas:

```erlang
{func,4,sum,2,
 [{clause,4,
   [{cons,4,{var,4,'H'},{var,4,'T'}},{var,4,'Acc'}],
   [],
   [{call,4,{local,sum},
     [{var,4,'T'},{binop,4,'+',{var,4,'Acc'},{var,4,'H'}}]}]},
  {clause,5,[{nil,5},{var,5,'Acc'}],[],[{var,5,'Acc'}]}]}
```

**2. IR** (saída do middle-end). As duas cláusulas viraram um `case_e` sobre os parâmetros 1 e 2. Os nomes viraram números: `H` é 3, `T` é 4 e `Acc` é 5 na primeira cláusula e 6 na segunda. O operador virou uma chamada:

```erlang
{case_e,4,
 [{var,1},{var,2}],
 [{ir_clause,4,
   [{p_cons,{p_var,3},{p_var,4}},{p_var,5}],
   [],
   {call_local,4,sum,2,
    [{var,4},{call_ext,4,erlang,'+',[{var,5},{var,3}]}]}},
  {ir_clause,5,[{p_lit,[]},{p_var,6}],[],{var,6}}],
 function_clause}
```

**3. Bytecode** (saída do back-end). Os comentários foram acrescentados aqui:

```erlang
{label,1}
{func_info,{atom,demo},{atom,sum},2}    % erro function_clause
{label,2}                               % entrada da função
{test,is_nonempty_list,{f,8},[{x,0}]}   % senão, vai para a 2ª cláusula
{get_list,{x,0},{x,2},{x,0}}            % x2 = H, x0 = T
{gc_bif,'+',{f,0},3,[{x,1},{x,2}],{x,1}}% x1 = Acc + H
{call_only,2,{demo,sum,2}}              % repete
{label,8}
{test,is_nil,{f,1},[{x,0}]}             % senão, nenhuma cláusula serviu
{move,{x,1},{x,0}}                      % devolve Acc
return
```

A função não chama outra, então não usa a pilha. `T` e a soma já nascem nos registradores em que a próxima volta os espera, e nenhuma cópia sobra no laço.

**4. Operações compactas** (dentro da VM, na primeira execução). O `*` marca o último uso de um registrador:

```text
 1  IsType    x0 é lista?    senão vai para 5
 2  GetList   x0*      -> x2, x0
 3  Add       x1, x2   -> x1
 4  CallOnly  vai para 1
 5  IsType    x0 é []?       senão, erro
 6  Move      x1*      -> x0
 7  Return
```

Em `GetList x0*`, a VM sabe que ninguém mais lerá aquela lista por `x0`: se o pedaço da lista não tiver outro dono, o elemento sai dele sem mexer em contador. A [seção 7](#7-o-interpretador-e-suas-otimizações) explica essas técnicas.

## 6. A máquina virtual

A VM é um programa que carrega módulos `.beam`, cria processos Erlang e os executa em turnos, **num único núcleo do processador**. Quase tudo depende de uma estrutura, `Vm`, em `kylix_vm.rs`. Ela guarda a tabela de átomos, os módulos, os processos, as tabelas ETS, os temporizadores e os sockets.

### 6.1 Termos

Todo valor Erlang é um `Term`, um `enum` de Rust com 16 bytes:

- **Valores imediatos** cabem no próprio termo: inteiros de 64 bits, floats, átomos, pids, `[]`. Copiá-los é copiar 16 bytes.
- **Valores compostos** guardam um ponteiro com contagem de referências (`Rc`): tuplas, mapas, binários, funções e inteiros grandes. Copiar um deles só aumenta o contador. Uma lista guarda o número de uma linha da tabela, que tem o contador.

| Tipo | Representação |
| :--- | :--- |
| Lista | Corrente de pedaços de até 256 bytes, achados por uma tabela. Ver [LISTAS.md](LISTAS.md) |
| Tupla | Um só bloco (`Tuple`): contador e tamanho (8 bytes) e depois os termos. Uma tupla de dois elementos ocupa 48 bytes |
| Mapa | Até 32 chaves, uma lista em ordem. Acima disso, uma árvore B com blocos de até 16 entradas, que as versões do mapa compartilham. Cada chave ocupa de 36 a 50 bytes, contra 80 da árvore binária usada até a 1.0.4. Com 8 MB e 100 mil chaves, gravar caiu de 86 para 40 ms e percorrer de 16 para 4 ms |
| Binário de até 64 bytes | Um só bloco: contador e tamanho (8 bytes) e depois os bytes. Um pedaço é uma cópia |
| Binário maior | Referência aos bytes, com posição e tamanho em bits. Um pedaço com mais de 64 bytes aponta para os mesmos bytes. Acrescentar ao fim, como em `<<Acc/binary, X>>`, escreve depois dos bytes que já estão lá, sem copiá-los: quem tinha o valor antigo não vê os novos |
| Inteiro grande | `BigInt` próprio, usado quando não cabe em 64 bits |

A memória é liberada quando o contador chega a zero. **Não há coletor de lixo nem pausas de coleta.** Contagem de referências costuma falhar com ciclos, mas termos Erlang são imutáveis e nunca formam ciclos.

**Um arquivo `raw` fecha com a última referência a ele.** O arquivo aberto fica dentro da própria referência (`Resource::File`, em um `Handle`), e fecha quando ela deixa de existir: no fim do último uso, quando outro arquivo toma o seu lugar no estado de um processo, ou quando a tabela que a guarda é apagada. O buffer de leitura de `read_ahead` funciona do mesmo modo. Se o processo que o abriu termina, o arquivo fecha mesmo que outro tenha uma cópia, como no Erlang oficial.

Esta é uma diferença. O Erlang oficial só fecha um arquivo esquecido quando o processo que o abriu termina, mesmo depois de coletar a memória. Um programa que roda nos dois deve continuar a fechar os seus com `file:close/1` ou `defer`. Um arquivo aberto sem `raw` é um processo, e um socket é uma porta: nenhum dos dois fecha sozinho, em nenhum dos dois Erlangs.

#### Pools de páginas

O módulo `memory`, no início do arquivo, é o único dono da memória da VM. Ela tem **um limite definido na partida** e nunca pede mais do que isso ao sistema. A memória é dividida em páginas de 4 KB: 70% são ativas, onde ficam os blocos, e 30% guardam páginas compactadas.

| Partida | O que acontece |
|---|---|
| `KYLIX_TARGET=64MB` ou `erl -target 64MB` | O alvo é o máximo que o processo ocupa, com as tabelas e bibliotecas. Ela começa com até 4 MB e cresce se precisar |
| Sem informar nada | O mesmo, com alvo de 8 MB. Nas ferramentas que leem programas inteiros (`kylix`, `erlc`, `dialyzer`, `typer` e o script `rebar3`), 128 MB. É só o limite: compilar o próprio compilador chega a 37 MB e leva 0,7 s, contra 2,3 s com 8 MB. Por isso o `Makefile` também usa 128 MB para se compilar, e os testes continuam com 8 MB |
| `KYLIX_POOLS=N` ou `erl -pools N` | N pools de 2 MB, no mínimo 4, tomados inteiros na partida. Se não houver tudo isso disponível, a VM avisa e não inicia |

**O alvo é o parâmetro mestre.** Se ele foi informado, o número de pools é ignorado. Sem unidade, o valor é em MB. O alvo é reduzido a 3/4 da memória disponível na máquina ou no contêiner, e também para caber no limite de mapeamentos do Linux. O mínimo são 512 KB de páginas. Com um alvo de 1 MB, um programa pequeno como o `kcat` do kutils ocupa cerca de 0,9 MB, sem contar o código do executável, que os processos dividem. Abaixo disso não compensa: com 256 KB de páginas, só iniciar leva 0,5 s, porque as mesmas páginas são comprimidas e lidas de volta o tempo todo.

**O alvo é um limite do processo.** As tabelas do paginador e as bibliotecas crescem com o tempo, e não estão nas páginas. A cada segundo a VM mede quanto ocupa fora delas e, se o total passar do alvo, devolve páginas ao sistema (`Pager::fit`). Entre uma medida e outra pode haver um pequeno excesso.

**Alvos grandes.** Cada página pode ser um mapeamento para o Linux, que aceita 65.530 por processo na configuração padrão. Isso limita a memória a cerca de 177 MB. Para mais, aumente `vm.max_map_count` na máquina. Um alvo maior que isso é reduzido, e um `KYLIX_POOLS` maior é recusado na partida.

**Quando crescer** (`Pager::grow`). A VM tem um objetivo de serviço P99.9: em 99,9% das vezes em que um processo recebe a vez, ele espera menos de 100 µs por memória. Isso dá um orçamento de uma falha a cada 1.000 vezes:

1. Cada 100 µs que um processo espera por uma página, na mesma vez, gasta uma unidade do orçamento (`wait`).
2. Se falta uma página livre e o orçamento acabou, a VM abre mais páginas, 1/8 das ativas e no mínimo 512 KB, e um orçamento novo começa.
3. Se ainda há orçamento, ou se o alvo foi atingido, ela compacta páginas pouco usadas, como descrito abaixo.

Assim, um programa cujos dados parados podem ficar compactados não cresce, mesmo com um alvo grande. A VM não diminui depois de crescer.

O primeiro uso de uma página pega do sistema só os pedaços de 4 KB que ela precisar. O que foi tomado fica com a VM, para ser usado de novo.

**O tamanho da página** decide quanto se move sem necessidade. No ems-bus de teste com 8 MB, um login leva 132 ms com páginas de 16 KB e 13 ms com 4 KB.

Os blocos seguem a ideia do mimalloc:

- **Páginas por tamanho.** Cada página tem blocos de um só tamanho, até 2 KB. Um bloco maior ocupa páginas inteiras.
- **Blocos grandes usados de novo.** Até 16 páginas (64 KB), um bloco liberado deixa suas páginas marcadas como livres, mas ainda no lugar. O próximo bloco daquele tamanho as encontra prontas. Se faltar memória antes, elas servem a outro uso. Sem isso, um programa que cria e larga um buffer a cada volta pedia as mesmas páginas ao sistema toda vez, e metade do tempo de `binary_to_term/1` com 1000 pares era do kernel.
- **Alocar e liberar** é retirar e devolver um bloco na lista da página. O endereço do bloco diz qual é a página.
- **Página vazia.** A página conta os blocos em uso, então a VM sabe na hora quando ela fica livre para qualquer tamanho.
- **Threads.** Só a thread da VM usa os pools. Um bloco liberado por outra entra numa fila que `memory::tick` recolhe a cada segundo.
- **Só os blocos das listas mudam de lugar** (`sparse`). Uma página com um só bloco de outro tipo continua ocupada, mas pode ser compactada.

Um bloco nunca muda de endereço, mas a página de RAM atrás do endereço muda. É o que um sistema operacional faz com a memória virtual, aqui dentro da VM (`mod pools`):

1. **Enquanto há página livre**, nada mais acontece, e o custo é zero.
2. **Quando restam menos de 1/8 das páginas ativas**, a VM passa a observar parte delas, em grupos de 16: ela protege as páginas, e o primeiro uso de cada uma gera uma falha (`SIGSEGV`), que é contada.
3. **Quando não há página livre**, `evict` escolhe os grupos observados com menos usos por tempo e compacta até 32 páginas que ninguém tocou.
4. **Quando o espaço das compactadas enche**, as mais antigas vão para um arquivo, em partes de 32 KB com várias páginas. A gravação corre em paralelo. Uma página sem uso há 30 segundos (`LONG`) vai logo para o arquivo.
5. **Quando alguém usa uma página que saiu**, a falha chama `bring`, que a traz de volta, e a instrução continua como se nada tivesse acontecido.

A compressão tem dois modos. O primeiro (`compress_words`) olha palavras de 8 bytes, porque quase tudo na VM são termos, ponteiros e código: um código de 4 bits diz em que cada palavra se parece com as anteriores. Se o resultado passa de 60% da página, o segundo, no estilo LZ4, também é tentado. Nas páginas do barramento, sobram em média 40% do tamanho.

Três regras poupam o disco:

- **Uma página lida do arquivo não é gravada de novo enquanto não muda.** Ela volta protegida contra escrita, e a cópia no arquivo continua valendo (`Frame::copy`).
- **A leitura começa pequena.** Primeiro são lidos só os setores da página pedida. Se outra página da mesma parte for pedida logo depois, a parte inteira é lida e fica em memória.
- **O arquivo é compactado** (`Pager::tidy`). Uma página que muda deixa um buraco na parte onde estava, e a parte só fica livre quando nenhuma das suas páginas é mais necessária. Por isso, se o arquivo passa de 1,5 vez o necessário, a cada segundo até 32 partes quase vazias têm suas páginas levadas para outro lugar. Se passa de 3 vezes, isso também acontece a cada parte gravada, no ritmo em que os buracos surgem. Cada página no arquivo tem antes dela 8 bytes que dizem de quem ela é. Com 60 mil linhas trocadas 600 mil vezes ao acaso, o arquivo fica em 41 MB em vez de 61, no mesmo tempo. Até 8 MB de partes livres ficam guardados para reuso, e o resto volta para o disco.

**Por que não há leitura antecipada.** Um banco de dados lê os próximos blocos antes de serem pedidos, porque suas varreduras seguem a ordem do arquivo. Isso foi testado aqui: ao pedir uma parte vizinha de outra recente, a VM lia 4 partes de uma vez, com 24 partes em memória em vez de 6. Percorrer uma tabela de 200 mil linhas com 8 MB caiu de 535 para 354 ms, mas ler ao acaso ficou cerca de 5% mais lento, e a carga de usuários do ems-bus andou a metade no mesmo tempo. O arquivo tem as páginas na ordem em que saíram da memória, que só às vezes é a ordem de uso, e as partes trazidas à toa tiram o lugar de outras. Um login com 8 MB faz só umas 5 leituras de disco: o tempo dele está em compactar e descompactar.

O arquivo fica em `/var/tmp`, ou na pasta de `KYLIX_SWAP`. Ele não tem nome e desaparece com o processo. A E/S usa `io_uring` com `O_DIRECT`. O Docker proíbe `io_uring` na configuração padrão, e nesse caso a VM usa `pwrite` e `pread`.

Pontos a conhecer ao mexer nesse código:

- **O paginador não toca na memória que administra**, nem usa o alocador global. Por isso ele pode rodar dentro do tratador de sinal, em qualquer ponto do programa.
- **O kernel não traz páginas de volta.** Uma chamada como `read` com um endereço de página ausente falharia com `EFAULT`. O módulo define `read`, `write`, `recvfrom`, `poll` e outras com os nomes da biblioteca C, e cada uma traz as páginas antes de chamar a original. Uma chamada nova que recebe um ponteiro para o heap, inclusive o nome de um arquivo, precisa entrar na lista `calls!`. Uma chamada usa no máximo um quarto das páginas ativas, e até 1 MB: todas precisam estar presentes juntas. O limite acompanha o número de páginas, que também diminui.
- **Sem `fork`.** Pai e filho teriam as mesmas páginas, e o filho não poderia trazer as que lhe faltam. Os programas externos começam por `posix_spawn`, e a trava do paginador fica presa até o `exec`, para que ninguém retire as páginas dos argumentos. Por isso não use `pre_exec` em um `Command`: ele obriga o Rust a usar `fork`. `erl -detached` se separa antes de os pools existirem (`detach`), e `epmd`, `memsup` e `cpu_sup` não usam pools.
- **A pilha da VM também fica nos pools** (`with_stack`), porque um termo com muitos níveis a faz crescer. Três regras a protegem: os 64 KB de cada lado do topo atual nunca saem (`fixed`), o tratador de sinal usa outra pilha, e `locked` toca nos 64 KB seguintes antes de fechar a trava. Sem essa última, o primeiro uso de uma página com a trava fechada esperaria para sempre.
- **Processos filhos** nascem de uma thread auxiliar (`port_program::launch`), que tem pilha própria: até o `exec`, o filho divide a memória com o pai e não pode usar a pilha dos pools.
- **A memória da OpenSSL** vem dos pools (`for_library`), pedida com `CRYPTO_set_mem_functions` assim que a biblioteca é aberta.
- **Tarefas de arrumação não acordam páginas.** `memory::present` diz se um endereço está em memória. O que passa de tempos em tempos por todos os dados, como `list::cool`, pula o que não está.
- **O que fica fora dos pools:** as tabelas do próprio paginador, a memória interna da biblioteca C e o código do executável e das bibliotecas. O código vem de um arquivo e não muda, então o kernel o descarta quando falta memória e o lê de novo se precisar. Compactá-lo gastaria RAM para guardar o que já está no disco.

`KYLIX_POOLS_REPORT=1` mostra ao terminar quantas páginas foram compactadas, gravadas e lidas, e quanto tempo isso levou.

**Tabelas ETS.** O módulo `ets` separa as operações de uma tabela do modo de guardar as linhas, que é a interface `Rows`. A variável `KYLIX_ETS` escolhe um modo para uma execução:

| Nome | O que é |
|---|---|
| `packed` | O padrão: linhas compactadas em bytes |
| `terms` | Linhas como termos, para comparar |

**Tamanho de uma tabela.** `ets:info(T, memory)` é um contador, mantido quando uma linha é empacotada ou sai, e diz o que a tabela ocupa no Kylix. Há programas que limitam seus caches por ele e o consultam a cada inserção, como o CouchDB, então ele não pode percorrer as linhas nem dizer menos do que o real.

**O que `erlang:memory()` responde.** Os números são reais e custam cerca de 2 µs, porque quase tudo já está contado. `total` são as páginas em uso nos pools (`pools::taken`), inclusive as comprimidas ou em disco. `binary` soma os binários compartilhados (`Bytes`), e `atom`, `code` e `ets` vêm das próprias tabelas. `system` é a soma desses quatro, e `processes` é o resto do total. `process_info(P, memory)` percorre os termos do processo e para em 2 MB, já que uma estrutura com partes em comum pode ser enorme quando vista como árvore. Quem usa esses valores são o Prometheus, o `recon`, o `observer_cli` e o `_system` do CouchDB. O RabbitMQ, por padrão, olha a memória que o sistema operacional informa.

No modo `packed`, o uso decide a forma da linha:

- **Linha nova** entra compactada em um só bloco, sem ponteiros. Inteiros pequenos, átomos comuns e tamanhos ocupam 1 byte.
- **Linha em uso.** Lida duas vezes em pouco tempo ou alterada, volta a ser termo. As leituras seguintes não remontam nada.
- **Linha parada.** Depois de um segundo sem uso, é compactada de novo. São no máximo 256 linhas prontas por tabela.
- **Partes grandes.** Uma parte com mais de 16 KB, ou com mais de 256 bytes e usada também por outros, fica como termo dentro da linha.
- **Busca.** `select` e `match` comparam o padrão com os bytes e só remontam as colunas usadas das linhas que podem servir.
- **Chaves.** A árvore guarda 8 bytes por chave na mesma ordem dos termos (`Order`). Eles são o começo da chave inteira, com todos os elementos de uma tupla ou lista, e quase sempre bastam para comparar sem abrir a linha. Isso importa nos índices do Mnesia, cujas chaves `{Valor, Id}` repetem muito o primeiro elemento.
- **Começo de chave conhecido.** Se o padrão de um `select` ou `match` fixa os primeiros elementos da chave, como `{{Valor, '$1'}}`, a busca vai direto ao trecho da árvore que começa assim (`Limits` e `edge`), nos dois sentidos. É a leitura por índice do Mnesia. Vale para toda tabela, porque todas são guardadas em ordem.
- **Linhas pequenas.** Uma linha de até 21 bytes, como as de um índice, fica dentro da própria árvore, sem um bloco.

### 6.2 Carga de módulos

`load_beam_bytes` lê os chunks e valida o arquivo. As instruções são verificadas, mas **não são guardadas decodificadas**: ficam os bytes originais. Quando algo é chamado no módulo pela primeira vez, `BeamModule::prepare` anota onde cada função começa. Cada função é decodificada só quando ela mesma é chamada, por `Vm::entry`, e vira um `Piece`. Depois de traduzida para operações compactas (seção 7.1), as instruções decodificadas são descartadas. Se `step_proc` ou um stack trace precisar delas, `BeamModule::instructions` as decodifica de novo.

**Duas versões por módulo.** Como no OTP, carregar um módulo de novo deixa a versão anterior em `old_code`: quem a executa continua nela, e as chamadas com o nome do módulo vão para a nova. `Vm::purge` encerra os processos que ainda têm endereços da antiga e libera o código, os literais e as tabelas dela. Fica só a identidade das suas funs (cerca de 500 bytes): elas ainda podem ser comparadas e enviadas, mas chamá-las dá `badfun`. Se o mesmo código for carregado outra vez, ele volta para o mesmo lugar e as funs funcionam de novo. O código que não é usado há tempo não precisa de descarte próprio: suas páginas são comprimidas e vão para o arquivo, como quaisquer outras.

Isso existe porque uma aplicação carrega centenas de módulos e usa poucos. Medindo 309 módulos do OTP, a memória ocupada caiu de 188 MB para 35 MB quando a decodificação passou a ser por módulo. Ao iniciar o Erlang, só 1.302 das 8.799 funções dos módulos em uso são decodificadas. Decodificar por função e guardar uma forma só levou o kproxy de 34 MB para 14,5 MB ao iniciar.

Carregar uma nova versão de um módulo não apaga a anterior. Processos e funções criados com o código antigo continuam nele, como o Erlang exige.

### 6.3 Processos e escalonador

Cada `Process` tem registradores, pilha, caixa de mensagens, dicionário, links e monitores. O laço principal é `run_scheduler`:

```mermaid
flowchart TD
    A["Acordar temporizadores e entregar sinais"] --> B{"Há processo pronto?"}
    B -->|sim| C["Executar o primeiro da fila"]
    C --> D{"Como parou?"}
    D -->|"Yield: fim do turno"| E["Volta ao fim da fila"]
    D -->|"Waiting: receive vazio"| F["Fica fora da fila até chegar mensagem ou prazo"]
    D -->|"Done ou exceção sem tratador"| G["Encerra e avisa links e monitores"]
    E --> A
    F --> A
    G --> A
    B -->|não| H["Dormir até E/S ou próximo prazo"]
    H --> A
```

- **Turnos.** Um processo executa até 2000 chamadas de função e cede a vez. Um laço infinito não trava os outros processos. A contagem é por chamada porque todo laço em Erlang é uma chamada.
- **O tempo das NIFs conta.** Ele é descontado do turno (seção 8.2).
- **Prioridades.** Processos `high` e `max` têm filas próprias (`urgent`) e rodam antes dos outros. Um processo `low` deixa passar até sete vezes os de prioridade normal, para nunca parar de vez.
- **Mensagens.** Enviar é pôr o termo no fim da caixa do destino. Como tudo roda numa thread, o termo é compartilhado e **não copiado**, ao contrário da BEAM. As tabelas ETS são outro caso: veja a seção 6.1.
- **Processos parados custam pouco.** Um processo esperando em `receive` devolve seu conjunto de registradores para uso dos demais (`park` e `unpark`).
- **Campos raros à parte.** Monitores, aliases e opções de `process_flag/2` ficam em `Rare`, que só ocupa memória enquanto tem algo. O dicionário é um vetor ordenado até 32 chaves e uma árvore acima disso. Um processo parado ocupa cerca de 440 bytes.
- **A tabela encolhe.** `Procs` guarda um ponteiro para cada processo, e a memória dele volta quando ele termina. O primeiro lugar vazio é usado antes, para o fim da tabela esvaziar e ser cortado.
- **Índices reaproveitados.** O lugar de um processo encerrado na tabela é usado pelos próximos. O pid nunca se repete, e `pid_to_idx` faz a ligação entre os dois.

### 6.4 Quadros com contador

Uma função como `m([H | T]) -> [H + 1 | m(T)]` chama a si mesma antes de terminar, e cada elemento da lista deixa um quadro na pilha. Esses quadros são todos iguais: mesmo endereço de retorno e mesmo tamanho. Por isso `push_frame` não cria outro: soma 1 ao contador do último (`Frame::again`). Só os registradores Y de cada volta ocupam espaço, lado a lado.

`pop_frame` desfaz uma volta por vez, e o resto da VM não percebe a diferença. As exceções funcionam sem nenhum caso especial.

Na volta, `[y | x0]`, `deallocate` e `return` viram uma única operação, `PutLists`. Enquanto o retorno levar ao mesmo lugar, ela segue montando a lista, sem voltar ao laço do interpretador. Os pedaços de lista são gravados do último elemento para o primeiro, que é justamente a ordem da volta. Um `map` de 3 milhões de elementos gasta na pilha uns 15 bytes por elemento, contra 117 antes.

### 6.5 Exceções

`unwind_exc` procura uma marca de `try` ou `catch` nos registradores Y da função atual. Se não acha, descarta a função da pilha e tenta na que a chamou. Sem nenhum tratador, o processo termina com o motivo da exceção.

Montar um stack trace é caro, e a maioria dos tratadores o ignora. Por isso `raw_stack` guarda só os endereços de retorno. A lista que o programa vê é feita por `cook`, quando o código a pede.

### 6.6 Início do sistema

O executável é um só, com vários nomes, como o BusyBox. `main` olha o nome com que foi chamado: `erl`, `erlc`, `escript`, `epmd`, `kylix` ou `kylix_vm`. Como `kylix`, chama `kylix_build:main/0`. Em um executável criado por `kylix build`, inicia o programa que está dentro dele. Como `erl`, faz o papel do `erlexec`: monta os argumentos e cria o primeiro processo em `erl_init:start/2`. Daí em diante é tudo código do OTP: o `init` lê o arquivo `.boot`, sobe o carregador de código, o logger, o `kernel` e a `stdlib`. Releases feitas com `relx` começam do mesmo jeito.

Os módulos do ERTS (`erlang`, `init`, `prim_file` e outros) vão embutidos no executável. A opção `-main` é executada por `kylix_boot:main/0`.

| Opção | Efeito |
| :--- | :--- |
| `-pa DIR` | Acrescenta uma pasta de `.beam`. Os módulos do OTP têm prioridade sobre ela |
| `-main M [args]` | Chama `M:main([args])` |
| `-run M F [args]` | Chama `M:F()`, ou `M:F([args])` se houver argumentos |
| `-eval "EXPR"` | Avalia uma expressão |
| `-print` | Imprime o resultado |

## 7. O interpretador e suas otimizações

A VM tem **dois interpretadores** que cooperam:

| | `run_compact` | `step_proc` |
| :--- | :--- | :--- |
| Papel | Caminho rápido | Caminho completo |
| Lê | Operações compactas (`Op`) | Instruções BEAM decodificadas (`Instr`) |
| Cobre | As instruções mais usadas, nos casos comuns | Todas as instruções suportadas, inclusive erros |

A execução começa sempre em `run_compact`. Diante de algo que não sabe fazer, ele para **antes** de alterar qualquer coisa e devolve `Stop::Slow`. O `step_proc` executa aquela mesma instrução e o controle volta ao caminho rápido.

Esse contrato é o que mantém a VM simples de evoluir. O caminho rápido nunca precisa tratar erros: na dúvida, desiste. Só existe uma implementação de cada mensagem de erro.

### 7.1 Código compacto

Na primeira chamada de uma função, `Compact::grow` traduz suas instruções em operações `Op` de 16 bytes, todas do mesmo tamanho, em sequência na memória. O primeiro operando e a distância de um salto têm 16 bits. Uma instrução com algo que não cabe vira `Do::Slow` e fica com o `step_proc`. As operações de uma função nunca mudam de lugar, os saltos são distâncias dentro dela, e uma chamada a outra função do módulo guarda o endereço do destino na primeira vez. Os operandos já estão resolvidos em números:

```text
bits 0-1   de onde vem: registrador X, registrador Y ou constante do módulo
bit  2     este é o último uso do registrador
demais     índice
```

Um salto por mais de 32.767 operações, que só existe em funções com milhares de cláusulas, também fica com o `step_proc`. As exceções são os destinos de um `select_val` e as chamadas, que têm a posição completa.

A operação só guarda de que instrução veio quando isso é usado o tempo todo, como nas chamadas. Nas outras, `Compact::pc` procura.

Uma comparação com constante sempre tem o registrador primeiro (`1114111 >= X` vira `X =< 1114111`, com `Gt` e `Le`). Em `unicode_util`, que tem milhares de constantes, o número delas não cabia nos 16 bits, e cada letra de cada texto passava pelo `step_proc`.

Os registradores de floats do compilador oficial são os últimos registradores X. As mesmas operações servem para os dois, e não há movimento entre tipos de registrador.

Ler um operando é escolher um endereço base e somar um índice, sem testar o tipo do operando. Os rótulos viram a posição da operação de destino.

Depois da tradução, `join` junta grupos que aparecem sempre seguidos em uma só operação: várias cópias (`Moves`), cópias e uma chamada (`MovesCall`), os elementos de uma tupla (`Elements`). Antes disso, cópias eram 30% das operações executadas. As operações originais continuam no lugar, porque um salto pode chegar ao meio do grupo.

### 7.2 Análise de último uso

A função `liveness` percorre cada função de trás para frente e descobre quais registradores ainda serão lidos após cada instrução. Se um registrador não será mais lido, sua leitura recebe a marca `LAST`.

Com a marca, o valor é **movido** em vez de copiado, e o contador de referências não muda. A consequência maior vem depois: se um mapa, uma tupla ou uma lista chega a uma operação com um único dono, ninguém mais pode observá-lo. A VM então **altera o valor no lugar**, e o programa vê o mesmo resultado de uma cópia.

```erlang
%% Se M não é usado depois daqui, o mapa é alterado sem copiar nada
M#{contador := N + 1}
```

É a mesma ideia das linguagens Koka e Lean. Nenhuma anotação no código Erlang é necessária.

**Um registrador esquecido não é um dono.** Uma função que recebeu o mapa em `{x,1}` pode deixá-lo ali ao retornar, e ninguém mais lê aquele registrador. O contador diz dois donos, e `M#{n => maps:get(n, M, 0) + 1}` copiava o mapa. Ao traduzir `put_map`, a VM anota o primeiro registrador X que ninguém mais lê. Só quando o contador passa de um, ela procura o mesmo mapa dali em diante e apaga essas sobras. A linha acima caiu de 301 para 36 ns, contra 59 no Erlang oficial.

#### Um valor dentro de um record ou de um mapa

Só o último uso não basta quando o dado está dentro de outro:

```erlang
S#st{itens = setelement(I, S#st.itens, V)}
```

A leitura de `S#st.itens` cria um segundo dono: o record ainda tem a tupla. `setelement` teria de copiá-la inteira, e logo depois o record perderia a antiga. A função `takes` resolve isso. Para cada leitura de um lugar (campo de tupla ou chave de mapa), ela segue todos os caminhos a partir dali e procura o que acontece com o record ou mapa:

| No caminho | Resultado |
| :--- | :--- |
| Uma alteração dá outro valor ao mesmo lugar | O caminho está resolvido: ninguém viu o valor antigo |
| O record ou mapa é copiado para outro registrador | Os dois passam a ser seguidos |
| Teste de tipo, tamanho, marca ou existência de chave, ou leitura de **outro** lugar | Não importa, segue adiante |
| Ele é devolvido, guardado, passado a uma função, ou o lugar é lido de novo | A leitura continua sendo uma cópia |
| Um tratador de exceções da função precisa dele | Idem |
| Ele não é mais necessário | O caminho está resolvido |

Se todos os caminhos se resolvem, a operação (`Element`, `GetMap` ou `GetMaps`) recebe uma marca em `flag` e **retira** o valor, deixando `[]` no lugar. Isso só acontece se, naquele momento, o record ou mapa tiver um único dono; num mapa, também cada nó da árvore até a chave (`TermMap::take`). Se houver outro dono, a VM copia a referência, como antes. As duas verificações são necessárias: a análise cuida de quem lê o registrador, e o contador cuida de quem guardou o dado em outro lugar.

**Chaves em variáveis.** Em `M#{K := f(map_get(K, M))}`, a análise segue também quais registradores contêm a chave. Os que contêm o mapa se somam quando dois caminhos se juntam (basta um deles o ter), e os que contêm a chave se cruzam (só valem se todos a têm). Duas chaves diferentes no texto podem ser iguais ao executar. Por isso `#{K1 := A, K2 := B} = M` não retira nada, e a leitura de uma chave que não se sabe ser outra conta como leitura da mesma.

**O compilador ajuda.** `maps:put/3` vira `put_map_assoc`, e a chamada fica só para o caso de erro. Depois de `maps:get/2`, que falha se o argumento não for mapa, `known_facts` já sabe que ele é, e o caminho de erro some. É o que deixa `maps:put(K, f(maps:get(K, M)), M)` se resolver. `maps:update_with` ganha sem nenhum tratamento especial, por ser compilado pelo Kylix.

Tempo para alterar um elemento do dado de dentro, com 1.000 elementos, em nanossegundos:

| Dado | Antes | Agora | OTP 29 |
| :--- | ---: | ---: | ---: |
| Tupla em record | 11.600 | 30 | 280 |
| Mapa em record | 155 | 43 | 31 |
| Tupla em mapa | 11.700 | 45 | 120 |
| Mapa em mapa | 170 | 55 | 155 |
| Mapa em mapa, com `maps:get` e `maps:put` | 180 | 66 | 36 |
| Mapa em mapa, com `maps:update_with` | 220 | 118 | 34 |

O custo da análise é pequeno: ela só começa se houver adiante uma alteração que sirva.

**Limite importante: `gen_server`.** O OTP guarda o estado antigo durante cada callback, para passá-lo a `terminate/2` em caso de falha. Então o estado que chega a `handle_call/3` tem sempre dois donos, e o primeiro nível é copiado. O ganho aparece em laços próprios, acumuladores, analisadores e compiladores.

### 7.3 Chamadas ligadas

Chamar `lists:map/2` exige descobrir o módulo pelo nome e a função pela tabela de exportações. Cada ponto de chamada guarda o destino que encontrou (`Link`), junto da versão do código. A versão, `code_version`, muda sempre que algum módulo é carregado, e então os destinos são procurados de novo.

Para as BIFs mais usadas, o ponto de chamada guarda um ponteiro para a função Rust. A lista está em `direct`, em `kylix_bif.rs`. Essas funções recebem **a posse** dos argumentos, e assim `lists:reverse/2`, por exemplo, muda os elementos de um pedaço para outro sem mexer em contadores.

Uma chamada a `fun erlang:binary_to_integer/1`, ou outra fun de uma função exportada, também usa um `Link`: ele lembra a última que passou por ali e a sua BIF. É como o `json` converte cada número.

**JSON.** `json:decode/1` e `json:encode/1` têm uma versão na VM (`read_json` e `write_json`), usada até 1 MB de texto. O que ela não resolve volta para o `json.erl` do OTP, que dá o erro de sempre: texto inválido, inteiros com mais de 18 dígitos, valores que não viram JSON. As funções com callbacks (`decode/3`, `encode/2`) continuam em Erlang.

| | Antes | Agora | Erlang oficial |
| :--- | ---: | ---: | ---: |
| `decode/1`, por byte | 19 a 20 ns | 3,5 a 3,9 ns | 4,1 a 4,9 ns |
| `encode/1` até um binário, por byte | 38 ns | 3,3 ns | 7,0 ns |
| 854 KB de texto, já lidos | 4,0 MB | 3,1 MB | 4,4 MB |

- Os valores ficam em uma pilha só, e um objeto ou uma lista leva os seus ao fechar. Uma chave que se repete, como o `"name"` de cada item de uma lista, fica uma vez na memória: uma tabela de 64 posições guarda as últimas.
- `encode/1` devolve o texto inteiro em um binário. O OTP promete só um `iodata()`, e o dele é uma lista de partes: um programa que olha dentro dessa lista vê a diferença. Com `iolist_to_binary/1`, `gen_tcp:send/2` ou o Cowboy, o resultado é o mesmo.
- `make test-json` compara as duas versões, e os dois Erlangs, em 6.000 textos alterados ao acaso e 1.000 valores sorteados.

Uma chamada a uma fun local lembra a última função que passou por ali (`Link::label`). Em `lists:foldl/3` e nas outras funções de lista é sempre a mesma, e procurar de novo o módulo e a função custava 11% do tempo.

Uma função de `direct` devolve `None` quando não pode atender. Nesse caso os argumentos precisam estar intactos, porque a versão completa da BIF será chamada com eles.

#### Mover um termo em duas metades

Um termo tem 16 bytes. Se ele for escrito em pedaços (o tipo, depois o valor) e lido inteiro logo em seguida, o processador precisa esperar a escrita terminar. Por isso as operações leem e escrevem sempre duas metades de 8 bytes (`Raw`, com `take_raw`, `copy_raw` e `put_raw`). Uma atribuição comum de Rust em `SetElements` escondia essa espera: trocá-la deixou a atualização de records 16% mais rápida.

#### Construir um binário

A instrução da BEAM descreve cada parte do binário com termos: o tipo, as opções, o tamanho. `Segment` guarda isso já decidido na tradução. Em `<<A/binary, X>>`, os bytes novos vão para depois dos de `A`, sem copiar os antigos. Se `A` não será mais usado e ninguém mais o tem, até o seu bloco é aproveitado (`BinVal::grow`), mesmo quando ele termina no meio de um byte. O teste `binary_growth` confere que outros donos de `A` não veem mudança. Inteiros de tamanho conhecido que vêm seguidos são juntados em até 64 bits antes de ir para a memória.

#### Desvios curtos

Ao traduzir, `shorten` troca um desvio para outro desvio pelo destino final. Um desvio para o fim da função (retornar, ou chamar outra por último) vira o próprio fim. Devolver o quadro e retornar são uma operação só (`Leave`). Cada operação custa perto de 1 ns, então o que vale é executar menos delas.

#### Mapas

Um mapa com até 32 chaves é uma sequência de pares em ordem, com 32 bytes por par. Com mais, é uma árvore balanceada. Em um mapa grande com chaves inteiras, a procura desce sem desvios: a comparação escolhe o endereço, e o processador não tem o que adivinhar. Com chaves ao acaso em 100 mil elementos, cada leitura caiu de 275 para 180 ns.

Criar um com várias chaves de uma vez (`#{a => 1, b => 2, ...}`, `maps:from_list/1`) não insere uma por uma: com as chaves em ordem, `map_of` monta a árvore pronta, sem procurar nem balancear. O compilador já emite as chaves constantes em ordem. Ler várias chaves (`GetMaps`) não pede memória quando são até oito.

### 7.4 Resumo das técnicas

| Técnica | Onde está | Inspiração |
| :--- | :--- | :--- |
| Decodificação por função, sob demanda | `Vm::entry`, `Piece` | Compilação preguiçosa do V8 |
| Operações de tamanho fixo com operandos resolvidos | `Compact`, `Translator` | [Wasmi](https://wasmi-labs.github.io/blog/posts/wasmi-v2.0/) |
| Último uso e alteração no lugar | `liveness`, `LAST` | Contagem de referências de Koka e Lean |
| Valor retirado do record ou mapa antes de ser trocado | `takes` | *Reuse* e *borrowing* de Koka e Lean |
| Funções pequenas copiadas, com a chamada só para o erro | `small_calls` | *Partial inlining* do GCC e do LLVM |
| Destino guardado no ponto de chamada | `Link`, `direct` | *Inline caches* de JavaScript |
| Páginas por tamanho de bloco | `memory` | mimalloc |
| Memória fixa, páginas compactadas e arquivo | `memory::pools` | A memória virtual do Linux, com zswap |
| Operações vizinhas em uma só | `join` | *Superinstructions* de Forth |
| Desvios que vão direto ao destino | `shorten` | *Jump threading* do GCC e do LLVM |
| Quadros iguais com um contador | `push_frame`, `PutLists` | |
| Stack trace sob demanda | `raw_stack`, `cook` | A própria BEAM |
| Comparação de átomos pelos 8 primeiros bytes | `cmp_atoms` | |
| Código de máquina a partir de peças copiadas | `jit`, `stencils` | *Copy-and-patch* de Xu e Kjolstad, e o CPython |
| BIFs que só devolvem um valor, chamadas do código de máquina | `direct`, `plain` | |
| O laço continua no mesmo quadro | `way` | *Loop inversion* do GCC e do LLVM |
| Escolha entre muitos valores por metades, no próprio código | `Do::Select` | Busca binária |
| Páginas de blocos grandes usadas de novo como estão | `memory` | |
| Cadeias `.filter().map()` em um laço só (`.ks`) | `kylix_ks` | *Fusion* do Haskell |
| Funs que só são chamadas viram chamadas | `without_funs` | *Lambda lifting* e *call-pattern specialisation* |
| Compreensões que contam, somam ou crescem um binário | `comp_kind` | *Deforestation* |

### 7.5 Desempenho

Medições de 26/12/2026, com `make bench`, contra o OTP 29.2.1 com JIT, em milissegundos por teste. Valores menores são melhores. Elas servem de ordem de grandeza e variam com a máquina.

| Teste | OTP 29 | Kylix | Kylix ÷ OTP |
| :--- | ---: | ---: | ---: |
| Criar e encerrar processos | 8,4 | 3,8 | 0,5 |
| Trocar mensagens | 11,0 | 6,1 | 0,6 |
| Contas com floats | 3,9 | 2,3 | 0,6 |
| Mapas pequenos | 2,6 | 1,6 | 0,6 |
| Chamar um `gen_event` | 2,8 | 2,9 | 1,0 |
| Laço com inteiros | 0,9 | 1,2 | 1,3 |
| Escolher por átomo (`case`) | 0,3 | 0,4 | 1,5 |
| Alterar um record | 0,4 | 0,7 | 1,9 |
| Lançar e capturar exceção | 2,2 | 4,7 | 2,1 |
| `fib(25)` | 0,3 | 0,8 | 2,3 |
| Percorrer um binário | 0,1 | 0,2 | 2,4 |
| `term_to_binary` e a volta | 1,7 | 4,1 | 2,4 |
| ETS | 0,9 | 2,3 | 2,6 |
| Construir um binário byte a byte | 0,5 | 1,4 | 2,9 |
| Somar uma lista com `lists:foldl` | 0,4 | 1,1 | 3,1 |
| JSON | 0,5 | 1,4 | 3,1 |
| Listas de caracteres (`string`) | 0,3 | 1,1 | 3,7 |
| `io_lib:format` | 1,3 | 5,6 | 4,2 |

Em 30 testes, a média geométrica é 1,8 vez o tempo do OTP (2,8 na versão 1.0.3, 3,4 na 1.0.2 e 3,9 na 1.0.1). O Kylix ganha onde evita cópias e perde onde o trabalho por elemento é mínimo: o contador de referências, que a BEAM oficial não tem, passa a ser a maior parte do custo.

Um teste isolado pode variar sem que o código mude. O caso mais forte era `maps:get` em mapas grandes, que ia de 2,5 a 3,8 ms com a mesma fonte. A causa era o acerto do processador ao prever desvios, e sumiu com a descida sem desvios. Ao medir uma mudança, olhe a média.

**Quanto custa um alvo pequeno.** O ems-bus com 100 mil usuários na memória, consultado por LDAP em uma conexão. São as medianas, em milissegundos:

| `KYLIX_TARGET` | Memória do contêiner | Busca de um usuário novo | Login |
| :--- | ---: | ---: | ---: |
| 8 MB | 12 MB | 604 | 24 |
| 12 MB | 16 MB | 127 | 6,1 |
| 16 MB | 20 MB | 78 | 1,4 |
| 24 MB | 29 MB | 36 | 1,1 |
| 32 MB | 37 MB | 33 | 1,0 |
| 64 MB | 71 MB | 29 | 0,8 |
| OTP 29 | 306 a 707 MB | 8,6 | 0,16 |

O custo depende do que uma operação usa, e não do tamanho dos dados. Quando esse conjunto cabe nas páginas ativas, aqui por volta de 24 MB, mais memória quase não ajuda. Quando não cabe, cada operação traz de volta o que a anterior expulsou.

### 7.6 Código de máquina: o JIT

A VM tem, desde a versão 1.0.3, um JIT do tipo [copy-and-patch](https://arxiv.org/abs/2011.13127), a técnica que o CPython 3.13 também usa. A VM não sabe montar instruções do processador. Ela copia peças prontas, uma por operação, e preenche os números que faltam.

```mermaid
flowchart LR
    V["kylix_vm.rs<br/>módulo stencils"] -->|"rustc --cfg stencils"| O["stencils.o"]
    O -->|"boot/kylix_stencils.erl"| B["stencils.bin<br/>629 peças, 174 KB"]
    B -->|"include_bytes!"| K["kylix_vm"]
```

**As peças** são funções Rust no módulo `stencils`, no fim de `kylix_vm.rs`. O que muda de uma cópia para outra (o registrador, a constante, para onde ir) aparece como um símbolo que não existe, e o `rustc` deixa anotado onde ele ficaria. O `kylix_stencils.erl` lê essas anotações no arquivo objeto e recusa uma peça que não possa ser copiada. As peças vêm de `rustc`, já otimizadas, e não há montador na VM.

**Registradores.** As peças usam a convenção de chamada `rust-preserve-none`, na qual ninguém guarda registradores para ninguém. O que todas usam fica sempre no mesmo lugar: os registradores X em `rdi`, os Y em `rsi`, o processo em `rdx`, as reduções em `rcx`, a VM em `r8` e a operação em `r9`. Só `kx_enter`, a entrada, salva os registradores do chamador, uma vez. Essa convenção ainda não é estável no Rust. Por isso, a compilação das peças, e só ela, usa `RUSTC_BOOTSTRAP=1`.

**O que é escrito à mão.** `Maker` escreve direto em bytes as operações que mais aparecem no código: copiar, comparar com constante, testar o tipo, ler um elemento de tupla, `N + 1`, criar tuplas de até 8 elementos e trocar valores em um record de um dono só, separar uma lista em cabeça e cauda, e escolher entre até 64 valores. Cada uma tem poucas instruções no caso comum, e o raro vai para uma rotina compartilhada (`kx_release`, `kx_cons`, `kx_tuple`, `kx_split`, `kx_uncons`, em assembly). Para escolher a forma mais curta, `make` guarda o que já sabe: que registradores têm só valores simples, inclusive os Y depois de uma chamada, e o tamanho do quadro.

**O quadro de um laço.** Uma função que se chama por último devolvia o seu quadro e, no começo da volta seguinte, pedia outro igual. `way` procura o caminho do começo da função até onde ela pede o quadro. Se ele só testa registradores ou separa uma lista, `make` repete esses testes no fim do laço e continua no mesmo quadro. O caminho original fica para quando um teste falha. `lists:foldl` caiu de 298 para 217 instruções por elemento só com isso.

**Retornos e chamadas.** O endereço de retorno guardado na pilha já traz a posição no código de máquina, em uma palavra. Uma chamada vai direto à função que já tem código.

**Quem ganha código de máquina.** Quando um processo termina sua vez (2.000 chamadas), `sample` anota a função em que ele estava. Depois de 2 vezes com 64 MB ou mais, e de até 16 vezes com 8 MB, `make` traduz a função. As operações onde ela começa e onde uma chamada retorna viram `Do::Native`, e é por elas que o interpretador entra no código. O código fica em uma região de 1/16 do alvo de memória, entre 256 KB e 4 MB, que nunca é gravável e executável ao mesmo tempo. Quando ela enche, o que falta segue interpretado. Depois de 64 funções recusadas, `drop_machine_code` esvazia a região e a contagem recomeça: as funções do início de um programa, que compilam e carregam módulos, não ocupam o lugar das que ele usa depois. Com 8 MB, depois de uma partida pesada, `fib(27)` caiu de 5,5 para 1,5 ms.

**O interpretador continua completo.** Cada peça trata só o caso comum. No resto, há dois caminhos, e nenhum repete a lógica das operações:

| Caminho | O que é |
| :--- | :--- |
| `help::<DO>` | O próprio `run`, compilado só para uma operação. Não há escolha a fazer, e o custo é de uma chamada |
| `one` | O interpretador executa uma operação, com todos os seus casos, e devolve o ponto em que o código continua |

**Peças grandes não são copiadas.** Separar uma lista ocupa cerca de 700 bytes. Na primeira versão, cada função levava a sua cópia: 12 KB por função, que não cabiam no cache do processador, e o ganho no compilador era zero. Hoje essas peças existem uma vez na região, e quem precisa delas põe o endereço da operação em um registrador e chama (`Maker::share`). O código ficou com menos da metade do tamanho.

**O que se ganha,** com o alvo em 64 MB, na mesma VM 1.0.4:

| Programa | Sem JIT | Com JIT |
| :--- | ---: | ---: |
| Escolher por átomo (`case`) | 2,1 ms | 0,3 ms |
| Laço com inteiros | 5,6 ms | 1,2 ms |
| Alterar um record | 2,6 ms | 0,7 ms |
| `lists:foldl` | 4,0 ms | 1,1 ms |
| Percorrer um binário | 0,7 ms | 0,2 ms |
| `fib(25)` | 2,2 ms | 0,8 ms |
| JSON | 2,3 ms | 1,4 ms |
| `io_lib:format` | 7,0 ms | 5,4 ms |
| Compilar `lists` repetidas vezes na mesma VM | 163 ms | 115 ms |
| Compilar `lists` uma vez | 430 ms | 390 ms |
| O mesmo, com 8 MB | 820 ms | 830 ms |

Cálculo puro fica de 2 a 6 vezes mais rápido, e a média dos 30 testes cai 38%. O compilador ganha 29% depois de aquecido. Em uma compilação avulsa o ganho é pequeno, porque a maior parte do tempo passa antes que as funções mereçam código. Com 8 MB, a troca de páginas domina e o JIT não ajuda.

**Para investigar:** `KYLIX_JIT=0` desliga, `KYLIX_JIT=log` mostra cada função traduzida e `KYLIX_JIT=all` traduz tudo à primeira vista, com vezes de 97 chamadas. O `make test-jit` roda as suítes nesse último modo. Em outros processadores que não o x86-64, a VM só interpreta.

### 7.7 Onde está o resto do tempo

Medições de 26/12/2026, para escolher o próximo trabalho. As contagens e a memória são da versão 1.0.3, com a VM instrumentada e sem JIT. O compilador aqui é o próprio Kylix compilando `lists` e `erl_scan`; o ems-bus é o teste `test-emsbus-vm`, com pouca carga.

**A distância em um programa real.** O mesmo compilador leva cerca de 31 ms por módulo no Erlang oficial e 115 ms no Kylix 1.0.4 (165 ms na 1.0.3): 3,7 vezes. É mais do que a média dos 30 testes (1,8), que inclui os casos em que o Kylix ganha.

**O custo é o número de instruções.** O processador usado nas medições executa de 5 a 6 instruções por ciclo no código do Kylix, perto do seu máximo. Ele quase nunca espera pela memória ou erra um desvio. O que torna um programa mais rápido é executar menos instruções. O `perf` por ciclos engana aqui: a amostra cai na instrução que termina depois da lenta. Duas vezes ele apontou uma espera que, corrigida, não mudou o tempo. O que funciona:

- `perf record -e instructions:u`, para saber em que função estão as instruções;
- o `gdb` executando uma instrução por vez, para listar todas as de uma volta do laço;
- contar por que o código de máquina é deixado: cada saída custa perto de 20 ns. Foi assim que `is_integer/3`, os números de 6 bits do `base64` e 80 BIFs apareceram.

Instruções por elemento, antes e depois: `lists:foldl`, de 385 a 184; `[X * 2 || X <- L]`, de 259 a 136; `S#st{a = A + 1, b = B + A}`, de 324 a 120.

**O que foi tentado e não ficou:** escrever um termo com uma instrução de 16 bytes, páginas grandes do sistema, observar mais vezes quem está executando, e uma peça para ler várias chaves de um mapa de uma vez. Nenhum deu ganho, e o último ficou 4% mais lento do que a busca que já existia.

**Contagens evitáveis.** Uma referência contada ao copiar um registrador ou ler um campo, e que morre sem ser guardada enquanto ainda há outro dono, poderia ter sido só emprestada:

| | Compilador | ems-bus |
| :--- | ---: | ---: |
| Referências contadas | 33,7 milhões | 8,7 milhões |
| Morrem na mesma função | 43% | 54% |
| Morrem em outra função | 27% | 22% |

São muitas, mas emprestar quase não ajudaria. Um protótipo da análise, feito na 1.0.4 e parecido com `takes`, seguiu por todos os caminhos cada valor lido de uma tupla ou lista. Ele procurava os que são só examinados enquanto o dono continua vivo, sem sair da função. Compilando `lists` e `erl_scan`:

| | Referências |
| :--- | ---: |
| Contadas ao todo | 10,0 milhões |
| Que poderiam ser emprestadas | 0,38 milhão (3,8%) |
| Destas, só se uma BIF ou chamada pudesse vir no meio | 0,02 milhão |

O ganho seria perto de 0,3% das instruções, e não os 8% estimados antes. Quase todo valor lido vai para outra função ou para dentro de outro termo, e aí precisa mesmo de um dono.

O que custa é terminar os valores: desmontar listas e tuplas soma cerca de 13% das instruções do compilador. Uma versão mais curta dessas rotinas deu 0,25% e não ficou. O resto está espalhado: 69% das instruções estão no código Rust da VM, em dezenas de funções, e só uma passa de 4,5%.

**Memória em uso,** com o alvo em 64 MB:

| | Compilador | ems-bus |
| :--- | ---: | ---: |
| Total | 21,2 MB | 38,2 MB |
| Operações (`Op`, então com 24 bytes; hoje com 16) | 3,4 MB | 7,6 MB |
| Tabela de instrução para operação (`Compact::at`) | 1,6 MB | 3,6 MB |
| Tuplas (16 bytes por elemento) | 3,4 MB | 2,7 MB |

O código traduzido ocupa de 24% a 29% da memória, mais do que as tuplas.

## 8. BIFs, NIFs e as bibliotecas do OTP

### 8.1 O que é nativo

As bibliotecas têm código Erlang e código C. A VM usa o Erlang original e fornece em Rust só a parte C. A função `is_native` decide, para cada `Módulo:Função/Aridade`, se a implementação está em `kylix_bif.rs`:

- todo o módulo `erlang` e os outros módulos embutidos no ERTS, listados em `PRELOADED`;
- funções específicas de módulos mistos, listadas em `otp_native::is_native`. De `lists`, por exemplo, `reverse/2` e `keyfind/3` são nativas, enquanto `map/2` roda o código Erlang.

### 8.2 Caminho de uma chamada

```mermaid
flowchart TD
    A["chamada M:F(Args)"] --> B{"is_native?"}
    B -->|não| C["entra no código BEAM do módulo"]
    B -->|sim| D{"está em direct?"}
    D -->|sim| E["função Rust ligada ao ponto de chamada"]
    E -->|None| F["try_bif"]
    D -->|não| F
    F --> G["bif_erlang, bif_lists, bif_maps, ets::call..."]
    C -->|"módulo ausente"| H["error_handler do OTP tenta carregar"]
```

Uma BIF devolve `Ok(termo)` ou `Err(Exc)`. O `bif_error` completa o erro com o nome da função e os argumentos, para que o stack trace seja igual ao do OTP.

As NIFs seguem outro caminho. Ao decodificar um módulo listado em `NIF_LIBS`, como `prim_file`, a VM troca o corpo de cada função nativa por uma instrução interna, `OP_NIF`, que chama a implementação em Rust. Quando o módulo chama `erlang:load_nif/2`, a ligação já está feita, e a BIF só confirma que a biblioteca é conhecida.

#### Chamadas lentas

A VM tem uma thread só. Uma função nativa que espera o disco, ou que calcula por muito tempo, pararia todos os processos. Por isso ela pode responder depois: deixa em `Vm::slow` um trabalho, e o processo que chamou dorme na própria instrução `OP_NIF`. Uma thread do submódulo `aside` faz o trabalho e acorda o `poll` da VM. Quando o processo volta a rodar, a mesma instrução encontra a resposta e segue.

| O quê | Quando vai para uma thread |
| :--- | :--- |
| `read` e `pread` | Quando os dados não estão na memória do Linux. A VM pergunta antes com `preadv2` e `RWF_NOWAIT`, que não espera. O caso comum continua sem thread |
| `write`, `pwrite` e `read_file` | A partir de 1 MB, uma parte de 1 MB por vez |
| `sync` e `datasync` | Sempre |
| Abrir um *pipe* ou dispositivo | Sempre, porque abrir pode esperar o outro lado |
| `pbkdf2_hmac`, gerar chaves RSA e DH, hash a partir de 1 MB | Sempre |
| Nomes no DNS | Sempre, em até 4 threads próprias |

São até 10 threads, criadas quando há trabalho e encerradas após 1 segundo sem nada. Um programa que não usa nada disso não tem nenhuma.

**A thread nunca toca na memória da VM.** As páginas somem e voltam, e a thread poderia tirar uma página entre a VM trazê-la e o Linux usá-la. O que a thread usa é criado com `memory::outside`, que aloca pelo `malloc` comum, e os dados passam em cópias de até 1 MB. Um termo pode viajar dentro do trabalho, mas só a thread da VM olha para ele. Cada parte volta ao sistema assim que é liberada, porque o que ficasse no `malloc` seria tirado das páginas da VM.

**Uma NIF paga pelo tempo que gasta.** O módulo `crypto` entrega 20 KB por vez à função nativa. Se cada chamada contasse como uma só no turno, milhares delas em seguida parariam os outros por 190 ms. O tempo de cada NIF é descontado do turno, que assim fica perto de 1 ms.

Maior espera de outro processo enquanto um deles faz a operação:

| Operação | Antes | Agora |
| :--- | ---: | ---: |
| Abrir um *pipe* sem ninguém do outro lado | 982 ms | 0,8 ms |
| Gerar uma chave RSA de 4096 bits | 666 ms | 5 ms |
| `pbkdf2_hmac` | 177 ms | 0,7 ms |
| Hash de 100 MB | 193 ms | 2 ms |
| Cem gravações com `sync` | 88 ms | 1,8 ms |
| Ler um arquivo de 256 MB | 382 ms | 35 ms |

O custo é de cerca de 0,1 µs em uma leitura ou gravação pequena (de 0,62 para 0,72 µs) e 0,7 µs para abrir um arquivo.

#### Funções que param no meio

Ler um termo ou uma tabela não pode ir para uma thread, porque ela usaria a memória da VM. Para esses casos há o submódulo `fiber`: a função nativa roda em uma pilha própria e, a cada 1 ms, troca de pilha e devolve a vez. O processo continua na fila, e no próximo turno dele a função segue de onde parou. É tudo a mesma thread, então ela usa termos, átomos e tabelas como qualquer outra.

```mermaid
sequenceDiagram
    participant E as Escalonador
    participant F as Função, na pilha dela
    E->>F: fiber::long
    F-->>E: passou 1 ms (kylix_switch)
    Note over E: outros processos rodam
    E->>F: go_on
    F-->>E: resultado em x0
```

O algoritmo continua escrito como um laço ou uma recursão comum. Só diz de vez em quando quanto trabalhou, com `fiber::work(ns)`, e ali pode parar. A BEAM faz o mesmo com máquinas de estado escritas à mão para cada função.

| Função | Quando usa |
| :--- | :--- |
| `term_to_binary`, `binary_to_term` | Termo com mais de 100 partes, binário a partir de 64 KB |
| `binary:split`, `match`, `matches`, `copy` | A partir de 64 KB (`copy/1`, de 512 KB) |
| `list_to_binary`, `iolist_to_binary`, `iolist_size`, `iolist_to_iovec` | Mais de 10 mil elementos ou 512 KB |
| `re:run` | Texto a partir de 4 KB, ou depois de 5 mil passos. O curto tenta antes sem a pilha e, se passar disso, recomeça nela |
| `ets:insert` de uma lista e as funções que percorrem a tabela | Mais de 1000 linhas |

Os cuidados:

- **Uma tabela continua sendo vista inteira.** A função que percorre ou preenche uma tabela a tira de `Vm::ets_tables`. Se outro processo quiser essa tabela no meio, `free_table` termina o que falta na hora. Ninguém vê a metade de um `insert`.
- **Um processo que termina** no meio também termina a função antes, para que nada fique pendurado na pilha dela.
- **A pilha tem 256 MB de endereços, e não de memória.** Só o que é usado ocupa páginas, em geral 8 KB. Uma recursão com mais de 256 KB continua na pilha da VM (`fiber::there`), que tem 16 GB e vai para o disco se preciso, mas ali não para.
- **O compilador do Rust não pode supor nada.** Enquanto a função espera, outros mudam a `Vm` que ela tem por referência. O campo `moves` tira dessa referência as promessas que o LLVM usaria para guardar valores em registradores.
- **Os argumentos não mudam de lugar.** O vetor deles passa para a `Fiber` quando ela para, e a função continua com o mesmo endereço.
- **O código de máquina** chama as BIFs com os argumentos nos registradores, e ali não dá para parar. Quando o trabalho é grande, a chamada direta desiste e a mesma instrução é feita pelo caminho comum.

Liberar uma lista enorme também é trabalho. Depois de mil pedaços, `bury` guarda o resto em `LATER`, e o escalonador libera até 1 ms dela por turno.

Maior espera de outro processo, com `KYLIX_TARGET=256MB`, e o tempo da própria operação:

| Operação | Espera antes | Agora | Tempo antes | Agora |
| :--- | ---: | ---: | ---: | ---: |
| Três `binary:copy` de 200 MB | 817 ms | 12 ms | 817 ms | 666 ms |
| `binary:split` em 37 MB, 6 milhões de partes | 596 ms | 10 ms | 592 ms | 337 ms |
| `binary:matches` no mesmo texto | 1660 ms | 15 ms | 1654 ms | 723 ms |
| `ets:insert` de 500 mil linhas | 91 ms | 3 ms | 91 ms | 61 ms |
| `ets:tab2list` | 86 ms | 3 ms | 87 ms | 54 ms |
| `ets:match_delete` | 112 ms | 3 ms | 111 ms | 83 ms |
| `re:run` em 37 MB | 254 ms | 9 ms | 253 ms | 196 ms |
| `binary_to_term` de 3 milhões de elementos | 137 ms | 4 ms | 137 ms | 73 ms |
| `term_to_binary` com `compressed` | 1071 ms | 13 ms | 1070 ms | 1066 ms |
| `zlib:compress` de 32 MB | 28 ms | 8 ms | 125 ms | 64 ms |

O que ainda passa de 10 ms é o Linux tirando de uma vez as páginas de um bloco de 200 MB. O custo com dados pequenos é de 6 a 24 ns por chamada: `binary:split` de 17 bytes foi de 98 para 120 ns, e `re:run`, de 259 para 271 ns.

`make test-aside` cobre tudo isso. Para achar erros de parada, há um teste mais duro: compilar a VM com `LOOK` e `TURN` quase em zero, para que as funções parem em todo ponto possível, e rodar todas as suítes com ela.

### 8.3 Principais submódulos de `kylix_bif.rs`

| Submódulo | Responsabilidade |
| :--- | :--- |
| `ets` | Tabelas ETS e *match specs* |
| `file_nif` | Arquivos (`prim_file`) e buffers |
| `aside` | As threads das chamadas lentas (seção 8.2) |
| `inet_drv` | TCP, UDP e opções de socket. Com `{netns, Arquivo}`, o socket nasce na rede daquele *namespace*: a criação é feita por uma thread passageira, que entra lá e termina |
| `socket_nif` | O NIF do módulo `socket` (`prim_socket`). Os processos que esperam ficam em uma fila por direção, e só o primeiro entra no `poll`. Ele mantém a vez até receber tudo o que pediu, para outro leitor não ficar com o meio dos dados. O socket fecha quando o dono termina ou quando ninguém mais o usa, na hora, e não na próxima coleta de memória |
| `packet_parser` | Separação de pacotes, inclusive HTTP |
| `port_program` | Programas externos com `open_port` |
| `regex` | Motor de expressões regulares do módulo `re` |
| `zlib_nif` | Compressão |
| `crypto_nif` | O NIF de `crypto`: hashes, MAC, cifras, chaves públicas e números aleatórios, pela `libcrypto` do sistema |
| `zstd_nif` | O NIF de `zstd`, pela `libzstd` do sistema. Contextos e dicionários são recursos: saem quando ninguém mais os usa |
| `tty_nif` | Terminal interativo |

### 8.4 Distribuição

O submódulo `dist` faz o que o `dist.c` faz no OTP: leva os sinais entre nós já conectados, como mensagens, links, monitores, `spawn` remoto e saídas. O aperto de mão, a conversa com o epmd, os *ticks* e a escolha das conexões são o código Erlang original do `kernel`. O outro nó pode ser Kylix, Erlang ou Java.

- **Pacotes.** Cada sinal é um pacote com uma tupla de controle e, às vezes, um segundo termo. A VM não pede cache de átomos nem fragmentos, então nenhum pacote depende do anterior.
- **Pids de outros nós.** Continuam sendo um `u64`: o bit 63 marca que é externo e o resto guarda o nó, o serial e o número. Os que não cabem vão para uma tabela.
- **Pids de uma execução anterior.** Um programa pode guardar um pid em disco e reiniciar com o mesmo nome de nó. A *creation*, que muda a cada início, mostra que aquele processo acabou: `monitor` e `link` respondem `noproc`. Com `noconnection` o programa esperaria a volta dele, e o RabbitMQ segurava até 200 mensagens assim.
- **Ordem.** Pids e portas são comparados primeiro pelo número e só depois pelo nó, para que todos os nós ordenem igual. O `global` depende disso para suas travas.
- **Funs desconhecidas.** Uma fun de uma versão de módulo que não existe aqui vira `FunVal::Unknown`: pode ser guardada, comparada e reenviada, mas não chamada.

### 8.5 O compilador dentro da árvore do OTP

Esta seção vale para fontes `.erl`, também os que o `kylix erl` gera. O `erlc` não aceita `.ks`: o sufixo é tratado pelo comando `kylix`.

`erlc` e `rebar3` chamam o `compile.erl` do OTP. Na geração da árvore, `kylix_otp_lib:patch/1` altera só o ponto em que esse módulo passaria ao gerador de código oficial: ali ele chama `kylix_beam:erl_module/4`. Avisos, erros, `parse_transform` e documentação continuam sendo os do OTP. No mesmo ponto, `kylix_beam:warnings/2` acrescenta os avisos do otimizador oficial, os erros de tipo e os avisos de desempenho ([TIPOS.md](TIPOS.md)).

### 8.6 Helpers: trocar funções de um módulo compilado

Um helper é um módulo que troca ou acrescenta funções em outro, que já está compilado e não sabe de nada. O uso principal é um `.beam` do OTP ou de terceiros em que uma só função depende de algo que a VM não tem: troca-se essa função, em vez de implementar o módulo em Rust.

```erlang
-module(foo_helper).
-helper(foo).                  % o módulo que recebe as funções
-replace([calc/1]).            % trocada de propósito
-export([calc/1, dobro/1]).    % dobro/1 é nova em foo

calc(X) when X < 0 -> 0;
calc(X) -> inherited(X).       % a versão original
dobro(X) -> X * 2.
```

**Como ativar.** Carregar o módulo de um helper não troca nada. A ativação é um pedido explícito, para que uma dependência não altere o sistema sem ninguém saber. Há duas formas:

- **Na partida.** `KYLIX_HELPERS` recebe arquivos `.beam` ou pastas, separados por `:`. A VM os ativa antes de qualquer programa. Um erro neles impede a partida.
- **Com o sistema no ar.** O módulo `kylix_helper` ativa, desativa e lista.

```bash
erlc -o helpers foo_helper.erl
KYLIX_HELPERS=helpers erl
```

```erlang
kylix_helper:load(foo_helper).     % ok | {error, {{foo, calc, 1}, Motivo}} | {error, Motivo}
kylix_helper:unload(foo_helper).   % ok: volta o original, e o módulo continua carregado
kylix_helper:list().               % [{{foo, calc, 1}, foo_helper, replaced}, ...]
```

A ativação é tudo ou nada: se uma função não puder ser trocada, nenhuma é. O alvo pode ser carregado depois do helper, ou recarregado, e recebe as trocas nesse momento. Recarregar o módulo de um helper ativo mantém a ativação, com o código novo.

O estado na lista é `replaced`, `added`, `waiting` (o módulo ainda não foi carregado) ou `{ignored, Motivo}`.

**Como funciona.** `BeamModule::redirect` acrescenta no fim do código do módulo uma entrada nova, que salta para o helper, e aponta para ela o rótulo da função. Nada muda de lugar, então os processos que estavam no meio da função continuam. Chamadas de fora, chamadas internas, funs e `apply` usam esse rótulo e chegam ao helper. As outras funções não pagam nada. O corpo original fica exportado com o nome `'inherited calc'`, que o compilador usa no lugar de `inherited(...)`. Com o `erlc` oficial, escreva `foo:'inherited calc'(X)`.

Nas funções nativas, `is_native` responde que não quando há um helper, e a chamada segue para o código do módulo. A função em Rust continua ao alcance de `inherited`.

**Regras:**

| Situação | Resultado |
|---|---|
| O módulo já tem a função e ela não está em `-replace` | erro `not_in_replace` |
| `-replace` cita uma função que o módulo não tem | erro `no_such_function` |
| `-replace` cita uma função que o helper não exporta | erro `not_exported` |
| Outro helper já cuida da mesma função | erro `in_another_helper` |
| A função de `erlang` é uma instrução (`+`, `hd/1`, `length/1`, `apply/3`…) | erro `is_an_instruction` |
| O compilador copiou a função para onde ela é chamada (seção 4.2) | erro `is_inlined`: troque a função que a chama, ou compile o módulo com `-compile(no_inline)` |
| `-helper({foo, Vsn})` e o `-vsn` do módulo é outro | erro `other_version`; na partida, aviso, e o helper é ignorado |

Se o módulo só for carregado depois do helper, os erros que dependem dele viram aviso na saída de erro, e o helper inteiro é ignorado.

**Cuidados:**

- A função nova deve devolver o mesmo tipo de valor que a original. O compilador pode ter tirado testes de quem a chama dentro do módulo, contando com esse tipo.
- Uma função que o `erlc` oficial embutiu em outra (`-compile(inline)`) não é trocada nesses lugares, e a VM não tem como saber.
- Uma função não exportada é trocada só dentro do módulo dela, e continua invisível de fora. As pequenas podem estar copiadas: veja `is_inlined`.
- Trocar uma função que o próprio sistema usa afeta o sistema inteiro, inclusive o compilador. Um helper de `erlang:md5/1` que mude o resultado, por exemplo, faz o `erlc` falhar.
- Só o Kylix entende helpers. No Erlang oficial, eles são módulos comuns, sem efeito em outros.

### 8.7 Programas externos

`port_program` inicia os programas de `open_port` com `posix_spawn`, cada um em sua própria sessão, como o `erl_child_setup` do Erlang oficial: um Ctrl+C no terminal não chega a eles.

**O fim de um programa** chega por um `pidfd`, um descritor que entra no mesmo `poll` dos sockets. A VM dorme até ele. Antes ela acordava cem vezes por segundo enquanto houvesse um programa com `exit_status`. Sem `pidfd`, em kernels anteriores ao 5.3, volta a ser assim.

**Planos.** `open_port({plan, Passos}, Opções)`, que só existe no Kylix, faz chamadas ao kernel entre a criação do processo e o programa, sem `fork` na VM. O executável começa de novo como `kylix-plan` e trata disso em `main`, antes de criar threads e pools. A biblioteca `kylix_plan` dá nomes às chamadas. Ver [PLANO.md](PLANO.md). A porta de um plano aceita ainda a saída de erros separada (`stderr`), um terminal (`{pty, Arquivo}`) e uma quantidade de mensagens (`{active, N}`), além do fim da entrada, por `port_control`. É o que o `kubectl exec` do Kaptain usa.

**O terminal.** A VM não tem o banco de terminais do sistema (terminfo), e por isso o shell interativo funciona linha a linha, como o Erlang com `TERM=dumb`. Um programa com `-noshell` pode pedir o modo cru, `shell:start_interactive({noshell, raw})`, em que cada tecla chega na hora e nada é mostrado. O `io:get_password/0` precisa dele. O terminal volta a ser como era no fim do programa, também com Ctrl+C.

**Arquivos que mudam.** `open_port({events, inotify}, _)` põe o descritor do `inotify` no mesmo `poll`, e seus dados chegam como os de um programa. A VM só acrescenta e retira arquivos, por `port_control`. Quem pediu o quê, a tradução dos eventos e a limpeza ficam em `kylix_events`. Ver [EVENTOS.md](EVENTOS.md).

### 8.8 Templates: a linguagem do Jinja em código Erlang

O `kylix_template` é feito de quatro arquivos, e cada um cuida de uma parte ([TEMPLATES.md](TEMPLATES.md) mostra o uso):

| Arquivo | Trabalho |
| :--- | :--- |
| [`kylix_jinja.ks`](../lib/kylix_jinja.ks) | Do texto ao código: a gramática, os espaços, a árvore e as expressões Erlang |
| [`kylix_jinja_run.ks`](../lib/kylix_jinja_run.ks) | O que o código chama enquanto a página é feita: nomes, blocos, laços, macros e as regras dos valores |
| [`kylix_jinja_filters.ks`](../lib/kylix_jinja_filters.ks) | Filtros, testes, funções e métodos |
| [`kylix_template.ks`](../lib/kylix_template.ks) | A API: um texto, uma pasta, um módulo |

**Do texto ao código.** Uma gramática do `kylix_grammar` lê o template como uma lista plana: pedaços de texto, `{{ valores }}` e `{% tags %}`. Só depois vêm os espaços que os sinais `-` e `+` retiram, e a árvore, que põe o corpo de um `{% if %}` dentro dele. Separar os passos deixa a gramática sem estado, e um `{% endif %}` a mais recebe uma mensagem própria.

Cada template vira um mapa: `#{name, root => fun(T), blocks => #{title => fun(T, Nomes, Nível)}}`. É uma expressão no formato abstrato do Erlang, e não texto, então nada do template é lido como código. A mesma expressão serve aos dois usos: o `erl_eval` a calcula (`prepare`) ou o compilador faz dela um módulo (`load`). Uma pasta inteira é **um só módulo**, o que resolve de uma vez os nomes repetidos, as dependências entre templates e o que recompilar quando a base muda. Cada função tem o seu `-file`, e o rastro de um erro aponta para `devices.html`, linha 12.

**Os nomes.** Um nome dentro de um laço ou de um macro é uma variável do Erlang: um mapa de nomes que passa de mão em mão. Os do topo do template podem mudar no meio da página (`{% set %}`) e são vistos pelos blocos e pelos macros. Eles ficam no dicionário do processo, com a chave `{'$jinja', N}`, um número por template em uso. Assim uma página pode ser feita dentro de outra, e um `after` limpa tudo no fim, também quando há erro.

**Herança.** `extends` guarda o template pai e acrescenta os blocos dele à lista de cada nome. Um bloco chama o primeiro da lista, e `super()` o seguinte. Se o `extends` está dentro de um `if`, só na hora se sabe se o texto de fora dos blocos aparece; o código gerado pergunta. Sem `if`, o texto que nunca apareceria nem é gerado.

**Os valores** seguem as regras do Python, e não as do Erlang: `0`, `""` e `[]` são falsos, `7 // -2` é `-4`, `1 == true`, e um float é escrito com o menor número de dígitos que volta a ele. O que não existe é um valor próprio, `{'$undefined', Motivo}`, para que `{{ x }}` mostre nada e `{{ x.y }}` explique o que faltou.

**A prova** é o Jinja original. Os casos de `test/jinja/cases` só têm a pergunta; quem escreve a resposta é o Jinja 3.1.6, em um contêiner. O `kylix_template_test` compara byte a byte. Python existe só ali.

**No Flash**, `-templates` e `-static` são atributos do módulo. Em desenvolvimento, `fresh/1` lê a pasta a cada página e só recompila se o conteúdo mudou. O `kylix build` gera `<módulo>_templates` e grava os arquivos dentro do executável, em `lib/program/static/<módulo>`. A VM os lê de lá como arquivos comuns, então o Flash usa o mesmo código nos dois casos.

### 8.9 Contextos: a configuração e quem pede

`-configfile(config, app_config)` faz `config.server.port` ser um valor que qualquer módulo da aplicação lê ([CONFIG.md](CONFIG.md)). O trabalho é dividido:

| Parte | O que faz |
|---|---|
| `kylix_ks` (`contexts/2`) | Acha quem declara, troca o nome por uma chamada e confere o caminho |
| `kylix_config` (`start/4`) | Lê, converte, abre as stores, roda os eventos e publica |
| VM (`bif_context`) | Guarda e entrega |

**O compilador.** Um módulo da aplicação é o que está na mesma árvore `src/` de quem declara. O nome vira uma função local gerada, `'config.value'/0`, com o tipo na `-spec`, que chama `kylix_context:value(Aplicacao, Nome)`. A aplicação é o nome do módulo que declara, escrito no código: não há busca por PID nem por módulo durante a execução. Os campos são o acesso de mapa e de record de sempre.

**A representação.** A VM tem uma lista de `(aplicação, nome, valor)`, em `Vm.contexts`. Os termos da VM têm contagem de referências e não mudam: publicar guarda mais uma referência ao valor, e um processo que lê recebe outra. Não há cópia, trava, mensagem nem tabela. Por isso criar um processo não custa nada a mais.

**Dono e fim.** Só `kylix_config` publica, e só uma vez por aplicação; a segunda é o erro `installed`. O valor não é de nenhum processo: ele fica enquanto a aplicação ou alguém que o leu tiver uma referência, e o fim de um processo só devolve a dele. Uma aplicação do OTP que parte de novo troca o valor (`restart/3`): quem leu antes continua com o valor antigo, inteiro, e quem lê depois vê o novo. Não há troca enquanto a aplicação roda, e trocar o código de um módulo não relê o arquivo.

**Quem pede.** O principal é um campo do próprio processo (`RareFields.principal`), que o Flash põe e tira ([SECURITY.md](SECURITY.md)). Ele não está no dicionário do processo, em `process_info/1` nem nos processos criados. A sessão é o campo ao lado (`RareFields.session`): um par com o que a aplicação vê e com o lugar e a chave dela, que só `kylix_session` recebe.

**O que não protege.** Os valores dos contextos podem ir para o disco com as outras páginas, e um despejo da memória os mostra. A proteção de segredos é a issue #226.

No Erlang oficial, que julga os testes, `kylix_context` usa `persistent_term` e o dicionário do processo.

`make bench-context`, em um Ryzen 7 9700X, com a mediana de 21 rodadas de um milhão de leituras:

| Leitura de `config.server.port` | ns |
|---|---|
| Contexto | 26,9 |
| `persistent_term` | 22,2 |
| `ets:lookup` | 58,0 |
| Argumento da função | 9,2 |

Dez mil processos que leem a configuração usam menos de 800 bytes cada um. O contexto não ganha do `persistent_term` em tempo: ganha por ter um tipo, por ser publicado inteiro e por não poder ser mudado por outro módulo.

### 8.10 Chave e valor: uma regra, vários lugares

`-kv(products, string, product)` declara uma store, e a configuração diz onde ela fica ([KV.md](KV.md)).

| Parte | O que faz |
|---|---|
| `kylix_ks` (`own_stores/1`, `accessor/3`) | Acha quem declara, troca o nome por uma chamada com os dois tipos |
| `kylix_config` (`start/4`) | Abre as stores entre a leitura dos arquivos e os eventos |
| `kylix_kv` | Tipos, codificação, limites, prazo padrão, páginas e consultas |
| `kylix_kv_provider` (`decide/4`) | O que uma mudança faz |
| `kylix_kv_memory`, `_sqlite`, `_redis`, `_distributed` | Guardam bytes |

**Uma só decisão.** Versão, condição e prazo são decididos em `decide/4`, uma função sem efeitos: recebe o valor que está lá, a mudança, a hora e a próxima versão, e responde gravar, apagar, nada ou erro. Cada provider só garante que ninguém mexe entre a leitura e a gravação: a memória, com um processo; o SQLite, com uma transação que começa gravando, para que outro programa espere ali; o Redis, com `WATCH` e `MULTI`, repetindo quando o servidor recusa. Por isso os testes do contrato são os mesmos para todos.

**A versão** só cresce, também quando a chave é apagada e volta. Uma versão antiga nunca é tomada por uma nova. No Redis ela vem de um contador, pedida depois do `WATCH`: quem grava por último tem a maior.

**O que não se sabe.** Uma falha antes de a gravação ser enviada é `unavailable`. Depois de enviada, sem resposta, é `timeout`. A conexão é fechada, porque uma resposta atrasada seria lida como a do pedido seguinte.

**Os índices do Redis.** As chaves estão também em um conjunto ordenado, para as páginas, e em outro pela hora do fim. O servidor apaga o que venceu, mas não tira dos conjuntos; a cada 30 segundos cada programa tira, vigiando a chave, para não perder uma que voltou.

**Os tipos.** O nome vira `'products.store'/0`, com `kylix_kv:store(Chave, Valor)` na `-spec`. O valor é um mapa com duas funções de teste, geradas de `V is tipo()`. `kylix build` lê a seção `kv` do arquivo para saber se o executável leva o SQLite; um provider que vem do ambiente leva todos.

**Réplicas.** O `distributed` põe a mesma `decide/4` em cada réplica, na ordem que o Raft dá. A hora e a versão vêm com a mudança, e não da réplica, então todas chegam ao mesmo resultado. O consenso (`kylix_consensus`) é uma função sem efeitos: os testes o rodam em centenas de redes simuladas, com perdas e quedas, sem abrir uma porta. As decisões estão em [CLUSTER.md](CLUSTER.md#8-como-funciona).

### 8.11 Sessões: um serviço sobre os providers

`kylix_session` serve ao login por um servidor de identidade e às contas locais ([SECURITY.md](SECURITY.md#sessões-255)). Ele usa os providers de `kylix_kv_provider` com um espaço de nomes seu, que não é uma store da aplicação.

| Entrada | O que tem |
|---|---|
| `s` + SHA-256 do token | A sessão cifrada: `#session{}`, o que o login guarda e quantas vezes foi renovado |
| `u` + SHA-256 de quem entrou | Os hashes das sessões da pessoa, da mais nova para a mais antiga |
| `l` + SHA-256 do token | Quem renova o access token agora; vence em 30 segundos |

**Nada volta.** Toda mudança de uma sessão diz a versão que leu. Uma requisição que grava o último uso enquanto outra sai recebe `conflict` ou `not_found`, e a sessão continua encerrada.

**Uma renovação.** Quem pega a entrada `l` pergunta ao servidor. Os outros esperam e veem, pelo contador, que o trabalho já foi feito. Um processo à parte faz isso: se a requisição desiste no meio, o token novo não se perde.

**As contas locais** têm um número por conta, `sessions_from`, que a sessão copia ao nascer. Trocar a senha soma um na mesma transação, e todas as sessões antigas deixam de valer sem que o provider delas seja consultado. O número é lido antes de a senha ser conferida: uma troca no meio do login encerra também essa sessão.

**O compilador.** `-session(tipo)` dá o record `#session{}` aos módulos que usam `session`, com o tipo em `data`. `session.data` vira `'session.value'()`, e `kylix_session:update(X)` vira `'session.update'(X)`, com o tipo na `-spec`.

## 9. Como o projeto se constrói

O compilador é escrito em Erlang e compila a si mesmo. O processo, chamado de *bootstrap*, prova que o resultado é estável:

```mermaid
flowchart LR
    B["boot/kylix_ks.erl<br/>a semente"] -->|traduz| T["lib/kylix_ks.ks<br/>o tradutor de hoje"]
    T -->|traduz| S["src/*.ks<br/>em build/erl/*.erl"]
    S --> S0["stage0<br/>feito pelo erlc oficial"]
    S0 -->|compila build/erl| S1["stage1<br/>feito pelo stage0"]
    S1 -->|compila build/erl| S2["stage2<br/>feito pelo stage1"]
    S2 -->|"compila build/erl, dentro da Kylix VM"| S3["stage3"]
    S1 -.->|"bytes iguais"| S2
    S2 -.->|"bytes iguais"| S3
```

- **O tradutor também se confere:** compilado a partir da própria saída, ele tem de se traduzir de novo com o mesmo texto.
- **stage1 igual a stage2** mostra que o compilador gerado pelo Kylix se comporta como o gerado pelo `erlc`.
- **stage2 igual a stage3** mostra que a Kylix VM executa um programa grande, o próprio compilador, com o mesmo resultado do Erlang oficial.

| Comando | O que faz |
| :--- | :--- |
| `make bootstrap` | Traduz os fontes, e gera e compara os stages 1 e 2 |
| `make release` | Junta tudo em `build/release/kylix-VERSÃO.tar.gz`, que roda em um Linux sem Erlang |
| `make otp` | Recompila as bibliotecas do OTP com o Kylix, usando Docker |
| `make vm` | Compila a VM em `build/kylix_vm`, no Docker e com perfil. `FAST=1` usa o `rustc` do computador, sem perfil, na metade do tempo |
| `make stage3` | Faz tudo isso e compara o stage 3 |

São necessários um `erl` (o do Kylix serve, com `make wrapper`), Docker com BuildKit, `git` e `make`. Rust, só para o `make vm FAST=1`. Os requisitos completos e os comandos estão em [DESENVOLVIMENTO.md](DESENVOLVIMENTO.md).

**A VM é compilada duas vezes** (*profile-guided optimization*, no estágio `vm` do `Dockerfile`). A primeira conta o que executa enquanto o Kylix compila quatro módulos do OTP: três com 64 MB e um com 8 MB, para passar também pela compactação de páginas. Com essas contagens, o `rustc` põe junto o que roda junto e escolhe o que expandir no lugar da chamada. São cerca de 8% a menos de tempo nos 30 testes da seção 7.5, que não entram no perfil, e o mesmo ao compilar. O binário testado no computador é o mesmo que vai para a imagem e para o pacote.

Antes dela, o mesmo `rustc` compila só as peças do JIT (estágio `rust`), e o estágio `stencils` as tira do arquivo objeto com o Erlang (seção 7.6).

As bibliotecas de `lib/` ficam fora do bootstrap. O `make otp` as põe na árvore como a aplicação `kylix`, nesta ordem:

1. Compila com o stage 2 o tradutor que o bootstrap deixou em `build/erl/kylix_ks.erl`.
2. Com ele, traduz os outros `.ks` para Erlang. Os dois ficam em `build/otp/lib/kylix-1.0.5/src`, e os testes no Erlang oficial usam o `.erl` de lá.
3. Confere o Erlang com o compilador oficial. O `kylix_beam:compile_file/2` só gera código e não aponta, por exemplo, uma variável insegura.
4. Compila com o stage 2, primeiro `kylix_grammar`, que o `kylix_template` usa ao ser compilado.

**Um programa seu,** com o que o `make vm` deixa em `build/otp/bin`:

```sh
export PATH=$PWD/build/otp/bin:$PATH
kylix build ola.ks          # traduz, compila e cria o executável ./ola
kylix erl ola.ks            # só traduz: build/erl/ola.erl
erlc build/erl/ola.erl      # e este compila com qualquer Erlang
```

**O compilador sem a árvore do OTP,** para investigar um defeito nele. Aceita só `.erl`:

```sh
make stage3
./build/kylix_vm -pa build/stage3 -main kylix_beam -o /tmp demo.erl
./build/kylix_vm -pa /tmp -print -eval 'demo:sum([1,2,3], 0).'
```

**Projetos com `.ks` que também rodam no Erlang oficial,** como o kproxy e o kutils, têm no Makefile um passo de tradução com `kylix erl`, e depois compilam o resultado com o `erlc` de cada lado. É assim que os testes deles comparam os dois.

## 10. Testes

| Comando | O que verifica |
| :--- | :--- |
| `make test-compat` | Programas compilados por `erlc` e por Kylix dão o mesmo resultado no Erlang oficial |
| `make test-vm` | Recursos da VM: processos, memória, exceções, ETS, rede, entre outros |
| `make test-bifs` | 550 chamadas a BIFs comparadas com o Erlang oficial |
| `make test-fuzz` | 2 mil funções aleatórias, e 120 com até 60 cláusulas sobre binários, executadas nas quatro combinações de compilador e VM |
| `make test-otp` | Suítes oficiais do compilador do OTP |
| `make test-emsutil` | Módulos reais do ems-bus nas três combinações |
| `make test-emsbus` | O ems-bus compilado com `rebar3` e Kylix, no Erlang oficial |
| `make test-emsbus-vm` | O ems-bus dentro da Kylix VM: HTTP, OAuth2 e LDAP |
| `make test-java` | Mensagens e `ping` com um nó Java (JInterface). Precisa de JDK |
| `make test-otp-libs` | Módulos do OTP: exportações e casos rápidos. Roda no build da imagem |
| `make test-otp-full` | Cerca de 8 mil casos isolados do OTP. Leva alguns minutos. `LIBS=official` usa os módulos feitos pelo compilador oficial |
| `make test-dist` | Dois nós: mensagens, links, monitores, `global`, `rpc` e reconexão. `OTHER=` troca o segundo nó por um Erlang oficial |
| `make test-crypto` | 2881 chamadas a `crypto` comparadas com o Erlang oficial, e cada lado aceita as chaves, assinaturas e cifras do outro |
| `make test-aside` | Os outros processos continuam enquanto um espera um *pipe*, o disco ou um cálculo (seção 8.2), com 256 MB, com 8 MB e no Erlang oficial |
| `make test-tls` | TLS 1.2 e 1.3 entre Kylix e Erlang oficial, nos dois sentidos |
| `make test-helper` | Troca e acréscimo de funções em módulos compilados (seção 8.6) |
| `make test-grammar` | As bibliotecas de `lib/`, no Kylix e no Erlang oficial ([GRAMATICA.md](GRAMATICA.md)) |
| `make test-template` | Os templates: 855 casos com a resposta do Jinja original, interpretados e compilados, no Kylix e no Erlang oficial ([TEMPLATES.md](TEMPLATES.md)). O `make jinja-cases CHECK=--check` confere as respostas com o original e usa o Docker |
| `make test-ks` | Os fontes `.ks` (seção 4.4), no Kylix e no Erlang oficial |
| `make test-web` | As rotas junto da função, os métodos do pedido e da resposta, os eventos, o envio em pedaços, o limite de tempo, o HTTPS e os dois lados do WebSocket, no Kylix e no Erlang oficial ([FLASH.md](FLASH.md)) |
| `make test-http2` | O cliente do `kylix_http2` com o servidor do `kylix_flash` e com um servidor de quadros feito à mão, no Kylix e no Erlang oficial ([HTTP2.md](HTTP2.md)) |
| `make test-h2spec` | A conformidade oficial do HTTP/2 com o servidor. Usa o Docker, e não faz parte do `make test` |
| `make test-grpc` | Protocol Buffers e gRPC, cliente e servidor, no Kylix e no Erlang oficial ([GRPC.md](GRPC.md)) |
| `make test-grpc-others` | O gRPC com os clientes de Go e de C++ e com o servidor `grpcbin`. Usa o Docker, e não faz parte do `make test` |
| `make test-rpc` | JSON-RPC e tópicos do `kylix_rpc`, no Kylix e no Erlang oficial ([RPC.md](RPC.md)). O `make test-rpc-others` usa o `curl` e o `websocat` |
| `make bench-net` | HTTP/1.1, HTTP/2, WebSocket e gRPC em números ([REDE.md](REDE.md)) |
| `make test-autobahn` | A conformidade oficial do WebSocket, com o nosso servidor e com o nosso cliente. Usa o Docker, leva uns 15 minutos e não faz parte do `make test` |
| `make test-flash` | O `kylix_flash`, o microframework web, com e sem o Cowboy, no Kylix e no Erlang oficial ([FLASH.md](FLASH.md)) |
| `make test-reconcile` | O `kylix_reconcile`: uma regra por teste, e mil chaves com falhas ao acaso, no Kylix e no Erlang oficial ([RECONCILE.md](RECONCILE.md)) |
| `make test-events` | O `kylix_events` e os canais de um plano: erros separados, fim da entrada, terminal, pausa ([EVENTOS.md](EVENTOS.md)) |
| `make test-stream` | O `kylix_stream`: pedidos, passos, fontes, perdas, falhas e o que fica aberto, no Kylix e no Erlang oficial ([STREAM.md](STREAM.md)) |
| `make test-dns` | O `kylix_dns`: tipos, apelidos, TCP, encaminhamento e perguntas estragadas, no Kylix e no Erlang oficial ([DNS.md](DNS.md)) |
| `make test-service` | O `kylix_service`: unidade, segredos, estado, serviço de outro e serviço que cai, no Kylix e no Erlang oficial ([SERVICO.md](SERVICO.md)) |
| `make test-hosts` | O `kylix_hosts`: um bloco do `/etc/hosts` que não toca no resto, no Kylix e no Erlang oficial |
| `make test-cert` | O `kylix_cert`: impressão digital, outra autoridade, outro endereço e o `openssl` como juiz ([CERTIFICADOS.md](CERTIFICADOS.md)) |
| `make test-refine` | Os tipos com `where`: 45 tipos contra funções de referência, no corpo e em guardas, as conversões, o JSON, os argumentos das `-spec` e os erros, no Kylix e no Erlang oficial ([REFINAMENTOS.md](REFINAMENTOS.md)) |
| `make test-proto` | O `-proto`: bytes de protocolos reais, limites, erros e formatos sorteados, no Kylix e no Erlang oficial ([PROTO.md](PROTO.md)) |
| `make test-types` | Os erros de tipo, os avisos de desempenho e os demais avisos ao compilar, comparados com o `erlc` e o Dialyzer oficiais ([TIPOS.md](TIPOS.md)). Também exige que toda função de `src/` tenha `-spec` e a cumpra |
| `make test-lib-types` | Os contratos `-spec` das bibliotecas de `lib/`: o `make vm` as compila sem olhar os tipos, e aqui um contrato errado é um erro |
| `make test-jit` | As suítes de compatibilidade, BIFs, fuzz, rede e projetos com código de máquina para tudo (seção 7.6). Fica fora do `make test`, que já usa o JIT no modo normal |
| `make bench` | O tempo de 30 programas pequenos (seção 7.5), contra o Erlang de `OTHER=` e, com `BEFORE=pasta/otp`, contra outro Kylix, como o de um pacote. Não é uma suíte: rode com o computador parado |
| `make dialyzer` | O compilador e as bibliotecas de `lib/` no Dialyzer oficial, que vai mais fundo do que a verificação do Kylix. Precisa do Docker e fica fora do `make test`. Rode ao mudar um tipo ou uma `-spec` |
| `make test-valid` | O código gerado para 600 módulos do OTP passa pelo `beam_validator` oficial |
| `make test-build` | Executáveis independentes: uma ferramenta e um serviço web ([EXECUTAVEL.md](EXECUTAVEL.md)), e as dependências declaradas com `-depends` ([DEPENDENCIAS.md](DEPENDENCIAS.md)) |
| `make test-kutils` | O [kutils](https://github.com/evertonagilar/kutils), comandos como `cat`, `sort`, `less` e `jq` em repositório próprio, comparados com os originais no Kylix e no Erlang oficial |
| `make test-kproxy` | O [kproxy](https://github.com/evertonagilar/kproxy), um proxy reverso em repositório próprio (`git submodule update --init`), no Kylix e no Erlang oficial |

O kproxy e o kutils são escritos em `.ks`, então os testes deles também exercitam a tradução em programas reais. O ems-bus e o unb-servicos continuam em Erlang original e provam o contrário: que o Kylix compila projetos feitos sem ele.

O [kylix_voting_app](https://github.com/evertonagilar/kylix_voting_app), também em `.ks` e em repositório próprio (`test/projects/kylix_voting_app`), testa o Kylix com um sistema inteiro: RabbitMQ, CouchDB e Cowboy, no Docker Compose e no Kubernetes. Fica fora do `make test` porque cria imagens e sobe contêineres.

`make test` executa todos, menos o `test-java`, o `test-otp-libs` e o `test-otp-full`. Vários comparam o Kylix com o Erlang oficial. Sem ele no computador, use `make test-docker`, que roda tudo num contêiner (`TESTS=test-bifs` escolhe a suíte). Com o `erl` do `make wrapper`, o Kylix seria comparado com ele mesmo.

O `test-otp-full` **termina com erro mesmo em estado normal**, porque ainda há diferenças conhecidas. O que importa é comparar o relatório `build/otp-libs/full.tsv` com o de antes da sua mudança. Em 24/12/2026 eram 7795 casos iguais de 8032. Funções que dependem da hora atual, como `httpd_util:rfc1123_date/0`, às vezes mudam de resultado entre execuções.

## 11. Tarefas comuns

### Investigar uma falha na VM

- `KYLIX_TRACE_EXC=1` imprime toda exceção que encerra um processo.
- `KYLIX_TRACE_UNDEF=1` imprime chamadas a funções inexistentes. É o primeiro lugar a olhar quando falta uma BIF.
- Uma compilação com `-C overflow-checks=on -C debug-assertions=on` acusa estouro de inteiros.
- Rode o mesmo `.beam` no Erlang oficial. Se ele falhar lá também, o problema está no compilador. Se só falhar aqui, está na VM.

### Usar o `kubectl` no `k3s-replica`

```bash
make kubeconfig                                         # NS=vote muda o namespace padrão
export KUBECONFIG=~/.kube/k3s-replica.yaml              # uma vez por terminal, ou no ~/.zshrc
kubectl port-forward svc/unb-servicos 8301:2301         # e acesse http://127.0.0.1:8301
```

O endereço do contêiner muda quando ele é recriado. Rode `make kubeconfig` de novo: ele refaz o arquivo no mesmo lugar, e os terminais que já o usam voltam a funcionar. O `export` fica por sua conta, porque um `make` não consegue alterar as variáveis do terminal que o chamou.

### Contornar uma função que a VM não tem

Se só uma função de um módulo depende de algo que falta, escreva um helper (seção 8.6). Uma BIF nova só compensa quando muitos programas precisam dela ou quando ela tem de ser rápida.

### Acrescentar uma BIF

1. Confirme que ela é escrita em C no OTP. Se for Erlang, o módulo original deve funcionar, e o que falta é outra coisa.
2. Implemente-a na função do módulo em `kylix_bif.rs`, como `bif_erlang` ou `bif_maps`, casando nome e aridade.
3. Se o módulo não for `erlang` nem estiver em `PRELOADED`, declare-a em `otp_native::is_native`.
4. Produza os mesmos erros do OTP. `vm.make_error("badarg")` cobre o caso mais comum.
5. Acrescente casos em `test/kylix_bif_test.erl`.
6. Só a inclua em `direct` se uma medição mostrar que ela é muito chamada.

### Acrescentar uma instrução BEAM

1. Declare o número de operandos em `op_arity`.
2. Implemente-a em `step_proc`. Isso já basta para funcionar.
3. Se ela escreve em registradores, inclua os operandos de destino em `written`. Se lê registradores X que não aparecem nos operandos, trate isso em `liveness`. **Um erro aqui faz a VM apagar valores ainda em uso.**
4. Se for frequente, acrescente uma operação em `Do`, a tradução em `translate` e a execução em `run_compact`.

### Acrescentar um açúcar ao `.ks`

1. Se a forma vem depois de um valor, como `.campo`, trate-a em `after_it/4`, de `lib/kylix_ks.ks`. Se ela une expressões, como o `in`, troque-a na árvore, em `infix/1`. O resultado precisa compilar no Erlang oficial, sem nada do Kylix.
2. Não acrescente nem tire quebras de linha: os erros apontam para a linha do `.ks`.
3. Se a tradução precisa de uma função auxiliar, ela vai no fim do módulo, só quando usada, com um nome que não possa ser o de outra, como `'~f'/1`.
4. Acrescente casos em `test/kylix_ks_test.erl`, inclusive de erro, e rode `make test-ks`. Ele também confere que nenhum fonte do OTP muda ao passar pelo tradutor. Se mudar, a forma nova já significa algo em Erlang e não serve.

### Acrescentar sintaxe do Erlang ao compilador

Só quando o próprio OTP muda a linguagem. O que é do Kylix fica no `.ks`.

1. Reconheça a construção em `kylix_front.ks` e crie um nó de AST, também no tipo `expr()`.
2. Reduza-a em `kylix_mid.ks` às formas que a IR já tem. Só crie uma forma nova se não houver como, e acrescente-a ao tipo `ir()`.
3. Se criou uma forma, gere código para ela em `gen_expr`.
4. Trate o nó novo em `collect_vars`, que descobre as variáveis usadas por funções anônimas, e na ponte de `parse_transform`.
5. Acrescente um caso em `test/kylix_compat_test.erl` e rode `make bootstrap`.

### Cuidados com o código `unsafe`

O `run_compact` usa ponteiros sem verificação de limites. Ele depende de três garantias: o loader e o tradutor só geram operandos válidos, a pilha tem o tamanho que `allocate` pediu e os endereços base são atualizados quando algo se move. Uma BIF pode criar processos e mover a tabela deles, e por isso o ponteiro do processo é recalculado após cada chamada direta. Preserve isso ao alterar a função.

## 12. Decisões e limites

| Decisão | Motivo | Custo |
| :--- | :--- | :--- |
| VM em uma única thread | Permite `Rc` sem sincronização, mensagens sem cópia e alteração no lugar. O código fica bem mais simples | Usa um só núcleo |
| Contagem de referências | Sem pausas, blocos livres para reuso na hora | Atualizar contadores custa tempo em cálculo intenso |
| O JIT só trata o caso comum, e o interpretador faz o resto | Uma só implementação de cada operação, e a VM funciona igual sem ele | Cálculo puro ainda mais lento que na BEAM |
| Sem crates externos | Compila só com `rustc` e não há dependências a auditar | Regex, zlib e outros foram escritos à mão. A `libcrypto` é aberta em tempo de execução, com `dlopen`: criptografia própria seria um risco |
| Registradores decididos depois de gerar o código | O gerador continua simples | Compilar leva cerca do dobro do tempo |
| Módulos originais do OTP | Compatibilidade real, sem manter cópias | A inicialização roda todo o `kernel` |
| Açúcares só em `.ks`, traduzidos para Erlang | O `.erl` continua igual ao do OTP, e o programa compila nos dois Erlangs | Um passo a mais, e os editores ainda não conhecem a extensão |

Limites que convém conhecer:

- `crypto`, `ssl` e `https` precisam da `libcrypto.so.3` no sistema.
- `zstd` precisa da `libzstd.so.1` no sistema. Ela é aberta no primeiro uso, como a `libcrypto`.
- `socket` está incompleto (faltam `sendmsg`, `recvmsg`, `ioctl` e muitas opções), e `net` e SCTP não são suportados. `gen_tcp` e `gen_udp` funcionam.
- A distribuição sobre TLS não foi testada.
- `trace` e `seq_trace` não são suportados.
- A memória de átomos não é devolvida, como no Erlang oficial.
- A ordem de iteração de mapas e de tabelas `set` pode diferir da do OTP. Programas corretos não dependem dela.
- A VM só roda em Linux.

A lista mantida em dia está no [guia de uso](USO.md#limites-conhecidos).

## 13. Por onde começar a leitura

Uma ordem que funciona bem:

1. `run_erl`, em `kylix_vm.rs`, mostra o que acontece ao iniciar.
2. `compile_file` e `compile_ast`, em `kylix_beam.ks`, mostram a sequência das etapas.
3. `lower_func` e `lower_clause`, em `kylix_mid.ks`, mostram a forma da IR.
4. `gen_function` e as primeiras cláusulas de `gen_expr` mostram como a IR vira bytecode.
5. `enum Term`, `struct Process` e `run_scheduler`, em `kylix_vm.rs`, são o núcleo da VM.
6. O comentário da seção 6 de `kylix_vm.rs` e depois `run_compact` mostram o caminho rápido.
7. `try_bif` e `direct`, em `kylix_bif.rs`, mostram como as BIFs são chamadas.
8. `string/2` e `tokens/3`, em `lib/kylix_ks.ks`, mostram a tradução dos `.ks`. O arquivo é curto e não depende dos outros. Pode ser o primeiro, se o seu interesse são os programas e não a VM.

Para acompanhar um programa seu pelas etapas, repita o exemplo da [seção 5](#5-um-exemplo-do-início-ao-fim). Se ele for um `.ks`, comece por `kylix erl`. No shell do Erlang, com `erl -pa build/stage2`:

```erlang
{ok, AST} = kylix_front:parse_file("demo.erl", []).
{ok, IR} = kylix_mid:lower(AST, []).
{ok, demo} = kylix_beam:compile_file("demo.erl", []).
beam_disasm:file("demo.beam").
```
