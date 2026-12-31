# Especificação da linguagem Kylix — edição 0.1

Base examinada: [bcd8d596779d17ac0060a9e97d9d353bfca92d98](https://github.com/evertonagilar/kylix/commit/bcd8d596779d17ac0060a9e97d9d353bfca92d98), branch main, versão do Makefile 1.0.5. Issue [#205](https://github.com/evertonagilar/kylix/issues/205).

**Estado:** primeira edição oficial da referência normativa do perfil Kylix implementado, aprovada pelo mantenedor após [revisão técnica independente do PR #206](https://github.com/evertonagilar/kylix/pull/206#issuecomment-8240952464). As regras são fundamentadas no código e nos testes da base examinada e nas correções dessa revisão; a aprovação da referência não constitui certificação de conformidade integral nem equivalência formal do reconhecedor. O compilador é a implementação, não uma segunda especificação. Um conflito entre texto e compilador deve ser registrado, reduzido a um caso de teste e decidido pelo mantenedor. Enquanto isso, não alterar comportamento para coincidir com uma suposição deste texto.

## Como ler

| Documento | Escopo |
| --- | --- |
| [kylix.ebnf](kylix.ebnf) | Gramática de superfície de módulos .ks, incluindo a interação com formas herdadas |
| [Léxico](lexical.md) | Notação, tokens externos, Unicode, adjacência |
| [Declarações](declarations.md) | Módulos, funções, contratos, rotas |
| [Tipos](type-system.md) | Enums, tipos, refinamentos e propriedades |
| [Expressões](expressions.md) e [operadores](operators.md) | Estruturas, padrões, avaliação e precedência |
| [Query](query.md), [PEG](grammar.md), [Proto](protocols.md) | DSLs nativas |
| [Semântica](semantics.md), [concorrência](concurrency.md) | Valores, falhas, processos e limites |
| [Interoperabilidade](interoperability.md) e [bibliotecas](standard-library.md) | Fronteira OTP e contratos documentados |
| [Compatibilidade e inventário](compatibility.md) | Status e rastreabilidade |
| [ADR](adr-ebnf-peg.md) | EBNF, PEG e prevenção de divergências |
| [Conformidade](conformance/README.md) | Casos e execução; evidências e limitações |

### Convenções normativas

- Os verbos **deve**, **não deve** e **pode** identificam regras, proibições e permissões do perfil descrito, não promessas sobre um recurso futuro.
- Regra sintática (SYN), lexical (LEX) e semântica (SEM) possuem IDs estáveis. A EBNF usa nomes de produção como identificadores sintáticos; mudanças de nomes exigem migração do índice. Regras semânticas não são automaticamente restrições de uma CFG.
- Perfil moderno .ks: formas recomendadas para código novo, tipos concretos, -spec obrigatória. Formas legadas aceitas não são recomendações. .erl continua Erlang puro. Não implementar flags para contornar o contrato.
- As regras de sintaxe de Erlang/OTP 27+ são a base referenciada; features dependentes de versão/VM devem ser verificadas no ambiente alvo. A EBNF modela as formas e os pontos de composição; tokens contextuais e formas de pré-processamento externos estão especificados em lexical.md. Não é um parser independente do OTP, nem uma transcrição exaustiva do pré-processador Erlang.
- A aceitação sintática não garante resolução de nomes, tipos, guardas, segurança, validade de dados externos ou comportamento em execução.
- Os pontos explicitamente identificados como propostas ou lacunas permanecem não normativos até decisão e validação específicas. Em particular, alguns pontos de interação (macros/adjacência, produção de queries com expressões arbitrárias, bits e tipos de função) exigem validação diferencial mais extensa. A [matriz](compatibility.md) explicita lacunas e propostas.

### Atualização da linguagem

Toda mudança de sintaxe ou semântica deve incluir a regra correspondente, casos de conformidade positivos/negativos, implementação e documentação no mesmo PR. O Semantic Engine deve consumir os fatos do compilador; não reimplementar a gramática para responder consultas. O ADR separa a fase de validação estrutural da EBNF da validação de programas pelo compilador.

Não há necessidade de infraestrutura externa para a suíte linguística; os testes precisam do toolchain Kylix/OTP instalado em checkout isolado. Veja conformance/README.md. A edição 0.1 estabelece a referência para novos PRs; a cobertura de conformidade continua a evoluir conforme a matriz e as issues de acompanhamento. Consulte o relatório de revisão e a suíte para distinguir regras validadas, limitações e regressões preexistentes.
