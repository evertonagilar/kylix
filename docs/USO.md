# Guia de uso

O [README](../README.md) mostra como preparar o Kylix e compilar o primeiro programa. Aqui estão os comandos, as opções e o que fazer quando algo falha.

## Comandos

```text
kylix build [opções] [pasta | programa.ks | outro.erl | outro.beam]...
kylix build [opções] --start aplicação
kylix erl programa.ks                        o Erlang gerado
kylix grammar check arquivo.kg               confere uma gramática
kylix grammar test arquivo.kg texto          mostra o que ela lê de um texto
kylix vfs create saida.kvfs fonte...         empacota pastas/arquivos em um .kvfs
kylix vfs info arquivo.kvfs                  mostra resumo da imagem .kvfs
kylix vfs list arquivo.kvfs [pasta]          lista arquivos do .kvfs
kylix vfs read arquivo.kvfs caminho          imprime um arquivo do .kvfs
kylix vfs mount arquivo.kvfs ponto_montagem  monta o .kvfs no Linux via FUSE
```

Quando recebe uma pasta (como `kylix build .`) ou nenhum arquivo, o `kylix build` entra em **modo projeto**: descobre automaticamente `src/*.ks`, `src/*.erl`, `src/*.app.src`, resolve dependências `-depends`, compila templates e gera uma imagem de filesystem virtual (`.kvfs`, via módulo `kylix_vfs`) contendo apenas o necessário para execução (`bin`, `lib`, `static`, `templates`, `args`, `sys.config`), embutida no executável final com carregamento sob demanda via `mmap`. Pastas auxiliares do projeto (como `docs/`, `test/`, `.git/`) não entram na imagem.

O módulo `kylix_vfs` também pode ser usado diretamente por qualquer aplicação Kylix para criar e ler imagens `.kvfs` (`kylix_vfs:create/2,3`, `kylix_vfs:info/1`, `kylix_vfs:list/1,2`, `kylix_vfs:read/2`, `kylix_vfs:embed/4`). Ver [VFS.md](VFS.md).

| Opção do `build` | Efeito |
| :--- | :--- |
| `-o Arquivo` | Nome do executável. O padrão é o do programa |
| `--target Tamanho` | Limite de memória, como `16MB`. O padrão é 8 MB |
| `-pa Pasta` | Inclui os módulos da pasta. Se houver um `.app`, entra a aplicação inteira |
| `-I Pasta` | Pasta de arquivos `.hrl` |
| `--start Nome` | Serviço: inicia a aplicação, em vez de chamar `main/1` |
| `--config Arquivo` | O `sys.config` do programa |
| `--app Nome` | Inclui mais uma aplicação, quando ela só é chamada por um nome montado durante a execução |
| `--checks full\|on\|off` | O que conferir das `-spec` durante a execução: entrada e resultado, só a entrada (o padrão) ou nada |
| `--strict-types` | Recusa `any()`/`term()`, exige `-spec` nos exports e avisa sobre `list()`/`map()`/`tuple()` sem forma em `.ks` |
| `--update` | Procura de novo as versões do `-depends` |

**Onde o executável roda:** Linux x86-64 com glibc 2.34 ou mais nova (Debian 12, Ubuntu 22.04, RHEL 9). O Alpine não serve. Programas com `crypto` ou `ssl` pedem `libssl3`, e os que usam `httpc`, `ca-certificates`.

## Memória

`KYLIX_TARGET` define o limite na hora de executar, sem compilar de novo:

```bash
KYLIX_TARGET=64MB ./ola Ana
```

Se os dados em uso forem muito maiores que o limite, o programa continua funcionando, mas fica lento, porque passa a usar o disco. Nesse caso, aumente o valor. `KYLIX_SWAP` diz a pasta usada no disco.

## Erros de tipo

```bash
cat > erro.ks <<'FIM'
-module(erro).
-export([main/1]).
main(_) -> io:put_chars(~f"{{length({a, b})}} itens\n").
FIM

kylix build erro.ks      # erro.ks:3: ... length/1 expects [any()], but it is {'a','b'}
```

O executável não é criado. Com o `erlc`, o mesmo erro é um aviso, e `erlc +type_errors` o torna obrigatório. O compilador também avisa quando um laço vai ficar lento com muitos dados. Ver [TIPOS.md](TIPOS.md).

Em um `.ks`, o tipo também pode dizer quais valores servem:

```erlang
-type porta() :: integer() where Value in 1..65535.

-spec abrir(porta()) -> ok.
abrir(Porta) -> ...
```

`abrir(70000)` é apontado ao compilar. Um valor que só se conhece durante a execução é conferido na entrada da função, e `--checks off` retira essa conferência. O mesmo tipo valida e converte um JSON: `Texto as voto()`. Ver [REFINAMENTOS.md](REFINAMENTOS.md).

## Bibliotecas de outros projetos

Declare no módulo o nome, o endereço Git e a versão:

```bash
cat > venda.ks <<'FIM'
-module(venda).
-export([main/1]).
-depends([{jsx, "https://github.com/talentdeficit/jsx", "v3.1.0"}]).

main(_) ->
    Cliente = #{nome => "Ana", cidade => "Brasília"},
    io:put_chars(~f"{{jsx:encode(Cliente)}}\n").
FIM

kylix build venda.ks
./venda
```

O `kylix build` baixa, compila e inclui a biblioteca. O arquivo `kylix.lock`, criado ao lado do programa, guarda a versão exata de cada uma: grave-o no Git. Ver [DEPENDENCIAS.md](DEPENDENCIAS.md).

## Usar no lugar do Erlang

Depois do `make wrapper`, `erl`, `erlc`, `escript` e `epmd` são os do Kylix, e o `rebar3` os usa sem saber. Nenhum outro Erlang pode vir antes no `PATH`; o comando confere isso.

```bash
erl -version             # Erlang (SMP,ASYNC_THREADS) (Kylix) emulator version 17.1.4
```

Para desfazer, apague os cinco links de `~/.local/bin` e o link `~/.local/lib/erlang`.

## Sem dependências no computador de destino

Para ver que um programa não depende de nada do seu computador, execute-o em um Debian sem Erlang:

```bash
docker run --rm -e LANG=C.UTF-8 -v $PWD/ola:/ola:ro debian:bookworm-slim /ola Ana
```

A imagem `evertonagilar/kylix` vem do Docker Hub. Para criá-la neste computador, use `make docker-image`.

## Se algo falhar

| Mensagem | O que fazer |
| :--- | :--- |
| `kylix: command not found` | Repita o `make wrapper`, ou o `export PATH` do README |
| `Warning: modules called and not found` | Inclua a pasta desses módulos com `-pa` |
| `does not export main/1` | O primeiro arquivo do comando precisa ter `main/1` |
| `all of them are full, and there is no file for the rest` | Aponte `KYLIX_SWAP` para uma pasta em que se possa gravar, ou aumente `KYLIX_TARGET` |

## Limites conhecidos

- Usa um único núcleo e roda só em Linux x86-64.
- `crypto` e TLS usam o OpenSSL 3 do sistema (`libcrypto.so.3`). Sem ele, não funcionam. As *engines* do OpenSSL não são suportadas.
- `zstd` usa a `libzstd.so.1` do sistema.
- `socket` tem o principal: TCP, UDP e sockets Unix, com `nowait`. Faltam `sendmsg`, `recvmsg`, `ioctl` e boa parte das opções. `net` e SCTP não funcionam. `gen_tcp`, `gen_udp` e `inet` funcionam.
- Bibliotecas com partes em C (NIFs) não são carregadas.
- Nós Kylix se comunicam com Kylix, Erlang/OTP 29 e Java. Sobre TLS, isso não foi testado.
- `trace`, `seq_trace`, os eventos de `system_monitor` e ASN.1 PER não são suportados.
- `h/1` do shell não mostra ajuda.
- A ordem dos elementos de mapas e de tabelas `set` pode ser diferente da do Erlang oficial.

