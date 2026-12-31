%%%-------------------------------------------------------------------
%%% Kylix Effect Analysis (#194)
%%% Conservative, monotonic fixpoint effect analysis over a
%%% kylix_semantic snapshot. Separates observable effects, determinism,
%%% and totality. Never infers purity from names or comments.
%%%-------------------------------------------------------------------
-module(kylix_effects).
-export([analyze/1, function_effects/2, check_declared/3, explain/2, known_effects/3]).
-export_type([effect_kind/0, determinism/0, totality/0, effect_summary/0, check_result/0]).

-define(MAX_ITERATIONS, 32).

-type effect_kind() ::
    filesystem_read | filesystem_write | network
  | database_read | database_write
  | process_send | process_receive | process_spawn
  | clock | random | mutable_state | logging | external_code | unknown.

-type determinism() :: deterministic | non_deterministic | unknown.
-type totality() :: total | partial | unknown.
-type origin() :: verified | inferred | unknown.

-type effect_summary() :: #{
    symbol := kylix_semantic:symbol_id(),
    effects := [effect_kind()],
    pure := boolean(),
    determinism := determinism(),
    totality := totality(),
    origin := origin(),
    evidence := [binary()]
}.

-type check_result() ::
    {ok, verified}
  | {error, #{code := binary(), declared := [effect_kind()], observed := [effect_kind()],
              missing := [effect_kind()], message := binary()}}.

-spec analyze(kylix_semantic:project_snapshot()) -> #{kylix_semantic:symbol_id() => effect_summary()}.
analyze(Snap) ->
    Ids = lists:sort(maps:keys(Snap.functions)),
    Init = maps:from_list([{Id, direct_summary(Id, map_get(Id, Snap.functions))} || Id <- Ids]),
    fixpoint(Ids, Snap.functions, Init, 0).

-spec function_effects(kylix_semantic:project_snapshot(), kylix_semantic:symbol_id()) ->
    {ok, effect_summary()} | {error, {not_found, kylix_semantic:symbol_id()}}.
function_effects(Snap, SymId) ->
    Table = analyze(Snap),
    case maps:find(SymId, Table) of
        {ok, Summary} -> {ok, Summary};
        error -> {error, {not_found, SymId}}
    end.

-spec check_declared(kylix_semantic:project_snapshot(), kylix_semantic:symbol_id(), pure | [effect_kind()]) -> check_result().
check_declared(Snap, SymId, pure) ->
    check_declared(Snap, SymId, []);
check_declared(Snap, SymId, Declared) ->
    case function_effects(Snap, SymId) of
        {error, _} ->
            {error, #{code => <<"KYLIX-EFFECT-MISMATCH">>, declared => Declared,
                      observed => [unknown], missing => [unknown],
                      message => <<"symbol not found in snapshot">>}};
        {ok, Summary} ->
            Observed = Summary.effects,
            Missing = [E || E <- Observed, not lists:member(E, Declared)],
            case Missing of
                [] -> {ok, verified};
                _ ->
                    {error, #{code => <<"KYLIX-EFFECT-MISMATCH">>,
                              declared => lists:usort(Declared),
                              observed => Observed,
                              missing => lists:usort(Missing),
                              message => <<"declared effects do not cover observed or transitive effects">>}}
            end
    end.

-spec explain(kylix_semantic:project_snapshot(), kylix_semantic:symbol_id()) ->
    {ok, #{symbol := kylix_semantic:symbol_id(), summary := effect_summary(), callers := [kylix_semantic:symbol_id()]}}
  | {error, {not_found, kylix_semantic:symbol_id()}}.
explain(Snap, SymId) ->
    case function_effects(Snap, SymId) of
        {error, E} -> {error, E};
        {ok, Summary} ->
            Callers = lists:usort([R.source || R <- Snap.references, R.target === SymId, R.kind =/= route]),
            {ok, #{symbol => SymId, summary => Summary, callers => Callers}}
    end.

%% -------------------------------------------------------------------
%% Known stdlib / BIF / Kylix library effects (conservative)
%% -------------------------------------------------------------------

-spec known_effects(module(), atom(), arity()) -> {known, [effect_kind()], determinism(), totality()} | unknown.
known_effects(file, F, _) when F in [read_file, read_file_info, list_dir, read_link, read_link_all] ->
    {known, [filesystem_read], non_deterministic, partial};
known_effects(file, F, _) when F in [write_file, delete, make_dir, del_dir, rename, copy, open] ->
    {known, [filesystem_write], non_deterministic, partial};
known_effects(filelib, F, _) when F in [is_file, is_regular, is_dir, wildcard, last_modified, ensure_dir] ->
    {known, [filesystem_read], non_deterministic, partial};
known_effects(gen_tcp, _, _) -> {known, [network], non_deterministic, partial};
known_effects(ssl, _, _) -> {known, [network], non_deterministic, partial};
known_effects(inet, F, _) when F in [parse_address, parse_ipv4_address, parse_ipv6_address] ->
    {known, [], deterministic, total};
known_effects(inet, _, _) -> {known, [network], non_deterministic, partial};
known_effects(kylix_db, F, _) when F in [query, find, all, read] ->
    {known, [database_read], non_deterministic, partial};
known_effects(kylix_db, F, _) when F in [exec, insert, update, delete, tx, transaction] ->
    {known, [database_write], non_deterministic, partial};
known_effects(kylix_http_query, _, _) -> {known, [network], non_deterministic, partial};
known_effects(kylix_k8s_query, _, _) -> {known, [network], non_deterministic, partial};
known_effects(kylix_json, file, _) -> {known, [filesystem_read], non_deterministic, partial};
known_effects(kylix_json, files, _) -> {known, [filesystem_read], non_deterministic, partial};
known_effects(kylix_yaml, file, _) -> {known, [filesystem_read], non_deterministic, partial};
known_effects(kylix_yaml, files, _) -> {known, [filesystem_read], non_deterministic, partial};
known_effects(kylix_csv, file, _) -> {known, [filesystem_read], non_deterministic, partial};
known_effects(kylix_csv, files, _) -> {known, [filesystem_read], non_deterministic, partial};
known_effects(gen_server, F, _) when F in [call, cast, send_request] ->
    {known, [process_send], non_deterministic, partial};
known_effects(gen_server, F, _) when F in [start, start_link, start_monitor] ->
    {known, [process_spawn], non_deterministic, partial};
known_effects(httpc, _, _) -> {known, [network], non_deterministic, partial};
known_effects(erlang, send, _) -> {known, [process_send], non_deterministic, partial};
known_effects(erlang, spawn, _) -> {known, [process_spawn], non_deterministic, partial};
known_effects(erlang, spawn_link, _) -> {known, [process_spawn], non_deterministic, partial};
known_effects(erlang, spawn_monitor, _) -> {known, [process_spawn], non_deterministic, partial};
known_effects(erlang, put, 2) -> {known, [mutable_state], non_deterministic, total};
known_effects(erlang, get, _) -> {known, [mutable_state], non_deterministic, total};
known_effects(ets, _, _) -> {known, [mutable_state], non_deterministic, partial};
known_effects(os, F, _) when F in [timestamp, system_time] -> {known, [clock], non_deterministic, total};
known_effects(erlang, F, _) when F in [system_time, monotonic_time, timestamp] -> {known, [clock], non_deterministic, total};
known_effects(rand, _, _) -> {known, [random], non_deterministic, total};
known_effects(crypto, strong_rand_bytes, 1) -> {known, [random], non_deterministic, total};
known_effects(crypto, hash, 2) -> {known, [], deterministic, total};
known_effects(io, _, _) -> {known, [logging], non_deterministic, partial};
known_effects(logger, _, _) -> {known, [logging], non_deterministic, partial};
known_effects(os, cmd, _) -> {known, [external_code], non_deterministic, partial};
known_effects(lists, _, _) -> {known, [], deterministic, total};
known_effects(maps, _, _) -> {known, [], deterministic, total};
known_effects(binary, _, _) -> {known, [], deterministic, total};
known_effects(string, _, _) -> {known, [], deterministic, total};
known_effects(unicode, _, _) -> {known, [], deterministic, total};
known_effects(kylix_string, _, _) -> {known, [], deterministic, total};
known_effects(erlang, F, _) when F in [atom_to_binary, binary_to_atom, binary_to_existing_atom,
                                       integer_to_binary, binary_to_integer, integer_to_list,
                                       iolist_to_binary, byte_size, bit_size, length, tuple_size,
                                       map_size, element, hd, tl, abs, min, max, round, trunc] ->
    {known, [], deterministic, partial};
known_effects(_, _, _) -> unknown.

%% -------------------------------------------------------------------
%% Direct effect extraction & monotonic fixpoint
%% -------------------------------------------------------------------

-spec direct_summary(kylix_semantic:symbol_id(), kylix_semantic:function_info()) -> effect_summary().
direct_summary(Id, Fn) ->
    {Effs, Det, Tot, Ev} = lists:foldl(fun(R, {E0, D0, T0, V0}) ->
        case R.certainty of
            unknown ->
                ReasonBin = atom_to_binary(R.reason),
                {lists:usort([unknown | E0]), unknown, unknown,
                 [iolist_to_binary([<<"unknown:">>, ReasonBin]) | V0]};
            resolved ->
                case R.target of
                    none -> {lists:usort([unknown | E0]), unknown, unknown, V0};
                    {M, F, A} ->
                        case known_effects(M, F, A) of
                            {known, KE, KD, KT} ->
                                Tag = iolist_to_binary([atom_to_binary(M), <<":">>, atom_to_binary(F), <<"/">>, integer_to_binary(A)]),
                                {lists:usort(KE ++ E0), join_det(D0, KD), join_tot(T0, KT),
                                 case KE of [] -> V0; _ -> [Tag | V0] end};
                            unknown ->
                                {E0, D0, T0, V0}
                        end
                end
        end
    end, {[], deterministic, total, []}, Fn.calls),
    finalize_summary(Id, Effs, Det, Tot, lists:usort(Ev)).

-spec fixpoint([kylix_semantic:symbol_id()],
               #{kylix_semantic:symbol_id() => kylix_semantic:function_info()},
               #{kylix_semantic:symbol_id() => effect_summary()},
               non_neg_integer()) -> #{kylix_semantic:symbol_id() => effect_summary()}.
fixpoint(_Ids, _Funcs, Table, Iter) when Iter >= ?MAX_ITERATIONS ->
    Table;
fixpoint(Ids, Funcs, Table, Iter) ->
    {Next, Changed} = lists:foldl(fun(Id, {TAcc, Chg}) ->
        Cur = map_get(Id, TAcc),
        Fn = map_get(Id, Funcs),
        Updated = lists:foldl(fun(R, S0) ->
            case R.target of
                none -> S0;
                Target when Target =/= Id ->
                    case maps:find(Target, TAcc) of
                        {ok, Callee} -> merge_callee(S0, Callee, Target);
                        error -> S0
                    end;
                _ -> S0
            end
        end, Cur, Fn.calls),
        case Updated =/= Cur of
            true -> {TAcc#{Id => Updated}, true};
            false -> {TAcc, Chg}
        end
    end, {Table, false}, Ids),
    case Changed of
        true -> fixpoint(Ids, Funcs, Next, Iter + 1);
        false -> Next
    end.

-spec merge_callee(effect_summary(), effect_summary(), kylix_semantic:symbol_id()) -> effect_summary().
merge_callee(Cur, Callee, {TM, TF, TA}) ->
    Effs = lists:usort(Cur.effects ++ Callee.effects),
    Det = join_det(Cur.determinism, Callee.determinism),
    Tot = join_tot(Cur.totality, Callee.totality),
    Via = iolist_to_binary([<<"via:">>, atom_to_binary(TM), <<":">>, atom_to_binary(TF), <<"/">>, integer_to_binary(TA)]),
    Ev = case Callee.effects of
        [] -> Cur.evidence;
        _ -> lists:usort([Via | Cur.evidence])
    end,
    finalize_summary(Cur.symbol, Effs, Det, Tot, Ev).

-spec finalize_summary(kylix_semantic:symbol_id(), [effect_kind()], determinism(), totality(), [binary()]) -> effect_summary().
finalize_summary(Id, Effs, Det, Tot, Ev) ->
    HasUnknown = unknown in Effs,
    Pure = (Effs === []),
    Origin = case HasUnknown of true -> unknown; false -> inferred end,
    #{
        symbol => Id,
        effects => Effs,
        pure => Pure,
        determinism => Det,
        totality => Tot,
        origin => Origin,
        evidence => Ev
    }.

-spec join_det(determinism(), determinism()) -> determinism().
join_det(unknown, _) -> unknown;
join_det(_, unknown) -> unknown;
join_det(non_deterministic, _) -> non_deterministic;
join_det(_, non_deterministic) -> non_deterministic;
join_det(deterministic, deterministic) -> deterministic.

-spec join_tot(totality(), totality()) -> totality().
join_tot(unknown, _) -> unknown;
join_tot(_, unknown) -> unknown;
join_tot(partial, _) -> partial;
join_tot(_, partial) -> partial;
join_tot(total, total) -> total.
