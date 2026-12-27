# Comparativo com outras soluções

Os números do Kylix foram medidos e estão nos documentos citados. Os das outras soluções são ordens de grandeza para programas pequenos, não medidas feitas aqui.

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

## Onde o Kylix se destaca

- **Deploy e pegada de memória.** `kylix build` gera um executável único de ~6 MB que sobe em ~0,1 s sem runtime instalado ([EXECUTAVEL.md](EXECUTAVEL.md)). O limite `KYLIX_TARGET` com compactação de ETS, listas por tabela ([LISTAS.md](LISTAS.md)) e swap automático permite rodar serviços reais em 8–18 MB de RAM, sem pausas de coleta de lixo.
- **Concorrência e resiliência.** Herda o modelo OTP completo (processos leves isolados, supervisores e mensagens imutáveis) sem memória compartilhada mutável nem GIL.
- **Verificação de tipos integrada.** Aponta erros de tipo, padrões impossíveis e funções inexistentes do OTP direto na compilação, sem ferramenta externa nem PLT do Dialyzer ([TIPOS.md](TIPOS.md)).
- **Base pequena e auditável.** 3 arquivos de compilador + 2 de VM em Rust sem crates externos, fácil de ler, manter e estender.

## Onde o Kylix fica atrás

- **Um único núcleo e só Linux x86-64.** A VM não escala em múltiplos núcleos (para usar vários núcleos, é preciso subir vários processos do SO) e não roda em macOS, Windows, ARM64 nem Alpine (`musl`).
- **Velocidade de CPU pura.** O JIT do Kylix trata só os casos comuns, e laços intensivos em CPU ficam atrás da BEAM oficial e da JVM HotSpot (em [LISTAS.md](LISTAS.md), percorrer 1.000 itens leva 2,0 µs no Kylix contra 0,8 µs no Erlang 29).
- **Ecossistema e NIFs nativos.** Ecossistema menor que Python, Java, Ruby e Elixir; não carrega NIFs em C arbitrários de terceiros e ainda faltam `net` e parte do `socket`.
- **Ergonomia e observabilidade.** Herda as peculiaridades sintáticas do Erlang (`"..."` como lista, variáveis maiúsculas, separadores `;`/`,`/`.` e ferramentas de IDE menos maduras) e ainda não suporta `trace`, `seq_trace` nem `system_monitor`.
