%%%-------------------------------------------------------------------
%%% Kylix Compiler - File 2 of 3: Middle-End (Lowering & Core IR)
%%% Transforms Erlang/OTP 29 AST into normalized Core IR.
%%%-------------------------------------------------------------------
-module(kylix_mid).
-export([lower/2]).

%% ===================================================================
%% Public API
%% ===================================================================

lower(ModAST, Opts) ->
    Mod = maps:get(module, ModAST),
    case Mod of
        undefined -> {error, missing_module_attribute};
        _ ->
            try
                lower_module(ModAST, Opts)
            catch
                throw:{compile_error, Err} -> {error, Err}
            end
    end.

lower_module(ModAST, Opts) ->
    Mod = maps:get(module, ModAST),
    File = maps:get(file, ModAST),
    AllOpts = maps:get(compile_opts, ModAST) ++ Opts,
    Fns0 = maps:get(functions, ModAST),
    LocalSet = sets:from_list([{N, A} || {func, _, N, A, _} <- Fns0]),
    ImportMap = build_import_map(maps:get(imports, ModAST)),
    NoAuto = collect_no_auto_import(AllOpts),
    NativeRecs = maps:get(native_records, ModAST),
    NativeRecNames = sets:from_list([N || {N, _, _} <- NativeRecs]),
    St0 = #{
        module => Mod,
        file => File,
        locals => LocalSet,
        imports => ImportMap,
        no_auto => NoAuto,
        tuple_calls => lists:member(tuple_calls, AllOpts),
        records => maps:get(records, ModAST),
        native_rec_names => NativeRecNames,
        next_var => 1,
        next_lift => 0,
        lifted => [],
        helper => case lists:keyfind(helper, 1, maps:get(attrs, ModAST)) of
            {_, [{Target, _}]} -> Target;
            {_, [Target]} -> Target;
            false -> none
        end
    },
    {IRFns0, St1} = lists:mapfoldl(fun lower_func/2, St0, Fns0),
    LiftedFns = lists:reverse(maps:get(lifted, St1)),
    ModInfoFns = make_module_info_fns(Mod),
    AllFns = IRFns0 ++ LiftedFns ++ ModInfoFns,
    Exp0 = case lists:member(export_all, AllOpts) of
        true -> [{N, A} || {func, _, N, A, _} <- Fns0];
        false -> maps:get(exports, ModAST)
    end,
    Exports = lists:usort([{module_info, 0}, {module_info, 1} | Exp0]),
    NativeRecsIR = [{N, IsExp, [{F, eval_rec_def(D)} || {F, D} <- Fs]}
                    || {N, IsExp, Fs} <- NativeRecs],
    {ok, #{
        module => Mod,
        file => File,
        exports => Exports,
        attrs => maps:get(attrs, ModAST),
        native_records => NativeRecsIR,
        on_load => maps:get(on_load, ModAST),
        nifs => maps:get(nifs, ModAST),
        functions => AllFns
    }}.

eval_rec_def(none) -> none;
eval_rec_def(AST) -> eval_const(AST).

eval_const({atom, _, A}) -> A;
eval_const({int, _, N}) -> N;
eval_const({float, _, F}) -> F;
eval_const({str, _, S}) -> S;
eval_const({bin_lit, _, B}) -> B;
eval_const({nil, _}) -> [];
eval_const({unop, _, '-', E}) -> -eval_const(E);
eval_const({unop, _, '+', E}) -> +eval_const(E);
eval_const({unop, _, 'bnot', E}) -> bnot eval_const(E);
eval_const({unop, _, 'not', E}) -> not eval_const(E);
eval_const({binop, _, Op, A, B}) ->
    erlang:Op(eval_const(A), eval_const(B));
eval_const({tuple, _, Es}) -> list_to_tuple([eval_const(E) || E <- Es]);
eval_const({cons, _, H, T}) -> [eval_const(H) | eval_const(T)];
eval_const({map, _, none, Fs}) ->
    maps:from_list([{eval_const(K), eval_const(V)} || {_, K, V} <- Fs]);
eval_const({bin, _, Elems} = E) ->
    case const_bin(Elems) of none -> throw({compile_error, {non_const_expr, E}}); B -> B end;
eval_const(Other) -> throw({compile_error, {non_const_expr, Other}}).

%% The value of a binary made only of text and numbers of one byte: a constant of the module, not
%% something to build each time.
const_bin(Elems) -> const_bin(Elems, []).

const_bin([], Acc) -> list_to_binary(lists:reverse(Acc));
const_bin([{bin_elem, _, {str, _, S}, default, default} | Es], Acc) -> const_bin(Es, [[C band 255 || C <- S] | Acc]);
const_bin([{bin_elem, _, {int, _, N}, default, default} | Es], Acc) -> const_bin(Es, [N band 255 | Acc]);
const_bin(_, _) -> none.

build_import_map(Imports) ->
    lists:foldl(fun({Mod, FAs}, Acc) ->
        lists:foldl(fun(FA, M) -> M#{FA => Mod} end, Acc, FAs)
    end, #{}, Imports).

collect_no_auto_import(Opts) ->
    lists:foldl(fun
        (no_auto_import, _) -> all;
        ({no_auto_import, _}, all) -> all;
        ({no_auto_import, List}, Set) -> sets:union(Set, sets:from_list(List));
        (_, Acc) -> Acc
    end, sets:new(), Opts).

make_module_info_fns(Mod) ->
    [
        #{name => module_info, arity => 0, line => 0, params => [],
          body => {call_ext, 0, erlang, get_module_info, [{lit, Mod}]}},
        #{name => module_info, arity => 1, line => 0, params => [1],
          body => {call_ext, 0, erlang, get_module_info, [{lit, Mod}, {var, 1}]}}
    ].

fresh_var(St) ->
    N = maps:get(next_var, St),
    {N, St#{next_var => N + 1}}.

fresh_vars(0, St) -> {[], St};
fresh_vars(K, St) ->
    {V, St1} = fresh_var(St),
    {Vs, St2} = fresh_vars(K - 1, St1),
    {[V | Vs], St2}.

fresh_lift_name(Prefix, St) ->
    N = maps:get(next_lift, St),
    {F, A} = maps:get(function, St),
    Name = list_to_atom(lists:concat(["-", F, "/", A, "-", Prefix, "-", N, "-"])),
    {Name, St#{next_lift => N + 1}}.

add_lifted(FnMap, St) ->
    St#{lifted => [FnMap | maps:get(lifted, St)]}.

%% ===================================================================
%% Function Lowering
%% ===================================================================

lower_func({func, Line, Name, Arity, Clauses}, St0) ->
    St1 = St0#{next_var => 1, function => {Name, Arity}},
    {Params, St2} = fresh_vars(Arity, St1),
    Scrutinees = [{var, P} || P <- Params],
    {IRClauses, St3} = lower_clauses(Clauses, #{}, St2),
    Body = {case_e, Line, Scrutinees, IRClauses, function_clause},
    {#{name => Name, arity => Arity, line => Line, params => Params, body => Body}, St3}.

lower_clauses(Clauses, Env, St) ->
    lists:mapfoldl(fun(C, S) -> lower_clause(C, Env, S) end, St, Clauses).

lower_clause({clause, Line, Pats, Guards, Body}, Env0, St0) ->
    {IRPats, EnvPats, St1} = lower_pats(Pats, Env0, St0),
    Env1 = visible(EnvPats),
    {IRGuards, St2} = lower_guard_seq(Guards, Env1, St1),
    {IRBody, _Env2, St3} = lower_seq(Body, Env1, St2),
    {{ir_clause, Line, IRPats, IRGuards, IRBody}, St3}.

%% ===================================================================
%% Expression Sequence & Branch Variable Export
%% ===================================================================

lower_seq([E], Env, St) ->
    lower_expr(E, Env, St);
lower_seq([E | Rest], Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {E2, Env2, St2} = lower_seq(Rest, Env1, St1),
    {{seq, E1, E2}, Env2, St2}.

%% Lower clauses that may export variables bound in all clauses
lower_branch_clauses(Clauses, OuterEnv, St0) ->
    {RawList, St1} = lists:mapfoldl(fun({clause, Line, Pats, Guards, Body}, S0) ->
        {IRPats, Env1, S1} = lower_pats(Pats, OuterEnv, S0),
        {IRGuards, S2} = lower_guard_seq(Guards, Env1, S1),
        {IRBody, Env2, S3} = lower_seq(Body, Env1, S2),
        {{Line, IRPats, IRGuards, IRBody, Env2}, S3}
    end, St0, Clauses),
    %% Find new variable names bound in EVERY clause (not already in OuterEnv)
    OuterKeys = sets:from_list(maps:keys(OuterEnv)),
    NewPerClause = [sets:subtract(sets:from_list(maps:keys(E2)), OuterKeys)
                    || {_, _, _, _, E2} <- RawList],
    ExportNames = case NewPerClause of
        [] -> [];
        [First | Rest] ->
            lists:sort(sets:to_list(lists:foldl(fun sets:intersection/2, First, Rest)))
    end,
    {ExportPairs, St2} = lists:mapfoldl(fun(Name, S) ->
        {VId, S2} = fresh_var(S),
        {{Name, VId}, S2}
    end, St1, ExportNames),
    NewEnv = lists:foldl(fun({Name, VId}, E) -> E#{Name => VId} end, OuterEnv, ExportPairs),
    {FinalClauses, St3} = lists:mapfoldl(fun({Line, IRPats, IRGuards, IRBody, ClEnv}, S0) ->
        case ExportPairs of
            [] -> {{ir_clause, Line, IRPats, IRGuards, IRBody}, S0};
            _ ->
                {ResV, S1} = fresh_var(S0),
                Assigns = lists:foldr(fun({Name, OutId}, Acc) ->
                    InId = maps:get(Name, ClEnv),
                    {seq, {assign, OutId, {var, InId}}, Acc}
                end, {var, ResV}, ExportPairs),
                Wrapped = {bind, ResV, IRBody, Assigns},
                {{ir_clause, Line, IRPats, IRGuards, Wrapped}, S1}
        end
    end, St2, RawList),
    {FinalClauses, NewEnv, St3}.

%% ===================================================================
%% Expression Lowering
%% ===================================================================

lower_expr({atom, _, A}, Env, St) -> {{lit, A}, Env, St};
lower_expr({int, _, N}, Env, St) -> {{lit, N}, Env, St};
lower_expr({float, _, F}, Env, St) -> {{lit, F}, Env, St};
lower_expr({str, _, S}, Env, St) -> {{lit, S}, Env, St};
lower_expr({bin_lit, _, B}, Env, St) -> {{lit, B}, Env, St};
lower_expr({nil, _}, Env, St) -> {{lit, []}, Env, St};
lower_expr({var, L, Name}, Env, St) ->
    case maps:find(Name, Env) of
        {ok, Id} -> {{var, Id}, Env, St};
        error -> throw({compile_error, {unbound_var, L, Name}})
    end;
lower_expr({tuple, _, Es}, Env0, St0) ->
    {IREs, Env1, St1} = lower_expr_list(Es, Env0, St0),
    Node = case all_lit(IREs) of
        true -> {lit, list_to_tuple([V || {lit, V} <- IREs])};
        false -> {tuple, IREs}
    end,
    {Node, Env1, St1};
lower_expr({cons, _, H, T}, Env0, St0) ->
    {H1, Env1, St1} = lower_expr(H, Env0, St0),
    {T1, Env2, St2} = lower_expr(T, Env1, St1),
    Node = case {H1, T1} of
        {{lit, HV}, {lit, TV}} -> {lit, [HV | TV]};
        _ -> {cons, H1, T1}
    end,
    {Node, Env2, St2};
lower_expr({block, _, Body}, Env, St) ->
    lower_seq(Body, Env, St);
lower_expr({match, L, Pat, Expr}, Env0, St0) ->
    {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
    {P1, Env2, St2} = lower_pat(Pat, Env1, St1),
    {{match, L, P1, E1}, Env2, St2};
lower_expr({unop, L, Op, E}, Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {{call_ext, L, erlang, Op, [E1]}, Env1, St1};
lower_expr({binop, L, '!', Dest, Msg}, Env0, St0) ->
    {D1, Env1, St1} = lower_expr(Dest, Env0, St0),
    {M1, Env2, St2} = lower_expr(Msg, Env1, St1),
    {{send, L, D1, M1}, Env2, St2};
lower_expr({binop, L, 'andalso', A, B}, Env0, St0) ->
    {A1, Env1, St1} = lower_expr(A, Env0, St0),
    {B1, _Env2, St2} = lower_expr(B, Env1, St1),
    {BadV, St3} = fresh_var(St2),
    Clauses = [
        {ir_clause, L, [{p_lit, true}], [], B1},
        {ir_clause, L, [{p_lit, false}], [], {lit, false}},
        {ir_clause, L, [{p_var, BadV}], [],
         {call_ext, L, erlang, error, [{tuple, [{lit, badarg}, {var, BadV}]}]}}
    ],
    {{case_e, L, [A1], Clauses, case_clause}, Env1, St3};
lower_expr({binop, L, 'orelse', A, B}, Env0, St0) ->
    {A1, Env1, St1} = lower_expr(A, Env0, St0),
    {B1, _Env2, St2} = lower_expr(B, Env1, St1),
    {BadV, St3} = fresh_var(St2),
    Clauses = [
        {ir_clause, L, [{p_lit, false}], [], B1},
        {ir_clause, L, [{p_lit, true}], [], {lit, true}},
        {ir_clause, L, [{p_var, BadV}], [],
         {call_ext, L, erlang, error, [{tuple, [{lit, badarg}, {var, BadV}]}]}}
    ],
    {{case_e, L, [A1], Clauses, case_clause}, Env1, St3};
lower_expr({binop, L, Op, A, B}, Env0, St0) ->
    {A1, Env1, St1} = lower_expr(A, Env0, St0),
    {B1, Env2, St2} = lower_expr(B, Env1, St1),
    {{call_ext, L, erlang, Op, [A1, B1]}, Env2, St2};
lower_expr({map, L, Base, Fields}, Env0, St0) ->
    {BaseIR, Env1, St1} = case Base of
        none -> {none, Env0, St0};
        _ -> lower_expr(Base, Env0, St0)
    end,
    {FieldsIR, Env2, St2} = lower_map_fields(Fields, Env1, St1),
    case BaseIR of
        none ->
            Constant = lists:all(fun({_, K, V}) -> all_lit([K, V]) end, FieldsIR),
            {case Constant of
                 true -> {lit, maps:from_list([{K, V} || {_, {lit, K}, {lit, V}} <- FieldsIR])};
                 false -> {map_new, L, FieldsIR}
             end, Env2, St2};
        _ -> {{map_put, L, BaseIR, FieldsIR}, Env2, St2}
    end;
lower_expr({bin, L, Elems}, Env0, St0) ->
    case const_bin(Elems) of
        none ->
            {SegsIR, Env1, St1} = lower_bin_elems(Elems, Env0, St0),
            {{bin_build, L, SegsIR}, Env1, St1};
        B -> {{lit, B}, Env0, St0}
    end;
%% Records (traditional & OTP 29 native)
lower_expr({rec_idx, L, Name, Field}, Env, St) ->
    Idx = record_field_index(Name, Field, L, St),
    {{lit, Idx}, Env, St};
lower_expr({rec_make, L, ModOrLoc, Name, Fields}, Env0, St0) ->
    case is_native_record(ModOrLoc, Name, St0) of
        true ->
            {FsIR, Env1, St1} = lower_rec_fields_kv(Fields, Env0, St0),
            Id = native_rec_id(ModOrLoc, Name),
            {{rec_new, L, Id, FsIR}, Env1, St1};
        false ->
            lower_trad_rec_make(L, Name, Fields, Env0, St0)
    end;
lower_expr({rec_upd, L, Expr, ModOrLoc, Name, Fields}, Env0, St0) ->
    case is_native_record(ModOrLoc, Name, St0) of
        true ->
            {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
            {FsIR, Env2, St2} = lower_rec_fields_kv(Fields, Env1, St1),
            Id = native_rec_id(ModOrLoc, Name),
            {{rec_upd, L, E1, Id, FsIR}, Env2, St2};
        false ->
            lower_trad_rec_upd(L, Expr, Name, Fields, Env0, St0)
    end;
lower_expr({rec_get, L, Expr, ModOrLoc, Name, Field}, Env0, St0) ->
    case is_native_record(ModOrLoc, Name, St0) of
        true ->
            {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
            Id = native_rec_id(ModOrLoc, Name),
            {{rec_get, L, E1, Id, Field}, Env1, St1};
        false ->
            lower_trad_rec_get(L, Expr, Name, Field, Env0, St0)
    end;
%% Function Calls
lower_expr({call, L, {local, is_record}, [E, {atom, _, Name}]}, Env0, St0) ->
    case maps:find(Name, maps:get(records, St0)) of
        {ok, DefFields} ->
            {E1, Env1, St1} = lower_expr(E, Env0, St0),
            Size = length(DefFields) + 1,
            {{call_ext, L, erlang, is_record, [E1, {lit, Name}, {lit, Size}]}, Env1, St1};
        error ->
            %% Native record check!
            {E1, Env1, St1} = lower_expr(E, Env0, St0),
            Mod = maps:get(module, St0),
            {{call_ext, L, erlang, is_record, [E1, {lit, Mod}, {lit, Name}]}, Env1, St1}
    end;
lower_expr({call, L, {local, record_info}, [{atom, _, size}, {atom, _, Name}]}, Env, St) ->
    DefFields = get_trad_record(Name, L, St),
    {{lit, length(DefFields) + 1}, Env, St};
lower_expr({call, L, {local, record_info}, [{atom, _, fields}, {atom, _, Name}]}, Env, St) ->
    DefFields = get_trad_record(Name, L, St),
    {{lit, [F || {F, _} <- DefFields]}, Env, St};
%% In a helper, inherited(...) calls the function that this one replaces.
lower_expr({call, L, {local, inherited}, Args}, Env0, #{helper := Mod, function := {F, A}} = St) when Mod =/= none ->
    length(Args) =:= A orelse throw({compile_error, {inherited_arity, L, {F, A}}}),
    Name = list_to_atom("inherited " ++ atom_to_list(F)),
    lower_expr({call, L, {remote, {atom, L, Mod}, {atom, L, Name}}, Args}, Env0, St);
lower_expr({call, L, {local, F}, Args}, Env0, St0) ->
    Arity = length(Args),
    case F =:= apply andalso resolve_local_call(L, F, Arity, [], St0) of
        {call_ext, _, erlang, apply, _} -> lower_expr({call, L, {remote, {atom, L, erlang}, {atom, L, apply}}, Args}, Env0, St0);
        _ ->
            {ArgsIR, Env1, St1} = lower_expr_list(Args, Env0, St0),
            {resolve_local_call(L, F, Arity, ArgsIR, St1), Env1, St1}
    end;
%% apply(M, F, [A, B]) is M:F(A, B), as in OTP. Horus, for one, copies functions with these calls only.
lower_expr({call, L, {remote, {atom, _, erlang}, {atom, _, apply}}, [M, F, List] = Args}, Env, St) ->
    case elements(List) of
        {ok, As} -> lower_expr({call, L, {remote, M, F}, As}, Env, St);
        error ->
            {ArgsIR, Env1, St1} = lower_expr_list(Args, Env, St),
            {{call_ext, L, erlang, apply, ArgsIR}, Env1, St1}
    end;
lower_expr({call, L, {remote, {atom, _, M}, {atom, _, F}}, Args}, Env0, St0) ->
    {ArgsIR, Env1, St1} = lower_expr_list(Args, Env0, St0),
    {{call_ext, L, M, F, ArgsIR}, Env1, St1};
lower_expr({call, L, {remote, ModE, FunE}, Args}, Env0, St0) ->
    {M1, Env1, St1} = lower_expr(ModE, Env0, St0),
    {F1, Env2, St2} = lower_expr(FunE, Env1, St1),
    {ArgsIR, Env3, St3} = lower_expr_list(Args, Env2, St2),
    case St3 of
        #{tuple_calls := true} when element(1, M1) =/= lit ->
            {IR, St4} = tuple_call(L, M1, F1, ArgsIR, St3),
            {IR, Env3, St4};
        _ -> {{apply_dyn, L, M1, F1, ArgsIR}, Env3, St3}
    end;
lower_expr({call, L, {expr, FunE}, Args}, Env0, St0) ->
    {F1, Env1, St1} = lower_expr(FunE, Env0, St0),
    {ArgsIR, Env2, St2} = lower_expr_list(Args, Env1, St1),
    {{call_fun, L, F1, ArgsIR}, Env2, St2};
%% Control flow
lower_expr({case_e, L, E, Clauses}, Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {IRClauses, Env2, St2} = lower_branch_clauses(Clauses, Env1, St1),
    {{case_e, L, [E1], IRClauses, case_clause}, Env2, St2};
lower_expr({if_e, L, Clauses}, Env0, St0) ->
    {IRClauses, Env1, St1} = lower_branch_clauses(Clauses, Env0, St0),
    {{case_e, L, [], IRClauses, if_clause}, Env1, St1};
lower_expr({receive_e, L, Clauses, Timeout}, Env0, St0) ->
    case Timeout of
        none ->
            {IRClauses, Env1, St1} = lower_branch_clauses(Clauses, Env0, St0),
            {{receive_e, L, IRClauses, none}, Env1, St1};
        {TE, AfterBody} ->
            {TE1, Env1, St1} = lower_expr(TE, Env0, St0),
            %% Treat after body as an extra branch for variable export
            FakeAfter = {clause, L, [], [], AfterBody},
            {AllClauses, Env2, St2} = lower_branch_clauses(Clauses ++ [FakeAfter], Env1, St1),
            {RecClauses, [{ir_clause, _, [], [], AfterIR}]} = lists:split(length(Clauses), AllClauses),
            {{receive_e, L, RecClauses, {TE1, AfterIR}}, Env2, St2}
    end;
lower_expr({try_e, L, Body, OfClauses, CatchClauses, AfterBody}, Env0, St0) ->
    {BodyIR, EnvBody, St1} = lower_seq(Body, Env0, St0),
    {OfIR, St2} = case OfClauses of
        [] -> {[], St1};
        _ -> lower_clauses(OfClauses, EnvBody, St1)
    end,
    {CatchIR, St3} = lower_catch_clauses(CatchClauses, Env0, St2),
    {AfterIR, _EnvA, St4} = case AfterBody of
        [] -> {none, Env0, St3};
        _ -> lower_seq(AfterBody, Env0, St3)
    end,
    {{try_e, L, BodyIR, OfIR, CatchIR, AfterIR}, Env0, St4};
lower_expr({catch_e, L, E}, Env0, St0) ->
    {E1, _Env1, St1} = lower_expr(E, Env0, St0),
    {{old_catch, L, E1}, Env0, St1};
lower_expr({maybe_e, L, Body, ElseClauses}, Env0, St0) ->
    lower_maybe(L, Body, ElseClauses, Env0, St0);
%% Funs & Closures
lower_expr({fun_ref, L, F, A}, Env, St) ->
    case sets:is_element({F, A}, maps:get(locals, St)) of
        true ->
            {{make_fun, L, F, A, []}, Env, St};
        false ->
            case maps:find({F, A}, maps:get(imports, St)) of
                {ok, ImpMod} ->
                    {{call_ext, L, erlang, make_fun, [{lit, ImpMod}, {lit, F}, {lit, A}]}, Env, St};
                error ->
                    {{call_ext, L, erlang, make_fun, [{lit, erlang}, {lit, F}, {lit, A}]}, Env, St}
            end
    end;
lower_expr({fun_ext, L, ModE, FunE, ArityE}, Env0, St0) ->
    {M1, Env1, St1} = lower_expr(ModE, Env0, St0),
    {F1, Env2, St2} = lower_expr(FunE, Env1, St1),
    {A1, Env3, St3} = lower_expr(ArityE, Env2, St2),
    {{call_ext, L, erlang, make_fun, [M1, F1, A1]}, Env3, St3};
lower_expr({fun_e, L, SelfName, Clauses}, Env0, St0) ->
    lower_lambda(L, SelfName, Clauses, Env0, St0);
%% Comprehensions
lower_expr({comp, L, Kind, BodyEs, Quals}, Env0, St0) ->
    lower_comp(L, Kind, BodyEs, Quals, Env0, St0);
lower_expr(Other, _Env, _St) ->
    throw({compile_error, {unsupported_expr, Other}}).

lower_expr_list([], Env, St) -> {[], Env, St};
lower_expr_list([E | Rest], Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {Rest1, Env2, St2} = lower_expr_list(Rest, Env1, St1),
    {[E1 | Rest1], Env2, St2}.

all_lit([]) -> true;
all_lit([{lit, _} | T]) -> all_lit(T);
all_lit(_) -> false.

lower_map_fields([], Env, St) -> {[], Env, St};
lower_map_fields([{Op, K, V} | Rest], Env0, St0) ->
    {K1, Env1, St1} = lower_expr(K, Env0, St0),
    {V1, Env2, St2} = lower_expr(V, Env1, St1),
    {Rest1, Env3, St3} = lower_map_fields(Rest, Env2, St2),
    {[{Op, K1, V1} | Rest1], Env3, St3}.

lower_bin_elems([], Env, St) -> {[], Env, St};
lower_bin_elems([{bin_elem, L, Val, Size, Types} | Rest], Env0, St0) ->
    {Spec, DefSize} = normalize_bin_spec(Types, Val),
    {ValIR, Env1, St1} = lower_expr(Val, Env0, St0),
    {SizeIR, Env2, St2} = case Size of
        default -> {DefSize, Env1, St1};
        _ -> lower_expr(Size, Env1, St1)
    end,
    {Rest1, Env3, St3} = lower_bin_elems(Rest, Env2, St2),
    {[{bin_seg, L, ValIR, SizeIR, Spec} | Rest1], Env3, St3}.

normalize_bin_spec(default, {str, _, _}) ->
    {#{type => integer, unit => 1, endian => big, signed => unsigned, is_str => true}, {lit, 8}};
normalize_bin_spec(default, _) ->
    {#{type => integer, unit => 1, endian => big, signed => unsigned, is_str => false}, {lit, 8}};
normalize_bin_spec(Types, Val) ->
    IsStr = case Val of {str, _, _} -> true; _ -> false end,
    Spec0 = lists:foldl(fun
        (integer, M) -> M#{type => integer};
        (float, M) -> M#{type => float};
        (binary, M) -> M#{type => binary};
        (bytes, M) -> M#{type => binary};
        (bitstring, M) -> M#{type => bitstring};
        (bits, M) -> M#{type => bitstring};
        (utf8, M) -> M#{type => utf8};
        (utf16, M) -> M#{type => utf16};
        (utf32, M) -> M#{type => utf32};
        (big, M) -> M#{endian => big};
        (little, M) -> M#{endian => little};
        (native, M) -> M#{endian => native};
        (signed, M) -> M#{signed => signed};
        (unsigned, M) -> M#{signed => unsigned};
        ({unit, U}, M) -> M#{unit => U};
        (_, M) -> M
    end, #{type => integer, endian => big, signed => unsigned, is_str => IsStr}, Types),
    Type = maps:get(type, Spec0),
    Unit = maps:get(unit, Spec0, default_unit(Type)),
    DefSize = default_size(Type),
    {Spec0#{unit => Unit}, DefSize}.

default_unit(binary) -> 8;
default_unit(bitstring) -> 1;
default_unit(utf8) -> 1;
default_unit(utf16) -> 1;
default_unit(utf32) -> 1;
default_unit(_) -> 1.

default_size(integer) -> {lit, 8};
default_size(float) -> {lit, 64};
default_size(binary) -> {lit, all};
default_size(bitstring) -> {lit, all};
default_size(utf8) -> {lit, undefined};
default_size(utf16) -> {lit, undefined};
default_size(utf32) -> {lit, undefined}.

%% ===================================================================
%% Records (Traditional & Native)
%% ===================================================================

is_native_record({remote, _}, _, _) -> true;
is_native_record(wildcard, _, _) -> true;
is_native_record(local, Name, St) ->
    sets:is_element(Name, maps:get(native_rec_names, St)).

native_rec_id({remote, Mod}, Name) -> {remote, Mod, Name};
native_rec_id(wildcard, '_') -> wildcard;
native_rec_id(local, Name) -> {local, Name}.

get_trad_record(Name, L, St) ->
    case maps:find(Name, maps:get(records, St)) of
        {ok, Fs} -> Fs;
        error -> throw({compile_error, {undefined_record, L, Name}})
    end.

record_field_index(Name, Field, L, St) ->
    Fs = get_trad_record(Name, L, St),
    find_field_idx(Fs, Field, 2, L, Name).

find_field_idx([], Field, _, L, Name) ->
    throw({compile_error, {unknown_record_field, L, Name, Field}});
find_field_idx([{Field, _} | _], Field, Idx, _, _) -> Idx;
find_field_idx([_ | T], Field, Idx, L, Name) -> find_field_idx(T, Field, Idx + 1, L, Name).

lower_rec_fields_kv([], Env, St) -> {[], Env, St};
lower_rec_fields_kv([{F, V} | Rest], Env0, St0) ->
    {V1, Env1, St1} = lower_expr(V, Env0, St0),
    {Rest1, Env2, St2} = lower_rec_fields_kv(Rest, Env1, St1),
    {[{F, V1} | Rest1], Env2, St2}.

lower_trad_rec_make(L, Name, Provided, Env0, St0) ->
    DefFields = get_trad_record(Name, L, St0),
    ProvMap = maps:from_list(Provided),
    WildDef = maps:get('_', ProvMap, none),
    {ElemsIR, Env1, St1} = lists:foldl(fun({F, DefAST}, {Acc, E0, S0}) ->
        ValAST = case maps:find(F, ProvMap) of
            {ok, V} -> V;
            error ->
                case WildDef of
                    none ->
                        case DefAST of
                            none -> {atom, L, undefined};
                            _ -> DefAST
                        end;
                    _ -> WildDef
                end
        end,
        {VIR, E1, S1} = lower_expr(ValAST, E0, S0),
        {[VIR | Acc], E1, S1}
    end, {[], Env0, St0}, DefFields),
    {{tuple, [{lit, Name} | lists:reverse(ElemsIR)]}, Env1, St1}.

lower_trad_rec_get(L, Expr, Name, Field, Env0, St0) ->
    DefFields = get_trad_record(Name, L, St0),
    Size = length(DefFields) + 1,
    Idx = record_field_index(Name, Field, L, St0),
    {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
    {RV, St2} = fresh_var(St1),
    {ValV, St3} = fresh_var(St2),
    Pats = [{p_lit, Name} | [if I =:= Idx -> {p_var, ValV}; true -> {p_wild} end
                             || I <- lists:seq(2, Size)]],
    Clauses = [
        {ir_clause, L, [{p_tuple, Pats}], [], {var, ValV}},
        {ir_clause, L, [{p_wild}], [],
         {call_ext, L, erlang, error, [{tuple, [{lit, badrecord}, {var, RV}]}]}}
    ],
    {{bind, RV, E1, {case_e, L, [{var, RV}], Clauses, case_clause}}, Env1, St3}.

lower_trad_rec_upd(L, Expr, Name, Updates, Env0, St0) ->
    DefFields = get_trad_record(Name, L, St0),
    Size = length(DefFields) + 1,
    {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
    {UpdPairs, Env2, St2} = lists:foldl(fun({F, V}, {Acc, Ea, Sa}) ->
        Idx = record_field_index(Name, F, L, Sa),
        {VIR, Eb, Sb} = lower_expr(V, Ea, Sa),
        {[{Idx, VIR} | Acc], Eb, Sb}
    end, {[], Env1, St1}, Updates),
    {RV, St3} = fresh_var(St2),
    %% Check record tag/size then apply setelement chain
    Pats = [{p_lit, Name} | [{p_wild} || _ <- lists:seq(2, Size)]],
    Updated = lists:foldr(fun({Idx, VIR}, AccExpr) ->
        {call_ext, L, erlang, setelement, [{lit, Idx}, AccExpr, VIR]}
    end, {var, RV}, lists:reverse(UpdPairs)),
    Clauses = [
        {ir_clause, L, [{p_tuple, Pats}], [], Updated},
        {ir_clause, L, [{p_wild}], [],
         {call_ext, L, erlang, error, [{tuple, [{lit, badrecord}, {var, RV}]}]}}
    ],
    {{bind, RV, E1, {case_e, L, [{var, RV}], Clauses, case_clause}}, Env2, St3}.

%% ===================================================================
%% Maybe ... Else ... End
%% ===================================================================

lower_maybe(L, Exprs, ElseClauses, Env0, St0) ->
    {ElseIR, St1} = case ElseClauses of
        [] -> {none, St0};
        _ -> lower_clauses(ElseClauses, Env0, St0)
    end,
    {BodyIR, St2} = lower_maybe_seq(L, Exprs, ElseIR, Env0, St1),
    {BodyIR, Env0, St2}.

lower_maybe_seq(L, [{maybe_match, ML, Pat, Expr}], ElseIR, Env0, St0) ->
    {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
    {P1, _Env2, St2} = lower_pat(Pat, Env1, St1),
    {ResV, St3} = fresh_var(St2),
    {FailV, St4} = fresh_var(St3),
    FailBody = make_maybe_fail(L, FailV, ElseIR),
    Clauses = [
        {ir_clause, ML, [{p_alias, {p_var, ResV}, P1}], [], {var, ResV}},
        {ir_clause, ML, [{p_var, FailV}], [], FailBody}
    ],
    {{case_e, ML, [E1], Clauses, case_clause}, St4};
lower_maybe_seq(_L, [E], _ElseIR, Env0, St0) ->
    {E1, _Env1, St1} = lower_expr(E, Env0, St0),
    {E1, St1};
lower_maybe_seq(L, [{maybe_match, ML, Pat, Expr} | Rest], ElseIR, Env0, St0) ->
    {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
    {P1, Env2, St2} = lower_pat(Pat, Env1, St1),
    {RestIR, St3} = lower_maybe_seq(L, Rest, ElseIR, Env2, St2),
    {FailV, St4} = fresh_var(St3),
    FailBody = make_maybe_fail(L, FailV, ElseIR),
    Clauses = [
        {ir_clause, ML, [P1], [], RestIR},
        {ir_clause, ML, [{p_var, FailV}], [], FailBody}
    ],
    {{case_e, ML, [E1], Clauses, case_clause}, St4};
lower_maybe_seq(L, [E | Rest], ElseIR, Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {E2, St2} = lower_maybe_seq(L, Rest, ElseIR, Env1, St1),
    {{seq, E1, E2}, St2}.

make_maybe_fail(_L, FailV, none) ->
    {var, FailV};
make_maybe_fail(L, FailV, ElseClauses) ->
    {case_e, L, [{var, FailV}], ElseClauses, else_clause}.

%% ===================================================================
%% Catch Clauses for try ... catch
%% ===================================================================

lower_catch_clauses(Clauses, Env0, St0) ->
    lists:mapfoldl(fun({clause, Line, [{catch_pat, _, CP, RP, SP}], Guards, Body}, S0) ->
        {CP1, Env1, S1} = lower_pat(CP, Env0, S0),
        {RP1, Env2, S2} = lower_pat(RP, Env1, S1),
        {SP1, Env3, S3} = lower_pat(SP, Env2, S2),
        {G1, S4} = lower_guard_seq(Guards, Env3, S3),
        {B1, _Env4, S5} = lower_seq(Body, Env3, S4),
        {{ir_clause, Line, [CP1, RP1, SP1], G1, B1}, S5}
    end, St0, Clauses).

%% ===================================================================
%% Lambda / Closure Conversion
%% ===================================================================

lower_lambda(L, SelfName, Clauses, Env0, St0) ->
    {clause, _, FirstPats, _, _} = hd(Clauses),
    Arity = length(FirstPats),
    %% Find outer variables actually referenced inside Clauses
    UsedNames = collect_used_vars_clauses(Clauses),
    OuterFreeNames = lists:sort([Name || Name <- maps:keys(Env0),
                                         Name =/= SelfName,
                                         sets:is_element(Name, UsedNames)]),
    FreeVarIds = [maps:get(Name, Env0) || Name <- OuterFreeNames],
    {LiftName, St1} = fresh_lift_name("fun", St0),
    %% Build lifted function in fresh variable namespace
    SavedNextVar = maps:get(next_var, St1),
    St2 = St1#{next_var => 1},
    {ArgParams, St3} = fresh_vars(Arity, St2),
    {FreeParams, St4} = fresh_vars(length(OuterFreeNames), St3),
    LiftEnv0 = maps:from_list(lists:zip(OuterFreeNames, FreeParams)),
    {LiftEnv1, SelfBind, St5} = case SelfName of
        none -> {LiftEnv0, none, St4};
        _ ->
            {SelfId, Sa} = fresh_var(St4),
            {LiftEnv0#{SelfName => SelfId},
             {SelfId, {make_fun, L, LiftName, Arity, FreeParams}}, Sa}
    end,
    {IRClauses, St6} = lists:mapfoldl(fun({clause, _, Pats, _, _} = C, S) ->
        lower_clause(C, shadow(Pats, LiftEnv1), S)
    end, St5, Clauses),
    CaseBody = {case_e, L, [{var, P} || P <- ArgParams], IRClauses, function_clause},
    FullBody = case SelfBind of
        none -> CaseBody;
        {SId, SExpr} -> {bind, SId, SExpr, CaseBody}
    end,
    LiftFn = #{
        name => LiftName,
        arity => Arity + length(FreeParams),
        line => L,
        params => ArgParams ++ FreeParams,
        body => FullBody
    },
    St7 = add_lifted(LiftFn, St6#{next_var => SavedNextVar}),
    {{make_fun, L, LiftName, Arity, FreeVarIds}, Env0, St7}.

%% The variables in the head of a fun or in the pattern of a generator are new ones, even if
%% there are others with the same names around. Those remain as {outer, Name}, as the sizes of
%% binaries and the keys of maps in the patterns are from outside.
shadow(Pats, Env) ->
    lists:foldl(fun(Name, E) ->
        case maps:take(Name, E) of
            {Id, E1} -> E1#{{outer, Name} => Id};
            error -> E
        end
    end, Env, lists:foldl(fun pattern_names/2, [], Pats)).

%% What the expressions in a pattern see.
outside(Env) -> maps:fold(fun({outer, Name}, Id, E) -> E#{Name => Id}; (_, _, E) -> E end, Env, Env).

%% What the guards and the body see.
visible(Env) -> maps:filter(fun({outer, _}, _) -> false; (_, _) -> true end, Env).

pattern_names({var, _, Name}, Acc) -> [Name | Acc];
pattern_names({tuple, _, Ps}, Acc) -> lists:foldl(fun pattern_names/2, Acc, Ps);
pattern_names({cons, _, H, T}, Acc) -> pattern_names(T, pattern_names(H, Acc));
pattern_names({match, _, A, B}, Acc) -> pattern_names(B, pattern_names(A, Acc));
pattern_names({binop, _, '++', _, T}, Acc) -> pattern_names(T, Acc);
pattern_names({map, _, none, Fields}, Acc) -> lists:foldl(fun({_, _, V}, A) -> pattern_names(V, A) end, Acc, Fields);
pattern_names({map_kv, K, V}, Acc) -> pattern_names(V, pattern_names(K, Acc));
pattern_names({bin, _, Elems}, Acc) -> lists:foldl(fun({bin_elem, _, V, _, _}, A) -> pattern_names(V, A) end, Acc, Elems);
pattern_names({rec_make, _, _, _, Fields}, Acc) -> lists:foldl(fun({_, V}, A) -> pattern_names(V, A) end, Acc, Fields);
pattern_names(_, Acc) -> Acc.

%% Conservative free-variable collector on AST
collect_used_vars_clauses(Clauses) ->
    lists:foldl(fun({clause, _, Pats, Guards, Body}, Acc) ->
        S1 = collect_vars_list(Pats, Acc),
        S2 = lists:foldl(fun(Conj, A) -> collect_vars_list(Conj, A) end, S1, Guards),
        collect_vars_list(Body, S2)
    end, sets:new(), Clauses).

collect_vars_list(Es, Acc) ->
    lists:foldl(fun collect_vars/2, Acc, Es).

collect_vars({var, _, '_'}, Acc) -> Acc;
collect_vars({var, _, Name}, Acc) -> sets:add_element(Name, Acc);
collect_vars({tuple, _, Es}, Acc) -> collect_vars_list(Es, Acc);
collect_vars({cons, _, H, T}, Acc) -> collect_vars(T, collect_vars(H, Acc));
collect_vars({block, _, Es}, Acc) -> collect_vars_list(Es, Acc);
collect_vars({match, _, P, E}, Acc) -> collect_vars(E, collect_vars(P, Acc));
collect_vars({maybe_match, _, P, E}, Acc) -> collect_vars(E, collect_vars(P, Acc));
collect_vars({unop, _, _, E}, Acc) -> collect_vars(E, Acc);
collect_vars({binop, _, _, A, B}, Acc) -> collect_vars(B, collect_vars(A, Acc));
collect_vars({catch_e, _, E}, Acc) -> collect_vars(E, Acc);
collect_vars({map, _, Base, Fs}, Acc) ->
    A1 = case Base of none -> Acc; _ -> collect_vars(Base, Acc) end,
    lists:foldl(fun({_, K, V}, A) -> collect_vars(V, collect_vars(K, A)) end, A1, Fs);
collect_vars({bin, _, Elems}, Acc) ->
    lists:foldl(fun({bin_elem, _, V, Sz, _}, A) ->
        A1 = collect_vars(V, A),
        case Sz of default -> A1; _ -> collect_vars(Sz, A1) end
    end, Acc, Elems);
collect_vars({rec_make, _, _, _, Fs}, Acc) ->
    lists:foldl(fun({_, V}, A) -> collect_vars(V, A) end, Acc, Fs);
collect_vars({rec_upd, _, E, _, _, Fs}, Acc) ->
    lists:foldl(fun({_, V}, A) -> collect_vars(V, A) end, collect_vars(E, Acc), Fs);
collect_vars({rec_get, _, E, _, _, _}, Acc) -> collect_vars(E, Acc);
collect_vars({call, _, Callee, Args}, Acc) ->
    A1 = case Callee of
        {local, _} -> Acc;
        {remote, M, F} -> collect_vars(F, collect_vars(M, Acc));
        {expr, E} -> collect_vars(E, Acc)
    end,
    collect_vars_list(Args, A1);
collect_vars({case_e, _, E, Cs}, Acc) ->
    sets:union(collect_vars(E, Acc), collect_used_vars_clauses(Cs));
collect_vars({if_e, _, Cs}, Acc) ->
    sets:union(Acc, collect_used_vars_clauses(Cs));
collect_vars({receive_e, _, Cs, TO}, Acc) ->
    A1 = sets:union(Acc, collect_used_vars_clauses(Cs)),
    case TO of
        none -> A1;
        {TE, AB} -> collect_vars_list(AB, collect_vars(TE, A1))
    end;
collect_vars({try_e, _, B, Of, Ca, Af}, Acc) ->
    A1 = collect_vars_list(B, Acc),
    A2 = sets:union(A1, collect_used_vars_clauses(Of)),
    A3 = sets:union(A2, collect_used_vars_clauses(Ca)),
    collect_vars_list(Af, A3);
collect_vars({maybe_e, _, B, El}, Acc) ->
    sets:union(collect_vars_list(B, Acc), collect_used_vars_clauses(El));
collect_vars({catch_pat, _, C, R, S}, Acc) ->
    collect_vars(S, collect_vars(R, collect_vars(C, Acc)));
collect_vars({fun_ext, _, M, F, A}, Acc) ->
    collect_vars(A, collect_vars(F, collect_vars(M, Acc)));
collect_vars({fun_e, _, _, Cs}, Acc) ->
    sets:union(Acc, collect_used_vars_clauses(Cs));
collect_vars({comp, _, Kind, BodyEs, Quals}, Acc) ->
    A1 = case Kind of
        map -> lists:foldl(fun({_, K, V}, A) -> collect_vars(V, collect_vars(K, A)) end, Acc, BodyEs);
        _ -> collect_vars_list(BodyEs, Acc)
    end,
    collect_vars_quals(Quals, A1);
collect_vars(_, Acc) -> Acc.

collect_vars_quals([], Acc) -> Acc;
collect_vars_quals([{gen, map, _, {map_kv, K, V}, Src} | T], Acc) ->
    collect_vars_quals(T, collect_vars(Src, collect_vars(V, collect_vars(K, Acc))));
collect_vars_quals([{gen, _, _, P, Src} | T], Acc) ->
    collect_vars_quals(T, collect_vars(Src, collect_vars(P, Acc)));
collect_vars_quals([{zip, Qs} | T], Acc) ->
    collect_vars_quals(T, collect_vars_quals(Qs, Acc));
collect_vars_quals([{filter, E} | T], Acc) ->
    collect_vars_quals(T, collect_vars(E, Acc)).

%% ===================================================================
%% Comprehensions (List, Binary, Map, Multi-Valued, Strict, Zip, Assign)
%% ===================================================================

lower_comp(L, list, BodyEs, Quals, Env0, St0) ->
    {ResIR, St1} = lower_comp_loop(L, list, BodyEs, Quals, Env0, {lit, []}, St0),
    {{call_ext, L, lists, reverse, [ResIR, {lit, []}]}, Env0, St1};
lower_comp(L, bin, BodyEs, Quals, Env0, St0) ->
    {ResIR, St1} = lower_comp_loop(L, bin, BodyEs, Quals, Env0, {lit, []}, St0),
    {{call_ext, L, erlang, list_to_bitstring, [{call_ext, L, lists, reverse, [ResIR, {lit, []}]}]}, Env0, St1};
lower_comp(L, map, BodyEs, Quals, Env0, St0) ->
    {ResIR, St1} = lower_comp_loop(L, map, BodyEs, Quals, Env0, {map_new, L, []}, St0),
    {ResIR, Env0, St1}.

%% Push the elements onto the reversed accumulator, evaluating them left to right
lower_comp_elems([E], Env, AccIR, St0) ->
    {EIR, _, St1} = lower_expr(E, Env, St0),
    {{cons, EIR, AccIR}, St1};
lower_comp_elems([E | Es], Env, AccIR, St0) ->
    {EIR, _, St1} = lower_expr(E, Env, St0),
    {V, St2} = fresh_var(St1),
    {Rest, St3} = lower_comp_elems(Es, Env, {cons, {var, V}, AccIR}, St2),
    {{bind, V, EIR, Rest}, St3}.

%% Base case: no more qualifiers -> add BodyEs into AccIR
lower_comp_loop(L, map, BodyEs, [], Env, AccIR, St0) ->
    {Pairs, _, St1} = lower_map_fields(BodyEs, Env, St0),
    {{map_put, L, AccIR, Pairs}, St1};
lower_comp_loop(_L, _Kind, BodyEs, [], Env, AccIR, St0) ->
    lower_comp_elems(BodyEs, Env, AccIR, St0);

%% Filter or compr_assign (OTP 29: P = E inside qualifiers)
lower_comp_loop(L, Kind, BodyEs, [{filter, {match, ML, Pat, Expr}} | RestQ], Env0, AccIR, St0) ->
    {EIR, Env1, St1} = lower_expr(Expr, Env0, St0),
    {PIR, Env2, St2} = lower_pat(Pat, Env1, St1),
    {InnerIR, St3} = lower_comp_loop(L, Kind, BodyEs, RestQ, Env2, AccIR, St2),
    {{seq, {match, ML, PIR, EIR}, InnerIR}, St3};
lower_comp_loop(L, Kind, BodyEs, [{filter, FilterE} | RestQ], Env0, AccIR, St0) ->
    case is_guard_filter(FilterE, St0) of
        true ->
            {GIR, St1} = lower_guard_expr(FilterE, Env0, St0),
            {InnerIR, St2} = lower_comp_loop(L, Kind, BodyEs, RestQ, Env0, AccIR, St1),
            Clauses = [
                {ir_clause, L, [], [[GIR]], InnerIR},
                {ir_clause, L, [], [], AccIR}
            ],
            {{case_e, L, [], Clauses, if_clause}, St2};
        false ->
            {FIR, Env1, St1} = lower_expr(FilterE, Env0, St0),
            {InnerIR, St2} = lower_comp_loop(L, Kind, BodyEs, RestQ, Env1, AccIR, St1),
            {BadV, St3} = fresh_var(St2),
            Clauses = [
                {ir_clause, L, [{p_lit, true}], [], InnerIR},
                {ir_clause, L, [{p_lit, false}], [], AccIR},
                {ir_clause, L, [{p_var, BadV}], [],
                 {call_ext, L, erlang, error, [{tuple, [{lit, bad_filter}, {var, BadV}]}]}}
            ],
            {{case_e, L, [FIR], Clauses, case_clause}, St3}
    end;

%% List generator: P <- Src / P <:- Src
lower_comp_loop(L, Kind, BodyEs, [{gen, list, Strict, Pat, SrcE} | RestQ], Env0, AccIR, St0) ->
    {SrcIR, _, St1} = lower_expr(SrcE, Env0, St0),
    FreeNames = lists:sort(maps:keys(Env0)),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("lc", St1),
    SavedNV = maps:get(next_var, St2),
    St3 = St2#{next_var => 1},
    {ListP, St4} = fresh_var(St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = maps:from_list(lists:zip(FreeNames, FreePs)),
    {TailP, St7} = fresh_var(St6),
    {HeadP, St8} = fresh_var(St7),
    {PatIR, PatEnv, St9} = lower_pat(Pat, shadow([Pat], LiftEnv0), St8),
    LiftEnv1 = visible(PatEnv),
    {NextAccIR, St10} = lower_comp_loop(L, Kind, BodyEs, RestQ, LiftEnv1, {var, AccP}, St9),
    RecArgs = fun(AExpr) -> [{var, TailP}, AExpr | [{var, FP} || FP <- FreePs]] end,
    RecCall = {call_local, L, LiftName, 2 + length(FreePs), RecArgs(NextAccIR)},
    SkipCall = case Strict of
        relaxed -> {call_local, L, LiftName, 2 + length(FreePs), RecArgs({var, AccP})};
        strict -> {call_ext, L, erlang, error, [{tuple, [{lit, badmatch}, {var, HeadP}]}]}
    end,
    {BadGenV, St11} = fresh_var(St10),
    Clauses = [
        {ir_clause, L, [{p_cons, PatIR, {p_var, TailP}}], [], RecCall},
        {ir_clause, L, [{p_cons, {p_var, HeadP}, {p_var, TailP}}], [], SkipCall},
        {ir_clause, L, [{p_lit, []}], [], {var, AccP}},
        {ir_clause, L, [{p_var, BadGenV}], [],
         {call_ext, L, erlang, error, [{tuple, [{lit, bad_generator}, {var, BadGenV}]}]}}
    ],
    LiftFn = #{
        name => LiftName,
        arity => 2 + length(FreePs),
        line => L,
        params => [ListP, AccP | FreePs],
        body => {case_e, L, [{var, ListP}], Clauses, case_clause}
    },
    St12 = add_lifted(LiftFn, St11#{next_var => SavedNV}),
    {{call_local, L, LiftName, 2 + length(FreeVals), [SrcIR, AccIR | FreeVals]}, St12};

%% Map generator: K := V <- Map / K := V <:- Map
lower_comp_loop(L, Kind, BodyEs, [{gen, map, Strict, {map_kv, KPat, VPat}, SrcE} | RestQ], Env0, AccIR, St0) ->
    {SrcIR, _, St1} = lower_expr(SrcE, Env0, St0),
    FreeNames = lists:sort(maps:keys(Env0)),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("mc", St1),
    SavedNV = maps:get(next_var, St2),
    St3 = St2#{next_var => 1},
    {IterP, St4} = fresh_var(St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = maps:from_list(lists:zip(FreeNames, FreePs)),
    {NextIterV, St7} = fresh_var(St6),
    {KRawV, St8} = fresh_var(St7),
    {VRawV, St9} = fresh_var(St8),
    {KPatIR, LiftEnv1, St10} = lower_pat(KPat, shadow([KPat, VPat], LiftEnv0), St9),
    {VPatIR, PatEnv, St11} = lower_pat(VPat, LiftEnv1, St10),
    LiftEnv2 = visible(PatEnv),
    {NextAccIR, St12} = lower_comp_loop(L, Kind, BodyEs, RestQ, LiftEnv2, {var, AccP}, St11),
    RecArgs = fun(AExpr) -> [{var, NextIterV}, AExpr | [{var, FP} || FP <- FreePs]] end,
    RecCall = {call_local, L, LiftName, 2 + length(FreePs), RecArgs(NextAccIR)},
    SkipCall = case Strict of
        relaxed -> {call_local, L, LiftName, 2 + length(FreePs), RecArgs({var, AccP})};
        strict -> {call_ext, L, erlang, error, [{tuple, [{lit, badmatch}, {tuple, [{var, KRawV}, {var, VRawV}]}]}]}
    end,
    NextCall = {call_ext, L, maps, next, [{var, IterP}]},
    Clauses = [
        {ir_clause, L, [{p_tuple, [KPatIR, VPatIR, {p_var, NextIterV}]}], [], RecCall},
        {ir_clause, L, [{p_tuple, [{p_var, KRawV}, {p_var, VRawV}, {p_var, NextIterV}]}], [], SkipCall},
        {ir_clause, L, [{p_lit, none}], [], {var, AccP}}
    ],
    LiftFn = #{
        name => LiftName,
        arity => 2 + length(FreePs),
        line => L,
        params => [IterP, AccP | FreePs],
        body => {case_e, L, [NextCall], Clauses, case_clause}
    },
    St13 = add_lifted(LiftFn, St12#{next_var => SavedNV}),
    %% Check Src is map or valid map iterator; call maps:iterator(Src) if map
    {SrcV, St14} = fresh_var(St13),
    InitIter = {bind, SrcV, SrcIR,
        {case_e, L, [{call_ext, L, erlang, is_map, [{var, SrcV}]}], [
            {ir_clause, L, [{p_lit, true}], [],
             {call_ext, L, maps, iterator, [{var, SrcV}]}},
            {ir_clause, L, [{p_lit, false}], [],
             {case_e, L, [{call_ext, L, maps, is_iterator_valid, [{var, SrcV}]}], [
                 {ir_clause, L, [{p_lit, true}], [], {var, SrcV}},
                 {ir_clause, L, [{p_lit, false}], [],
                  {call_ext, L, erlang, error, [{tuple, [{lit, bad_generator}, {var, SrcV}]}]}}
             ], case_clause}}
        ], case_clause}},
    {{call_local, L, LiftName, 2 + length(FreeVals), [InitIter, AccIR | FreeVals]}, St14};

%% Binary generator: <<Segs>> <= Bin / <<Segs>> <=:- Bin
lower_comp_loop(L, Kind, BodyEs, [{gen, bin, Strict, {bin, BL, Segs}, SrcE} | RestQ], Env0, AccIR, St0) ->
    {SrcIR, _, St1} = lower_expr(SrcE, Env0, St0),
    FreeNames = lists:sort(maps:keys(Env0)),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("bc", St1),
    SavedNV = maps:get(next_var, St2),
    St3 = St2#{next_var => 1},
    {BinP, St4} = fresh_var(St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = maps:from_list(lists:zip(FreeNames, FreePs)),
    {RestBinV, St7} = fresh_var(St6),
    RestSeg = {bin_elem, BL, {var, BL, '__kylix_brest'}, default, [bitstring]},
    FullPatAST = {bin, BL, Segs ++ [RestSeg]},
    {PatIR, PatEnv, St8} = lower_pat(FullPatAST, shadow([FullPatAST], LiftEnv0), St7),
    LiftEnv1 = visible(PatEnv),
    RestId = maps:get('__kylix_brest', LiftEnv1),
    {NextAccIR, St9} = lower_comp_loop(L, Kind, BodyEs, RestQ, maps:remove('__kylix_brest', LiftEnv1), {var, AccP}, St8),
    RecCall = {call_local, L, LiftName, 2 + length(FreePs), [{var, RestId}, NextAccIR | [{var, FP} || FP <- FreePs]]},
    EndClause = case Strict of
        relaxed ->
            {ir_clause, L, [{p_wild}], [], {var, AccP}};
        strict ->
            {ir_clause, L, [{p_lit, <<>>}], [], {var, AccP}}
    end,
    FailClauses = case Strict of
        relaxed -> [EndClause];
        strict ->
            [EndClause,
             {ir_clause, L, [{p_var, RestBinV}], [],
              {call_ext, L, erlang, error, [{tuple, [{lit, badmatch}, {var, RestBinV}]}]}}]
    end,
    Clauses = [{ir_clause, L, [PatIR], [], RecCall} | FailClauses],
    LiftFn = #{
        name => LiftName,
        arity => 2 + length(FreePs),
        line => L,
        params => [BinP, AccP | FreePs],
        body => {case_e, L, [{var, BinP}], Clauses, case_clause}
    },
    St10 = add_lifted(LiftFn, St9#{next_var => SavedNV}),
    {{call_local, L, LiftName, 2 + length(FreeVals), [SrcIR, AccIR | FreeVals]}, St10};

%% Zip generator (OTP 28/29): Q1 && Q2 && ...
lower_comp_loop(L, Kind, BodyEs, [{zip, ZipQs} | RestQ], Env0, AccIR, St0) ->
    %% Convert each zipped generator source to a list/iterator, step in lockstep!
    {SrcIRs, St1} = lists:mapfoldl(fun({gen, GKind, _, _, SrcE}, S0) ->
        {SIR, _, S1} = lower_expr(SrcE, Env0, S0),
        Conv = case GKind of
            map -> {call_ext, L, maps, to_list, [SIR]};
            list -> SIR;
            bin -> SIR
        end,
        {Conv, S1}
    end, St0, ZipQs),
    FreeNames = lists:sort(maps:keys(Env0)),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("zc", St1),
    SavedNV = maps:get(next_var, St2),
    St3 = St2#{next_var => 1},
    NumZ = length(ZipQs),
    {SrcPs, St4} = fresh_vars(NumZ, St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = shadow([P || {gen, _, _, P, _} <- ZipQs], maps:from_list(lists:zip(FreeNames, FreePs))),
    {StepInfo, LiftEnv1, St7} = lists:foldl(fun({gen, GKind, Strict, Pat, _}, {AccL, E0, S0}) ->
        {TailV, S1} = fresh_var(S0),
        {HeadV, S2} = fresh_var(S1),
        case GKind of
            map ->
                {map_kv, KP, VP} = Pat,
                {KPIR, E1, S3} = lower_pat(KP, E0, S2),
                {VPIR, E2, S4} = lower_pat(VP, E1, S3),
                {[{list, Strict, {p_cons, {p_tuple, [KPIR, VPIR]}, {p_var, TailV}},
                   {p_cons, {p_var, HeadV}, {p_var, TailV}}, TailV, HeadV} | AccL], E2, S4};
            list ->
                {PIR, E1, S3} = lower_pat(Pat, E0, S2),
                {[{list, Strict, {p_cons, PIR, {p_var, TailV}},
                   {p_cons, {p_var, HeadV}, {p_var, TailV}}, TailV, HeadV} | AccL], E1, S3};
            bin ->
                {bin, BL, Segs} = Pat,
                RN = list_to_atom("__kylix_zbr_" ++ integer_to_list(TailV)),
                FullPat = {bin, BL, Segs ++ [{bin_elem, BL, {var, BL, RN}, default, [bitstring]}]},
                {PIR, E1, S3} = lower_pat(FullPat, E0, S2),
                RId = maps:get(RN, E1),
                {[{bin, Strict, PIR, {p_var, HeadV}, RId, HeadV} | AccL], maps:remove(RN, E1), S3}
        end
    end, {[], LiftEnv0, St6}, ZipQs),
    Steps = lists:reverse(StepInfo),
    {NextAccIR, St8} = lower_comp_loop(L, Kind, BodyEs, RestQ, visible(LiftEnv1), {var, AccP}, St7),
    NextSrcArgs = [{var, TV} || {_, _, _, _, TV, _} <- Steps],
    RecCall = {call_local, L, LiftName, NumZ + 1 + length(FreePs),
               NextSrcArgs ++ [NextAccIR | [{var, FP} || FP <- FreePs]]},
    SkipCall = {call_local, L, LiftName, NumZ + 1 + length(FreePs),
                NextSrcArgs ++ [{var, AccP} | [{var, FP} || FP <- FreePs]]},
    MatchPats = [MP || {_, _, MP, _, _, _} <- Steps],
    SkipPats = [SP || {_, _, _, SP, _, _} <- Steps],
    EmptyPats = [case GK of bin -> {p_lit, <<>>}; _ -> {p_lit, []} end || {GK, _, _, _, _, _} <- Steps],
    AnyStrict = lists:any(fun({_, S, _, _, _, _}) -> S =:= strict end, Steps),
    BadGens = {call_ext, L, erlang, error,
               [{tuple, [{lit, bad_generators}, {tuple, [{var, P} || P <- SrcPs]}]}]},
    Clauses = [
        {ir_clause, L, MatchPats, [], RecCall},
        {ir_clause, L, EmptyPats, [], {var, AccP}}
    ] ++ case AnyStrict of
        true -> [{ir_clause, L, [{p_wild} || _ <- SrcPs], [], BadGens}];
        false -> [
            {ir_clause, L, SkipPats, [], SkipCall},
            {ir_clause, L, [{p_wild} || _ <- SrcPs], [], BadGens}
        ]
    end,
    LiftFn = #{
        name => LiftName,
        arity => NumZ + 1 + length(FreePs),
        line => L,
        params => SrcPs ++ [AccP | FreePs],
        body => {case_e, L, [{var, P} || P <- SrcPs], Clauses, case_clause}
    },
    St9 = add_lifted(LiftFn, St8#{next_var => SavedNV}),
    {{call_local, L, LiftName, NumZ + 1 + length(FreeVals), SrcIRs ++ [AccIR | FreeVals]}, St9}.

%% ===================================================================
%% Guard Filter Detection (Erlang treats guard-legal filters as guards)
%% ===================================================================

is_guard_filter({atom, _, _}, _) -> true;
is_guard_filter({int, _, _}, _) -> true;
is_guard_filter({float, _, _}, _) -> true;
is_guard_filter({str, _, _}, _) -> true;
is_guard_filter({bin_lit, _, _}, _) -> true;
is_guard_filter({bin, _, Elems}, _) -> const_bin(Elems) =/= none;
is_guard_filter({nil, _}, _) -> true;
is_guard_filter({var, _, _}, _) -> true;
is_guard_filter({tuple, _, Es}, St) -> lists:all(fun(E) -> is_guard_filter(E, St) end, Es);
is_guard_filter({cons, _, H, T}, St) -> is_guard_filter(H, St) andalso is_guard_filter(T, St);
is_guard_filter({unop, _, _, E}, St) -> is_guard_filter(E, St);
is_guard_filter({binop, _, Op, A, B}, St) when Op =/= '++', Op =/= '--', Op =/= '!' ->
    is_guard_filter(A, St) andalso is_guard_filter(B, St);
is_guard_filter({rec_idx, _, _, _}, _) -> true;
is_guard_filter({rec_get, _, E, _, _, _}, St) -> is_guard_filter(E, St);
is_guard_filter({call, _, {local, F}, Args}, St) ->
    A = length(Args),
    (not sets:is_element({F, A}, maps:get(locals, St)))
        andalso is_guard_bif(F, A)
        andalso lists:all(fun(E) -> is_guard_filter(E, St) end, Args);
is_guard_filter({call, _, {remote, {atom, _, erlang}, {atom, _, F}}, Args}, St) ->
    is_guard_bif(F, length(Args)) andalso lists:all(fun(E) -> is_guard_filter(E, St) end, Args);
is_guard_filter(_, _) -> false.

is_guard_bif(abs, 1) -> true;
is_guard_bif(binary_part, 2) -> true;
is_guard_bif(binary_part, 3) -> true;
is_guard_bif(bit_size, 1) -> true;
is_guard_bif(byte_size, 1) -> true;
is_guard_bif(ceil, 1) -> true;
is_guard_bif(element, 2) -> true;
is_guard_bif(float, 1) -> true;
is_guard_bif(floor, 1) -> true;
is_guard_bif(hd, 1) -> true;
is_guard_bif(is_atom, 1) -> true;
is_guard_bif(is_binary, 1) -> true;
is_guard_bif(is_bitstring, 1) -> true;
is_guard_bif(is_boolean, 1) -> true;
is_guard_bif(is_float, 1) -> true;
is_guard_bif(is_function, 1) -> true;
is_guard_bif(is_function, 2) -> true;
is_guard_bif(is_integer, 1) -> true;
is_guard_bif(is_integer, 3) -> true;
is_guard_bif(is_list, 1) -> true;
is_guard_bif(is_map, 1) -> true;
is_guard_bif(is_map_key, 2) -> true;
is_guard_bif(is_number, 1) -> true;
is_guard_bif(is_pid, 1) -> true;
is_guard_bif(is_port, 1) -> true;
is_guard_bif(is_record, 1) -> true;
is_guard_bif(is_record, 2) -> true;
is_guard_bif(is_record, 3) -> true;
is_guard_bif(is_reference, 1) -> true;
is_guard_bif(is_tuple, 1) -> true;
is_guard_bif(length, 1) -> true;
is_guard_bif(map_get, 2) -> true;
is_guard_bif(map_size, 1) -> true;
is_guard_bif(max, 2) -> true;
is_guard_bif(min, 2) -> true;
is_guard_bif(node, 0) -> true;
is_guard_bif(node, 1) -> true;
is_guard_bif(round, 1) -> true;
is_guard_bif(self, 0) -> true;
is_guard_bif(size, 1) -> true;
is_guard_bif(tl, 1) -> true;
is_guard_bif(trunc, 1) -> true;
is_guard_bif(tuple_size, 1) -> true;
is_guard_bif(_, _) -> false.

%% ===================================================================
%% Pattern Lowering
%% ===================================================================

lower_pats([], Env, St) -> {[], Env, St};
lower_pats([P | Rest], Env0, St0) ->
    {P1, Env1, St1} = lower_pat(P, Env0, St0),
    {Rest1, Env2, St2} = lower_pats(Rest, Env1, St1),
    {[P1 | Rest1], Env2, St2}.

lower_pat({var, _, '_'}, Env, St) -> {{p_wild}, Env, St};
lower_pat({var, _, Name}, Env, St) ->
    case maps:find(Name, Env) of
        {ok, Id} -> {{p_bound, Id}, Env, St};
        error ->
            {Id, St1} = fresh_var(St),
            {{p_var, Id}, Env#{Name => Id}, St1}
    end;
lower_pat({atom, _, A}, Env, St) -> {{p_lit, A}, Env, St};
lower_pat({int, _, N}, Env, St) -> {{p_lit, N}, Env, St};
lower_pat({float, _, F}, Env, St) -> {{p_lit, F}, Env, St};
lower_pat({str, _, S}, Env, St) -> {{p_lit, S}, Env, St};
lower_pat({bin_lit, _, B}, Env, St) -> {{p_lit, B}, Env, St};
lower_pat({nil, _}, Env, St) -> {{p_lit, []}, Env, St};
lower_pat({unop, _, '-', {int, _, N}}, Env, St) -> {{p_lit, -N}, Env, St};
lower_pat({unop, _, '+', {int, _, N}}, Env, St) -> {{p_lit, N}, Env, St};
lower_pat({unop, _, '-', {float, _, F}}, Env, St) -> {{p_lit, -F}, Env, St};
lower_pat({unop, _, '+', {float, _, F}}, Env, St) -> {{p_lit, F}, Env, St};
lower_pat({unop, _, _, _} = E, Env, St) -> {{p_lit, eval_const(E)}, Env, St};
lower_pat({binop, _, '++', {str, _, S}, Tail}, Env0, St0) ->
    {T1, Env1, St1} = lower_pat(Tail, Env0, St0),
    Pat = lists:foldr(fun(C, Acc) -> {p_cons, {p_lit, C}, Acc} end, T1, S),
    {Pat, Env1, St1};
lower_pat({binop, _, '++', {nil, _}, Tail}, Env, St) ->
    lower_pat(Tail, Env, St);
lower_pat({binop, _, '++', {cons, L, H, T}, Tail}, Env, St) ->
    lower_pat({cons, L, H, {binop, L, '++', T, Tail}}, Env, St);
lower_pat({binop, _, _, _, _} = E, Env, St) ->
    {{p_lit, eval_const(E)}, Env, St};
lower_pat({tuple, _, Ps}, Env0, St0) ->
    {Ps1, Env1, St1} = lower_pats(Ps, Env0, St0),
    {{p_tuple, Ps1}, Env1, St1};
lower_pat({cons, _, H, T}, Env0, St0) ->
    {H1, Env1, St1} = lower_pat(H, Env0, St0),
    {T1, Env2, St2} = lower_pat(T, Env1, St1),
    {{p_cons, H1, T1}, Env2, St2};
lower_pat({match, _, P1, P2}, Env0, St0) ->
    {P1IR, Env1, St1} = lower_pat(P1, Env0, St0),
    {P2IR, Env2, St2} = lower_pat(P2, Env1, St1),
    {{p_alias, P1IR, P2IR}, Env2, St2};
lower_pat({map, _, none, Fields}, Env0, St0) ->
    {FsIR, Env1, St1} = lists:foldl(fun({_, K, V}, {Acc, E0, S0}) ->
        {KIR, _, S1} = lower_expr(K, outside(E0), S0),
        {VPIR, E2, S2} = lower_pat(V, E0, S1),
        {[{KIR, VPIR} | Acc], E2, S2}
    end, {[], Env0, St0}, Fields),
    {{p_map, lists:reverse(FsIR)}, Env1, St1};
lower_pat({bin, _, Elems}, Env0, St0) ->
    case const_bin(Elems) of
        none ->
            {SegsIR, Env1, St1} = lower_bin_pat_elems(Elems, outside(Env0), Env0, St0),
            {{p_bin, SegsIR}, Env1, St1};
        B -> {{p_lit, B}, Env0, St0}
    end;
lower_pat({rec_idx, L, Name, Field}, Env, St) ->
    {{p_lit, record_field_index(Name, Field, L, St)}, Env, St};
lower_pat({rec_make, L, ModOrLoc, Name, Fields}, Env0, St0) ->
    case is_native_record(ModOrLoc, Name, St0) of
        true ->
            {FsIR, Env1, St1} = lists:foldl(fun({F, P}, {Acc, E0, S0}) ->
                {PIR, E1, S1} = lower_pat(P, E0, S0),
                {[{F, PIR} | Acc], E1, S1}
            end, {[], Env0, St0}, Fields),
            {{p_nrec, native_rec_id(ModOrLoc, Name), lists:reverse(FsIR)}, Env1, St1};
        false ->
            DefFields = get_trad_record(Name, L, St0),
            ProvMap = maps:from_list(Fields),
            WildPat = maps:get('_', ProvMap, {var, L, '_'}),
            {PsIR, Env1, St1} = lists:foldl(fun({F, _}, {Acc, E0, S0}) ->
                PAST = maps:get(F, ProvMap, WildPat),
                {PIR, E1, S1} = lower_pat(PAST, E0, S0),
                {[PIR | Acc], E1, S1}
            end, {[], Env0, St0}, DefFields),
            {{p_tuple, [{p_lit, Name} | lists:reverse(PsIR)]}, Env1, St1}
    end;
lower_pat(Other, _Env, _St) ->
    throw({compile_error, {unsupported_pattern, Other}}).

%% The size of a segment sees the segments before it, and then what is outside the pattern.
lower_bin_pat_elems([], _, Env, St) -> {[], Env, St};
lower_bin_pat_elems([{bin_elem, L, Val, Size, Types} | Rest], SizeEnv, Env0, St0) ->
    {Spec, DefSize} = normalize_bin_spec(Types, Val),
    {SizeIR, St1} = case Size of
        default -> {DefSize, St0};
        _ -> {IR, _, Sa} = lower_expr(Size, SizeEnv, St0), {IR, Sa}
    end,
    {ValPat, Env1, St2} = lower_pat(Val, Env0, St1),
    SizeEnv1 = maps:merge(SizeEnv, maps:with(pattern_names(Val, []), Env1)),
    {Rest1, Env2, St3} = lower_bin_pat_elems(Rest, SizeEnv1, Env1, St2),
    {[{p_bin_seg, L, ValPat, SizeIR, Spec} | Rest1], Env2, St3}.

%% ===================================================================
%% Guard Lowering
%% ===================================================================

lower_guard_seq([], _Env, St) -> {[], St};
lower_guard_seq(GuardSeq, Env, St) ->
    lists:mapfoldl(fun(Conj, S0) ->
        lists:mapfoldl(fun(G, S1) -> lower_guard_expr(G, Env, S1) end, S0, Conj)
    end, St, GuardSeq).

lower_guard_expr({atom, _, A}, _, St) -> {{g_lit, A}, St};
lower_guard_expr({int, _, N}, _, St) -> {{g_lit, N}, St};
lower_guard_expr({float, _, F}, _, St) -> {{g_lit, F}, St};
lower_guard_expr({str, _, S}, _, St) -> {{g_lit, S}, St};
lower_guard_expr({bin_lit, _, B}, _, St) -> {{g_lit, B}, St};
lower_guard_expr({nil, _}, _, St) -> {{g_lit, []}, St};
lower_guard_expr({var, L, Name}, Env, St) ->
    case maps:find(Name, Env) of
        {ok, Id} -> {{g_var, Id}, St};
        error -> throw({compile_error, {unbound_guard_var, L, Name}})
    end;
lower_guard_expr({tuple, _, Es}, Env, St) ->
    {Gs, St1} = lists:mapfoldl(fun(E, S) -> lower_guard_expr(E, Env, S) end, St, Es),
    {{g_tuple, Gs}, St1};
lower_guard_expr({cons, _, H, T}, Env, St0) ->
    {H1, St1} = lower_guard_expr(H, Env, St0),
    {T1, St2} = lower_guard_expr(T, Env, St1),
    {{g_cons, H1, T1}, St2};
lower_guard_expr({map, _, none, Fs}, Env, St0) ->
    {Fs1, St1} = lists:mapfoldl(fun({Op, K, V}, S0) ->
        {K1, S1} = lower_guard_expr(K, Env, S0),
        {V1, S2} = lower_guard_expr(V, Env, S1),
        {{Op, K1, V1}, S2}
    end, St0, Fs),
    {{g_map, none, Fs1}, St1};
lower_guard_expr({map, _, Base, Fs}, Env, St0) ->
    {B1, St1} = lower_guard_expr(Base, Env, St0),
    {Fs1, St2} = lists:mapfoldl(fun({Op, K, V}, S0) ->
        {K1, S1} = lower_guard_expr(K, Env, S0),
        {V1, S2} = lower_guard_expr(V, Env, S1),
        {{Op, K1, V1}, S2}
    end, St1, Fs),
    {{g_map, B1, Fs1}, St2};
lower_guard_expr({rec_idx, L, Name, Field}, _, St) ->
    {{g_lit, record_field_index(Name, Field, L, St)}, St};
lower_guard_expr({rec_get, L, Expr, ModOrLoc, Name, Field}, Env, St0) ->
    {E1, St1} = lower_guard_expr(Expr, Env, St0),
    case is_native_record(ModOrLoc, Name, St1) of
        true ->
            {{g_nrec_get, E1, native_rec_id(ModOrLoc, Name), Field}, St1};
        false ->
            DefFields = get_trad_record(Name, L, St1),
            Size = length(DefFields) + 1,
            Idx = record_field_index(Name, Field, L, St1),
            {{g_trad_rec_get, E1, Name, Size, Idx}, St1}
    end;
lower_guard_expr({unop, _, Op, E}, Env, St0) ->
    {E1, St1} = lower_guard_expr(E, Env, St0),
    {{g_bif, Op, [E1]}, St1};
lower_guard_expr({binop, _, 'andalso', A, B}, Env, St0) ->
    {A1, St1} = lower_guard_expr(A, Env, St0),
    {B1, St2} = lower_guard_expr(B, Env, St1),
    {{g_andalso, A1, B1}, St2};
lower_guard_expr({binop, _, 'orelse', A, B}, Env, St0) ->
    {A1, St1} = lower_guard_expr(A, Env, St0),
    {B1, St2} = lower_guard_expr(B, Env, St1),
    {{g_orelse, A1, B1}, St2};
lower_guard_expr({binop, _, Op, A, B}, Env, St0) ->
    {A1, St1} = lower_guard_expr(A, Env, St0),
    {B1, St2} = lower_guard_expr(B, Env, St1),
    {{g_bif, Op, [A1, B1]}, St2};
lower_guard_expr({call, _, {local, is_record}, [E, {atom, _, Name}]}, Env, St0) ->
    {E1, St1} = lower_guard_expr(E, Env, St0),
    case maps:find(Name, maps:get(records, St1)) of
        {ok, DefFields} ->
            Size = length(DefFields) + 1,
            {{g_bif, is_record, [E1, {g_lit, Name}, {g_lit, Size}]}, St1};
        error ->
            Mod = maps:get(module, St1),
            {{g_bif, is_record, [E1, {g_lit, Mod}, {g_lit, Name}]}, St1}
    end;
lower_guard_expr({call, _, {local, F}, Args}, Env, St0) ->
    {Gs, St1} = lists:mapfoldl(fun(A, S) -> lower_guard_expr(A, Env, S) end, St0, Args),
    {{g_bif, F, Gs}, St1};
lower_guard_expr({call, _, {remote, {atom, _, erlang}, {atom, _, F}}, Args}, Env, St0) ->
    {Gs, St1} = lists:mapfoldl(fun(A, S) -> lower_guard_expr(A, Env, S) end, St0, Args),
    {{g_bif, F, Gs}, St1};
lower_guard_expr({bin, _, Elems}, Env, St0) ->
    case const_bin(Elems) of
        none ->
            {Segs, St1} = lists:mapfoldl(fun({bin_elem, L, Val, Size, Types}, S0) ->
                {Spec, DefSize} = normalize_bin_spec(Types, Val),
                {V1, S1} = lower_guard_expr(Val, Env, S0),
                {Sz1, S2} = case Size of
                    default -> {{g_lit, element(2, DefSize)}, S1};
                    _ -> lower_guard_expr(Size, Env, S1)
                end,
                {{g_bin_seg, L, V1, Sz1, Spec}, S2}
            end, St0, Elems),
            {{g_bin, Segs}, St1};
        B -> {{g_lit, B}, St0}
    end;
lower_guard_expr({rec_make, L, local, Name, Fields}, Env, St) ->
    case maps:find(Name, maps:get(records, St)) of
        {ok, Defs} ->
            DefVal = case proplists:get_value('_', Fields, undefined) of
                undefined -> none;
                V -> {some, V}
            end,
            FMap = maps:from_list([{K, V} || {K, V} <- Fields, K =/= '_']),
            Elems = lists:map(fun({FName, FDef}) ->
                case maps:find(FName, FMap) of
                    {ok, Expr} -> Expr;
                    error ->
                        case DefVal of
                            {some, D} -> D;
                            none ->
                                case FDef of
                                    none -> {atom, L, undefined};
                                    _ -> FDef
                                end
                        end
                end
            end, Defs),
            lower_guard_expr({tuple, L, [{atom, L, Name} | Elems]}, Env, St);
        error ->
            throw({compile_error, {undefined_record, L, Name}})
    end;
lower_guard_expr(Other, _Env, _St) ->
    throw({compile_error, {illegal_guard_expr, Other}}).

%% ===================================================================
%% Local Call & Auto-Imported Erlang BIF Resolution
%% ===================================================================

%% With -compile(tuple_calls), M:F(A) with a tuple in M is (element(1, M)):F(A, M).
tuple_call(L, M, F, Args, St) ->
    {[MV, FV | AVs], St1} = fresh_vars(length(Args) + 2, St),
    Vars = [{var, V} || V <- AVs],
    Tuple = {apply_dyn, L, {call_ext, L, erlang, element, [{lit, 1}, {var, MV}]}, {var, FV}, Vars ++ [{var, MV}]},
    Case = {case_e, L, [{call_ext, L, erlang, is_tuple, [{var, MV}]}],
        [{ir_clause, L, [{p_lit, true}], [], Tuple}, {ir_clause, L, [{p_wild}], [], {apply_dyn, L, {var, MV}, {var, FV}, Vars}}], case_clause},
    {lists:foldr(fun({V, E}, Body) -> {bind, V, E, Body} end, Case, lists:zip([MV, FV | AVs], [M, F | Args])), St1}.

elements({nil, _}) -> {ok, []};
elements({cons, _, H, T}) -> case elements(T) of {ok, Es} -> {ok, [H | Es]}; error -> error end;
elements(_) -> error.

resolve_local_call(L, F, A, ArgsIR, St) ->
    case sets:is_element({F, A}, maps:get(locals, St)) of
        true -> {call_local, L, F, A, ArgsIR};
        false ->
            case maps:find({F, A}, maps:get(imports, St)) of
                {ok, Mod} -> {call_ext, L, Mod, F, ArgsIR};
                error ->
                    case is_auto_imported(F, A, maps:get(no_auto, St)) of
                        true -> {call_ext, L, erlang, F, ArgsIR};
                        false -> {call_local, L, F, A, ArgsIR}
                    end
            end
    end.

is_auto_imported(_F, _A, all) -> false;
is_auto_imported(F, A, NoAuto) ->
    case sets:is_element({F, A}, NoAuto) of
        true -> false;
        false -> is_erlang_auto_bif(F, A)
    end.

is_erlang_auto_bif(abs, 1) -> true;
is_erlang_auto_bif(alias, 0) -> true;
is_erlang_auto_bif(alias, 1) -> true;
is_erlang_auto_bif(apply, 2) -> true;
is_erlang_auto_bif(apply, 3) -> true;
is_erlang_auto_bif(atom_to_binary, 1) -> true;
is_erlang_auto_bif(atom_to_binary, 2) -> true;
is_erlang_auto_bif(atom_to_list, 1) -> true;
is_erlang_auto_bif(binary_part, 2) -> true;
is_erlang_auto_bif(binary_part, 3) -> true;
is_erlang_auto_bif(binary_to_atom, 1) -> true;
is_erlang_auto_bif(binary_to_atom, 2) -> true;
is_erlang_auto_bif(binary_to_existing_atom, 1) -> true;
is_erlang_auto_bif(binary_to_existing_atom, 2) -> true;
is_erlang_auto_bif(binary_to_float, 1) -> true;
is_erlang_auto_bif(binary_to_integer, 1) -> true;
is_erlang_auto_bif(binary_to_integer, 2) -> true;
is_erlang_auto_bif(binary_to_list, 1) -> true;
is_erlang_auto_bif(binary_to_list, 3) -> true;
is_erlang_auto_bif(binary_to_term, 1) -> true;
is_erlang_auto_bif(binary_to_term, 2) -> true;
is_erlang_auto_bif(bit_size, 1) -> true;
is_erlang_auto_bif(bitstring_to_list, 1) -> true;
is_erlang_auto_bif(byte_size, 1) -> true;
is_erlang_auto_bif(ceil, 1) -> true;
is_erlang_auto_bif(check_old_code, 1) -> true;
is_erlang_auto_bif(check_process_code, 2) -> true;
is_erlang_auto_bif(check_process_code, 3) -> true;
is_erlang_auto_bif(date, 0) -> true;
is_erlang_auto_bif(delete_module, 1) -> true;
is_erlang_auto_bif(demonitor, 1) -> true;
is_erlang_auto_bif(demonitor, 2) -> true;
is_erlang_auto_bif(disconnect_node, 1) -> true;
is_erlang_auto_bif(element, 2) -> true;
is_erlang_auto_bif(erase, 0) -> true;
is_erlang_auto_bif(erase, 1) -> true;
is_erlang_auto_bif(error, 1) -> true;
is_erlang_auto_bif(error, 2) -> true;
is_erlang_auto_bif(error, 3) -> true;
is_erlang_auto_bif(exit, 1) -> true;
is_erlang_auto_bif(exit, 2) -> true;
is_erlang_auto_bif(exit, 3) -> true;
is_erlang_auto_bif(exit_signal, 2) -> true;
is_erlang_auto_bif(exit_signal, 3) -> true;
is_erlang_auto_bif(float, 1) -> true;
is_erlang_auto_bif(float_to_binary, 1) -> true;
is_erlang_auto_bif(float_to_binary, 2) -> true;
is_erlang_auto_bif(float_to_list, 1) -> true;
is_erlang_auto_bif(float_to_list, 2) -> true;
is_erlang_auto_bif(floor, 1) -> true;
is_erlang_auto_bif(garbage_collect, 0) -> true;
is_erlang_auto_bif(garbage_collect, 1) -> true;
is_erlang_auto_bif(garbage_collect, 2) -> true;
is_erlang_auto_bif(get, 0) -> true;
is_erlang_auto_bif(get, 1) -> true;
is_erlang_auto_bif(get_keys, 0) -> true;
is_erlang_auto_bif(get_keys, 1) -> true;
is_erlang_auto_bif(group_leader, 0) -> true;
is_erlang_auto_bif(group_leader, 2) -> true;
is_erlang_auto_bif(halt, 0) -> true;
is_erlang_auto_bif(halt, 1) -> true;
is_erlang_auto_bif(halt, 2) -> true;
is_erlang_auto_bif(hd, 1) -> true;
is_erlang_auto_bif(integer_to_binary, 1) -> true;
is_erlang_auto_bif(integer_to_binary, 2) -> true;
is_erlang_auto_bif(integer_to_list, 1) -> true;
is_erlang_auto_bif(integer_to_list, 2) -> true;
is_erlang_auto_bif(iolist_size, 1) -> true;
is_erlang_auto_bif(iolist_to_binary, 1) -> true;
is_erlang_auto_bif(is_alive, 0) -> true;
is_erlang_auto_bif(is_atom, 1) -> true;
is_erlang_auto_bif(is_binary, 1) -> true;
is_erlang_auto_bif(is_bitstring, 1) -> true;
is_erlang_auto_bif(is_boolean, 1) -> true;
is_erlang_auto_bif(is_float, 1) -> true;
is_erlang_auto_bif(is_function, 1) -> true;
is_erlang_auto_bif(is_function, 2) -> true;
is_erlang_auto_bif(is_integer, 1) -> true;
is_erlang_auto_bif(is_integer, 3) -> true;
is_erlang_auto_bif(is_list, 1) -> true;
is_erlang_auto_bif(is_map, 1) -> true;
is_erlang_auto_bif(is_map_key, 2) -> true;
is_erlang_auto_bif(is_number, 1) -> true;
is_erlang_auto_bif(is_pid, 1) -> true;
is_erlang_auto_bif(is_port, 1) -> true;
is_erlang_auto_bif(is_process_alive, 1) -> true;
is_erlang_auto_bif(is_record, 1) -> true;
is_erlang_auto_bif(is_record, 2) -> true;
is_erlang_auto_bif(is_record, 3) -> true;
is_erlang_auto_bif(is_reference, 1) -> true;
is_erlang_auto_bif(is_tuple, 1) -> true;
is_erlang_auto_bif(length, 1) -> true;
is_erlang_auto_bif(link, 1) -> true;
is_erlang_auto_bif(link, 2) -> true;
is_erlang_auto_bif(list_to_atom, 1) -> true;
is_erlang_auto_bif(list_to_binary, 1) -> true;
is_erlang_auto_bif(list_to_bitstring, 1) -> true;
is_erlang_auto_bif(list_to_existing_atom, 1) -> true;
is_erlang_auto_bif(list_to_float, 1) -> true;
is_erlang_auto_bif(list_to_integer, 1) -> true;
is_erlang_auto_bif(list_to_integer, 2) -> true;
is_erlang_auto_bif(list_to_pid, 1) -> true;
is_erlang_auto_bif(list_to_port, 1) -> true;
is_erlang_auto_bif(list_to_ref, 1) -> true;
is_erlang_auto_bif(list_to_tuple, 1) -> true;
is_erlang_auto_bif(load_module, 2) -> true;
is_erlang_auto_bif(make_ref, 0) -> true;
is_erlang_auto_bif(map_get, 2) -> true;
is_erlang_auto_bif(map_size, 1) -> true;
is_erlang_auto_bif(max, 2) -> true;
is_erlang_auto_bif(min, 2) -> true;
is_erlang_auto_bif(module_loaded, 1) -> true;
is_erlang_auto_bif(monitor, 2) -> true;
is_erlang_auto_bif(monitor, 3) -> true;
is_erlang_auto_bif(monitor_node, 2) -> true;
is_erlang_auto_bif(node, 0) -> true;
is_erlang_auto_bif(node, 1) -> true;
is_erlang_auto_bif(nodes, 0) -> true;
is_erlang_auto_bif(nodes, 1) -> true;
is_erlang_auto_bif(nodes, 2) -> true;
is_erlang_auto_bif(now, 0) -> true;
is_erlang_auto_bif(open_port, 2) -> true;
is_erlang_auto_bif(pid_to_list, 1) -> true;
is_erlang_auto_bif(port_close, 1) -> true;
is_erlang_auto_bif(port_command, 2) -> true;
is_erlang_auto_bif(port_command, 3) -> true;
is_erlang_auto_bif(port_connect, 2) -> true;
is_erlang_auto_bif(port_control, 3) -> true;
is_erlang_auto_bif(port_to_list, 1) -> true;
is_erlang_auto_bif(pre_loaded, 0) -> true;
is_erlang_auto_bif(process_flag, 2) -> true;
is_erlang_auto_bif(process_flag, 3) -> true;
is_erlang_auto_bif(process_info, 1) -> true;
is_erlang_auto_bif(process_info, 2) -> true;
is_erlang_auto_bif(processes, 0) -> true;
is_erlang_auto_bif(purge_module, 1) -> true;
is_erlang_auto_bif(put, 2) -> true;
is_erlang_auto_bif(ref_to_list, 1) -> true;
is_erlang_auto_bif(register, 2) -> true;
is_erlang_auto_bif(registered, 0) -> true;
is_erlang_auto_bif(round, 1) -> true;
is_erlang_auto_bif(self, 0) -> true;
is_erlang_auto_bif(setelement, 3) -> true;
is_erlang_auto_bif(size, 1) -> true;
is_erlang_auto_bif(spawn, 1) -> true;
is_erlang_auto_bif(spawn, 2) -> true;
is_erlang_auto_bif(spawn, 3) -> true;
is_erlang_auto_bif(spawn, 4) -> true;
is_erlang_auto_bif(spawn_link, 1) -> true;
is_erlang_auto_bif(spawn_link, 2) -> true;
is_erlang_auto_bif(spawn_link, 3) -> true;
is_erlang_auto_bif(spawn_link, 4) -> true;
is_erlang_auto_bif(spawn_monitor, 1) -> true;
is_erlang_auto_bif(spawn_monitor, 2) -> true;
is_erlang_auto_bif(spawn_monitor, 3) -> true;
is_erlang_auto_bif(spawn_monitor, 4) -> true;
is_erlang_auto_bif(spawn_opt, 2) -> true;
is_erlang_auto_bif(spawn_opt, 3) -> true;
is_erlang_auto_bif(spawn_opt, 4) -> true;
is_erlang_auto_bif(spawn_opt, 5) -> true;
is_erlang_auto_bif(spawn_request, 1) -> true;
is_erlang_auto_bif(spawn_request, 2) -> true;
is_erlang_auto_bif(spawn_request, 3) -> true;
is_erlang_auto_bif(spawn_request, 4) -> true;
is_erlang_auto_bif(spawn_request, 5) -> true;
is_erlang_auto_bif(spawn_request_abandon, 1) -> true;
is_erlang_auto_bif(split_binary, 2) -> true;
is_erlang_auto_bif(statistics, 1) -> true;
is_erlang_auto_bif(term_to_binary, 1) -> true;
is_erlang_auto_bif(term_to_binary, 2) -> true;
is_erlang_auto_bif(term_to_iovec, 1) -> true;
is_erlang_auto_bif(term_to_iovec, 2) -> true;
is_erlang_auto_bif(throw, 1) -> true;
is_erlang_auto_bif(time, 0) -> true;
is_erlang_auto_bif(tl, 1) -> true;
is_erlang_auto_bif(trunc, 1) -> true;
is_erlang_auto_bif(tuple_size, 1) -> true;
is_erlang_auto_bif(tuple_to_list, 1) -> true;
is_erlang_auto_bif(unalias, 1) -> true;
is_erlang_auto_bif(unlink, 1) -> true;
is_erlang_auto_bif(unregister, 1) -> true;
is_erlang_auto_bif(whereis, 1) -> true;
is_erlang_auto_bif(_, _) -> false.
