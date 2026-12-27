# Revisão e aprimoramento do README.md

Realize uma revisão completa do README.md deste projeto, considerando que ele deve funcionar como a vitrine oficial do produto, e não como um manual técnico.

## 1. Objetivo

Transformar o README.md em uma apresentação profissional, objetiva, visualmente agradável e capaz de despertar o interesse de novos usuários e desenvolvedores.

Ao acessar o repositório, o leitor deve conseguir responder rapidamente às seguintes perguntas:

- O que é este projeto?
- Qual problema ele resolve?
- O que ele é capaz de fazer?
- Quais são seus diferenciais?
- Por que eu deveria utilizá-lo?
- Como posso experimentá-lo?
- Onde encontro mais informações?

O README.md deve valorizar o projeto sem exageros, afirmações comerciais vazias ou promessas que não possam ser comprovadas.

## 2. Análise preliminar

Antes de modificar o README.md:

- Leia o README.md atual.
- Leia o AGENTS.md, quando existente.
- Analise a documentação disponível no diretório `docs/`.
- Examine a arquitetura e o código-fonte.
- Identifique as principais funcionalidades efetivamente implementadas.
- Identifique os diferenciais técnicos do projeto.
- Identifique o público-alvo.
- Identifique as limitações relevantes.
- Verifique quais informações possuem evidências experimentais.
- Identifique imagens, diagramas, exemplos e benchmarks que possam valorizar a apresentação.

Não deduza funcionalidades apenas pelos nomes dos módulos ou pelas issues abertas. Verifique se estão realmente implementadas.

## 3. Filosofia editorial

O README.md deve ser a vitrine do projeto.

Não deve tentar ensinar tudo sobre o projeto, explicar todos os detalhes de implementação ou documentar todas as opções de configuração.

Cada seção deve agregar valor ao leitor.

Antes de incluir ou manter uma informação, considere:

- Essa informação ajuda o leitor a compreender o projeto?
- Demonstra uma capacidade relevante?
- Evidencia um diferencial?
- Ajuda o usuário a começar?
- Seria mais apropriado colocá-la na documentação técnica?

Se uma informação não agregar valor à apresentação inicial, mova-a para a documentação apropriada.

Não elimine informações técnicas importantes apenas para reduzir o tamanho do README.md. Preserve-as no diretório `docs/`, evitando duplicações.

## 4. Estrutura recomendada

A estrutura abaixo é uma referência editorial, não um modelo rígido. Utilize apenas as seções que fizerem sentido para o projeto.

### 4.1. Identidade do projeto

Iniciar com:

- Nome do projeto.
- Logotipo, quando disponível.
- Uma frase curta que sintetize sua proposta.
- Badges relevantes e verdadeiros, quando agregarem valor.

Evitar excesso de badges.

Não criar indicadores de cobertura, desempenho, estabilidade ou compatibilidade que não possuam evidências.

### 4.2. Apresentação

Explicar, em um ou dois parágrafos curtos:

- O que é o projeto.
- Qual problema resolve.
- Para quem foi desenvolvido.
- Qual é sua principal proposta de valor.

Não começar com uma longa descrição da arquitetura interna ou das tecnologias utilizadas.

O leitor deve compreender o propósito antes de conhecer os detalhes técnicos.

### 4.3. Demonstração visual

Quando aplicável, apresentar uma imagem, screenshot, animação ou diagrama que demonstre o projeto em funcionamento.

Priorizar:

- Screenshots reais da interface.
- Demonstrações curtas.
- Exemplos de utilização.
- Diagramas arquiteturais simplificados.
- Comparações visuais relevantes.

Uma boa imagem pode substituir vários parágrafos.

Não utilizar mockups como se fossem funcionalidades implementadas.

Não utilizar imagens meramente decorativas.

Para projetos com interface gráfica, posicionar uma captura de tela representativa próxima ao início do README.md.

### 4.4. Principais funcionalidades

Apresentar as funcionalidades mais relevantes de maneira objetiva.

Cada funcionalidade deve explicar seu benefício, e não apenas mencionar uma tecnologia.

Evitar listas extensas de funcionalidades secundárias.

Agrupar funcionalidades relacionadas quando isso facilitar a compreensão.

### 4.5. Diferenciais

Demonstrar o que torna o projeto interessante em relação às alternativas existentes.

Quando aplicável, destacar:

- Simplicidade.
- Desempenho.
- Eficiência de recursos.
- Portabilidade.
- Facilidade de distribuição.
- Interoperabilidade.
- Segurança.
- Legibilidade.
- Arquitetura.
- Experiência do desenvolvedor.

Não afirmar que o projeto é mais rápido, seguro, leve ou eficiente sem evidências.

Evitar comparações injustas ou depreciativas com outros projetos.

### 4.6. Exemplos de utilização

Apresentar exemplos curtos, representativos e capazes de demonstrar o potencial do projeto.

Para linguagens de programação, selecionar exemplos que evidenciem a semântica, a expressividade e os diferenciais da linguagem.

Para ferramentas de infraestrutura, selecionar exemplos que demonstrem como resolver problemas reais.

Para aplicações com interface gráfica, priorizar screenshots acompanhados de explicações curtas.

Os exemplos devem despertar interesse, não constituir um tutorial completo.

Verificar se todos os exemplos são válidos e executáveis.

### 4.7. Desempenho

Incluir uma seção de desempenho somente quando existirem resultados relevantes e verificáveis.

Utilizar tabelas ou gráficos simples.

Apresentar apenas os resultados mais representativos, como:

- Consumo de memória.
- Tempo de inicialização.
- Tamanho do executável.
- Latência.
- Throughput.

Informar brevemente o contexto dos resultados e disponibilizar um link para a metodologia completa.

Não transformar o README.md em um relatório de benchmarks.

A metodologia, os resultados completos e as condições experimentais devem permanecer na documentação técnica.

### 4.8. Início rápido

Disponibilizar o menor caminho possível para que o usuário consiga experimentar o projeto.

Preferencialmente, utilizar poucos comandos.

Exemplo conceitual:

```bash
# Instalar ou baixar
# Executar
# Experimentar
```

Evitar incluir:

- Todas as opções de instalação.
- Todos os parâmetros disponíveis.
- Configurações avançadas.
- Tutoriais extensos.
- Instruções para todos os ambientes possíveis.

Direcionar esses conteúdos para a documentação.

### 4.9. Arquitetura

Quando a arquitetura constituir um diferencial relevante, apresentar uma visão conceitual simplificada.

Preferir um diagrama acompanhado de uma breve explicação.

Não descrever detalhadamente:

- Módulos internos.
- Estruturas de dados.
- Algoritmos.
- Fluxos internos de execução.
- Decisões de implementação.
- Organização completa do código-fonte.

Essas informações devem permanecer em documentos específicos de arquitetura.

### 4.10. Documentação

Disponibilizar links organizados para os documentos existentes.

Exemplo:

| Documento | Descrição |
|---|---|
| Guia de utilização | Como utilizar o projeto |
| Arquitetura | Organização e decisões arquiteturais |
| Referência | Funcionalidades e configurações |
| Benchmarks | Metodologia e resultados experimentais |
| Desenvolvimento | Como compilar e contribuir |
| Segurança | Modelo de segurança e limitações |

Adaptar a tabela à documentação real do projeto.

Não criar links para documentos inexistentes.

### 4.11. Maturidade e limitações

Informar objetivamente o estágio de desenvolvimento do projeto quando relevante.

Não ocultar limitações que possam afetar a decisão de adoção.

Evitar, entretanto, transformar essa seção em uma lista extensa de funcionalidades ainda não implementadas.

O roadmap detalhado deve permanecer nas issues ou em documentação específica.

Preservar avisos importantes relacionados à segurança e à utilização em produção.

### 4.12. Licença

Apresentar a licença do projeto e direcionar para o arquivo correspondente.

Não inferir ou inventar uma licença.

## 5. Separação de responsabilidades da documentação

Adotar a seguinte filosofia:

| Local | Responsabilidade |
|---|---|
| README.md | Apresentação e proposta de valor |
| docs/ | Documentação detalhada |
| AGENTS.md | Diretrizes para agentes de desenvolvimento |
| Issues | Planejamento e acompanhamento |
| CHANGELOG.md | Histórico de alterações, quando existente |
| Código-fonte | Implementação |
| Testes | Validação das funcionalidades |

O README.md não deve assumir as responsabilidades dos demais documentos.

Quando identificar informações excessivamente detalhadas, mova-as para o documento mais apropriado.

Priorize a atualização dos documentos existentes em vez de criar arquivos desnecessários.

## 6. Qualidade visual

O README.md deve possuir uma apresentação moderna, organizada e profissional.

Utilizar adequadamente:

- Títulos e subtítulos.
- Parágrafos curtos.
- Espaçamento.
- Tabelas.
- Imagens.
- Diagramas.
- Exemplos de código.
- Links.
- Destaques em negrito.

Evitar:

- Parágrafos longos e densos.
- Excesso de emojis.
- Excesso de badges.
- Tabelas muito extensas.
- Seções repetitivas.
- Blocos de código desnecessariamente grandes.
- Elementos decorativos sem função.
- Linguagem publicitária exagerada.
- Estruturas que dificultem a leitura em dispositivos móveis.

A apresentação deve transmitir maturidade técnica.

Quando existirem imagens, utilizar caminhos relativos ao repositório, texto alternativo e dimensões adequadas.

Validar a renderização no GitHub.

## 7. Qualidade textual

O texto deve ser natural, claro, direto e tecnicamente preciso.

Adotar os seguintes princípios:

- Cada parágrafo deve apresentar uma ideia central.
- Cada seção deve possuir uma finalidade clara.
- Evitar repetir informações em diferentes seções.
- Evitar frases genéricas que poderiam descrever qualquer projeto.
- Preferir exemplos concretos a afirmações abstratas.
- Evitar adjetivos sem fundamentação.
- Evitar jargões desnecessários.
- Não utilizar linguagem artificial ou excessivamente promocional.

Caso a skill Humanizer esteja disponível, utilizá-la para revisar o texto, preservando a precisão técnica.

Referência: https://github.com/blader/humanizer

O README.md deve ser escrito para pessoas, não para demonstrar a quantidade de funcionalidades implementadas.

Preservar o idioma adotado pelo projeto, salvo orientação explícita em contrário.

## 8. Identidade do ecossistema Kylix

Caso o projeto pertença ao ecossistema Kylix, preservar uma identidade editorial consistente com os demais projetos.

Entretanto, cada projeto deve possuir sua própria proposta de valor.

Não repetir extensas explicações sobre a linguagem Kylix em todos os repositórios.

Quando necessário, apresentar brevemente sua relação com o ecossistema e disponibilizar um link para o projeto principal.

Valorizar características como:

- Simplicidade.
- Semântica.
- Legibilidade.
- Eficiência.
- Portabilidade.
- Baixo consumo de recursos.
- Facilidade de distribuição.
- Redução de complexidade operacional.

Destacar essas características somente quando forem aplicáveis e comprováveis no projeto analisado.

## 9. Critérios de aceite

Antes de concluir a revisão, verificar:

- [ ] O propósito do projeto é compreendido rapidamente.
- [ ] A proposta de valor está clara.
- [ ] Os principais diferenciais estão destacados.
- [ ] O conteúdo desperta interesse em experimentar o projeto.
- [ ] O README.md não se tornou um manual técnico.
- [ ] Os exemplos são curtos, relevantes e válidos.
- [ ] As imagens demonstram aspectos reais ou estão identificadas como conceituais.
- [ ] As informações técnicas detalhadas foram preservadas na documentação apropriada.
- [ ] Não existem informações repetidas desnecessariamente.
- [ ] Não existem afirmações sem evidências.
- [ ] Os links internos e externos são válidos.
- [ ] Os avisos de segurança relevantes foram preservados.
- [ ] A apresentação é profissional e visualmente equilibrada.
- [ ] O texto é natural e tecnicamente preciso.
- [ ] A renderização no GitHub foi verificada.
- [ ] A documentação permanece consistente com a implementação.

## 10. Entrega

Realize efetivamente a revisão do README.md e reorganize a documentação quando necessário.

Não modifique o código funcional do projeto.

Ao concluir, apresente um resumo contendo:

- Principais melhorias realizadas.
- Informações transferidas para a documentação.
- Diferenciais destacados.
- Imagens ou diagramas utilizados.
- Arquivos modificados.
- Informações que não puderam ser verificadas.
- Eventuais pendências.

Não invente resultados, funcionalidades ou evidências.

## 11. Princípio fundamental

O README.md deve ser suficientemente completo para despertar interesse, mas suficientemente conciso para não cansar o leitor.

O objetivo não é fazer com que o usuário conheça todos os detalhes do projeto na primeira leitura.

O objetivo é fazer com que ele queira conhecer o projeto.

**O README.md é a vitrine. A documentação é o manual.**