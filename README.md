<p align="center">
  <a href="docs/imagens/kylix-readme-lockup-light.png#gh-light-mode-only"><img src="docs/imagens/kylix-readme-lockup-light.png#gh-light-mode-only" width="420" alt="Kylix"></a>
  <a href="docs/imagens/kylix-readme-lockup-dark.png#gh-dark-mode-only"><img src="docs/imagens/kylix-readme-lockup-dark.png#gh-dark-mode-only" width="420" alt="Kylix"></a>
</p>

<h1 align="center">Uma linguagem para sistemas distribuídos, Internet e IA.</h1>

<p align="center">
  <strong>Concorrência Erlang/OTP. Tipagem semântica. Programação declarativa. VM em Rust.</strong>
</p>

<p align="center">
  <a href="#comece-em-poucos-minutos">Experimente o Kylix</a> ·
  <a href="docs/EXEMPLOS.md">Explore os exemplos</a> ·
  <a href="spec/README.md">Especificação</a> ·
  <a href="docs/SEMANTIC_ENGINE.md">Semantic Engine</a>
</p>

Kylix é uma linguagem de código aberto baseada em Erlang, projetada para construir serviços de Internet, sistemas distribuídos e infraestrutura. Combina processos leves, troca de mensagens e supervisão com um sistema de tipos próprio, um compilador self-hosted e uma máquina virtual escrita em Rust.

Sua proposta é elevar responsabilidades tradicionalmente distribuídas entre frameworks e bibliotecas — consultas, persistência, protocolos, autenticação e validação — para contratos declarativos que a linguagem pode compreender. O conhecimento semântico do compilador fica disponível também para IDEs, ferramentas e agentes de inteligência artificial.

## O que define o Kylix

| Pilar | O que oferece |
| :--- | :--- |
| **Distributed First** | Processos isolados, comunicação por mensagens e supervisão inspirados no modelo Erlang/OTP. |
| **Internet First** | Serviços HTTP, WebSocket, streaming, DNS e protocolos binários para aplicações e infraestrutura de rede. |
| **Declarative First** | SQL nativo, consultas sobre fontes heterogêneas, rotas, políticas de segurança e gramáticas integradas à linguagem. |
| **Type First** | Contratos `-spec` obrigatórios em `.ks`, tipos refinados, enums fechados e propriedades tipadas. |
| **AI Ready** | Semantic Engine, análise de impacto, diagnósticos estruturados e um servidor MCP local para ferramentas e agentes. |

## Kylix em código

### Mapas e records diretamente a partir de consultas

Declare estruturas de dados a partir da própria consulta. Com Kylix SQL (`-sql`), o tipo de um mapa é derivado automaticamente das colunas selecionadas, ou os resultados são materializados em um record tipado já declarado. Os metadados disponíveis no SGBD são resolvidos na preparação da consulta, sem exigir um dump de schema no compilador.

```erlang
-sql contact :: #{
    SELECT c.id, c.name, e.nr_fone AS telefone
    FROM contacts c
    LEFT JOIN events e ON e.contact_id = c.id
    WHERE c.user_id = :user_id
    ORDER BY c.id ASC
}.

-spec list_contacts(kylix_db:conn(), integer()) ->
    {ok, [contact()]} | {error, kylix_db:db_error()}.
list_contacts(Db, UserId) ->
    kylix_db:query(Db, contact(), #{user_id => UserId}).
```

A consulta passa a definir também o contrato dos dados de retorno. Os parâmetros nomeados são vinculados pelo driver, sem concatenar strings SQL nem exigir um ORM ou DTO para cada projeção.

[Saiba mais sobre Kylix SQL e datasources](docs/DATABASE.md) · [Teste real com SQLite](test/kylix_sql_test.ks)

### Uma linguagem de consulta para diferentes fontes

O Kylix Query oferece uma interface universal de consulta a dados, permitindo trabalhar com coleções, documentos, APIs e bancos de dados por meio de uma sintaxe declarativa única, independentemente da origem ou do formato dos dados.

Por exemplo, consulte manifestos Kubernetes em YAML:

```erlang
Summary = [
    from D in kylix_yaml:files(Pattern)
    where D.kind === "Deployment"
    orderby D.metadata.name
    select #{
        name => D.metadata.name,
        namespace => D.metadata?.namespace ?? "default",
        replicas => D.spec?.replicas ?? 1
    }
].
```

Aqui, `Pattern` representa o caminho dos manifestos, por exemplo `"manifests/**/*.yaml"`. O resultado é uma coleção de mapas, sem loops de filtragem e projeção escritos manualmente.

[Kylix Query](docs/QUERY.md) · [Query Providers](docs/QUERY_PROVIDERS.md) · [Teste de integração de manifestos](test/kylix_query_provider_test.ks)

### Tipos que expressam o significado dos dados

Um tipo pode representar regras do domínio, não apenas a representação física do valor.

```erlang
-type port_num :: integer where Value in 1..65535.

-spec check(integer()) -> {boolean(), boolean()}.
check(N) -> {N is port_num(), N is not port_num()}.
```

O contrato expressa que uma porta precisa estar dentro de um intervalo válido. O Kylix pode verificar restrições estaticamente quando demonstráveis e validar valores dinâmicos em runtime.

[Refinement Types](docs/REFINAMENTOS.md) · [Caso de conformidade](spec/conformance/valid/spec_refinement.ks)

### Serviços web com segurança declarada no módulo

Rotas e políticas de autorização são declarações do módulo, separadas da função responsável pelo processamento da requisição.

```erlang
-auth(#{default => deny}).
-policy({notes_read, #{
    principals => [user, agent],
    permissions => ["notes:read"]
}}).

-route(#{path => "/notes", methods => [get],
         handler => notes, policy => notes_read}).

-spec notes(kylix_flash:request()) -> binary().
notes(_Req) -> "notes".
```

A política protege a rota sem que o handler precise repetir a lógica de autorização. O framework aplica a política configurada antes do handler; provedores e capacidades efetivamente disponíveis são configurados na aplicação.

[Kylix Flash](docs/FLASH.md) · [Kylix Security](docs/SECURITY.md) · [Caso de conformidade](spec/conformance/valid/spec_security_dsl.ks)

### Concorrência baseada em mensagens

A linguagem preserva o modelo de processos e comunicação do Erlang, em vez de exigir que serviços compartilhem estado diretamente.

```erlang
-spec worker(pid()) -> ok.
worker(Parent) ->
    receive
        {ping, N} -> Parent ! {pong, N + 1}, ok
    after 1000 ->
        ok
    end.
```

[Caso de conformidade completo](spec/conformance/valid/spec_concurrency.ks) · [Explore os 25 programas do catálogo](docs/EXEMPLOS.md)

## Inteligência artificial: um compilador que agentes podem consultar

O **Kylix Semantic Engine** expõe o conhecimento do compilador como uma interface estruturada, somente leitura, acessível para pessoas, IDEs, CI e agentes de IA.

```mermaid
flowchart LR
    H["Programador"]
    AI["Agente de IA"]
    S["Kylix<br/>Semantic Engine"]
    C["Compilador<br/>Kylix"]
    P["Código-fonte"]

    H --> S
    AI --> S
    S --> C
    C --> P

    classDef primary fill:#263238,stroke:#546e7a,color:#ffffff
    classDef semantic fill:#d1fae5,stroke:#059669,color:#064e3b
    class S,C primary
    class H,AI,P semantic
```

Encontre contratos e referências, analise dependências e rotas, avalie o impacto potencial de uma alteração e obtenha diagnósticos estruturados. A análise distingue fatos conhecidos de informações incompletas ou desconhecidas; não trata ausência de prova como ausência de risco.

```bash
kylix semantic inspect kylix_db:connect/1 lib --format=json
kylix semantic impact kylix_db:connect/1 lib --format=json
kylix semantic check lib --format=json
```

O servidor MCP local permite que ferramentas compatíveis utilizem as mesmas informações sem duplicar o parser ou executar o código analisado.

**IA no desenvolvimento, sem tornar o runtime dependente de um modelo de IA.**

[Semantic Engine](docs/SEMANTIC_ENGINE.md) · [Integração MCP](docs/MCP.md)

## Arquitetura da linguagem

```mermaid
flowchart TB
    A["Aplicações distribuídas<br/>e serviços de Internet"]
    L["Linguagem Kylix"]
    B["Query · SQL · Security<br/>Flash · Streaming"]
    C["Compilador<br/>e sistema de tipos"]
    D["Kylix VM — Rust"]
    E["Modelo Erlang/OTP"]

    A --> L
    L --> B
    L --> C
    B --> D
    C --> D
    D --- E

    classDef core fill:#263238,stroke:#546e7a,color:#ffffff
    classDef lib fill:#d1fae5,stroke:#059669,color:#064e3b
    classDef application fill:#dbeafe,stroke:#2563eb,color:#172554
    class L,C,D core
    class B lib
    class A,E application
```

O Kylix integra linguagem, biblioteca padrão, compilador e VM. Seu compilador é self-hosted, e a VM executa bytecode BEAM. Arquivos `.ks` e `.erl` podem coexistir em um projeto, respeitando os limites de compatibilidade documentados.

[Arquitetura](docs/ARQUITETURA.md) · [Especificação formal](spec/README.md)

## Do Kylix à plataforma Kubernetes

O Kylix é a fundação tecnológica de um ecossistema em desenvolvimento voltado à construção de uma plataforma Kubernetes baseada nos princípios de concorrência, distribuição e tolerância a falhas do Erlang/OTP. O objetivo é que cada componente da plataforma reutilize os contratos e as tecnologias da linguagem, reduzindo a duplicação de infraestrutura.

```mermaid
flowchart TB
    KC["KCenter<br/>Gestão de clusters"]
    KA["Kaptain<br/>Orquestração Kubernetes"]
    AUTH["KAuth<br/>Identidade e segurança"]
    NET["KLink · KProxy<br/>Conectividade e rede"]
    INFRA["KCRI · KCNI<br/>Runtime de contêineres e rede"]
    K["Kylix<br/>Fundação tecnológica"]

    KC --> KA
    KA --> AUTH
    KA --> NET
    KA --> INFRA
    KA --> K
    AUTH --> K
    NET --> K
    INFRA --> K

    classDef foundation fill:#263238,stroke:#546e7a,color:#ffffff
    classDef platform fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef security fill:#d1fae5,stroke:#059669,color:#064e3b
    class K foundation
    class KC,KA,NET,INFRA platform
    class AUTH security
```

| Projeto | Papel na plataforma |
| :--- | :--- |
| [Kaptain](https://github.com/evertonagilar/kaptain) | Orquestração e gerenciamento de clusters Kubernetes. |
| [KCenter](https://github.com/evertonagilar/kcenter) | Interface de gestão centralizada. |
| [KAuth](https://github.com/evertonagilar/kauth) | Servidor de identidade, autenticação e autorização. |
| [KLink](https://github.com/evertonagilar/klink) · [KProxy](https://github.com/evertonagilar/kproxy) | Conectividade distribuída e encaminhamento de tráfego. |
| [KCRI](https://github.com/evertonagilar/kcri) · [KCNI](https://github.com/evertonagilar/kcni) | Integração com a infraestrutura de contêineres e rede. |

*Arquitetura-alvo. Os componentes e suas integrações estão em diferentes estágios de desenvolvimento.*

## Distribuição e desempenho

Com `kylix build`, uma aplicação é distribuída em um executável Linux que reúne seu código, bibliotecas e a VM. Não é necessário instalar o Kylix ou o Erlang no ambiente de destino; alguns recursos ainda exigem bibliotecas do sistema.

| Medição documentada em 25/12/2026 | Tamanho do executável | Tempo de partida |
| :--- | ---: | ---: |
| Programa de um módulo | 5,6 MB | 0,1 s |
| Exemplo web com bibliotecas de apoio | 10,0 MB | — |

Esses resultados são de programas específicos, não limites gerais ou comparações de desempenho entre linguagens. A VM oferece orçamento de memória configurável e pode recorrer ao disco conforme a arquitetura documentada.

[Resultados, contexto e limitações](docs/EXECUTAVEL.md) · [Arquitetura da VM](docs/ARQUITETURA.md)

## Comece em poucos minutos

Em Linux x86-64 com glibc 2.34 ou posterior, Git, Make e Docker para construir a toolchain:

```bash
git clone --recurse-submodules https://github.com/evertonagilar/kylix
cd kylix
make vm
export PATH="$PWD/build/otp/bin:$PATH"
```

Crie e execute seu primeiro programa:

```bash
kylix build examples/ola.ks
./ola
```

Resultado esperado: `Olá, Ana!`. Docker e Kubernetes não são necessários para executar o binário deste exemplo.

> **Estado atual:** a implementação está em evolução. O alvo documentado da VM é Linux x86-64, com um núcleo por instância e compatibilidade Erlang/OTP em expansão. O driver SQLite possui integração nativa; outros drivers e funcionalidades avançadas são acompanhados no roadmap. Consulte os [limites conhecidos](docs/USO.md#limites-conhecidos) antes de escolher o Kylix para produção.

## Documentação

| Área | Referências |
| :--- | :--- |
| Começar | [Guia de uso](docs/USO.md) · [Apresentação](docs/APRESENTACAO.md) · [25 programas](docs/EXEMPLOS.md) |
| Linguagem | [Especificação EBNF](spec/README.md) · [Sintaxe](docs/SINTAX_SUGAR.md) · [Tipos e validação](docs/REFINAMENTOS.md) · [Propriedades](docs/PROPERTIES.md) |
| Dados | [Kylix Query](docs/QUERY.md) · [Providers](docs/QUERY_PROVIDERS.md) · [Kylix SQL](docs/DATABASE.md) |
| Internet | [Flash](docs/FLASH.md) · [Streaming](docs/STREAM.md) · [Protocolos binários](docs/PROTO.md) · [Security](docs/SECURITY.md) |
| IA | [Semantic Engine](docs/SEMANTIC_ENGINE.md) · [MCP](docs/MCP.md) |
| Infraestrutura | [Arquitetura](docs/ARQUITETURA.md) · [Executáveis](docs/EXECUTAVEL.md) · [Configuração](docs/CONFIG.md) |

## Desenvolvimento e contribuição

Mudanças na linguagem são acompanhadas por sua especificação formal, testes de conformidade e validação em projetos de referência.

[Roadmap e issues](https://github.com/evertonagilar/kylix/issues) · [Diretrizes de desenvolvimento](AGENTS.md)

## Licença

[Apache License 2.0](LICENSE). As bibliotecas e dependências distribuídas possuem suas respectivas licenças; consulte a documentação de [distribuição de executáveis](docs/EXECUTAVEL.md).
