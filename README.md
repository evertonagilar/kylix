# Kylix v1.0.0

Um compilador **Erlang/OTP 29** minimalista e *self-hosting* em **apenas 3 arquivos** (`src/`), acompanhado de uma máquina virtual BEAM própria (**Kylix VM**) em **apenas 2 arquivos Rust** (`vm/`, sem crates externos) — **5 arquivos no total** capazes de compilar o próprio compilador sem depender de `erl`/`beam.smp`.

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
| `vm/kylix_vm.rs` | `BigInt`, tabela de átomos, termos Erlang com ordenação canônica, loader IFF `.beam` OTP 29 (`AtU8`, `ImpT`, `ExpT`, `LocT`, `FunT`, `StrT`, `LitT`, `Attr`, `CInf`, `Recs`, `Code`), processos leves + scheduler round-robin, interpretador BEAM completo (incluindo opcodes de Native Records 186–191 e `bs_create_bin`/`bs_match`) e CLI (`-pa`, `-main`, `-run`, `-print`, `--version`). |
| `vm/kylix_bif.rs` | BIFs e módulos de runtime (`erlang`, `lists`, `maps`, `sets`, `binary`, `unicode`, `string`, `proplists`, `filename`, `file`, `filelib`, `io`, `io_lib`, `math`, `code`, `ets`, `os`, `timer`), codec ETF determinístico OTP 29 (`term_to_binary`/`binary_to_term`), MD5 puro (RFC 1321) e formatador de termos. |

## Requisitos

- **Erlang/OTP 29+** (`erl`, `erlc`) — para o bootstrap inicial (Stage 0) e testes diferenciais
- **Rust** (`rustc`, edition 2021) — para compilar a `kylix_vm` (zero crates externos)
- `git` e `make`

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

# Suíte diferencial rigorosa de BIFs (282 verificações exatas =:= kylix_vm vs erl)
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
cd test/projects/ems-bus
./build.sh
./start.sh

# Para desativar e voltar ao compilador oficial do OTP:
eval "$(make -C /home/evertonagilar/devops/IA/kylix unenv)"
```

**Opção B — Por comando:**
```bash
cd test/projects/ems-bus
../../../bin/kylix-run ./build.sh
./start.sh
```

`bin/kylix-run` coloca o shim `compile.beam` (compilado pelo próprio Kylix) e `bin/erlc` à frente do compilador oficial do OTP via `ERL_AFLAGS` e `PATH`, garantindo que 100% dos `.beam` gerados pelo `rebar3` sejam compilados pelo Kylix (`compile_info` com `{version, "kylix-1.0.0"}`).

## Histórico da Sessão

Veja [`docs/SESSION_HISTORY.md`](docs/SESSION_HISTORY.md) para o registro completo da conversa, decisões arquiteturais e contexto de continuidade do projeto.
