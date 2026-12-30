%%%-------------------------------------------------------------------
%%% Kylix Behavioral Contracts (#195)
%%% Static model and verifier for relational requires/ensures predicates
%%% over named parameters and Result. Uses only pure deterministic
%%% expressions; never claims proof for unknown runtime values.
%%%-------------------------------------------------------------------
-module(kylix_contracts).
-export([new/4, validate_scope/1, check_call/2, check_return/3, eval_expr/2]).
-export_type([expr/0, contract/0, verify_result/0]).

-type val() :: integer() | float() | boolean() | binary() | atom() | #{atom() | binary() => val()}.
-type expr() ::
    {lit, val()}
  | {var, atom()}
  | {field, expr(), atom() | binary()}
  | {byte_size, expr()}
  | {op, '<' | '=<' | '>' | '>=' | '===' | '=/=' | '+' | '-' | 'andalso' | 'orelse', expr(), expr()}
  | {call, module(), atom(), [expr()]}.

-type contract() :: #{
    symbol := kylix_semantic:symbol_id(),
    params := [atom()],
    requires := [expr()],
    ensures := [expr()]
}.

-type verify_result() ::
    {ok, proven}
  | {ok, runtime_check_required}
  | {error, #{code := binary(), reason := atom(), message := binary()}}.

-spec new(kylix_semantic:symbol_id(), [atom()], [expr()], [expr()]) -> contract().
new(SymId, Params, Requires, Ensures) ->
    #{symbol => SymId, params => Params, requires => Requires, ensures => Ensures}.

%% Validates variable scopes and ensures all predicate calls are pure & deterministic.
-spec validate_scope(contract()) -> ok | {error, #{code := binary(), reason := atom(), message := binary()}}.
validate_scope(Contract) ->
    ReqEnv = Contract.params,
    EnsEnv = ['Result' | Contract.params],
    case check_expr_list(Contract.requires, ReqEnv) of
        ok -> check_expr_list(Contract.ensures, EnsEnv);
        Err -> Err
    end.

-spec check_expr_list([expr()], [atom()]) -> ok | {error, #{code := binary(), reason := atom(), message := binary()}}.
check_expr_list([], _Env) -> ok;
check_expr_list([E | Rest], Env) ->
    case check_expr(E, Env) of
        ok -> check_expr_list(Rest, Env);
        Err -> Err
    end.

-spec check_expr(expr(), [atom()]) -> ok | {error, #{code := binary(), reason := atom(), message := binary()}}.
check_expr({lit, _}, _Env) -> ok;
check_expr({var, Name}, Env) ->
    case Name in Env of
        true -> ok;
        false ->
            {error, #{code => <<"KYLIX-CONTRACT-FALSE">>, reason => unbound_variable,
                      message => iolist_to_binary([<<"variable out of scope in contract: ">>, atom_to_binary(Name)])}}
    end;
check_expr({field, Base, _Key}, Env) -> check_expr(Base, Env);
check_expr({byte_size, Inner}, Env) -> check_expr(Inner, Env);
check_expr({op, _Op, L, R}, Env) ->
    case check_expr(L, Env) of
        ok -> check_expr(R, Env);
        Err -> Err
    end;
check_expr({call, M, F, Args}, Env) ->
    case kylix_effects:known_effects(M, F, length(Args)) of
        {known, [], deterministic, _} -> check_expr_list(Args, Env);
        {known, _, _, _} ->
            {error, #{code => <<"KYLIX-CONTRACT-FALSE">>, reason => impure_predicate,
                      message => <<"contract predicate must be pure and deterministic">>}};
        unknown ->
            {error, #{code => <<"KYLIX-CONTRACT-FALSE">>, reason => unknown_predicate,
                      message => <<"contract predicate calls function with unknown effects">>}}
    end.

%% Checks preconditions against known constant arguments (missing args stay unknown -> runtime_check_required).
-spec check_call(contract(), #{atom() => val()}) -> verify_result().
check_call(Contract, ArgEnv) ->
    check_preds(Contract.requires, ArgEnv, precondition_false).

%% Checks postconditions given argument bindings and returned value.
-spec check_return(contract(), #{atom() => val()}, val()) -> verify_result().
check_return(Contract, ArgEnv, Result) ->
    check_preds(Contract.ensures, ArgEnv#{'Result' => Result}, postcondition_false).

-spec check_preds([expr()], #{atom() => val()}, atom()) -> verify_result().
check_preds([], _Env, _FailReason) -> {ok, proven};
check_preds([E | Rest], Env, FailReason) ->
    case eval_expr(E, Env) of
        {ok, true} -> check_preds(Rest, Env, FailReason);
        {ok, false} ->
            {error, #{code => <<"KYLIX-CONTRACT-FALSE">>, reason => FailReason,
                      message => iolist_to_binary([<<"contract provably false: ">>, atom_to_binary(FailReason)])}};
        {ok, _NonBool} ->
            {error, #{code => <<"KYLIX-CONTRACT-FALSE">>, reason => non_boolean_predicate,
                      message => <<"contract predicate did not evaluate to boolean">>}};
        unknown ->
            case check_preds(Rest, Env, FailReason) of
                {error, _} = Err -> Err;
                _ -> {ok, runtime_check_required}
            end
    end.

-spec eval_expr(expr(), #{atom() => val()}) -> {ok, val()} | unknown.
eval_expr({lit, V}, _Env) -> {ok, V};
eval_expr({var, Name}, Env) ->
    case maps:find(Name, Env) of
        {ok, V} -> {ok, V};
        error -> unknown
    end;
eval_expr({field, Base, Key}, Env) ->
    case eval_expr(Base, Env) of
        {ok, M} when is_map(M) ->
            case maps:find(Key, M) of
                {ok, V} -> {ok, V};
                error -> unknown
            end;
        _ -> unknown
    end;
eval_expr({byte_size, Inner}, Env) ->
    case eval_expr(Inner, Env) of
        {ok, B} when is_binary(B) -> {ok, byte_size(B)};
        _ -> unknown
    end;
eval_expr({op, Op, L, R}, Env) ->
    case {eval_expr(L, Env), eval_expr(R, Env)} of
        {{ok, LV}, {ok, RV}} -> apply_op(Op, LV, RV);
        _ -> unknown
    end;
eval_expr({call, _, _, _}, _Env) -> unknown.

-spec apply_op(atom(), val(), val()) -> {ok, val()} | unknown.
apply_op('<', A, B) when is_number(A), is_number(B) -> {ok, A < B};
apply_op('=<', A, B) when is_number(A), is_number(B) -> {ok, A =< B};
apply_op('>', A, B) when is_number(A), is_number(B) -> {ok, A > B};
apply_op('>=', A, B) when is_number(A), is_number(B) -> {ok, A >= B};
apply_op('===', A, B) -> {ok, A =:= B};
apply_op('=/=', A, B) -> {ok, A =/= B};
apply_op('+', A, B) when is_number(A), is_number(B) -> {ok, A + B};
apply_op('-', A, B) when is_number(A), is_number(B) -> {ok, A - B};
apply_op('andalso', A, B) when is_boolean(A), is_boolean(B) -> {ok, A andalso B};
apply_op('orelse', A, B) when is_boolean(A), is_boolean(B) -> {ok, A orelse B};
apply_op(_, _, _) -> unknown.
