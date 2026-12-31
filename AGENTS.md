# Visão do ecossistema

O Kylix é uma linguagem de programação para sistemas distribuídos, Internet e IA e a fundação tecnológica de um ecossistema cujo objetivo é construir uma plataforma Kubernetes baseada nos princípios de concorrência, distribuição e tolerância a falhas do Erlang/OTP. Desenvolvemos a linguagem, seu compilador, máquina virtual, biblioteca padrão e tecnologias de apoio para que os componentes da plataforma evoluam de maneira integrada. O Kaptain constitui o núcleo da plataforma, complementado pelo KCenter, KAuth, KLink, KProxy, KCRI e KCNI. A evolução prioriza expressividade, tipagem semântica, segurança, desempenho, programação declarativa e simplicidade operacional, tanto para humanos quanto para agentes de inteligência artificial.

Sempre que uma aplicação revelar uma necessidade comum, avalie sua resolução na linguagem ou na biblioteca padrão antes de criar infraestrutura duplicada. KNote, KUtils e os demais projetos de teste são ambientes internos de validação da linguagem, não componentes da arquitetura de produtos Kubernetes.

## Arquitetura conceitual da plataforma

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

Este diagrama representa a arquitetura-alvo do ecossistema, incluindo integrações em desenvolvimento. Consulte o [README](README.md) para a arquitetura da linguagem e do Semantic Engine.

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


