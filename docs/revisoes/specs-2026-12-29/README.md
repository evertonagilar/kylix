# Revisão dos contratos de oito projetos Kylix

Em 29 de dezembro de 2026, **250 de 817 funções exportadas escritas explicitamente em módulos `.ks` estavam sem `-spec`**. São 134 no produto e 116 nos testes. A [issue #159](https://github.com/evertonagilar/kylix/issues/159) também propõe recusar 303 usos de `term()` em 255 linhas. Não encontrei uso direto de `any()` como tipo. A função `any/0` do KProxy não é uma anotação de tipo.

## Prioridade para a migração

| Projeto e revisão | Exports .ks com spec | Faltam no produto | Faltam nos testes | Usos de term() | Avisos por tipo vago |
|---|---:|---:|---:|---:|---:|
| kcri · 3e410a2 | 50 | 2 | 0 | 28 | 4 |
| KCenter · d23748f | 56 | 52 | 48 | 5 | 15 |
| Kaptain · b8b20c4 | 219 | 20 | 10 | 128 | 239 |
| kcni · e32a3a5 | 20 | 5 | 0 | 3 | 1 |
| KLink · 323a0cf | 103 | 55 | 58 | 16 | 15 |
| KProxy · 79d96d3 | 14 | 0 | 0 | 14 | 1 |
| kutils · f771f66 | 71 | 0 | 0 | 81 | 7 |
| Voting App · 25d6756 | 34 | 0 | 0 | 28 | 4 |
| **Total** | **567** | **134** | **116** | **303** | **286** |

Os avisos da primeira fase correspondem a 273 usos de `map()`, 11 de `tuple()` e dois de `list()`. A contagem inclui declarações privadas e tipos auxiliares. Uma mesma assinatura pode gerar vários diagnósticos.

No [inventário de funções](inventario.tsv), filtre por arquivo terminado em `.ks`, visibilidade `exportada` e spec `ausente`. O [inventário de tipos](tipos.tsv) identifica cada ocorrência por arquivo, linha, coluna e atributo. Os caminhos são relativos a `test/projects/<projeto>/`. A coluna `regra` indica a severidade proposta pela #159.

## Divergências confirmadas

1. **Kaptain perde o tratamento de falha em HTTP.** [dispatch/2](../../../test/projects/kaptain/src/kaptain_ctl.ks#L86) repassa respostas diferentes de 200. Com um servidor local respondendo 503 e corpo `down`, `kaptain_ctl:run/1` devolveu `{ok,503,<<"down">>}`. As specs das linhas 4 e 60 e os [dois consumidores](../../../test/projects/kaptain/src/kaptain.ks#L91) nas linhas 91 e 119 só admitem `ok` ou `{error, Motivo}`. Converter a resposta em erro de domínio e testar 200, 503 e indisponibilidade.
2. **kcri aceita um número de campo fora do contrato.** [kcri_wire:decode/2](../../../test/projects/kcri/src/kcri_wire.ks#L5) devolveu `{ok,[{0,1}]}` para `decode(<<0,1>>, [])`. Validar o número antes de acrescentá-lo ao acumulador. O valor de cada campo decodificado pode ser inteiro não negativo ou binário. Em `decode_varint/1,3` o único erro é `bad_varint`. Incluir testes para campo zero e entrada truncada.
3. **KCenter aceita JSON sem garantir o tipo da linha.** [row/2](../../../test/projects/kcenter/src/kcenter_resources.ks#L22) aceitou `row("pods", #{"metadata" => #{"name" => 42}})` e devolveu `name => 42`, embora `row()` exija `binary()`. Validar os campos na entrada e definir o resultado para dados inválidos antes de atualizar a tela.
4. **Kaptain e kcri discordam sobre argumentos.** [kcri:main/1](../../../test/projects/kcri/src/kcri.ks#L4) declara apenas listas de caracteres. [Kaptain](../../../test/projects/kaptain/src/kaptain.ks#L109) envia binários em `image` e `images`. O corpo já converte ambas as representações. Documentar a união aceita pelo ponto de entrada e normalizar uma vez.
5. **KLink passa campos adicionais a um mapa fechado.** [klink.ks](../../../test/projects/klink/src/klink.ks#L80) envia `tls` e `prefix` para [prepare/2](../../../test/projects/klink/src/klink_invite.ks#L13). A compilação com informação entre módulos e o Dialyzer apontaram a divergência. Passar apenas `name`, `port`, `ip` e `also`. O padrão do corpo aceita campos extras, portanto esse diagnóstico não demonstra falha em execução.
6. **Voting App admite votos incompletos no tipo.** [vote/0](../../../test/projects/kylix_voting_app/src/votes_db.ks#L8) admite um mapa vazio. `votes_db:store([#{}])` falhou com `function_clause` na linha 30, antes do acesso ao banco. Exigir e validar `voter_id`, `vote` e `time` na fronteira de entrada.

## Cobertura completa

| Projeto | Com spec | Sem spec, escritas à mão | Variantes geradas |
|---|---:|---:|---:|
| Kaptain | 434 | 486 | 0 |
| KCenter | 59 | 243 | 1 |
| kcni | 24 | 52 | 0 |
| kcri | 54 | 176 | 0 |
| KLink | 105 | 329 | 6 |
| KProxy | 119 | 34 | 17 |
| kutils | 372 | 14 | 26 |
| Voting App | 62 | 86 | 4 |
| **Total** | **1.229** | **1.420** | **54** |

As 1.420 ausências incluem funções privadas e código Erlang, que a #159 permite manter sem contrato. Das 54 variantes de argumentos padrão, nove são exportadas. Seis têm contrato na função de maior aridade. As outras três vêm de `run/3`, `ok/3` e `start/3` em [klink_programs.ks](../../../test/projects/klink/test/klink_programs.ks). O compilador deve considerar a aridade gerada ao verificar os contratos.

## Ordem sugerida

- **kcri e KCenter.** Começar por [serve/1 e init/2](../../../test/projects/kcri/src/kcri_service.ks), corrigir o decodificador e tipar as respostas dos controladores do KCenter. Preservar as variáveis de tipo de `kcri_registry:blob/3`.
- **Kaptain, KLink e kcni.** Corrigir os contratos de fronteira acima. No kcni faltam `kcni_ipam:main/1` e quatro callbacks de `kcni_proxy`. A resposta normal de `execute/2` é `ok` ou um mapa, mais específica que qualquer valor JSON.
- **KProxy, kutils e Voting App.** Substituir erros genéricos por tipos de domínio. Em KProxy, `proxy/3` só constrói a variante `proxy` e `return/3` só a variante `return` de `does()`. No produto kutils falta somente a função privada `kutils_boot:parse_index/1`. No Voting App as 48 ausências do produto estão nos adaptadores Erlang do CouchDB.

## Método e limites

Analisei 142 módulos `.ks`, 13 arquivos `.erl` e três `.escript`. Traduzi os módulos com `kylix erl --checks off` para separar o código escrito dos validadores gerados. Usei as formas do pré-processador Erlang para cruzar nome, aridade, exportação e contrato, contando uma função por aridade. Desconsiderei auxiliares internos do compilador e declarações dos cabeçalhos externos. Conferi os usos de tipos contra a árvore sintática.

A compilação de 155 módulos com informações de depuração permitiu uma segunda passagem entre módulos. Com `+type_errors`, KLink acusou o mapa de configuração e o teste negativo de [KProxy](../../../test/projects/kproxy/test/kproxy_test.erl#L83) passou argumentos inválidos deliberadamente. O Dialyzer analisou os 155 módulos com uma tabela local, sem todas as dependências OTP e externas. Os alertas de inferência exigem confirmação manual. A cobertura de declarações é exaustiva para os arquivos inventariados. A correção semântica das 1.229 assinaturas não foi provada individualmente. Não executei as suítes completas dos projetos.
