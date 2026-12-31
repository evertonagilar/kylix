# Kylix em prática — 25 programas

Uma coleção de pequenos programas para explorar os recursos do Kylix em situações de Internet, infraestrutura, dados e sistemas distribuídos. O código-fonte de cada exemplo é a fonte de verdade; os guias descrevem como executá-lo e quais resultados esperar.

## Como executar

Configure o [ambiente de compilação](USO.md) e execute a partir da raiz do repositório. Cada programa pode ser distribuído como executável com `kylix build`. Para construir o conjunto completo e executar os exemplos determinísticos:

```sh
make -j1 test-showcase
```

O alvo compila os 25 executáveis em `build/showcase/` e executa os 18 exemplos não interativos, que incluem asserções de resultados. Eventos de arquivos e servidores (03, 13, 15, 20, 21, 22 e 25) têm comandos de verificação individual; os servidores escutam apenas no loopback e devem ser encerrados com Ctrl+C. Os exemplos 08 e 09 não precisam de cluster nem SGBD remoto; o 09 usa o helper SQLite nativo (veja [DATABASE.md](DATABASE.md)).

**Estado da revisão:** contratos e referências confrontados com a especificação, documentação e testes existentes. A execução da suíte completa deste novo catálogo ainda precisa ser confirmada em um ambiente com o toolchain Kylix.

## Consulta universal e dados

| Programa | Código | Guia |
| --- | --- | --- |
| 01. Relacionar pods com nós | [showcase_01.ks](../examples/showcase/showcase_01.ks) | [Executar](showcase/01.md) |
| 02. Agregações sem loops manuais | [showcase_02.ks](../examples/showcase/showcase_02.ks) | [Executar](showcase/02.md) |
| 06. Detectar divergências entre ambientes | [showcase_06.ks](../examples/showcase/showcase_06.ks) | [Executar](showcase/06.md) |
| 08. Consultar manifestos Kubernetes YAML e JSON | [showcase_08.ks](../examples/showcase/showcase_08.ks) | [Executar](showcase/08.md) |
| 09. SQL nativo com SQLite em memória | [showcase_09.ks](../examples/showcase/showcase_09.ks) | [Executar](showcase/09.md) |
| 16. Consultar cache ETS por chave | [showcase_16.ks](../examples/showcase/showcase_16.ks) | [Executar](showcase/16.md) |

## Tipos, configuração e contratos

| Programa | Código | Guia |
| --- | --- | --- |
| 07. Configuração com propriedades tipadas | [showcase_07.ks](../examples/showcase/showcase_07.ks) | [Executar](showcase/07.md) |
| 10. Validar regras de escalabilidade | [showcase_10.ks](../examples/showcase/showcase_10.ks) | [Executar](showcase/10.md) |
| 11. Argumentos que explicam a intenção | [showcase_11.ks](../examples/showcase/showcase_11.ks) | [Executar](showcase/11.md) |
| 12. Uma gramática PEG para rate limiting | [showcase_12.ks](../examples/showcase/showcase_12.ks) | [Executar](showcase/12.md) |
| 18. Validar entradas sem interromper o programa | [showcase_18.ks](../examples/showcase/showcase_18.ks) | [Executar](showcase/18.md) |
| 19. Atualizar um estado aninhado | [showcase_19.ks](../examples/showcase/showcase_19.ks) | [Executar](showcase/19.md) |

## Concorrência, eventos e observabilidade

| Programa | Código | Guia |
| --- | --- | --- |
| 04. Fluxos sob demanda | [showcase_04.ks](../examples/showcase/showcase_04.ks) | [Executar](showcase/04.md) |
| 13. Reagir a mudanças de configuração | [showcase_13.ks](../examples/showcase/showcase_13.ks) | [Executar](showcase/13.md) |
| 14. Trabalhos isolados por mensagens e monitoramento | [showcase_14.ks](../examples/showcase/showcase_14.ks) | [Executar](showcase/14.md) |
| 17. Calcular o orçamento de erro de um SLO | [showcase_17.ks](../examples/showcase/showcase_17.ks) | [Executar](showcase/17.md) |

## Internet, segurança e protocolos

| Programa | Código | Guia |
| --- | --- | --- |
| 03. API HTTP tipada e segurança declarativa | [showcase_03.ks](../examples/showcase/showcase_03.ks) | [Executar](showcase/03.md) |
| 05. Codificar e decodificar protocolos binários | [showcase_05.ks](../examples/showcase/showcase_05.ks) | [Executar](showcase/05.md) |
| 15. Um servidor DNS em poucas linhas | [showcase_15.ks](../examples/showcase/showcase_15.ks) | [Executar](showcase/15.md) |
| 20. Transmitir progresso ao navegador | [showcase_20.ks](../examples/showcase/showcase_20.ks) | [Executar](showcase/20.md) |
| 21. Uma sessão WebSocket com estado | [showcase_21.ks](../examples/showcase/showcase_21.ks) | [Executar](showcase/21.md) |
| 22. Uma API JSON-RPC para outras linguagens | [showcase_22.ks](../examples/showcase/showcase_22.ks) | [Executar](showcase/22.md) |
| 23. Renderizar HTML com escape automático | [showcase_23.ks](../examples/showcase/showcase_23.ks) | [Executar](showcase/23.md) |
| 24. Gerar uma unidade systemd sem instalar | [showcase_24.ks](../examples/showcase/showcase_24.ks) | [Executar](showcase/24.md) |
| 25. Um serviço gRPC com contrato Protobuf | [showcase_25.ks](../examples/showcase/showcase_25.ks) | [Executar](showcase/25.md) |

## Experimente o Semantic Engine

Os exemplos também permitem explorar os contratos que o compilador conhece, sem executar os serviços ou conectar ao banco:

```sh
kylix semantic inspect showcase_08:summarize/1 examples/showcase --format=json
kylix semantic inspect showcase_09:main/1 examples/showcase --format=json
kylix semantic impact showcase_01:placements/2 examples/showcase --format=json
kylix semantic check examples/showcase --format=json
```

O [Semantic Engine](SEMANTIC_ENGINE.md) e o [README](../README.md) explicam o fluxo de análise para IDEs e agentes de IA.
