# Kylix

O Kylix compila e executa programas **Erlang/OTP 29** com pouca memória. Um programa vira um único arquivo de cerca de 6 MB, que roda em um Linux recente sem Erlang instalado e trabalha, por padrão, dentro de 8 MB de memória.

- **Um arquivo só.** `kylix build ola.ks` cria o executável `ola`. Copie-o para outro computador ou contêiner e execute.
- **Memória com limite.** O programa começa pequeno e cresce até o limite que você definir. O que não cabe vai para o disco.
- **Sem pausas de coleta de lixo.** A memória é liberada assim que deixa de ser usada.
- **Erros antes de executar.** O compilador aponta erros de tipo e funções que não existem.
- **Compatível com o que já existe.** Projetos Erlang e o `rebar3` funcionam sem alteração.

Você pode escrever em `.erl`, o Erlang de sempre, ou em `.ks`, que é Erlang com formas mais curtas.

## Primeiros passos

### Preparar

Você precisa de Linux x86-64, Docker, `git` e `make`. Na pasta do Kylix, uma vez:

```bash
make vm          # compila o Kylix
make wrapper     # cria os comandos kylix, erl, erlc, escript e epmd em ~/.local/bin
```

Para não trocar o `erl` do computador, pule o `make wrapper` e use, no terminal do teste:

```bash
export PATH=$PWD/build/otp/bin:$PATH
```

### O primeiro programa

```bash
mkdir -p /tmp/kylix-teste && cd /tmp/kylix-teste
cat > ola.ks <<'FIM'
-module(ola).
-export([main/1]).

main([])    -> io:put_chars("uso: ola nome...\n"), halt(1);
main(Nomes) -> Nomes.foreach(N -> io:put_chars(~f"{{saudacao(N)}}\n")).

saudacao(Nome) -> ~f"Olá, {{Nome}}! Seu nome tem {{Nome.size()}} letras.".
FIM

kylix build ola.ks
./ola Ana João           # Olá, Ana! Seu nome tem 3 letras. ...
```

Para ver que o `ola` não depende de nada do seu computador, execute-o em um Debian sem Erlang:

```bash
docker run --rm -e LANG=C.UTF-8 -v $PWD/ola:/ola:ro debian:bookworm-slim /ola Ana
```

### Um site em um arquivo

```bash
cat > site.ks <<'FIM'
-module(site).
-export([main/1, index/1, ola/1, soma/1]).
-route({"/", [get], index}).
-route({"/ola/<nome>", [get], ola}).
-route({"/soma/<int:a>/<int:b>", [get], soma}).

main(_) ->
    {ok, Porta} = kylix_flash:run(?MODULE, #{port => 8090}),
    io:put_chars(~f"http://localhost:{{Porta}}\n"),
    timer:sleep(infinity).

index(_)  -> ~h|<h1>Kylix</h1> <a href="/ola/Ana">Olá</a>|.
ola(Req)  -> ~h"<p>Olá, <b>{{Req.args.nome}}</b>!</p>".
soma(Req) -> #{soma => Req.args.a + Req.args.b}.
FIM

kylix build site.ks      # a primeira vez precisa de internet
./site
```

Em outro terminal:

```bash
curl http://localhost:8090/ola/Ana       # <p>Olá, <b>Ana</b>!</p>
curl http://localhost:8090/soma/2/3      # {"soma":5}
```

`Ctrl+C` encerra o site. Formulários, sessões, arquivos estáticos e modelos de página estão em [FLASH.md](docs/FLASH.md).

### Sem instalar nada além do Docker

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/app" \
  --entrypoint /opt/kylix/otp/bin/kylix evertonagilar/kylix:1.0.5 build ola.ks
```

A imagem vem do Docker Hub. Para criá-la neste computador, use `make docker-image`.

## A linguagem `.ks`

Todo Erlang vale em um `.ks`. Além dele, há estas formas:

```erlang
~f"Olá, {{Nome}}! Total: R$ {{Preco:.2f}}"       % um texto com valores dentro
~h"<p>{{Nome}}</p>"                              % HTML: um <script> em Nome não funciona

Pessoa.endereco.cidade                           % campos de um mapa
Json."user"."name"                               % o mesmo, em um JSON lido
Config.porta ?? 8080                             % um valor padrão, se faltar
Pessoa?.endereco?.rua                            % undefined, se algo faltar no caminho

Nota in 7..10                                    % comparações, também em guardas
Papel not in [admin, editor]
Total > 100 ? ~"grátis" : ~"R$ 15"               % uma escolha

defer file:close(F),                             % feito no fim, com ou sem erro

lists:map(X -> X * 2, Numeros)                   % funções curtas
Pedidos.filter(P -> P.pago).map(P -> P.total).sum()

[from P in Pedidos                               % consultas em listas, mapas e tabelas ETS
 where P.total >= 100
 orderby P.total desc
 limit 10
 select P.cliente]
```

Também dá para dar valores padrão aos argumentos (`conectar(Host, Porta ?= 5432)`), chamar um argumento pelo nome (`conectar(Host, Porta := 5433)`), transformar exceções em `{error, Motivo}` (`safecall`), criar funções para os seus tipos (`Pedido.total()`) e escrever leitores de texto com um bloco `grammar`. O guia completo, com as regras e o custo de cada forma, é [A linguagem `.ks`](docs/SINTAX_SUGAR.md).

O `.ks` é traduzido para Erlang comum antes de compilar. Para ver o resultado, ou usá-lo com `erlc`, `rebar3` e o Erlang oficial:

```bash
kylix erl ola.ks         # cria build/erl/ola.erl
```

## Erros de tipo

```bash
cat > erro.ks <<'FIM'
-module(erro).
-export([main/1]).
main(_) -> io:put_chars(~f"{{length({a, b})}} itens\n").
FIM

kylix build erro.ks      # erro.ks:3: ... length/1 expects [any()], but it is {'a','b'}
```

O executável não é criado. Com o `erlc`, o mesmo erro é um aviso, e `erlc +type_errors` o torna obrigatório. O compilador também avisa quando um laço vai ficar lento com muitos dados. Ver [TIPOS.md](docs/TIPOS.md).

Em um `.ks`, o tipo também pode dizer quais valores servem:

```erlang
-type porta() :: integer() where Value in 1..65535.

-spec abrir(porta()) -> ok.
abrir(Porta) -> ...
```

`abrir(70000)` é apontado ao compilar. Um valor que só se conhece durante a execução é conferido na entrada da função, e `--checks off` retira essa conferência. O mesmo tipo valida e converte um JSON: `Texto as voto()`. Ver [REFINAMENTOS.md](docs/REFINAMENTOS.md).

## Bibliotecas de outros projetos

Declare no módulo o nome, o endereço Git e a versão:

```bash
cat > venda.ks <<'FIM'
-module(venda).
-export([main/1]).
-depends([{jsx, "https://github.com/talentdeficit/jsx", "v3.1.0"}]).

main(_) ->
    Cliente = #{nome => ~"Ana", cidade => ~"Brasília"},
    io:put_chars(~f"{{jsx:encode(Cliente)}}\n").
FIM

kylix build venda.ks
./venda
```

O `kylix build` baixa, compila e inclui a biblioteca. O arquivo `kylix.lock`, criado ao lado do programa, guarda a versão exata de cada uma: grave-o no Git. Ver [DEPENDENCIAS.md](docs/DEPENDENCIAS.md).

## Comandos

```text
kylix build [opções] programa.ks [outro.ks | outro.erl | outro.beam]...
kylix build [opções] --start aplicação
kylix erl programa.ks                        o Erlang gerado
kylix grammar check arquivo.kg               confere uma gramática
kylix grammar test arquivo.kg texto          mostra o que ela lê de um texto
```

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
| `--update` | Procura de novo as versões do `-depends` |

**Onde o executável roda:** Linux x86-64 com glibc 2.34 ou mais nova (Debian 12, Ubuntu 22.04, RHEL 9). O Alpine não serve. Programas com `crypto` ou `ssl` pedem `libssl3`, e os que usam `httpc`, `ca-certificates`.

## Memória

`KYLIX_TARGET` define o limite na hora de executar, sem compilar de novo:

```bash
KYLIX_TARGET=64MB ./ola Ana
```

Se os dados em uso forem muito maiores que o limite, o programa continua funcionando, mas fica lento, porque passa a usar o disco. Nesse caso, aumente o valor. `KYLIX_SWAP` diz a pasta usada no disco.

## Usar no lugar do Erlang

Depois do `make wrapper`, `erl`, `erlc`, `escript` e `epmd` são os do Kylix, e o `rebar3` os usa sem saber. Nenhum outro Erlang pode vir antes no `PATH`; o comando confere isso.

```bash
erl -version             # Erlang (SMP,ASYNC_THREADS) (Kylix) emulator version 17.1.4
```

Para desfazer, apague os cinco links de `~/.local/bin` e o link `~/.local/lib/erlang`.

## Se algo falhar

| Mensagem | O que fazer |
| :--- | :--- |
| `kylix: command not found` | Repita o `make wrapper`, ou o `export PATH` de *Preparar* |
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

## Comparativo com outras soluções

| Critério | Kylix | Elixir (BEAM) | Python | Ruby | Java (JVM) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Binário único / deploy** | ~6 MB, partida em ~0,1 s | Release ~40 MB | Runtime + venv | Runtime + gems | JVM ~150 MB+ *(ou GraalVM)* |
| **Memória em repouso / teto** | 8 MB com teto duro e swap | ~30–50 MB | ~20–40 MB | ~30–60 MB | ~80–200 MB+ |
| **Concorrência / falhas** | OTP (processos + supervisores) | OTP | Async / GIL | Threads / Fibers | Virtual Threads (memória compartilhada) |
| **Multi-core** | 1 núcleo | Todos os núcleos | Limitado (GIL) | Limitado (GVL) | Todos os núcleos |
| **CPU pura (JIT)** | Interpretado, com código de máquina para o que mais executa | JIT (OTP 24+) | Interpretado (+ C) | YJIT | HotSpot JIT |
| **SO / Arquitetura** | Só Linux x86-64 (glibc ≥ 2.34) | Todos | Todos | Todos | Todos |
| **Checagem de tipos** | Integrada na compilação | Gradual (em evolução) | Externa (`mypy`/`pyright`) | Externa (`Sorbet`) | Estática forte |
| **Strings** | `"..."` lista / `~"..."` UTF-8 | `"#{...}"` UTF-8 nativo | `f"{...}"` nativo | `"#{...}"` nativo | Sem interpolação estável |
| **Ecossistema / IDE** | Herda Erlang puro | Grande (Phoenix/Ecto) | Gigante (IA/dados) | Maduro (Rails) | Gigante (enterprise) |

### Onde o Kylix se destaca

- **Deploy e pegada de memória.** `kylix build` gera um executável único de ~6 MB que sobe em ~0,1 s sem runtime instalado ([EXECUTAVEL.md](docs/EXECUTAVEL.md)). O limite `KYLIX_TARGET` com compactação de ETS, listas por tabela ([LISTAS.md](docs/LISTAS.md)) e swap automático permite rodar serviços reais em 8–18 MB de RAM, sem pausas de coleta de lixo.
- **Concorrência e resiliência.** Herda o modelo OTP completo — processos leves isolados, supervisores e mensagens imutáveis — sem memória compartilhada mutável nem GIL.
- **Verificação de tipos integrada.** Aponta erros de tipo, padrões impossíveis e funções inexistentes do OTP direto na compilação, sem ferramenta externa nem PLT do Dialyzer ([TIPOS.md](docs/TIPOS.md)).
- **Base pequena e auditável.** 3 arquivos de compilador + 2 de VM em Rust sem crates externos, fácil de ler, manter e estender.

### Onde o Kylix fica atrás

- **Um único núcleo e só Linux x86-64.** A VM não escala em múltiplos núcleos (para usar vários núcleos, é preciso subir vários processos do SO) e não roda em macOS, Windows, ARM64 nem Alpine (`musl`).
- **Velocidade de CPU pura.** O JIT do Kylix trata só os casos comuns, e laços intensivos em CPU ficam atrás da BEAM oficial e da JVM HotSpot (em [LISTAS.md](docs/LISTAS.md), percorrer 1.000 itens leva 2,0 µs no Kylix contra 0,8 µs no Erlang 29).
- **Ecossistema e NIFs nativos.** Ecossistema menor que Python, Java, Ruby e Elixir; não carrega NIFs em C arbitrários de terceiros e ainda faltam `net` e parte do `socket`.
- **Ergonomia e observabilidade.** Herda as peculiaridades sintáticas do Erlang (`"..."` como lista, variáveis maiúsculas, separadores `;`/`,`/`.` e ferramentas de IDE menos maduras) e ainda não suporta `trace`, `seq_trace` nem `system_monitor`.

## Exemplos completos

| Projeto | O que é |
| :--- | :--- |
| [kproxy](https://github.com/evertonagilar/kproxy) | Um proxy reverso |
| [kutils](https://github.com/evertonagilar/kutils) | Comandos como `cat`, `sort`, `less` e `jq` |
| [kkube](https://github.com/evertonagilar/kkube) | Um Kubernetes pequeno, em um arquivo, com contêineres sem Docker e sem root |
| [kylix_voting_app](https://github.com/evertonagilar/kylix_voting_app) | Um sistema de votação com RabbitMQ e CouchDB, em Docker e Kubernetes |

## Documentação

| Para usar | Para entender e alterar |
| :--- | :--- |
| [A linguagem `.ks`](docs/SINTAX_SUGAR.md) | [Manual de arquitetura](docs/ARQUITETURA.md) |
| [Sites com `kylix_flash`](docs/FLASH.md) | [Desenvolver o Kylix](docs/DESENVOLVIMENTO.md) |
| [Templates, na linguagem do Jinja](docs/TEMPLATES.md) | |
| [Controladores com `kylix_reconcile`](docs/RECONCILE.md) | |
| [Programas isolados com `kylix_plan`](docs/PLANO.md) | |
| [Avisos de arquivos com `kylix_events`](docs/EVENTOS.md) | |
| [Fluxos de dados com `kylix_stream`](docs/STREAM.md) | |
| [HTTP/2, servidor e cliente](docs/HTTP2.md) | |
| [gRPC e Protocol Buffers](docs/GRPC.md) | [A rede em números](docs/REDE.md) |
| [Programas de outras linguagens, com JSON-RPC](docs/RPC.md) | |
| [Cabeçalhos binários com `-proto`](docs/PROTO.md) | |
| [Bibliotecas e versões](docs/DEPENDENCIAS.md) | [Como o executável funciona](docs/EXECUTAVEL.md) |
| [Tipos com condição e conversões](docs/REFINAMENTOS.md) | |
| [Tipos e avisos](docs/TIPOS.md) | [Como as listas são guardadas](docs/LISTAS.md) |
| [Gramáticas](docs/GRAMATICA.md) | |

O Kylix usa as bibliotecas do [Erlang/OTP 29.2.1](https://github.com/erlang/otp/tree/OTP-29.2.1). As licenças delas e dos [dados Unicode](https://www.unicode.org/license.txt) acompanham a imagem, em `/opt/kylix/licenses/OTP/`. Mantenha esses arquivos ao redistribuí-la.
