# Visão do ecossistema

O Kylix é a fundação tecnológica de um ecossistema cujo objetivo é construir uma plataforma Kubernetes baseada nos princípios de concorrência, distribuição e tolerância a falhas do Erlang/OTP. Para isso, desenvolvemos uma linguagem de programação própria, seu compilador, máquina virtual, biblioteca padrão e tecnologias de apoio. O Kaptain constitui o núcleo da plataforma, complementado pelo KCenter, KAuth, KLink, KProxy, KCRI e KCNI. Projetos como KNote e KUtils contribuem para a validação e evolução do Kylix em cenários reais. Todos esses projetos devem ser compreendidos como partes de uma arquitetura integrada, cuja evolução prioriza expressividade, tipagem semântica, segurança, desempenho, programação declarativa e simplicidade operacional. Sempre que uma necessidade comum for identificada nas aplicações, deve-se avaliar sua resolução na própria linguagem ou na biblioteca padrão, evitando duplicação de código e fragmentação arquitetural. O ecossistema é concebido para ser desenvolvido, compreendido e mantido tanto por humanos quanto por agentes de inteligência artificial.

## Arquitetura conceitual

```mermaid
flowchart TB
    subgraph PLATFORM["Plataforma Kubernetes"]
        direction TB
        KC["KCenter<br/>Gestão centralizada"]
        KA["Kaptain<br/>Orquestração Kubernetes"]
        AUTH["KAuth<br/>Identidade e segurança"]

        KC --> KA
        KA --> AUTH

        subgraph INFRA["Infraestrutura distribuída"]
            KL["KLink<br/>Conectividade"]
            KP["KProxy<br/>Rede e proxy"]
            CRI["KCRI<br/>Container Runtime Interface"]
            CNI["KCNI<br/>Container Network Interface"]
        end

        KA --> KL
        KA --> KP
        KA --> CRI
        KA --> CNI
    end

    subgraph APPS["Aplicações e ferramentas"]
        KN["KNote<br/>Aplicação web"]
        KU["KUtils<br/>Ferramentas utilitárias"]
    end

    subgraph KYLIX["Kylix — Fundação tecnológica"]
        direction TB
        LANG["Linguagem Kylix"]

        subgraph LIB["Biblioteca padrão e tecnologias de apoio"]
            QUERY["Kylix Query"]
            SQL["Kylix SQL"]
            SEC["Kylix Security"]
            WEB["Kylix Flash / Jinja"]
            SEM["Semantic Engine"]
            NET["Rede e comunicação"]
        end

        COMP["Compilador e sistema de tipos"]
        VM["Kylix VM — Rust"]
        OTP["Modelo de concorrência e distribuição Erlang/OTP"]

        LANG --> COMP
        COMP --> VM
        LIB --> VM
        VM --- OTP
    end

    PLATFORM --> KYLIX
    APPS --> KYLIX
    APPS -. "Validação e evolução" .-> KYLIX

    classDef platform fill:#dbeafe,stroke:#2563eb,color:#172554
    classDef infra fill:#e0f2fe,stroke:#0284c7,color:#0c4a6e
    classDef core fill:#263238,stroke:#546e7a,color:#ffffff
    classDef library fill:#d1fae5,stroke:#059669,color:#064e3b
    classDef apps fill:#fef3c7,stroke:#d97706,color:#78350f

    class KC,KA,AUTH platform
    class KL,KP,CRI,CNI infra
    class LANG,COMP,VM,OTP core
    class QUERY,SQL,SEC,WEB,SEM,NET library
    class KN,KU apps
```

O diagrama representa a arquitetura-alvo do ecossistema, incluindo integrações em desenvolvimento, e não uma declaração de que todos os componentes já estão concluídos.

# Regras para quem desenvolve este projeto

**Prioridade: tudo em Kylix.** Vale para o código, os testes, os scripts e as ferramentas: escreva em `.ks` (ou Erlang puro em `.erl`), nunca em shell, Python ou outra linguagem. Os projetos em `test/projects` existem para validar o Kylix.

- Makefile e Dockerfile só chamam os programas em Kylix.
- Faltou um recurso no Kylix? Não contorne com outra linguagem: abra uma issue no repositório do Kylix e implemente o suporte lá, com teste.
- Arquivos `.erl` têm só a sintaxe do Erlang. As facilidades do Kylix ficam nos `.ks`.
- Exceções: a VM, em Rust, só nos arquivos `vm/kylix_vm.rs` e `vm/kylix_bif.rs` e sem crates; o Erlang oficial, como juiz dos testes; e os códigos originais do ems-bus e do unb-servicos, que não são alterados.

# README e Makefile

- O README.md apresenta o projeto, e o `docs/` ensina: siga [docs/INSTRUCOES_README.md](docs/INSTRUCOES_README.md).
- `make help` lista os alvos. Cada alvo novo tem a sua descrição depois de `##`.
- Mudou uma opção, um alvo ou um comando? Atualize o README no mesmo pull request e rode `make test-projects PROJECT=nome` na pasta do Kylix.

# Especificação da linguagem

- Consulte [spec/README.md](spec/README.md), [gramática EBNF](spec/kylix.ebnf) e regras semânticas antes de propor sintaxe, escrever exemplos ou alterar o compilador. A edição 0.1 é a referência normativa do perfil implementado; a matriz de compatibilidade e os testes identificam as lacunas e propostas que ainda exigem validação.
- Código novo `.ks` usa a sintaxe moderna e contratos obrigatórios; não use formas legadas para contornar tipos/diagnósticos. Declare enums simbólicos fechados. `.erl` mantém a sintaxe Erlang.
- Persistência em `.ks`: SQL de aplicação usa declarações `-sql` (`kylix_db:query/2,3`, `kylix_db:exec/2,3`) ou Kylix Query (`kylix_db:table/2,3`). Migrações versionadas `.sql` usam `kylix_db_migration`, e configuração/backup/restore/diagnóstico usam as APIs tipadas de `kylix_db`. Não concatenar SQL nem tentar chamar as removidas `query_sql/3` e `exec_sql/3`.
- API que recebe configuração com atributos conhecidos usa um contrato tipado (um registro, como `#datasource{}`), e não um mapa aberto; os nomes seguem os do Spring Boot (`datasource`, `url`, `username`, `password`). Chave desconhecida é erro.
- Mudou sintaxe ou semântica? No mesmo PR, atualize a regra da spec (EBNF se pertinente), implementação, casos válidos/inválidos, documentação e Semantic Engine quando aplicável. Rode `make test-spec` e as suítes afetadas; não declare funcionalidade pendente como implementada.
- Havendo divergência entre implementação e spec, registre um caso mínimo e peça decisão ao mantenedor; não invente a regra nem crie parser paralelo.


