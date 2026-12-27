# Kylix

<p align="center"><img src="docs/imagens/logo.webp" width="280" alt="O logotipo do Kylix"></p>

**Programas Erlang em um arquivo só, com pouca memória.**

O Kylix compila e executa Erlang/OTP 29. O seu programa vira um único arquivo, que você copia para outro Linux e executa, sem instalar Erlang. Ele trabalha, por padrão, dentro de 8 MB.

Serve para quem gosta dos processos leves e dos supervisores do Erlang e quer colocá-los em contêineres pequenos, em servidores baratos ou em ferramentas de linha de comando. Você escreve em `.erl`, o Erlang de sempre, ou em `.ks`, que é Erlang com formas mais curtas.

<!-- test: Olá, Ana! Seu nome tem 3 letras. -->
```sh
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

## Por que usar

- **Um arquivo só.** O `ola` acima tem 5,6 MB e começa em 0,1 s, em um Debian sem nada instalado.
- **Memória com limite.** O programa cresce até o limite que você definir. O que não cabe vai para o disco, e ele continua funcionando.
- **Sem pausas de coleta de lixo.** A memória é liberada assim que deixa de ser usada.
- **Erros antes de executar.** O compilador aponta erros de tipo e funções que não existem, sem ferramenta à parte.
- **Compatível com o que já existe.** Projetos Erlang e o `rebar3` funcionam sem alteração. O RabbitMQ e o CouchDB rodam sobre o Kylix no [sistema de votação](https://github.com/evertonagilar/kylix_voting_app).

## A linguagem `.ks`

Todo Erlang vale em um `.ks`. Além dele, há formas para o que se escreve o tempo todo:

```erlang
~f"Total: R$ {{Preco:.2f}}"                      % um texto com valores dentro
~h"<p>{{Nome}}</p>"                              % HTML: um <script> em Nome não funciona

Config.porta ?? 8080                             % um campo, e o valor se faltar
Pessoa?.endereco?.rua                            % undefined, se algo faltar no caminho

[from P in Pedidos                               % consultas em listas, mapas e tabelas ETS
 where P.total >= 100
 orderby P.total desc
 limit 10
 select P.cliente]

-type porta() :: integer() where Value in 1..65535.   % abrir(70000) não compila
```

O `.ks` é traduzido para Erlang comum: `kylix erl ola.ks` mostra o resultado, que o Erlang oficial também compila. O guia completo é [A linguagem `.ks`](docs/SINTAX_SUGAR.md).

## Um site em um arquivo

O servidor, os modelos de página na linguagem do Jinja, WebSocket, HTTP/2 e gRPC vêm com o Kylix.

<!-- test: {"soma":5} -->
```sh
cat > site.ks <<'FIM'
-module(site).
-export([main/1, ola/1, soma/1]).
-route({"/ola/<nome>", [get], ola}).
-route({"/soma/<int:a>/<int:b>", [get], soma}).

main(_) -> kylix_flash:run(?MODULE, #{port => 8090}), timer:sleep(infinity).

ola(Req)  -> ~h"<p>Olá, <b>{{Req.args.nome}}</b>!</p>".
soma(Req) -> #{soma => Req.args.a + Req.args.b}.
FIM

kylix build site.ks      # a primeira vez precisa de internet
./site &
sleep 1; curl http://localhost:8090/soma/2/3      # {"soma":5}
kill $!
```

## Início rápido

Você precisa de Linux x86-64, Docker, `git` e `make`.

```sh
git clone https://github.com/evertonagilar/kylix && cd kylix
make vm                                      # compila o Kylix, em alguns minutos
export PATH=$PWD/build/otp/bin:$PATH         # neste terminal: kylix, erl, erlc e escript
```

Agora crie o `ola.ks` do começo desta página. Para deixar os comandos sempre à mão, `make wrapper`. `make help` lista o resto.

Com o Docker, dá para compilar um programa sem preparar nada:

```sh
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/app" \
  --entrypoint /opt/kylix/otp/bin/kylix evertonagilar/kylix:1.0.5 build ola.ks
```

## Em números

Um servidor HTTP/1.1 em um núcleo, com o limite de memória do Kylix em 64 MB:

| | Pedidos por segundo | Memória |
|---|---|---|
| Kylix | 14 mil | 24 MB |
| Erlang/OTP 29 oficial | 34 mil | 60 MB |

O Kylix troca velocidade de cálculo por memória. [Como foi medido](docs/REDE.md), com TLS, HTTP/2, gRPC e WebSocket.

## Feito com o Kylix

| Projeto | O que é |
|---|---|
| [Kaptain](https://github.com/evertonagilar/kaptain) | Um Kubernetes em um arquivo, com contêineres sem Docker e sem root |
| [klink](https://github.com/evertonagilar/klink) | Liga serviços de computadores que não se enxergam na rede |
| [kcenter](https://github.com/evertonagilar/kcenter) | O painel de vários clusters Kaptain, ao vivo |
| [kproxy](https://github.com/evertonagilar/kproxy) | Um proxy reverso |
| [kutils](https://github.com/evertonagilar/kutils) | Comandos como `cat`, `sort`, `less` e `jq` |
| [kylix_voting_app](https://github.com/evertonagilar/kylix_voting_app) | Um sistema de votação com RabbitMQ e CouchDB |

## Limites

- Usa um único núcleo e roda só em Linux x86-64 com glibc 2.34 ou mais nova. O Alpine não serve.
- Cálculo intenso é mais lento que no Erlang oficial.
- Bibliotecas com partes em C (NIFs) não são carregadas. `crypto` e TLS usam o OpenSSL 3 do sistema.
- `trace`, `seq_trace` e ASN.1 PER não são suportados.

A lista completa está no [guia de uso](docs/USO.md#limites-conhecidos), e um [comparativo](docs/COMPARATIVO.md) com Elixir, Python, Ruby e Java ajuda a decidir.

## Documentação

| Assunto | Documentos |
|---|---|
| Começar | [Guia de uso](docs/USO.md) · [A linguagem `.ks`](docs/SINTAX_SUGAR.md) · [Bibliotecas e versões](docs/DEPENDENCIAS.md) |
| Sites e rede | [Flash](docs/FLASH.md) · [Templates](docs/TEMPLATES.md) · [HTTP/2](docs/HTTP2.md) · [gRPC](docs/GRPC.md) · [JSON-RPC](docs/RPC.md) · [Números](docs/REDE.md) |
| Tipos | [Tipos e avisos](docs/TIPOS.md) · [Tipos com condição](docs/REFINAMENTOS.md) |
| Bibliotecas | [Controladores](docs/RECONCILE.md) · [Fluxos](docs/STREAM.md) · [Avisos de arquivos](docs/EVENTOS.md) · [Servidor de DNS](docs/DNS.md) · [Serviço do Linux](docs/SERVICO.md) · [Certificados](docs/CERTIFICADOS.md) · [Programas isolados](docs/PLANO.md) · [Gramáticas](docs/GRAMATICA.md) · [Cabeçalhos binários](docs/PROTO.md) |
| Por dentro | [Arquitetura](docs/ARQUITETURA.md) · [Desenvolver o Kylix](docs/DESENVOLVIMENTO.md) · [O executável](docs/EXECUTAVEL.md) · [Listas](docs/LISTAS.md) |

## Licenças

O Kylix usa as bibliotecas do [Erlang/OTP 29.2.1](https://github.com/erlang/otp/tree/OTP-29.2.1). As licenças delas e dos [dados Unicode](https://www.unicode.org/license.txt) acompanham a imagem, em `/opt/kylix/licenses/OTP/`. Mantenha esses arquivos ao redistribuí-la.
