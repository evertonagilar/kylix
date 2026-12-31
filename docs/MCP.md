# Servidor MCP Local (`kylix_semantic_mcp`)

O módulo [kylix_semantic_mcp.ks](../lib/kylix_semantic_mcp.ks) expõe o **Kylix Semantic Engine** via **Model Context Protocol (JSON-RPC 2.0 sobre `stdio`)**, em modo estritamente local e somente leitura ([kylix#193](https://github.com/evertonagilar/kylix/issues/193)).

## Segurança e garantias

- **Somente leitura:** nenhuma escrita em arquivo, shell, `eval`, `apply` arbitrário ou chamada de rede.
- **Raiz autorizada:** fixada ao iniciar `kylix_semantic_mcp:serve(Root)`; respeita contenção de caminho e exclusão de arquivos sensíveis (`.env`, `.pem`, `.key`, `.db`, `build/`, symlinks fora da raiz).
- **Sem átomos arbitrários:** símbolos recebidos do cliente passam por `binary_to_existing_atom/2`.
- **Transporte limpo:** apenas JSON-RPC 2.0 UTF-8 em `stdout`; limite de `1 MB` por linha (`-32600`).
- **Opcional:** compilar e executar aplicações Kylix não depende de MCP nem de nenhum provedor de IA.

## Métodos JSON-RPC suportados

| Método | Descrição |
|---|---|
| `initialize` | Negocia versão de protocolo (`2024-11-05`) e capacidades |
| `notifications/initialized` | Notificação sem resposta (`noreply`) |
| `ping` | Healthcheck simples |
| `tools/list` | Lista o registro fixo de tools |
| `tools/call` | Executa uma tool allowlisted e retorna `content` + `structuredContent` |

## Tools expostas

| Tool | Parâmetros | Retorno |
|---|---|---|
| `semantic_project` | `{}` | Resumo do snapshot (`snapshot_id`, contagens, `routes`, `completeness`) |
| `semantic_inspect` | `symbol` (`"mod:fun/arity"`) | Contrato, visibilidade, origem, rotas, `calls` e `callers` |
| `semantic_impact` | `symbol`, `max_depth` (opcional, 1–20) | Dependentes diretos e transitivos no grafo reverso |
| `semantic_explain` | `symbol` | Evidências registradas (`declared`, `proven`, `unknown`) |
| `semantic_diagnostics` | `severity` (opcional) | Diagnósticos estruturados (`#190`) |
| `semantic_references` | `symbol` | Referências `outgoing` e `incoming` |
| `semantic_check` | `{}` | Validação estática sem gerar artefatos de build |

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

Resposta real (`knote`):
```json
{"id":2,"jsonrpc":"2.0","result":{"content":[{"text":"{\"completeness\":\"partial\",\"diagnostic_count\":0,\"diagnostics\":[],\"function_count\":157,\"module_count\":7,\"route_count\":29,\"schema_version\":1,\"snapshot_id\":\"06d46c7014ce70f601f6687ab7cbc377833a4b5ba59a17473d22b912c42df736\",\"status\":\"ok\",\"unknown_count\":38}","type":"text"}],"isError":false,"structuredContent":{"completeness":"partial","diagnostic_count":0,"diagnostics":[],"function_count":157,"module_count":7,"route_count":29,"schema_version":1,"snapshot_id":"06d46c7014ce70f601f6687ab7cbc377833a4b5ba59a17473d22b912c42df736","status":"ok","unknown_count":38}}}
```

> **Nota para agentes:** `isError: false` em `semantic_check` significa que a inspeção foi concluída; verifique `structuredContent.status` (`"ok"` vs `"errors"`), `diagnostic_count` e `unknown_count` (quando > 0, `completeness` é `"partial"`).

Testes de protocolo (roundtrip `initialize`, `tools/list`, `tools/call`, tool proibida, JSON inválido e método desconhecido) estão em [test/kylix_semantic_suite_test.ks](../test/kylix_semantic_suite_test.ks).
