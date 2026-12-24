# Kylix v1.0.0

Um compilador **Erlang/OTP 29** minimalista e *self-hosting* em **apenas 3 arquivos** (`src/`), acompanhado de uma máquina virtual BEAM própria (**Kylix VM**) em **apenas 2 arquivos Rust** (`vm/`, sem crates externos) capazes de compilar o próprio compilador sem depender de `erl`/`beam.smp`. As bibliotecas são os módulos originais do OTP 29.2.1, recompilados pelo Kylix.

## Arquitetura (3 arquivos de compilador + 2 arquivos de VM)

### Compilador (3 arquivos Erlang)

| Arquivo | Responsabilidade |
| :--- | :--- |
| `src/kylix_front.erl` | Lexer (OTP 29, EEP-64 triple-quoted strings, EEP-66 sigils, EEP-75 based floats), Pré-processador (`-define`, `-ifdef`/`-if`, `-include`, `-include_lib`), Parser Recursive Descent + Pratt (EEP-78, EEP-79, `maybe`, `f(X)(Y)`) e ponte de `parse_transform` (`AST ↔ Abstract Format`). |
| `src/kylix_mid.erl` | Middle-end / Core IR: renomeação única de variáveis, exportação de variáveis em branches, *lowering* de records tradicionais e Native Records (EEP-79), `maybe`, closures (anônimas e nomeadas), comprehensions (listas, mapas, binários, multi-valued, strict, zip, `compr_assign`) e `module_info/0,1`. |
| `src/kylix_beam.erl` | Back-end BEAM (TCO, frame em 3 zonas com reuso de temporários, `try/catch/after`, `receive`, mapas, bitstrings, guards, Native Records), assembler IFF `.beam` determinístico e driver CLI. |

### Kylix VM (2 arquivos Rust, zero crates externos)

| Arquivo | Responsabilidade |
| :--- | :--- |
| `vm/kylix_vm.rs` | Átomos, `BigInt` e termos com a ordenação do Erlang, loader IFF `.beam` do OTP 29, processos, sinais e escalonador, interpretador BEAM, ligação dos NIFs e CLI (`-pa`, `-main`, `-run`, `-eval`, `-print`, `-keepalive`, `--version`). |
| `vm/kylix_bif.rs` | O que no OTP é código C: BIFs do ERTS, ETS, formato externo de termos, `re`, drivers `tcp_inet`, `udp_inet` e `ram_file_drv`, programas externos (`open_port`) e os NIFs de `prim_file`, `prim_buffer`, `zlib`, `prim_tty`, `crypto` (parcial) e `asn1rt_nif` (BER). |

A regra é usar sempre o código Erlang original do OTP. Só há implementação em Rust
quando o original é em C. `src/kylix_boot.erl` é o único módulo Erlang da própria VM:
inicia o `kernel` e a `stdlib` e chama o programa.

A VM roda somente em Linux.

### Limites conhecidos

- `crypto` tem hashes, HMAC e números aleatórios, mas não cifras nem chaves públicas. TLS (`ssl`, `https`) não funciona.
- `socket`, `net` e `zstd` não funcionam, pois faltam as bibliotecas nativas `prim_socket`, `prim_net` e `zstd`. `gen_tcp`, `gen_udp` e `inet` funcionam. SCTP não é suportado.
- Não há distribuição entre nós, exceto a ponte do JInterface descrita no fim deste arquivo.
- `trace`, `seq_trace` e os eventos de `system_monitor` não são suportados. ASN.1 PER também não.
- Os módulos não trazem o chunk de documentação, então `h/1` do shell não mostra ajuda.
- Processos encerrados e expressões regulares compiladas não liberam toda a memória, o que importa em serviços de longa duração.
- A ordem de iteração de mapas e tabelas `set` pode diferir da do OTP.

## Requisitos

- **Erlang/OTP 29+** (`erl`, `erlc`) — para o bootstrap inicial (Stage 0) e testes diferenciais
- **Rust** (`rustc`, edition 2021) — para compilar a `kylix_vm` (zero crates externos)
- `git` e `make`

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

Para compilar e executar um módulo próprio com `main/1`, monte o diretório
do código e use o UID do host para gravar o arquivo `.beam`.

```bash
docker run --rm --user "$(id -u):$(id -g)" -v "$PWD:/app" \
  evertonagilar/kylix:1.0.0 -main kylix_beam -o . meu_modulo.erl
docker run --rm -v "$PWD:/app:ro" \
  evertonagilar/kylix:1.0.0 -pa /app -main meu_modulo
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

# Rodar os 20 testes de runtime da Kylix VM (OTP, Mnesia, TCP, regex, crypto) + Stage-3
make test-vm

# Suíte diferencial rigorosa de BIFs (344 verificações exatas =:= kylix_vm vs erl)
make test-bifs

# Suíte diferencial kylix vs erlc + compilação/validação de toda a stdlib OTP 29
make test-compat

# Suítes oficiais do compilador Erlang/OTP (lib/compiler/test/*_SUITE.erl) no Kylix + Kylix VM
make test-otp

# Fuzzing diferencial (300 funções aleatórias: erlc+erl == kylix+BEAM == kylix+kylix_vm)
make test-fuzz

# Build e execução real do erlangMS/ems-bus (+ 9 dependências) compilado pelo Kylix Stage 2
make test-emsbus

# Executar o erlangMS/ems-bus 100% DENTRO da Kylix VM (ZERO erl/beam.smp) — interativo na porta 2301
make run-emsbus-vm

# Teste diferencial de conformidade usando `ems_util.erl` e `sha1.erl` do ems-bus (erlc+erl vs kylix+BEAM vs kylix+kylix_vm)
make test-emsutil

# Teste automatizado HTTP + OAuth2 + LDAPv3 ao vivo do erlangMS/ems-bus dentro da Kylix VM (10/10 checks)
make test-emsbus-vm

# Executar toda a suíte (compatibilidade + Kylix VM + ems-bus na BEAM + ems-bus na Kylix VM)
make test
```

### Compilar arquivos diretamente SEM `erl` usando a Kylix VM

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

### JInterface local e EMS Bus

Os checkouts do laboratório ficam em `test/projects/erlangms/{ems-bus,sdk}`.
Use `make fetch-emsbus jinterface` para baixar os projetos ausentes e compilar o
adaptador com JDK 11 ou superior. O SDK v2026v13 fornece o JInterface 1.13.2.
O adaptador usa a API de entrega interna dessa versão.

Para ativar o transporte, inicie o epmd do Erlang em loopback, indique
`-name nome@127.0.0.1 -setcookie COOKIE` e defina o classpath somente no
processo da VM que vai participar da distribuição.

```sh
KYLIX_JINTERFACE="$PWD/build/jinterface:$PWD/test/projects/erlangms/sdk/java/ems_java/lib/OtpErlang-1.13.2.jar" \
  ./build/kylix_vm -name exemplo@127.0.0.1 -setcookie "$COOKIE" -pa ebin -main exemplo
```

O processo Java auxiliar registra o nó e executa o protocolo do JInterface.
A VM usa ETF para enviar mensagens a `{Nome, No}` e entregar respostas aos
PIDs locais indicados na mensagem. Há suporte a `net_adm:ping/1` e
`nodes/0`. O escopo é o tráfego local do SDK, com mensagens de até 32 MiB.
Links, monitores distribuídos, referências remotas e mudanças de cookie
durante a execução permanecem fora deste teste. Um ping aguarda a resposta
no escalonador da VM. Sem a variável, o adaptador fica desativado.

Com o laboratório local do unb-servicos em execução, `make test-jinterface`
usa o WAR implantado no contêiner kylix-k3s para conferir a resposta do SDK
a um método ausente e a um método de exemplo que devolve uma lista.
