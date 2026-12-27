# Kylix para VS Code e Antigravity IDE

Em Extensões, abra o menu (…) e escolha **Install from VSIX…**. Selecione
`kylix-0.1.0.vsix`. Repita no outro editor. Abra um arquivo `.ks` e confira
o modo **Kylix** na barra de status. Arquivos Erlang continuam com seu modo habitual.

A extensão oferece cores, comentários com %, indentação e fechamento de pares.
Digite `kmod`, `krota`, `kfmt`, `kfrom`, `kopt` ou `ksafe`, abra as sugestões
com Ctrl+Espaço e use Tab para percorrer os campos. Por exemplo, `kopt`
insere `Config?.porta ?? 8080`.

O destaque usa padrões de texto. Átomos com nomes de palavras-chave podem
receber a mesma cor. A extensão não compila nem fornece diagnósticos ou navegação semântica.

## Origem

Sob Apache 2.0, conforme LICENSE. A configuração de edição veio de
[erlang-ls/vscode](https://github.com/erlang-ls/vscode/tree/1e5bc08853523c6dcd563fa7de8af597710eaa8f)
com ajuste de indentação para pontos internos. A gramática veio de
[erlang-ls/grammar](https://github.com/erlang-ls/grammar/tree/49f7a9ab6a69a11e097482a1e885e2321cbb1dd7)
com identificação, extensão e regras específicas do Kylix.

Licença original de [textmate/erlang.tmbundle](https://github.com/textmate/erlang.tmbundle),
preservada pelo Erlang LS.

> Permission to copy, use, modify, sell and distribute this
> software is granted. This software is provided "as is" without
> express or implied warranty, and with no claim as to its
> suitability for any purpose.
