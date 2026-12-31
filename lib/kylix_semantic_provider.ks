%%%-------------------------------------------------------------------
%%% Kylix Semantic Query Provider (#191)
%%% Official kylix_query_provider implementation exposing read-only,
%%% finite, replayable sources over a kylix_semantic snapshot.
%%%
%%% open/1,2 gives the sources by name, for a query to read them as fields:
%%%   {ok, Project} = kylix_semantic_provider:open("."),
%%%   [from F in Project.functions where F.spec_status === missing select F.id].
%%% search/2 is for who asks from outside, with data and not with code: the command line and the MCP server.
%%%-------------------------------------------------------------------
-module(kylix_semantic_provider).
-behaviour(kylix_query_provider).

-export([
    open/1, open/2, sources/1, source/2, search/2, page/3,
    describe/2, capabilities/1, plan/3, execute/3,
    query/3
]).
-export_type([source_kind/0, filter_spec/0, project/0, request/0, page/0]).

-enum source_kind { modules, functions, types, references, calls, dependencies, routes, policies, security, contexts, stores, sessions, sqls, tests, diagnostics }.
-type filter_val() :: binary() | integer() | atom() | boolean() | [atom() | binary()].
-type row() :: #{atom() => filter_val()}.
-type project() :: #{snapshot := kylix_semantic:project_snapshot(), source_kind() => kylix_query_provider:source_descriptor()}.
%% From outside: the names are texts, and none of them becomes an atom.
-type json_val() :: binary() | integer() | float() | boolean() | null | [json_val()] | #{binary() => json_val()}.
-type request() :: #{binary() => json_val()}.
-type page() :: #{binary() => json_val()}.

-define(MAX_ROWS, 200).
-type filter_spec() :: #{atom() => filter_val()}.

-spec open(string() | erlang:string()) -> {ok, project()} | {error, kylix_semantic:semantic_error()}.
open(Root) -> open(Root, #{}).

-spec open(string() | erlang:string(), kylix_semantic:project_options()) -> {ok, project()} | {error, kylix_semantic:semantic_error()}.
open(Root, Options) ->
    case kylix_semantic:project(Root, Options) of
        {ok, Snapshot} -> {ok, sources(Snapshot)};
        {error, _} = Error -> Error
    end.

-spec sources(kylix_semantic:project_snapshot()) -> project().
sources(Snapshot) ->
    maps:merge(#{snapshot => Snapshot}, #{Kind => source(Snapshot, Kind) || Kind <- kinds()}).

-spec kinds() -> [source_kind()].
kinds() -> [modules, functions, types, references, calls, dependencies, routes, policies, security, contexts, stores, sessions, sqls, tests, diagnostics].

-spec source(kylix_semantic:project_snapshot(), source_kind()) -> kylix_query_provider:source_descriptor().
source(Snapshot, Kind) ->
    kylix_query_provider:source(?MODULE, #{snapshot => Snapshot, kind => Kind}, #{
        schema => map,
        bounded => finite,
        replayable => replayable,
        ordering => unordered,
        name => atom_to_binary(Kind)
    }).

-spec describe(kylix_query_provider:source_descriptor(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:source_metadata()} | {error, atom()}.
describe(Desc, _Ctx) ->
    Args = kylix_query_provider:args_of(Desc),
    Kind = maps:get(kind, Args),
    Snap = maps:get(snapshot, Args),
    Rows = extract_rows(Snap, Kind),
    {ok, #{
        name => atom_to_binary(Kind),
        schema => map,
        bounded => finite,
        replayable => replayable,
        ordering => unordered,
        estimated_cardinality => length(Rows),
        remote => false,
        dialect => none,
        details => #{snapshot_id => unicode:characters_to_binary(Snap.snapshot_id)}
    }}.

-spec capabilities(kylix_query_provider:source_metadata()) -> kylix_query_provider:capabilities().
capabilities(_Meta) ->
    (kylix_query_provider:default_capabilities())#{
        filter => true,
        project => true,
        limit => true,
        offset => true
    }.

%% What compares a field with a value, {eq, Field, Value}, is done here, and the module of a function by its index. A condition
%% written in a query is a fun, that only the residual can execute.
-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, #{source := kylix_query_provider:source_descriptor(), ops := kylix_query_provider:logical_plan()},
         kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}.
plan(Desc, LogicalOps, _Ctx) ->
    {Here, Residual} = lists:splitwith(fun({filter, {eq, K, _}}) -> is_atom(K); (_) -> false end, LogicalOps),
    {ok, #{source => Desc, ops => Here}, Residual, #{ordered => false, distinct => false, bounded => true}}.

-spec execute(#{source := kylix_query_provider:source_descriptor(), ops := kylix_query_provider:logical_plan()},
              [binary() | number() | boolean() | atom()],
              kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()} | {error, atom()}.
execute(#{source := Desc} = Plan, _Params, _Ctx) ->
    #{snapshot := Snapshot, kind := Kind} = kylix_query_provider:args_of(Desc),
    Wanted = #{K => V || {filter, {eq, K, V}} <- maps:get(ops, Plan, [])},
    {ok, [{list, query(Snapshot, Kind, Wanted)}]}.

-spec query(kylix_semantic:project_snapshot(), source_kind(), filter_spec()) -> [row()].
query(Snapshot, Kind, Filters) ->
    Rows = extract_rows(narrowed(Snapshot, Kind, Filters), Kind),
    [from R in Rows where matches_all(R, Filters) select R].

%% The functions and types of a module are together in the order of their keys, and the others do not need to become rows.
-spec narrowed(kylix_semantic:project_snapshot(), source_kind(), filter_spec()) -> kylix_semantic:project_snapshot().
narrowed(Snapshot, functions, #{module := M}) -> Snapshot#{functions := #{K => F || {Mod, _, _} = K := F <- Snapshot.functions, Mod === M}};
narrowed(Snapshot, types, #{module := M}) -> Snapshot#{types := #{K => T || {Mod, _, _} = K := T <- Snapshot.types, Mod === M}};
narrowed(Snapshot, Kind, #{caller_module := M}) when Kind === calls; Kind === references ->
    Snapshot#{references := [R || #{source := {Mod, _, _}} = R <- Snapshot.references, Mod === M]};
narrowed(Snapshot, _, _) -> Snapshot.

%% A request as #{"source" => "functions", "where" => [#{"field" => "module", "op" => "eq", "value" => "knote_web"}],
%% "select" => ["name"], "order_by" => "name", "limit" => 50, "cursor" => ...}. There is no code in it, and the operations
%% are only these: eq, ne, contains, starts_with, gt and lt.
-spec search(kylix_semantic:project_snapshot(), request()) -> {ok, page()} | {error, #{binary() => json_val()}}.
search(Snapshot, Request) ->
    SnapId = unicode:characters_to_binary(Snapshot.snapshot_id),
    maybe
        {ok, Kind} ?= named(maps:get("source", Request, none), kinds(), "source"),
        Fields = fields(Kind),
        {ok, Tests} ?= conditions(maps:get("where", Request, []), Fields),
        {ok, Select} ?= names(maps:get("select", Request, []), Fields),
        {ok, Order} ?= names(case maps:get("order_by", Request, []) of L when is_list(L) -> L; One -> [One] end, Fields),
        Found = [R || R <- extract_rows(Snapshot, Kind), lists:all(T -> T(R), Tests)],
        Sorted = Order === [] ? Found : lists:sort((A, B) -> [maps:get(K, A, none) || K <- Order] =< [maps:get(K, B, none) || K <- Order], Found),
        {ok, Rows, Next} ?= page(Sorted, Snapshot, Request),
        {ok, #{
            "schema_version" => 1,
            "snapshot_id" => SnapId,
            "source" => atom_to_binary(Kind),
            "total" => length(Sorted),
            "rows" => [#{atom_to_binary(K) => to_json(V) || K := V <- R, Select === [] orelse K in Select} || R <- Rows],
            "next_cursor" => Next,
            "completeness" => atom_to_binary(Snapshot.completeness)
        }}
    end.

%% The rows of a page by the "limit" and the "cursor" of a request, and the cursor of the next one, or null.
-spec page([T], kylix_semantic:project_snapshot(), request()) -> {ok, [T], binary() | null} | {error, #{binary() => json_val()}} when T :: term().
page(All, Snapshot, Request) ->
    SnapId = unicode:characters_to_binary(Snapshot.snapshot_id),
    maybe
        {ok, Limit} ?= limit(maps:get("limit", Request, 50)),
        {ok, From} ?= offset(maps:get("cursor", Request, none), SnapId),
        Rows = lists:sublist(lists:nthtail(min(From, length(All)), All), Limit),
        Next = From + length(Rows),
        {ok, Rows, Next < length(All) ? cursor(SnapId, Next) : null}
    end.

%% The page after this one, of the same snapshot. If the project changed, the cursor is of a list that is no more.
-spec cursor(binary(), non_neg_integer()) -> binary().
cursor(SnapId, Next) -> ~f"{{SnapId}}:{{Next}}".

-spec offset(json_val() | none, binary()) -> {ok, non_neg_integer()} | {error, #{binary() => json_val()}}.
offset(none, _) -> {ok, 0};
offset(null, _) -> {ok, 0};
offset(Cursor, SnapId) when is_binary(Cursor) ->
    case binary:split(Cursor, ":") of
        [SnapId, N] -> try {ok, max(0, binary_to_integer(N))} catch error:badarg -> wrong("invalid_cursor", Cursor) end;
        [_, _] -> wrong("stale_cursor", Cursor);
        _ -> wrong("invalid_cursor", Cursor)
    end;
offset(Other, _) -> wrong("invalid_cursor", Other).

-spec limit(json_val()) -> {ok, pos_integer()} | {error, #{binary() => json_val()}}.
limit(N) when is_integer(N), N >= 1, N =< ?MAX_ROWS -> {ok, N};
limit(Other) -> wrong("invalid_limit", Other).

-spec wrong(binary(), json_val()) -> {error, #{binary() => json_val()}}.
wrong(What, Value) -> {error, #{"error" => What, "value" => Value}}.

%% The atom that has this name, of the ones that may be.
-spec named(json_val() | none, [atom()], binary()) -> {ok, atom()} | {error, #{binary() => json_val()}}.
named(Name, Known, What) ->
    case [K || K <- Known, atom_to_binary(K) === Name] of
        [K] -> {ok, K};
        [] -> {error, #{"error" => ~f"unknown_{{What}}", "value" => Name === none ? null : Name, "known" => [atom_to_binary(K) || K <- Known]}}
    end.

-spec names(json_val(), [atom()]) -> {ok, [atom()]} | {error, #{binary() => json_val()}}.
names(Names, Known) when is_list(Names) ->
    lists:foldr(fun
        (Name, {ok, Acc}) -> case named(Name, Known, "field") of {ok, K} -> {ok, [K | Acc]}; Error -> Error end;
        (_, Error) -> Error
    end, {ok, []}, Names);
names(Other, _) -> wrong("invalid_fields", Other).

-spec conditions(json_val(), [atom()]) -> {ok, [fun((row()) -> boolean())]} | {error, #{binary() => json_val()}}.
conditions(Where, Fields) when is_list(Where) ->
    lists:foldr(fun
        (#{"field" := Name, "value" := Value} = C, {ok, Acc}) ->
            maybe
                {ok, Field} ?= named(Name, Fields, "field"),
                {ok, Op} ?= named(maps:get("op", C, "eq"), [eq, ne, contains, starts_with, gt, lt], "op"),
                {ok, [(Row) -> holds(Op, to_json(maps:get(Field, Row, none)), Value) | Acc]}
            end;
        (Other, {ok, _}) -> wrong("invalid_where", Other);
        (_, Error) -> Error
    end, {ok, []}, Where);
conditions(Other, _) -> wrong("invalid_where", Other).

-spec holds(eq | ne | contains | starts_with | gt | lt, json_val(), json_val()) -> boolean().
holds(eq, V, Value) -> V === Value;
holds(ne, V, Value) -> V !== Value;
holds(contains, V, Value) when is_list(V) -> lists:member(Value, V);
holds(contains, V, Value) when is_binary(V), is_binary(Value), Value !== "" -> binary:match(V, Value) !== nomatch;
holds(starts_with, V, Value) when is_binary(V), is_binary(Value) -> string:prefix(V, Value) !== nomatch;
holds(gt, V, Value) when is_number(V), is_number(Value) -> V > Value;
holds(lt, V, Value) when is_number(V), is_number(Value) -> V < Value;
holds(_, _, _) -> false.

-spec to_json(filter_val()) -> json_val().
to_json(V) when is_boolean(V) -> V;
to_json(V) when is_atom(V) -> atom_to_binary(V);
to_json(V) when is_list(V) -> [to_json(X) || X <- V];
to_json(V) -> V.

%% The fields of each source, also when it has no rows.
-spec fields(source_kind()) -> [atom()].
fields(modules) -> [name, language, origin, path, completeness, collision];
fields(functions) -> [module, name, arity, id, visibility, origin, spec_status, params, returns, file, line];
fields(types) -> [module, name, arity, kind, exported, certainty, file, line, text];
fields(Refs) when Refs === references; Refs === calls -> [caller, caller_module, callee, callee_module, callee_name, callee_arity, kind, certainty, reason, file, line];
fields(dependencies) -> [from, to, kind, certainty];
fields(routes) -> [module, path, method, handler, policy, resolution, file, line];
fields(policies) -> [id, module, name, authenticated, principals, roles, permissions, authorizer, callback, resolution, routes, file, line];
fields(security) -> [module, protected, routes, public, denied, without_policy, providers, implements, certainty, file];
fields(stores) -> [id, module, name, key, value, file, line];
fields(sessions) -> [id, module, type, file, line];
fields(contexts) -> [id, module, name, type, resource, hook, file, line];
fields(sqls) -> [module, name, kind, effect, result_mode, target_record, params, tables, file, line];
fields(tests) -> [module, path, functions, calls, coverage];
fields(diagnostics) -> [code, severity, phase, file, line, column, symbol, expected, actual, message].

-spec matches_all(#{atom() => filter_val()}, filter_spec()) -> boolean().
matches_all(Row, Filters) ->
    lists:all(fun({K, V}) ->
        case maps:find(K, Row) of
            {ok, RV} -> RV === V;
            error -> false
        end
    end, maps:to_list(Filters)).

-spec extract_rows(kylix_semantic:project_snapshot(), source_kind()) -> [row()].
extract_rows(Snap, modules) ->
    [#{name => M.name,
       language => M.language,
       origin => M.origin,
       path => unicode:characters_to_binary(M.path),
       completeness => M.completeness,
       collision => M.collision}
     || {_, M} <- lists:sort(maps:to_list(Snap.modules))];
extract_rows(Snap, functions) ->
    [#{module => F.module,
       name => F.name,
       arity => F.arity,
       id => symbol(F.id),
       visibility => F.visibility,
       origin => F.origin,
       spec_status => F.spec_status,
       params => [unicode:characters_to_binary(P) || P <- F.spec_params],
       returns => unicode:characters_to_binary(F.spec_returns),
       file => unicode:characters_to_binary(F.span.file),
       line => F.span.line}
     || {_, F} <- lists:sort(maps:to_list(Snap.functions))];
extract_rows(Snap, types) ->
    [#{module => T.module,
       name => T.name,
       arity => T.arity,
       kind => T.kind,
       exported => T.exported,
       certainty => T.certainty,
       file => unicode:characters_to_binary(T.span.file),
       line => T.span.line,
       text => unicode:characters_to_binary(T.text)}
     || {_, T} <- lists:sort(maps:to_list(Snap.types))];
extract_rows(Snap, references) ->
    [ref_row(R) || R <- Snap.references];
extract_rows(Snap, calls) ->
    [ref_row(R) || R <- Snap.references, R.kind =/= route];
extract_rows(Snap, dependencies) ->
    [#{from => D.from, to => D.to, kind => D.kind, certainty => D.certainty}
     || D <- Snap.dependencies];
extract_rows(Snap, routes) ->
    [begin
        #{module => R.module,
          path => unicode:characters_to_binary(R.path),
          method => R.method,
          handler => symbol(R.handler),
          policy => R.policy,
          resolution => R.resolution,
          file => unicode:characters_to_binary(R.span.file),
          line => R.span.line}
     end || R <- Snap.routes];
extract_rows(Snap, policies) ->
    [#{id => P.id, module => P.module, name => P.name, authenticated => P.authenticated,
       principals => P.principals, roles => P.roles, permissions => P.permissions, authorizer => P.authorizer,
       callback => case P.callback of none -> none; Id -> symbol(Id) end,
       resolution => P.resolution,
       routes => [iolist_to_binary([string:uppercase(atom_to_binary(R.method)), " ", unicode:characters_to_binary(R.path)]) || R <- P.routes],
       file => unicode:characters_to_binary(P.span.file), line => P.span.line} || P <- Snap.policies];
extract_rows(Snap, security) ->
    [M#{file := unicode:characters_to_binary(M.file)} || M <- Snap.security];
extract_rows(Snap, contexts) ->
    [#{id => C.id, module => C.module, name => C.name, type => C.type, resource => C.resource, hook => C.hook,
       file => unicode:characters_to_binary(C.span.file), line => C.span.line} || C <- Snap.contexts];
extract_rows(Snap, sessions) ->
    [#{id => C.id, module => C.module, type => C.type, file => unicode:characters_to_binary(C.span.file), line => C.span.line} || C <- Snap.sessions];
extract_rows(Snap, stores) ->
    [#{id => C.id, module => C.module, name => C.name, key => C.key, value => C.value,
       file => unicode:characters_to_binary(C.span.file), line => C.span.line} || C <- Snap.stores];
extract_rows(Snap, sqls) ->
    [#{module => Q.module, name => Q.name, kind => Q.kind, effect => Q.effect, result_mode => Q.result_mode, target_record => Q.target_record,
       params => Q.params, tables => Q.tables, file => unicode:characters_to_binary(Q.span.file), line => Q.span.line} || Q <- kylix_semantic:sqls(Snap)];
extract_rows(Snap, tests) ->
    [#{module => T.module, path => unicode:characters_to_binary(T.path), functions => T.functions,
       calls => [symbol(C) || C <- T.calls], coverage => T.coverage} || T <- Snap.tests];
extract_rows(Snap, diagnostics) ->
    [#{code => D.code, severity => D.severity, phase => D.phase, file => D.file,
       line => D.range.start.line, column => D.range.start.column,
       symbol => D.symbol, expected => D.expected, actual => D.actual, message => D.message} || D <- Snap.diagnostics].

-spec symbol(kylix_semantic:symbol_id()) -> binary().
symbol({M, F, A}) -> kylix_semantic:format_symbol(M, F, A).

-spec ref_row(kylix_semantic:reference_info()) -> row().
ref_row(R) ->
    {SM, _, _} = R.source,
    {TM, TF, TA} = case R.target of
        none -> {none, none, 0};
        T -> T
    end,
    #{caller => symbol(R.source),
      callee => case R.target of none -> none; Id -> symbol(Id) end,
      caller_module => SM,
      callee_module => TM,
      callee_name => TF,
      callee_arity => TA,
      kind => R.kind,
      certainty => R.certainty,
      reason => R.reason,
      file => unicode:characters_to_binary(R.span.file),
      line => R.span.line}.
