# Dependências no módulo

Um módulo Erlang pode declarar do que depende com o atributo `-depends`. Quem escreve uma biblioteca sabe de quais bibliotecas externas ela precisa; quem a usa não precisa baixar, compilar nem passar `-pa` na mão.

No caso do [`kylix_flash`](FLASH.md), o próprio módulo declara o Cowboy:

```erlang
-module(kylix_flash).
-depends([
    {ranch,  "https://github.com/ninenines/ranch",  "2.5.0"},
    {cowlib, "https://github.com/ninenines/cowlib", "2.23.0"},
    {cowboy, "https://github.com/ninenines/cowboy", "2.22.0"}
]).
```

Para quem cria um site com ele, o build é um só comando:

```bash
kylix build site.ks
./site
```

O Kylix não pretende ser um gerenciador de pacotes completo. Ele resolve o caso comum com o que já existe na linguagem e no Git.

## O atributo

`-depends` é um atributo comum do Erlang: não muda a sintaxe, e o compilador oficial o aceita. Fica gravado no bloco `Attr` do `.beam`.

| Campo | Significado | Exemplo |
| :--- | :--- | :--- |
| Nome | Átomo com o nome da aplicação OTP. Nem sempre é o do repositório | `cowboy` |
| Endereço | Repositório Git: `https://`, `ssh://`, `git@`, `file://` ou um caminho que começa com `/` | `"https://github.com/ninenines/cowboy"` |
| Versão | Tag, branch ou commit completo (40 letras) | `"2.22.0"` |

Ele é opcional e pode ficar na biblioteca, no módulo principal ou em cada módulo que usa a dependência. Projetos com `rebar.config`, `Makefile` ou `Dockerfile` próprios continuam como estão.

Só o `kylix build` lê o atributo. O `erlc` nunca acessa a rede, como o oficial.

## Qual versão é usada

**Sempre a que foi declarada, nunca "a mais nova".** O mesmo programa precisa dar o mesmo resultado amanhã, e atualizar é uma decisão de quem o mantém.

Entra **uma versão de cada aplicação** no programa, porque no Erlang o nome de um módulo vale para a VM inteira. Quando há mais de uma declarada, vale a primeira desta lista:

1. A que já está no caminho de busca (`-pa` ou `ERL_LIBS`). Nada é baixado.
2. A do módulo principal, o primeiro da linha de comando. Com `--start`, a dos módulos da aplicação iniciada.
3. A dos outros módulos do programa.
4. A das bibliotecas.

Se um nível mais baixo pede outra versão, sai um aviso. Se dois módulos do mesmo nível discordam, o build para e mostra a linha que resolve:

```text
two versions of base: 1.0 in shape.erl, and 2.0 in other.erl
Choose one in the program: -depends([{base, "https://...", "1.0"}]).
```

## `kylix.lock`

Uma tag do Git pode passar a apontar para outro conteúdo. Por isso o build cria, ao lado do programa principal, um arquivo com o commit exato de cada dependência:

```erlang
{cowboy,"https://github.com/ninenines/cowboy","2.22.0",
        "bfcf7aa1c12c0b1d0dc3ed1d3bfde73124fcee97"}.
```

**Grave-o no Git junto com o programa.** Em outro computador, o build baixa esse commit, mesmo que a tag tenha mudado. `kylix build --update` ignora o arquivo e procura as versões de novo, o que serve também para uma branch. Trocar a versão no `-depends` não precisa de `--update`.

## Como funciona

1. **Declarações do programa.** Os fontes, com os `.ks` já traduzidos, são lidos com o `epp`, antes de compilar, para que um `-include_lib("cowboy/...")` já encontre os arquivos.
2. **Download.** O `git fetch --depth 1` traz só um commit. O que cada dependência declara com `-depends` nos seus fontes entra na mesma busca.
3. **Compilação.** Primeiro os `.hrl` de todas vão para o lugar. Depois cada uma é compilada, na ordem do campo `applications`.
4. **Bibliotecas chamadas.** Com o programa compilado, o build segue os módulos que ele chama, como o `kylix_flash`, e lê o `Attr` de cada um. Os passos 2 e 3 se repetem para o que for novo.
5. **Executável.** Todas as aplicações declaradas entram nele, com `priv/`.

A compilação não usa `rebar3` nem `make`. Ela entende:

- `src/**/*.erl`, com os comportamentos e as `parse_transform` antes de quem os usa;
- gramáticas `.yrl` e `.xrl`, e [fontes `.ks`](ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang);
- do `rebar.config`, as opções `d`, `platform_define`, `i`, `parse_transform` e `export_all`; do `Makefile`, as macros de `ERLC_OPTS`;
- o `.app` de `ebin/`, de `src/*.app.src` ou das variáveis `PROJECT_*` do `erlang.mk`.

O código está em [`lib/kylix_build.erl`](../lib/kylix_build.erl).

### Cache

```text
~/.cache/kylix/deps/<nome>-<commit>/source           o que foi baixado
~/.cache/kylix/deps/<nome>-<commit>/otp29/<nome>     o que foi compilado
~/.cache/kylix/deps/names/                           o commit de cada endereço e versão
```

`KYLIX_DEPS` indica outra pasta. O commit no nome permite guardar várias versões, e o build aponta só as escolhidas. Com uma única pasta em `ERL_LIBS`, o Erlang escolheria uma por conta própria. Depois do primeiro build, a rede não é mais usada. A pasta pode ser apagada.

### Tempo

Medido em 25/12/2026, com um site em `kylix_flash`:

| Build | Tempo |
| :--- | ---: |
| Primeiro, com download e 70 módulos compilados | 6,5 a 8 s |
| Seguintes | 2 s |

## Segurança

- **É código de terceiros.** O build não executa scripts das dependências, mas uma `parse_transform` roda durante a compilação. Declare só o que você confia.
- **Endereços sem proteção** (`http://`, `git://`) são recusados.
- **O conteúdo é conferido pelo Git** com o commit do `kylix.lock`.

## Limites

- **Código em C.** Uma aplicação com a pasta `c_src` é recusada, com uma mensagem. Construa-a com as ferramentas dela e passe a pasta com `-pa`. O mesmo vale para o que a compilação direta não entende, como ASN.1 e `.app.src.script`.
- **Dependências das dependências.** O que está no `rebar.config` ou no `Makefile` de uma biblioteca não é seguido. Se faltar uma aplicação, o build diz qual, e ela pode ser acrescentada ao `-depends` do programa.
- **Git.** É necessário no primeiro download. A imagem Docker do Kylix não o traz.
- **Duas versões no mesmo programa.** Seria possível renomeando os módulos de uma delas no build, como o *shading* do Java. Só serve para bibliotecas sem processos nem tabelas de nome fixo, então fica para quando houver um caso real.

## Testes

`make test-build` cria repositórios Git no próprio computador, sem usar a rede. Confere o build com `rebar.config` e com `Makefile`, o uso sem os repositórios, a tag que muda de lugar, `--update`, os conflitos, `-pa` e as mensagens de cada erro.
