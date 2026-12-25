# Verificação de tipos ao compilar

O compilador do Kylix encontra erros de tipo enquanto compila, sem uma ferramenta à parte. Funciona com `erlc`, `rebar3` e `compile:file/2`, e não muda a sintaxe do Erlang nem o código gerado.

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
| Tipos | A tabela abaixo | `src/kylix_mid.erl`, seção *Type Checking* |

A etapa de tipos encontra:

| Erro | Exemplo |
| :--- | :--- |
| Argumento de tipo errado | `maps:get(a, [{a, 1}])` |
| Função que não existe em um módulo do OTP | `lists:zip4(A, B, C, D)` |
| Operador com o tipo errado | `<<"a">> ++ "b"` |
| Resultado diferente do que a `-spec` promete | `-spec f() -> binary().` com `f() -> ok.` |
| Padrão que nunca casa | `ok = file:read_file(Nome)` |
| Campo de record com o tipo errado | `#user{name = "Ana"}`, com `name :: binary()` |
| Parte de um binário com o tipo errado | `<<(atom_to_list(X))/binary>>` |
| Gerador que não é lista | `[X \|\| X <- {1, 2}]` |
| Fun chamada com outro número de argumentos | `F(1)` depois de `is_function(F, 2)` |

## Quando avisa

**Só há aviso quando os dois tipos não têm nenhum valor em comum.** O que não é conhecido vale `any()` e não gera aviso. Por isso um módulo sem nenhuma `-spec` compila em silêncio, a não ser que o erro seja certo.

Uma `-spec` errada também gera aviso, mesmo que o programa funcione. Nesse caso a correção é na `-spec`.

## Opções

Valem na linha de comando (`erlc +type_errors`), no `erl_opts` do `rebar3` e em `-compile(...)`.

| Opção | Efeito |
| :--- | :--- |
| *(nenhuma)* | Erros de tipo saem como avisos |
| `type_errors` | Erros de tipo fazem a compilação falhar. É a recomendada para projetos novos |
| `nowarn_types` | Desliga a etapa de tipos |
| `nowarn_core` | Desliga os avisos do otimizador |
| `warnings_as_errors` | Igual ao oficial. **Não conta os avisos de tipo**, para que um projeto que já a usa não deixe de compilar por causa do Kylix |
| `type_debug` | Um defeito do verificador interrompe a compilação, em vez de ser ignorado. Para quem trabalha nele |

`-dialyzer({nowarn_function, f/1})` silencia a função aqui também. Chamadas protegidas por `erlang:function_exported/3` não geram o aviso de função inexistente.

Quando o otimizador e os tipos encontram o mesmo erro na mesma linha, sai só o aviso do otimizador. Com `type_errors` saem os dois.

## Como funciona

1. `compile.erl`, do OTP, lê o arquivo e executa o `erl_lint`. Depois chama `kylix_beam:warnings/2`.
2. `kylix_mid:type_warnings/2` recebe o programa já lido, com `-spec`, `-type` e a coluna de cada expressão.
3. Cada função é examinada uma vez. Os argumentos começam com o tipo da `-spec`, ou `any()`. Padrões e guardas estreitam os tipos em cada cláusula, e o que uma cláusula já aceitou sai das seguintes.
4. O tipo do resultado vale para quem chama a função, mesmo sem `-spec`.

**A álgebra de tipos é a do Dialyzer** (`erl_types` e `erl_bif_types`, do OTP). Ela já conhece as BIFs e representa todos os tipos do Erlang, então o Kylix não tem uma segunda versão para manter.

**Funções de outros módulos.** Os `.beam` do OTP feitos pelo Kylix levam um bloco `KSpc`, com as `-spec` exportadas, os tipos e os records. Ele é lido só ao compilar e pode ser removido sem afetar a execução. Nos módulos do projeto, os tipos vêm do `debug_info` do `.beam`, se existir e não for mais antigo que o fonte. Sem isso, a chamada vale `any()`: a ordem de compilação não importa.

**Custo.** Em 10 módulos da `stdlib`, 2,9 s sem avisos, 3,3 s com os tipos e 5,1 s com tudo. Quem compila sem pedir avisos, como um programa que gera código durante a execução, não paga nada. Os blocos `KSpc` e o Dialyzer aumentaram a árvore do OTP de 56 para 59 MB.

## O que já encontrou

Medido em 25/12/2026, sobre código que não foi escrito para o Kylix:

| Código | Arquivos | Avisos |
| :--- | ---: | ---: |
| OTP 29 | 931 | cerca de 270 |
| RabbitMQ 4.4.2 e dependências | 562 | 92 |
| CouchDB 3.5.4 e dependências | 547 | 82 |

A maior parte são `-spec` que não descrevem o que a função faz. Alguns são defeitos do programa:

- **CouchDB, `mem3_util.erl`:** quando a espera por uma réplica vence, chama `demonitor(Pid, [flush])` com o pid, e não com a referência. A chamada falha, e o processo não é encerrado.
- **RabbitMQ, `rabbit_file.erl`:** `filename_as_a_directory/1` compara a última letra do nome com o texto `"/"`. Nunca é igual, e uma barra a mais é sempre acrescentada.

O único aviso indevido que a revisão encontrou, o de `function_exported/3`, foi corrigido. A revisão do OTP foi por amostra.

## Limites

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

Criar o PLT só do `erts` usa cerca de 80 MB. Com `KYLIX_TARGET=128MB` leva 9 s; com os 8 MB do padrão termina com o mesmo resultado, mas leva 138 s.

## Testes

`make test-types` compara linha, coluna e texto de cada tipo de aviso, confirma que código correto não gera nenhum e verifica as opções. Com `OTHER=` apontando para um `erl` oficial, exige também que os avisos do `erlc` e a saída do Dialyzer e do Typer sejam iguais aos de lá.

## Próximos passos

- **Código mais rápido: medido, e não compensa hoje.** Onde o tipo é certo, a VM não precisaria testá-lo de novo. Em 25/12/2026, um laço que atualiza um record foi montado com e sem o teste do record: 16,6 ns por volta nos dois casos. Os testes de tipo são 1 de cada 7 operações nesse laço, e o processador os adianta sem custo visível. A ideia volta a valer se um dia o Kylix gerar código de máquina.
- **Avisos de desempenho.** Apontar construções lentas, como `Lista ++ [X]` dentro de um laço.
