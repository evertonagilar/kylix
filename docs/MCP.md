# Servidor MCP Local (`kylix_semantic_mcp`)

O módulo [kylix_semantic_mcp.ks](../lib/kylix_semantic_mcp.ks) expõe o **Kylix Semantic Engine** via **Model Context Protocol (JSON-RPC 2.0 sobre `stdio`)**, em modo estritamente local e somente leitura ([kylix#193](https://github.com/evertonagilar/kylix/issues/193)).

## Segurança e garantias

- **Somente leitura:** nenhuma escrita em arquivo, shell, `eval`, `apply` arbitrário ou chamada de rede.
- **Raiz autorizada:** fixada ao iniciar `kylix_semantic_mcp:serve(Root)`; respeita contenção de caminho e exclusão de arquivos sensíveis (`.env`, `.pem`, `.key`, `.db`, `build/`, symlinks fora da raiz).
- **Sem átomos arbitrários:** símbolos recebidos do cliente passam por `binary_to_existing_atom/2`.
- **Reuso:** o servidor guarda o último snapshot do projeto na memória e só o usa enquanto os arquivos são os mesmos (conteúdo das fontes; tamanho e data dos demais). No Kaptain, 47 módulos, uma consulta repetida leva cerca de 60 ms, e o `semantic_check` só recompila depois de uma mudança. As dependências fora da raiz não são vigiadas: ao trocá-las, reinicie o servidor.
- **Transporte limpo:** apenas JSON-RPC 2.0 UTF-8 em `stdout`; limite de `1 MB` por linha (`-32600`).
- **Opcional:** compilar e executar aplicações Kylix não depende de MCP nem de nenhum provedor de IA.

## Métodos JSON-RPC suportados

| Método | Descrição |
|---|---|
| `initialize` | Negocia a versão: a que o cliente pede, se for `2025-11-25`, `2025-06-18`, `2025-03-26` ou `2024-11-05`; senão, a mais nova |
| `notifications/initialized` | Notificação sem resposta (`noreply`) |
| `notifications/cancelled` | Para o pedido `requestId`, que fica sem resposta |
| `ping` | Healthcheck simples |
| `tools/list` | Lista o registro fixo de tools |
| `tools/call` | Executa uma tool allowlisted e retorna `content` + `structuredContent` |

## Limites

- Até 4 pedidos correm ao mesmo tempo; os outros esperam. As respostas podem vir fora da ordem dos pedidos, com o `id` de cada um.
- Um pedido que passa de 60 segundos é parado e responde `-32603`.
- Os argumentos são conferidos pelo `inputSchema` da tool. Parâmetro desconhecido, ausente ou de outro tipo responde `-32602`.
- Listas vêm em páginas de até 200 linhas. `next_cursor` é de um snapshot: se o projeto mudou, a resposta é o erro `stale_cursor`.
- No fim da entrada (`EOF`), o servidor responde o que falta e termina.

## Tools expostas

| Tool | Parâmetros | Retorno |
|---|---|---|
| `semantic_project` | `{}` | Resumo do snapshot (`snapshot_id`, contagens, `routes`, `completeness`) |
| `semantic_inspect` | `symbol` (`"mod:fun/arity"`) | Contrato, visibilidade, origem, rotas, `calls` e `callers` |
| `semantic_impact` | `symbol`, `max_depth` (opcional, 1–20) | Dependentes diretos e transitivos, com as rotas e os testes alcançados. Com `policy:módulo:nome`, as rotas, os handlers e o callback de uma `-policy` |
| `semantic_explain` | `symbol` | Evidências registradas (`declared`, `proven`, `unknown`) |
| `semantic_diagnostics` | `severity`, `code`, `file`, `limit`, `cursor` (opcionais) | Diagnósticos estruturados do compilador (`#190`), em páginas |
| `semantic_references` | `symbol` | Referências `outgoing` e `incoming` |
| `semantic_query` | `source`, `where`, `select`, `order_by`, `limit`, `cursor` | Linhas de uma fonte, por condições sobre os campos |
| `semantic_check` | `{}` | Compila em memória, com os tipos, sem gerar artefatos de build |

`semantic_query` recebe dados e nunca código. As operações são `eq`, `ne`, `contains`, `starts_with`, `gt` e `lt`:

```json
{"source": "routes", "where": [{"field": "policy", "op": "eq", "value": "public"}], "select": ["path", "method"], "limit": 20}
```

## Configuração de cliente MCP (exemplo)

```json
{
  "mcpServers": {
    "kylix-semantic": {
      "command": "kylix",
      "args": ["semantic", "mcp", "/caminho/autorizado/do/projeto"]
    }
  }
}
```

## Exemplo de execução e interação

```sh
kylix semantic mcp /caminho/do/projeto
```

Ou via `erl -noshell` em desenvolvimento:
```sh
erl -noshell -s kylix_build main -extra semantic mcp /caminho/do/projeto
```

Requisição:
```json
{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"semantic_check","arguments":{}}}
```

> **Nota para agentes:** `isError: false` em `semantic_check` significa que a inspeção foi concluída; verifique `structuredContent.status` (`"ok"` vs `"errors"`), `diagnostic_count` e `unknown_count` (quando > 0, `completeness` é `"partial"`).

Testes de protocolo (roundtrip `initialize`, `tools/list`, `tools/call`, tool proibida, JSON inválido e método desconhecido) estão em [test/kylix_semantic_suite_test.ks](../test/kylix_semantic_suite_test.ks).
