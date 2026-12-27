# kylix_plan

Inicia um programa com uma vista própria do sistema: outra raiz, *namespaces*, limites e menos direitos. É a base para contêineres escritos em Kylix. Fica em [`lib/kylix_plan.ks`](../lib/kylix_plan.ks), funciona só no Linux e só na VM do Kylix.

Um **plano** é uma lista de chamadas ao kernel, que um processo novo faz antes de virar o programa. A VM só as executa. Quais são, e em que ordem, é decidido em Erlang.

```erlang
-import(kylix_plan, [call/2, exec/3]).

P = kylix_plan:open([
    call(unshare, [16#24000000]),             % processos e nome próprios
    fork,                                     % o resto é feito por um filho
    call(sethostname, [~"caixa", 5]),
    exec(~"/bin/sh", [~"-c", ~"hostname; echo $$"], [~"PATH=/bin"])
], [binary, exit_status]).
```

`P` é uma porta comum: manda `{P, {data, Bin}}` e `{P, {exit_status, N}}`, tem dono e fecha com ele. Este exemplo pede permissão de administrador. Outros planos, como mudar de pasta ou de saída, não pedem.

## Passos

| Passo | Efeito |
|---|---|
| `call(Nome, Args)` | Uma chamada ao kernel. Se falhar, o plano termina |
| `attempt(Nome, Args)` | Uma chamada que pode falhar |
| `named(Rótulo, Passo)` | Guarda o resultado, usado depois como `{result, Rótulo}` |
| `fork` | O resto é feito por um processo novo, filho direto da VM |
| `exec(Arquivo, Args, Ambiente)` | O processo vira esse programa. É o último passo |
| `default_signals()` | Devolve os sinais ao padrão, antes do `exec`. Sem isto, um programa herda o que a VM ignora. Um shell faz o que ele inicia com `&` ignorar o Ctrl+C |
| `write(Arquivo, Dados)` | Escreve em um arquivo que existe, como os de `/proc` e `/sys` |
| `file(Arquivo, Modo, Dados)` | Cria ou troca um arquivo |

Uma lista dentro do plano vale como passos em sequência.

| Argumento | O que o kernel recebe |
|---|---|
| Inteiro | O número |
| Binário | O endereço dos bytes, com um zero no fim |
| `{result, Rótulo}` | O resultado de um passo anterior |
| `{struct, [Parte]}` | O endereço das partes, uma após a outra. `{at, Binário}` vira um endereço |

O programa **só recebe o ambiente dado em `exec`**; nada vem da VM.

`run(Plano)` faz o plano, espera o fim e devolve `{Código, Saída}`.

## Canais

Além das opções comuns de uma porta:

| Opção | Efeito |
|---|---|
| `stderr` | A saída de erros chega separada, como `{P, {stderr, Bin}}` |
| `{pty, Arquivo}` | O programa ganha um terminal, feito por esse `ptmx`. O comum é `/dev/ptmx` |
| `{active, N}` | Só chegam N mensagens. Um programa que tem mais a dizer espera, e a memória não cresce |

| Função | Efeito |
|---|---|
| `end_of_input(P)` | O programa lê o fim da entrada depois do que já foi enviado, e a saída continua chegando |
| `more(P, N)` | Com `{active, _}`, podem chegar mais N mensagens |
| `window(P, Linhas, Colunas)` | O tamanho do terminal |

O código de saída só chega depois do fim das duas saídas. Com `pty`, comece o plano por `fork`, `call(setsid, [])` e `call(ioctl, [0, 16#540E, 0])`: sem isso Ctrl+C não chega ao programa. O `fork` é preciso porque o kernel recusa `setsid` a quem já chefia um grupo.

## No lugar da VM

`replace(Plano)` faz o plano no próprio processo da VM, que deixa de existir. O número do processo, o terminal e a entrada continuam os mesmos. Serve para um programa se colocar em outro *namespace* logo ao iniciar, sem deixar uma segunda VM na memória: o último passo executa `/proc/self/exe` de novo. Nada é encerrado em ordem, então chame antes de começar qualquer trabalho. Se um passo falhar, o erro vai para a saída de erros e o processo termina com 127.

## Erros

`open/2` só volta depois que o programa começou ou que um passo falhou. No segundo caso levanta `{plan, Passo, Motivo}`, com o passo e o erro do kernel:

```erlang
error:{plan, {call, execve, [~"/bin/nada" | _]}, enoent}
```

**A VM espera o plano,** então ele deve ser curto. Um passo que demora segura todos os processos.

## Como funciona

1. A VM não pode usar `fork`: seus pools de memória seriam copiados. Ela inicia o próprio executável de novo, com o nome `kylix-plan`, e entrega o plano em um arquivo na memória.
2. Esse processo faz os passos antes de criar qualquer thread, porque `setns` e `unshare` de usuário exigem um processo de uma thread só.
3. No `fork`, ele cria o filho com `CLONE_PARENT` e termina. O filho fica sob a VM, que recebe o código de saída sem intermediário.
4. Um *pipe* que se fecha sozinho no `execve` conta à VM se deu certo.

Na VM isso é `open_port({plan, Passos}, Opções)`, com os números das chamadas em vez dos nomes. A biblioteca troca um pelo outro, em x86-64 e ARM64. Em ARM64 falta testar.

**Medido** neste PC, da partida ao fim: 0,27 ms com `spawn_executable`, 0,64 ms com um plano, 1,8 ms com um contêiner completo.
