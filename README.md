# Kylix v1.0.0

Um compilador **Erlang/OTP 29** minimalista e *self-hosting* em **apenas 3 arquivos** (`src/`), acompanhado de uma máquina virtual BEAM própria (**Kylix VM**) em **apenas 2 arquivos Rust** (`vm/`, sem crates externos) capazes de compilar o próprio compilador sem depender de `erl`/`beam.smp`. As bibliotecas são os módulos originais do OTP 29.2.1, recompilados pelo Kylix.

Os programas podem ser escritos em `.erl`, o Erlang de sempre, ou em `.ks`, que é Erlang com textos interpolados, HTML seguro e acesso direto aos campos de um mapa. Os exemplos abaixo usam `.ks`.

## Primeiros passos

Compilar, gerar um executável e subir um site. Os comandos podem ser copiados na ordem.

### Preparar

Na pasta do Kylix, uma vez:

```bash
make vm          # compila a VM e as bibliotecas; precisa de Docker e Rust
make wrapper     # cria os comandos erl, erlc, escript, epmd e kylix em ~/.local/bin
```

Se você não quer trocar o `erl` do computador, pule o `make wrapper` e use este comando no terminal do teste:

```bash
export PATH=$PWD/build/otp/bin:$PATH
```

Para conferir se é o Kylix que responde:

```bash
erl -version     # Erlang (SMP,ASYNC_THREADS) (Kylix) emulator version 17.1.4
```

### Compilar e executar

```bash
mkdir -p /tmp/kylix-teste && cd /tmp/kylix-teste
cat > ola.ks <<'FIM'
-module(ola).
-export([main/1, saudacao/1]).

-spec saudacao(unicode:chardata()) -> binary().
saudacao(Nome) -> ~f"Olá, {{Nome}}! Seu nome tem {{string:length(Nome)}} letras.".

main([]) -> io:format("uso: ola nome...~n"), halt(1);
main(Nomes) -> [io:put_chars(~f"{{saudacao(N)}}\n") || N <- Nomes].
FIM

kylix build ola.ks       # ola: 5.6 MB, with kernel stdlib
./ola Ana João           # Olá, Ana! Seu nome tem 3 letras. ...
```

O `ola` é um executável completo. Para provar que ele não depende de nada do seu computador, execute-o em um Debian sem Erlang:

```bash
docker run --rm -e LANG=C.UTF-8 -v $PWD/ola:/ola:ro debian:bookworm-slim /ola Ana
```

### O que há de novo em um `.ks`

```erlang
~f"Olá, {{Nome}}! Total: R$ {{Preco:.2f}}"     % um texto com valores dentro
~h|<p class="x">{{Nome}}</p>|                  % HTML: um "<script>" em Nome não funciona
Cliente.endereco.cidade                        % campos de um mapa, com chaves que são átomos
```

Todo o resto é Erlang. O `kylix build` aceita `.ks` e `.erl` no mesmo programa. Formatos, regras e limites no [manual, seção 4.4](docs/ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang).

### Usar com `erl`, `erlc` e `rebar3`

Esses comandos só conhecem o `.erl`. O `kylix erl` traduz o fonte para Erlang comum, que também compila no Erlang oficial:

```bash
kylix erl ola.ks                 # cria build/erl/ola.erl
erlc build/erl/ola.erl           # cria ola.beam
erl -noshell -eval 'io:put_chars(ola:saudacao("Ana")), halt().'
```

### Ver um erro de tipo

```bash
cat > erro.ks <<'FIM'
-module(erro).
-export([main/1]).
main(_) -> io:put_chars(~f"{{length({a, b})}} itens\n").
FIM

kylix build erro.ks              # erro.ks:3: ... length/1 expects [any()], but it is {'a','b'}
```

O executável não é criado. Em um `.erl`, o `erlc` avisa e cria o `.beam` mesmo assim, e `erlc +type_errors` falha.

### Um site em um arquivo

O servidor HTTP é o Cowboy, que não vem com o Kylix. O `kylix build` o baixa e compila na primeira vez, o que pede `git` e internet:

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

index(_) -> ~h|<h1>Kylix</h1> <a href="/ola/Ana">Olá</a>|.
ola(#{args := Args}) -> ~h"<p>Olá, <b>{{Args.nome}}</b>!</p>".
soma(#{args := #{a := A, b := B}}) -> #{soma => A + B}.
FIM

kylix build site.ks
./site
```

Em outro terminal:

```bash
curl http://localhost:8090/ola/Ana       # <p>Olá, <b>Ana</b>!</p>
curl http://localhost:8090/soma/2/3      # {"soma":5}
```

`Ctrl+C` encerra o site.

### Usar bibliotecas de outros projetos

Declare no módulo o nome da aplicação, o endereço do repositório Git e a versão (tag, branch ou commit):

```bash
cat > venda.ks <<'FIM'
-module(venda).
-export([main/1]).
-depends([{jsx, "https://github.com/talentdeficit/jsx", "v3.1.0"}]).

main(_) ->
    Cliente = #{nome => ~"Ana", endereco => #{cidade => ~"Brasília"}},
    io:put_chars(~f"{{Cliente.nome}}, de {{Cliente.endereco.cidade}}: R$ {{1234.5:.2f}}\n"),
    io:put_chars(~f"{{jsx:encode(Cliente)}}\n").
FIM

kylix build venda.ks
./venda                  # Ana, de Brasília: R$ 1234.50, e o cliente em JSON
```

O `kylix build` baixa, compila e inclui a biblioteca no executável. O arquivo `kylix.lock`, criado ao lado do programa, guarda o commit exato de cada uma: grave-o no Git junto com o programa. Regras, conflitos e limites em [DEPENDENCIAS.md](docs/DEPENDENCIAS.md).

### Opções do `kylix build`

```text
kylix build [opções] programa.ks [outro.ks | outro.erl | outro.beam]...
kylix build [opções] --start aplicação
```

| Opção | Efeito |
| :--- | :--- |
| `-o Arquivo` | Nome do executável. O padrão é o do programa |
| `-pa Pasta` | Inclui os módulos da pasta. Se houver um `.app`, entra a aplicação inteira, com `priv/` |
| `-I Pasta` | Pasta de arquivos `.hrl` |
| `--start Nome` | Serviço: inicia a aplicação, em vez de chamar `main/1`. Se ela terminar, o programa termina |
| `--config Arquivo` | O `sys.config` do programa |
| `--app Nome` | Inclui mais uma aplicação, quando ela só é chamada por um nome montado durante a execução |
| `--update` | Procura de novo as versões do `-depends`, em vez de usar as do `kylix.lock` |
| `--target Tamanho` | Memória do programa, como `16MB`. O padrão é o da VM, 8 MB |

Com `--start`, `code:priv_dir/1` funciona dentro do executável e `SIGTERM` encerra as aplicações em ordem.

**A máquina de destino precisa de** Linux x86-64 com glibc 2.34 ou mais nova (Debian 12, Ubuntu 22.04, RHEL 9). O Alpine não serve. Programas com `crypto` ou `ssl` pedem `libssl3`, e os que usam `httpc`, `ca-certificates`.

### Se algo falhar

| Mensagem | O que fazer |
| :--- | :--- |
| `kylix: command not found` | Repita o `make wrapper`, ou o `export PATH` de *Preparar* |
| `Warning: modules called and not found` | Inclua a pasta desses módulos com `-pa` |
| `does not export main/1` | O primeiro arquivo do comando precisa ter `main/1` |
| `all of them are full, and there is no file for the rest` | Aponte `KYLIX_SWAP` para uma pasta em que se possa gravar, ou aumente `KYLIX_TARGET` |

## Arquitetura (3 arquivos de compilador + 2 arquivos de VM)

O [manual de arquitetura](docs/ARQUITETURA.md) explica o projeto para quem está chegando: como o código é gerado, como a VM funciona e como alterar cada parte.

### Compilador (3 arquivos Erlang)

| Arquivo | Responsabilidade |
| :--- | :--- |
| `src/kylix_front.erl` | Lexer (OTP 29, EEP-64 triple-quoted strings, EEP-66 sigils, EEP-75 based floats), Pré-processador (`-define`, `-ifdef`/`-if`, `-include`, `-include_lib`), Parser Recursive Descent + Pratt (EEP-78, EEP-79, `maybe`, `f(X)(Y)`) e ponte de `parse_transform` (`AST ↔ Abstract Format`). |
| `src/kylix_mid.erl` | Middle-end / Core IR: renomeação única de variáveis, exportação de variáveis em branches, *lowering* de records tradicionais e Native Records (EEP-79), `maybe`, closures (anônimas e nomeadas), comprehensions (listas, mapas, binários, multi-valued, strict, zip, `compr_assign`) e `module_info/0,1`. |
| `src/kylix_beam.erl` | Back-end BEAM (TCO, alocação de registradores, quadro na pilha só nos caminhos que chamam, testes repetidos eliminados, `try/catch/after`, `receive`, mapas, bitstrings, guards, Native Records), assembler IFF `.beam` determinístico e driver CLI. |

### Kylix VM (2 arquivos Rust, zero crates externos)

| Arquivo | Responsabilidade |
| :--- | :--- |
| `vm/kylix_vm.rs` | Átomos, `BigInt` e termos com a ordenação do Erlang, loader IFF `.beam` do OTP 29, processos, sinais e escalonador, interpretador BEAM, ligação dos NIFs e CLI (`-pa`, `-main`, `-run`, `-eval`, `-print`, `--version` e as opções do `erl`). |
| `vm/kylix_bif.rs` | O que no OTP é código C: BIFs do ERTS, ETS, formato externo de termos, `re`, drivers `tcp_inet`, `udp_inet` e `ram_file_drv`, programas externos (`open_port`) e os NIFs de `prim_file`, `prim_buffer`, `zlib`, `prim_tty`, `crypto` e `asn1rt_nif` (BER). |

A regra é usar sempre o código Erlang original do OTP. Só há implementação em Rust
quando o original é em C. A própria VM só tem dois módulos Erlang:
`src/kylix_boot.erl` inicia o programa, e `src/kylix_helper.erl` ativa os helpers.

#### Como a VM executa

- **Carga preguiçosa.** O loader verifica o módulo e guarda os chunks. As instruções só são decodificadas na primeira chamada, porque uma release carrega muitos módulos que nunca executa.
- **Código compacto.** Na primeira execução, o módulo vira uma sequência de operações de 24 bytes com operandos já resolvidos. O que essa forma não cobre, erros inclusive, volta ao interpretador completo na mesma instrução.
- **Ligação direta.** Cada chamada externa guarda o destino, seja função ou BIF, até que algum módulo seja carregado.
- **Último uso.** Uma análise feita na carga marca a última leitura de cada registrador. Um valor sem outro dono é movido, e tuplas, mapas e listas são alterados no lugar.
- **Listas.** Pedaços de até 256 bytes no lugar de uma célula por elemento, com 1 byte por letra. O ritmo de uso decide o tamanho de cada pedaço. Ver [LISTAS.md](docs/LISTAS.md).
- **Quadros.** Uma função que chama a si mesma do mesmo ponto usa um só quadro com um contador, e a volta monta a lista em uma única operação.
- **Memória.** Contagem de referências, sem pausas de coleta. Os termos têm 16 bytes, e um texto de até 64 bytes é um só bloco com 8 de cabeçalho.
- **Stack traces.** A exceção guarda só os endereços. A lista é montada quando alguém a pede.
- **Memória com alvo.** `KYLIX_TARGET=64MB` (ou `erl -target 64MB`) diz quanta memória a VM pode ter. O padrão é 8 MB. Ela começa com pouco e só cresce quando os processos esperam demais por memória, sem passar do alvo. O que não cabe é compactado e, por fim, vai para um arquivo. Para reservar uma quantidade fixa na partida, use `KYLIX_POOLS=N` (N pools de 2 MB) sem definir o alvo.
- **Tabelas ETS.** As linhas ficam compactadas em bytes, e as que estão em uso voltam a ser termos. `KYLIX_ETS=terms` desliga a compactação.
- **Helpers.** Um módulo com `-helper(foo)` e `-replace([calc/1])` troca funções de `foo.beam` sem recompilá-lo, e `inherited(...)` chama a original. `KYLIX_HELPERS=pasta` os ativa na partida, e `kylix_helper:load/1`, com o sistema no ar. Regras e cuidados no [manual, seção 8.6](docs/ARQUITETURA.md).
- **Tipos.** O compilador aponta erros de tipo, padrões que nunca casam e funções inexistentes do OTP, sem precisar do Dialyzer. `erlc +type_errors` faz a compilação falhar. Ver [TIPOS.md](docs/TIPOS.md).
- **Desempenho.** O compilador avisa quando um laço fica lento com muitos dados, como `Lista ++ [X]` a cada volta, e diz o que usar no lugar. `+nowarn_performance` desliga.
- **Executáveis.** `kylix build programa.ks` cria um arquivo único, de cerca de 6 MB, que roda sem Erlang nem Kylix. Serve também para serviços completos. Uso em [Primeiros passos](#primeiros-passos), funcionamento em [EXECUTAVEL.md](docs/EXECUTAVEL.md).
- **Fontes `.ks`.** `lib/kylix_ks.erl` os traduz para Erlang comum antes da compilação. O compilador não muda, e o resultado compila em qualquer Erlang/OTP 27 ou mais novo.
- **Bibliotecas.** A pasta `lib/` ajuda a criar outras linguagens: `kylix_grammar` gera leitores a partir de uma gramática, com mensagens de erro que apontam o lugar, e `kylix_template` monta textos. Ver [GRAMATICA.md](docs/GRAMATICA.md). Com `kylix_flash`, um módulo vira um site, no estilo do Flask. Ver [FLASH.md](docs/FLASH.md).
- **Pilha.** Percorrer termos muito aninhados é recursivo, então a VM roda em uma pilha de 16 GB virtuais. Só a parte usada ocupa memória.

A VM usa um único núcleo e roda somente em Linux.

### Limites conhecidos

- `crypto` e TLS (`ssl`, `https`) usam a biblioteca do sistema, `libcrypto.so.3` (OpenSSL 3), como o Erlang oficial. Sem ela, o `crypto` não carrega. As *engines* do OpenSSL, obsoletas, respondem `notsup`.
- `socket`, `net` e `zstd` não funcionam, pois faltam as bibliotecas nativas `prim_socket`, `prim_net` e `zstd`. `gen_tcp`, `gen_udp` e `inet` funcionam. SCTP não é suportado.
- A distribuição entre nós funciona com Kylix, Erlang/OTP 29 e Java (JInterface). Sobre TLS, não foi testada.
- A memória que a VM já usou não volta ao sistema: fica para ela usar de novo, até o alvo. Um programa com muito mais dados em uso do que esse limite funciona, mas fica lento, porque troca páginas com o disco. Nesse caso, aumente o `KYLIX_TARGET`.
- `trace`, `seq_trace` e os eventos de `system_monitor` não são suportados. ASN.1 PER também não.
- Os módulos não trazem o chunk de documentação, então `h/1` do shell não mostra ajuda.
- A ordem de iteração de mapas e tabelas `set` pode diferir da do OTP.

## Requisitos

- **Docker com BuildKit** — para gerar as bibliotecas e rodar os testes com o Erlang oficial (`make test-docker`)
- **Erlang/OTP 29+** no computador é opcional: o próprio Kylix, com `make wrapper`, faz o bootstrap
- **Rust** (`rustc`, edition 2021) — para compilar a `kylix_vm` (zero crates externos)
- `git` e `make`

## Usar o Kylix como o Erlang do computador

`make wrapper` cria links em `~/.local` (ou em `PREFIX`) para a árvore do Kylix, que tem a
mesma organização e os mesmos nomes de uma instalação do OTP 29: `erl`, `erlc`, `escript`, `kylix` e
`epmd`. O `rebar3` e os projetos usam o Kylix sem saber. Nenhum outro Erlang pode vir antes
no `PATH`, e o alvo confere isso.

```bash
make wrapper
erl -version              # Erlang (SMP,ASYNC_THREADS) (Kylix) emulator version 17.1.4
```

Todos esses nomes são links para um só executável, que age conforme o nome com que é chamado.
Para desfazer, apague esses quatro links de `~/.local/bin` e o link `~/.local/lib/erlang`.

### Imagens do ems-bus e do unb-servicos

O `Dockerfile` do ems-bus instala um Erlang dentro da imagem, fora do alcance desses links.
`make wrapper-ems-bus` resolve isso com um link `docker-compose.override.yml` na pasta do
ems-bus, que o Compose lê sozinho e o git local ignora. Ele troca a etapa de instalação pelo
`ems-bus.tar.gz` que o `build.sh` acabou de gerar com o Kylix. Os arquivos do projeto não mudam.

```bash
make wrapper-ems-bus      # uma vez, na raiz do Kylix. Aceita EMS_BUS=pasta
(cd ~/desenvolvimento/unb/barramento/unb_servicos && make up)
make check-image          # confere se a imagem gerada é toda do Kylix
```

O `Dockerfile` do unb-servicos parte de `hub.sti.unb.br/sas/erlangms:<versão>`. O build grava a
imagem do Kylix com esse nome. Se um `docker pull` trouxer a oficial de volta,
`make kylix-alias-image` aponta o nome de novo para a do Kylix e guarda a outra como
`erlangms-oficial:<versão>`. Tudo só neste computador.

Nessa imagem, o barramento não grava no banco os tokens de cada login: o build muda
`persist_token_sgbd_enabled` para `false` no catálogo que vai para dentro dela. Assim os testes não
deixam linhas no banco, e os tokens só valem enquanto o barramento está no ar.

As imagens locais ficam com os mesmos nomes das oficiais do Harbor. **Não faça `docker push` delas.**
Para voltar ao Erlang oficial, apague o link e gere a imagem de novo.

### HTTPS, OAuth2 e LDAP no unb-servicos

O barramento atende em `https://servicos.desenv.unb.br` (porta 443), com LDAP na 2389. Usuários e
clientes de teste ficam em `users.json` e `clients.json`, na pasta `barramento/config` do
unb-servicos. O barramento os lê quando sobe.

```bash
make hosts          # aponta servicos.desenv.unb.br para este computador (sudo pede a senha)
make hosts-show     # mostra o que está valendo
make hosts-off      # devolve o /etc/hosts ao que era
```

`make hosts` guarda como comentário as linhas que já citavam o domínio. Use `DOMAIN` e `IP` para
outros valores.

Os portais, como o `/sipesweb`, são páginas do servidor real, no mesmo domínio do barramento. Para
abrir um portal que faz login no barramento local, use este alvo no lugar do `make hosts`:

```bash
make portal                          # depois do make up; PORTALS="sipesweb outro" para mais de um
make portal-off
```

Ele sobe um nginx que busca as páginas do portal no servidor real e manda todo o resto
(`/authorize`, `/login`, `/dados`) ao barramento local.

Para testar sem navegador:

```bash
curl -sk -X POST https://servicos.desenv.unb.br/authorize \
  -d "grant_type=password&username=USUARIO&password=SENHA&client_id=ID&client_secret=SEGREDO"
ldapsearch -x -H ldap://localhost:2389 -D "uid=USUARIO,dc=unb,dc=br" -w SENHA \
  -b "dc=unb,dc=br" uid=LOGIN
```

## Docker e Compose

A imagem `evertonagilar/kylix:1.0.0` inclui a Kylix VM, o compilador Stage 3
e bibliotecas recompiladas pelo Kylix a partir dos fontes do OTP 29.2.1.
O build compara os três estágios byte a byte. A imagem final roda como
usuário `kylix` (UID 10001), sem `erl`, `erlc`, `beam.smp` ou Rust.

Com Docker, BuildKit, Compose v2 ou superior, Git e Make, execute na raiz do projeto.

```bash
make docker-image
docker run --rm evertonagilar/kylix:1.0.0

# Compilar o ems-bus, iniciar o serviço e aguardar o healthcheck
make docker-up
curl -i http://127.0.0.1:2301/
docker compose logs -f ems-bus
make docker-down
```

`make docker-up` também funciona na primeira execução. Ele constrói a imagem
localmente, baixa o ems-bus se necessário e usa o rebar3 com o Kylix para
compilar a aplicação e as dependências dentro do Docker. O build verifica
o campo `compile_info` de cada módulo. O Compose monta `build/docker/ebin`,
`priv/conf`, `priv/catalog` e `priv/www` em modo somente leitura.

O exemplo publica apenas HTTP na interface local. Para trocar a porta, use
`EMS_HTTP_PORT=8080 make docker-up`. O banco usa `tmpfs` em
`/app/priv/db` e perde os dados ao parar o container. O exemplo não inclui
o dashboard nem os drivers ODBC.

Para compilar um programa seu sem instalar nada além do Docker, monte a pasta do
código e use o seu UID, para que o executável seja seu:

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/app" \
  --entrypoint /opt/kylix/otp/bin/kylix evertonagilar/kylix:1.0.0 build ola.ks
./ola Ana
```

### Bibliotecas do OTP e testes de conformidade

O Dockerfile fixa a imagem de origem pelo digest. O compilador Stage 2
executado sobre a BEAM oficial compila os 393 módulos de `stdlib`, `kernel`,
`sasl`, `mnesia`, `inets`, `ssl` e `crypto`. Os arquivos `.app` e os cabeçalhos
públicos acompanham os módulos em `/opt/kylix/otp/lib`. O build confere a versão
do compilador em cada `.beam` e compara as exportações com a distribuição oficial.

O alvo `make vm` inclui `make otp` e requer Docker com BuildKit para preparar
a biblioteca. A VM localiza `build/otp` ao lado do executável ou `otp` na
raiz da instalação quando o executável está em `bin`. Esses módulos têm
prioridade sobre `-pa`. Também são recompilados `asn1`, `public_key`, `os_mon`,
`xmerl`, `syntax_tools`, `compiler`, `odbc` e os módulos Erlang do ERTS (`erlang`,
`prim_file`, `zlib` e outros), sem casos próprios na suíte de conformidade.
A presença de um módulo não garante que suas funções nativas existam na VM.
O módulo `zstd` acompanha a biblioteca, mas fica fora da suíte porque não carrega.

Cada módulo tem um arquivo em `test/otp/<aplicação>/<módulo>.terms`.
O build confere as assinaturas dos arquivos contra as exportações da versão
oficial. Falta de arquivo, função ausente e aridade extra interrompem o build.

```bash
# Verificação usada no build da imagem
make test-otp-libs

# Verificação de um módulo, incluindo seus casos isolados
make test-otp-full MODULE=lists
cat build/otp-libs/module.tsv

# Suíte completa e relatório por função
make test-otp-full
awk -F '\t' 'NR == 1 || $6 != "pass"' build/otp-libs/full.tsv
```

O relatório rápido `coverage.tsv` compara as exportações e a rejeição de aridade
incorreta nas duas VMs. Também executa os casos em lote. A marca `pending`
indica que a chamada com aridade correta está na suíte isolada. Essa suíte
é mais demorada e pode falhar mesmo quando a imagem foi construída.

Os arquivos aceitam termos Erlang terminados por ponto. Por exemplo,
`{reverse,[[1,2,3]]}.` testa `lists:reverse/1` no lote e
`{isolated, map, [{fixture,inc},[1,2,3]]}.` testa `lists:map/2`
com uma função criada localmente. Os dados e funções auxiliares ficam em
`test/kylix_otp_probe.erl`. Use o modo isolado para novos casos que alteram
estado, iniciam serviços ou podem bloquear. Cada caso isolado inicia duas
VMs em processos separados, com diretórios temporários limpos, três segundos
por execução e um contêiner sem rede externa ou montagem do projeto.

A coluna `behavior` registra a comparação de retornos e exceções. Para os
casos isolados, `same_error` indica o mesmo retorno `{error, Motivo}` e
`same_exception` indica a mesma classe e motivo de exceção. Esses resultados
cobrem o caminho de erro. As colunas `otp` e `kylix` resumem os resultados sem
imprimir seus conteúdos. A suíte completa retorna erro se houver diferenças,
chamadas sem implementação, falhas de preparação ou execuções inconclusivas.
Compare o relatório com os argumentos do arquivo do módulo antes de atribuir
uma diferença à VM. Relógios, identificadores, recursos nativos e serviços
ausentes podem alterar os resultados. Casos com entradas inválidas não
comprovam o funcionamento com entradas válidas.

Os avisos de autoria e as licenças do [Erlang/OTP 29.2.1](https://github.com/erlang/otp/tree/OTP-29.2.1)
e dos [dados Unicode](https://www.unicode.org/license.txt) acompanham a imagem
em `/opt/kylix/licenses/OTP/`. Preserve esses arquivos ao redistribuir as bibliotecas.

## Como usar

```bash
# Bootstrap completo do compilador (erlc -> stage0 -> stage1 -> stage2)
# e verificação de fixpoint byte a byte (stage1 == stage2)
make bootstrap

# Compilar a Kylix VM em Rust (build/kylix_vm)
make vm

# Stage-3 self-hosting: executar o compilador Kylix DENTRO da Kylix VM (ZERO erl/beam.smp)
# e comprovar que os .beam gerados têm SHA-256 100% idênticos ao Stage 2
make stage3

# Testes de runtime da Kylix VM (processos, memória, ETS, Mnesia, TCP, regex, crypto) + Stage-3
make test-vm

# Suíte diferencial rigorosa de BIFs (550 verificações exatas =:= kylix_vm vs erl)
make test-bifs

# Suíte diferencial kylix vs erlc + compilação/validação de toda a stdlib OTP 29
make test-compat

# Suítes oficiais do compilador Erlang/OTP (lib/compiler/test/*_SUITE.erl) no Kylix + Kylix VM
make test-otp

# Fuzzing diferencial (2 mil funções aleatórias: erlc+erl == kylix+BEAM == kylix+kylix_vm)
make test-fuzz

# Build e execução real do erlangMS/ems-bus (+ 9 dependências) compilado pelo Kylix Stage 2
make test-emsbus

# Executar o erlangMS/ems-bus 100% DENTRO da Kylix VM (ZERO erl/beam.smp) — interativo na porta 2301
make run-emsbus-vm

# Teste diferencial de conformidade usando `ems_util.erl` e `sha1.erl` do ems-bus (erlc+erl vs kylix+BEAM vs kylix+kylix_vm)
make test-emsutil

# Teste automatizado HTTP + OAuth2 + LDAPv3 ao vivo do erlangMS/ems-bus dentro da Kylix VM (10/10 checks)
make test-emsbus-vm

# Fontes .ks: valores, erros e linhas, no Kylix e no Erlang oficial
make test-ks

# Executar todas as suítes
make test
```

### Compilar arquivos `.erl` diretamente, só com a Kylix VM

```bash
./build/kylix_vm -pa build/stage3 -main kylix_beam -o ebin meu_modulo.erl
./build/kylix_vm -pa ebin -main meu_modulo
```

### Usar o Kylix como compilador drop-in em qualquer projeto `rebar3` / `erlc` (sem alterar `build.sh` nem `start.sh`)

**Opção A — Ativar na sessão atual do terminal:**
```bash
eval "$(make env)"

# A partir daqui, ./build.sh, rebar3 e erlc usam o Kylix automaticamente:
cd test/projects/erlangms/ems-bus
./build.sh
./start.sh

# Para desativar e voltar ao compilador oficial do OTP:
eval "$(make -C /home/evertonagilar/devops/IA/kylix unenv)"
```

**Opção B — Por comando:**
```bash
cd test/projects/erlangms/ems-bus
../../../../bin/kylix-run ./build.sh
./start.sh
```

`bin/kylix-run` coloca o shim `compile.beam` (compilado pelo próprio Kylix) e `bin/erlc` à frente do compilador oficial do OTP via `ERL_AFLAGS` e `PATH`, garantindo que 100% dos `.beam` gerados pelo `rebar3` sejam compilados pelo Kylix (`compile_info` com `{version, "kylix-1.0.0"}`).

## Histórico da Sessão

Veja [`docs/SESSION_HISTORY.md`](docs/SESSION_HISTORY.md) para o registro completo da conversa, decisões arquiteturais e contexto de continuidade do projeto.

