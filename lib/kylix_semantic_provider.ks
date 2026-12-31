%%%-------------------------------------------------------------------
%%% Kylix Semantic Query Provider (#191)
%%% Official kylix_query_provider implementation exposing read-only,
%%% finite, replayable sources over a kylix_semantic snapshot.
%%%-------------------------------------------------------------------
-module(kylix_semantic_provider).
-behaviour(kylix_query_provider).

-export([
    source/2,
    describe/2, capabilities/1, plan/3, execute/3,
    query/3
]).
-export_type([source_kind/0, filter_spec/0]).

-type source_kind() :: modules | functions | types | references | calls | dependencies | routes | diagnostics.
-type filter_val() :: binary() | integer() | atom() | boolean().
-type filter_spec() :: #{atom() => filter_val()}.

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

-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, #{source := kylix_query_provider:source_descriptor(), ops := kylix_query_provider:logical_plan()},
         kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}.
plan(Desc, LogicalOps, _Ctx) ->
    %% Conservatively push nothing that might alter semantics beyond direct snapshot scan;
    %% let kylix_query_provider execute residuals uniformly over the bounded stream.
    {ok, #{source => Desc, ops => []}, LogicalOps, #{ordered => false, distinct => false, bounded => true}}.

-spec execute(#{source := kylix_query_provider:source_descriptor(), ops := kylix_query_provider:logical_plan()},
              [binary() | number() | boolean() | atom()],
              kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()} | {error, atom()}.
execute(#{source := Desc}, _Params, _Ctx) ->
    Args = kylix_query_provider:args_of(Desc),
    Rows = extract_rows(maps:get(snapshot, Args), maps:get(kind, Args)),
    {ok, [{list, Rows}]}.

-spec query(kylix_semantic:project_snapshot(), source_kind(), filter_spec()) -> [#{atom() => filter_val()}].
query(Snapshot, Kind, Filters) ->
    Rows = extract_rows(Snapshot, Kind),
    [from R in Rows where matches_all(R, Filters) select R].

-spec matches_all(#{atom() => filter_val()}, filter_spec()) -> boolean().
matches_all(Row, Filters) ->
    lists:all(fun({K, V}) ->
        case maps:find(K, Row) of
            {ok, RV} -> RV === V;
            error -> false
        end
    end, maps:to_list(Filters)).

-spec extract_rows(kylix_semantic:project_snapshot(), source_kind()) -> [#{atom() => filter_val()}].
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
       id => iolist_to_binary([atom_to_binary(F.module), <<":">>, atom_to_binary(F.name), <<"/">>, integer_to_binary(F.arity)]),
       visibility => F.visibility,
       origin => F.origin,
       spec_status => F.spec_status,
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
        {HM, HF, HA} = R.handler,
        #{module => R.module,
          path => unicode:characters_to_binary(R.path),
          method => R.method,
          handler => iolist_to_binary([atom_to_binary(HM), <<":">>, atom_to_binary(HF), <<"/">>, integer_to_binary(HA)]),
          policy => R.policy,
          resolution => R.resolution,
          file => unicode:characters_to_binary(R.span.file),
          line => R.span.line}
     end || R <- Snap.routes];
extract_rows(Snap, diagnostics) ->
    SnapId = unicode:characters_to_binary(Snap.snapshot_id),
    [begin
        Diag = kylix_diag:from_semantic_diag(D, SnapId),
        #{code => Diag.code,
          severity => Diag.severity,
          phase => Diag.phase,
          file => Diag.file,
          line => Diag.range.start.line,
          column => Diag.range.start.column,
          message => Diag.message}
     end || D <- Snap.diagnostics].

-spec ref_row(kylix_semantic:reference_info()) -> #{atom() => filter_val()}.
ref_row(R) ->
    {SM, SF, SA} = R.source,
    {TM, TF, TA} = case R.target of
        none -> {none, none, 0};
        T -> T
    end,
    #{caller => iolist_to_binary([atom_to_binary(SM), <<":">>, atom_to_binary(SF), <<"/">>, integer_to_binary(SA)]),
      caller_module => SM,
      callee_module => TM,
      callee_name => TF,
      callee_arity => TA,
      kind => R.kind,
      certainty => R.certainty,
      reason => R.reason,
      file => unicode:characters_to_binary(R.span.file),
      line => R.span.line}.
