%% Read-only Kubernetes API Query & Watch Provider (RFC #181 Stages F–G).
%%
%% Implements both `kylix_query_provider` and `kylix_stream` behaviours on top of
%% `kylix_http_query` and OTP `inets`/`httpc` + `ssl` (zero external dependencies,
%% zero `kubectl` subprocesses).
%%
%% Features:
%% - `connect/1,2`: builds an immutable connection handle (no network I/O).
%% - `pods/1,2`, `deployments/1,2`, `services/1,2`, `resource/2,3`: typed finite list
%%   source descriptors with `continue` token pagination (distinct from logical `limit`).
%% - `watch/2,3`: `unbounded`, `one_shot` event source descriptor for `lazy from`
%%   (refuses eager collection without an explicit bound).
%% - Conservative selector pushdown (`{label_selector, Sel}`, `{field_selector, Sel}`)
%%   with URL encoding; rejects residual local ops when `allow_local => false`.
%% - Redacts bearer tokens and URL credentials in errors and `explain/3`.
-module(kylix_k8s_query).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).

-export([
    connect/1, connect/2,
    resource/2, resource/3,
    pods/1, pods/2,
    deployments/1, deployments/2,
    services/1, services/2,
    watch/2, watch/3,
    build_url/3, redact_conn/1,
    %% kylix_query_provider callbacks
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks
    open/1, pull/1, message/2, close/1
]).

-export_type([conn/0, resource_spec/0]).

-type conn() :: #{
    '__type__' := 'kylix_k8s_conn',
    server := binary(),
    namespace => binary() | 'all',
    token => binary(),
    timeout => pos_integer(),
    max_bytes => pos_integer(),
    max_pages => pos_integer(),
    page_size => pos_integer(),
    policy => kylix_query_provider:policy()
}.

-type resource_spec() :: #{
    api_path := binary(),
    plural := binary(),
    namespaced := boolean()
}.

-define(DEFAULT_TIMEOUT, 10000).
-define(DEFAULT_MAX_BYTES, 16777216).
-define(DEFAULT_MAX_PAGES, 100).
-define(DEFAULT_PAGE_SIZE, 500).

%% --- Connection handle (no I/O, secrets redacted on display) ---

-spec connect(binary() | charlist()) -> conn().
connect(Server) -> connect(Server, #{}).

-spec connect(binary() | charlist(), map()) -> conn().
connect(Server, Opts) when is_map(Opts) ->
    Srv = strip_trailing_slash(to_bin(Server)),
    Base = #{
        '__type__' => 'kylix_k8s_conn',
        server => Srv,
        namespace => Opts?.namespace ?? 'all',
        timeout => Opts?.timeout ?? ?DEFAULT_TIMEOUT,
        max_bytes => Opts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
        max_pages => Opts?.max_pages ?? ?DEFAULT_MAX_PAGES,
        page_size => Opts?.page_size ?? ?DEFAULT_PAGE_SIZE,
        policy => Opts?.policy ?? #{}
    },
    case Opts?.token ?? none of
        none -> Base;
        Tok -> Base#{token => to_bin(Tok)}
    end.

-spec redact_conn(conn()) -> map().
redact_conn(Conn) when is_map(Conn) ->
    C1 = Conn#{server => kylix_http_query:redact_url(Conn.server)},
    case maps:is_key(token, C1) of
        true -> C1#{token => <<"[REDACTED]">>};
        false -> C1
    end.

%% --- Resource descriptors ---

-spec pods(conn()) -> kylix_query_provider:source_descriptor().
pods(Conn) -> resource(Conn, pods, #{}).
-spec pods(conn(), map()) -> kylix_query_provider:source_descriptor().
pods(Conn, Opts) -> resource(Conn, pods, Opts).

-spec deployments(conn()) -> kylix_query_provider:source_descriptor().
deployments(Conn) -> resource(Conn, deployments, #{}).
-spec deployments(conn(), map()) -> kylix_query_provider:source_descriptor().
deployments(Conn, Opts) -> resource(Conn, deployments, Opts).

-spec services(conn()) -> kylix_query_provider:source_descriptor().
services(Conn) -> resource(Conn, services, #{}).
-spec services(conn(), map()) -> kylix_query_provider:source_descriptor().
services(Conn, Opts) -> resource(Conn, services, Opts).

-spec resource(conn(), atom() | binary() | resource_spec()) -> kylix_query_provider:source_descriptor().
resource(Conn, Kind) -> resource(Conn, Kind, #{}).

-spec resource(conn(), atom() | binary() | resource_spec(), map()) -> kylix_query_provider:source_descriptor().
resource(Conn, Kind, Opts) when is_map(Conn), is_map(Opts) ->
    Spec = resolve_resource(Kind),
    Ns = Opts?.namespace ?? (Conn?.namespace ?? 'all'),
    LabelSel = Opts?.label_selector ?? none,
    FieldSel = Opts?.field_selector ?? none,
    Name = ~f"k8s:{{Spec.plural}}",
    kylix_query_provider:source(?MODULE, {list, Conn, Spec, Ns, LabelSel, FieldSel, Opts}, #{
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => unknown,
        policy => maps:merge(Conn?.policy ?? #{}, Opts?.policy ?? #{}),
        name => Name
    }).

-spec watch(conn(), atom() | binary() | resource_spec()) -> kylix_query_provider:source_descriptor().
watch(Conn, Kind) -> watch(Conn, Kind, #{}).

-spec watch(conn(), atom() | binary() | resource_spec(), map()) -> kylix_query_provider:source_descriptor().
watch(Conn, Kind, Opts) when is_map(Conn), is_map(Opts) ->
    Spec = resolve_resource(Kind),
    Ns = Opts?.namespace ?? (Conn?.namespace ?? 'all'),
    Name = ~f"k8s:watch:{{Spec.plural}}",
    kylix_query_provider:source(?MODULE, {watch, Conn, Spec, Ns, Opts}, #{
        schema => json,
        bounded => unbounded,
        replayable => one_shot,
        ordering => ordered,
        policy => maps:merge(Conn?.policy ?? #{}, Opts?.policy ?? #{}),
        name => Name
    }).

-spec resolve_resource(atom() | binary() | #{api_path := binary(), plural := binary(), namespaced := boolean()}) -> #{api_path := binary(), plural := binary(), namespaced := boolean()}.
resolve_resource(pods) -> #{api_path => <<"/api/v1">>, plural => <<"pods">>, namespaced => true};
resolve_resource(services) -> #{api_path => <<"/api/v1">>, plural => <<"services">>, namespaced => true};
resolve_resource(configmaps) -> #{api_path => <<"/api/v1">>, plural => <<"configmaps">>, namespaced => true};
resolve_resource(nodes) -> #{api_path => <<"/api/v1">>, plural => <<"nodes">>, namespaced => false};
resolve_resource(namespaces) -> #{api_path => <<"/api/v1">>, plural => <<"namespaces">>, namespaced => false};
resolve_resource(events) -> #{api_path => <<"/api/v1">>, plural => <<"events">>, namespaced => true};
resolve_resource(deployments) -> #{api_path => <<"/apis/apps/v1">>, plural => <<"deployments">>, namespaced => true};
resolve_resource(replicasets) -> #{api_path => <<"/apis/apps/v1">>, plural => <<"replicasets">>, namespaced => true};
resolve_resource(statefulsets) -> #{api_path => <<"/apis/apps/v1">>, plural => <<"statefulsets">>, namespaced => true};
resolve_resource(ingresses) -> #{api_path => <<"/apis/networking.k8s.io/v1">>, plural => <<"ingresses">>, namespaced => true};
resolve_resource(#{api_path := _, plural := _, namespaced := _} = Spec) -> Spec;
resolve_resource(Bin) when is_binary(Bin) ->
    case Bin of
        <<"pods">> -> resolve_resource(pods);
        <<"services">> -> resolve_resource(services);
        <<"configmaps">> -> resolve_resource(configmaps);
        <<"nodes">> -> resolve_resource(nodes);
        <<"namespaces">> -> resolve_resource(namespaces);
        <<"events">> -> resolve_resource(events);
        <<"deployments">> -> resolve_resource(deployments);
        <<"replicasets">> -> resolve_resource(replicasets);
        <<"statefulsets">> -> resolve_resource(statefulsets);
        <<"ingresses">> -> resolve_resource(ingresses);
        _ -> #{api_path => <<"/api/v1">>, plural => Bin, namespaced => true}
    end.

%% --- kylix_query_provider callbacks ---

-spec describe(kylix_query_provider:source_descriptor(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:source_metadata()}.
describe(Src, _Context) ->
    IsWatch = case kylix_query_provider:args_of(Src) of {watch, _, _, _, _} -> true; _ -> false end,
    {ok, #{
        name => Src.name,
        schema => json,
        bounded => IsWatch ? unbounded : finite,
        replayable => IsWatch ? one_shot : replayable,
        ordering => IsWatch ? ordered : unknown,
        estimated_cardinality => unknown,
        remote => true,
        dialect => kubernetes
    }}.

-spec capabilities(kylix_query_provider:source_metadata()) -> kylix_query_provider:capabilities().
capabilities(_Meta) ->
    (kylix_query_provider:default_capabilities())#{filter => true}.

-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:physical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}.
plan(Src, LogicalOps, _Context) ->
    case kylix_query_provider:args_of(Src) of
        {list, Conn, Spec, Ns, LSel0, FSel0, Opts} ->
            {Filters, Rest} = lists:partition(fun({'filter', _}) -> true; (_) -> false end, LogicalOps),
            {PushedF, ResF} = kylix_query_provider:split_filter(Filters, fun
                ({'filter', {'label_selector', _}}) -> true;
                ({'filter', {'field_selector', _}}) -> true;
                (_) -> false
            end),
            LSel = merge_selector(LSel0, [to_bin(S) || {'filter', {'label_selector', S}} <- PushedF]),
            FSel = merge_selector(FSel0, [to_bin(S) || {'filter', {'field_selector', S}} <- PushedF]),
            Phys = {list, Conn, Spec, Ns, LSel, FSel, Opts},
            {ok, Phys, ResF ++ Rest, #{ordered => false, distinct => false, bounded => true}};
        WatchArgs ->
            {ok, WatchArgs, LogicalOps, #{ordered => true, distinct => false, bounded => false}}
    end.

-type k8s_param() :: atom() | number() | binary() | charlist() | boolean() | [k8s_param()] | map().
-spec execute(kylix_query_provider:physical_plan(), [k8s_param()], kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()}.
execute(#{'__type__' := kylix_query_source} = Src, _Bound, _Ctx) ->
    {ok, [{?MODULE, kylix_query_provider:args_of(Src)}]};
execute(Phys, _Bound, _Ctx) ->
    {ok, [{?MODULE, Phys}]}.

%% --- kylix_stream callbacks (continue-token pagination + watch events) ---

-record state {
    mode: 'list' | 'watch' = 'list',
    conn: map = #{},
    spec: map = #{},
    namespace: term = 'all',
    label_sel: term = none,
    field_sel: term = none,
    continue_tok: binary | none | done = none,
    resource_version: binary | none = none,
    pending: [term] = [],
    pages: non_neg_integer = 0,
    max_pages: pos_integer = 100,
    opts: map = #{}
}.

-spec open(map() | tuple()) -> {ok, #state{}}.
open({list, Conn, Spec, Ns, LSel, FSel, Opts}) ->
    {ok, #state{
        mode = 'list',
        conn = Conn,
        spec = Spec,
        namespace = Ns,
        label_sel = LSel,
        field_sel = FSel,
        continue_tok = none,
        max_pages = Opts?.max_pages ?? (Conn?.max_pages ?? ?DEFAULT_MAX_PAGES),
        opts = Opts
    }};
open({watch, Conn, Spec, Ns, Opts}) ->
    {ok, #state{
        mode = 'watch',
        conn = Conn,
        spec = Spec,
        namespace = Ns,
        resource_version = Opts?.resource_version ?? none,
        max_pages = Opts?.max_pages ?? (Conn?.max_pages ?? ?DEFAULT_MAX_PAGES),
        opts = Opts
    }}.

-spec pull(#state{}) -> kylix_stream:answer().
pull(#state{pending = [Item | Rest]} = S) ->
    {items, [Item], S#state{pending = Rest}};
pull(#state{mode = 'list', continue_tok = done}) ->
    done;
pull(#state{mode = 'list', pages = Pages, max_pages = MaxPages}) when Pages >= MaxPages ->
    {error, {k8s_limit, max_pages, MaxPages}};
pull(#state{mode = 'list', conn = Conn, spec = Spec, namespace = Ns, label_sel = LSel,
            field_sel = FSel, continue_tok = Cont, pages = Pages, opts = Opts} = S) ->
    PageSize = Opts?.page_size ?? (Conn?.page_size ?? ?DEFAULT_PAGE_SIZE),
    Params = [
        {"limit", integer_to_binary(PageSize)}
        | [{"labelSelector", LSel} || LSel !== none]
          ++ [{"fieldSelector", FSel} || FSel !== none]
          ++ [{"continue", Cont} || is_binary(Cont), Cont !== <<>>]
    ],
    Url = build_url(Conn, Spec, #{namespace => Ns, params => Params}),
    HttpOpts = build_http_opts(Conn, Opts),
    case kylix_http_query:get_json(Url, HttpOpts) of
        {ok, Body, _Headers} ->
            Items = Body?."items" ?? [],
            NextCont = case Body?."metadata"?."continue" ?? none of
                C when is_binary(C), byte_size(C) > 0 -> C;
                _ -> done
            end,
            case Items of
                [] -> pull(S#state{continue_tok = NextCont, pages = Pages + 1});
                [First | Tail] ->
                    {items, [First], S#state{continue_tok = NextCont, pending = Tail, pages = Pages + 1}}
            end;
        {error, {http_status, 410, SafeUrl}} ->
            {error, {k8s_continue_expired, SafeUrl}};
        {error, Reason} ->
            {error, Reason}
    end;
pull(#state{mode = 'watch', pages = Pages, max_pages = MaxPages}) when Pages >= MaxPages ->
    done;
pull(#state{mode = 'watch', conn = Conn, spec = Spec, namespace = Ns,
            resource_version = RV, pages = Pages, opts = Opts} = S) ->
    Params = [{"watch", "true"}]
             ++ [{"resourceVersion", RV} || is_binary(RV), RV !== <<>>]
             ++ [{"labelSelector", Opts.label_selector} || maps:is_key(label_selector, Opts)],
    Url = build_url(Conn, Spec, #{namespace => Ns, params => Params}),
    HttpOpts = build_http_opts(Conn, Opts),
    case fetch_watch_ndjson(Url, HttpOpts) of
        {ok, Events} ->
            NextRV = latest_rv(Events, RV),
            case Events of
                [] -> done;
                [First | Tail] ->
                    {items, [First], S#state{resource_version = NextRV, pending = Tail, pages = Pages + 1}}
            end;
        {error, Reason} ->
            {error, Reason}
    end.

-spec message(k8s_param() | tuple(), #state{}) -> ignore.
message(_, _) -> ignore.

-spec close(#state{}) -> ok.
close(_) -> ok.

%% --- URL & HTTP helpers ---

-spec build_url(conn(), resource_spec(), map()) -> binary().
build_url(Conn, Spec, Opts) ->
    Base = Conn.server,
    ApiPath = Spec.api_path,
    Plural = Spec.plural,
    Ns = Opts?.namespace ?? 'all',
    Path = case {Spec.namespaced, Ns} of
        {true, N} when is_binary(N), byte_size(N) > 0 ->
            ~f"{{Base}}{{ApiPath}}/namespaces/{{N}}/{{Plural}}";
        _ ->
            ~f"{{Base}}{{ApiPath}}/{{Plural}}"
    end,
    Params = Opts?.params ?? [],
    case Params of
        [] -> Path;
        _ ->
            Query = iolist_to_binary(lists:join(<<"&">>, [~f"{{K}}={{url_encode(V)}}" || {K, V} <- Params])),
            ~f"{{Path}}?{{Query}}"
    end.

-spec build_http_opts(map(), map()) -> #{headers := [{binary(), binary()}], timeout := pos_integer(), max_bytes := pos_integer()}.
build_http_opts(Conn, Opts) ->
    Headers0 = Opts?.headers ?? [],
    Headers = case Conn?.token ?? none of
        none -> Headers0;
        Tok -> [{<<"Authorization">>, ~f"Bearer {{Tok}}"} | Headers0]
    end,
    #{
        headers => Headers,
        timeout => Opts?.timeout ?? (Conn?.timeout ?? ?DEFAULT_TIMEOUT),
        max_bytes => Opts?.max_bytes ?? (Conn?.max_bytes ?? ?DEFAULT_MAX_BYTES)
    }.

-spec fetch_watch_ndjson(binary(), map()) -> {ok, [map()]} | {error, {atom(), binary() | atom(), integer() | binary() | string()} | {atom(), binary(), atom(), pos_integer()}}.
fetch_watch_ndjson(Url, HttpOpts) ->
    _ = application:ensure_all_started(ssl),
    _ = application:ensure_all_started(inets),
    SafeUrl = kylix_http_query:redact_url(Url),
    Timeout = HttpOpts?.timeout ?? ?DEFAULT_TIMEOUT,
    MaxBytes = HttpOpts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
    ReqHeaders = [{to_charlist(K), to_charlist(V)} || {K, V} <- (HttpOpts?.headers ?? [])],
    Request = {to_charlist(Url), ReqHeaders},
    case httpc:request(get, Request, [{timeout, Timeout}, {connect_timeout, Timeout}], [{body_format, binary}]) of
        {ok, {{_, Status, _}, _RespHeaders, Body}} when Status >= 200, Status =< 299 ->
            case byte_size(Body) > MaxBytes of
                true -> {error, {k8s_limit, SafeUrl, max_bytes, MaxBytes}};
                false -> decode_ndjson(Body, [])
            end;
        {ok, {{_, Status, _}, _RespHeaders, _Body}} ->
            {error, {http_status, Status, SafeUrl}};
        {error, Reason} ->
            {error, {http_error, SafeUrl, kylix_query_provider:redact(Reason)}}
    end.

-spec decode_ndjson(binary(), [map()]) -> {ok, [map()]} | {error, {k8s_watch_decode, atom() | tuple()}}.
decode_ndjson(Body, Acc) ->
    Lines = [L.trim() || L <- binary:split(Body, <<"\n">>, [global]), L.trim() !== <<>>],
    parse_ndjson_lines(Lines, Acc).

-spec parse_ndjson_lines([binary()], [map()]) -> {ok, [map()]} | {error, {k8s_watch_decode, atom() | tuple()}}.
parse_ndjson_lines([], Acc) -> {ok, lists:reverse(Acc)};
parse_ndjson_lines([Line | Rest], Acc) ->
    case kylix_json:decode(Line) of
        {ok, Event} -> parse_ndjson_lines(Rest, [Event | Acc]);
        {error, Reason} -> {error, {k8s_watch_decode, Reason}}
    end.

-spec latest_rv([map()], binary() | none) -> binary() | none.
latest_rv([], Default) -> Default;
latest_rv([E | Rest], Default) ->
    RV = case E?."object"?."metadata"?."resourceVersion" ?? none of
        B when is_binary(B), byte_size(B) > 0 -> B;
        _ -> Default
    end,
    latest_rv(Rest, RV).

-spec merge_selector(binary() | none, [binary()]) -> binary() | none.
merge_selector(none, []) -> none;
merge_selector(Base, []) -> Base;
merge_selector(none, List) -> iolist_to_binary(lists:join(<<",">>, List));
merge_selector(Base, List) -> iolist_to_binary(lists:join(<<",">>, [to_bin(Base) | List])).

-spec url_encode(binary()) -> binary().
url_encode(Bin) when is_binary(Bin) ->
    iolist_to_binary([encode_byte(C) || <<C>> <= Bin]).

-spec encode_byte(byte()) -> byte() | iodata().
encode_byte(C) when (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z); (C >= $0 andalso C =< $9);
                    C === $-; C === $_; C === $.; C === $~ -> C;
encode_byte(C) ->
    io_lib:format("%~2.16.0B", [C]).

-spec strip_trailing_slash(binary()) -> binary().
strip_trailing_slash(B) ->
    S = byte_size(B),
    (S > 0 andalso binary:at(B, S - 1) === $/) ? binary:part(B, 0, S - 1) : B.

-spec to_bin(binary() | charlist()) -> binary().
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).

-spec to_charlist(binary() | charlist()) -> charlist().
to_charlist(L) when is_list(L) -> L;
to_charlist(B) when is_binary(B) -> unicode:characters_to_list(B).
