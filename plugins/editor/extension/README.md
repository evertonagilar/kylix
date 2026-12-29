# Kylix para VS Code e Antigravity IDE

Edite arquivos `.ks` com destaque de sintaxe, indentação, fechamento de pares e sugestões de código. Os arquivos `.erl` mantêm o modo Erlang.

## Início rápido

1. Abra **Extensões** e escolha **Install from VSIX…** no menu de opções.
2. Selecione o arquivo [kylix-0.1.0.vsix](https://github.com/evertonagilar/kylix/blob/v1.0.6/plugins/editor/kylix-0.1.0.vsix).
3. Abra um arquivo `.ks` e confira se a barra de status mostra **Kylix**.

Digite `kopt`, pressione Ctrl+Espaço e aceite a sugestão. Use Tab para percorrer os campos de `Config?.porta ?? 8080`. A expressão usa a porta configurada ou o valor padrão se ela estiver ausente.

## Atalhos

| Digite | Para inserir |
|---|---|
| `kmod` | Um módulo com uma função exportada |
| `krota` | Uma rota HTTP |
| `kfmt` | Um texto interpolado como `~f"Olá, {{Nome}}"` |
| `kfrom` | Uma consulta com `from`, `where` e `select` |
| `ksafe` | Uma função com `safecall` |

O destaque usa padrões de texto. A extensão não compila o programa nem oferece diagnósticos semânticos. Consulte o [guia da linguagem](https://github.com/evertonagilar/kylix/blob/v1.0.6/docs/SINTAX_SUGAR.md).

## Licença e créditos

[Apache License 2.0](LICENSE). A configuração de edição veio de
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
