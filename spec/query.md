# Kylix Query
SYN-QUERY-001: eager em [ ] (lista), #{} (map/set), <<>> (binary) ou binary { ... } conforme gramática; lazy from/for yield são streams. O parser valida sequência; a produção flexível não permite omitir select indiscriminadamente.
```erlang
[from P in Pods
 where P.status === "Running"
 order by P.name asc
 limit 10
 select P.name]
[from C in Containers
 group by C.node into G
 having G.sum(X -> X.cpu) >= 7
 select #{node => G.key(), total => G.sum(X -> X.cpu)}]
#{from P in Pods select P by P.name}
```
SEM-QUERY-001: padrão de binding que não casa descarta item. where filtra, let liga, join introduz escopo, group by ... into agrupa, having pós-grupo, order asc/desc, offset/limit; select última projeção (formas especiais agrupamento/by). Inner/left/right/full com on, cross sem on. Exists sem select. Operadores set intersect antes de union/except; ALL onde duplicatas permitidas, não binário/set. Map select Key => Value / Value by Key / shorthand by, última chave prevalece; select Value em #{} conjunto. groupby legado agrupamento conforme forma. group by into/having não binário. Não presumir ordenação map/set nem null SQL global.
SEM-QUERY-002: lazy usa pull, limit fecha fonte; materialização plena (order/group/join/having/distinct) rejeitada na forma lazy atual. Em `lazy from ...` fora de colchetes, vírgulas separam expressões do corpo (use `andalso` em `where` ou envolva em `[lazy from ...]`); `select` é opcional. for X in S do yield X end permite múltiplos yields no corpo; não inferir memória limitada após materialização explícita. SEM-QUERY-003: provider #181 interface biblioteca/planner, não grammar por formato. Fonte coleção, ETS, arquivo, HTTP etc.; pushdown só compatível, sem fallback irrestrito. Contrato [QUERY_PROVIDERS](../docs/QUERY_PROVIDERS.md)/[QUERY](../docs/QUERY.md). Evidência: lib/kylix_ks.ks query/3, query_grouped/4, lazy_query/3/for_generator/3; test-ks/test-query-provider/test-stream.
