# Kylix v1.0.0

Um compilador minimalista, *self-hosting*, escrito em Erlang em **apenas 3 arquivos**, sem módulos próprios de runtime/stdlib e compatível com o ecossistema **Erlang/OTP 29**.

## Arquitetura (3 arquivos)

| Arquivo | Responsabilidade |
| :--- | :--- |
| `src/kylix_front.erl` | Lexer (OTP 29, EEP-64 triple-quoted strings, EEP-66 sigils, EEP-75 based floats), Pré-processador (`-define`, `-ifdef`/`-if`, `-include`, `-include_lib`), Parser Recursive Descent + Pratt (EEP-78, EEP-79, `maybe`, `f(X)(Y)`) e ponte de `parse_transform` (`AST ↔ Abstract Format`). |
| `src/kylix_mid.erl` | Middle-end / Core IR: renomeação única de variáveis, exportação de variáveis em branches, *lowering* de records tradicionais e Native Records (EEP-79), `maybe`, closures (anônimas e nomeadas), comprehensions (listas, mapas, binários, multi-valued, strict, zip, `compr_assign`) e `module_info/0,1`. |
| `src/kylix_beam.erl` | Back-end BEAM (TCO, frame em 3 zonas com reuso de temporários, `try/catch/after`, `receive`, mapas, bitstrings, guards, Native Records), assembler IFF `.beam` determinístico e driver CLI. |

## Requisitos

- Erlang/OTP 29+ (`erl`, `erlc`)
- `git` e `make`

## Como usar

```bash
# Bootstrap completo em 3 estágios (erlc -> stage0 -> stage1 -> stage2)
# e verificação de fixpoint byte a byte (stage1 == stage2)
make bootstrap

# Suíte diferencial kylix vs erlc + compilação/validação de toda a stdlib OTP 29
make test-compat

# Build e execução real do erlangMS/ems-bus (+ 9 dependências) compilado pelo Kylix Stage 2
make test-emsbus

# Executar tudo (bootstrap + shim + compatibilidade + ems-bus via rebar3)
make test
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

`bin/kylix-run` coloca o shim `compile.beam` (compilado pelo próprio Kylix Stage 2) e `bin/erlc` à frente do compilador oficial do OTP via `ERL_AFLAGS` e `PATH`, garantindo que 100% dos `.beam` gerados pelo `rebar3` sejam compilados pelo Kylix (`compile_info` com `{version, "kylix-1.0.0"}`).

### Compilar arquivos diretamente com o Kylix Stage 2

```bash
erl -pa build/stage2 -noshell \
  -eval 'kylix_beam:main(["-o", "ebin", "meu_modulo.erl"]), halt(0).'
```
