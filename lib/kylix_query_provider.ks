%% Common contract, logical IR, capability-aware planner, and bounded execution
%% for Kylix Query Providers (RFC #181, coordinated with #166, #155, #178).
%%
%% A provider turns a typed source descriptor into a physical plan backed by
%% `kylix_stream:pipeline()`. Adding a new source never requires extending the
%% Kylix Query grammar.
-module(kylix_query_provider).

-export([
    source/2, source/3, is_source/1,
    provider_of/1, args_of/1, schema_of/1, policy_of/1,
    default_policy/0, default_capabilities/0,
    plan_query/3, explain/3,
    to_pipeline/1, to_pipeline/4,
    collect/1, collect/2, fold/3, fold/4,
    split_filter/2, redact/1,
    format_error/1
]).

-export_type([
    source_descriptor/0, source_metadata/0, capabilities/0,
    logical_op/0, logical_plan/0, physical_plan/0, guarantees/0,
    policy/0, context/0, schema/0, boundedness/0, replayability/0,
    planned/0
]).

-enum boundedness { finite, unbounded, unknown }.
-enum replayability { replayable, one_shot, unknown }.

-type schema :: json | map | list | binary | string | atom | integer | tuple | 'dynamic' | {'record', atom} | {'tuple', [schema]}.

-type policy :: #{
    allow_local => boolean,
    max_rows => non_neg_integer | 'infinity',
    max_bytes => non_neg_integer | 'infinity',
    'timeout' => non_neg_integer | 'infinity'
}.

-type query_val() :: binary() | number() | boolean() | atom() | list() | map() | tuple() | function() | pid() | reference().
-type query_error() :: atom() | binary() | tuple() | map() | list().
-type expr() :: query_val().

-type context :: #{
    policy => policy,
    params => #{atom | pos_integer => query_val} | [query_val],
    conn => pid | port | reference | map | tuple | atom,
    meta => map
}.

-type source_descriptor :: #{
    '__type__' := 'kylix_query_source',
    provider := module,
    args := query_val,
    schema := schema,
    bounded := boundedness,
    replayable := replayability,
    ordering := 'unordered' | 'ordered' | 'unknown',
    policy := policy,
    name := binary | atom
}.

-type source_metadata :: #{
    name => binary | atom,
    schema => schema,
    bounded => boundedness,
    replayable => replayability,
    ordering => 'unordered' | 'ordered' | 'unknown',
    estimated_cardinality => non_neg_integer | 'unknown',
    remote => boolean,
    dialect => atom | none,
    details => map
}.

-type capabilities :: #{
    filter => boolean,
    project => boolean,
    flat_map => boolean,
    join => boolean,
    group => boolean,
    having => boolean,
    sort => boolean,
    distinct => boolean,
    offset => boolean,
    limit => boolean,
    set_op => boolean,
    pushdown_limit_after_filter => boolean
}.

-enum join_kind { inner, left, right, full, cross }.
-enum equality_kind { strict, loose }.
-enum set_op_kind { union, union_all, intersect, intersect_all, except, except_all }.

-type logical_op ::
    {'scan', expr, schema}
    | {'filter', expr}
    | {'project', expr}
    | {'flat_map', expr}
    | {'join', join_kind, expr, expr}
    | {'group', expr, expr}
    | {'having', expr}
    | {'sort', expr}
    | {'distinct', equality_kind}
    | {'offset', non_neg_integer}
    | {'limit', non_neg_integer}
    | {'set_op', set_op_kind, expr, expr}.

-type logical_plan :: [logical_op].
-type physical_plan :: query_val.

-type guarantees :: #{
    ordered => boolean,
    distinct => boolean,
    bounded => boolean
}.

-type planned :: #{
    provider := module,
    source := source_descriptor,
    metadata := source_metadata,
    capabilities := capabilities,
    physical := physical_plan,
    pushed := logical_plan,
    residual := logical_plan,
    guarantees := guarantees,
    params := [query_val]
}.

%% --- Behaviour callbacks (planning separated from execution) ---

-callback describe(Source :: source_descriptor(), Context :: context()) ->
    {ok, source_metadata()} | {error, query_error()}.

-callback capabilities(Metadata :: source_metadata()) -> capabilities().

-callback plan(Source :: source_descriptor(), LogicalSubplan :: logical_plan(), Context :: context()) ->
    {ok, physical_plan(), Residual :: logical_plan(), guarantees()}
    | {'unsupported', query_error()}
    | {error, query_error()}.

-callback execute(PhysicalPlan :: physical_plan(), BoundParameters :: [query_val()], Context :: context()) ->
    {ok, kylix_stream:pipeline()} | {error, query_error()}.

-optional_callbacks([describe/2, capabilities/1, plan/3]).

%% --- Source descriptor constructors & accessors ---

-spec default_policy() -> policy().
default_policy() ->
    #{
        allow_local => true,
        max_rows => 100000,
        max_bytes => 67108864,
        timeout => 30000
    }.

-spec default_capabilities() -> capabilities().
default_capabilities() ->
    #{
        filter => false,
        project => false,
        flat_map => false,
        join => false,
        group => false,
        having => false,
        sort => false,
        distinct => false,
        offset => false,
        limit => false,
        set_op => false,
        pushdown_limit_after_filter => false
    }.

-spec source(module(), Args) -> source_descriptor() when Args :: term().
source(Provider, Args) ->
    source(Provider, Args, #{}).

-spec source(module(), Args, map()) -> source_descriptor() when Args :: term().
source(Provider, Args, Opts) when is_atom(Provider), is_map(Opts) ->
    BasePol = default_policy(),
    UserPol = Opts?.policy ?? #{},
    #{
        '__type__' => kylix_query_source,
        provider => Provider,
        args => Args,
        schema => Opts?.schema ?? dynamic,
        bounded => Opts?.bounded ?? finite,
        replayable => Opts?.replayable ?? replayable,
        ordering => Opts?.ordering ?? unknown,
        policy => maps:merge(BasePol, UserPol),
        name => Opts?.name ?? atom_to_binary(Provider)
    }.

-spec is_source(V) -> boolean() when V :: term().
is_source(#{'__type__' := kylix_query_source, provider := P}) when is_atom(P) -> true;
is_source(_) -> false.

-spec provider_of(source_descriptor()) -> module().
provider_of(#{'__type__' := kylix_query_source, provider := P}) -> P.

-spec args_of(source_descriptor()) -> query_val().
args_of(#{'__type__' := kylix_query_source, args := A}) -> A.

-spec schema_of(source_descriptor()) -> schema().
schema_of(#{'__type__' := kylix_query_source, schema := S}) -> S.

-spec policy_of(source_descriptor()) -> policy().
policy_of(#{'__type__' := kylix_query_source, policy := Pol}) -> Pol.

%% --- Capability-aware planner ---

-spec plan_query(source_descriptor(), logical_plan(), context()) -> {ok, planned()} | {error, query_error()}.
plan_query(#{'__type__' := kylix_query_source, provider := Mod} = Src, LogicalOps, Context0) ->
    Policy = maps:merge(policy_of(Src), Context0?.policy ?? #{}),
    Context = Context0#{policy => Policy},
    with_metadata(Mod, Src, Context, fun(Meta) ->
        Caps = provider_caps(Mod, Meta),
        Params = Context?.params ?? [],
        ParamList = is_list(Params) ? Params : [],
        {Pushed, Residual, Guarantees, Physical} =
            plan_with_provider(Mod, Src, Meta, Caps, LogicalOps, Context),
        validate_plan_safety(Meta, Pushed, Residual, Policy) ?
            {ok, #{
                provider => Mod,
                source => Src,
                metadata => Meta,
                capabilities => Caps,
                physical => Physical,
                pushed => Pushed,
                residual => Residual,
                guarantees => Guarantees,
                params => ParamList
            }}
        : {error, {unsupported_plan, Mod, residual_on_remote, Residual}}
    end).

-spec with_metadata(module(), source_descriptor(), context(), fun((source_metadata()) -> Res)) -> Res | {error, query_error()} when Res :: term().
with_metadata(Mod, Src, Context, Fun) ->
    _ = code:ensure_loaded(Mod),
    MetaRes = case erlang:function_exported(Mod, describe, 2) of
        true -> Mod:describe(Src, Context);
        false ->
            {ok, #{
                name => Src.name,
                schema => Src.schema,
                bounded => Src.bounded,
                replayable => Src.replayable,
                ordering => Src.ordering,
                estimated_cardinality => unknown,
                remote => false,
                dialect => none
            }}
    end,
    case MetaRes of
        {ok, Meta} -> Fun(Meta);
        {error, Reason} -> {error, {provider_describe_error, Mod, Reason}}
    end.

-spec provider_caps(module(), source_metadata()) -> capabilities().
provider_caps(Mod, Meta) ->
    case erlang:function_exported(Mod, capabilities, 1) of
        true -> maps:merge(default_capabilities(), Mod:capabilities(Meta));
        false -> default_capabilities()
    end.

-spec plan_with_provider(module(), source_descriptor(), source_metadata(), capabilities(), logical_plan(), context()) ->
    {logical_plan(), logical_plan(), guarantees(), physical_plan()}.
plan_with_provider(Mod, Src, Meta, Caps, LogicalOps, Context) ->
    case erlang:function_exported(Mod, plan, 3) of
        true ->
            case Mod:plan(Src, LogicalOps, Context) of
                {ok, Physical, Residual0, Guarantees0} ->
                    %% Never allow a remote limit to stay pushed before a residual filter
                    {SafeResidual, SafePushed, SafeG} =
                        guard_limit_before_filter(LogicalOps, Residual0, Guarantees0),
                    {SafePushed, SafeResidual, SafeG, Physical};
                {unsupported, Reason} ->
                    case (Meta?.remote ?? false) andalso not (Context.policy?.allow_local ?? true) of
                        true -> throw({query_error, {unsupported_plan, Mod, Reason}});
                        false ->
                            {[], LogicalOps, #{ordered => false, distinct => false, bounded => Src.bounded === finite},
                             {scan, Src, Caps}}
                    end;
                {error, Reason} ->
                    throw({query_error, {provider_plan_error, Mod, Reason}})
            end;
        false ->
            {[], LogicalOps, #{ordered => false, distinct => false, bounded => Src.bounded === finite},
             {scan, Src, Caps}}
    end.

%% Conservative safety invariant (#181 §7.3):
%% If a residual filter remains, any limit that followed it must stay local (not pushed ahead).
-spec guard_limit_before_filter(logical_plan(), logical_plan(), guarantees()) ->
    {logical_plan(), logical_plan(), guarantees()}.
guard_limit_before_filter(LogicalOps, Residual, Guarantees) ->
    HasResidualFilter = lists:any(fun({filter, _}) -> true; (_) -> false end, Residual),
    HasResidualLimit = lists:any(fun({limit, _}) -> true; (_) -> false end, Residual),
    Pushed = [Op || Op <- LogicalOps, not lists:member(Op, Residual)],
    HasPushedLimit = lists:any(fun({limit, _}) -> true; (_) -> false end, Pushed),
    case HasResidualFilter andalso HasPushedLimit andalso not HasResidualLimit of
        true ->
            PushedNoLimit = [Op || Op <- Pushed, element(1, Op) !== limit],
            MovedLimits = [Op || Op <- Pushed, element(1, Op) === limit],
            {Residual ++ MovedLimits, PushedNoLimit, Guarantees#{bounded => false}};
        false ->
            {Residual, Pushed, Guarantees}
    end.

-spec validate_plan_safety(source_metadata(), logical_plan(), logical_plan(), policy()) -> boolean().
validate_plan_safety(Meta, _Pushed, Residual, Policy) ->
    IsRemote = Meta?.remote ?? false,
    AllowLocal = Policy?.allow_local ?? true,
    not (IsRemote andalso Residual !== [] andalso not AllowLocal).

%% Split a conjunction list `[P1, P2, ...]` into `{Pushed, Residual}` using `IsSupported`.
%% Never splits an OR expression (callers pass top-level conjuncts).
-spec split_filter([P], fun((P) -> boolean())) -> {[P], [P]} when P :: term().
split_filter(Conjuncts, IsSupported) when is_list(Conjuncts), is_function(IsSupported, 1) ->
    lists:partition(IsSupported, Conjuncts).

%% --- Explain (zero execution, secrets redacted) ---

-spec explain(source_descriptor(), logical_plan(), context()) -> {ok, binary()} | {error, query_error()}.
explain(Src, LogicalOps, Context) ->
    try plan_query(Src, LogicalOps, Context) of
        {ok, Plan} ->
            Meta = Plan.metadata,
            Name = Meta?.name ?? Src.name,
            Dialect = case Meta?.dialect ?? none of
                none -> <<"">>;
                D -> ~f" ({{atom_to_binary(D)}})"
            end,
            PushedTxt = format_ops(Plan.pushed),
            ResTxt = format_ops(Plan.residual),
            ParamTypes = format_param_types(Plan.params),
            RemoteTag = (Meta?.remote ?? false) ? <<"remote">> : <<"local">>,
            Text = ~f"""
                Scan {{Name}}{{Dialect}} [{{RemoteTag}}]
                  provider: {{atom_to_binary(Plan.provider)}}
                  schema: {{format_schema(Meta?.schema ?? Src.schema)}}
                  pushed: {{PushedTxt}}
                  residual: {{ResTxt}}
                  bound parameter types: {{ParamTypes}}
                """,
            {ok, Text};
        {error, Reason} ->
            {error, redact(Reason)}
    catch
        throw:{query_error, Reason} -> {error, redact(Reason)}
    end.

-spec format_ops(logical_plan()) -> binary().
format_ops([]) -> <<"none">>;
format_ops(Ops) ->
    iolist_to_binary(lists:join(<<", ">>, [format_op(Op) || Op <- Ops])).

-spec format_op(logical_op()) -> binary().
format_op({scan, Id, _}) -> ~f"Scan({{format_term_safe(Id)}})";
format_op({filter, Pred}) -> ~f"Filter({{format_term_safe(Pred)}})";
format_op({project, Exprs}) -> ~f"Project({{format_term_safe(Exprs)}})";
format_op({flat_map, _}) -> <<"FlatMap">>;
format_op({join, Kind, _, _}) -> ~f"Join({{atom_to_binary(Kind)}})";
format_op({group, Keys, _}) -> ~f"Group({{format_term_safe(Keys)}})";
format_op({having, Pred}) -> ~f"Having({{format_term_safe(Pred)}})";
format_op({sort, Keys}) -> ~f"Sort({{format_term_safe(Keys)}})";
format_op({distinct, Eq}) -> ~f"Distinct({{atom_to_binary(Eq)}})";
format_op({offset, N}) -> ~f"Offset({{N}})";
format_op({limit, N}) -> ~f"Limit({{N}})";
format_op({set_op, Kind, _, _}) -> ~f"SetOp({{atom_to_binary(Kind)}})".

-spec format_schema(schema()) -> binary().
format_schema(S) when is_atom(S) -> atom_to_binary(S);
format_schema(S) -> iolist_to_binary(io_lib:format("~0tp", [S])).

-spec format_param_types([query_val()]) -> binary().
format_param_types([]) -> <<"none">>;
format_param_types(Ps) ->
    iolist_to_binary(lists:join(<<", ">>, [type_name(P) || P <- Ps])).

-spec type_name(V) -> binary() when V :: term().
type_name(V) when is_binary(V) -> <<"string">>;
type_name(V) when is_integer(V) -> <<"integer">>;
type_name(V) when is_float(V) -> <<"float">>;
type_name(V) when is_boolean(V) -> <<"boolean">>;
type_name(V) when is_atom(V) -> <<"atom">>;
type_name(V) when is_list(V) -> <<"list">>;
type_name(V) when is_map(V) -> <<"map">>;
type_name(V) when is_tuple(V) -> <<"tuple">>;
type_name(_) -> <<"term">>.

-spec format_term_safe(V) -> binary() when V :: term().
format_term_safe(T) ->
    iolist_to_binary(io_lib:format("~0tp", [redact(T)])).

-spec redact(T) -> T when T :: term().
redact(M) when is_map(M) ->
    maps:map(fun(K, V) ->
        is_secret_key(K) ? <<"[REDACTED]">> : redact(V)
    end, M);
redact(L) when is_list(L) ->
    [redact(X) || X <- L];
redact(T) when is_tuple(T) ->
    list_to_tuple([redact(X) || X <- tuple_to_list(T)]);
redact(V) -> V.

-spec is_secret_key(K) -> boolean() when K :: term().
is_secret_key(K) when is_atom(K) -> is_secret_key(atom_to_binary(K));
is_secret_key(K) when is_binary(K) ->
    L = string:lowercase(K),
    lists:any(fun(Sub) -> binary:match(L, Sub) !== nomatch end,
        [<<"password">>, <<"passwd">>, <<"secret">>, <<"token">>, <<"authorization">>, <<"api_key">>, <<"apikey">>]);
is_secret_key(_) -> false.

%% --- Execution (backed by kylix_stream) ---

-spec to_pipeline(source_descriptor() | kylix_stream:pipeline() | list()) ->
    {ok, kylix_stream:pipeline()} | {error, query_error()}.
to_pipeline(#{'__type__' := kylix_query_source} = Src) ->
    to_pipeline(Src, [], [], #{});
to_pipeline(L) when is_list(L) ->
    case L of
        [{Tag, _} | _] when Tag in [file, follow, list, every, tcp, merge, shared] -> {ok, L};
        [{Tag, _, _} | _] when Tag in [unfold, program, inbox] -> {ok, L};
        [{Tag, _, _, _} | _] when Tag in [tcp, retry] -> {ok, L};
        [H | _] when is_tuple(H), tuple_size(H) === 2, is_atom(element(1, H)) -> {ok, L};
        _ -> {ok, [{list, L}]}
    end;
to_pipeline(Other) ->
    {error, {invalid_query_source, Other}}.

-spec to_pipeline(source_descriptor(), logical_plan(), [query_val()], context()) ->
    {ok, kylix_stream:pipeline()} | {error, query_error()}.
to_pipeline(#{'__type__' := kylix_query_source, provider := Mod} = Src, LogicalOps, BoundParams, Context) ->
    try plan_query(Src, LogicalOps, Context#{params => BoundParams}) of
        {ok, Plan} ->
            ExecRes = case Plan.physical of
                {scan, _, _} -> Mod:execute(Src, BoundParams, Context);
                Phys -> Mod:execute(Phys, BoundParams, Context)
            end,
            case ExecRes of
                {ok, Pipeline} -> {ok, apply_residuals(Pipeline, Plan.residual)};
                {error, Reason} -> {error, {provider_execute_error, Mod, Reason}}
            end;
        {error, _} = Err -> Err
    catch
        throw:{query_error, Reason} -> {error, redact(Reason)}
    end.

-spec apply_residuals(kylix_stream:pipeline(), logical_plan()) -> kylix_stream:pipeline().
apply_residuals(Pipeline, []) -> Pipeline;
apply_residuals(Pipeline, Residuals) ->
    Steps = lists:flatmap(fun
        ({filter, Pred}) when is_function(Pred, 1) -> [{filter, Pred}];
        ({project, Fn}) when is_function(Fn, 1) -> [{map, Fn}];
        ({flat_map, Fn}) when is_function(Fn, 1) -> [{expand, Fn}];
        ({offset, N}) when is_integer(N), N >= 0 -> [{drop, N}];
        ({limit, N}) when is_integer(N), N >= 0 -> [{take, N}];
        (_) -> []
    end, Residuals),
    Pipeline ++ Steps.

-spec collect(source_descriptor() | kylix_stream:pipeline() | list()) -> {ok, [query_val()]} | {error, query_error()}.
collect(Src) ->
    case is_source(Src) andalso Src.bounded === unbounded of
        true -> {error, {unbounded_source, Src.name}};
        false ->
            Pol = is_source(Src) ? policy_of(Src) : default_policy(),
            collect(Src, Pol)
    end.

-spec collect(source_descriptor() | kylix_stream:pipeline() | list(), policy()) -> {ok, [query_val()]} | {error, query_error()}.
collect(Src, Policy0) ->
    Policy = maps:merge(default_policy(), Policy0),
    MaxRows = Policy?.max_rows ?? infinity,
    MaxBytes = Policy?.max_bytes ?? infinity,
    ExplicitBound = case Policy0 of #{max_rows := N} when is_integer(N), N >= 0 -> true; _ -> false end,
    case is_source(Src) andalso Src.bounded === unbounded andalso (not ExplicitBound orelse MaxRows === infinity) of
        true -> {error, {unbounded_source, Src.name}};
        false ->
            case to_pipeline(Src) of
                {ok, Pipeline} ->
                    collect_bounded(Pipeline, MaxRows, MaxBytes);
                {error, _} = Err -> Err
            end
    end.

-spec collect_bounded(kylix_stream:pipeline(), non_neg_integer() | infinity, non_neg_integer() | infinity) ->
    {ok, [query_val()]} | {error, query_error()}.
collect_bounded(Pipeline, MaxRows, MaxBytes) ->
    try
        kylix_stream:fold(Pipeline, fun(Item, {Rows, Bytes, Acc}) ->
            NextRows = Rows + 1,
            NextBytes = Bytes + byte_estimate(Item),
            case MaxRows !== infinity andalso NextRows > MaxRows of
                true -> throw({query_limit_exceeded, max_rows, MaxRows});
                false -> ok
            end,
            case MaxBytes !== infinity andalso NextBytes > MaxBytes of
                true -> throw({query_limit_exceeded, max_bytes, MaxBytes});
                false -> ok
            end,
            {NextRows, NextBytes, [Item | Acc]}
        end, {0, 0, []})
    of
        {ok, {_, _, Rev}} -> {ok, lists:reverse(Rev)};
        {error, Reason} -> {error, redact(Reason)}
    catch
        throw:{query_limit_exceeded, Kind, Limit} ->
            {error, {budget_exceeded, Kind, Limit}}
    end.

-spec byte_estimate(V) -> non_neg_integer() when V :: term().
byte_estimate(B) when is_binary(B) -> byte_size(B);
byte_estimate(T) -> erlang:external_size(T).

-spec fold(source_descriptor() | kylix_stream:pipeline() | list(), fun((Item, Acc) -> Acc), Acc) ->
    {ok, Acc} | {error, query_error()} when Item :: term(), Acc :: term().
fold(Src, Fun, Acc) ->
    fold(Src, Fun, Acc, #{}).

-spec fold(source_descriptor() | kylix_stream:pipeline() | list(), fun((Item, Acc) -> Acc), Acc, map()) ->
    {ok, Acc} | {error, query_error()} when Item :: term(), Acc :: term().
fold(Src, Fun, Acc, Opts) ->
    case to_pipeline(Src) of
        {ok, Pipeline} -> kylix_stream:fold(Pipeline, Fun, Acc, Opts);
        {error, _} = Err -> Err
    end.

-spec format_error(query_error()) -> binary().
format_error({budget_exceeded, Kind, Limit}) ->
    ~f"query budget exceeded: {{atom_to_binary(Kind)}} = {{Limit}}";
format_error({unbounded_source, Name}) ->
    ~f"cannot eagerly collect unbounded query source {{format_term_safe(Name)}}; use lazy from or an explicit limit";
format_error({unsupported_plan, Mod, Reason, Residual}) ->
    ~f"unsupported remote plan for {{atom_to_binary(Mod)}} ({{format_term_safe(Reason)}}): residual {{format_ops(Residual)}}";
format_error({provider_describe_error, Mod, Reason}) ->
    ~f"query provider {{atom_to_binary(Mod)}} describe failed: {{format_term_safe(Reason)}}";
format_error({provider_plan_error, Mod, Reason}) ->
    ~f"query provider {{atom_to_binary(Mod)}} plan failed: {{format_term_safe(Reason)}}";
format_error({provider_execute_error, Mod, Reason}) ->
    ~f"query provider {{atom_to_binary(Mod)}} execute failed: {{format_term_safe(Reason)}}";
format_error(Other) ->
    ~f"query error: {{format_term_safe(Other)}}".
