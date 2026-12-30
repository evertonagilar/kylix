%% Comprehensive test suite for Kylix Query Providers (RFC #181, #166, #155, #178).
%% Also acts as a runnable custom provider (`{list, Rows}`), paged stream provider
%% (`open/pull/message/close`), and mock remote SQL provider (for #166 contract).
-module(kylix_query_provider_test).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).

-export([
    run/0,
    %% kylix_query_provider callbacks (dispatches by args tag)
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks (for paged custom provider)
    open/1, pull/1, message/2, close/1
]).

-spec run() -> ok.
run() ->
    Tmp = make_tmp_dir(),
    try
        Tests = [
            {k8s_yaml_manifests, fun() -> test_k8s_yaml_manifests(Tmp) end},
            {k8s_json_equivalence, fun() -> test_k8s_json_equivalence(Tmp) end},
            {glob_deterministic, fun() -> test_glob_deterministic(Tmp) end},
            {yaml_security_bounds, fun() -> test_yaml_security_bounds(Tmp) end},
            {custom_list_provider, fun test_custom_list_provider/0},
            {custom_paged_provider, fun test_custom_paged_provider/0},
            {remote_sql_pushdown, fun test_remote_sql_pushdown/0},
            {remote_policy_rejection, fun test_remote_policy_rejection/0},
            {explain_and_redaction, fun test_explain_and_redaction/0},
            {budget_enforcement, fun test_budget_enforcement/0},
            {cross_source_left_join, fun() -> test_cross_source_left_join(Tmp) end},
            {lazy_yaml_query, fun() -> test_lazy_yaml_query(Tmp) end},
            {provenance_metadata, fun() -> test_provenance_metadata(Tmp) end},
            {eager_error_not_empty, fun test_eager_error_not_empty/0},
            {native_queries_unchanged, fun test_native_queries_unchanged/0},
            {csv_provider_and_bounds, fun() -> test_csv_provider_and_bounds(Tmp) end},
            {http_json_provider_paginated, fun test_http_json_provider_paginated/0},
            {k8s_api_provider_and_watch, fun() -> test_k8s_api_provider_and_watch(Tmp) end}
        ],
        lists:foreach(fun({Name, Fn}) ->
            Fn(),
            io:format("  ok ~s~n", [Name])
        end, Tests),
        io:format("query_provider: ~B of ~B passed~n", [length(Tests), length(Tests)]),
        halt(0)
    after
        cleanup_dir(Tmp)
    end.

%% --- Fixture setup ---

-spec make_tmp_dir() -> binary().
make_tmp_dir() ->
    Base = ~f"/tmp/kylix_qp_test_{{erlang:unique_integer([positive])}}",
    ok = filelib:ensure_dir(filename:join(Base, "x")),
    Base.

-spec write_fixture(binary(), charlist(), iodata()) -> binary().
write_fixture(Base, Rel, Content) ->
    Path = filename:join(Base, Rel),
    ok = filelib:ensure_dir(Path),
    ok = file:write_file(Path, Content),
    Path.

-spec setup_k8s_fixtures(binary()) -> ok.
setup_k8s_fixtures(Tmp) ->
    write_fixture(Tmp, "manifests/pessoa-api/deployment.yaml", ~f"""
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: pessoa-api
          namespace: pessoa-api
        spec:
          replicas: 3
          template:
            spec:
              containers:
                - name: api
                  image: example/api:1
                  resources:
                    requests:
                      cpu: "500m"
                      memory: "512Mi"
                  readinessProbe:
                    httpGet:
                      path: /health
                      port: 8080
                - name: sidecar
                  image: example/sidecar:1
        ---
        apiVersion: v1
        kind: Service
        metadata:
          name: pessoa-api
          namespace: pessoa-api
        """),
    write_fixture(Tmp, "manifests/discente-api/deployment.yaml", ~f"""
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: discente-api
          namespace: discente-api
        spec:
          replicas: 2
          template:
            spec:
              containers:
                - name: api
                  image: example/discente:1
                  resources:
                    requests:
                      cpu: "250m"
                  readinessProbe:
                    httpGet:
                      path: /ready
                      port: 8080
        """),
    write_fixture(Tmp, "manifests/discente-api/service.yaml", ~f"""
        apiVersion: v1
        kind: Service
        metadata:
          name: discente-api
          namespace: discente-api
        """),
    write_fixture(Tmp, "manifests/publico/deployment.yaml", ~f"""
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: publico
        spec:
          template:
            spec:
              containers:
                - name: web
                  image: example/web:2
        """),
    write_fixture(Tmp, "manifests/publico/ingress.yaml", ~f"""
        apiVersion: networking.k8s.io/v1
        kind: Ingress
        metadata:
          name: publico
        """),
    ok.

%% --- Tests A–G from #181 Section 4 ---

-spec test_k8s_yaml_manifests(binary()) -> ok.
test_k8s_yaml_manifests(Tmp) ->
    setup_k8s_fixtures(Tmp),
    Pattern = filename:join(Tmp, "manifests/**/*.yaml"),
    %% A. Read every Deployment across multi-document YAML
    Deployments = [
        from D in kylix_yaml:files(Pattern)
        where D.kind === "Deployment"
        select D
    ],
    3 = length(Deployments),
    %% B. Project replicas and namespace with defaults
    Summary = [
        from D in kylix_yaml:files(Pattern)
        where D.kind === "Deployment"
        orderby D.metadata.name
        select #{
            name => D.metadata.name,
            namespace => D.metadata?.namespace ?? "default",
            replicas => D.spec?.replicas ?? 1
        }
    ],
    [
        #{name := "discente-api", namespace := "discente-api", replicas := 2},
        #{name := "pessoa-api", namespace := "pessoa-api", replicas := 3},
        #{name := "publico", namespace := "default", replicas := 1}
    ] = Summary,
    %% C. Find containers missing CPU requests (uses preserved "500m" / "512Mi")
    NoCpu = [
        from D in Deployments, C in D.spec.template.spec.containers
        where C?.resources?.requests?.cpu === undefined
        orderby D.metadata.name, C.name
        select #{
            deployment => D.metadata.name,
            container => C.name,
            image => C.image
        }
    ],
    [
        #{deployment := "pessoa-api", container := "sidecar", image := "example/sidecar:1"},
        #{deployment := "publico", container := "web", image := "example/web:2"}
    ] = NoCpu,
    %% Verify resource strings were preserved verbatim
    [#{cpu := "500m", mem := "512Mi"}] = [
        from D in Deployments, C in D.spec.template.spec.containers
        where D.metadata.name === "pessoa-api" andalso C.name === "api"
        select #{cpu => C.resources.requests.cpu, mem => C.resources.requests.memory}
    ],
    %% D. Find containers without readinessProbe
    NoProbe = [
        from D in Deployments, C in D.spec.template.spec.containers
        where C?.readinessProbe === undefined
        orderby D.metadata.name, C.name
        select #{deployment => D.metadata.name, container => C.name}
    ],
    [
        #{deployment := "pessoa-api", container := "sidecar"},
        #{deployment := "publico", container := "web"}
    ] = NoProbe,
    %% E. Group resource kinds
    Kinds = [
        from R in kylix_yaml:files(Pattern)
        groupby R.kind into G
        orderby G.count() desc, G.key() asc
        select #{kind => G.key(), count => G.count()}
    ],
    [
        #{kind := "Deployment", count := 3},
        #{kind := "Service", count := 2},
        #{kind := "Ingress", count := 1}
    ] = Kinds,
    ok.

-spec test_k8s_json_equivalence(binary()) -> ok.
test_k8s_json_equivalence(Tmp) ->
    YamlPath = write_fixture(Tmp, "single/deploy.yaml", ~f"""
        apiVersion: apps/v1
        kind: Deployment
        metadata:
          name: pessoa-api
          namespace: pessoa-api
        spec:
          replicas: 3
        ---
        apiVersion: v1
        kind: Service
        metadata:
          name: pessoa-api
        """),
    JsonPath = write_fixture(Tmp, "single/deploy.json", ~f"""
        [
          {"apiVersion":"apps/v1","kind":"Deployment","metadata":{"name":"pessoa-api","namespace":"pessoa-api"},"spec":{"replicas":3}},
          {"apiVersion":"v1","kind":"Service","metadata":{"name":"pessoa-api"}}
        ]
        """),
    FromYaml = [from D in kylix_yaml:file(YamlPath) where D.kind === "Deployment" select #{name => D.metadata.name, replicas => D.spec.replicas}],
    FromJson = [from D in kylix_json:file(JsonPath) where D.kind === "Deployment" select #{name => D.metadata.name, replicas => D.spec.replicas}],
    FromYaml = FromJson,
    [#{name := "pessoa-api", replicas := 3}] = FromJson,
    ok.

-spec test_glob_deterministic(binary()) -> ok.
test_glob_deterministic(Tmp) ->
    Pattern = filename:join(Tmp, "manifests/**/*.yaml"),
    {ok, First} = kylix_yaml:expand_glob(Pattern, #{}),
    {ok, Second} = kylix_yaml:expand_glob(Pattern, #{}),
    First = Second,
    true = First === lists:sort(First),
    5 = length(First),
    ok.

-spec test_yaml_security_bounds(binary()) -> ok.
test_yaml_security_bounds(Tmp) ->
    %% Duplicate keys in block mapping rejected
    {error, {yaml, 2, _}} = kylix_yaml:decode("a: 1\na: 2\n"),
    %% Duplicate keys in flow mapping rejected
    {error, {yaml, _, _}} = kylix_yaml:decode("x: {a: 1, a: 2}\n"),
    %% Unsafe custom tags rejected
    {error, {yaml, 1, _}} = kylix_yaml:decode("!!python/object:os.system [ls]\n"),
    {error, {yaml, 1, _}} = kylix_yaml:decode("!custom foo\n"),
    %% Oversize input rejected
    {error, {yaml_limit, max_bytes, 10}} = kylix_yaml:decode("key: value1234567890", #{max_bytes => 10}),
    %% Document count limit rejected
    {error, {yaml_limit, max_docs, 1}} = kylix_yaml:decode_all("a: 1\n---\nb: 2\n", #{max_docs => 1}),
    %% Excess nesting depth rejected
    Deep = iolist_to_binary([binary:copy(<<"  ">>, I) ++ ~f"k{{I}}:\n" || I <- lists:seq(0, 10)]),
    {error, {yaml_limit, max_depth, _}} = kylix_yaml:decode(Deep, #{max_depth => 4}),
    %% No atom creation from arbitrary keys
    UniqueKey = ~f"kylix_never_atom_{{erlang:unique_integer([positive])}}",
    {ok, Parsed} = kylix_yaml:decode(~f"{{UniqueKey}}: 42\n"),
    42 = maps:get(UniqueKey, Parsed),
    badarg = try binary_to_existing_atom(UniqueKey) catch error:E -> E end,
    %% File size check before parsing
    BigPath = write_fixture(Tmp, "big.yaml", binary:copy(<<"a: 1\n">>, 100)),
    {error, {yaml_limit, _, max_bytes, 50}} = kylix_yaml:read_all(BigPath, #{max_bytes => 50}),
    ok.

%% --- Custom {list, Rows} provider (no grammar change!) ---

-spec test_custom_list_provider() -> ok.
test_custom_list_provider() ->
    Rows = [
        #{"name" => "api", "active" => true},
        #{"name" => "old", "active" => false},
        #{"name" => "web", "active" => true}
    ],
    Source = kylix_query_provider:source(?MODULE, {inventory, Rows}, #{schema => json, name => "inventory"}),
    Names = [from R in Source where R."active" === true select R."name"],
    ["api", "web"] = Names,
    ok.

%% --- Custom paged stream provider (open/pull/message/close counters) ---

-spec test_custom_paged_provider() -> ok.
test_custom_paged_provider() ->
    Counter = atomics:new(3, []), %% 1=pulls, 2=items, 3=closes
    Source = kylix_query_provider:source(?MODULE, {paged, 100, Counter}, #{schema => json, name => "paged_items"}),
    %% Early take stops demand and closes source exactly once
    {ok, Pipe} = kylix_query_provider:to_pipeline(Source),
    {ok, First3} = kylix_stream:to_list(Pipe ++ [{take, 3}]),
    3 = length(First3),
    1 = atomics:get(Counter, 3),
    %% Only a tiny bounded prefix was pulled (far less than 100)
    true = atomics:get(Counter, 2) < 100,
    ok.

%% --- Mock remote SQL provider (#166 contract on top of #181) ---

-spec test_remote_sql_pushdown() -> ok.
test_remote_sql_pushdown() ->
    %% Parameterized SQL pushdown with hostile value kept strictly bound
    Hostile = "production'; DROP TABLE pods; --",
    SqlSrc = kylix_query_provider:source(?MODULE, {mock_sql, postgres, "pods", #{password => "s3cr3t"}}, #{
        schema => json,
        bounded => finite,
        name => "pods"
    }),
    Ops = [
        {'filter', {eq, "namespace", Hostile}},
        {'project', ["name"]},
        {'limit', 10}
    ],
    {ok, Plan} = kylix_query_provider:plan_query(SqlSrc, Ops, #{params => [Hostile]}),
    {sql, "SELECT name FROM pods WHERE namespace = $1 LIMIT 10", [Hostile]} = Plan.physical,
    [] = Plan.residual,
    %% Partial pushdown safety: limit MUST NOT stay pushed when a residual filter remains!
    MixedOps = [
        {'filter', {eq, "namespace", "prod"}},
        {'filter', {local_only, fun(_) -> true end}},
        {'limit', 5}
    ],
    {ok, MixedPlan} = kylix_query_provider:plan_query(SqlSrc, MixedOps, #{policy => #{allow_local => true}}),
    %% Guard invariant moved limit into residual so it never runs before local filter!
    true = lists:any(fun({'limit', 5}) -> true; (_) -> false end, MixedPlan.residual),
    false = lists:any(fun({'limit', _}) -> true; (_) -> false end, MixedPlan.pushed),
    ok.

-spec test_remote_policy_rejection() -> ok.
test_remote_policy_rejection() ->
    SqlSrc = kylix_query_provider:source(?MODULE, {mock_sql, postgres, "pods", #{}}, #{
        schema => json,
        name => "pods",
        policy => #{allow_local => false}
    }),
    %% Unsupported local predicate on remote source MUST fail, never silently download table
    MixedOps = [{'filter', {local_only, fun(_) -> true end}}],
    {error, {unsupported_plan, ?MODULE, residual_on_remote, _}} =
        kylix_query_provider:plan_query(SqlSrc, MixedOps, #{}),
    ok.

-spec test_explain_and_redaction() -> ok.
test_explain_and_redaction() ->
    Counter = atomics:new(3, []),
    SqlSrc = kylix_query_provider:source(?MODULE, {mock_sql, postgres, "pods", #{
        password => "super-secret",
        api_key => "tok-123",
        connect_counter => Counter
    }}, #{schema => json, name => "pods"}),
    {ok, Explained} = kylix_query_provider:explain(
        SqlSrc,
        [{'filter', {eq, "namespace", "production"}}, {'limit', 10}],
        #{params => ["production"]}
    ),
    %% Explain never executes!
    0 = atomics:get(Counter, 1),
    0 = atomics:get(Counter, 3),
    %% Contains dialect, pushed ops, param types, and never leaks secrets
    true = Explained.contains("postgres"),
    true = Explained.contains("Filter"),
    true = Explained.contains("Limit(10)"),
    true = Explained.contains("bound parameter types: string"),
    false = Explained.contains("super-secret"),
    false = Explained.contains("tok-123"),
    %% Redact helper covers nested maps/tuples/lists
    Redacted = kylix_query_provider:redact(#{auth => #{authorization => "Bearer xyz", ok => 1}, items => [{token, "t"}]}),
    #{auth := #{authorization := "[REDACTED]", ok := 1}} = Redacted,
    ok.

-spec test_budget_enforcement() -> ok.
test_budget_enforcement() ->
    Big = [#{"id" => I} || I <- lists:seq(1, 50)],
    Src = kylix_query_provider:source(?MODULE, {inventory, Big}, #{schema => json}),
    {error, {budget_exceeded, max_rows, 10}} = kylix_query_provider:collect(Src, #{max_rows => 10}),
    {error, {budget_exceeded, max_bytes, 20}} = kylix_query_provider:collect(Src, #{max_bytes => 20}),
    Unbounded = kylix_query_provider:source(?MODULE, {inventory, Big}, #{bounded => unbounded, name => "events"}),
    {error, {unbounded_source, "events"}} = kylix_query_provider:collect(Unbounded, #{max_rows => infinity}),
    ok.

-spec test_cross_source_left_join(binary()) -> ok.
test_cross_source_left_join(Tmp) ->
    Pattern = filename:join(Tmp, "manifests/**/*.yaml"),
    Desired = [from D in kylix_yaml:files(Pattern) where D.kind === "Deployment" select D],
    LiveRows = [
        #{"metadata" => #{"name" => "pessoa-api", "namespace" => "pessoa-api"}, "spec" => #{"replicas" => 3}},
        #{"metadata" => #{"name" => "discente-api", "namespace" => "discente-api"}, "spec" => #{"replicas" => 1}}
    ],
    Live = kylix_query_provider:source(?MODULE, {inventory, LiveRows}, #{schema => json, name => "live_deployments"}),
    Diff = [
        from D in Desired
        left join R in Live
            on D.metadata.name === R."metadata"."name"
            andalso (D.metadata?.namespace ?? "default") === (R?."metadata"?."namespace" ?? "default")
        where (D.spec?.replicas ?? 1) !== R?."spec"?."replicas"
        orderby D.metadata.name
        select #{
            deployment => D.metadata.name,
            desired => D.spec?.replicas ?? 1,
            actual => R?."spec"?."replicas"
        }
    ],
    [
        #{deployment := "discente-api", desired := 2, actual := 1},
        #{deployment := "publico", desired := 1, actual := undefined}
    ] = Diff,
    ok.

-spec test_lazy_yaml_query(binary()) -> ok.
test_lazy_yaml_query(Tmp) ->
    Pattern = filename:join(Tmp, "manifests/**/*.yaml"),
    Stream = lazy from D in kylix_yaml:files(Pattern)
             where D.kind === "Deployment"
             limit 2
             select D.metadata.name,
    {ok, Two} = kylix_stream:to_list(Stream),
    2 = length(Two),
    true = lists:all(fun is_binary/1, Two),
    ok.

-spec test_provenance_metadata(binary()) -> ok.
test_provenance_metadata(Tmp) ->
    Path = write_fixture(Tmp, "prov.yaml", "kind: Service\n---\nkind: Ingress\n"),
    PathBin = unicode:characters_to_binary(Path),
    Rows = [from E in kylix_yaml:file(Path, #{provenance => true}) select E],
    [R1, R2] = Rows,
    #{"kind" := "Service"} = maps:get(doc, R1),
    PathBin = maps:get(path, R1),
    1 = maps:get(index, R1),
    #{"kind" := "Ingress"} = maps:get(doc, R2),
    PathBin = maps:get(path, R2),
    2 = maps:get(index, R2),
    ok.

-spec test_eager_error_not_empty() -> ok.
test_eager_error_not_empty() ->
    Missing = kylix_yaml:file("/tmp/definitely_does_not_exist_kylix_qp.yaml"),
    {query_error, _} = try [from D in Missing select D] catch error:E -> E end,
    ok.

-spec test_native_queries_unchanged() -> ok.
test_native_queries_unchanged() ->
    L = [1, 2, 3, 4, 5],
    [2, 4] = [from X in L where X rem 2 === 0 select X],
    S = #{from X in L where X > 3 select X},
    #{4 := [], 5 := []} = S,
    M = #{from X in [1, 2] select X * 10 by X},
    #{1 := 10, 2 := 20} = M,
    ok.

%% --- CSV provider (#181 Stage E) ---

-spec test_csv_provider_and_bounds(binary()) -> ok.
test_csv_provider_and_bounds(Tmp) ->
    Csv = <<16#EF, 16#BB, 16#BF,
            "name,namespace,replicas,note\r\n"
            "pessoa-api,pessoa-api,3,\"line1\nline2, \"\"quoted\"\"\"\r\n"
            "discente-api,discente-api,2,ok\r\n"
            "publico,,1,plain\r\n">>,
    Path = write_fixture(Tmp, "csv/pods.csv", Csv),
    %% String preservation (parse_numbers => false by default) + #152 binary-key dot access
    Rows = [from R in kylix_csv:file(Path) where R.replicas === "3" select R],
    [#{<<"name">> := "pessoa-api", <<"replicas">> := "3", <<"note">> := "line1\nline2, \"quoted\""}] = Rows,
    %% Numeric coercion option + lazy stream
    NumRows = [from R in kylix_csv:file(Path, #{parse_numbers => true})
               where R.replicas >= 2
               orderby R.name
               select #{name => R.name, replicas => R.replicas}],
    [#{name := "discente-api", replicas := 2}, #{name := "pessoa-api", replicas := 3}] = NumRows,
    Lazy = lazy from R in kylix_csv:file(Path, #{parse_numbers => true})
           where R.replicas >= 2
           limit 1
           select R.name,
    {ok, ["pessoa-api"]} = kylix_stream:to_list(Lazy),
    %% Provenance wrapper without overwriting fields
    [P1 | _] = [from E in kylix_csv:file(Path, #{provenance => true}) select E],
    1 = maps:get(index, P1),
    #{"name" := "pessoa-api"} = maps:get(row, P1),
    %% No atom creation from CSV headers
    UniqueHdr = ~f"kylix_csv_hdr_{{os:getpid()}}_{{erlang:unique_integer([positive])}}",
    {ok, [#{UniqueHdr := "v"}]} = kylix_csv:decode(~f"{{UniqueHdr}}\nv\n"),
    badarg = try binary_to_existing_atom(UniqueHdr) catch error:E -> E end,
    %% Bounds & malformed quotes
    {error, {csv_limit, max_bytes, 5}} = kylix_csv:decode("a,b\n1,2\n", #{max_bytes => 5}),
    {error, {csv_limit, max_rows, 2}} = kylix_csv:decode("a\n1\n2\n3\n", #{max_rows => 2}),
    {error, {csv, 1, _}} = kylix_csv:decode("\"unterminated"),
    ok.

%% --- HTTP JSON provider (#181 Stage E, local loopback server) ---

-spec test_http_json_provider_paginated() -> ok.
test_http_json_provider_paginated() ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(LSock),
    Base = ~f"http://127.0.0.1:{{Port}}",
    Server = spawn_link(fun() -> fake_http_loop(LSock, Base) end),
    try
        %% Paginated endpoint using Link: rel="next" and items_path => <<"items">>
        Src = kylix_http_query:json(~f"{{Base}}/page1", #{items_path => <<"items">>}),
        Active = [from R in Src where R.active === true orderby R.name select R.name],
        ["api", "web"] = Active,
        %% Non-2xx fails explicitly, never returning []
        ErrSrc = kylix_http_query:json(~f"{{Base}}/fail"),
        {query_error, {http_status, 503, _}} =
            try [from R in ErrSrc select R] catch error:E1 -> E1 end,
        %% Direct get_json returns explicit http_status
        {error, {http_status, 503, _}} = kylix_http_query:get_json(~f"{{Base}}/fail"),
        %% Remote policy rejection when allow_local => false
        Strict = kylix_http_query:json(~f"{{Base}}/page1", #{policy => #{allow_local => false}}),
        {error, {unsupported_plan, kylix_http_query, residual_on_remote, _}} =
            kylix_query_provider:plan_query(Strict, [{'filter', {eq, "active", true}}], #{}),
        %% Secret redaction in URLs and headers
        "http://[REDACTED]@127.0.0.1/x" = kylix_http_query:redact_url("http://u:secret@127.0.0.1/x"),
        [{<<"Authorization">>, <<"[REDACTED]">>}, {<<"Accept">>, <<"application/json">>}] =
            kylix_http_query:redact_headers([{"Authorization", "Bearer topsecret"}, {"Accept", "application/json"}]),
        %% max_pages bound enforced
        Capped = kylix_http_query:json(~f"{{Base}}/page1", #{items_path => <<"items">>, max_pages => 1}),
        {ok, CPipe} = kylix_query_provider:to_pipeline(Capped),
        {error, {http_limit, _, max_pages, 1}} = kylix_stream:to_list(CPipe),
        %% Explain never leaks credentials or executes HTTP
        {ok, Ex} = kylix_query_provider:explain(
            kylix_http_query:json(~f"http://admin:pw@127.0.0.1:{{Port}}/fail"),
            [{'filter', {eq, "active", true}}], #{}),
        true = Ex.contains("http_json"),
        false = Ex.contains("pw"),
        ok
    after
        unlink(Server),
        exit(Server, kill),
        _ = gen_tcp:close(LSock)
    end.

-spec fake_http_loop(gen_tcp:socket(), binary()) -> ok.
fake_http_loop(LSock, Base) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            spawn(fun() -> serve_fake_http(Sock, Base) end),
            fake_http_loop(LSock, Base);
        {error, _} -> ok
    end.

-spec serve_fake_http(gen_tcp:socket(), binary()) -> ok.
serve_fake_http(Sock, Base) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Req} ->
            Path = case binary:split(Req, <<" ">>) of
                [_, Rest | _] -> hd(binary:split(Rest, <<" ">>));
                _ -> <<"/">>
            end,
            Resp = case Path of
                <<"/page1">> ->
                    Body = <<"{\"items\":[{\"name\":\"api\",\"active\":true},{\"name\":\"old\",\"active\":false}]}">>,
                    Link = ~f"Link: <{{Base}}/page2>; rel=\"next\"\r\n",
                    http_resp("200 OK", Link, Body);
                <<"/page2">> ->
                    Body = <<"{\"items\":[{\"name\":\"web\",\"active\":true}]}">>,
                    http_resp("200 OK", "", Body);
                <<"/fail">> ->
                    http_resp("503 Service Unavailable", "", <<"down">>);
                _ ->
                    http_resp("404 Not Found", "", <<"not found">>)
            end,
            _ = gen_tcp:send(Sock, Resp),
            _ = gen_tcp:close(Sock);
        {error, _} ->
            _ = gen_tcp:close(Sock)
    end.

-spec http_resp(charlist(), iodata(), binary()) -> iodata().
http_resp(Status, ExtraHeaders, Body) ->
    [<<"HTTP/1.1 ">>, Status, <<"\r\nContent-Type: application/json\r\nContent-Length: ">>,
     integer_to_binary(byte_size(Body)), <<"\r\nConnection: close\r\n">>, ExtraHeaders, <<"\r\n">>, Body].

%% --- Kubernetes API & Watch provider (#181 Stages F–G, loopback fake API server) ---

-spec test_k8s_api_provider_and_watch(binary()) -> ok.
test_k8s_api_provider_and_watch(Tmp) ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}, {reuseaddr, true}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(LSock),
    Base = ~f"http://127.0.0.1:{{Port}}",
    Server = spawn_link(fun() -> fake_k8s_loop(LSock) end),
    try
        Conn = kylix_k8s_query:connect(Base, #{token => "k8s-super-secret", page_size => 1}),
        %% Token redacted in inspect/explain
        #{token := <<"[REDACTED]">>} = kylix_k8s_query:redact_conn(Conn),
        {ok, Ex} = kylix_query_provider:explain(
            kylix_k8s_query:pods(Conn),
            [{'filter', {'label_selector', "app=api"}}, {'filter', {'local_pred', 1}}], #{}),
        true = Ex.contains("kubernetes"),
        false = Ex.contains("k8s-super-secret"),
        %% Paginated pods with continue token (page_size=1, 2 pages total)
        Pods = [from P in kylix_k8s_query:pods(Conn)
                where P.status.phase !== "Running"
                select #{name => P.metadata.name, status => P.status.phase}],
        [#{name := "worker-bad", status := "Pending"}] = Pods,
        %% Selector pushdown splits label_selector from residual filter
        {ok, Plan} = kylix_query_provider:plan_query(
            kylix_k8s_query:pods(Conn),
            [{'filter', {'label_selector', "app=api"}}, {'filter', {'local_only', true}}], #{}),
        [{'filter', {'label_selector', "app=api"}}] = Plan.pushed,
        [{'filter', {'local_only', true}}] = Plan.residual,
        %% Remote policy rejects residual when allow_local => false
        Strict = kylix_k8s_query:pods(Conn, #{policy => #{allow_local => false}}),
        {error, {unsupported_plan, kylix_k8s_query, residual_on_remote, _}} =
            kylix_query_provider:plan_query(Strict, [{'filter', {'local_only', true}}], #{}),
        %% Cross-source YAML vs live Deployment left join
        YamlPath = write_fixture(Tmp, "k8s_live/desired.yaml", ~f"""
            apiVersion: apps/v1
            kind: Deployment
            metadata:
              name: pessoa-api
              namespace: pessoa-api
            spec:
              replicas: 3
            ---
            apiVersion: apps/v1
            kind: Deployment
            metadata:
              name: missing-api
              namespace: default
            spec:
              replicas: 2
            """),
        Desired = [from D in kylix_yaml:file(YamlPath) where D.kind === "Deployment" select D],
        Live = kylix_k8s_query:deployments(Conn),
        Diff = [from D in Desired
                left join R in Live
                    on D.metadata.name === R.metadata.name
                where (D.spec?.replicas ?? 1) !== R?.spec?.replicas
                orderby D.metadata.name
                select #{name => D.metadata.name, desired => D.spec.replicas, actual => R?.spec?.replicas}],
        [
            #{name := "missing-api", desired := 2, actual := undefined},
            #{name := "pessoa-api", desired := 3, actual := 1}
        ] = Diff,
        %% 410 Gone continue token expired reported explicitly
        {query_error, {k8s_continue_expired, _}} =
            try [from X in kylix_k8s_query:resource(Conn, "expired") select X] catch error:E -> E end,
        %% Unbounded watch refuses eager collection
        {query_error, {unbounded_source, <<"k8s:watch:pods">>}} =
            try [from E in kylix_k8s_query:watch(Conn, pods) select E] catch error:E2 -> E2 end,
        %% Watch works cleanly with lazy from + limit
        Events = lazy from E in kylix_k8s_query:watch(Conn, pods, #{max_pages => 1})
                 where E.type === "MODIFIED"
                 limit 1
                 select #{pod => E.object.metadata.name, status => E.object.status.phase},
        {ok, [#{pod := "api-1", status := "Running"}]} = kylix_stream:to_list(Events),
        ok
    after
        unlink(Server),
        exit(Server, kill),
        _ = gen_tcp:close(LSock)
    end.

-spec fake_k8s_loop(gen_tcp:socket()) -> ok.
fake_k8s_loop(LSock) ->
    case gen_tcp:accept(LSock) of
        {ok, Sock} ->
            spawn(fun() -> serve_fake_k8s(Sock) end),
            fake_k8s_loop(LSock);
        {error, _} -> ok
    end.

-spec serve_fake_k8s(gen_tcp:socket()) -> ok.
serve_fake_k8s(Sock) ->
    case gen_tcp:recv(Sock, 0, 5000) of
        {ok, Req} ->
            Target = case binary:split(Req, <<" ">>) of
                [_, Rest | _] -> hd(binary:split(Rest, <<" ">>));
                _ -> <<"/">>
            end,
            Resp = case Target of
                <<"/api/v1/pods?limit=1&continue=tok2">> ->
                    http_resp("200 OK", "",
                        <<"{\"metadata\":{},\"items\":[{\"metadata\":{\"name\":\"worker-bad\"},\"status\":{\"phase\":\"Pending\"}}]}">>);
                <<"/api/v1/pods?watch=true", _/binary>> ->
                    Ndjson = <<"{\"type\":\"ADDED\",\"object\":{\"metadata\":{\"name\":\"api-1\",\"resourceVersion\":\"10\"},\"status\":{\"phase\":\"Pending\"}}}\n"
                               "{\"type\":\"MODIFIED\",\"object\":{\"metadata\":{\"name\":\"api-1\",\"resourceVersion\":\"11\"},\"status\":{\"phase\":\"Running\"}}}\n">>,
                    http_resp("200 OK", "", Ndjson);
                <<"/api/v1/pods", _/binary>> ->
                    http_resp("200 OK", "",
                        <<"{\"metadata\":{\"continue\":\"tok2\"},\"items\":[{\"metadata\":{\"name\":\"api-ok\"},\"status\":{\"phase\":\"Running\"}}]}">>);
                <<"/apis/apps/v1/deployments", _/binary>> ->
                    http_resp("200 OK", "",
                        <<"{\"metadata\":{},\"items\":[{\"metadata\":{\"name\":\"pessoa-api\",\"namespace\":\"pessoa-api\"},\"spec\":{\"replicas\":1}}]}">>);
                <<"/api/v1/expired", _/binary>> ->
                    http_resp("410 Gone", "", <<"{\"kind\":\"Status\",\"code\":410}">>);
                _ ->
                    http_resp("404 Not Found", "", <<"not found">>)
            end,
            _ = gen_tcp:send(Sock, Resp),
            _ = gen_tcp:close(Sock);
        {error, _} ->
            _ = gen_tcp:close(Sock)
    end.

%% --- Provider & stream callback implementations ---

-spec describe(map(), kylix_query_provider:context()) -> {ok, kylix_query_provider:schema()} | {error, atom() | tuple()}.
describe(Src, _Ctx) ->
    case kylix_query_provider:args_of(Src) of
        {mock_sql, Dialect, Table, _Creds} ->
            {ok, #{
                name => Table,
                schema => json,
                bounded => finite,
                replayable => replayable,
                ordering => unordered,
                estimated_cardinality => unknown,
                remote => true,
                dialect => Dialect
            }};
        _ ->
            {ok, #{
                name => Src.name,
                schema => json,
                bounded => finite,
                replayable => replayable,
                ordering => ordered,
                estimated_cardinality => unknown,
                remote => false,
                dialect => none
            }}
    end.

-spec capabilities(map()) -> kylix_query_provider:capabilities().
capabilities(#{remote := true}) ->
    (kylix_query_provider:default_capabilities())#{filter => true, project => true, limit => true};
capabilities(_) ->
    kylix_query_provider:default_capabilities().

-spec plan(map(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) -> {ok, kylix_query_provider:plan_result()} | {error, atom() | tuple()}.
plan(Src, Ops, _Ctx) ->
    case kylix_query_provider:args_of(Src) of
        {mock_sql, _Dialect, Table, _Creds} ->
            {Filters, Rest1} = lists:partition(fun({'filter', _}) -> true; (_) -> false end, Ops),
            {PushF, ResF} = kylix_query_provider:split_filter(Filters, fun
                ({'filter', {eq, _, _}}) -> true;
                (_) -> false
            end),
            {Projs, Rest2} = lists:partition(fun({'project', _}) -> true; (_) -> false end, Rest1),
            {Limits, Rest3} = lists:partition(fun({'limit', _}) -> true; (_) -> false end, Rest2),
            Cols = case Projs of [{'project', Cs} | _] -> iolist_to_binary(lists:join(", ", Cs)); [] -> "*" end,
            {WhereSql, Params} = case PushF of
                [] -> {"", []};
                _ ->
                    {Parts, Vals} = lists:unzip([{~f"{{Col}} = ${{I}}", Val} || {I, {'filter', {eq, Col, Val}}} <- lists:enumerate(PushF)]),
                    {" WHERE " ++ iolist_to_binary(lists:join(" AND ", Parts)), Vals}
            end,
            LimitSql = case Limits of [{'limit', N} | _] -> ~f" LIMIT {{N}}"; [] -> "" end,
            Sql = ~f"SELECT {{Cols}} FROM {{Table}}{{WhereSql}}{{LimitSql}}",
            Residual = ResF ++ Rest3,
            %% Intentionally omit guard in mock to verify planner enforces limit-before-filter safety!
            {ok, {sql, Sql, Params}, Residual, #{ordered => false, distinct => false, bounded => Limits !== []}};
        _ ->
            {ok, Src, Ops, #{ordered => true, distinct => false, bounded => true}}
    end.

-spec execute(kylix_query_provider:physical_plan(), [atom() | number() | binary() | boolean()], kylix_query_provider:context()) -> {ok, kylix_stream:pipeline()} | {error, atom() | tuple()}.
execute(Src, _Bound, _Ctx) ->
    case kylix_query_provider:args_of(Src) of
        {inventory, Rows} -> {ok, [{list, Rows}]};
        {paged, Total, Counter} -> {ok, [{?MODULE, {Total, Counter}}]};
        _ -> {error, not_executable}
    end.

-spec open({non_neg_integer(), atom()}) -> {ok, {pos_integer(), non_neg_integer(), atom()}}.
open({Total, Counter}) ->
    {ok, {1, Total, Counter}}.

-spec pull({pos_integer(), non_neg_integer(), atom()}) -> done | {items, [map()], {pos_integer(), non_neg_integer(), atom()}}.
pull({Next, Total, _Counter}) when Next > Total ->
    done;
pull({Next, Total, Counter}) ->
    atomics:add(Counter, 1, 1),
    atomics:add(Counter, 2, 1),
    {items, [#{"id" => Next}], {Next + 1, Total, Counter}}.

-spec message(atom() | tuple(), {pos_integer(), non_neg_integer(), atom()}) -> ignore.
message(_, _) -> ignore.

-spec close({pos_integer(), non_neg_integer(), atom()}) -> ok.
close({_Next, _Total, Counter}) ->
    atomics:add(Counter, 3, 1),
    ok.

-spec cleanup_dir(binary() | charlist()) -> ok.
cleanup_dir(Dir) ->
    case file:list_dir(Dir) of
        {ok, Entries} ->
            lists:foreach(fun(E) ->
                Full = filename:join(Dir, E),
                case filelib:is_dir(Full) of
                    true -> cleanup_dir(Full);
                    false -> _ = file:delete(Full)
                end
            end, Entries),
            _ = file:del_dir(Dir);
        _ -> ok
    end.
