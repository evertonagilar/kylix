# Executáveis Nativos Standalone no Kylix

> **Estado:** proposta, ainda não implementada.

Este documento descreve o projeto para gerar **executáveis nativos standalone** no Linux a partir de programas e serviços escritos em Erlang/Kylix. A estratégia adotada é a **Abordagem A (VM embutida com payload anexado no ELF)**: a Kylix VM continua existindo e interpretando bytecode BEAM, mas é embutida no próprio executável junto apenas aos módulos `.beam` e recursos necessários — sem exigir Erlang, OTP, `kylix_vm` ou `rustc` instalados na máquina de destino.

**Conteúdo**

1. [Motivação e objetivos](#1-motivação-e-objetivos)
2. [Princípios de design (Abordagem A)](#2-princípios-de-design-abordagem-a)
3. [Formato binário do executável (`KYLIXBIN`)](#3-formato-binário-do-executável-kylixbin)
4. [Dois modos de execução: CLI e Serviço completo](#4-dois-modos-de-execução-cli-e-serviço-completo)
5. [Alterações na Kylix VM](#5-alterações-na-kylix-vm)
6. [Redução de tamanho: VM, tree-shaking e strip de `.beam`](#6-redução-de-tamanho-vm-tree-shaking-e-strip-de-beam)
7. [Relação com a verificação de tipos](#7-relação-com-a-verificação-de-tipos)
8. [Interface de linha de comando (`kylix build`)](#8-interface-de-linha-de-comando-kylix-build)
9. [Plano de implementação em fases](#9-plano-de-implementação-em-fases)
10. [Estratégia de testes](#10-estratégia-de-testes)
11. [Limites conhecidos e portabilidade](#11-limites-conhecidos-e-portabilidade)

---

## 1. Motivação e objetivos

Hoje, executar uma aplicação compilada pelo Kylix exige levar junto a `kylix_vm` e a árvore do OTP em `build/otp` (~59 MB no disco), mesmo quando o programa usa apenas uma fração mínima das bibliotecas.

O objetivo deste projeto é permitir gerar um **único arquivo executável** capaz de atender dois perfis de uso:

1. **Binários estilo Go/Rust (CLIs e ferramentas):** utilitários de linha de comando pequenos (~2–3 MB), com partida rápida, recebendo argumentos diretamente em `main/1`, sem precisar instalar runtime nem pastas externas.
2. **Serviços completos (web, APIs, barramentos):** aplicações OTP completas — como um site em `kylix_flash` ou o `ems-bus` — distribuídas em um único binário autocontido, carregando apenas os módulos `.beam`, arquivos `.app`, configurações e ativos `priv/` de que realmente precisam.

### Por que embutir a VM em vez de compilar para código de máquina?

- **Tamanho menor:** bytecode BEAM comprimido com `zlib` é muito mais compacto que código de máquina nativo gerado para cada função (os 3 módulos do próprio compilador Kylix somam apenas ~257 KB brutos).
- **Semântica 100% preservada:** processos leves, escalonador preemptivo, ETS, `receive`, `try/catch`, contagem de referências, pools de memória com `KYLIX_TARGET` e carregamento dinâmico continuam idênticos.
- **Empacotamento instantâneo e *self-hosting*:** gerar um executável leva milissegundos e não depende de `rustc`, `clang` ou linker na hora do build.

---

## 2. Princípios de design (Abordagem A)

| Princípio | Decisão |
| :--- | :--- |
| **Zero `rustc` para empacotar** | O empacotador é escrito em Erlang (no próprio Kylix). Ele copia o executável stub da Kylix VM e anexa o payload compactado no final do ELF. |
| **Aproveitar o que a VM já faz** | `vm/kylix_vm.rs` já carrega módulos direto de `&[u8]` (`load_beam_bytes`) e `vm/kylix_bif.rs` já possui `zlib_nif::compress` / `zlib_nif::uncompress` em Rust puro, sem crates externos. |
| **Carga preguiçosa mantida** | O executável não descomprime nem decodifica todos os módulos na partida. Na inicialização, a VM lê apenas o índice do payload; cada `.beam` só é descomprimido e decodificado quando chamado pela primeira vez. |
| **OTP original preservado** | No modo serviço, um sistema de arquivos virtual somente leitura (VFS) integrado a `prim_file` permite que `init`, `erl_prim_loader`, `code` e `application` funcionem sem modificar os módulos originais do OTP. |
| **Isolamento do ambiente do host** | Um binário standalone não deve quebrar nem mudar de comportamento por causa de `ERL_FLAGS`, `ERL_AFLAGS` ou `ROOTDIR` de outra instalação de Erlang na máquina do usuário. |
| **Não quebrar o uso normal da VM** | Se o executável não possuir o rodapé `KYLIXBIN`, `kylix_vm` se comporta exatamente como hoje (`erl`, `erlc`, `escript`, `epmd`, `-main`). |

---

## 3. Formato binário do executável (`KYLIXBIN`)

No Linux, o carregador ELF mapeia apenas os segmentos declarados no *Program Header* (`PT_LOAD`). Bytes anexados após o fim do ELF são ignorados pelo kernel, mas permanecem acessíveis pela própria aplicação via `/proc/self/exe`.

```text
+-------------------------------------------------------------------+
|  1. Binário ELF da Kylix VM (stub otimizado e stripped)           |
+-------------------------------------------------------------------+  <- payload_offset
|  2. Bloco de dados dos arquivos embutidos                         |
|     - módulos .beam (cada um comprimido individualmente c/ zlib)  |
|     - ativos opcionais (.app, .boot, sys.config, priv/*)          |
+-------------------------------------------------------------------+  <- index_offset
|  3. Índice + Manifesto (comprimido c/ zlib, formato ETF ou bin)   |
|     - modo: cli | service                                         |
|     - entrypoint: {Mod, Fun, Arity} ou flags de boot              |
|     - flags padrão da VM (ex.: KYLIX_TARGET padrão)               |
|     - tabela de módulos: Name -> {Offset, CompLen, RawLen}        |
|     - tabela VFS (modo service): Path -> {Offset, CompLen, ...}   |
+-------------------------------------------------------------------+  <- EOF - 32
|  4. Rodapé fixo (32 bytes, little-endian)                         |
|     - payload_offset : u64  (8 bytes)                             |
|     - index_offset   : u64  (8 bytes)                             |
|     - index_len      : u32  (4 bytes)                             |
|     - checksum       : u32  (4 bytes, CRC32 do índice)            |
|     - magic          : [u8; 8] = b"KYLIXBN1"                      |
+-------------------------------------------------------------------+  <- EOF
```

### Por que comprimir cada arquivo individualmente?

- **Acesso aleatório O(1) e *lazy loading*:** para carregar um módulo `lists`, a VM lê apenas o trecho `[payload_offset + Offset .. + CompLen]` e chama `zlib_nif::uncompress`, sem precisar descomprimir o pacote inteiro na memória.
- **Menor pico de RAM:** respeita o objetivo do Kylix de rodar com pouca memória (`KYLIX_TARGET=8MB`).
- **Compatibilidade com `mmap` ou `pread`:** a VM pode manter o descritor de `/proc/self/exe` aberto (ou usar `pread`) para ler sob demanda sem copiar o payload inteiro para o heap.

### Observação sobre `strip` pós-build

Rodar `strip` do sistema **depois** de anexar o payload destruiria o trailer `KYLIXBN1`. Por isso, o stub da VM já é fornecido *stripped* antes do empacotamento.

---

## 4. Dois modos de execução: CLI e Serviço completo

### 4.1 Modo `cli` (binários estilo Go/Rust)

Voltado para utilitários de linha de comando, scripts compilados e ferramentas rápidas.

- **Entrada:** função `Mod:main(Args)` onde `Args` são os argumentos reais passados ao executável (`argv[1..]`), sem interferência de flags do `erl`.
- **Boot mínimo:** não exige `.boot`, `.app`, `code_server` completo nem `application_controller`, podendo iniciar direto em um boot enxuto (evolução de `kylix_boot.erl`) carregando apenas os módulos do `ERTS_MODULES` + os módulos embutidos sob demanda via `ensure_module`.
- **Módulos incluídos:** apenas o fecho transitivo de dependências da aplicação (tipicamente 10 a 40 módulos, ~80–250 KB comprimidos).
- **Tamanho alvo:** ~1,8–3,0 MB total no disco.
- **Tempo de partida alvo:** poucos dezenas de milissegundos.

### 4.2 Modo `service` (serviços OTP completos)

Voltado para servidores HTTP (`kylix_flash` + Cowboy), barramentos (`ems-bus`), daemons com supervisores, Mnesia, TLS/SSL e distribuição Erlang.

- **Raiz virtual (`ROOTDIR = "/@kylix"`):** em vez de procurar `otp/` no disco via `find_root()`, a VM configura `ROOTDIR="/@kylix"` e monta um **VFS somente leitura** em memória com a estrutura padrão de release do OTP:
  ```text
  /@kylix/
    releases/1/start.boot
    releases/1/sys.config
    lib/kernel-.../ebin/*.beam, kernel.app
    lib/stdlib-.../ebin/*.beam, stdlib.app
    lib/meu_servico-1.0/ebin/*.beam, meu_servico.app
    lib/meu_servico-1.0/priv/...
  ```
- **Compatibilidade total:** `code:priv_dir/1`, `application:ensure_all_started/1`, `file:read_file/1` sobre templates/estáticos em `priv/`, `ssl`, `inets`, `-detached` e `sys.config` funcionam sem alterar o código Erlang do serviço nem do OTP.
- **Escrita no disco real:** qualquer caminho fora de `/@kylix` (como bancos Mnesia, logs, arquivos temporários ou certificados externos em `/etc/...`) acessa o sistema de arquivos real normalmente.
- **Configuração externa opcional:** o serviço pode embutir uma configuração padrão em `/@kylix/.../sys.config` e ainda aceitar sobrescrita por variáveis de ambiente ou flags próprias do programa.

---

## 5. Alterações na Kylix VM

As mudanças necessárias na VM são concentradas e pequenas, mantendo a arquitetura de 2 arquivos Rust (`vm/kylix_vm.rs` e `vm/kylix_bif.rs`).

### 5.1 Detecção do trailer em `vm/kylix_vm.rs`

Logo no início de `start()` / `run_program()`:

1. Abrir `/proc/self/exe` e ler os últimos 32 bytes.
2. Verificar `magic == b"KYLIXBN1"`, validar limites e CRC32 do índice.
3. Se válido, carregar o `EmbeddedBundle` (manifesto + tabelas de offsets) e desviar para o fluxo standalone (`run_embedded`), **sem** passar pela heurística de `name` (`erlc`/`escript`/`kylix_vm`) nem por `find_root()`.
4. Caso contrário, seguir o fluxo atual sem alteração alguma.

> **Detalhe importante sobre `-detached`:** se um serviço standalone aceitar modo daemon, o `fork()` deve continuar ocorrendo antes de `memory::init()`, exatamente como hoje em `start()` ([kylix_vm.rs](../vm/kylix_vm.rs)).

### 5.2 Carregamento de módulos em memória (`ensure_module`)

Em `vm/kylix_vm.rs`, `ensure_module()` já faz fallback para `kylix_bif::ERTS_MODULES` ([kylix_vm.rs](../vm/kylix_vm.rs)). Com o bundle:

- Ordem de busca no modo `cli`:
  1. Módulo já carregado em `self.mod_by_name`.
  2. Tabela de módulos do `EmbeddedBundle` (lê trecho de `/proc/self/exe` + `zlib_nif::uncompress` + `load_module_bytes`).
  3. `kylix_bif::ERTS_MODULES`.
- No modo `service`, o `erl_prim_loader` / `code_server` também consegue carregar módulos normalmente lendo `/@kylix/lib/.../ebin/<mod>.beam` através do VFS em `prim_file` (e ainda pode usar o índice direto como atalho).

### 5.3 VFS somente leitura em `vm/kylix_bif.rs` (`prim_file`)

Na camada de NIFs de `prim_file` ([kylix_bif.rs](../vm/kylix_bif.rs)), interceptar caminhos cujo prefixo normalizado seja `/@kylix` (ou `/@kylix/...`):

| NIF | Comportamento para caminhos `/@kylix/...` |
| :--- | :--- |
| `read_file_nif` | Localiza entrada no índice VFS, lê bytes do executável e descomprime com `zlib_nif::uncompress`. |
| `read_info_nif` | Retorna `#file_info{}` sintético (`type = regular \| directory`, `size = RawLen`, modo somente leitura `0444`/`0555`). |
| `list_dir_nif` | Lista entradas filhas diretas do diretório virtual no índice. |
| `open_nif` / `read_nif` / `pread_nif` / `close_nif` | Abre um handle somente leitura em memória (ou cursor sobre o buffer descomprimido) para leituras por stream; operações de escrita retornam `{error, erofs}`. |

### 5.4 Isolamento de variáveis de ambiente

No modo standalone:
- **Ignorar por padrão** `ERL_FLAGS`, `ERL_AFLAGS`, `ERL_ZFLAGS`, `ERL_OTP29_FLAGS` e `ROOTDIR` do host (para que o binário seja determinístico e independente de qualquer Erlang instalado na máquina).
- **Honrar** `KYLIX_TARGET` e `KYLIX_POOLS` (permitindo ao operador ajustar o orçamento de memória do executável em produção, com um valor padrão embutido no manifesto se a variável não estiver definida).
- **Opcionalmente suportar** `KYLIX_RECORD_DEPS=<arquivo>` (ver seção 6.2) para registrar todos os módulos efetivamente carregados durante uma execução.

---

## 6. Redução de tamanho: VM, tree-shaking e strip de `.beam`

O tamanho final do executável é a soma de duas partes: **tamanho da VM base** + **tamanho do bytecode/ativos embutidos**.

### 6.1 Redução do binário base da VM

Hoje `build/kylix_vm` pesa **8,0 MB** porque o `Makefile` compila com `rustc --edition 2021 -O` (mantendo `debug_info` e símbolos), embora o código+dados reais sejam **3,5 MB**.

Medidas diretas para gerar o stub (`build/kylix_stub`):

1. **Flags de compilação de release/tamanho:**
   ```bash
   rustc --edition 2021 -C opt-level=s -C lto=thin -C codegen-units=1 -C strip=symbols -C panic=abort vm/kylix_vm.rs -o build/kylix_stub
   ```
   *(Obs.: hoje `run()` usa `std::panic::catch_unwind`; com `panic=abort` basta simplificar esse ponto ou manter `panic=unwind` se o custo em bytes for baixo — medir na prática.)*
2. **Perfis opcionais de stub (futuro):**
   - `stub-full` (padrão): todas as BIFs/drivers/NIFs (`crypto`, `re`, `ets`, `tcp`/`udp`, `zlib`, `asn1`, `epmd`).
   - `stub-minimal` (opcional, via `--cfg`): remove subsistemas pesados não usados em CLIs simples (como `crypto`, `asn1`, `epmd`, `tcp`/`udp`), reduzindo ainda mais a parcela de `kylix_bif.rs` (~760 KB de fonte Rust).
3. **Alvo estático (`x86_64-unknown-linux-musl`, opcional):** elimina dependência da versão da `glibc` da máquina de build, gerando binários portáveis entre qualquer distro Linux (Ubuntu antigo, Alpine, Debian, Fedora).

### 6.2 Tree-shaking de módulos (descoberta de dependências)

Em vez de embutir os 59 MB de `build/otp`, o empacotador inclui apenas os módulos necessários usando **3 mecanismos complementares**:

1. **Análise estática do grafo de chamadas (`ImpT`):**
   - A partir do(s) módulo(s) de entrada, o empacotador lê o chunk `ImpT` (tabela de importações) de cada `.beam` e percorre recursivamente todos os módulos chamados (`M:F/A`).
   - Também inspeciona atributos conhecidos que apontam para outros módulos (ex.: `-behaviour(...)`, `-parse_transform(...)` ignorado em runtime, `-helper(...)`).
2. **Heurística e análise auxiliada por tipos (`TIPOS.md`):**
   - No Erlang, chamadas dinâmicas (`apply(M, F, A)`, `gen_server:start_link(Mod, ...)`, `supervisor` child specs, `spawn(M, F, A)`) não aparecem em `ImpT`.
   - Com o analisador de tipos de `TIPOS.md` (ver Seção 7), átomos literais passados em posições de `module()` / `mfa()` podem ser resolvidos estaticamente e incluídos automaticamente no grafo!
3. **Gravação em runtime (`KYLIX_RECORD_DEPS`) + inclusões explícitas:**
   - Para serviços grandes ou com plugins/despacho dinâmico (ex.: rotas dinâmicas ou `ems-bus`), o desenvolvedor pode rodar sua suíte de testes ou smoke test com:
     ```bash
     KYLIX_RECORD_DEPS=deps.txt ./build/kylix_vm ...
     ```
     A VM grava cada módulo carregado em `deps.txt`, que pode ser passado ao empacotador (`--deps-file deps.txt`), somado à análise estática e a flags manuais (`--include mod1,mod2` / `--include-app ssl`).

### 6.3 Strip seguro de chunks `.beam`

Antes de comprimir cada `.beam` para o payload, o empacotador remove chunks desnecessários em runtime:

| Chunk | Ação | Motivo |
| :--- | :--- | :--- |
| `AtU8`, `Code`, `StrT`, `ImpT`, `ExpT`, `FunT`, `LitT`, `Type` | **Manter** | Essenciais para a execução na VM. |
| `Dbgi`, `Abst` | **Remover** | AST/debug info; inúteis em produção e muito grandes. |
| `CInf`, `LocT`, `Docs`, `Meta` | **Remover** | Metadados de compilação/documentação. |
| `KSpc` ([TIPOS.md](TIPOS.md)) | **Remover** | Usado apenas em tempo de compilação para checagem de tipos. |
| `Line` | **Opcional** (`--strip-lines`) | Mantido por padrão para stack traces com número de linha; pode ser removido para economia extra. |
| `Attr` | **Cuidado! Manter por padrão (ou filtrar)** | Bibliotecas como `kylix_flash` (`-route`, `-errorhandler`) e `kylix_helper` (`-helper`, `-replace`) leem `Mod:module_info(attributes)` em runtime! Só pode ser removido se o usuário pedir explicitamente ou se filtrar apenas atributos não usados. |

### 6.4 E tree-shaking por função dentro de cada módulo?

Remover funções não chamadas **dentro** de um `.beam` já compilado exige reescrever labels, `ExpT`, `FunT`, literais e gera risco em chamadas locais indiretas (`fun f/1`, `apply(?MODULE, F, A)`). Como o bytecode BEAM já é muito compacto e ainda passa por compressão `zlib`, o ganho típico seria de poucas dezenas de KB frente aos ~2 MB da VM.

Portanto, **não entra nas fases iniciais**: o foco de melhor custo-benefício é **(1) stub da VM enxuto**, **(2) tree-shaking por módulo**, **(3) strip de chunks** e **(4) compressão `zlib` por entrada**. Caso um dia faça sentido podar funções, o ponto ideal será no `kylix_mid.erl` (sobre o Core IR) e não reescrevendo `.beam` pronto.

---

## 7. Relação com a verificação de tipos

A verificação descrita em [TIPOS.md](TIPOS.md) já está pronta. O que ela oferece a este projeto:

- **Tipos em um bloco próprio.** As `-spec` ficam no bloco `KSpc` do `.beam`, separadas de `Attr`. O empacotador pode removê-lo sem tocar nos atributos lidos em execução, como `-route` e `-helper`.
- **Erros antes de empacotar.** `kylix build` compila com `type_errors`, então um erro de tipo ou uma função inexistente do OTP impede a criação do executável.
- **Dependências dinâmicas (a fazer).** O verificador conhece os átomos que chegam a `apply/3`, `spawn/3` e a parâmetros `module()`, como em `gen_server:start_link/3`. Pode devolvê-los ao empacotador, que não os vê em `ImpT`.

---

## 8. Interface de linha de comando (`kylix build`)

Exemplos de como a ferramenta de empacotamento pode ser exposta:

### Exemplo 1 — CLI simples (estilo Go/Rust)
```bash
# Compila, checa tipos, resolve dependências e gera o binário ./meu_cli
kylix build meu_cli.erl -o meu_cli

# Executa direto no SO, sem Erlang nem Kylix instalados
./meu_cli --ajuda arquivo.txt
```

### Exemplo 2 — Aplicação web com `kylix_flash`
```bash
# Compila templates para .beam (dispensando arquivos de template e compilador)
# e embute os arquivos estáticos em priv/static
kylix build --mode service \
  -pa ebin -pa deps/*/ebin \
  --app meu_site \
  --asset static:priv/static \
  --target 16MB \
  -o meu_site

./meu_site
```

### Exemplo 3 — Serviço OTP completo com gravação de dependências
```bash
# 1. Opcional: gravar módulos carregados dinamicamente durante os testes
KYLIX_RECORD_DEPS=build/deps.txt make test-servico

# 2. Empacotar release standalone
kylix build --mode service \
  -pa ebin -pa deps/*/ebin \
  --boot releases/start.boot \
  --config sys.config \
  --deps-file build/deps.txt \
  --include-app ssl,crypto,mnesia \
  -o meu_servico
```

---

## 9. Plano de implementação em fases

| Fase | Escopo | Arquivos principais | Critério de conclusão |
| :--- | :--- | :--- | :--- |
| **Fase 1 — Stub enxuto** | Adicionar alvo `make stub` com flags de otimização/strip no `rustc` e medir tamanho real (`debug` vs `stripped` vs `opt-level=s/z`). | `Makefile` | `build/kylix_stub` funcional passando em `make test-vm`, com redução drástica em relação aos 8 MB atuais. |
| **Fase 2 — Trailer `KYLIXBN1` e modo `cli`** | Leitura do rodapé em `/proc/self/exe`, `EmbeddedBundle` com descompressão `zlib` sob demanda, integração em `ensure_module` e boot direto `cli`. | `vm/kylix_vm.rs`, `src/kylix_boot.erl` | Um "Hello World" e um CLI usando `lists`/`maps`/`file` rodando como binário único fora da pasta do Kylix (sem `build/otp`). |
| **Fase 3 — Empacotador (`kylix_pack` / `kylix build`)** | Módulo Erlang que faz tree-shaking via `ImpT`, strip seguro de chunks `.beam`, compressão `zlib` e montagem do executável ELF. | `lib/kylix_pack.erl` (ou `src/`) | Gerar executável standalone do próprio compilador Kylix ou de CLIs com 1 comando, sem `rustc`. |
| **Fase 4 — Modo `service` e VFS em `prim_file`** | VFS somente leitura sob `/@kylix` nos NIFs de `prim_file`, suporte a `.app`, `.boot`, `sys.config`, `priv/` e flag `KYLIX_RECORD_DEPS`. | `vm/kylix_bif.rs`, `vm/kylix_vm.rs`, empacotador | Empacotar e subir uma app `kylix_flash` + Cowboy e o `ems-bus` em executável único dentro de um container limpo. |
| **Fase 5 — Polimento e sinergia** | Integração com `TIPOS.md` (resolução de `module()`/`mfa()` + strip do chunk `KSpc`), suporte opcional a build estático com `musl` e perfis `minimal`/`full`. | `src/kylix_mid.erl`, `Makefile`, empacotador | Binários portáveis entre distros Linux, com checagem de tipos + tree-shaking aprimorado no `kylix build`. |

---

## 10. Estratégia de testes

1. **Teste em container limpo (prova de independência real):**
   - Copiar **apenas** o executável gerado para uma imagem mínima (ex.: `debian:bookworm-slim` ou `ubuntu` sem Erlang, sem Rust e sem `/opt/kylix`) e validar a execução.
2. **Suíte funcional dos dois modos:**
   - **CLI:** argumentos (`argv`), códigos de saída (`halt(N)`), `stdin`/`stdout`/`stderr`, stack trace com número de linha, uso de `re`, `ets`, `crypto`, `zlib`.
   - **Serviço:** app `kylix_flash` servindo rotas + templates + arquivos `priv/static` do VFS; serviço OTP com `supervisor`, `gen_server`, `application:get_env/2`, `code:priv_dir/1` e escrita de estado fora de `/@kylix`.
3. **Teste de isolamento:**
   - Executar o binário com `ERL_FLAGS="-invalid"`, `ROOTDIR=/nao_existe` e `PATH=""` definidos no ambiente e confirmar que o executável continua funcionando normalmente.
4. **Métricas de regressão:**
   - Registrar tamanho do binário (CLI mínimo, CLI médio, serviço web) e tempo de startup frio a cada fase.

---

## 11. Limites conhecidos e portabilidade

- **Dependência de `glibc` (no build padrão):** um binário compilado com a `glibc` do host exige uma `glibc` igual ou mais nova no Linux de destino. Compilar o stub com alvo `x86_64-unknown-linux-musl` elimina essa restrição (exceto quando `crypto`/`ssl` carrega `libcrypto.so.3` via `dlopen`, que requer linkagem dinâmica).
- **OpenSSL (`libcrypto.so.3`):** assim como na Kylix VM normal, programas que usam `crypto` ou `ssl`/`https` dependem de `libcrypto.so.3` presente no sistema operacional. Programas que não chamam `crypto` não dependem dela.
- **Somente Linux (por enquanto):** o carregamento via `/proc/self/exe` e a própria Kylix VM são específicos de Linux.
- **Módulos carregados dinamicamente:** código que monta nomes de módulos em runtime (ex.: `list_to_atom("mod_" ++ X)`) não pode ser descoberto apenas por análise estática; nesses casos deve-se usar `--include` ou `KYLIX_RECORD_DEPS`.
- **VFS somente leitura:** arquivos dentro de `/@kylix` não podem ser modificados em runtime; bancos de dados (Mnesia), uploads e logs devem apontar para caminhos normais do sistema de arquivos.
- **Integridade com ferramentas ELF:** ferramentas que reescrevem o arquivo ELF após o empacotamento (`strip`, `patchelf`, UPX sem cuidado) podem remover ou corromper o trailer `KYLIXBN1`.
