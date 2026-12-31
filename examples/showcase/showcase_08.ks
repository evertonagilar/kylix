-module(showcase_08).
-export([main/1]).

-type deployment_summary :: #{name := string, replicas := non_neg_integer}.

-spec summarize(kylix_query_provider:source_descriptor()) -> [deployment_summary()].
summarize(Source) ->
    [from D in Source
     where D.kind === "Deployment"
     order by D.metadata.name
     select #{name => D.metadata.name, replicas => D.spec?.replicas ?? 1}].

-spec main([charlist()]) -> ok.
main(_) ->
    Yaml = kylix_yaml:file("examples/showcase/fixtures/deployment.yaml"),
    Json = kylix_json:file("examples/showcase/fixtures/deployment.json"),
    Result = summarize(Yaml),
    Result = summarize(Json),
    [#{name := "api", replicas := 3}] = Result,
    io:format("~p~n", [Result]).
