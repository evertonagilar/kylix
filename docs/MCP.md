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
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"semantic_inspect","arguments":{"symbol":"knote_web:get_note/1"}}}
```

Testes de protocolo (roundtrip `initialize`, `tools/list`, `tools/call`, tool proibida, JSON inválido e método desconhecido) estão em [test/kylix_semantic_suite_test.ks](../test/kylix_semantic_suite_test.ks).
