# Virtual Filesystem (`kylix_vfs` / `.kvfs`)

O módulo **`kylix_vfs`** permite que qualquer programa Kylix crie, inspecione, leia sob demanda, monte no Linux (via FUSE) e embuta imagens de filesystem virtual no formato **`KYLIXFS1`** (extensão `.kvfs`).

É o mesmo formato usado pelo `kylix build .` para empacotar aplicações inteiras (`bin`, `lib`, `static`, `templates`, `args`, `sys.config`) dentro de um único executável standalone — deixando de fora pastas auxiliares do projeto como `docs/`, `test/` ou `.git/`.

## Por que `KYLIXFS1`?

- **Carregamento sob demanda via `mmap`:** tanto na VM quanto ao montar via FUSE no Linux, a imagem é mapeada com `mmap(PROT_READ, MAP_PRIVATE)`. O kernel pagina apenas as páginas de 4 KiB realmente acessadas e pode descartá-las sem tocar em swap.
- **Busca indexada:** tabela de inodes fixa (32 bytes/inode) e entradas de diretório ordenadas em UTF-8 para busca binária $O(\log K)$ por componente e `list_dir` direto.
- **Armazenamento inteligente por arquivo:**
  - **`RAW` (zero-copy):** arquivos já comprimidos (`.gz`, `.png`, `.jpg`, `.webp`, `.woff2`, `.mp4`, `.zip`, `.pdf`, etc.) ou menores que 64 bytes são gravados sem compressão — leitura direta do `mmap` com zero CPU de descompressão.
  - **`ZLIB`:** arquivos comprimíveis até 64 KiB (`.beam`, `.app`, `.css`, `.html`, `.js`).
  - **`ZLIB_BLOCKS`:** arquivos comprimíveis acima de 64 KiB são divididos em blocos independentes de 64 KiB; leituras com offset (`file:pread/3`, `lseek` no Linux) descomprimem apenas o(s) bloco(s) tocados.
- **Handle nativo na VM:** `file:open("/@kylix/...", [read, raw, binary])` abre um handle virtual leve sem criar `memfd_create` e sem descomprimir o arquivo inteiro no `open`.

---

## 1. Criando um filesystem `.kvfs` com um script Kylix

Crie uma estrutura de exemplo:

```bash
mkdir -p meu_projeto/static meu_projeto/templates meu_projeto/docs
echo 'body { font-family: sans-serif; }' > meu_projeto/static/app.css
echo '<h1>Olá Kylix VFS</h1>' > meu_projeto/templates/index.html
echo 'rascunho interno' > meu_projeto/docs/notas.md
```

Escreva um script Kylix `criar_fs.ks` escolhendo exatamente quais pastas, arquivos e conteúdos em memória entram na imagem (note que `docs/` fica de fora):

```erlang
-module(criar_fs).
-export([main/1]).

-spec main([string()]) -> ok.
main(_) ->
    Fontes = [
        {"static", "meu_projeto/static"},
        {"templates", "meu_projeto/templates"},
        {"config/versao.txt", {data, "1.0.7\n"}}
    ],
    {ok, Tamanho} = kylix_vfs:create("build.kvfs", Fontes),
    {ok, Info} = kylix_vfs:info("build.kvfs"),
    io:format("build.kvfs criado: ~B bytes (~p arquivos, ~p diretórios)~n",
        [Tamanho, Info.files, Info.dirs]),
    ok.
```

Compile e execute:

```bash
kylix build criar_fs.ks
./criar_fs
```

Também é possível criar direto pela linha de comando sem escrever script:

```bash
kylix vfs create build.kvfs meu_projeto/static meu_projeto/templates
```

---

## 2. Montando o `.kvfs` no Linux e navegando pelos arquivos

Com o suporte nativo a **FUSE** (`/dev/fuse` + `fusermount3`, sem precisar de `root`), você pode montar qualquer imagem `.kvfs` — ou até mesmo um executável gerado pelo `kylix build` — em uma pasta do Linux e navegar normalmente com `cd`, `ls`, `find`, `cat`, `grep`, etc.:

```bash
# 1. Crie o ponto de montagem
mkdir -p /tmp/mnt_app

# 2. Monte a imagem .kvfs em modo somente leitura (em segundo plano)
kylix vfs mount build.kvfs /tmp/mnt_app &

# 3. Navegue pelos arquivos normalmente no Linux
cd /tmp/mnt_app
ls -la
find .
cat templates/index.html
cat config/versao.txt

# 4. Saia da pasta e desmonte quando terminar
cd -
fusermount3 -u /tmp/mnt_app
```

> **Dica:** o mesmo comando funciona em qualquer binário compilado pelo `kylix build`, permitindo inspecionar o filesystem interno da aplicação diretamente no Linux:
> ```bash
> mkdir -p /tmp/mnt_voting
> kylix vfs mount ./voting /tmp/mnt_voting &
> ls -la /tmp/mnt_voting        # args  bin  lib  static  templates
> fusermount3 -u /tmp/mnt_voting
> ```

O processo de montagem roda direto na VM do Kylix sem iniciar o runtime Erlang (~5 MB RSS), carregando cada arquivo e bloco de 64 KiB sob demanda via `mmap`. Tentativas de escrita retornam `Read-only file system` (`EROFS`).

---

## 3. Inspeção rápida pela CLI (`kylix vfs`)

Sem precisar montar nada, você pode inspecionar ou extrair arquivos individuais:

```bash
kylix vfs info build.kvfs                   # resumo (tamanho, arquivos, diretórios, block_size)
kylix vfs list build.kvfs                   # lista a raiz
kylix vfs list build.kvfs static            # lista uma subpasta
kylix vfs read build.kvfs static/app.css    # imprime o arquivo na saída padrão
```

---

## 4. Navegando dentro de um executável standalone (`/@kylix`)

Quando a imagem `.kvfs` é embutida em um binário (automaticamente pelo `kylix build .` ou manualmente via `kylix_vfs:embed/4`), a VM monta o filesystem em **`/@kylix`** (`code:root_dir()`). Todas as funções padrão de `file` e `filelib` funcionam normalmente:

```erlang
{ok, Raiz} = file:list_dir("/@kylix"),
{ok, Css} = file:read_file("/@kylix/static/app.css"),

%% Leitura sob demanda (em arquivos > 64 KiB descomprime só o bloco tocado)
{ok, Fd} = file:open("/@kylix/static/grande.txt", [read, raw, binary]),
{ok, Trecho} = file:pread(Fd, 70000, 128),
ok = file:close(Fd).
```

---

## 5. Referência da API (`kylix_vfs`)

| Função | Descrição |
| :--- | :--- |
| `kylix_vfs:create(OutFile, Sources)` | Cria um arquivo `.kvfs` a partir de `Sources`. |
| `kylix_vfs:create(OutFile, Sources, Opts)` | Idem, aceitando `#{target => Bytes, block_size => 65536, compress => true}`. |
| `kylix_vfs:pack(Entries)` / `pack(Entries, Opts)` | Empacota `[{VfsPath, iodata()}]` em memória e retorna o binário `KYLIXFS1`. |
| `kylix_vfs:embed(OutExe, ElfBin, Kvfs, Target)` | Embute um `.kvfs` (arquivo ou binário) em um ELF stripado com alinhamento de 4 KiB e permissão `0755`. |
| `kylix_vfs:mount(KvfsFile, MountPoint)` | Monta a imagem `.kvfs` (ou executável embutido) em `MountPoint` via Linux FUSE (bloqueia até `fusermount3 -u`). |
| `kylix_vfs:info(File)` | Retorna `{ok, #{files, dirs, size, block_size, target}}`. |
| `kylix_vfs:list(File)` / `list(File, Dir)` | Lista os nomes na raiz ou em `Dir` usando a tabela indexada de diretórios. |
| `kylix_vfs:read(File, Path)` | Lê o conteúdo completo de `Path` sob demanda (`RAW`, `ZLIB` ou `ZLIB_BLOCKS`). |
| `kylix_vfs:collect(Sources)` | Coleta e normaliza fontes de disco/memória em `[{VfsPath, Binary}]`. |

### Formatos aceitos em `Sources`

- `"pasta"` ou `"arquivo.txt"`: adiciona o arquivo ou pasta recursivamente usando seu nome base como raiz no VFS.
- `{"static", "/caminho/no/disco/static"}`: monta o arquivo ou pasta de disco no caminho virtual `"static"`.
- `{"config/app.json", {data, <<"{\"ok\":true}">>}}`: grava bytes diretamente em memória no caminho virtual indicado.

---

## 6. Layout binário (`KYLIXFS1`)

Todos os inteiros são *little-endian* e todos os offsets são relativos ao byte `0` da imagem `.kvfs`:

```text
[ Header (16 bytes) ]        "KYLIXFS1" | version:u32(1) | block_size:u32(65536)
[ Data Section ]             payloads dos arquivos (RAW, ZLIB ou ZLIB_BLOCKS)
[ String Table ]             nomes UTF-8 dos componentes de caminho
[ Dir Entries Table ]        12 bytes/entrada, ordenadas por nome em cada diretório
[ Inode Table ]              32 bytes/inode (inode 0 = diretório raiz "/")
[ Footer (64 bytes) ]        image_size, inode_off, inode_count, dir_count,
                             dir_off, str_off, str_size, target, "KYLIXFS1"
```

Como todos os offsets são relativos e o footer carrega `image_size`, a mesma imagem `.kvfs` funciona tanto como arquivo avulso (`build.kvfs`) quanto concatenada ao final de um executável ELF sem reescrever nenhum offset.
