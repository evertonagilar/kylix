# Executáveis independentes

`kylix build` transforma um programa em um único arquivo executável do Linux. Quem o recebe não precisa de Erlang, de Kylix nem de compilador.

```bash
kylix build ola.ks                  # cria ./ola
./ola a "b c"                       # chama ola:main(["a", "b c"])
```

O executável é a Kylix VM seguida dos arquivos do programa. O código continua sendo bytecode, então processos, supervisores, ETS e troca de mensagens funcionam como sempre.

| Medido em 25/12/2026 | Tamanho | Partida |
| :--- | ---: | ---: |
| Programa de um módulo | 5,6 MB | 0,1 s |
| [kylix_voting_app](https://github.com/evertonagilar/kylix_voting_app): página de votos, resultado e worker, com Cowboy e cliente do RabbitMQ | 10,0 MB | |

O segundo rodou em um Debian 12 sem Erlang. Com RabbitMQ e CouchDB em contêineres à parte, 1.000 votos foram contados sem erro, com 18 MB de memória em cada serviço.

## Uso

Os exemplos e as [opções](../README.md#comandos) estão no README. Aqui ficam o comportamento e o funcionamento.

O comando fica em `build/otp/bin/kylix` e, na imagem Docker, em `/opt/kylix/otp/bin/kylix`.

**Programa.** O primeiro arquivo precisa exportar `main/1`, que recebe os argumentos como textos. Ao voltar dela, o programa termina com código 0. Um erro sai em `stderr`, com arquivo e linha, e o código é 1. Todos os argumentos são do programa, até os que o `erl` usaria, como `-extra`.

**Serviço.** Um site em `kylix_flash` com Cowboy:

```bash
kylix build --start site --config sys.config --target 16MB -o site \
    -pa ebin -pa deps/cowboy/ebin -pa deps/cowlib/ebin -pa deps/ranch/ebin
```

`code:priv_dir(site)` funciona dentro do executável. As pastas de `-templates` e `-static` de um módulo do [Flash](FLASH.md#templates) também entram. O compilador só entra quando o programa o usa, por exemplo com `compile:forms` ou `kylix_template:load`: os templates de `-templates` já vão compilados. `SIGTERM` encerra as aplicações em ordem.

**Fontes `.ks`.** São aceitos junto com os `.erl`. `kylix erl arquivo.ks` mostra o Erlang em que cada um se transforma, em `build/erl/` ([ARQUITETURA.md, seção 4.4](ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang)).

**Conferência dos tipos.** `--checks full`, `on` ou `off` diz o que o programa confere das `-spec` com `where` enquanto roda ([REFINAMENTOS.md](REFINAMENTOS.md#modos-de-conferência)).

**Dependências.** O que os módulos declaram em `-depends` é baixado e compilado antes ([DEPENDENCIAS.md](DEPENDENCIAS.md)). O `kylix_flash` declara o Cowboy, então `kylix build site.erl` basta para um site. As pastas dadas com `-pa` valem primeiro.

**Memória do comando.** O `kylix` usa até 128 MB, e não os 8 MB dos programas, porque compila aplicações inteiras. O Cowboy leva 6,5 s com 64 MB e 38 s com 8 MB. `KYLIX_TARGET` muda esse valor.

**Verificações.** Os fontes são compilados com `type_errors`: um [erro de tipo](TIPOS.md) impede a criação do executável. Módulos chamados e não encontrados são listados em um aviso.

## O que vai dentro

Entram aplicações inteiras: `kernel`, `stdlib`, as dos módulos que o programa chama e as que elas declaram no `.app`. A proposta inicial era escolher módulo a módulo. A medição mostrou que não compensa: só o módulo `io` depende de outros 180, e `kernel` com `stdlib` ocupam 2,2 MB comprimidos. Escolher menos economizaria cerca de 1,3 MB, com o risco de um módulo faltar em produção.

De cada `.beam` ficam só as partes usadas na execução. Saem o código-fonte guardado, a documentação e os tipos. `Attr` e `CInf` ficam, porque `kylix_flash` e os helpers os leem. Da VM saem os símbolos, o que a leva de 8,4 para 3,6 MB sem recompilar.

## Como funciona

```text
VM (ELF, sem símbolos) | arquivos, cada um comprimido | índice comprimido | rodapé de 32 bytes
```

O rodapé tem a posição e o tamanho do índice, a memória do programa e a marca `KYLIXBN1`. O Linux ignora o que vem depois do ELF.

1. Ao iniciar, a VM lê os últimos 32 bytes de `/proc/self/exe`. Sem a marca, segue como `erl`, `erlc` e os outros.
2. Com a marca, os arquivos aparecem na pasta `/@kylix`, que tem o formato de uma instalação do OTP e só pode ser lida. As funções de `prim_file` a atendem, então `code`, `application` e `file` não sabem da diferença.
3. Cada arquivo é descomprimido quando é lido. Um arquivo aberto com `file:open/2` vira um arquivo temporário na memória.

O código está no módulo `bundle` de [`kylix_vm.rs`](../vm/kylix_vm.rs), em `file_nif` de [`kylix_bif.rs`](../vm/kylix_bif.rs) e em [`lib/kylix_build.ks`](../lib/kylix_build.ks).

**Ambiente.** `ERL_FLAGS`, `ERL_AFLAGS`, `ERL_LIBS` e `ROOTDIR` são ignorados, para que um Erlang instalado não mude o programa. `KYLIX_TARGET` e `KYLIX_SWAP` continuam valendo.

## O que a máquina precisa ter

- **Linux x86-64 com glibc 2.34 ou mais nova:** Debian 12, Ubuntu 22.04, RHEL 9 e posteriores. O Alpine não serve, porque usa outra biblioteca C.
- **`libcrypto.so.3`** (pacote `libssl3`), só para programas que usam `crypto` ou `ssl`.
- **`ca-certificates`**, para `httpc`. O OTP lê os certificados mesmo em pedidos sem TLS.
- **Uma pasta para a memória que não cabe em `KYLIX_TARGET`.** Em um contêiner somente leitura, indique uma com `KYLIX_SWAP`.

## Limites

- **Nomes montados na execução.** Um módulo chamado só por `apply/3` com um nome calculado não é visto. Use `--app` ou `-pa`.
- **`strip`, `patchelf` e UPX** estragam o executável, porque removem o que vem depois do ELF.
- **Segundo plano.** Não há `-detached`: use systemd, Docker ou `&`.
- **Nós distribuídos.** Não há opção para dar nome ao nó. Com `net_kernel:start/2`, o `epmd` já precisa estar no ar.
- **O nome do arquivo** não pode ser `epmd`, `memsup` nem `cpu_sup`, que a VM usa para seus próprios programas.

## Testes

`make test-build` cria uma ferramenta e um serviço web e os executa com o ambiente vazio e variáveis que quebrariam outro Erlang. Confere argumentos, códigos de saída, erros, arquivos, configuração, páginas, encerramento e as mensagens de cada uso errado.
