# Kylix Query

O Kylix Query é a sintaxe declarativa unificada para consultar listas, mapas, conjuntos, ETS, strings UTF-8, arquivos YAML/JSON, fontes customizadas e fluxos contínuos (`lazy from`). A mesma sintaxe funciona sobre qualquer fonte — nenhuma palavra-chave nova é adicionada por formato ou protocolo.

## 1. Consultas eager sobre coleções em memória

```erlang
%% Lista de nomes
Names = [from P in Pods
         where P.status.phase === "Running"
         orderby P.metadata.name asc
         select P.metadata.name].

%% Conjunto (sets v2)
Namespaces = #{from P in Pods select P.metadata.namespace}.

%% Mapa indexado por chave (`by`)
ById = #{from U in Users where U.active by U.id}.
NamesById = #{from U in Users select U.name by U.id}.
```

Cláusulas suportadas: `from`, `join` / `inner join` / `left join` / `right join` / `full join` / `cross join`, `on`, `let`, `where`, `groupby ... into`, `having`, `orderby ... asc/desc`, `offset`, `limit`, `select [distinct]`, `by`, `exists` / `not exists`, `union [all]`, `intersect [all]`, `except [all]`.

## 2. Consultas sobre arquivos YAML, JSON, CSV e HTTP REST

Os módulos [`kylix_yaml`](../lib/kylix_yaml.ks), [`kylix_json`](../lib/kylix_json.ks), [`kylix_csv`](../lib/kylix_csv.ks), [`kylix_http_query`](../lib/kylix_http_query.ks) e [`kylix_k8s_query`](../lib/kylix_k8s_query.ks) implementam o contrato [`kylix_query_provider`](QUERY_PROVIDERS.md). A inferência de tipos propaga automaticamente o tipo `json` para as linhas, ativando acesso estático a chaves binárias UTF-8 (`#152`):

```erlang
%% A. Todos os Deployments em YAML multi-documento
Deployments = [
    from D in kylix_yaml:files("manifests/**/*.yaml")
    where D.kind === "Deployment"
    select D
].

%% B. Projeção com valores padrão e ordenação
Summary = [
    from D in kylix_yaml:files("manifests/**/*.yaml")
    where D.kind === "Deployment"
    orderby D.metadata.name
    select #{
        name => D.metadata.name,
        namespace => D.metadata?.namespace ?? "default",
        replicas => D.spec?.replicas ?? 1
    }
].

%% C. Containers sem request de CPU (reaproveita tipo json em Deployments e containers)
NoCpu = [
    from D in Deployments, C in D.spec.template.spec.containers
    where C?.resources?.requests?.cpu === undefined
    select #{deployment => D.metadata.name, container => C.name, image => C.image}
].

%% D. Agrupamento por kind
Kinds = [
    from R in kylix_yaml:files("manifests/**/*.yaml")
    groupby R.kind into G
    orderby G.count() desc
    select #{kind => G.key(), count => G.count()}
].

%% E. Mesmo código sobre JSON
FromJson = [
    from D in kylix_json:file("deploy.json")
    where D.kind === "Deployment"
    select #{name => D.metadata.name, replicas => D.spec.replicas}
].
```

## 3. Consultas lazy (streaming)

Use `lazy from` para consumir arquivos, geradores ou fontes sob demanda através de [`kylix_stream`](STREAM.md):

```erlang
Stream = lazy from D in kylix_yaml:files("manifests/**/*.yaml")
         where D.kind === "Deployment"
         limit 2
         select D.metadata.name,
{ok, FirstTwo} = kylix_stream:to_list(Stream).
```

## 4. Comparação entre fontes (`left join`)

```erlang
Diff = [
    from D in Desired
    left join R in LiveSource
        on D.metadata.name === R."metadata"."name"
        andalso (D.metadata?.namespace ?? "default") === (R?."metadata"?."namespace" ?? "default")
    where (D.spec?.replicas ?? 1) !== R?."spec"?."replicas"
    select #{
        deployment => D.metadata.name,
        desired => D.spec?.replicas ?? 1,
        actual => R?."spec"?."replicas"
    }
].
```

## 5. Erros e orçamento

- Consultas eager **nunca** silenciam erros como lista vazia: falhas de arquivo, YAML/JSON inválido ou estouro de orçamento (`max_rows`, `max_bytes`, fonte `unbounded`) lançam `error:{query_error, Reason}`.
- Consultas lazy seguem o contrato de [`kylix_stream`](STREAM.md) (`{error, Reason}`).
- Para arquitetura, pushdown SQL, `explain/3` e criação de novos providers, veja [QUERY_PROVIDERS.md](QUERY_PROVIDERS.md).
