%% Randomized differential fuzzer for refinement types (where / is / -spec)
%% against an independent reference interpreter (no kylix_ks internals used).
-module(kylix_refine_fuzz).
-export([run/0, run/1]).

-define(DEFAULT_SEED, {20261226, 131001, 424242}).
-define(NUM_TYPES, 150).
-define(RAND_VALS, 24).

-spec run() -> no_return().
run() ->
    Seed = case os:getenv(~s"REFINE_SEED") of
        false -> ?DEFAULT_SEED;
        ~s"" -> ?DEFAULT_SEED;
        Str ->
            [A, B, C] = [list_to_integer(X) || X <- string:lexemes(Str, ~s", ")],
            {A, B, C}
    end,
    run(Seed).

-spec run(integer() | [atom() | charlist()]) -> no_return().
run(Seed) ->
    T0 = erlang:monotonic_time(millisecond),
    S0 = rand:seed_s(exsss, Seed),
    {Types, S1} = gen_types(?NUM_TYPES, S0, []),
    {Mod, Source} = build_module(Types),
    {Checks, Failures, _} = check_all(Mod, Types, S1, 0, []),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    case Failures of
        [] ->
            io:format("refine-fuzz (~s): ~p types, ~p checks passed in ~p ms (seed=~w)~n",
                      [vm_name(), length(Types), Checks, Elapsed, Seed]),
            halt(0);
        _ ->
            io:format("refine-fuzz (~s) FAILED (~p/~p) seed=~w:~n",
                      [vm_name(), length(Failures), Checks, Seed]),
            [io:format("  ~s ~s~n    type:     ~s~n    value:    ~0tP~n    expected: ~p~n    got:      ~p~n",
                       [Kind, Name, TypeStr, Val, 30, Exp, Got])
             || {Kind, Name, TypeStr, Val, Exp, Got} <- lists:sublist(lists:reverse(Failures), 15)],
            _ = file:write_file("/tmp/kylix_refine_fuzz_fail.ks", Source),
            halt(1)
    end.

-type rval() :: atom() | number() | bitstring() | [rval()] | tuple() | map().
-spec vm_name() -> charlist().
vm_name() ->
    case erlang:is_builtin(kylix_helper, list, 0) of
        true -> "kylix";
        false -> "official"
    end.

%% ===================================================================
%% 1. Independent reference interpreter
%% ===================================================================

-spec eval_type(atom() | tuple(), rval()) -> boolean().
eval_type(any, _) -> true;
eval_type(integer, V) -> is_integer(V);
eval_type(neg_integer, V) -> is_integer(V) andalso V < 0;
eval_type(non_neg_integer, V) -> is_integer(V) andalso V >= 0;
eval_type(pos_integer, V) -> is_integer(V) andalso V > 0;
eval_type(float, V) -> is_float(V);
eval_type(number, V) -> is_number(V);
eval_type(boolean, V) -> is_boolean(V);
eval_type(atom, V) -> is_atom(V);
eval_type(binary, V) -> is_binary(V);
eval_type({range, Lo, Hi}, V) -> is_integer(V) andalso V >= Lo andalso V =< Hi;
eval_type({lit_int, N}, V) -> V =:= N;
eval_type({lit_atom, A}, V) -> V =:= A;
eval_type(empty_list, V) -> V =:= [];
eval_type(any_list, V) -> is_list(V);
eval_type(any_tuple, V) -> is_tuple(V);
eval_type(any_map, V) -> is_map(V);
eval_type({list, any}, V) -> is_list(V);
eval_type({list, T}, V) ->
    is_proper_list(V) andalso lists:all(fun(E) -> eval_type(T, E) end, V);
eval_type({nonempty_list, T}, V) ->
    is_proper_list(V) andalso V =/= [] andalso lists:all(fun(E) -> eval_type(T, E) end, V);
eval_type({tuple, Ts}, V) ->
    is_tuple(V) andalso tuple_size(V) =:= length(Ts) andalso
        lists:all(fun({I, T}) -> eval_type(T, element(I, V)) end, lists:enumerate(Ts));
eval_type({map, Req, Opt, Open}, V) ->
    is_map(V) andalso
        lists:all(fun({K, T}) ->
            case maps:find(K, V) of
                {ok, Val} -> eval_type(T, Val);
                error -> false
            end
        end, Req) andalso
        lists:all(fun({K, T}) ->
            case maps:find(K, V) of
                {ok, Val} -> eval_type(T, Val);
                error -> true
            end
        end, Opt) andalso
        (Open orelse begin
            Allowed = [K || {K, _} <- Req] ++ [K || {K, _} <- Opt],
            lists:all(fun(K) -> lists:member(K, Allowed) end, maps:keys(V))
        end);
eval_type({record, Name, Fields}, V) ->
    is_tuple(V) andalso tuple_size(V) =:= rec_size(Name) andalso element(1, V) =:= Name andalso
        lists:all(fun({F, T}) -> eval_type(T, element(rec_idx(Name, F), V)) end, Fields);
eval_type({union, Ts}, V) ->
    lists:any(fun(T) -> eval_type(T, V) end, Ts);
eval_type({where, Base, Pred}, V) ->
    eval_type(Base, V) andalso eval_pred(Pred, V).

-spec is_proper_list(rval()) -> boolean().
is_proper_list([]) -> true;
is_proper_list([_ | T]) -> is_proper_list(T);
is_proper_list(_) -> false.

-spec rec_size(r1 | r2) -> 3 | 4.
rec_size(r1) -> 3;
rec_size(r2) -> 4.

-spec rec_idx(r1 | r2, atom()) -> 2..4.
rec_idx(r1, a) -> 2;
rec_idx(r1, b) -> 3;
rec_idx(r2, x) -> 2;
rec_idx(r2, y) -> 3;
rec_idx(r2, z) -> 4.

-spec eval_pred(tuple(), rval()) -> boolean().
eval_pred({andalso_p, P1, P2}, V) -> eval_pred(P1, V) andalso eval_pred(P2, V);
eval_pred({orelse_p, P1, P2}, V) -> eval_pred(P1, V) orelse eval_pred(P2, V);
eval_pred({not_p, P}, V) -> not eval_pred(P, V);
eval_pred(P, V) -> try eval_atom_pred(P, V) =:= true catch _:_ -> false end.

-spec eval_atom_pred(tuple(), rval()) -> boolean().
eval_atom_pred({cmp, Op, C}, V) -> eval_cmp(Op, V, C);
eval_atom_pred({in_range, Lo, Hi}, V) -> is_integer(V) andalso V >= Lo andalso V =< Hi;
eval_atom_pred({in_list, Ls}, V) -> lists:member(V, Ls);
eval_atom_pred({rem_eq, M, R}, V) -> (V rem M) =:= R;
eval_atom_pred({band_eq, Mask, R}, V) -> (V band Mask) =:= R;
eval_atom_pred({div_gt, Num, K}, V) -> (Num div V) > K;
eval_atom_pred({hd_eq, C}, V) -> hd(V) =:= C;
eval_atom_pred({byte_size_cmp, Op, N}, V) -> eval_cmp(Op, byte_size(V), N);
eval_atom_pred({byte_size_in, Lo, Hi}, V) -> B = byte_size(V), B >= Lo andalso B =< Hi;
eval_atom_pred({length_cmp, Op, N}, V) -> eval_cmp(Op, length(V), N);
eval_atom_pred({length_in, Lo, Hi}, V) -> L = length(V), L >= Lo andalso L =< Hi;
eval_atom_pred({map_size_cmp, Op, N}, V) -> eval_cmp(Op, map_size(V), N);
eval_atom_pred({tuple_size_cmp, Op, N}, V) -> eval_cmp(Op, tuple_size(V), N);
eval_atom_pred({element_cmp, I, Op, C}, V) -> eval_cmp(Op, element(I, V), C);
eval_atom_pred({element_in, I, Ls}, V) -> lists:member(element(I, V), Ls);
eval_atom_pred({field_cmp, K, Op, C}, V) -> eval_cmp(Op, maps:get(K, V), C);
eval_atom_pred({field_rel, K1, Op, K2}, V) -> eval_cmp(Op, maps:get(K1, V), maps:get(K2, V));
eval_atom_pred({rec_cmp, R, F, Op, C}, V) ->
    true = (is_tuple(V) andalso tuple_size(V) =:= rec_size(R) andalso element(1, V) =:= R),
    eval_cmp(Op, element(rec_idx(R, F), V), C);
eval_atom_pred({rec_rel, R, F1, Op, F2}, V) ->
    true = (is_tuple(V) andalso tuple_size(V) =:= rec_size(R) andalso element(1, V) =:= R),
    eval_cmp(Op, element(rec_idx(R, F1), V), element(rec_idx(R, F2), V)).

-spec eval_cmp(atom(), rval(), rval()) -> boolean().
eval_cmp('<', A, B) -> A < B;
eval_cmp('=<', A, B) -> A =< B;
eval_cmp('>', A, B) -> A > B;
eval_cmp('>=', A, B) -> A >= B;
eval_cmp('===', A, B) -> A =:= B;
eval_cmp('!==', A, B) -> A =/= B;
eval_cmp('!=', A, B) -> A =/= B.

%% ===================================================================
%% 2. Random type generator (guaranteed satisfiable so kylix_ks accepts)
%% ===================================================================

-spec gen_types(non_neg_integer(), rand:state(), [atom() | tuple()]) -> {[atom() | tuple()], rand:state()}.
gen_types(0, St, Acc) -> {lists:reverse(Acc), St};
gen_types(N, St, Acc) ->
    {T, St1} = gen_top_type(St),
    gen_types(N - 1, St1, [T | Acc]).

-spec gen_top_type(rand:state()) -> {atom() | tuple(), rand:state()}.
gen_top_type(St) ->
    {Kind, St1} = rand:uniform_s(10, St),
    case Kind of
        K when K =< 5 -> gen_refined(2, St1);
        K when K =< 8 -> gen_compound(2, St1);
        _ ->
            {T1, St2} = gen_type(1, St1),
            {T2, St3} = gen_refined(1, St2),
            {{union, [T1, T2]}, St3}
    end.

-spec gen_type(non_neg_integer(), rand:state()) -> {atom() | tuple(), rand:state()}.
gen_type(0, St) ->
    gen_leaf(St);
gen_type(Depth, St) ->
    {K, St1} = rand:uniform_s(10, St),
    if
        K =< 4 -> gen_leaf(St1);
        K =< 7 -> gen_refined(Depth - 1, St1);
        true -> gen_compound(Depth - 1, St1)
    end.

-spec gen_leaf(rand:state()) -> {atom() | tuple(), rand:state()}.
gen_leaf(St) ->
    {K, St1} = rand:uniform_s(13, St),
    case K of
        1 -> {integer, St1};
        2 -> {neg_integer, St1};
        3 -> {non_neg_integer, St1};
        4 -> {pos_integer, St1};
        5 -> {float, St1};
        6 -> {number, St1};
        7 -> {boolean, St1};
        8 -> {atom, St1};
        9 -> {binary, St1};
        10 ->
            {Lo0, St2} = rand:uniform_s(11, St1),
            {Span, St3} = rand:uniform_s(15, St2),
            Lo = Lo0 - 6,
            {{range, Lo, Lo + Span}, St3};
        11 ->
            {N, St2} = rand:uniform_s(7, St1),
            {{lit_int, N - 3}, St2};
        12 ->
            {A, St2} = pick({a, b, c, ok, error, none}, St1),
            {{lit_atom, A}, St2};
        13 -> {empty_list, St1}
    end.

-spec gen_compound(non_neg_integer(), rand:state()) -> {tuple(), rand:state()}.
gen_compound(Depth, St) ->
    {K, St1} = rand:uniform_s(6, St),
    case K of
        1 ->
            {E, St2} = gen_type(Depth, St1),
            {{list, E}, St2};
        2 ->
            {E, St2} = gen_type(Depth, St1),
            {{nonempty_list, E}, St2};
        3 ->
            {Arity, St2} = rand:uniform_s(3, St1),
            {Es, St3} = lists:mapfoldl(fun(_, S) -> gen_type(Depth, S) end, St2, lists:seq(1, Arity)),
            {{tuple, Es}, St3};
        4 ->
            gen_map_type(Depth, St1);
        5 ->
            gen_record_type(Depth, St1);
        6 ->
            {T1, St2} = gen_type(Depth, St1),
            {T2, St3} = gen_type(Depth, St2),
            {{union, [T1, T2]}, St3}
    end.

-spec gen_map_type(non_neg_integer(), rand:state()) -> {tuple(), rand:state()}.
gen_map_type(Depth, St) ->
    {OpenI, St1} = rand:uniform_s(2, St),
    Open = OpenI =:= 1,
    {Ta, St2} = gen_type(Depth, St1),
    {Tb, St3} = gen_type(Depth, St2),
    {Shape, St4} = rand:uniform_s(3, St3),
    case Shape of
        1 -> {{map, [{a, Ta}], [], Open}, St4};
        2 -> {{map, [{a, Ta}], [{b, Tb}], Open}, St4};
        3 -> {{map, [{a, Ta}, {b, Tb}], [], Open}, St4}
    end.

-spec gen_record_type(non_neg_integer(), rand:state()) -> {tuple(), rand:state()}.
gen_record_type(Depth, St) ->
    {Which, St1} = rand:uniform_s(2, St),
    case Which of
        1 ->
            {Ta, St2} = gen_type(Depth, St1),
            {{record, r1, [{a, Ta}]}, St2};
        2 ->
            {Tx, St2} = gen_type(Depth, St1),
            {Ty, St3} = gen_type(Depth, St2),
            {{record, r2, [{x, Tx}, {y, Ty}]}, St3}
    end.

-spec gen_refined(non_neg_integer(), rand:state()) -> {tuple(), rand:state()}.
gen_refined(Depth, St) ->
    {K, St1} = rand:uniform_s(14, St),
    case K of
        1 ->
            %% Integer comparison / rem / band / in
            {P, St2} = gen_int_pred(St1),
            {{where, integer, P}, St2};
        2 ->
            %% Range refined with rem or comparison (always satisfiable)
            {Lo0, St2} = rand:uniform_s(6, St1),
            Lo = Lo0 - 3,
            Hi = Lo + 12,
            {P, St3} = pick({{rem_eq, 2, 0}, {cmp, '>', Lo}, {cmp, '=<', Hi - 1}, {band_eq, 1, 0}}, St2),
            {{where, {range, Lo, Hi}, P}, St3};
        3 ->
            %% Number comparison with float or int
            {Op, St2} = pick({'<', '=<', '>', '>=', '!='}, St1),
            {N, St3} = rand:uniform_s(9, St2),
            {{where, number, {cmp, Op, N - 4}}, St3};
        4 ->
            %% Atom in list or !=
            {P, St2} = pick({{in_list, [a, b]}, {in_list, [ok, error]}, {cmp, '!=', none}}, St1),
            {{where, atom, P}, St2};
        5 ->
            %% Binary byte_size
            {P, St2} = pick({{byte_size_cmp, '===', 3}, {byte_size_cmp, '>', 0}, {byte_size_in, 1, 4}}, St1),
            {{where, binary, P}, St2};
        6 ->
            %% List length
            {E, St2} = gen_type(max(0, Depth - 1), St1),
            {P, St3} = pick({{length_cmp, '===', 2}, {length_cmp, '>', 0}, {length_in, 1, 3}, {cmp, '!=', []}}, St2),
            {{where, {list, E}, P}, St3};
        7 ->
            %% Tuple element / tuple_size
            {P, St2} = pick({{element_cmp, 1, '===', a}, {element_in, 1, [a, b]}, {tuple_size_cmp, '>=', 2}}, St1),
            {{where, any_tuple, P}, St2};
        8 ->
            %% Map with map_size
            {P, St2} = pick({{map_size_cmp, '>', 0}, {map_size_cmp, '=<', 2}}, St1),
            {{where, any_map, P}, St2};
        9 ->
            %% Map with field comparison / relation
            {Op, St2} = pick({'=<', '<', '!='}, St1),
            Base = {map, [{a, integer}, {b, integer}], [{c, atom}], false},
            {{where, Base, {field_rel, a, Op, b}}, St2};
        10 ->
            %% Map with single field comparison
            {N, St2} = rand:uniform_s(5, St1),
            Base = {map, [{a, integer}], [], true},
            {{where, Base, {field_cmp, a, '>=', N - 2}}, St2};
        11 ->
            %% Record with field relation
            {Op, St2} = pick({'=<', '<', '!='}, St1),
            Base = {record, r2, [{x, integer}, {y, integer}]},
            {{where, Base, {rec_rel, r2, x, Op, y}}, St2};
        12 ->
            %% Compound boolean predicate (andalso / orelse / not) on integer
            {P1, St2} = gen_int_pred(St1),
            {P2, St3} = pick({{in_range, -10, 10}, {cmp, '!=', 0}, {cmp, '>', -5}}, St2),
            {Comb, St4} = pick({{andalso_p, P1, P2}, {orelse_p, P1, P2}, {not_p, P1}}, St3),
            {{where, integer, Comb}, St4};
        13 ->
            %% Predicate that may fail on non-matching values (must evaluate to false)
            {P, St2} = pick({{hd_eq, 1}, {div_gt, 10, 2}, {element_cmp, 2, '===', 1}, {byte_size_cmp, '===', 3}, {field_cmp, a, '>', 0}}, St1),
            {{where, any, P}, St2};
        14 ->
            %% Orelse where left side may fail (tests short-circuit / guard safety)
            {P, St2} = pick({
                {orelse_p, {byte_size_cmp, '===', 3}, {cmp, '===', a}},
                {orelse_p, {hd_eq, 1}, {cmp, '===', ok}},
                {orelse_p, {field_cmp, a, '>', 0}, {cmp, '===', 0}}
            }, St1),
            {{where, any, P}, St2}
    end.

-spec gen_int_pred(rand:state()) -> {tuple(), rand:state()}.
gen_int_pred(St) ->
    {K, St1} = rand:uniform_s(6, St),
    case K of
        1 ->
            {Op, St2} = pick({'<', '=<', '>', '>=', '===', '!=='}, St1),
            {N, St3} = rand:uniform_s(11, St2),
            {{cmp, Op, N - 5}, St3};
        2 ->
            {Lo0, St2} = rand:uniform_s(8, St1),
            Lo = Lo0 - 4,
            {{in_range, Lo, Lo + 6}, St2};
        3 ->
            {{in_list, [-2, 0, 1, 3, 5]}, St1};
        4 ->
            {M, St2} = pick({2, 3, 4}, St1),
            {{rem_eq, M, 0}, St2};
        5 ->
            {Mask, St2} = pick({1, 3, 7}, St1),
            {{band_eq, Mask, 0}, St2};
        6 ->
            {{andalso_p, {cmp, '>=', -4}, {cmp, '=<', 6}}, St1}
    end.

-spec pick(tuple(), rand:state()) -> {atom() | tuple(), rand:state()}.
pick(Tuple, St) ->
    {I, St1} = rand:uniform_s(tuple_size(Tuple), St),
    {element(I, Tuple), St1}.

%% ===================================================================
%% 3. Pretty-printer to .ks syntax & properties
%% ===================================================================

-spec has_where(atom() | tuple()) -> boolean().
has_where({where, _, _}) -> true;
has_where({list, T}) -> has_where(T);
has_where({nonempty_list, T}) -> has_where(T);
has_where({tuple, Ts}) -> lists:any(fun has_where/1, Ts);
has_where({map, Req, Opt, _}) ->
    lists:any(fun({_, T}) -> has_where(T) end, Req ++ Opt);
has_where({record, _, Fs}) -> lists:any(fun({_, T}) -> has_where(T) end, Fs);
has_where({union, Ts}) -> lists:any(fun has_where/1, Ts);
has_where(_) -> false.

%% Conservative check for types that Erlang guards accept (no list traversal,
%% no closed-map unknown-key scan, no open-map traversal).
-spec guard_ok(atom() | tuple()) -> boolean().
guard_ok({list, any}) -> true;
guard_ok({list, _}) -> false;
guard_ok({nonempty_list, _}) -> false;
guard_ok({map, _, _, _}) -> false;
guard_ok({tuple, Ts}) -> lists:all(fun guard_ok/1, Ts);
guard_ok({record, _, Fs}) -> lists:all(fun({_, T}) -> guard_ok(T) end, Fs);
guard_ok({union, Ts}) -> lists:all(fun guard_ok/1, Ts);
guard_ok({where, Base, Pred}) -> guard_ok(Base) andalso pred_guard_ok(Pred);
guard_ok(_) -> true.

-spec pred_guard_ok(tuple()) -> boolean().
pred_guard_ok({length_cmp, _, _}) -> false;
pred_guard_ok({length_in, _, _}) -> false;
pred_guard_ok({hd_eq, _}) -> false;
pred_guard_ok({div_gt, _, _}) -> false;
pred_guard_ok({andalso_p, A, B}) -> pred_guard_ok(A) andalso pred_guard_ok(B);
pred_guard_ok({orelse_p, A, B}) -> pred_guard_ok(A) andalso pred_guard_ok(B);
pred_guard_ok({not_p, A}) -> pred_guard_ok(A);
pred_guard_ok(_) -> true.

-spec fmt_type(atom() | tuple()) -> iodata().
fmt_type({named, Name}) -> [atom_to_list(Name), "()"];
fmt_type(any) -> "fuzz_val()";
fmt_type(integer) -> "integer()";
fmt_type(neg_integer) -> "neg_integer()";
fmt_type(non_neg_integer) -> "non_neg_integer()";
fmt_type(pos_integer) -> "pos_integer()";
fmt_type(float) -> "float()";
fmt_type(number) -> "number()";
fmt_type(boolean) -> "boolean()";
fmt_type(atom) -> "atom()";
fmt_type(binary) -> "binary()";
fmt_type({range, Lo, Hi}) -> io_lib:format("~p..~p", [Lo, Hi]);
fmt_type({lit_int, N}) -> integer_to_list(N);
fmt_type({lit_atom, A}) -> atom_to_list(A);
fmt_type(empty_list) -> "[]";
fmt_type(any_list) -> "list()";
fmt_type(any_tuple) -> "tuple()";
fmt_type(any_map) -> "map()";
fmt_type({list, T}) -> ["[", fmt_type(T), "]"];
fmt_type({nonempty_list, T}) -> ["[", fmt_type(T), ", ...]"];
fmt_type({tuple, Ts}) -> ["{", lists:join(", ", [fmt_type(T) || T <- Ts]), "}"];
fmt_type({map, Req, Opt, Open}) ->
    Ps = [[atom_to_list(K), " := ", fmt_type(T)] || {K, T} <- Req]
      ++ [[atom_to_list(K), " => ", fmt_type(T)] || {K, T} <- Opt]
      ++ (case Open of true -> ["fuzz_val() => fuzz_val()"]; false -> [] end),
    ["#{", lists:join(", ", Ps), "}"];
fmt_type({record, Name, Fs}) ->
    Ps = [[atom_to_list(F), " :: ", fmt_type(T)] || {F, T} <- Fs],
    ["#", atom_to_list(Name), "{", lists:join(", ", Ps), "}"];
fmt_type({union, Ts}) ->
    lists:join(" | ", [fmt_type_atom(T) || T <- Ts]);
fmt_type({where, Base, Pred}) ->
    [fmt_type_atom(Base), " where ", fmt_pred(Pred)].

%% Lift nested {where, _, _} inside compound types to named -type w_K() aliases,
%% since where is only allowed at the top level of a -type declaration.
-spec lift_top(atom() | tuple(), {pos_integer(), [{atom(), tuple()}]}) -> {atom() | tuple(), {pos_integer(), [{atom(), tuple()}]}}.
lift_top({where, Base, Pred}, St) ->
    {Base1, St1} = lift_inner(Base, St),
    {{where, Base1, Pred}, St1};
lift_top(T, St) ->
    lift_inner(T, St).

-spec lift_inner(atom() | tuple(), {pos_integer(), [{atom(), tuple()}]}) -> {atom() | tuple(), {pos_integer(), [{atom(), tuple()}]}}.
lift_inner({where, Base, Pred}, {N, Acc}) ->
    {Base1, {N1, Acc1}} = lift_inner(Base, {N, Acc}),
    Name = list_to_atom([$w, $_ | integer_to_list(N1)]),
    {{named, Name}, {N1 + 1, [{Name, {where, Base1, Pred}} | Acc1]}};
lift_inner({list, T}, St) ->
    {T1, St1} = lift_inner(T, St),
    {{list, T1}, St1};
lift_inner({nonempty_list, T}, St) ->
    {T1, St1} = lift_inner(T, St),
    {{nonempty_list, T1}, St1};
lift_inner({tuple, Ts}, St) ->
    {Ts1, St1} = lists:mapfoldl(fun lift_inner/2, St, Ts),
    {{tuple, Ts1}, St1};
lift_inner({map, Req, Opt, Open}, St) ->
    {Req1, St1} = lists:mapfoldl(fun({K, T}, S) -> {T1, S1} = lift_inner(T, S), {{K, T1}, S1} end, St, Req),
    {Opt1, St2} = lists:mapfoldl(fun({K, T}, S) -> {T1, S1} = lift_inner(T, S), {{K, T1}, S1} end, St1, Opt),
    {{map, Req1, Opt1, Open}, St2};
lift_inner({record, Name, Fs}, St) ->
    {Fs1, St1} = lists:mapfoldl(fun({F, T}, S) -> {T1, S1} = lift_inner(T, S), {{F, T1}, S1} end, St, Fs),
    {{record, Name, Fs1}, St1};
lift_inner({union, Ts}, St) ->
    {Ts1, St1} = lists:mapfoldl(fun lift_inner/2, St, Ts),
    {{union, Ts1}, St1};
lift_inner(T, St) ->
    {T, St}.

-spec fmt_type_atom(atom() | tuple()) -> iodata().
fmt_type_atom({union, _} = T) -> ["(", fmt_type(T), ")"];
fmt_type_atom({where, _, _} = T) -> ["(", fmt_type(T), ")"];
fmt_type_atom(T) -> fmt_type(T).

-spec fmt_pred(tuple()) -> iodata().
fmt_pred({cmp, Op, C}) -> io_lib:format("(Value ~s ~p)", [Op, C]);
fmt_pred({in_range, Lo, Hi}) -> io_lib:format("(Value in ~p..~p)", [Lo, Hi]);
fmt_pred({in_list, Ls}) -> io_lib:format("(Value in ~p)", [Ls]);
fmt_pred({rem_eq, M, R}) -> io_lib:format("((Value rem ~p) === ~p)", [M, R]);
fmt_pred({band_eq, Mask, R}) -> io_lib:format("((Value band ~p) === ~p)", [Mask, R]);
fmt_pred({div_gt, Num, K}) -> io_lib:format("((~p div Value) > ~p)", [Num, K]);
fmt_pred({hd_eq, C}) -> io_lib:format("(hd(Value) === ~p)", [C]);
fmt_pred({byte_size_cmp, Op, N}) -> io_lib:format("(byte_size(Value) ~s ~p)", [Op, N]);
fmt_pred({byte_size_in, Lo, Hi}) -> io_lib:format("(byte_size(Value) in ~p..~p)", [Lo, Hi]);
fmt_pred({length_cmp, Op, N}) -> io_lib:format("(length(Value) ~s ~p)", [Op, N]);
fmt_pred({length_in, Lo, Hi}) -> io_lib:format("(length(Value) in ~p..~p)", [Lo, Hi]);
fmt_pred({map_size_cmp, Op, N}) -> io_lib:format("(map_size(Value) ~s ~p)", [Op, N]);
fmt_pred({tuple_size_cmp, Op, N}) -> io_lib:format("(tuple_size(Value) ~s ~p)", [Op, N]);
fmt_pred({element_cmp, I, Op, C}) -> io_lib:format("(element(~p, Value) ~s ~p)", [I, Op, C]);
fmt_pred({element_in, I, Ls}) -> io_lib:format("(element(~p, Value) in ~p)", [I, Ls]);
fmt_pred({field_cmp, K, Op, C}) -> io_lib:format("(Value.~s ~s ~p)", [K, Op, C]);
fmt_pred({field_rel, K1, Op, K2}) -> io_lib:format("(Value.~s ~s Value.~s)", [K1, Op, K2]);
fmt_pred({rec_cmp, R, F, Op, C}) -> io_lib:format("(Value#~s.~s ~s ~p)", [R, F, Op, C]);
fmt_pred({rec_rel, R, F1, Op, F2}) -> io_lib:format("(Value#~s.~s ~s Value#~s.~s)", [R, F1, Op, R, F2]);
fmt_pred({andalso_p, A, B}) -> ["(", fmt_pred(A), " andalso ", fmt_pred(B), ")"];
fmt_pred({orelse_p, A, B}) -> ["(", fmt_pred(A), " orelse ", fmt_pred(B), ")"];
fmt_pred({not_p, A}) -> ["(not ", fmt_pred(A), ")"].

%% ===================================================================
%% 4. Generate, translate, compile and load one .ks module
%% ===================================================================

-spec build_module([atom() | tuple()]) -> {module(), binary()}.
build_module(Types) ->
    Mod = kylix_refine_fuzz_gen,
    {LiftedTypes, {_, HelpersRev}} = lists:mapfoldl(fun lift_top/2, {1, []}, Types),
    HelperDecls = [io_lib:format("-type ~s() :: ~s.~n", [Name, fmt_type(HT)]) || {Name, HT} <- lists:reverse(HelpersRev)],
    Indexed = lists:enumerate(LiftedTypes),
    OrigIndexed = lists:enumerate(Types),
    Exports = [unicode:characters_to_list([
        io_lib:format("is_~p/1, not_~p/1", [I, I]),
        case guard_ok(T) of true -> io_lib:format(", g_~p/1", [I]); false -> "" end,
        case has_where(T) of true -> io_lib:format(", s_~p/1", [I]); false -> "" end
    ]) || {I, T} <- OrigIndexed],
    Decls = [begin
        {I, OrigT} = lists:keyfind(I, 1, OrigIndexed),
        TName = io_lib:format("t~p", [I]),
        [io_lib:format("-type ~s() :: ~s.~n", [TName, fmt_type(T)]),
         io_lib:format("-spec is_~p(fuzz_val()) -> boolean().~nis_~p(V) -> V is ~s().~n", [I, I, TName]),
         io_lib:format("-spec not_~p(fuzz_val()) -> boolean().~nnot_~p(V) -> V is not ~s().~n", [I, I, TName]),
         case guard_ok(OrigT) of
             true -> io_lib:format("-spec g_~p(fuzz_val()) -> boolean().~ng_~p(V) when V is ~s() -> true;~ng_~p(_) -> false.~n", [I, I, TName, I]);
             false -> ""
         end,
         case has_where(OrigT) of
             true -> io_lib:format("-spec s_~p(~s()) -> ok.~ns_~p(_) -> ok.~n", [I, TName, I]);
             false -> ""
         end]
    end || {I, T} <- Indexed],
    Source = iolist_to_binary([
        "-module(kylix_refine_fuzz_gen).\n",
        "-export([", lists:join(", ", Exports), "]).\n",
        "-type fuzz_val() :: integer() | float() | atom() | binary() | bitstring() | list() | tuple() | map().\n",
        "-record(r1, {a = 0, b = ok}).\n",
        "-record(r2, {x = 1, y = 2, z = <<>>}).\n",
        HelperDecls,
        Decls
    ]),
    case kylix_ks:string(unicode:characters_to_list(Source), "kylix_refine_fuzz_gen.ks") of
        {ok, Erl} ->
            {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list(Erl)),
            Forms = [begin {ok, F} = erl_parse:parse_form(Ts), F end || Ts <- split(Tokens, [])],
            case compile:forms(Forms, [nowarn_unused_vars, nowarn_unused_function, nowarn_shadow_vars, nowarn_types]) of
                {ok, Mod, Beam} ->
                    {module, Mod} = code:load_binary(Mod, ~s"", Beam),
                    {Mod, Source};
                {ok, Mod, Beam, _} ->
                    {module, Mod} = code:load_binary(Mod, ~s"", Beam),
                    {Mod, Source};
                Err ->
                    _ = file:write_file("/tmp/kylix_refine_fuzz_fail.ks", Source),
                    _ = file:write_file("/tmp/kylix_refine_fuzz_fail.erl", unicode:characters_to_binary(Erl)),
                    error({compile_failed, Err})
            end;
        Err ->
            _ = file:write_file("/tmp/kylix_refine_fuzz_fail.ks", Source),
            error({ks_failed, Err})
    end.

-spec split([tuple()], [tuple()]) -> [[tuple()]].
split([{dot, _} = D | T], Acc) -> [lists:reverse(Acc, [D]) | split(T, [])];
split([H | T], Acc) -> split(T, [H | Acc]);
split([], _) -> [].

%% ===================================================================
%% 5. Value generation (boundary + targeted random) and checking
%% ===================================================================

-spec boundary_values() -> [rval()].
boundary_values() ->
    [
        -10, -5, -2, -1, 0, 1, 2, 3, 5, 6, 10, 15,
        -1.5, -0.0, 0.0, 1.5,
        true, false, a, b, c, ok, error, none, other,
        <<>>, <<0>>, <<"ab">>, <<"abc">>, <<"abcd">>, <<1:3>>,
        [], [0], [1, 2], [a, b], [1 | 2], [a | b],
        {}, {a}, {a, 1}, {b, 2}, {c, 3, 4},
        #{}, #{a => 0}, #{a => 1, b => 2}, #{a => 3, b => 1}, #{a => 1, b => 2, c => ok}, #{a => 1, extra => 9},
        {r1, 0, ok}, {r1, -1, a}, {r1, a, b},
        {r2, 1, 2, <<>>}, {r2, 3, 1, <<>>}, {r2, 2, 2, <<"x">>}
    ].

-spec gen_val_for(atom() | tuple(), rand:state()) -> {rval(), rand:state()}.
gen_val_for(any, St) -> gen_any_val(St);
gen_val_for(integer, St) -> {N, St1} = rand:uniform_s(21, St), {N - 11, St1};
gen_val_for(neg_integer, St) -> {N, St1} = rand:uniform_s(10, St), {-N, St1};
gen_val_for(non_neg_integer, St) -> {N, St1} = rand:uniform_s(11, St), {N - 1, St1};
gen_val_for(pos_integer, St) -> rand:uniform_s(10, St);
gen_val_for(float, St) -> {F, St1} = rand:uniform_s(St), {(F - 0.5) * 10.0, St1};
gen_val_for(number, St) ->
    {K, St1} = rand:uniform_s(2, St),
    if K =:= 1 -> gen_val_for(integer, St1); true -> gen_val_for(float, St1) end;
gen_val_for(boolean, St) -> pick({true, false}, St);
gen_val_for(atom, St) -> pick({a, b, c, ok, error, none, true, false}, St);
gen_val_for(binary, St) ->
    {Len, St1} = rand:uniform_s(6, St),
    {binary:copy(<<$x>>, Len - 1), St1};
gen_val_for({range, Lo, Hi}, St) ->
    {D, St1} = rand:uniform_s(max(1, Hi - Lo + 3), St),
    {Lo - 1 + D - 1, St1};
gen_val_for({lit_int, N}, St) ->
    {D, St1} = rand:uniform_s(3, St),
    {N + D - 2, St1};
gen_val_for({lit_atom, A}, St) ->
    {K, St1} = rand:uniform_s(2, St),
    if K =:= 1 -> {A, St1}; true -> pick({a, b, c, none}, St1) end;
gen_val_for(empty_list, St) -> pick({[], [1], [1 | 2]}, St);
gen_val_for(any_list, St) -> pick({[], [1, 2], [a | b], 0}, St);
gen_val_for(any_tuple, St) -> pick({{}, {a}, {a, 1}, {b, 2, 3}, {c, 0}}, St);
gen_val_for(any_map, St) -> pick({#{}, #{a => 1}, #{a => 1, b => 2}, #{a => 1, b => 2, c => 3}}, St);
gen_val_for({list, T}, St) ->
    {Len, St1} = rand:uniform_s(4, St),
    lists:mapfoldl(fun(_, S) -> gen_val_for(T, S) end, St1, lists:seq(1, Len - 1));
gen_val_for({nonempty_list, T}, St) ->
    {Len, St1} = rand:uniform_s(3, St),
    lists:mapfoldl(fun(_, S) -> gen_val_for(T, S) end, St1, lists:seq(1, Len));
gen_val_for({tuple, Ts}, St) ->
    {Es, St1} = lists:mapfoldl(fun(T, S) -> gen_val_for(T, S) end, St, Ts),
    {list_to_tuple(Es), St1};
gen_val_for({map, Req, Opt, Open}, St) ->
    {M1, St1} = lists:foldl(fun({K, T}, {Acc, S}) ->
        {V, S1} = gen_val_for(T, S),
        {Acc#{K => V}, S1}
    end, {#{}, St}, Req),
    {M2, St2} = lists:foldl(fun({K, T}, {Acc, S}) ->
        {Inc, S1} = rand:uniform_s(2, S),
        case Inc of
            1 -> {V, S2} = gen_val_for(T, S1), {Acc#{K => V}, S2};
            2 -> {Acc, S1}
        end
    end, {M1, St1}, Opt),
    {Extra, St3} = rand:uniform_s(3, St2),
    case {Open, Extra} of
        {_, 1} -> {M2#{extra => 42}, St3};
        _ -> {M2, St3}
    end;
gen_val_for({record, r1, Fs}, St) ->
    {A, St1} = case lists:keyfind(a, 1, Fs) of {a, Ta} -> gen_val_for(Ta, St); false -> gen_any_val(St) end,
    {B, St2} = case lists:keyfind(b, 1, Fs) of {b, Tb} -> gen_val_for(Tb, St1); false -> gen_any_val(St1) end,
    {{r1, A, B}, St2};
gen_val_for({record, r2, Fs}, St) ->
    {X, St1} = case lists:keyfind(x, 1, Fs) of {x, Tx} -> gen_val_for(Tx, St); false -> gen_val_for(integer, St) end,
    {Y, St2} = case lists:keyfind(y, 1, Fs) of {y, Ty} -> gen_val_for(Ty, St1); false -> gen_val_for(integer, St1) end,
    {{r2, X, Y, <<>>}, St2};
gen_val_for({union, Ts}, St) ->
    {I, St1} = rand:uniform_s(length(Ts), St),
    gen_val_for(lists:nth(I, Ts), St1);
gen_val_for({where, Base, _}, St) ->
    gen_val_for(Base, St).

-spec gen_any_val(rand:state()) -> {rval(), rand:state()}.
gen_any_val(St) ->
    B = boundary_values(),
    {I, St1} = rand:uniform_s(length(B), St),
    {lists:nth(I, B), St1}.

-spec check_all(module(), [atom() | tuple()], rand:state(), non_neg_integer(), [tuple()]) -> {non_neg_integer(), [tuple()], rand:state()}.
check_all(Mod, Types, St, Checks, Fails) ->
    BaseVals = boundary_values(),
    lists:foldl(fun({I, T}, {CAcc, FAcc, S}) ->
        {RandVals, S1} = lists:mapfoldl(fun(_, Si) -> gen_val_for(T, Si) end, S, lists:seq(1, ?RAND_VALS)),
        Vals = BaseVals ++ RandVals,
        IsFn = list_to_atom(unicode:characters_to_list(["is_", integer_to_list(I)])),
        NotFn = list_to_atom(unicode:characters_to_list(["not_", integer_to_list(I)])),
        GFn = list_to_atom(unicode:characters_to_list(["g_", integer_to_list(I)])),
        SFn = list_to_atom(unicode:characters_to_list(["s_", integer_to_list(I)])),
        DoG = guard_ok(T),
        DoS = has_where(T),
        TStr = unicode:characters_to_list(fmt_type(T)),
        Name = ~f"t{{I}}",
        {C1, F1} = lists:foldl(fun(V, {C, F}) ->
            Exp = eval_type(T, V),
            GotIs = Mod:IsFn(V),
            GotNot = Mod:NotFn(V),
            F_a = case GotIs =:= Exp of true -> F; false -> [{"is", Name, TStr, V, Exp, GotIs} | F] end,
            F_b = case GotNot =:= (not Exp) of true -> F_a; false -> [{"is_not", Name, TStr, V, not Exp, GotNot} | F_a] end,
            {C_a, F_c} = case DoG of
                true ->
                    GotG = Mod:GFn(V),
                    {C + 3, case GotG =:= Exp of true -> F_b; false -> [{"guard", Name, TStr, V, Exp, GotG} | F_b] end};
                false ->
                    {C + 2, F_b}
            end,
            case DoS of
                true ->
                    GotS = try Mod:SFn(V), true catch error:{badtype, _} -> false end,
                    {C_a + 1, case GotS =:= Exp of true -> F_c; false -> [{"spec", Name, TStr, V, Exp, GotS} | F_c] end};
                false ->
                    {C_a, F_c}
            end
        end, {CAcc, FAcc}, Vals),
        {C1, F1, S1}
    end, {Checks, Fails, St}, lists:enumerate(Types)).
