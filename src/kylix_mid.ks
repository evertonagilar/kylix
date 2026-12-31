%%%-------------------------------------------------------------------
%%% Kylix Compiler - File 2 of 3: Middle-End (Lowering & Core IR)
%%% Transforms Erlang/OTP 29 AST into normalized Core IR.
%%%-------------------------------------------------------------------
-module(kylix_mid).
-export([lower/2, type_warnings/2, format_error/1, describe_error/1, module_facts/1]).
-export_type([var_id/0, ir/0, ir_pattern/0, ir_guard/0, ir_clause/0, ir_function/0, ir_module/0, record_id/0, segment/0, fail_kind/0, module_facts/0]).

%% ===================================================================
%% Types: the intermediate representation
%% ===================================================================

-type line() :: kylix_front:line().
-type fa() :: kylix_front:fa().
-type expr() :: kylix_front:expr().
-type clause() :: kylix_front:clause().
-type field_defs() :: kylix_front:field_defs().
-type record_module() :: kylix_front:record_module().

%% A variable of the program is a number, that no other variable of the function has.
-type var_id() :: non_neg_integer().

-type compile_opt() :: atom() | {atom(), atom() | integer() | boolean() | binary() | charlist() | [atom() | tuple()] | tuple()}.
-type literal_val() :: atom() | number() | bitstring() | [literal_val()] | tuple() | #{literal_val() => literal_val()}.
-type error_reason() :: atom() | binary() | charlist() | tuple().
-type erl_type() :: erl_types:erl_type().

-type ir() :: {lit, literal_val()} | {var, var_id()} | {tuple, [ir()]} | {cons, ir(), ir()} | {bin_build, line(), [segment()]}
    | {map_new, line(), [{assoc | exact, ir(), ir()}]} | {map_put, line(), ir(), [{assoc | exact, ir(), ir()}]}
    | {rec_new, line(), record_id(), [{atom(), ir()}]} | {rec_upd, line(), ir(), record_id(), [{atom(), ir()}]} | {rec_get, line(), ir(), record_id(), atom()}
    | {trad_rec_upd, line(), atom(), Size :: pos_integer(), ir(), [{Index :: pos_integer(), ir()}]}
    | {seq, ir(), ir()} | {bind, var_id(), Value :: ir(), Body :: ir()} | {assign, var_id(), ir()} | {match, line(), ir_pattern(), ir()}
    | {call_local, line(), atom(), arity(), [ir()]} | {call_ext, line(), module(), atom(), [ir()]} | {call_fun, line(), ir(), [ir()]}
    | {apply_dyn, line(), Module :: ir(), Function :: ir(), [ir()]} | {send, line(), ir(), ir()} | {make_fun, line(), atom(), arity(), Free :: [var_id()]}
    | {case_e, line(), [ir()], [ir_clause()], fail_kind()} | {receive_e, line(), [ir_clause()], none | {Timeout :: ir(), ir()}}
    | {try_e, line(), ir(), Of :: [ir_clause()], Catch :: [ir_clause()], After :: none | ir()} | {old_catch, line(), ir()}.
-type ir_clause() :: {ir_clause, line(), [ir_pattern()], [[ir_guard()]], Body :: ir()}.
%% The error when no clause matches.
-type fail_kind() :: function_clause | case_clause | if_clause | else_clause | try_clause.
%% p_var binds a variable, and p_bound compares with one that has a value.
-type ir_pattern() :: {p_wild} | {p_var, var_id()} | {p_bound, var_id()} | {p_lit, literal_val()} | {p_tuple, [ir_pattern()]} | {p_cons, ir_pattern(), ir_pattern()}
    | {p_alias, ir_pattern(), ir_pattern()} | {p_map, [{Key :: ir(), ir_pattern()}]} | {p_nrec, record_id(), [{atom(), ir_pattern()}]}
    | {p_bin, [{p_bin_seg, line(), ir_pattern(), Size :: ir(), bin_spec()}]}.
-type ir_guard() :: {g_lit, literal_val()} | {g_var, var_id()} | {g_tuple, [ir_guard()]} | {g_cons, ir_guard(), ir_guard()}
    | {g_map, none | ir_guard(), [{assoc | exact, ir_guard(), ir_guard()}]} | {g_bin, [{g_bin_seg, line(), ir_guard(), Size :: ir_guard(), bin_spec()}]}
    | {g_bif, atom(), [ir_guard()]} | {g_andalso, ir_guard(), ir_guard()} | {g_orelse, ir_guard(), ir_guard()}
    | {g_trad_rec_get, ir_guard(), atom(), Size :: pos_integer(), Index :: pos_integer()} | {g_nrec_get, ir_guard(), record_id(), atom()}.
-type segment() :: {bin_seg, line(), ir(), Size :: ir(), bin_spec()}.
-type bin_spec() :: #{type := atom(), unit := pos_integer(), endian := big | little | native, signed := signed | unsigned, is_str := boolean()}.
-type record_id() :: wildcard | {local, atom()} | {remote, module(), atom()}.
-type ir_function() :: #{name := atom(), arity := arity(), line := line(), params := [var_id()], body := ir(), file => file:filename()}.
-type ir_module() :: #{module := module(), file := file:filename(), exports := [fa()], attrs := [{atom(), literal_val()}],
    native_records := [{atom(), Exported :: boolean(), [{atom(), Default :: literal_val()}]}], on_load := undefined | fa(), nifs := [fa()], inlined := [fa()],
    functions := [ir_function()]}.

%% The names in scope. {outer, Name} is a variable from outside with the name of a new one: see shadow/2.
%% {self, Name} is the function of a fun with a name, or of a variable that has a fun: who calls it needs no fun.
-type env() :: #{atom() | {outer, atom()} => var_id(), {self, atom()} => {var_id(), atom(), arity(), [var_id()]}}.
-type state() :: #{module := module(), file := file:filename(), locals := sets:set(fa()), imports := #{fa() => module()}, no_auto := no_auto(),
    tuple_calls := boolean(), records := #{atom() => field_defs()}, native_rec_names := sets:set(atom()), next_var := var_id(),
    next_lift := non_neg_integer(), next_named := non_neg_integer(), lifted := [ir_function()], has_funs := boolean(), helper := none | module(), function => fa(), files := #{fa() => file:filename()}, main := file:filename()}.
%% What a comprehension makes of its elements.
-type comp_kind() :: list | bin | map | count | sum.
-type no_auto() :: all | sets:set(fa()).

%% Copies of small functions: what each variable is in the place of the call, and the next free number.
-type copy() :: {#{var_id() => ir()}, Next :: var_id()}.
-type small() :: {#{fa() => {[var_id()], [ir_clause()], used | unused}}, Next :: var_id()}.

%% In the checks of types and of slow constructions, the program is as the OTP gives it (erl_parse).
-type form() :: tuple().
%% One of erl_types, or none when there is no value.
-type t() :: none | erl_type().
-type types() :: #{Variable :: atom() => t()}.
%% The function whose result the expression is, with what its specification says.
-type tail() :: none | {fa(), t()}.
-type spec() :: none | [{Args :: [t()], Result :: t()}].
%% How a type is read: the module of its names, the values of its variables, and how deep it may still go.
%% literal: the text that is written there, which is not in a t().
-type context() :: #{module := module(), vars := #{atom() => {form, form()} | {type, t()}}, depth := integer(), literal => binary()}.
-type module_facts() :: info().
-type info() :: #{types := map(), records := map(), refined := map(), specs := map(), exports := all | [fa()]}.
%% Where a value is wrong, the type as it was written, and what is there.
-type refuted() :: none | {Path :: [literal_val()], Type :: iodata(), t()}.
%% What was evaluated before an expression, the last one first.
-type seen() :: [form() | tuple() | [[form()]]].

%% ===================================================================
%% Public API
%% ===================================================================

-spec lower(kylix_front:module_ast(), Opts :: [compile_opt()]) -> {ok, ir_module()} | {error, Reason :: error_reason()}.
lower(ModAST, Opts) ->
    Mod = ModAST.module,
    case Mod of
        undefined -> {error, missing_module_attribute};
        _ ->
            try
                lower_module(ModAST, Opts)
            catch
                throw:{compile_error, Err} -> {error, Err}
            end
    end.

-spec lower_module(kylix_front:module_ast(), Opts :: [compile_opt()]) -> {ok, ir_module()}.
lower_module(ModAST, Opts) ->
    Mod = ModAST.module,
    File = ModAST.file,
    AllOpts = ModAST.compile_opts ++ Opts,
    Fns0 = ModAST.functions,
    LocalSet = sets:from_list([{N, A} || {func, _, N, A, _} <- Fns0]),
    ImportMap = build_import_map(ModAST.imports),
    NoAuto = collect_no_auto_import(AllOpts),
    NativeRecs = ModAST.native_records,
    NativeRecNames = sets:from_list([N || {N, _, _} <- NativeRecs]),
    St0 = #{
        module => Mod,
        file => File,
        main => File,
        files => maps:get(files, ModAST, #{}),
        locals => LocalSet,
        imports => ImportMap,
        no_auto => NoAuto,
        tuple_calls => (tuple_calls in AllOpts),
        records => ModAST.records,
        native_rec_names => NativeRecNames,
        next_var => 1,
        next_lift => 0, next_named => 0,
        lifted => [],
        has_funs => false,
        helper => case lists:keyfind(helper, 1, ModAST.attrs) of
            {_, [{Target, _}]} -> Target;
            {_, [Target]} -> Target;
            false -> none
        end
    },
    {IRFns0, St1} = lists:mapfoldl(fun lower_func/2, St0, Fns0),
    LiftedFns = St1.lifted.reverse(),
    ModInfoFns = make_module_info_fns(Mod),
    Exp0 = case export_all in AllOpts of
        true -> [{N, A} || {func, _, N, A, _} <- Fns0];
        false -> ModAST.exports
    end,
    Exports = lists:usort([{module_info, 0}, {module_info, 1} | Exp0]),
    %% The functions of a library in C take the place of these when it is loaded.
    {Fns1, Inlined} = case ModAST of
        #{on_load := undefined, nifs := []} -> small_calls(IRFns0 ++ LiftedFns, Exports, no_inline not in AllOpts);
        _ -> {IRFns0 ++ LiftedFns, []}
    end,
    AllFns = Fns1 ++ ModInfoFns,
    NativeRecsIR = [{N, IsExp, [{F, eval_rec_def(D)} || {F, D} <- Fs]}
                    || {N, IsExp, Fs} <- NativeRecs],
    {ok, #{
        module => Mod,
        file => File,
        exports => Exports,
        attrs => ModAST.attrs,
        native_records => NativeRecsIR,
        on_load => ModAST.on_load,
        nifs => ModAST.nifs,
        inlined => Inlined,
        functions => AllFns
    }}.

-spec eval_rec_def(none | expr()) -> literal_val().
eval_rec_def(none) -> none;
eval_rec_def(AST) -> eval_const(AST).

-spec eval_const(expr()) -> literal_val().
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
-spec const_bin([kylix_front:bin_elem()]) -> binary() | none.
const_bin(Elems) -> const_bin(Elems, []).

-spec const_bin([kylix_front:bin_elem()], iolist()) -> binary() | none.
const_bin([], Acc) -> list_to_binary(Acc.reverse());
const_bin([{bin_elem, _, {str, _, S}, default, default} | Es], Acc) -> const_bin(Es, [[C band 255 || C <- S] | Acc]);
const_bin([{bin_elem, _, {int, _, N}, default, default} | Es], Acc) -> const_bin(Es, [N band 255 | Acc]);
%% Every ~"text" is one of these.
const_bin([{bin_elem, _, {str, _, S}, default, [utf8]} | Es], Acc) ->
    case unicode:characters_to_binary(S) of B when is_binary(B) -> const_bin(Es, [B | Acc]); _ -> none end;
const_bin(_, _) -> none.

-spec build_import_map([{module(), [fa()]}]) -> #{fa() => module()}.
build_import_map(Imports) ->
    lists:foldl(fun({Mod, FAs}, Acc) ->
        FAs.fold(Acc, (FA, M) -> M#{FA => Mod})
    end, #{}, Imports).

-spec collect_no_auto_import(Opts :: [compile_opt()]) -> no_auto().
collect_no_auto_import(Opts) ->
    lists:foldl(fun
        (no_auto_import, _) -> all;
        ({no_auto_import, _}, all) -> all;
        ({no_auto_import, List}, Set) -> sets:union(Set, sets:from_list(List));
        (_, Acc) -> Acc
    end, sets:new(), Opts).

-spec make_module_info_fns(module()) -> [ir_function()].
make_module_info_fns(Mod) ->
    [
        #{name => module_info, arity => 0, line => 0, params => [],
          body => {call_ext, 0, erlang, get_module_info, [{lit, Mod}]}},
        #{name => module_info, arity => 1, line => 0, params => [1],
          body => {call_ext, 0, erlang, get_module_info, [{lit, Mod}, {var, 1}]}}
    ].

-spec fresh_var(state()) -> {var_id(), state()}.
fresh_var(St) ->
    N = St.next_var,
    {N, St#{next_var => N + 1}}.

-spec fresh_vars(non_neg_integer(), state()) -> {[var_id()], state()}.
fresh_vars(0, St) -> {[], St};
fresh_vars(K, St) ->
    {V, St1} = fresh_var(St),
    {Vs, St2} = fresh_vars(K - 1, St1),
    {[V | Vs], St2}.

%% The names of the official compiler: -f/0-fun-0- is the first fun of f/0, and -f/0-Loop/1-0- one that is called Loop.
-spec fresh_lift_name(charlist(), state()) -> {atom(), state()}.
fresh_lift_name(Prefix, St) -> {lift_name(Prefix, St.next_lift, St), St#{next_lift => St.next_lift + 1}}.

-spec lift_name(charlist(), non_neg_integer(), state()) -> atom().
lift_name(Prefix, N, St) ->
    {F, A} = St.function,
    list_to_atom(unicode:characters_to_list(["-", atom_to_list(F), "/", integer_to_list(A), "-", Prefix, "-", integer_to_list(N), "-"])).

-spec add_lifted(ir_function(), state()) -> state().
add_lifted(FnMap, St) ->
    St#{lifted => [FnMap#{body := without_funs(FnMap.body, St), file => St.file} | St.lifted]}.

%% F = fun() -> ... end has nothing to do when all that uses F are calls: they go to its function.
-spec without_funs(ir(), state()) -> ir().
without_funs(Body, #{has_funs := false}) -> Body;
without_funs(Body, _) -> without_funs1(Body, used_ids(Body, #{})).

-spec without_funs1(T, #{var_id() => []}) -> T when T :: term().
without_funs1({seq, {match, _, {p_var, V}, {make_fun, _, _, _, _}}, Rest}, Used) when not is_map_key(V, Used) -> without_funs1(Rest, Used);
without_funs1({Op, _} = E, _) when Op === lit; Op === p_lit; Op === g_lit -> E;
without_funs1([H | T], Used) -> [without_funs1(H, Used) | without_funs1(T, Used)];
without_funs1(T, Used) when is_tuple(T) -> list_to_tuple(without_funs1(tuple_to_list(T), Used));
without_funs1(E, _) -> E.

%% The variables that some code uses.
-spec used_ids(ir() | [ir()] | tuple(), #{var_id() => []}) -> #{var_id() => []}.
used_ids({make_fun, _, _, _, Ids}, Acc) -> Ids.fold(Acc, (Id, A) -> A#{Id => []});
used_ids({Op, _}, Acc) when Op === lit; Op === p_lit; Op === g_lit; Op === p_var -> Acc;
used_ids({_, Id}, Acc) when is_integer(Id) -> Acc#{Id => []};
used_ids([H | T], Acc) -> used_ids(T, used_ids(H, Acc));
used_ids(T, Acc) when is_tuple(T) -> used_ids(tuple_to_list(T), Acc);
used_ids(_, Acc) -> Acc.

%% ===================================================================
%% Function Lowering
%% ===================================================================

-spec lower_func({func, line(), atom(), arity(), [clause()]}, state()) -> {ir_function(), state()}.
lower_func({func, Line, Name, Arity, Clauses}, St0) ->
    #{files := Files, main := Main} = St0,
    St1 = St0#{next_var => 1, next_lift => 0, next_named => 0, function => {Name, Arity}, file => maps:get({Name, Arity}, Files, Main)},
    {Params, St2} = fresh_vars(Arity, St1),
    Scrutinees = [{var, P} || P <- Params],
    {IRClauses, St3} = lower_clauses(Clauses, #{}, St2),
    Body = without_funs({case_e, Line, Scrutinees, IRClauses, function_clause}, St3),
    {#{name => Name, arity => Arity, line => Line, params => Params, body => Body, file => St3.file}, St3}.

-spec lower_clauses([clause()], env(), state()) -> {[ir_clause()], state()}.
lower_clauses(Clauses, Env, St) ->
    lists:mapfoldl((C, S) -> lower_clause(C, Env, S), St, Clauses).

-spec lower_clause(clause(), env(), state()) -> {ir_clause(), state()}.
lower_clause({clause, Line, Pats, Guards, Body}, Env0, St0) ->
    {IRPats, EnvPats, St1} = lower_pats(Pats, Env0, St0),
    Env1 = visible(EnvPats),
    {IRGuards, St2} = lower_guard_seq(Guards, Env1, St1),
    {IRBody, _Env2, St3} = lower_seq(Body, Env1, St2),
    {{ir_clause, Line, IRPats, IRGuards, IRBody}, St3}.

%% ===================================================================
%% Small functions in the place of their calls
%% ===================================================================

%% A call to a small function of the module that is not exported becomes the clauses of the function.
%% Only what cannot fail comes: a clause that does anything else, and the case of no clause at all, is
%% the call that was there. So errors and stack traces are the same as without this.
%% Gives the names of these functions too: a helper cannot replace them.
-spec small_calls([ir_function()], Exports :: [fa()], Wanted :: boolean()) -> {[ir_function()], Copied :: [fa()]}.
small_calls(Fns, _, false) -> {Fns, []};
small_calls(Fns, Exports, true) ->
    Small = maps:from_list([{{N, A}, {Ps, Cs, unused}} || #{name := N, arity := A, params := Ps, body := {case_e, _, _, Cs, function_clause}} <- Fns,
        {N, A} not in Exports, length(Cs) =< 6, is_small(Cs, Ps)]),
    case map_size(Small) of
        0 -> {Fns, []};
        _ ->
            {Fns1, {Left, _}} = lists:mapfoldl(fun(#{name := N, arity := A, body := Body0} = F, S0) -> {Body, S} = small_last(Body0, {N, A}, S0), {F#{body := Body}, S} end, {Small, 1 bsl 20}, Fns),
            {Fns1, lists:sort([FA || {FA, {_, _, used}} <- Left.to_list()])}
    end.

%% It has no more than a few steps, and most of its clauses need no call to it.
-spec is_small([ir_clause()], [var_id()]) -> boolean().
is_small(Cs, Ps) ->
    erts_debug:flat_size(Cs) =< 280 andalso begin
        {Copies, _} = copy_clauses(Cs, 0, call, {maps:from_list([{P, {var, P}} || P <- Ps]), 0}),
        2 * length([1 || {ir_clause, _, _, _, B} <- Copies, B !== call]) >= length(Cs)
    end.

%% A loop, that ends with a call to its own function, does not get its copy: it would only be one more test at each turn.
-spec small_last(ir(), fa(), small()) -> {ir(), small()}.
small_last({call_local, L, F, A, Args0}, {F, A}, S0) -> {Args, S} = small(Args0, S0), {{call_local, L, F, A, Args}, S};
small_last({seq, E0, Rest0}, FA, S0) -> {E, S1} = small(E0, S0), {Rest, S} = small_last(Rest0, FA, S1), {{seq, E, Rest}, S};
small_last({bind, V, E0, Rest0}, FA, S0) -> {E, S1} = small(E0, S0), {Rest, S} = small_last(Rest0, FA, S1), {{bind, V, E, Rest}, S};
small_last({case_e, L, Es0, Cs0, Else}, FA, S0) ->
    {Es, S1} = small(Es0, S0),
    {Cs, S} = lists:mapfoldl(fun({ir_clause, CL, Ps, Gs, B0}, S2) -> {B, S3} = small_last(B0, FA, S2), {{ir_clause, CL, Ps, Gs, B}, S3} end, S1, Cs0),
    {{case_e, L, Es, Cs, Else}, S};
small_last(E, _, S) -> small(E, S).

-spec small(T, small()) -> {T, small()} when T :: term().
small({Lit, _} = E, S) when Lit in [lit, g_lit, p_lit] -> {E, S};
small({_, V} = E, S) when is_integer(V); is_atom(V) -> {E, S};
small({call_local, L, F, A, Args0}, S0) ->
    {Args, {Small, Next} = S1} = small(Args0, S0),
    case Small of
        #{{F, A} := {Ps, Cs, _}} ->
            {Values, {Binds, Next1}} = lists:mapfoldl(fun
                ({Op, _} = Arg, Acc) when Op in [var, lit] -> {Arg, Acc};
                (Arg, {Bs, N}) -> {{var, N}, {[{N, Arg} | Bs], N + 1}}
            end, {[], Next}, Args),
            Call = {call_local, L, F, A, Values},
            {Copies, Next2} = copy_clauses(Cs, L, Call, {Ps.zip(Values).to_map(), Next1}),
            %% The variables that a fun has from outside are parameters too, after those that the clauses look at.
            Looked = case Cs of [{ir_clause, _, Pats, _, _} | _] -> Values.take(length(Pats)) end,
            Case = {case_e, L, Looked, Copies ++ [{ir_clause, L, [{p_wild} || _ <- Looked], [], Call}], case_clause},
            {Binds.fold(Case, ({V, E}, Body) -> {bind, V, E, Body}), {Small#{{F, A} := {Ps, Cs, used}}, Next2}};
        _ -> {{call_local, L, F, A, Args}, S1}
    end;
small(T, S0) when is_tuple(T) -> {Es, S} = small(tuple_to_list(T), S0), {list_to_tuple(Es), S};
small([H0 | T0], S0) -> {H, S1} = small(H0, S0), {T, S} = small(T0, S1), {[H | T], S};
small(E, S) -> {E, S}.

%% The clauses with their variables renamed, until one whose test is too much for this
-spec copy_clauses([ir_clause()], line(), Call :: call | ir(), copy()) -> {[{ir_clause, line(), [ir_pattern()], [[ir_guard()]], call | ir()}], Next :: var_id()}.
copy_clauses([{ir_clause, _, Pats0, Guards0, Body0} | Cs], L, Call, {Env, Next} = S0) ->
    try
        {Pats, S1} = lists:mapfoldl(fun copy_pat/2, S0, Pats0),
        {Pats, [[copy_guard(G, element(1, S1)) || G <- Gs] || Gs <- Guards0], S1}
    of
        {Pats1, Guards, S2} ->
            {Body, {_, Next1}} = try copy_body(Body0, L, Call, S2) catch throw:too_much -> {Call, S2} end,
            {Copies, Next2} = copy_clauses(Cs, L, Call, {Env, Next1}),
            {[{ir_clause, L, Pats1, Guards, Body} | Copies], Next2}
    catch
        throw:too_much -> {[], Next}
    end;
copy_clauses([], _, _, {_, Next}) -> {[], Next}.

-spec copy_pat(ir_pattern(), copy()) -> {ir_pattern(), copy()}.
copy_pat({Op} = P, S) when Op === p_wild -> {P, S};
copy_pat({p_lit, _} = P, S) -> {P, S};
copy_pat({p_var, V}, {Env, N}) -> {{p_var, N}, {Env#{V => {var, N}}, N + 1}};
copy_pat({p_bound, V}, {Env, _} = S) -> {{p_bound, element(2, Env[V])}, S};
copy_pat({p_tuple, Ps0}, S0) -> {Ps, S} = lists:mapfoldl(fun copy_pat/2, S0, Ps0), {{p_tuple, Ps}, S};
copy_pat({Op, A0, B0}, S0) when Op in [p_cons, p_alias] ->
    {A, S1} = copy_pat(A0, S0),
    {B, S} = copy_pat(B0, S1),
    {{Op, A, B}, S};
copy_pat(_, _) -> throw(too_much).

-spec copy_guard(ir_guard(), #{var_id() => ir()}) -> ir_guard().
copy_guard({g_lit, _} = G, _) -> G;
copy_guard({g_var, V}, Env) -> {Op, E} = Env[V], {case Op of var -> g_var; lit -> g_lit end, E};
copy_guard({g_tuple, Gs}, Env) -> {g_tuple, [copy_guard(G, Env) || G <- Gs]};
copy_guard({g_bif, F, Gs}, Env) -> {g_bif, F, [copy_guard(G, Env) || G <- Gs]};
copy_guard({Op, A, B}, Env) when Op in [g_cons, g_andalso, g_orelse] -> {Op, copy_guard(A, Env), copy_guard(B, Env)};
copy_guard({g_trad_rec_get, G, Name, Size, I}, Env) -> {g_trad_rec_get, copy_guard(G, Env), Name, Size, I};
copy_guard(_, _) -> throw(too_much).

%% What ends the function: the call here takes the place of the one to the function, which is on no stack trace.
-spec copy_body(ir(), line(), Call :: call | ir(), copy()) -> {ir(), copy()}.
copy_body({call_local, _, F, A, Args}, L, _, {Env, _} = S) -> {{call_local, L, F, A, [copy_value(E, Env) || E <- Args]}, S};
copy_body({seq, {match, ML, {p_var, V}, E0}, Rest0}, L, Call, {Env, N}) ->
    {Rest, S} = copy_body(Rest0, L, Call, {Env#{V => {var, N}}, N + 1}),
    {{seq, {match, ML, {p_var, N}, copy_value(E0, Env)}, Rest}, S};
copy_body({bind, V, E0, Rest0}, L, Call, {Env, N}) ->
    {Rest, S} = copy_body(Rest0, L, Call, {Env#{V => {var, N}}, N + 1}),
    {{bind, N, copy_value(E0, Env), Rest}, S};
copy_body({case_e, _, Es, Cs, _}, L, Call, {Env, _} = S) ->
    Values = [copy_value(E, Env) || E <- Es],
    {Copies, N} = copy_clauses(Cs, L, Call, S),
    Copies.any(({ir_clause, _, _, _, B}) -> B !== Call) orelse throw(too_much),
    {{case_e, L, Values, Copies ++ [{ir_clause, L, [{p_wild} || _ <- Es], [], Call}], case_clause}, {Env, N}};
copy_body(E, _, _, {Env, _} = S) -> {copy_value(E, Env), S}.

-spec copy_value(ir(), #{var_id() => ir()}) -> ir().
copy_value({lit, _} = E, _) -> E;
copy_value({var, V}, Env) when is_map_key(V, Env) -> Env[V];
copy_value({tuple, Es}, Env) -> {tuple, [copy_value(E, Env) || E <- Es]};
copy_value({cons, H, T}, Env) -> {cons, copy_value(H, Env), copy_value(T, Env)};
copy_value({call_ext, L, erlang, F, [_, _] = Es}, Env) when F in ['=:=', '=/=', '==', '/=', '<', '>', '=<', '>='] ->
    {call_ext, L, erlang, F, [copy_value(E, Env) || E <- Es]};
copy_value(_, _) -> throw(too_much).

%% ===================================================================
%% Expression Sequence & Branch Variable Export
%% ===================================================================

-spec lower_seq([expr(), ...], env(), state()) -> {ir(), env(), state()}.
lower_seq([E], Env, St) ->
    lower_expr(E, Env, St);
lower_seq([E | Rest], Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {E2, Env2, St2} = lower_seq(Rest, Env1, St1),
    {{seq, E1, E2}, Env2, St2}.

%% Lower clauses that may export variables bound in all clauses
-spec lower_branch_clauses([clause()], env(), state()) -> {[ir_clause()], env(), state()}.
lower_branch_clauses(Clauses, OuterEnv, St0) ->
    {RawList, St1} = lists:mapfoldl(fun({clause, Line, Pats, Guards, Body}, S0) ->
        {IRPats, Env1, S1} = lower_pats(Pats, OuterEnv, S0),
        {IRGuards, S2} = lower_guard_seq(Guards, Env1, S1),
        {IRBody, Env2, S3} = lower_seq(Body, Env1, S2),
        {{Line, IRPats, IRGuards, IRBody, Env2}, S3}
    end, St0, Clauses),
    %% Find new variable names bound in EVERY clause (not already in OuterEnv)
    OuterKeys = sets:from_list(OuterEnv.keys()),
    NewPerClause = [sets:subtract(sets:from_list([N || N <- E2.keys(), is_atom(N)]), OuterKeys)
                    || {_, _, _, _, E2} <- RawList],
    ExportNames = case NewPerClause of
        [] -> [];
        [First | Rest] ->
            sets:to_list(Rest.fold(First, fun sets:intersection/2)).sort()
    end,
    {ExportPairs, St2} = lists:mapfoldl(fun(Name, S) ->
        {VId, S2} = fresh_var(S),
        {{Name, VId}, S2}
    end, St1, ExportNames),
    NewEnv = ExportPairs.fold(OuterEnv, ({Name, VId}, E) -> E#{Name => VId}),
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

-spec lower_expr(expr(), env(), state()) -> {ir(), env(), state()}.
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
    {tuple_of(IREs), Env1, St1};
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
    case {Pat, P1, E1} of
        {{var, _, Name}, {p_var, Id}, {make_fun, _, F, A, Free}} -> {{match, L, P1, E1}, Env2#{{self, Name} => {Id, F, A, Free}}, St2#{has_funs := true}};
        _ -> {{match, L, P1, E1}, Env2, St2}
    end;
lower_expr({unop, L, Op, E}, Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {operation(L, Op, [E1]), Env1, St1};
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
lower_expr({binop, L, Op, {comp, _, list, _, _} = List, {nil, _}}, Env, St) when Op === '=:='; Op === '=/='; Op === '=='; Op === '/=' ->
    {Count, _, St1} = lower_total(L, count, List, Env, St),
    {operation(L, Op, [Count, {lit, 0}]), Env, St1};
lower_expr({binop, L, Op, A, B}, Env0, St0) ->
    {A1, Env1, St1} = lower_expr(A, Env0, St0),
    {B1, Env2, St2} = lower_expr(B, Env1, St1),
    {operation(L, Op, [A1, B1]), Env2, St2};
lower_expr({map, L, Base, Fields}, Env0, St0) ->
    {BaseIR, Env1, St1} = case Base of
        none -> {none, Env0, St0};
        _ -> lower_expr(Base, Env0, St0)
    end,
    {FieldsIR, Env2, St2} = lower_map_fields(Fields, Env1, St1),
    case BaseIR of
        none ->
            Constant = FieldsIR.all(({_, K, V}) -> all_lit([K, V])),
            {case Constant of
                 true -> {lit, maps:from_list([{K, V} || {_, {lit, K}, {lit, V}} <- FieldsIR])};
                 false -> {map_new, L, FieldsIR}
             end, Env2, St2};
        _ -> {{map_put, L, BaseIR, FieldsIR}, Env2, St2}
    end;
lower_expr({bin, L, Elems}, Env0, St0) ->
    case const_bin(Elems) of
        none ->
            {SegsIR, Env1, St1} = lower_bin_elems(by_characters(Elems, true), Env0, St0),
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
    case maps:find(Name, St0.records) of
        {ok, DefFields} ->
            {E1, Env1, St1} = lower_expr(E, Env0, St0),
            Size = length(DefFields) + 1,
            {{call_ext, L, erlang, is_record, [E1, {lit, Name}, {lit, Size}]}, Env1, St1};
        error ->
            %% Native record check!
            {E1, Env1, St1} = lower_expr(E, Env0, St0),
            Mod = St0.module,
            {{call_ext, L, erlang, is_record, [E1, {lit, Mod}, {lit, Name}]}, Env1, St1}
    end;
lower_expr({call, L, {local, record_info}, [{atom, _, size}, {atom, _, Name}]}, Env, St) ->
    DefFields = get_trad_record(Name, L, St),
    {{lit, length(DefFields) + 1}, Env, St};
lower_expr({call, L, {local, record_info}, [{atom, _, fields}, {atom, _, Name}]}, Env, St) ->
    DefFields = get_trad_record(Name, L, St),
    {{lit, [F || {F, _} <- DefFields]}, Env, St};
%% In a helper, inherited(...) calls the function that this one replaces.
lower_expr({call, L, {local, inherited}, Args}, Env0, #{helper := Mod, function := {F, A}} = St) when Mod !== none ->
    length(Args) === A orelse throw({compile_error, {inherited_arity, L, {F, A}}}),
    Name = list_to_atom(unicode:characters_to_list(["inherited ", atom_to_list(F)])),
    lower_expr({call, L, {remote, {atom, L, Mod}, {atom, L, Name}}, Args}, Env0, St);
%% length([E || ...]) and [E || ...] =:= [] count, with no list.
lower_expr({call, L, {local, F}, [{comp, _, list, _, _} = List]}, Env, St) when F === length; F === '.sum' ->
    case resolve_local_call(L, F, 1, [], St) of
        {call_ext, _, erlang, length, _} -> lower_total(L, count, List, Env, St);
        {call_local, _, '.sum', _, _} -> lower_total(L, sum, List, Env, St);
        _ -> {ListIR, _, St1} = lower_expr(List, Env, St), {resolve_local_call(L, F, 1, [ListIR], St1), Env, St1}
    end;
lower_expr({call, L, {local, F}, Args}, Env0, St0) ->
    Arity = length(Args),
    case F === apply andalso resolve_local_call(L, F, Arity, [], St0) of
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
        #{tuple_calls := true} when element(1, M1) !== lit ->
            {IR, St4} = tuple_call(L, M1, F1, ArgsIR, St3),
            {IR, Env3, St4};
        _ -> {{apply_dyn, L, M1, F1, ArgsIR}, Env3, St3}
    end;
%% A fun with a name that calls itself, and F = fun() -> ... end, F(), need no fun for it.
lower_expr({call, L, {expr, {var, _, Name}}, Args}, Env0, St0)
  when map_get(Name, Env0) === element(1, map_get({self, Name}, Env0)), length(Args) === element(3, map_get({self, Name}, Env0)) ->
    {_, F, Arity, Free} = map_get({self, Name}, Env0),
    {ArgsIR, Env1, St1} = lower_expr_list(Args, Env0, St0),
    {{call_local, L, F, Arity + length(Free), ArgsIR ++ [{var, V} || V <- Free]}, Env1, St1};
lower_expr({call, L, {expr, FunE}, Args}, Env0, St0) ->
    {F1, Env1, St1} = lower_expr(FunE, Env0, St0),
    {ArgsIR, Env2, St2} = lower_expr_list(Args, Env1, St1),
    case F1 of
        {make_fun, _, F, A, Free} when A === length(Args) -> {{call_local, L, F, A + length(Free), ArgsIR ++ [{var, V} || V <- Free]}, Env2, St2};
        _ -> {{call_fun, L, F1, ArgsIR}, Env2, St2}
    end;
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
    case sets:is_element({F, A}, St.locals) of
        true ->
            {{make_fun, L, F, A, []}, Env, St};
        false ->
            case maps:find({F, A}, St.imports) of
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

-spec lower_expr_list([expr()], env(), state()) -> {[ir()], env(), state()}.
lower_expr_list([], Env, St) -> {[], Env, St};
lower_expr_list([E | Rest], Env0, St0) ->
    {E1, Env1, St1} = lower_expr(E, Env0, St0),
    {Rest1, Env2, St2} = lower_expr_list(Rest, Env1, St1),
    {[E1 | Rest1], Env2, St2}.

%% A tuple with nothing to compute is a constant of the module.
-spec tuple_of([ir()]) -> ir().
tuple_of(Es) ->
    case all_lit(Es) of
        true -> {lit, list_to_tuple([V || {lit, V} <- Es])};
        false -> {tuple, Es}
    end.

-spec operation(line(), atom(), [ir()]) -> ir().
operation(L, Op, Args) ->
    case all_lit(Args) andalso computed(Op, [V || {lit, V} <- Args]) of
        {ok, V} -> {lit, V};
        _ -> {call_ext, L, erlang, Op, Args}
    end.

-spec guard_operation(atom(), [ir_guard()]) -> ir_guard().
guard_operation(Op, Args) ->
    Values = [V || {g_lit, V} <- Args],
    case length(Values) =:= length(Args) andalso computed(Op, Values) of
        {ok, V} -> {g_lit, V};
        _ -> {g_bif, Op, Args}
    end.

%% -1 or 60 * 1000. What fails does it when the program runs, and a number that takes much space is not kept.
-spec computed(atom(), [literal_val()]) -> {ok, number()} | false.
computed(Op, [A]) when Op in ['-', '+'], is_number(A) -> {ok, erlang:Op(A)};
computed('bnot', [A]) when is_integer(A) -> {ok, bnot A};
computed(Op, [A, B]) when Op in ['+', '-', '*'], is_integer(A), is_integer(B) -> small(erlang:Op(A, B));
computed(Op, [A, B]) when Op in ['div', 'rem'], is_integer(A), is_integer(B), B =/= 0 -> {ok, erlang:Op(A, B)};
computed(Op, [A, B]) when Op in ['band', 'bor', 'bxor'], is_integer(A), is_integer(B) -> {ok, erlang:Op(A, B)};
computed(Op, [A, B]) when Op in ['bsl', 'bsr'], is_integer(A), is_integer(B), abs(B) =< 64 -> small(erlang:Op(A, B));
computed(_, _) -> false.

-spec small(integer()) -> {ok, integer()} | false.
small(N) when abs(N) < 1 bsl 128 -> {ok, N};
small(_) -> false.

-spec all_lit([ir()]) -> boolean().
all_lit([]) -> true;
all_lit([{lit, _} | T]) -> all_lit(T);
all_lit(_) -> false.

-spec lower_map_fields([kylix_front:map_field()], env(), state()) -> {[{assoc | exact, ir(), ir()}], env(), state()}.
lower_map_fields([], Env, St) -> {[], Env, St};
lower_map_fields([{Op, K, V} | Rest], Env0, St0) ->
    {K1, Env1, St1} = lower_expr(K, Env0, St0),
    {V1, Env2, St2} = lower_expr(V, Env1, St1),
    {Rest1, Env3, St3} = lower_map_fields(Rest, Env2, St2),
    {[{Op, K1, V1} | Rest1], Env3, St3}.

%% A text with a size or a type is as many parts, each one a character. One that has neither, or in UTF, stays whole.
-spec by_characters([kylix_front:bin_elem()], Effects :: boolean()) -> [kylix_front:bin_elem()].
by_characters(Elems, Effects) -> Elems.flatmap(fun
    ({bin_elem, L, {str, L1, S}, default, default}) -> [{bin_elem, L, {str, L1, [C band 255 || C <- S]}, default, default}];
    ({bin_elem, L, {str, _, S} = V, Size, Types}) ->
        case Types =/= default andalso lists:any(T -> T in [utf8, utf16, utf32], Types) of
            true ->
                Native = erlang:system_info(endian),
                [{bin_elem, L, V, Size, [T === native ? Native : T || T <- Types]}];
            false when not Effects orelse Size === default orelse element(1, Size) in [int, var] -> [{bin_elem, L, {int, L, C}, Size, Types} || C <- S];
            %% The size is evaluated once, also for a text with no characters: lower_bin_elems/3.
            false -> [{bin_elem, L, V, Size, Types}]
        end;
    (E) -> [E]
end).

-spec lower_bin_elems([kylix_front:bin_elem()], env(), state()) -> {[segment()], env(), state()}.
lower_bin_elems([], Env, St) -> {[], Env, St};
lower_bin_elems([{bin_elem, L, {str, _, S}, Size, Types} | Rest], Env, St0) when Size =/= default ->
    {Name, St1} = fresh_lift_name("size", St0),
    Once = {bin_elem, L, {block, L, [{match, L, {var, L, Name}, Size}, {bin, L, []}]}, default, [bitstring]},
    lower_bin_elems([Once | [{bin_elem, L, {int, L, C}, {var, L, Name}, Types} || C <- S]] ++ Rest, Env, St1);
lower_bin_elems([{bin_elem, L, Val, Size, Types} | Rest], Env0, St0) ->
    {Spec, DefSize} = normalize_bin_spec(Types, Val),
    {ValIR, Env1, St1} = lower_expr(Val, Env0, St0),
    {SizeIR, Env2, St2} = case Size of
        default -> {DefSize, Env1, St1};
        _ -> lower_expr(Size, Env1, St1)
    end,
    {Rest1, Env3, St3} = lower_bin_elems(Rest, Env2, St2),
    {[{bin_seg, L, ValIR, SizeIR, Spec} | Rest1], Env3, St3}.

-spec normalize_bin_spec(Types :: default | [atom() | {unit, pos_integer()}], expr()) -> {bin_spec(), DefaultSize :: ir()}.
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
    Type = Spec0.type,
    Unit = maps:get(unit, Spec0, default_unit(Type)),
    DefSize = default_size(Type),
    {Spec0#{unit => Unit}, DefSize}.

-spec default_unit(atom()) -> pos_integer().
default_unit(binary) -> 8;
default_unit(bitstring) -> 1;
default_unit(utf8) -> 1;
default_unit(utf16) -> 1;
default_unit(utf32) -> 1;
default_unit(_) -> 1.

-spec default_size(atom()) -> ir().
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

-spec is_native_record(record_module(), atom(), state()) -> boolean().
is_native_record({remote, _}, _, _) -> true;
is_native_record(wildcard, _, _) -> true;
is_native_record(local, Name, St) ->
    sets:is_element(Name, St.native_rec_names).

-spec native_rec_id(record_module(), atom()) -> record_id().
native_rec_id({remote, Mod}, Name) -> {remote, Mod, Name};
native_rec_id(wildcard, '_') -> wildcard;
native_rec_id(local, Name) -> {local, Name}.

-spec get_trad_record(atom(), line(), state()) -> field_defs().
get_trad_record(Name, L, St) ->
    case maps:find(Name, St.records) of
        {ok, Fs} -> Fs;
        error -> throw({compile_error, {undefined_record, L, Name}})
    end.

-spec record_field_index(Record :: atom(), Field :: atom(), line(), state()) -> pos_integer().
record_field_index(Name, Field, L, St) ->
    Fs = get_trad_record(Name, L, St),
    find_field_idx(Fs, Field, 2, L, Name).

-spec find_field_idx(field_defs(), Field :: atom(), pos_integer(), line(), Record :: atom()) -> pos_integer().
find_field_idx([], Field, _, L, Name) ->
    throw({compile_error, {unknown_record_field, L, Name, Field}});
find_field_idx([{Field, _} | _], Field, Idx, _, _) -> Idx;
find_field_idx([_ | T], Field, Idx, L, Name) -> find_field_idx(T, Field, Idx + 1, L, Name).

-spec lower_rec_fields_kv([{atom(), expr()}], env(), state()) -> {[{atom(), ir()}], env(), state()}.
lower_rec_fields_kv([], Env, St) -> {[], Env, St};
lower_rec_fields_kv([{F, V} | Rest], Env0, St0) ->
    {V1, Env1, St1} = lower_expr(V, Env0, St0),
    {Rest1, Env2, St2} = lower_rec_fields_kv(Rest, Env1, St1),
    {[{F, V1} | Rest1], Env2, St2}.

-spec lower_trad_rec_make(line(), atom(), [{atom(), expr()}], env(), state()) -> {ir(), env(), state()}.
lower_trad_rec_make(L, Name, Provided, Env0, St0) ->
    DefFields = get_trad_record(Name, L, St0),
    ProvMap = Provided.to_map(),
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
    {tuple_of([{lit, Name} | ElemsIR.reverse()]), Env1, St1}.

-spec lower_trad_rec_get(line(), expr(), Record :: atom(), Field :: atom(), env(), state()) -> {ir(), env(), state()}.
lower_trad_rec_get(L, Expr, Name, Field, Env0, St0) ->
    DefFields = get_trad_record(Name, L, St0),
    Size = length(DefFields) + 1,
    Idx = record_field_index(Name, Field, L, St0),
    {E1, Env1, St1} = lower_expr(Expr, Env0, St0),
    {RV, St2} = fresh_var(St1),
    {ValV, St3} = fresh_var(St2),
    Pats = [{p_lit, Name} | [if I === Idx -> {p_var, ValV}; true -> {p_wild} end
                             || I <- lists:seq(2, Size)]],
    Clauses = [
        {ir_clause, L, [{p_tuple, Pats}], [], {var, ValV}},
        {ir_clause, L, [{p_wild}], [],
         {call_ext, L, erlang, error, [{tuple, [{lit, badrecord}, {var, RV}]}]}}
    ],
    {{bind, RV, E1, {case_e, L, [{var, RV}], Clauses, case_clause}}, Env1, St3}.

-spec lower_trad_rec_upd(line(), expr(), atom(), [{atom(), expr()}], env(), state()) -> {ir(), env(), state()}.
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
    {{bind, RV, E1, {trad_rec_upd, L, Name, Size, {var, RV}, UpdPairs.reverse()}}, Env2, St3}.

%% ===================================================================
%% Maybe ... Else ... End
%% ===================================================================

-spec lower_maybe(line(), [expr()], Else :: [clause()], env(), state()) -> {ir(), env(), state()}.
lower_maybe(L, Exprs, ElseClauses, Env0, St0) ->
    {ElseIR, St1} = case ElseClauses of
        [] -> {none, St0};
        _ -> lower_clauses(ElseClauses, Env0, St0)
    end,
    {BodyIR, St2} = lower_maybe_seq(L, Exprs, ElseIR, Env0, St1),
    {BodyIR, Env0, St2}.

-spec lower_maybe_seq(line(), [expr(), ...], Else :: none | [ir_clause()], env(), state()) -> {ir(), state()}.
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

-spec make_maybe_fail(line(), var_id(), Else :: none | [ir_clause()]) -> ir().
make_maybe_fail(_L, FailV, none) ->
    {var, FailV};
make_maybe_fail(L, FailV, ElseClauses) ->
    {case_e, L, [{var, FailV}], ElseClauses, else_clause}.

%% ===================================================================
%% Catch Clauses for try ... catch
%% ===================================================================

-spec lower_catch_clauses([clause()], env(), state()) -> {[ir_clause()], state()}.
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

-spec lower_lambda(line(), Name :: none | atom(), [clause(), ...], env(), state()) -> {ir(), env(), state()}.
lower_lambda(L, SelfName, Clauses, Env0, St0) ->
    {clause, _, FirstPats, _, _} = hd(Clauses),
    Arity = length(FirstPats),
    %% Find outer variables actually referenced inside Clauses
    UsedNames = collect_used_vars_clauses(Clauses),
    OuterFreeNames = lists:sort([Name || Name <- Env0.keys(),
                                         Name !== SelfName,
                                         sets:is_element(Name, UsedNames)]),
    FreeVarIds = [maps:get(Name, Env0) || Name <- OuterFreeNames],
    %% Build lifted function in fresh variable namespace
    SavedNextVar = St0.next_var,
    {PreName, St1} = case SelfName of
        none -> {none, St0};
        _ -> {lift_name(unicode:characters_to_list([atom_to_list(SelfName), "/", integer_to_list(Arity)]), St0.next_named, St0), St0#{next_named => St0.next_named + 1}}
    end,
    St2 = St1#{next_var => 1},
    {ArgParams, St3} = fresh_vars(Arity, St2),
    {FreeParams, St4} = fresh_vars(length(OuterFreeNames), St3),
    LiftEnv0 = OuterFreeNames.zip(FreeParams).to_map(),
    {LiftEnv1, SelfBind, St5} = case SelfName of
        none -> {LiftEnv0, none, St4};
        _ ->
            {SelfId, Sa} = fresh_var(St4),
            {LiftEnv0#{SelfName => SelfId, {self, SelfName} => {SelfId, PreName, Arity, FreeParams}},
             {SelfId, {make_fun, L, PreName, Arity, FreeParams}}, Sa}
    end,
    {IRClauses, St6} = lists:mapfoldl(fun({clause, _, Pats, _, _} = C, S) ->
        lower_clause(C, shadow(Pats, LiftEnv1), S)
    end, St5, Clauses),
    {LiftName, St6b} = case PreName of
        none -> fresh_lift_name("fun", St6);
        _ -> {PreName, St6}
    end,
    CaseBody = {case_e, L, [{var, P} || P <- ArgParams], IRClauses, function_clause},
    FullBody = case SelfBind of
        {SId, SExpr} -> uses(SId, IRClauses) ? {bind, SId, SExpr, CaseBody} : CaseBody;
        none -> CaseBody
    end,
    LiftFn = #{
        name => LiftName,
        arity => Arity + length(FreeParams),
        line => L,
        params => ArgParams ++ FreeParams,
        body => FullBody
    },
    St7 = add_lifted(LiftFn, St6b#{next_var => SavedNextVar}),
    {{make_fun, L, LiftName, Arity, FreeVarIds}, Env0, St7}.

%% Whether a variable may be used in some code.
-spec uses(var_id(), ir() | [ir()] | [ir_clause()] | tuple()) -> boolean().
uses(Id, {make_fun, _, _, _, Ids}) -> Id in Ids;
uses(Id, {_, Id}) -> true;
uses(Id, [H | T]) -> uses(Id, H) orelse uses(Id, T);
uses(Id, T) when is_tuple(T) -> uses(Id, tuple_to_list(T));
uses(_, _) -> false.

%% The variables in the head of a fun or in the pattern of a generator are new ones, even if
%% there are others with the same names around. Those remain as {outer, Name}, as the sizes of
%% binaries and the keys of maps in the patterns are from outside.
-spec shadow([expr()], env()) -> env().
shadow(Pats, Env) ->
    lists:foldl(fun(Name, E) ->
        case maps:take(Name, E) of
            {Id, E1} -> E1#{{outer, Name} => Id};
            error -> E
        end
    end, Env, Pats.fold([], fun pattern_names/2)).

%% What the expressions in a pattern see.
-spec outside(env()) -> env().
outside(Env) -> Env.fold(Env, fun({outer, Name}, Id, E) -> E#{Name => Id}; (_, _, E) -> E end).

%% What the guards and the body see.
-spec visible(env()) -> env().
visible(Env) -> Env.filter(fun({outer, _}, _) -> false; (_, _) -> true end).

-spec pattern_names(expr() | {map_kv, expr(), expr()}, [atom()]) -> [atom()].
pattern_names({var, _, Name}, Acc) -> [Name | Acc];
pattern_names({tuple, _, Ps}, Acc) -> Ps.fold(Acc, fun pattern_names/2);
pattern_names({cons, _, H, T}, Acc) -> pattern_names(T, pattern_names(H, Acc));
pattern_names({match, _, A, B}, Acc) -> pattern_names(B, pattern_names(A, Acc));
pattern_names({binop, _, '++', _, T}, Acc) -> pattern_names(T, Acc);
pattern_names({map, _, none, Fields}, Acc) -> Fields.fold(Acc, ({_, _, V}, A) -> pattern_names(V, A));
pattern_names({map_kv, K, V}, Acc) -> pattern_names(V, pattern_names(K, Acc));
pattern_names({bin, _, Elems}, Acc) -> Elems.fold(Acc, ({bin_elem, _, V, _, _}, A) -> pattern_names(V, A));
pattern_names({rec_make, _, _, _, Fields}, Acc) -> Fields.fold(Acc, ({_, V}, A) -> pattern_names(V, A));
pattern_names(_, Acc) -> Acc.

%% Conservative free-variable collector on AST
-spec collect_used_vars_clauses([clause()]) -> sets:set(atom()).
collect_used_vars_clauses(Clauses) ->
    lists:foldl(fun({clause, _, Pats, Guards, Body}, Acc) ->
        S1 = collect_vars_list(Pats, Acc),
        S2 = Guards.fold(S1, (Conj, A) -> collect_vars_list(Conj, A)),
        collect_vars_list(Body, S2)
    end, sets:new(), Clauses).

-spec collect_vars_list([expr()], sets:set(atom())) -> sets:set(atom()).
collect_vars_list(Es, Acc) ->
    Es.fold(Acc, fun collect_vars/2).

-spec collect_vars(expr(), sets:set(atom())) -> sets:set(atom()).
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
    Fs.fold(A1, ({_, K, V}, A) -> collect_vars(V, collect_vars(K, A)));
collect_vars({bin, _, Elems}, Acc) ->
    lists:foldl(fun({bin_elem, _, V, Sz, _}, A) ->
        A1 = collect_vars(V, A),
        case Sz of default -> A1; _ -> collect_vars(Sz, A1) end
    end, Acc, Elems);
collect_vars({rec_make, _, _, _, Fs}, Acc) ->
    Fs.fold(Acc, ({_, V}, A) -> collect_vars(V, A));
collect_vars({rec_upd, _, E, _, _, Fs}, Acc) ->
    lists:foldl(({_, V}, A) -> collect_vars(V, A), collect_vars(E, Acc), Fs);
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
        map -> BodyEs.fold(Acc, ({_, K, V}, A) -> collect_vars(V, collect_vars(K, A)));
        _ -> collect_vars_list(BodyEs, Acc)
    end,
    collect_vars_quals(Quals, A1);
collect_vars(_, Acc) -> Acc.

-spec collect_vars_quals([kylix_front:qualifier()], sets:set(atom())) -> sets:set(atom()).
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

-spec lower_comp(line(), comp_kind(), [expr() | kylix_front:map_field()], [kylix_front:qualifier()], env(), state()) -> {ir(), env(), state()}.
lower_comp(L, list, BodyEs, Quals, Env0, St0) ->
    {ResIR, St1} = lower_comp_loop(L, list, BodyEs, Quals, Env0, {lit, []}, St0),
    {{call_ext, L, lists, reverse, [ResIR, {lit, []}]}, Env0, St1};
lower_comp(L, bin, BodyEs, Quals, Env0, St0) ->
    {ResIR, St1} = lower_comp_loop(L, bin, BodyEs, Quals, Env0, {lit, <<>>}, St0),
    {ResIR, Env0, St1};
lower_comp(L, map, BodyEs, Quals, Env0, St0) ->
    {ResIR, St1} = lower_comp_loop(L, map, BodyEs, Quals, Env0, {map_new, L, []}, St0),
    {ResIR, Env0, St1}.

%% How many elements a list would have, or their sum.
-spec lower_total(line(), count | sum, expr(), env(), state()) -> {ir(), env(), state()}.
lower_total(L, Kind, {comp, _, list, BodyEs, Quals}, Env, St) ->
    {ResIR, St1} = lower_comp_loop(L, Kind, BodyEs, Quals, Env, {lit, 0}, St),
    {ResIR, Env, St1}.

%% The variables from outside that a generator needs in its function. Another one there would only cost
%% a move, and keep a term that the program no longer has.
-spec comp_free(comp_kind(), [expr() | kylix_front:map_field()], [kylix_front:qualifier()], env()) -> [atom()].
comp_free(Kind, BodyEs, Quals, Env) ->
    Used = collect_vars({comp, 0, Kind, BodyEs, Quals}, sets:new()),
    lists:sort([Name || Name <- Env.keys(), sets:is_element(Name, Used)]).

%% Push the elements onto the reversed accumulator, evaluating them left to right
-spec lower_comp_elems([expr(), ...], env(), Acc :: ir(), state()) -> {ir(), state()}.
lower_comp_elems([E], Env, AccIR, St0) ->
    {EIR, _, St1} = lower_expr(E, Env, St0),
    {{cons, EIR, AccIR}, St1};
lower_comp_elems([E | Es], Env, AccIR, St0) ->
    {EIR, _, St1} = lower_expr(E, Env, St0),
    {V, St2} = fresh_var(St1),
    {Rest, St3} = lower_comp_elems(Es, Env, {cons, {var, V}, AccIR}, St2),
    {{bind, V, EIR, Rest}, St3}.

%% Base case: no more qualifiers -> add BodyEs into AccIR
-spec lower_comp_loop(line(), comp_kind(), [expr() | kylix_front:map_field()], [kylix_front:qualifier()], env(), Acc :: ir(), state()) -> {ir(), state()}.
lower_comp_loop(L, map, BodyEs, [], Env, AccIR, St0) ->
    {Pairs, _, St1} = lower_map_fields(BodyEs, Env, St0),
    {{map_put, L, AccIR, Pairs}, St1};
lower_comp_loop(L, count, BodyEs, [], Env, AccIR, St0) ->
    lists:foldr(fun(E, {IR, S}) ->
        {EIR, _, S1} = lower_expr(E, Env, S),
        {case EIR of {Op, _} when Op === lit; Op === var -> IR; _ -> {seq, EIR, IR} end, S1}
    end, {{call_ext, L, erlang, '+', [AccIR, {lit, length(BodyEs)}]}, St0}, BodyEs);
lower_comp_loop(L, sum, [E], [], Env, AccIR, St0) ->
    {EIR, _, St1} = lower_expr(E, Env, St0),
    {{call_ext, L, erlang, '+', [AccIR, EIR]}, St1};
%% The parts go straight to the end of the binary, that grows in its place.
lower_comp_loop(L, bin, [E], [], Env0, AccIR, St0) ->
    Elems = case E of {bin, _, Es} -> Es; _ -> [{bin_elem, L, E, default, [bitstring]}] end,
    {All, Env} = case AccIR of
        {var, Id} -> {[{bin_elem, L, {var, L, '__kylix_bacc'}, default, [bitstring]} | Elems], Env0#{'__kylix_bacc' => Id}};
        {lit, <<>>} -> {Elems, Env0}
    end,
    {IR, _, St1} = lower_expr({bin, L, All}, Env, St0),
    {IR, St1};
lower_comp_loop(_L, list, BodyEs, [], Env, AccIR, St0) ->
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

%% P <- [E] gives a name to a value: it needs no list and no loop. The number of the loop is still used,
%% so the funs inside have the names of the official compiler.
lower_comp_loop(L, Kind, BodyEs, [{gen, list, Strict, Pat, {cons, _, E, {nil, _}}} | RestQ], Env0, AccIR, St0) ->
    {EIR, _, St1} = lower_expr(E, Env0, St0),
    {PatIR, Env1, St2} = lower_pat(Pat, shadow([Pat], Env0), St1),
    {_, Sa} = fresh_lift_name("lc", St2),
    {InnerIR, St3} = lower_comp_loop(L, Kind, BodyEs, RestQ, visible(Env1), AccIR, Sa),
    case PatIR of
        {p_var, V} -> {{bind, V, EIR, InnerIR}, St3};
        _ ->
            {Other, St4} = fresh_var(St3),
            Skip = case Strict of
                relaxed -> AccIR;
                strict -> {call_ext, L, erlang, error, [{tuple, [{lit, badmatch}, {var, Other}]}]}
            end,
            {{case_e, L, [EIR], [{ir_clause, L, [PatIR], [], InnerIR}, {ir_clause, L, [{p_var, Other}], [], Skip}], case_clause}, St4}
    end;

%% P <- lists:seq(A, B) counts, with no list. '~range' is the A..B of a .ks.
lower_comp_loop(L, Kind, BodyEs, [{gen, list, Strict, Pat, {call, _, F, [A, B]}} | RestQ], Env0, AccIR, St0)
  when F === {local, '~range'}; element(1, F) === remote, element(3, element(2, F)) === lists, element(3, element(3, F)) === seq ->
    {[AIR, BIR], _, St1} = lower_expr_list([A, B], Env0, St0),
    {First, Sa} = fresh_var(St1),
    {Last, Sb} = fresh_var(Sa),
    FreeNames = comp_free(Kind, BodyEs, [{gen, list, Strict, Pat, {nil, L}} | RestQ], Env0),
    {LiftName, St2} = fresh_lift_name("lc", Sb),
    {[I, LastP, AccP | FreePs], St3} = fresh_vars(3 + length(FreeNames), St2#{next_var => 1}),
    {PatIR, PatEnv, St4} = lower_pat(Pat, shadow([Pat], FreeNames.zip(FreePs).to_map()), St3),
    {NextAccIR, St5} = lower_comp_loop(L, Kind, BodyEs, RestQ, visible(PatEnv), {var, AccP}, St4),
    Arity = 3 + length(FreePs),
    Next = fun(Acc) -> {call_local, L, LiftName, Arity, [{call_ext, L, erlang, '+', [{var, I}, {lit, 1}]}, {var, LastP}, Acc | [{var, V} || V <- FreePs]]} end,
    More = [[{g_bif, '=<', [{g_var, I}, {g_var, LastP}]}]],
    Skip = case Strict of
        relaxed -> Next({var, AccP});
        strict -> {call_ext, L, erlang, error, [{tuple, [{lit, badmatch}, {var, I}]}]}
    end,
    Clauses = [{ir_clause, L, [PatIR], More, Next(NextAccIR)}] ++ [{ir_clause, L, [{p_wild}], More, Skip} || element(1, PatIR) !== p_var] ++ [{ir_clause, L, [{p_wild}], [], {var, AccP}}],
    LiftFn = #{name => LiftName, arity => Arity, line => L, params => [I, LastP, AccP | FreePs], body => {case_e, L, [{var, I}], Clauses, case_clause}},
    St6 = add_lifted(LiftFn, St5#{next_var => Sb.next_var}),
    %% What makes no list there is an error here too.
    {IsShort, Other} = case F of
        {local, _} -> {{g_lit, true}, {call_local, L, '~range', 2, [{var, First}, {var, Last}]}};
        _ -> {{g_bif, '>=', [{g_bif, '+', [{g_var, Last}, {g_lit, 1}]}, {g_var, First}]}, {call_ext, L, lists, seq, [{var, First}, {var, Last}]}}
    end,
    AreIntegers = {g_andalso, {g_bif, is_integer, [{g_var, First}]}, {g_bif, is_integer, [{g_var, Last}]}},
    {{bind, First, AIR, {bind, Last, BIR, {case_e, L, [], [
        {ir_clause, L, [], [[{g_andalso, AreIntegers, IsShort}]], {call_local, L, LiftName, Arity, [{var, First}, {var, Last}, AccIR | [{var, map_get(N, Env0)} || N <- FreeNames]]}},
        {ir_clause, L, [], [], {seq, Other, AccIR}}
    ], if_clause}}}, St6};

%% List generator: P <- Src / P <:- Src
lower_comp_loop(L, Kind, BodyEs, [{gen, list, Strict, Pat, SrcE} | RestQ], Env0, AccIR, St0) ->
    {SrcIR, _, St1} = lower_expr(SrcE, Env0, St0),
    FreeNames = comp_free(Kind, BodyEs, [{gen, list, Strict, Pat, {nil, L}} | RestQ], Env0),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("lc", St1),
    SavedNV = St2.next_var,
    St3 = St2#{next_var => 1},
    {ListP, St4} = fresh_var(St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = FreeNames.zip(FreePs).to_map(),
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
    FreeNames = comp_free(Kind, BodyEs, [{gen, map, Strict, {map_kv, KPat, VPat}, {nil, L}} | RestQ], Env0),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("mc", St1),
    SavedNV = St2.next_var,
    St3 = St2#{next_var => 1},
    {IterP, St4} = fresh_var(St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = FreeNames.zip(FreePs).to_map(),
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
    {InitIter, St14} = map_iterator(L, SrcIR, St13),
    {{call_local, L, LiftName, 2 + length(FreeVals), [InitIter, AccIR | FreeVals]}, St14};

%% Binary generator: <<Segs>> <= Bin / <<Segs>> <=:- Bin
lower_comp_loop(L, Kind, BodyEs, [{gen, bin, Strict, {bin, BL, Segs}, SrcE} | RestQ], Env0, AccIR, St0) ->
    {SrcIR, _, St1} = lower_expr(SrcE, Env0, St0),
    FreeNames = comp_free(Kind, BodyEs, [{gen, bin, Strict, {bin, BL, Segs}, {nil, L}} | RestQ], Env0),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("bc", St1),
    SavedNV = St2.next_var,
    St3 = St2#{next_var => 1},
    {BinP, St4} = fresh_var(St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = FreeNames.zip(FreePs).to_map(),
        RestSeg = {bin_elem, BL, {var, BL, '__kylix_brest'}, default, [bitstring]},
    FullPatAST = {bin, BL, Segs ++ [RestSeg]},
    {PatIR, PatEnv, St8} = lower_pat(FullPatAST, shadow([FullPatAST], LiftEnv0), St6),
    LiftEnv1 = visible(PatEnv),
    RestId = maps:get('__kylix_brest', LiftEnv1),
    {NextAccIR, St9} = lower_comp_loop(L, Kind, BodyEs, RestQ, LiftEnv1.remove('__kylix_brest'), {var, AccP}, St8),
    RecCall = {call_local, L, LiftName, 2 + length(FreePs), [{var, RestId}, NextAccIR | [{var, FP} || FP <- FreePs]]},
    {SkipClauses, St10} = case Strict === relaxed ? skipped(Segs) : none of
        none -> {[], St9};
        Skipped ->
            SkipAST = {bin, BL, Skipped ++ [RestSeg]},
            {SkipIR, SkipEnv, St9a} = lower_pat(SkipAST, shadow([SkipAST], LiftEnv0), St9),
            {[{ir_clause, L, [SkipIR], [], {call_local, L, LiftName, 2 + length(FreePs), [{var, maps:get('__kylix_brest', SkipEnv)}, {var, AccP} | [{var, FP} || FP <- FreePs]]}}], St9a}
    end,
    EndClauses = Strict === relaxed
        ? [{ir_clause, L, [{p_wild}], [], {var, AccP}}]
        : [{ir_clause, L, [{p_lit, <<>>}], [], {var, AccP}}, {ir_clause, L, [{p_wild}], [], {call_ext, L, erlang, error, [{tuple, [{lit, badmatch}, {var, BinP}]}]}}],
    Clauses = [{ir_clause, L, [PatIR], [], RecCall}] ++ SkipClauses ++ EndClauses,
    LiftFn = #{
        name => LiftName,
        arity => 2 + length(FreePs),
        line => L,
        params => [BinP, AccP | FreePs],
        body => {case_e, L, [{var, BinP}], Clauses, case_clause}
    },
    %% Asked only once: in the loop, it would need the binary and not only the place in it.
    {SrcV, St11} = fresh_var(add_lifted(LiftFn, St10#{next_var => SavedNV})),
    Source = {bind, SrcV, SrcIR, {case_e, L, [{call_ext, L, erlang, is_bitstring, [{var, SrcV}]}], [
        {ir_clause, L, [{p_lit, true}], [], {var, SrcV}},
        {ir_clause, L, [{p_lit, false}], [], {call_ext, L, erlang, error, [{tuple, [{lit, bad_generator}, {var, SrcV}]}]}}], case_clause}},
    {{call_local, L, LiftName, 2 + length(FreeVals), [Source, AccIR | FreeVals]}, St11};

%% Zip generator (OTP 28/29): Q1 && Q2 && ...
lower_comp_loop(L, Kind, BodyEs, [{zip, ZipQs} | RestQ], Env0, AccIR, St0) ->
    %% One step of all of them each time. What a map gives is {Key, Value, Iterator}, or none.
    Next = fun(IR) -> {call_ext, L, maps, next, [IR]} end,
    {SrcIRs, St1} = lists:mapfoldl(fun({gen, GKind, _, _, SrcE}, S0) ->
        {SIR, _, S1} = lower_expr(SrcE, Env0, S0),
        case GKind of
            map -> {Iter, S2} = map_iterator(L, SIR, S1), {Next(Iter), S2};
            _ -> {SIR, S1}
        end
    end, St0, ZipQs),
    FreeNames = comp_free(Kind, BodyEs, [{zip, [setelement(5, Q, {nil, L}) || Q <- ZipQs]} | RestQ], Env0),
    FreeVals = [{var, maps:get(N, Env0)} || N <- FreeNames],
    {LiftName, St2} = fresh_lift_name("zc", St1),
    SavedNV = St2.next_var,
    St3 = St2#{next_var => 1},
    NumZ = length(ZipQs),
    {SrcPs, St4} = fresh_vars(NumZ, St3),
    {AccP, St5} = fresh_var(St4),
    {FreePs, St6} = fresh_vars(length(FreeNames), St5),
    LiftEnv0 = shadow([P || {gen, _, _, P, _} <- ZipQs], FreeNames.zip(FreePs).to_map()),
    {Matches, Nexts, LiftEnv1, St7} = zip_patterns(L, ZipQs, LiftEnv0, St6),
    {NextAccIR, St8} = lower_comp_loop(L, Kind, BodyEs, RestQ, visible(LiftEnv1), {var, AccP}, St7),
    Call = fun(Rest, Acc) ->
        Sources = [GKind === map ? Next({var, V}) : {var, V} || {gen, GKind, _, _, _} <- ZipQs && V <- Rest],
        {call_local, L, LiftName, NumZ + 1 + length(FreePs), Sources ++ [Acc | [{var, FP} || FP <- FreePs]]}
    end,
    %% With a strict one, its pattern has to match also in what is ignored for the others.
    {SkipClauses, St8b} = case ZipQs.all(({gen, _, Strict, _, _}) -> Strict === strict) of
        true -> {[], St8};
        false ->
            Skipped = [Strict === strict ? Q : setelement(4, Q, case {GKind, Pat} of
                {bin, {bin, BL, Segs}} -> case skipped(Segs) of none -> Pat; Segs1 -> {bin, BL, Segs1} end;
                {map, _} -> {map_kv, {var, L, '_'}, {var, L, '_'}};
                _ -> {var, L, '_'}
            end) || {gen, GKind, Strict, Pat, _} = Q <- ZipQs],
            {Skips, SkipNexts, _, St8a} = zip_patterns(L, Skipped, LiftEnv0, St8),
            {[{ir_clause, L, Skips, [], Call(SkipNexts, {var, AccP})}], St8a}
    end,
    {Empty, AreBits} = lists:unzip([case {GKind, Strict} of
        {bin, relaxed} -> {{p_wild}, [{g_bif, is_bitstring, [{g_var, V}]}]};
        {bin, strict} -> {{p_lit, <<>>}, []};
        {map, _} -> {{p_lit, none}, []};
        _ -> {{p_lit, []}, []}
    end || {gen, GKind, Strict, _, _} <- ZipQs && V <- SrcPs]),
    BadGens = {call_ext, L, erlang, error,
               [{tuple, [{lit, bad_generators}, {tuple, [{var, P} || P <- SrcPs]}]}]},
    Guard = case lists:append(AreBits) of [] -> []; Tests -> [Tests] end,
    Clauses = [{ir_clause, L, Matches, [], Call(Nexts, NextAccIR)}] ++ SkipClauses
        ++ [{ir_clause, L, Empty, Guard, {var, AccP}}, {ir_clause, L, [{p_wild} || _ <- SrcPs], [], BadGens}],
    LiftFn = #{
        name => LiftName,
        arity => NumZ + 1 + length(FreePs),
        line => L,
        params => SrcPs ++ [AccP | FreePs],
        body => {case_e, L, [{var, P} || P <- SrcPs], Clauses, case_clause}
    },
    St9 = add_lifted(LiftFn, St8b#{next_var => SavedNV}),
    {{call_local, L, LiftName, NumZ + 1 + length(FreeVals), SrcIRs ++ [AccIR | FreeVals]}, St9}.

%% The patterns of a step, and the variables with what is left of each source.
-spec zip_patterns(line(), [kylix_front:qualifier()], env(), state()) -> {[ir_pattern()], [var_id()], env(), state()}.
zip_patterns(_, [], Env, St) -> {[], [], Env, St};
zip_patterns(L, [{gen, GKind, _, Pat, _} | T], Env0, St0) ->
    {IR, Rest, Env2, St3} = case {GKind, Pat} of
        {bin, {bin, BL, Segs}} ->
            {P, #{'__kylix_brest' := V} = Env1, St1} = lower_pat({bin, BL, Segs ++ [{bin_elem, BL, {var, BL, '__kylix_brest'}, default, [bitstring]}]}, Env0, St0),
            {P, V, Env1.remove('__kylix_brest'), St1};
        {map, {map_kv, K, V}} ->
            {Tail, St1} = fresh_var(St0),
            {Ps, Env1, St2} = lower_pats([K, V], Env0, St1),
            {{p_tuple, Ps ++ [{p_var, Tail}]}, Tail, Env1, St2};
        _ ->
            {Tail, St1} = fresh_var(St0),
            {P, Env1, St2} = lower_pat(Pat, Env0, St1),
            {{p_cons, P, {p_var, Tail}}, Tail, Env1, St2}
    end,
    {IRs, Rests, Env3, St4} = zip_patterns(L, T, Env2, St3),
    {[IR | IRs], [Rest | Rests], Env3, St4}.

%% The iterator of a map, or the value itself when it is one.
-spec map_iterator(line(), ir(), state()) -> {ir(), state()}.
map_iterator(L, SrcIR, St0) ->
    {SrcV, St1} = fresh_var(St0),
    Test = fun(M, F, Yes, No) -> {case_e, L, [{call_ext, L, M, F, [{var, SrcV}]}], [{ir_clause, L, [{p_lit, true}], [], Yes}, {ir_clause, L, [{p_lit, false}], [], No}], case_clause} end,
    {{bind, SrcV, SrcIR, Test(erlang, is_map, {call_ext, L, maps, iterator, [{var, SrcV}]},
        Test(maps, is_iterator_valid, {var, SrcV}, {call_ext, L, erlang, error, [{tuple, [{lit, bad_generator}, {var, SrcV}]}]}))}, St1}.

%% What a generator of a binary ignores when its pattern does not match: as many bits, with any value in them. Or none, if
%% the pattern only fails where there are not enough bits.
-spec skipped([kylix_front:bin_elem()]) -> none | [kylix_front:bin_elem()].
skipped(Segs) ->
    Elems = by_characters(Segs, false),
    {Skipped, _} = lists:mapfoldl(({bin_elem, L, Value, Size, Types}, Seen) ->
        begin
            {Value1, Seen1} = case Value of
                {var, _, '_'} -> {Value, Seen};
                %% It may be the size of another one
                {var, _, V} when not is_map_key(V, Seen) -> {Value, Seen#{V => []}};
                _ -> {{var, L, '_'}, Seen}
            end,
            IsFloat = is_list(Types) andalso lists:member(float, Types),
            {Size1, Types1} = case Value of
                {str, _, S} when Size === default, Types === default -> {{int, L, 8 * length(S)}, default};
                _ when IsFloat -> {Size === default ? {int, L, 64} : Size, Types -- [float]};
                _ -> {Size, Types}
            end,
            {{bin_elem, L, Value1, Size1, Types1}, Seen1}
        end, #{}, Elems),
    Skipped === Segs ? none : Skipped.

%% ===================================================================
%% Guard Filter Detection (Erlang treats guard-legal filters as guards)
%% ===================================================================

-spec is_guard_filter(expr(), state()) -> boolean().
is_guard_filter({atom, _, _}, _) -> true;
is_guard_filter({int, _, _}, _) -> true;
is_guard_filter({float, _, _}, _) -> true;
is_guard_filter({str, _, _}, _) -> true;
is_guard_filter({bin_lit, _, _}, _) -> true;
is_guard_filter({bin, _, Elems}, _) -> const_bin(Elems) !== none;
is_guard_filter({nil, _}, _) -> true;
is_guard_filter({var, _, _}, _) -> true;
is_guard_filter({tuple, _, Es}, St) -> Es.all(E -> is_guard_filter(E, St));
is_guard_filter({cons, _, H, T}, St) -> is_guard_filter(H, St) andalso is_guard_filter(T, St);
is_guard_filter({unop, _, _, E}, St) -> is_guard_filter(E, St);
is_guard_filter({binop, _, Op, A, B}, St) when Op !== '++', Op !== '--', Op !== '!' ->
    is_guard_filter(A, St) andalso is_guard_filter(B, St);
is_guard_filter({rec_idx, _, _, _}, _) -> true;
is_guard_filter({rec_get, _, E, _, _, _}, St) -> is_guard_filter(E, St);
is_guard_filter({call, _, {local, F}, Args}, St) ->
    A = length(Args),
    (not sets:is_element({F, A}, St.locals))
        andalso is_guard_bif(F, A)
        andalso Args.all(E -> is_guard_filter(E, St));
is_guard_filter({call, _, {remote, {atom, _, erlang}, {atom, _, F}}, Args}, St) ->
    is_guard_bif(F, length(Args)) andalso Args.all(E -> is_guard_filter(E, St));
is_guard_filter(_, _) -> false.

-spec is_guard_bif(atom(), arity()) -> boolean().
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

-spec lower_pats([expr()], env(), state()) -> {[ir_pattern()], env(), state()}.
lower_pats([], Env, St) -> {[], Env, St};
lower_pats([P | Rest], Env0, St0) ->
    {P1, Env1, St1} = lower_pat(P, Env0, St0),
    {Rest1, Env2, St2} = lower_pats(Rest, Env1, St1),
    {[P1 | Rest1], Env2, St2}.

-spec lower_pat(expr(), env(), state()) -> {ir_pattern(), env(), state()}.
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
    Pat = lists:foldr((C, Acc) -> {p_cons, {p_lit, C}, Acc}, T1, S),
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
    {{p_map, FsIR.reverse()}, Env1, St1};
lower_pat({bin, _, Elems}, Env0, St0) ->
    case const_bin(Elems) of
        none ->
            {SegsIR, Env1, St1} = lower_bin_pat_elems(by_characters(Elems, false), outside(Env0), Env0, St0),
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
            {{p_nrec, native_rec_id(ModOrLoc, Name), FsIR.reverse()}, Env1, St1};
        false ->
            DefFields = get_trad_record(Name, L, St0),
            ProvMap = Fields.to_map(),
            WildPat = maps:get('_', ProvMap, {var, L, '_'}),
            {PsIR, Env1, St1} = lists:foldl(fun({F, _}, {Acc, E0, S0}) ->
                PAST = maps:get(F, ProvMap, WildPat),
                {PIR, E1, S1} = lower_pat(PAST, E0, S0),
                {[PIR | Acc], E1, S1}
            end, {[], Env0, St0}, DefFields),
            {{p_tuple, [{p_lit, Name} | PsIR.reverse()]}, Env1, St1}
    end;
lower_pat(Other, _Env, _St) ->
    throw({compile_error, {unsupported_pattern, Other}}).

%% The size of a segment sees the segments before it, and then what is outside the pattern.
-spec lower_bin_pat_elems([kylix_front:bin_elem()], SizeEnv :: env(), env(), state()) -> {[{p_bin_seg, line(), ir_pattern(), ir(), bin_spec()}], env(), state()}.
lower_bin_pat_elems([], _, Env, St) -> {[], Env, St};
lower_bin_pat_elems([{bin_elem, L, Val, Size, Types} | Rest], SizeEnv, Env0, St0) ->
    {Spec, DefSize} = normalize_bin_spec(Types, Val),
    {SizeIR, St1} = case Size of
        default -> {DefSize, St0};
        _ -> {IR, _, Sa} = lower_expr(Size, SizeEnv, St0), {IR, Sa}
    end,
    {ValPat, Env1, St2} = lower_pat(Val, Env0, St1),
    SizeEnv1 = SizeEnv.merge(maps:with(pattern_names(Val, []), Env1)),
    {Rest1, Env2, St3} = lower_bin_pat_elems(Rest, SizeEnv1, Env1, St2),
    {[{p_bin_seg, L, ValPat, SizeIR, Spec} | Rest1], Env2, St3}.

%% ===================================================================
%% Guard Lowering
%% ===================================================================

-spec lower_guard_seq([[expr()]], env(), state()) -> {[[ir_guard()]], state()}.
lower_guard_seq([], _Env, St) -> {[], St};
lower_guard_seq(GuardSeq, Env, St) ->
    lists:mapfoldl(fun(Conj, S0) ->
        lists:mapfoldl((G, S1) -> lower_guard_expr(G, Env, S1), S0, Conj)
    end, St, GuardSeq).

%% As the OTP does: an integer between two known ones is three tests, that the VM has in machine code.
-spec guard_call(atom(), [ir_guard()]) -> ir_guard().
guard_call(is_integer, [{g_var, _} = V, {g_lit, Low}, {g_lit, High}]) when is_integer(Low), is_integer(High) ->
    {g_andalso, {g_bif, is_integer, [V]}, {g_andalso, {g_bif, '>=', [V, {g_lit, Low}]}, {g_bif, '=<', [V, {g_lit, High}]}}};
guard_call(F, Args) -> {g_bif, F, Args}.

-spec lower_guard_expr(expr(), env(), state()) -> {ir_guard(), state()}.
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
    {Gs, St1} = lists:mapfoldl((E, S) -> lower_guard_expr(E, Env, S), St, Es),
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
    {guard_operation(Op, [E1]), St1};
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
    {guard_operation(Op, [A1, B1]), St2};
lower_guard_expr({call, _, {local, is_record}, [E, {atom, _, Name}]}, Env, St0) ->
    {E1, St1} = lower_guard_expr(E, Env, St0),
    case maps:find(Name, St1.records) of
        {ok, DefFields} ->
            Size = length(DefFields) + 1,
            {{g_bif, is_record, [E1, {g_lit, Name}, {g_lit, Size}]}, St1};
        error ->
            Mod = St1.module,
            {{g_bif, is_record, [E1, {g_lit, Mod}, {g_lit, Name}]}, St1}
    end;
lower_guard_expr({call, _, {local, F}, Args}, Env, St0) ->
    {Gs, St1} = lists:mapfoldl((A, S) -> lower_guard_expr(A, Env, S), St0, Args),
    {guard_call(F, Gs), St1};
lower_guard_expr({call, _, {remote, {atom, _, erlang}, {atom, _, F}}, Args}, Env, St0) ->
    {Gs, St1} = lists:mapfoldl((A, S) -> lower_guard_expr(A, Env, S), St0, Args),
    {guard_call(F, Gs), St1};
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
            end, St0, by_characters(Elems, false)),
            {{g_bin, Segs}, St1};
        B -> {{g_lit, B}, St0}
    end;
lower_guard_expr({rec_make, L, local, Name, Fields}, Env, St) ->
    case maps:find(Name, St.records) of
        {ok, Defs} ->
            DefVal = case proplists:get_value('_', Fields, undefined) of
                undefined -> none;
                V -> {some, V}
            end,
            FMap = maps:from_list([{K, V} || {K, V} <- Fields, K !== '_']),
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
-spec tuple_call(line(), Module :: ir(), Function :: ir(), [ir()], state()) -> {ir(), state()}.
tuple_call(L, M, F, Args, St) ->
    {[MV, FV | AVs], St1} = fresh_vars(length(Args) + 2, St),
    Vars = [{var, V} || V <- AVs],
    Tuple = {apply_dyn, L, {call_ext, L, erlang, element, [{lit, 1}, {var, MV}]}, {var, FV}, Vars ++ [{var, MV}]},
    Case = {case_e, L, [{call_ext, L, erlang, is_tuple, [{var, MV}]}],
        [{ir_clause, L, [{p_lit, true}], [], Tuple}, {ir_clause, L, [{p_wild}], [], {apply_dyn, L, {var, MV}, {var, FV}, Vars}}], case_clause},
    {lists:foldr(({V, E}, Body) -> {bind, V, E, Body}, Case, lists:zip([MV, FV | AVs], [M, F | Args])), St1}.

-spec elements(expr()) -> {ok, [expr()]} | error.
elements({nil, _}) -> {ok, []};
elements({cons, _, H, T}) -> case elements(T) of {ok, Es} -> {ok, [H | Es]}; error -> error end;
elements(_) -> error.

-spec resolve_local_call(line(), atom(), arity(), [ir()], state()) -> ir().
resolve_local_call(L, F, A, ArgsIR, St) ->
    case sets:is_element({F, A}, St.locals) of
        true -> {call_local, L, F, A, ArgsIR};
        false ->
            case maps:find({F, A}, St.imports) of
                {ok, Mod} -> {call_ext, L, Mod, F, ArgsIR};
                error ->
                    case is_auto_imported(F, A, St.no_auto) of
                        true -> {call_ext, L, erlang, F, ArgsIR};
                        false -> {call_local, L, F, A, ArgsIR}
                    end
            end
    end.

-spec is_auto_imported(atom(), arity(), no_auto()) -> boolean().
is_auto_imported(_F, _A, all) -> false;
is_auto_imported(F, A, NoAuto) ->
    case sets:is_element({F, A}, NoAuto) of
        true -> false;
        false -> is_erlang_auto_bif(F, A)
    end.

-spec is_erlang_auto_bif(atom(), arity()) -> boolean().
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

%% ===================================================================
%% Type Checking
%%
%% Gradual: a warning needs two types without a value in common, and what is
%% not known is any(). The types of the arguments come from -spec, patterns and
%% guards; those of other modules, from their .beam. The algebra of types and
%% the types of the BIFs are the ones of Dialyzer (erl_types, erl_bif_types).
%%
%% A function is examined once: its warnings go to the process dictionary, and
%% its result serves the functions that call it. The environment is a map from
%% variables to types. An expression without a value has the type none.
%% ===================================================================

-define(ANY, erl_types:t_any()).
-define(TYPE_LIMIT, 5000).
-define(NONE, none).
-define(TESTS, #{is_atom => atom, is_binary => binary, is_bitstring => bitstring, is_boolean => boolean, is_float => float,
    is_function => function, is_integer => integer, is_list => list, is_map => map, is_number => number, is_pid => pid,
    is_port => port, is_reference => reference, is_tuple => tuple}).

%% [{File, [{Location, Module, Description}]}], as erl_lint does. Those of slow constructions are {slow, What, Where}.
-spec type_warnings([form()], Opts :: [compile_opt()]) -> [{file:filename(), [{erl_anno:location(), module(), error_reason()}]}].
type_warnings(Forms, Opts) ->
    AllOpts = Opts ++ lists:flatten([O || {attribute, _, compile, O} <- Forms]),
    Types = nowarn_types not in AllOpts andalso code:ensure_loaded(erl_types) === {module, erl_types},
    Slow = nowarn_performance not in AllOpts,
    case Types orelse Slow of
        false -> [];
        true ->
            %% In a process, so that nothing of it stays.
            {Pid, Ref} = spawn_monitor(() -> exit({types, begin put(types_known, proplists:get_value(known_modules, Opts, #{})), check_module(Forms, Types, Slow, warn_missing_clauses in AllOpts) end})),
            receive
                {'DOWN', Ref, process, Pid, {types, Ws}} -> Ws;
                %% A defect here cannot stop a program from being compiled.
                {'DOWN', Ref, process, Pid, Reason} ->
                    type_debug in AllOpts ? error({types, Reason}) : []
            end
    end.

%% What the other modules of the program may know of this one. A tool that has the sources, and no .beam, gives it in the option
%% {known_modules, #{Module => Facts}}.
-spec module_facts([form()]) -> info().
module_facts(Forms) ->
    Open = [1 || {attribute, _, compile, O} <- Forms, export_all in lists:flatten([O])] !== [],
    Exports = [{module_info, 0}, {module_info, 1} | lists:append([L || {attribute, _, export, L} <- Forms])],
    (info_of_forms(Forms))#{exports => (Open ? all : Exports)}.

-spec path_text(literal_val()) -> iodata().
path_text(an_element) -> [$", "an element", $"];
path_text(P) -> io_lib:format("~0tp", [P]).

%% What an error is, for a tool: the code of the catalog of kylix_diag, and what there is of the function and the two types.
-spec describe_error(error_reason()) -> #{code := binary(), function => mfa() | fa(), expected => charlist(), actual => charlist()}.
describe_error({argument, F, _, Expected, Got}) ->
    #{code => text_boundary(Expected, Got) ? "KYLIX-TYPE-STRING-BOUNDARY" : "KYLIX-TYPE-ARG", function => F, expected => type_text(Expected), actual => type_text(Got)};
describe_error({arguments, F, Got}) ->
    #{code => "KYLIX-TYPE-ARG", function => F, actual => unicode:characters_to_list(["(", lists:join(", ", [type_text(T) || T <- Got]), ")"])};
describe_error({return, F, Expected, Got}) -> #{code => "KYLIX-TYPE-RETURN", function => F, expected => type_text(Expected), actual => type_text(Got)};
describe_error({field, _, _, Expected, Got}) -> #{code => "KYLIX-TYPE-FIELD", expected => type_text(Expected), actual => type_text(Got)};
describe_error({operator, _, _, Expected, Got}) -> #{code => "KYLIX-TYPE-OPERATOR", expected => type_text(Expected), actual => type_text(Got)};
describe_error({expects, _, Expected, Got}) -> #{code => "KYLIX-TYPE-OPERATOR", expected => type_text(Expected), actual => type_text(Got)};
describe_error({refuted, What, {_, Type, Got}}) ->
    Of = case What of {argument, F, _} -> #{function => F}; {return, F} -> #{function => F}; _ -> #{} end,
    Of#{code => "KYLIX-TYPE-REFINED", expected => unicode:characters_to_list(Type), actual => type_text(Got)};
describe_error({pattern, Got}) -> #{code => "KYLIX-TYPE-PATTERN", actual => type_text(Got)};
describe_error({missing, T}) -> #{code => "KYLIX-TYPE-MISSING-CLAUSE", actual => type_text(T)};
describe_error({undefined, M, F, A}) -> #{code => "KYLIX-REF-UNDEFINED", function => {M, F, A}};
describe_error({removed_api, M, F, A}) -> #{code => "KYLIX-SQL-REMOVED-API", function => {M, F, A}};
describe_error({slow, _, _}) -> #{code => "KYLIX-PERF-LOOP"};
describe_error(_) -> #{code => "KYLIX-DIAG-GENERAL"}.

%% A text in UTF-8 where the OTP wants a list of characters.
-spec text_boundary(t(), t()) -> boolean().
text_boundary(Expected, Got) -> erl_types:t_is_binary(Got) andalso erl_types:t_is_list(Expected).

-spec format_error(error_reason()) -> iolist().
format_error({argument, F, N, Expected, Got}) ->
    io_lib:format("argument ~w of ~ts expects ~ts, but it is ~ts", [N, call_text(F), type_text(Expected), type_text(Got)]);
format_error({arguments, F, Got}) ->
    io_lib:format("no clause of the specification of ~ts accepts (~ts)", [call_text(F), lists:join(", ", [type_text(T) || T <- Got])]);
format_error({operator, Op, Side, Expected, Got}) ->
    io_lib:format("the operator '~s' expects ~ts~s, but it is ~ts", [Op, type_text(Expected), Side, type_text(Got)]);
format_error({return, {F, A}, Expected, Got}) ->
    io_lib:format("~tw/~w returns ~ts here, but its specification says ~ts", [F, A, type_text(Got), type_text(Expected)]);
format_error({field, Record, Field, Expected, Got}) ->
    io_lib:format("field ~tw of the record ~tw is ~ts, but here it gets ~ts", [Field, Record, type_text(Expected), type_text(Got)]);
format_error({refuted, What, {Path, Type, Got}}) ->
    Place = case What of
        {argument, F, N} -> io_lib:format("argument ~w of ~ts", [N, call_text(F)]);
        {return, {F, A}} -> io_lib:format("what ~tw/~w returns here", [F, A]);
        {field, Record, Field} -> io_lib:format("field ~tw of the record ~tw", [Field, Record])
    end,
    Prefix = [io_lib:format("~ts of ", [path_text(P)]) || P <- Path.reverse()],
    io_lib:format("~ts~ts is ~ts, and that is not ~ts", [Prefix, Place, type_text(Got), Type]);
format_error({pattern, Got}) ->
    io_lib:format("this pattern never matches: the value is ~ts", [type_text(Got)]);
format_error({missing, T}) ->
    io_lib:format("no clause for ~ts", [type_text(T)]);
format_error({expects, What, Expected, Got}) ->
    io_lib:format("~s expects ~ts, but it is ~ts", [What, type_text(Expected), type_text(Got)]);
format_error({undefined, M, F, A}) ->
    io_lib:format("function ~tw:~tw/~w does not exist", [M, F, A]);
format_error({removed_api, kylix_db, query_sql, A}) ->
    io_lib:format("kylix_db:query_sql/~w was removed; declare a native -sql query and call kylix_db:query/2,3 (or use Kylix Query, kylix_db_migration, or typed admin APIs in kylix_db)", [A]);
format_error({removed_api, kylix_db, exec_sql, A}) ->
    io_lib:format("kylix_db:exec_sql/~w was removed; declare a native -sql command and call kylix_db:exec/2,3 (or use kylix_db_migration or typed admin APIs in kylix_db)", [A]);
format_error({slow, append, V}) ->
    io_lib:format("this '++' copies all of ~ts in each turn of the loop: use [X | ~ts], and lists:reverse/1 at the end", [V, V]);
format_error({slow, prepend, V}) ->
    io_lib:format("this binary copies all of ~ts in each turn of the loop: keep the parts in a list, and call iolist_to_binary/1 at the end", [V]);
format_error({slow, result, {F, A}}) ->
    io_lib:format("this '++' copies all of the result of ~tw/~w in each turn of the loop: use an accumulator", [F, A]);
format_error({slow, length, V}) ->
    io_lib:format("length/1 goes through all of ~ts in each turn of the loop: compute it once before, keep a counter or use a pattern", [V]);
format_error({slow, last, V}) ->
    io_lib:format("lists:last/1 goes through all of ~ts in each turn of the loop: compute it once before", [V]);
format_error({slow, nth, V}) ->
    io_lib:format("lists:nth/2 goes through ~ts from the start in each turn of the loop: go through the list itself, or use a tuple or a map", [V]).

-spec call_text(mfa() | fa()) -> iolist().
call_text({erlang, F, A}) -> io_lib:format("~tw/~w", [F, A]);
call_text({M, F, A}) -> io_lib:format("~tw:~tw/~w", [M, F, A]);
call_text({F, A}) -> io_lib:format("~tw/~w", [F, A]).

-spec type_text(t()) -> charlist().
type_text(T) ->
    Text = unicode:characters_to_list(string:replace(erl_types:t_to_string(T), "\n", "", all)),
    string:length(Text) > 200 ? unicode:characters_to_list([string:slice(Text, 0, 197), "..."]) : Text.

-spec check_module([form()], Types :: boolean(), Slow :: boolean(), Missing :: boolean()) -> [{file:filename(), [{erl_anno:location(), module(), error_reason()}]}].
check_module(Forms, Types, Slow, Missing) ->
    {attribute, _, module, Mod} = lists:keyfind(module, 3, Forms),
    Functions = #{{F, A} => {L, Cs} || {function, L, F, A, Cs} <- Forms},
    put(types_module, Mod),
    put(types_functions, Functions),
    put(types_imports, #{FA => M || {attribute, _, import, {M, FAs}} <- Forms, FA <- FAs}),
    put({types_info, Mod}, info_of_forms(Forms)),
    put(types_warnings, []),
    put(types_missing, Missing),
    put(types_asked, asked(Forms, [])),
    %% The directives for Dialyzer about a function serve here too.
    Silent = lists:flatten([FAs || {attribute, _, dialyzer, Ds} <- Forms, {_, FAs} <- lists:flatten([Ds])]),
    lists:foldl(fun
        ({attribute, _, file, {File, _}}, _) -> put(types_file, File);
        ({attribute, _, record, {Name, _}}, _) -> put({types_file, {record, Name}}, get(types_file));
        ({function, _, F, A, _}, _) -> put({types_file, {F, A}}, get(types_file));
        (_, File) -> File
    end, undefined, Forms),
    [check_defaults(Name, Fields) || Types, {attribute, _, record, {Name, Fields}} <- Forms],
    [result_of(FA) || Types, {function, _, F, A, _} <- Forms, FA <- [{F, A}], FA not in Silent],
    Methods = Slow andalso Forms.any(fun({function, _, F, _, _}) -> hd(atom_to_list(F) ++ [$\s]) === $.; (_) -> false end),
    [slow_function({F, A}, Methods ? without_methods(Cs) : Cs) || Slow, {function, _, F, A, Cs} <- Forms, {F, A} not in Silent],
    Ws = lists:usort(get(types_warnings)),
    [{File, [W || {F, W} <- Ws, F === File]} || File <- lists:usort([F || {F, _} <- Ws])].

%% The functions about which the module asks function_exported/3: it knows that they may not exist.
-spec asked(form() | [form()] | tuple(), [mfa()]) -> [mfa()].
asked({call, _, {remote, _, {atom, _, erlang}, {atom, _, function_exported}}, [{atom, _, M}, {atom, _, F}, {integer, _, A}]}, Acc) ->
    [{M, F, A} | Acc];
asked([H | T], Acc) -> asked(T, asked(H, Acc));
asked(T, Acc) when is_tuple(T) -> asked(tuple_to_list(T), Acc);
asked(_, Acc) -> Acc.

-spec warn(erl_anno:anno(), error_reason()) -> t().
warn(Anno, What) -> report(Anno, What), ?ANY.

-spec report(erl_anno:anno(), error_reason()) -> ok | [tuple()].
report(Anno, What) ->
    case erl_anno:generated(Anno) orelse get(types_silent) === true of
        true -> ok;
        false -> put(types_warnings, [{get({types_file, get(types_function)}), {erl_anno:location(Anno), ?MODULE, What}} | get(types_warnings)])
    end.

%% What the function returns: what its specification says, or else what its clauses do.
-spec result_of(fa()) -> t().
result_of(FA) ->
    case get({types_result, FA}) of
        undefined ->
            put({types_result, FA}, ?ANY),
            Before = {get(types_function), get(types_silent)},
            put(types_function, FA), put(types_silent, false),
            Result = check_function(FA, (get(types_functions))[FA]),
            {Function, Silent} = Before,
            put(types_function, Function), put(types_silent, Silent),
            put({types_result, FA}, Result),
            Result;
        Result -> Result
    end.

-spec check_function(fa(), {erl_anno:anno(), [form()]}) -> t().
check_function({_, Arity} = FA, {Anno, Clauses}) ->
    {Args, Result, Expected} = case spec_of(get(types_module), FA) of
        none -> {lists:duplicate(Arity, ?ANY), none, none};
        Spec ->
            R = erl_types:t_sup([R || {_, R} <- Spec]),
            {[erl_types:t_sup(Ts) || Ts <- transpose([As || {As, _} <- Spec], Arity)], {spec, R}, {FA, R}}
    end,
    Result === none orelse missing({function, Anno, FA}, Clauses, Args, #{}),
    {T, _} = check_clauses(Clauses, Args, #{}, Expected, none),
    case Result of none -> erl_types:t_limit(T, 5); {spec, S} -> S end.

-spec transpose([[T]], Size :: non_neg_integer()) -> [[T]].
transpose(Lists, Size) -> [[L.nth(N) || L <- Lists] || N <- lists:seq(1, Size)].

%% -------------------------------------------------------------------
%% Clauses, Patterns and Guards
%% -------------------------------------------------------------------

%% The type of the result and the environment after the clauses. Tail is {FA, Type} when the value is what the function
%% returns. Source is the expression whose value the clauses match: they say something about its variables too.
-spec check_clauses([form()], [t()], types(), tail(), Source :: none | form()) -> {t(), types()}.
check_clauses(Clauses, Types, Env, Tail, Source) ->
    {Results, _} = lists:mapfoldl(fun({clause, _, Pats, Guards, Body}, Left) ->
        %% What the clauses above take does not get here. When nothing is left the clause is a precaution.
        Now = lists:member(?NONE, Left) ? Types : Left,
        Result = case bind_all(Pats, Now, assume(Source, Pats, Env)) of
            none ->
                case bind_all(Pats, Types, Env) of
                    none -> warn_pattern(Pats, Types, Env);
                    _ -> ok
                end,
                {?NONE, Env};
            {Matched, Env1} ->
                case guards(Guards, narrow(Source, Matched, Env1)) of
                    none -> {?NONE, Env};
                    Env2 -> check_body(Body, Env2, Tail)
                end
        end,
        {Result, case Guards of [] -> rest_of(Pats, Now); _ -> Now end}
    end, Types, Clauses),
    join(Results, Env).

%% With warn_missing_clauses: the forms of the value that no clause takes, when there are clauses for others. One clause
%% alone is an assertion. Not by default: in Erlang it is usual to let a case that nobody expects end the process.
-spec missing(form(), [form()], [t()], types()) -> ok | boolean() | [ok].
missing(E, [_, _ | _] = Clauses, Types, Env) ->
    Before = put(types_silent, true),
    Left = [{N, V} || get(types_missing), {N, T} <- lists:enumerate(Types), V <- variants(T),
        lists:all(fun({clause, _, Pats, Guards, _}) ->
            case bind_all(Pats, lists:sublist(Types, N - 1) ++ [V | lists:nthtail(N, Types)], Env) of
                none -> true;
                {_, Env1} -> guards(Guards, Env1) === none
            end
        end, Clauses)],
    put(types_silent, Before),
    Left === [] orelse warn(element(2, E), {missing, erl_types:t_sup([V || {_, V} <- Left])});
missing(_, _, _, _) -> ok.

%% The forms of a type that a pattern can tell apart, when all of them are known.
-spec variants(t()) -> [t()].
variants(T) ->
    Each = fun(Kind, Split) ->
        case erl_types:t_inf(Kind, T) of
            ?NONE -> [];
            Inside -> case Split(Inside) of unknown -> []; Vs -> Vs end
        end
    end,
    Atoms = [erl_types:t_atom(A) || A <- Each(erl_types:t_atom(), fun erl_types:t_atom_vals/1)],
    Tuples = Each(erl_types:t_tuple(), fun erl_types:t_tuple_subtypes/1),
    Others = [V || K <- [erl_types:t_nil(), erl_types:t_cons(), erl_types:t_bitstr(), erl_types:t_integer(), erl_types:t_float(), erl_types:t_map()],
        V <- [erl_types:t_inf(K, T)], V !== ?NONE],
    case erl_types:t_is_any(T) of true -> []; false -> Atoms ++ Tuples ++ Others end.

%% In an `if`, a clause knows that the tests of those above failed.
-spec check_if([form()], types(), tail()) -> [{t(), types()}].
check_if([], Env, _) -> [{?NONE, Env}];
check_if([{clause, _, [], Guards, Body} | Cs], Env, Tail) ->
    First = case guards(Guards, Env) of none -> {?NONE, Env}; Env1 -> check_body(Body, Env1, Tail) end,
    Others = case Guards of [[Test]] -> guard(Test, Env, false); _ -> Env end,
    [First | case Others of none -> []; _ -> check_if(Cs, Others, Tail) end].

-spec warn_pattern([form()], [t()], types()) -> [ok] | ok | t().
warn_pattern(Pats, Types, Env) ->
    case [{P, T} || {P, T} <- Pats.zip(Types), bind(P, T, Env) === none] of
        [{P, T} | _] -> warn(element(2, P), {pattern, T});
        [] -> ok
    end.

%% After alternative paths: those that end do not matter.
-spec join([{t(), types()}], types()) -> {t(), types()}.
join(Results, Env0) ->
    case [R || {T, _} = R <- Results, T !== ?NONE] of
        [] -> {?NONE, Env0};
        [{T0, E0} | Rs] -> Rs.fold({T0, E0}, ({T, E}, {TA, EA}) -> {erl_types:t_sup(T, TA), join_env(E, EA)})
    end.

-spec join_env(types(), types()) -> types().
join_env(E, E) -> E;
join_env(E1, E2) -> maps:intersect_with(fun(_, T, T) -> T; (_, T1, T2) -> erl_types:t_sup(T1, T2) end, E1, E2).

-spec check_body([form(), ...], types(), tail()) -> {t(), types()}.
check_body([E], Env, Tail) -> check_expr(E, Env, Tail);
check_body([E | Es], Env, Tail) ->
    case check_expr(E, Env, none) of
        {?NONE, Env1} -> {?NONE, Env1};
        {_, Env1} -> check_body(Es, Env1, Tail)
    end.

%% When `case is_atom(X) of true ->`, in the clause X is an atom.
-spec assume(Source :: none | form(), [form()], types()) -> types().
assume(none, _, Env) -> Env;
assume(E, [{atom, _, Bool}], Env) when is_boolean(Bool) ->
    case guard(E, Env, Bool) of none -> Env; Env1 -> Env1 end;
assume(_, _, Env) -> Env.

%% The variables of the expression have what the pattern found.
-spec narrow(none | form(), [t()], types()) -> types().
narrow({var, _, V}, [T], Env) when is_map_key(V, Env) -> Env#{V := T};
narrow({match, _, P, E}, Ts, Env) -> narrow(P, Ts, narrow(E, Ts, Env));
narrow({tuple, _, Es}, [T], Env) ->
    Size = length(Es),
    case erl_types:t_is_tuple(T) andalso erl_types:t_tuple_subtypes(T) of
        [_ | _] = Subs ->
            case [erl_types:t_tuple_args(S) || S <- Subs, erl_types:t_tuple_size(S) === Size] of
                [] -> Env;
                Args -> Es.zip(transpose(Args, length(Es))).fold(Env, ({E, As}, Acc) -> narrow(E, [erl_types:t_sup(As)], Acc))
            end;
        _ -> Env
    end;
narrow(_, _, Env) -> Env.

%% What is left of the types after a clause without guards. A pattern takes all of a type only when nothing in it can fail.
-spec rest_of([form()], [t()]) -> [t()].
rest_of([P], [T]) ->
    case taken(P) of none -> [T]; Taken -> [erl_types:t_subtract(T, Taken)] end;
rest_of(_, Ts) -> Ts.

-spec taken(form()) -> t().
taken({var, _, '_'}) -> ?ANY;
taken({atom, _, A}) -> erl_types:t_atom(A);
taken({nil, _}) -> erl_types:t_nil();
taken({tuple, _, Ps}) ->
    %% A variable could be bound already, or be there twice: only `_` is certain.
    Ts = [taken(P) || P <- Ps],
    none in Ts ? none : erl_types:t_tuple(Ts);
taken(_) -> none.

-spec bind_all([form()], [t()], types()) -> {[t()], types()} | none.
bind_all([], _, Env) -> {[], Env};
bind_all([P | Ps], [T | Ts], Env) ->
    case bind(P, T, Env) of
        none -> none;
        {T1, Env1} -> case bind_all(Ps, Ts, Env1) of none -> none; {T2, Env2} -> {[T1 | T2], Env2} end
    end.

%% The part of the type that the pattern matches, and what its variables have then.
-spec bind(form(), t(), types()) -> {t(), types()} | none.
bind(_, ?NONE, _) -> none;
bind({var, _, '_'}, T, Env) -> {T, Env};
bind({var, _, V}, T, Env) ->
    case erl_types:t_inf(T, maps:get(V, Env, ?ANY)) of ?NONE -> none; T1 -> {T1, Env#{V => T1}} end;
bind({match, _, P1, P2}, T, Env) ->
    case bind(P1, T, Env) of none -> none; {T1, Env1} -> bind(P2, T1, Env1) end;
bind({tuple, _, Ps}, T, Env) ->
    Size = length(Ps),
    case erl_types:t_inf(T, erl_types:t_tuple(Size)) of
        ?NONE -> none;
        T1 ->
            Subs = case erl_types:t_tuple_subtypes(T1) of
                unknown -> [T1];
                Many when length(Many) > 24 -> [erl_types:t_tuple([erl_types:t_sup(Ts) || Ts <- transpose([erl_types:t_tuple_args(S) || S <- Many], Size)])];
                Few -> Few
            end,
            case [{erl_types:t_tuple(Ts), E} || S <- Subs, {Ts, E} <- [bind_all(Ps, erl_types:t_tuple_args(S), Env)]] of
                [] -> none;
                Found -> join(Found, Env)
            end
    end;
bind({cons, _, H, T}, Type, Env) ->
    case erl_types:t_inf(Type, erl_types:t_cons()) of
        ?NONE -> none;
        T1 ->
            case bind_all([H, T], [erl_types:t_cons_hd(T1), erl_types:t_cons_tl(T1)], Env) of
                none -> none;
                {_, Env1} -> {T1, Env1}
            end
    end;
bind({map, _, Fields}, T, Env) ->
    case erl_types:t_inf(T, erl_types:t_map()) of
        ?NONE -> none;
        T1 ->
            lists:foldl(fun
                (_, none) -> none;
                ({_, _, K, V}, {_, Env1}) ->
                    case erl_types:t_map_get(quiet_type(K, Env1), T1) of
                        ?NONE -> none;
                        VT -> case bind(V, VT, Env1) of none -> none; {_, Env2} -> {T1, Env2} end
                    end
            end, {T1, Env}, Fields)
    end;
bind({bin, _, Elements}, T, Env) ->
    case erl_types:t_inf(T, erl_types:t_bitstr()) of
        ?NONE -> none;
        T1 -> {T1, lists:foldl(fun
            ({bin_element, _, {var, _, V}, _, _}, Env1) when V === '_'; is_map_key(V, Env1) -> Env1;
            ({bin_element, _, {var, _, V}, _, Types}, Env1) -> Env1#{V => segment_type(Types, value)};
            (_, Env1) -> Env1
        end, Env, Elements)}
    end;
bind({record, _, Name, Fields}, T, Env) ->
    case record_fields(Name) of
        none -> {T, Env};
        Declared ->
            case erl_types:t_inf(T, erl_types:t_tuple([erl_types:t_atom(Name) | [?ANY || _ <- Declared]])) of
                ?NONE -> none;
                T1 ->
                    [_ | Ts] = erl_types:t_tuple_args(T1),
                    Pats = [case [P || {record_field, _, {_, _, F1}, P} <- Fields, F1 === F] of
                        [P] -> P;
                        [] -> hd([P || {record_field, _, {var, _, '_'}, P} <- Fields] ++ [{var, 0, '_'}])
                    end || {F, _} <- Declared],
                    case bind_all(Pats, Ts, Env) of
                        none -> none;
                        {Ts1, Env1} -> {erl_types:t_tuple([erl_types:t_atom(Name) | Ts1]), Env1}
                    end
            end
    end;
bind({op, _, '++', {string, _, S}, P}, T, Env) ->
    case erl_types:t_inf(T, case S of [] -> ?ANY; _ -> erl_types:t_cons() end) of
        ?NONE -> none;
        T1 -> case bind(P, case S of [] -> T1; _ -> erl_types:t_sup(T1, erl_types:t_cons_tl(T1)) end, Env) of none -> none; {_, Env1} -> {T1, Env1} end
    end;
bind(P, T, Env) ->
    case erl_types:t_inf(T, quiet_type(P, Env)) of ?NONE -> none; T1 -> {T1, Env} end.

%% A sequence of alternatives, each a list of tests. none: it never succeeds.
-spec guards([[form()]], types()) -> types() | none.
guards([], Env) -> Env;
guards(Alternatives, Env) ->
    Found = [{?ANY, E} || Tests <- Alternatives, E <- [Tests.fold(Env, fun(_, none) -> none; (G, E) -> guard(G, E, true) end)], E !== none],
    case Found of [] -> none; _ -> element(2, join(Found, Env)) end.

%% The environment when the test gives this answer.
-spec guard(form(), types(), Answer :: boolean()) -> types() | none.
guard({op, _, And, A, B}, Env, true) when And in ['andalso', 'and'] ->
    case guard(A, Env, true) of none -> none; Env1 -> guard(B, Env1, true) end;
guard({op, _, Or, A, B}, Env, false) when Or in ['orelse', 'or'] ->
    case guard(A, Env, false) of none -> none; Env1 -> guard(B, Env1, false) end;
guard({op, _, Op, A, B}, Env, Answer) when Op in ['andalso', 'and', 'orelse', 'or'] ->
    First = guard(A, Env, Answer),
    Second = case guard(A, Env, not Answer) of none -> none; Env1 -> guard(B, Env1, Answer) end,
    case [{?ANY, E} || E <- [First, Second], E !== none] of [] -> none; Found -> element(2, join(Found, Env)) end;
guard({op, _, 'not', A}, Env, Answer) -> guard(A, Env, not Answer);
guard({op, _, Eq, A, B}, Env, Answer) when Eq in ['=:=', '=='] -> equal(A, B, Env, Answer, Eq);
guard({op, _, Ne, A, B}, Env, Answer) when Ne === '=/=' -> equal(A, B, Env, not Answer, '=:=');
guard({call, L, {remote, _, {atom, _, erlang}, F}, Args}, Env, Answer) -> guard({call, L, F, Args}, Env, Answer);
guard({call, _, {atom, _, is_record}, [{var, _, V}, {atom, _, Name} | _]}, Env, true) when is_map_key(V, Env) ->
    Ts = case record_fields(Name) of none -> []; Fs -> [?ANY || _ <- Fs] end,
    Shape = case Ts of [] -> erl_types:t_tuple(); _ -> erl_types:t_tuple([erl_types:t_atom(Name) | Ts]) end,
    refine(V, erl_types:t_inf(maps:get(V, Env), Shape), Env);
guard({call, _, {atom, _, is_function}, [{var, _, V}, {integer, _, N}]}, Env, true) when is_map_key(V, Env) ->
    refine(V, erl_types:t_inf(maps:get(V, Env), erl_types:t_fun(N, ?ANY)), Env);
guard({call, _, {atom, _, Test}, [{var, _, V} | More]}, Env, Answer) when is_map_key(Test, ?TESTS), is_map_key(V, Env) ->
    T = maps:get(V, Env),
    Shape = builtin((?TESTS)[Test], []),
    case Answer of
        true -> refine(V, erl_types:t_inf(T, Shape), Env);
        false when More === [] -> refine(V, erl_types:t_subtract(T, Shape), Env);
        false -> Env
    end;
guard({atom, _, Bool}, _, Answer) when is_boolean(Bool), Bool !== Answer -> none;
guard({var, _, V}, Env, Answer) when is_map_key(V, Env) -> refine(V, erl_types:t_inf(maps:get(V, Env), erl_types:t_atom(Answer)), Env);
guard(_, Env, _) -> Env.

-spec refine(atom(), t(), types()) -> types() | none.
refine(_, ?NONE, _) -> none;
refine(V, T, Env) -> Env#{V := T}.

-spec equal(form(), form(), types(), Answer :: boolean(), '=:=' | '==') -> types() | none.
equal({var, _, V} = A, B, Env, true, Op) when is_map_key(V, Env) ->
    case {quiet_type(B, Env), Op} of
        {T, '=:='} ->
            case refine(V, erl_types:t_inf(maps:get(V, Env), T), Env) of
                Env1 when Env1 !== none, element(1, B) === var, element(3, B) !== element(3, A), is_map_key(element(3, B), Env1) ->
                    Env1#{element(3, B) := maps:get(V, Env1)};
                Env1 -> Env1
            end;
        %% 1 == 1.0
        {T, '=='} -> erl_types:t_is_atom(T) ? refine(V, erl_types:t_inf(maps:get(V, Env), T), Env) : Env
    end;
equal({var, _, V}, {atom, _, A}, Env, false, _) when is_map_key(V, Env) ->
    refine(V, erl_types:t_subtract(maps:get(V, Env), erl_types:t_atom(A)), Env);
equal(A, {var, _, _} = B, Env, Answer, Op) when element(1, A) !== var -> equal(B, A, Env, Answer, Op);
equal(_, _, Env, _, _) -> Env.

%% -------------------------------------------------------------------
%% Expressions
%% -------------------------------------------------------------------

-spec quiet_type(form(), types()) -> t().
quiet_type(E, Env) ->
    Before = put(types_silent, true),
    {T, _} = check_expr(E, Env, none),
    put(types_silent, Before),
    case T of ?NONE -> ?ANY; _ -> T end.

%% {Type, Environment}.
-spec check_expr(form(), types(), tail()) -> {t(), types()}.
check_expr({'case', _, E, Clauses}, Env, Tail) ->
    case check_expr(E, Env, none) of
        {?NONE, _} = None -> None;
        {T, Env1} -> missing(E, Clauses, [T], Env1), check_clauses(Clauses, [T], Env1, Tail, E)
    end;
check_expr({'if', _, Clauses}, Env, Tail) -> join(check_if(Clauses, Env, Tail), Env);
check_expr({block, _, Es}, Env, Tail) -> check_body(Es, Env, Tail);
check_expr({'receive', _, Clauses}, Env, Tail) -> check_clauses(Clauses, [?ANY], Env, Tail, none);
check_expr({'receive', _, Clauses, After, Body}, Env, Tail) ->
    {T, _} = check_expr(After, Env, none),
    expects(After, "the time of receive", builtin(timeout, []), T),
    join([check_clauses(Clauses, [?ANY], Env, Tail, none), check_body(Body, Env, Tail)], Env);
check_expr({'try', _, Body, Clauses, Handlers, After}, Env, Tail) ->
    First = case Clauses of
        [] -> check_body(Body, Env, Tail);
        _ ->
            case check_body(Body, Env, none) of
                {?NONE, _} = None -> None;
                {T, Env1} -> check_clauses(Clauses, [T], Env1, Tail, lists:last(Body))
            end
    end,
    Second = check_clauses(Handlers, [?ANY], Env, Tail, none),
    After === [] orelse check_body(After, Env, none),
    {Result, _} = join([First, Second], Env),
    {Result, Env};
check_expr({'maybe', _, Body}, Env, _) -> check_maybe(Body, Env), {?ANY, Env};
check_expr({'maybe', _, Body, {'else', _, Clauses}}, Env, Tail) ->
    check_maybe(Body, Env),
    check_clauses(Clauses, [?ANY], Env, Tail, none),
    {?ANY, Env};
check_expr(E, Env, Tail) ->
    {T, Env1} = expr(E, Env),
    case Tail of
        {FA, Expected} when T !== ?NONE ->
            M = get(types_module),
            Told = case info(M) of
                #{specs := #{FA := [Clause]}} -> {_, X, C} = clause_forms(Clause, M), warn_refuted(E, {return, FA}, X, T, C);
                _ -> false
            end,
            case not Told andalso erl_types:t_inf(T, Expected) of
                ?NONE when Expected !== ?NONE -> warn(anno(E), {return, FA, Expected, T});
                _ -> ok
            end;
        _ -> ok
    end,
    {T, Env1}.

%% The first column of the expression, which for an operator is not the one of its form.
-spec anno(form()) -> erl_anno:anno().
anno({op, _, _, A, _}) -> anno(A);
anno(E) -> element(2, E).

-spec check_maybe([form()], types()) -> types() | t() | ok.
check_maybe([], _) -> ok;
check_maybe([{maybe_match, _, P, E} | Es], Env) ->
    {T, Env1} = check_expr(E, Env, none),
    case bind(P, T, Env1) of
        none when T !== ?NONE -> warn(anno(P), {pattern, T});
        none -> ok;
        {_, Env2} -> check_maybe(Es, Env2)
    end;
check_maybe([E | Es], Env) ->
    case check_expr(E, Env, none) of {?NONE, _} -> ok; {_, Env1} -> check_maybe(Es, Env1) end.

-spec expr(form(), types()) -> {t(), types()}.
expr({var, _, V}, Env) -> {maps:get(V, Env, ?ANY), Env};
expr({string, _, S}, Env) when length(S) > 40 -> {builtin(nonempty_string, []), Env};
expr({Kind, _, Value}, Env) when Kind in [atom, integer, char, float, string] ->
    {erl_types:t_from_term(Value), Env};
expr({nil, _}, Env) -> {erl_types:t_nil(), Env};
expr({tuple, _, Es}, Env) -> with(Es, Env, Ts -> erl_types:t_tuple([erl_types:t_limit(T, 5) || T <- Ts]));
expr({cons, _, H, T}, Env) -> with([H, T], Env, ([HT, TT]) -> erl_types:t_cons(erl_types:t_limit(HT, 5), TT));
expr({map, _, Fields}, Env) -> map_fields(Fields, erl_types:t_from_term(#{}), Env);
expr({map, _, E, Fields}, Env) ->
    {T, Env1} = check_expr(E, Env, none),
    case expects(E, "the update of a map", erl_types:t_map(), T) of
        ?NONE -> {?NONE, Env1};
        T1 -> map_fields(Fields, T1, Env1)
    end;
expr({bin, _, Elements}, Env) ->
    Env1 = lists:foldl(fun({bin_element, _, E, Size, Types}, Acc) ->
        {T, Acc1} = check_expr(E, Acc, none),
        element(1, E) === string orelse expects(E, "this part of the binary", segment_type(Types, any), T),
        case Size of
            default -> Acc1;
            _ ->
                {ST, Acc2} = check_expr(Size, Acc1, none),
                expects(Size, "the size of a part of a binary", erl_types:t_integer(), ST),
                Acc2
        end
    end, Env, Elements),
    Whole = lists:all(fun({bin_element, _, _, Size, Types}) ->
        (Size === default orelse is_list(Types) andalso binary in Types andalso not lists:keymember(unit, 1, [T || T <- Types, is_tuple(T)]))
            andalso not (is_list(Types) andalso (bitstring in Types orelse bits in Types))
    end, Elements),
    {Whole ? erl_types:t_binary() : erl_types:t_bitstr(), Env1};
expr({record, _, Name, Fields}, Env) ->
    case record_fields(Name) of
        none -> with([E || {record_field, _, _, E} <- Fields], Env, _ -> ?ANY);
        Declared ->
            {Given, Env1} = record_values(Name, Fields, Declared, Env),
            Others = case Given of #{'_' := T} -> T; _ -> ?ANY end,
            {erl_types:t_tuple([erl_types:t_atom(Name) | [maps:get(F, Given, Others) || {F, _} <- Declared]]), Env1}
    end;
expr({record, _, E, Name, Fields}, Env) ->
    {T, Env1} = check_expr(E, Env, none),
    case record_fields(Name) of
        none -> with([V || {record_field, _, _, V} <- Fields], Env1, _ -> ?ANY);
        Declared ->
            Before = record_part(E, Name, Declared, T),
            {Given, Env2} = record_values(Name, Fields, Declared, Env1),
            {erl_types:t_tuple([erl_types:t_atom(Name) | [maps:get(F, Given, Old) || {{F, _}, Old} <- Declared.zip(Before)]]), Env2}
    end;
expr({record_field, _, E, Name, {atom, _, Field}}, Env) ->
    {T, Env1} = check_expr(E, Env, none),
    case record_fields(Name) of
        none -> {?ANY, Env1};
        Declared ->
            Types = lists:zip([F || {F, _} <- Declared], record_part(E, Name, Declared, T)),
            {proplists:get_value(Field, Types, ?ANY), Env1}
    end;
expr({record_index, _, _, _}, Env) -> {builtin(pos_integer, []), Env};
expr({op, _, Op, A, B}, Env) when Op in ['andalso', 'orelse'] ->
    {T, Env1} = check_expr(A, Env, none),
    case expects(A, io_lib:format("the operator '~s'", [Op]), erl_types:t_boolean(), T) of
        ?NONE -> {?NONE, Env1};
        _ ->
            %% On the right, the answer on the left is known.
            case guard(A, Env1, Op === 'andalso') of
                none -> {erl_types:t_boolean(), Env1};
                Env2 ->
                    Short = erl_types:t_atom(Op === 'orelse'),
                    case check_expr(B, Env2, none) of
                        {?NONE, _} -> {Short, Env1};
                        {T2, _} -> {erl_types:t_sup(Short, T2), Env1}
                    end
            end
    end;
expr({op, _, Op, A, B}, Env) -> with([A, B], Env, Ts -> operator(Op, [A, B], Ts));
expr({op, _, Op, A}, Env) -> with([A], Env, Ts -> operator(Op, [A], Ts));
expr({match, _, P, E}, Env) ->
    case check_expr(E, Env, none) of
        {?NONE, _} = None -> None;
        {T, Env1} ->
            case bind(P, T, Env1) of
                none -> {warn(anno(P), {pattern, T}), Env1};
                {T1, Env2} -> {T1, narrow(E, [T1], Env2)}
            end
    end;
expr({'catch', _, E}, Env) -> check_expr(E, Env, none), {?ANY, Env};
expr({call, _, {remote, _, {atom, _, M}, {atom, _, F}}, Args} = Call, Env) ->
    with(Args, Env, Ts -> call_type(M, F, Args, Ts, Call));
expr({call, _, {remote, _, M, F}, Args}, Env) ->
    with([M, F | Args], Env, _ -> ?ANY);
expr({call, _, {atom, _, record_info}, [_, _]}, Env) -> {?ANY, Env};
expr({call, _, {atom, _, F}, Args} = Call, Env) ->
    FA = {F, length(Args)},
    M = case get(types_functions) of
        #{FA := _} -> get(types_module);
        _ -> maps:get(FA, get(types_imports), erlang)
    end,
    with(Args, Env, Ts -> call_type(M, F, Args, Ts, Call));
expr({call, _, F, Args}, Env) ->
    with([F | Args], Env, fun([FT | _]) ->
        case erl_types:t_inf(FT, erl_types:t_fun(length(Args), ?ANY)) of
            ?NONE -> expects(F, "this call", erl_types:t_fun(length(Args), ?ANY), FT);
            FT1 -> known(erl_types:t_fun_range(FT1))
        end
    end);
expr({'fun', _, {clauses, [{clause, _, Pats, _, _} | _] = Clauses}}, Env) -> {closure(Clauses, length(Pats), Env), Env};
expr({named_fun, _, Name, [{clause, _, Pats, _, _} | _] = Clauses}, Env) -> {closure(Clauses, length(Pats), Env#{Name => ?ANY}), Env};
expr({'fun', _, {function, _, A}}, Env) -> {erl_types:t_fun(A, ?ANY), Env};
expr({'fun', L, {function, {atom, _, M}, {atom, _, F}, {integer, _, A}}}, Env) ->
    exists(M, F, A, L),
    {erl_types:t_fun(A, ?ANY), Env};
expr({'fun', _, _}, Env) -> {erl_types:t_fun(), Env};
expr({lc, _, E, Qs}, Env) -> {builtin(list, [comprehension(E, Qs, Env)]), Env};
expr({bc, _, E, Qs}, Env) ->
    comprehension(E, Qs, Env),
    {erl_types:t_bitstr(), Env};
expr({mc, _, {map_field_assoc, L, K, V}, Qs}, Env) ->
    comprehension({tuple, L, [K, V]}, Qs, Env),
    {erl_types:t_map(), Env};
expr(_, Env) -> {?ANY, Env}.

%% The expressions, and then a function of their types.
-spec with([form()], types(), fun(([t()]) -> R)) -> {none | R, types()}.
with(Es, Env, F) ->
    {Ts, Env1} = lists:mapfoldl(fun(E, Acc) ->
        {T, Acc1} = check_expr(E, Acc, none),
        {T, Acc.merge(Acc1)}
    end, Env, Es),
    lists:member(?NONE, Ts) ? {?NONE, Env1} : {F(Ts), Env1}.

%% The type of the value inside what is expected; a warning when there is nothing of it there.
-spec expects(form(), What :: iodata(), Expected :: t(), t()) -> t().
expects(_, _, _, ?NONE) -> ?NONE;
expects(E, What, Expected, T) ->
    case erl_types:t_inf(T, Expected) of
        ?NONE -> warn(anno(E), {expects, What, Expected, T}), Expected;
        T1 -> T1
    end.

-spec map_fields([form()], t(), types()) -> {t(), types()}.
map_fields(Fields, T0, Env0) ->
    lists:foldl(fun({_, _, K, V}, {Map, Env}) ->
        case with([K, V], Env, Ts -> Ts) of
            {?NONE, Env1} -> {?NONE, Env1};
            {[KT, VT], Env1} when Map !== ?NONE -> {erl_types:t_map_put({KT, erl_types:t_limit(VT, 5)}, Map), Env1};
            {_, Env1} -> {?NONE, Env1}
        end
    end, {T0, Env0}, Fields).

%% The values that a record has when nobody gives others.
-spec check_defaults(atom(), [form()]) -> [ok] | ok | {types(), types()}.
check_defaults(Name, Fields) ->
    put(types_function, {record, Name}),
    record_values(Name, [F || {typed_record_field, {record_field, _, _, _} = F, _} <- Fields], record_fields(Name), #{}).

-spec record_values(atom(), [form()], [{atom(), t()}], types()) -> {#{atom() => t()}, types()}.
record_values(Name, Fields, Declared, Env) ->
    lists:foldl(fun({record_field, _, {_, _, F}, E}, {Acc, Env1}) ->
        {T, Env2} = check_expr(E, Env1, none),
        Expected = proplists:get_value(F, Declared, ?ANY),
        %% Many programs start a record with undefined and fill it later.
        case T !== ?NONE andalso erl_types:t_inf(T, erl_types:t_sup(Expected, erl_types:t_atom(undefined))) of
            false -> ok;
            Common ->
                M = get(types_module),
                #{records := #{Name := All}} = info(M),
                Told = [F || {typed_record_field, F1, X} <- All, field_name(F1) === F, T !== erl_types:t_atom(undefined), warn_refuted(E, {field, Name, F}, X, T, #{module => M, vars => #{}, depth => 6})],
                Common === ?NONE andalso Told === [] andalso warn(anno(E), {field, Name, F, Expected, T})
        end,
        {Acc#{F => case T of ?NONE -> ?ANY; _ -> erl_types:t_limit(T, 5) end}, Env2}
    end, {#{}, Env}, Fields).

%% The types of the fields that the value has.
-spec record_part(form(), atom(), [{atom(), t()}], t()) -> [t()].
record_part(E, Name, Declared, T) ->
    Shape = erl_types:t_tuple([erl_types:t_atom(Name) | [?ANY || _ <- Declared]]),
    case expects(E, io_lib:format("the record ~tw", [Name]), Shape, T) of
        ?NONE -> [?ANY || _ <- Declared];
        T1 -> tl(erl_types:t_tuple_args(T1))
    end.

-spec closure([form()], arity(), types()) -> t().
closure(Clauses, Arity, Env0) ->
    %% Its arguments are variables of its own.
    Env = Env0.without(variables([Pats || {clause, _, Pats, _, _} <- Clauses])),
    {T, _} = check_clauses(Clauses, lists:duplicate(Arity, ?ANY), Env, none, none),
    erl_types:t_fun(Arity, case T of ?NONE -> ?ANY; _ -> erl_types:t_limit(T, 4) end).

-spec variables(form() | [form()] | tuple()) -> [atom()].
variables({var, _, V}) -> [V];
variables(T) when is_tuple(T) -> variables(tuple_to_list(T));
variables([H | T]) -> variables(H) ++ variables(T);
variables(_) -> [].

-spec comprehension(form() | [form()], [form()], types()) -> t().
comprehension(E, Qs, Env0) ->
    case qualifiers(Qs, Env0) of
        none -> ?ANY;
        Env ->
            %% More than one gives an element each.
            Es = if is_list(E) -> E; true -> [E] end,
            Ts = [T || X <- Es, {T, _} <- [check_expr(X, Env, none)]],
            ?NONE in Ts ? ?ANY : erl_types:t_limit(erl_types:t_sup(Ts), 5)
    end.

-spec qualifiers([form()], types()) -> types() | none.
qualifiers([], Env) -> Env;
qualifiers([{zip, _, Gs} | Qs], Env) -> qualifiers(Gs ++ Qs, Env);
qualifiers([{G, _, P, E} | Qs], Env) when G in [generate, generate_strict, b_generate, b_generate_strict, m_generate, m_generate_strict] ->
    {T, _} = check_expr(E, Env, none),
    Own = Env.without(variables(P)),
    {Pat, Item} = case G of
        _ when G in [generate, generate_strict] ->
            T1 = expects(E, "the generator of a list", builtin(maybe_improper_list, []), T),
            {P, case T1 of ?NONE -> ?ANY; _ -> (erl_types:t_is_nil(T1) ? ?ANY : erl_types:t_list_elements(T1)) end};
        _ when G in [b_generate, b_generate_strict] -> expects(E, "the generator of a binary", erl_types:t_bitstr(), T), {P, ?ANY};
        _ -> {map_field_exact, L, K, V} = P, {{tuple, L, [K, V]}, ?ANY}
    end,
    %% Without `strict`, an element that does not match is left out.
    case bind(Pat, Item, Own) of
        none -> none;
        {_, Env1} -> qualifiers(Qs, Env1)
    end;
qualifiers([Filter | Qs], Env) ->
    {T, Env1} = check_expr(Filter, Env, none),
    expects(Filter, "a filter", erl_types:t_boolean(), T),
    case guard(Filter, Env1, true) of none -> none; Env2 -> qualifiers(Qs, Env2) end.

-spec operator(atom(), [form()], [t()]) -> t().
operator(Op, Es, Ts) ->
    Arity = length(Ts),
    case erl_bif_types:arg_types(erlang, Op, Arity) of
        unknown -> ?ANY;
        Expected ->
            Bad = [{E, N, X, T} || {N, {E, X, T}} <- lists:enumerate(lists:zip3(Es, Expected, Ts)), erl_types:t_inf(X, T) === ?NONE],
            case Bad of
                [] -> refine_op_type(Op, Ts, known(erl_bif_types:type(erlang, Op, Arity, Ts)));
                [{E, N, X, T} | _] ->
                    Side = if Arity === 1 -> ""; N === 1 -> " on the left"; true -> " on the right" end,
                    warn(anno(E), {operator, Op, Side, X, T})
            end
    end.

%% Conservative static interval proofs for integer arithmetic and bitmasks (#130 §4).
%% Never assumes unproven ranges; intersects with erl_bif_types result to preserve soundness.
-spec refine_op_type(atom(), [t()], t()) -> t().
refine_op_type('band', [T1, T2], Base) ->
    case {int_bounds(T1), int_bounds(T2)} of
        {_, {M, M}} when is_integer(M), M >= 0 ->
            %% For any integer X and constant mask M >= 0: 0 =< (X band M) =< M.
            Upper = case int_bounds(T1) of {A, B} when is_integer(A), A >= 0, is_integer(B) -> min(B, M); _ -> M end,
            narrow_known(Base, erl_types:t_from_range(0, Upper));
        {{M, M}, _} when is_integer(M), M >= 0 ->
            Upper = case int_bounds(T2) of {A, B} when is_integer(A), A >= 0, is_integer(B) -> min(B, M); _ -> M end,
            narrow_known(Base, erl_types:t_from_range(0, Upper));
        _ -> Base
    end;
refine_op_type('rem', [T1, T2], Base) ->
    case {int_bounds(T1), int_bounds(T2)} of
        {{A, B}, {D, D}} when is_integer(D), D > 0 ->
            Lo = is_integer(A) andalso A >= 0 ? 0 : -(D - 1),
            Hi = is_integer(B) andalso B >= 0 ? min(B, D - 1) : (D - 1),
            narrow_known(Base, erl_types:t_from_range(Lo, Hi));
        _ -> Base
    end;
refine_op_type('bsr', [T1, T2], Base) ->
    case {int_bounds(T1), int_bounds(T2)} of
        {{A, B}, {K, K}} when is_integer(A), A >= 0, is_integer(B), is_integer(K), K >= 0 ->
            narrow_known(Base, erl_types:t_from_range(A bsr K, B bsr K));
        _ -> Base
    end;
refine_op_type('+', [T1, T2], Base) ->
    case {int_bounds(T1), int_bounds(T2)} of
        {{A1, B1}, {A2, B2}} when is_integer(A1), is_integer(B1), is_integer(A2), is_integer(B2) ->
            narrow_known(Base, erl_types:t_from_range(A1 + A2, B1 + B2));
        _ -> Base
    end;
refine_op_type('-', [T1, T2], Base) ->
    case {int_bounds(T1), int_bounds(T2)} of
        {{A1, B1}, {A2, B2}} when is_integer(A1), is_integer(B1), is_integer(A2), is_integer(B2) ->
            narrow_known(Base, erl_types:t_from_range(A1 - B2, B1 - A2));
        _ -> Base
    end;
refine_op_type(_, _, Base) -> Base.

-spec int_bounds(t()) -> {integer() | neg_inf, integer() | pos_inf} | none.
int_bounds(T) ->
    case erl_types:t_is_subtype(T, erl_types:t_integer()) of
        true ->
            Lo = erl_types:number_min(T),
            Hi = erl_types:number_max(T),
            {Lo, Hi};
        false -> none
    end.

-spec narrow_known(t(), t()) -> t().
narrow_known(Base, Refined) ->
    case erl_types:t_inf(Base, Refined) of
        ?NONE -> Base;
        Narrowed -> Narrowed
    end.

-spec known(t()) -> t().
known(?NONE) -> ?ANY;
known(T) -> T.

-spec call_type(module(), atom(), [form()], [t()], Call :: form()) -> t().
call_type(M, F, Args, Ts, Call) ->
    Arity = length(Ts),
    Mfa = {M, F, Arity},
    Own = M === get(types_module),
    Known = not Own andalso exists(M, F, Arity, element(2, element(3, Call))),
    Bif = Own ? unknown : erl_bif_types:arg_types(M, F, Arity),
    if
        Bif !== unknown ->
            case mismatch(Mfa, Args, Bif, Ts) of
                ok ->
                    case lists:member(Mfa, [{erlang, error, 1}, {erlang, error, 2}, {erlang, error, 3}, {erlang, exit, 1}, {erlang, throw, 1},
                                            {erlang, halt, 0}, {erlang, halt, 1}, {erlang, halt, 2}, {erlang, raise, 3}]) of
                        true -> ?NONE;
                        false -> known(erl_bif_types:type(M, F, Arity, Ts))
                    end;
                warned -> ?ANY
            end;
        true ->
            case spec_of(M, {F, Arity}) of
                none ->
                    case missing_bif(M, F, Arity) of
                        {Expected, Result} ->
                            case mismatch(Mfa, Args, Expected, Ts) of ok -> Result; warned -> ?ANY end;
                        none when Own -> is_map_key({F, Arity}, get(types_functions)) ? result_of({F, Arity}) : ?ANY;
                        none -> ?ANY
                    end;
                Spec0 ->
                    Spec = instantiated_spec(M, {F, Arity}, Ts, Spec0),
                    Name = Own ? {F, Arity} : Mfa,
                    case [R || {As, R} <- Spec, As.zip(Ts).all(({A, T}) -> erl_types:t_inf(A, T) !== ?NONE)] of
                        [] when Known; Own ->
                            case Spec of
                                [{As, _}] -> refuted_args(M, {F, Arity}, Name, Args, Ts) orelse mismatch(Name, Args, As, Ts);
                                _ -> warn(element(2, Call), {arguments, Name, Ts})
                            end,
                            ?ANY;
                        [] -> ?ANY;
                        Rs -> refuted_args(M, {F, Arity}, Name, Args, Ts), erl_types:t_sup(Rs)
                    end
            end
    end.

-spec missing_bif(module(), atom(), arity()) -> none | {[t()], t()}.
missing_bif(erlang, atom_to_list, 1) -> {[erl_types:t_atom()], erl_types:t_string()};
missing_bif(erlang, integer_to_list, 1) -> {[erl_types:t_integer()], erl_types:t_string()};
missing_bif(_, _, _) -> none.

-spec mismatch(mfa() | fa(), [form()], Expected :: [t()], [t()]) -> ok | warned.
mismatch(F, Args, Expected, Ts) ->
    case [{E, N, X, T} || {N, {E, X, T}} <- lists:enumerate(lists:zip3(Args, Expected, Ts)), erl_types:t_inf(X, T) === ?NONE] of
        [] -> ok;
        [{E, N, X, T} | _] -> warn(anno(E), {argument, F, N, X, T}), warned
    end.

%% -------------------------------------------------------------------
%% Constants that a type refuses
%%
%% The algebra makes a large range larger, and knows nothing of the where of a
%% type of a .ks, that is in the attribute kylix_type. Here each constant is
%% compared with the type as it was written. Only what is certain is told: all
%% that the value may be is refused.
%% -------------------------------------------------------------------

%% Whether something was told, as in the ones below.
-spec refuted_args(module(), fa(), mfa() | fa(), [form()], [t()]) -> boolean().
refuted_args(M, FA, Name, Args, Ts) ->
    case info(M) of
        #{specs := #{FA := [Clause]}} ->
            {Forms, _, C} = clause_forms(Clause, M),
            true in [warn_refuted(E, {argument, Name, N}, X, T, C) || {N, {E, X, T}} <- lists:enumerate(lists:zip3(Args, Forms, Ts))];
        _ -> false
    end.

-spec clause_forms(form(), module()) -> {[form()], form(), context()}.
clause_forms({type, _, bounded_fun, [Fun, Constraints]}, M) ->
    {Args, R, C} = clause_forms(Fun, M),
    {Args, R, C#{vars := #{V => {form, T} || {type, _, constraint, [{atom, _, is_subtype}, [{var, _, V}, T]]} <- Constraints}}};
clause_forms({type, _, 'fun', [{type, _, product, Args}, R]}, M) -> {Args, R, #{module => M, vars => #{}, depth => 6}}.

-spec warn_refuted(form(), error_reason(), form(), t(), context()) -> boolean().
warn_refuted(E, What, Form, T, C) ->
    C1 = case E of
        {bin, _, _} -> try erl_parse:normalise(E) of B when is_binary(B) -> C#{literal => B} catch _:_ -> C end;
        _ -> C
    end,
    case refuted(Form, T, C1) of none -> false; Refuted -> report(anno(E), {refuted, What, Refuted}), true end.

-spec refuted(form(), t(), context()) -> refuted().
refuted(_, T, #{depth := D}) when D < 1; T === ?NONE -> none;
refuted({ann_type, _, [_, X]}, T, C) -> refuted(X, T, C);
refuted({paren_type, _, [X]}, T, C) -> refuted(X, T, C);
refuted({var, _, V}, T, #{vars := Vars} = C) ->
    case Vars of #{V := {form, X}} -> refuted(X, T, C#{vars := Vars.remove(V)}); _ -> none end;
refuted({type, _, range, [A, B]}, T, _) ->
    {Low, High} = {number(A), number(B)},
    none_of(T, V -> V >= Low andalso V =< High, io_lib:format("~w..~w", [Low, High]));
refuted({type, _, union, Xs}, T, C) ->
    Each = [case refuted(X, T, C) of
        none -> erl_types:t_inf(type(X, C), T) === ?NONE ? {[], erl_pp_type(X), T} : none;
        Refuted -> Refuted
    end || X <- Xs],
    none not in Each andalso (is_map_key(literal, C) orelse constants(T) !== unknown) ? {[], lists:join(" | ", [Text || {_, Text, _} <- Each]), T} : none;
refuted({type, _, tuple, Xs}, T, C) when is_list(Xs) -> refuted_parts(lists:enumerate(Xs), T, length(Xs), C);
refuted({type, _, record, [{atom, _, Name} | _]}, T, #{module := M} = C) ->
    case info(M) of
        #{records := #{Name := Fields}} -> refuted_parts([{case F of {typed_record_field, F1, _} -> field_name(F1); _ -> I end, case F of {typed_record_field, _, X} -> X; _ -> {type, 0, any, []} end} || {I, F} <- lists:enumerate(Fields)], T, length(Fields) + 1, C);
        _ -> none
    end;
refuted({type, _, map, Fields}, T, C) when is_list(Fields) ->
    Parts = [{element(3, K), X, erl_types:t_map_get(type(K, C), T)} || erl_types:t_is_map(T), {type, _, map_field_exact, [K, X]} <- Fields, element(1, K) === atom],
    first_refuted([{Key, X, V} || {Key, X, V} <- Parts], C);
refuted({type, _, L, [X]}, T, C) when L === list; L === nonempty_list ->
    first_refuted([{an_element, X, erl_types:t_list_elements(T)} || erl_types:t_is_cons(T)], C);
refuted({type, _, Name, Args}, T, #{module := M} = C) ->
    case info(M) of #{types := Types} when is_map_key({Name, length(Args)}, Types), M !== erlang -> refuted_name(M, Name, Args, T, C); _ -> none end;
refuted({user_type, _, Name, Args}, T, #{module := M} = C) -> refuted_name(M, Name, Args, T, C);
refuted({remote_type, _, [{atom, _, M}, {atom, _, Name}, Args]}, T, C) -> refuted_name(M, Name, Args, T, C);
refuted(_, _, _) -> none.

-spec refuted_name(module(), atom(), [form()], t(), context()) -> refuted().
refuted_name(M, Name, Args, T, #{depth := D} = C) ->
    Key = {Name, length(Args)},
    case info(M) of
        #{types := #{Key := {Vars, Form}}, refined := Refined} ->
            Named = io_lib:format("~tw(~ts)", [Name, lists:join(", ", [erl_pp_type(A) || A <- Args])]),
            %% The arguments of a type belong to who wrote them: they are only read in the same module.
            Bound = M === C.module ? #{V => {form, A} || {V, A} <- Vars.zip(Args)} : #{},
            Inside = refuted(Form, T, C#{module := M, vars := Bound, depth := D - 1}),
            case Refined of
                #{Key := {Test, Where}} ->
                    Text = [Named, " where ", Where],
                    Asked = case {runs_here(Test, M), C} of
                        {none, _} -> none;
                        {Test1, #{literal := B}} -> passes(Test1, B) ? none : {[], Text, T};
                        {Test1, _} -> none_of(T, V -> passes(Test1, V), Text)
                    end,
                    case {Inside, Asked} of
                        {{[], _, _}, _} -> {[], Text, T};
                        {none, Refuted} -> Refuted;
                        _ -> Inside
                    end;
                _ -> case Inside of {[], Text, _} -> {[], [Named, ", ", Text], T}; _ -> Inside end
            end;
        _ -> none
    end.

-spec erl_pp_type(form()) -> iodata().
erl_pp_type(T) -> string:trim(string:slice(string:replace(unicode:characters_to_list(erl_pp:attribute({attribute, 0, type, {t, T, []}})), "\n", " ", all), byte_size("-type t() :: ")), trailing, [$ , $., $\n]).

%% The parts of a tuple of Size: of a record they are after its name.
-spec refuted_parts([{literal_val(), form()}], t(), Size :: arity(), context()) -> refuted().
refuted_parts(Parts, T, Size, C) ->
    case erl_types:t_is_tuple(T) andalso erl_types:t_tuple_subtypes(T) of
        [One] ->
            Ts = erl_types:t_tuple_args(One),
            length(Ts) === Size ? first_refuted([{Key, X, V} || {{Key, X}, V} <- Parts.zip(lists:nthtail(Size - length(Parts), Ts))], C) : none;
        _ -> none
    end.

-spec first_refuted([{literal_val(), form(), t()}], context()) -> refuted().
first_refuted([{Key, X, T} | Parts], #{depth := D} = C) ->
    case refuted(X, T, maps:remove(literal, C#{depth := D - 1})) of none -> first_refuted(Parts, C); {Path, Text, V} -> {[Key | Path], Text, V} end;
first_refuted([], _) -> none.

%% The atoms and integers that a type is, when it is only that.
-spec constants(t()) -> unknown | [atom() | integer()].
constants(T) ->
    case {erl_types:t_is_atom(T) andalso erl_types:t_atom_vals(T), erl_types:t_is_integer(T) andalso erl_types:t_number_vals(T)} of
        {[_ | _] = Vs, _} -> Vs;
        {_, [_ | _] = Vs} -> Vs;
        _ -> unknown
    end.

-spec none_of(t(), fun((atom() | integer()) -> boolean()), iodata()) -> refuted().
none_of(T, Test, Text) ->
    case constants(T) of
        Vs when is_list(Vs) -> Vs.any(Test) ? none : {[], Text, T};
        unknown -> none
    end.

%% The predicate that may be asked here, or none. Nothing of the program is executed while it compiles: only what a guard has,
%% what kylix_ks takes as pure, and a function of a library of Kylix for a type of the same library. A call without a module
%% is of the module of the type.
-spec runs_here(form(), module()) -> form() | none.
runs_here(Test, M) ->
    try own_calls(Test, M) catch throw:{not_here, _} -> none end.

-spec own_calls(T, module()) -> T when T :: term().
own_calls({call, L, {atom, L1, F}, Args}, M) ->
    Arity = length(Args),
    Args1 = own_calls(Args, M),
    case erl_internal:guard_bif(F, Arity) orelse erl_internal:type_test(F, Arity) of
        true -> {call, L, {atom, L1, F}, Args1};
        false -> own_calls({call, L, {remote, L1, {atom, L1, M}, {atom, L1, F}}, Args1}, M)
    end;
own_calls({call, L, {remote, _, {atom, _, Mod}, {atom, _, F}} = Name, Args}, M) ->
    Mod in [erlang, re, string, kylix_string, lists, binary, maps, unicode] orelse Mod === M andalso is_installed(M, F, length(Args)) orelse throw({not_here, {Mod, F}}),
    {call, L, Name, own_calls(Args, M)};
own_calls(E, M) when is_tuple(E) -> list_to_tuple(own_calls(tuple_to_list(E), M));
own_calls([E | Es], M) -> [own_calls(E, M) | own_calls(Es, M)];
own_calls(E, _) -> E.

%% The program may have a module with the name of an installed one: the function has to be there too.
-spec is_installed(module(), atom(), arity()) -> boolean().
is_installed(M, F, Arity) ->
    case code:which(M) of
        Path when is_list(Path) -> lists:prefix(code:root_dir(), filename:absname(Path)) andalso code:ensure_loaded(M) === {module, M} andalso erlang:function_exported(M, F, Arity);
        _ -> false
    end.

-spec passes(form(), atom() | integer() | binary()) -> boolean().
passes(Test, V) ->
    try erl_eval:expr(Test, #{'Value' => V}) of {value, R, _} -> R === true catch _:_ -> false end.

%% -------------------------------------------------------------------
%% Types Written in the Program
%% -------------------------------------------------------------------

%% What a module says about itself: #{types, records, specs, exports}, or none.
-spec info(module()) -> info() | none.
info(Mod) ->
    case get({types_info, Mod}) of
        undefined ->
            Info = case get(types_known) of #{Mod := Known} -> Known; _ -> try read_info(Mod) catch _:_ -> none end end,
            put({types_info, Mod}, Info),
            Info;
        Info -> Info
    end.

-spec info_of_forms([form()]) -> info().
info_of_forms(Forms) ->
    #{types => #{{Name, length(Vars)} => {[V || {var, _, V} <- Vars], T} || {attribute, _, Kind, {Name, T, Vars}} <- Forms, Kind === type orelse Kind === opaque orelse Kind === nominal},
      records => #{Name => Fields || {attribute, _, record, {Name, Fields}} <- Forms},
      refined => #{Key => R || {attribute, _, kylix_type, L} <- Forms, {Name, Vars, _, P, Where} <- L, {Key, R} <- [{{Name, length(Vars)}, predicate(P, Where)}], R !== none},
      specs => #{case FA of {_, F, A} -> {F, A}; _ -> FA end => Clauses || {attribute, _, spec, {FA, Clauses}} <- Forms},
      exports => all}.

%% The text of the predicate of a type, that kylix_ks wrote.
-spec predicate(charlist(), charlist()) -> none | {form(), charlist()}.
predicate(Text, Where) ->
    maybe
        {ok, Tokens, _} ?= erl_scan:string(unicode:characters_to_list([Text, "."])),
        {ok, [E]} ?= erl_parse:parse_exprs(Tokens),
        %% One that has only json() inside has no condition.
        true ?= E /= {atom, 1, true},
        {E, Where}
    else
        _ -> none
    end.

%% The modules of the project are found when their .beam is there already. One older than its source says nothing.
-spec read_info(module()) -> info().
read_info(Mod) ->
    Path = case code:which(Mod) of
        preloaded -> filename:join([code:lib_dir(erts), "ebin", unicode:characters_to_list([atom_to_list(Mod), ".beam"])]);
        File when is_list(File), File !== [] -> File
    end,
    KSpc = [$K, $S, $p, $c],
    {ok, {Mod, [{KSpc, Specs}, {exports, Exports}, {compile_info, Compile}]}} =
        beam_lib:chunks(Path, [KSpc, exports, compile_info], [allow_missing_chunks]),
    System = lists:prefix(code:root_dir(), filename:absname(Path)),
    Info = case Specs of
        missing_chunk ->
            Source = proplists:get_value(source, Compile, []),
            true = System orelse filelib:last_modified(Source) =< filelib:last_modified(Path),
            {ok, {Mod, [{abstract_code, Code}]}} = beam_lib:chunks(Path, [abstract_code]),
            case Code of {_, Forms} -> info_of_forms(Forms); _ -> info_of_forms([]) end;
        _ -> info_of_forms(binary_to_term(Specs))
    end,
    Info#{exports => (System ? Exports : all)}.

%% Only the installation is certain to be the one that the program will use.
-spec exists(module(), atom(), arity(), erl_anno:anno()) -> boolean().
exists(kylix_db, F, A, Anno) when F === query_sql; F === exec_sql ->
    warn(Anno, {removed_api, kylix_db, F, A}),
    false;
exists(M, F, A, Anno) ->
    case M !== get(types_module) andalso info(M) of
        #{exports := Exports} when is_list(Exports) ->
            case {F, A} in Exports of
                true -> true;
                false ->
                    {M, F, A} in get(types_asked) orelse warn(Anno, {undefined, M, F, A}),
                    false
            end;
        #{} -> true;
        _ -> false
    end.

%% The clauses of a specification, [{ArgumentTypes, ResultType}], or none.
-spec spec_of(module(), fa()) -> spec().
spec_of(M, FA) ->
    case get({types_spec, M, FA}) of
        undefined ->
            Spec = case info(M) of
                #{specs := #{FA := Clauses}} -> [spec_clause(C, #{module => M, vars => #{}, depth => 6}) || C <- Clauses];
                _ -> none
            end,
            put({types_spec, M, FA}, Spec),
            Spec;
        Spec -> Spec
    end.

-spec spec_clause(form(), context()) -> {[t()], t()}.
spec_clause({type, _, bounded_fun, [Fun, Constraints]}, C) ->
    Vars = #{V => {form, T} || {type, _, constraint, [{atom, _, is_subtype}, [{var, _, V}, T]]} <- Constraints},
    spec_clause(Fun, C#{vars := Vars});
spec_clause({type, _, 'fun', [{type, _, product, As}, R]}, C) -> {[type(A, C) || A <- As], type(R, C)}.

%% Instantiate type variables in polymorphic specs (e.g. kylix_db:query/2,3) from call arguments.
%% Only activates when a type variable is bound structurally (e.g. inside sql_query(Row, Params))
%% or flows to the return type, preventing spurious narrowing of unconstrained `f(T, T)` specs.
-spec instantiated_spec(module(), fa(), [t()], spec()) -> spec().
instantiated_spec(M, FA, Ts, DefaultSpec) ->
    case info(M) of
        #{specs := #{FA := Clauses}} ->
            case lists:any(fun clause_needs_instantiation/1, Clauses) of
                false -> DefaultSpec;
                true ->
                    [begin
                        {ArgForms, RetForm, C0} = clause_forms(Cl, M),
                        BoundRaw = match_arg_vars(ArgForms, Ts, C0, #{}),
                        Bound = #{V => {type, T} || {V, {_, T}} <- maps:to_list(BoundRaw)},
                        C1 = C0#{vars := maps:merge(C0.vars, Bound)},
                        {[type(A, C1) || A <- ArgForms], type(RetForm, C1)}
                    end || Cl <- Clauses]
            end;
        _ -> DefaultSpec
    end.

-spec clause_needs_instantiation(form()) -> boolean().
clause_needs_instantiation({type, _, bounded_fun, [Fun, _]}) ->
    clause_needs_instantiation(Fun);
clause_needs_instantiation({type, _, 'fun', [{type, _, product, As}, _Ret]}) ->
    lists:any(fun has_structural_type_var/1, As);
clause_needs_instantiation(_) -> false.

-spec has_structural_type_var(form()) -> boolean().
has_structural_type_var({ann_type, _, [_, Inner]}) -> has_structural_type_var(Inner);
has_structural_type_var({paren_type, _, [Inner]}) -> has_structural_type_var(Inner);
has_structural_type_var({type, _, union, Ts}) -> lists:any(fun has_structural_type_var/1, Ts);
has_structural_type_var({user_type, _, _, Args}) when is_list(Args), Args !== [] -> form_has_type_var(Args);
has_structural_type_var({remote_type, _, [_, _, Args]}) when is_list(Args), Args !== [] -> form_has_type_var(Args);
has_structural_type_var(_) -> false.

-spec form_has_type_var(form() | [form()] | tuple()) -> boolean().
form_has_type_var({var, _, V}) when V !== '_' -> true;
form_has_type_var([H | T]) -> form_has_type_var(H) orelse form_has_type_var(T);
form_has_type_var(T) when is_tuple(T) -> form_has_type_var(tuple_to_list(T));
form_has_type_var(_) -> false.

-spec match_arg_vars([form()], [t()], context(), #{atom() => {strict | loose, t()}}) -> #{atom() => {strict | loose, t()}}.
match_arg_vars([], [], _C, Bound) -> Bound;
match_arg_vars([AF | AFs], [AT | ATs], C, Bound) ->
    Bound1 = match_form_vars(AF, AT, C, false, Bound),
    match_arg_vars(AFs, ATs, C, Bound1);
match_arg_vars(_, _, _C, Bound) -> Bound.

-spec match_form_vars(form(), t(), context(), boolean(), #{atom() => {strict | loose, t()}}) -> #{atom() => {strict | loose, t()}}.
match_form_vars(_, T, #{depth := D}, _InStruct, Bound) when D < 1; T === ?NONE -> Bound;
match_form_vars({ann_type, _, [_, Inner]}, T, C, InStruct, Bound) -> match_form_vars(Inner, T, C, InStruct, Bound);
match_form_vars({paren_type, _, [Inner]}, T, C, InStruct, Bound) -> match_form_vars(Inner, T, C, InStruct, Bound);
match_form_vars({var, _, '_'}, _T, _C, _InStruct, Bound) -> Bound;
match_form_vars({var, _, V}, T, _C, InStruct, Bound) ->
    case maps:find(V, Bound) of
        {ok, {strict, _}} -> Bound;
        {ok, {loose, OldT}} ->
            InStruct ? Bound#{V => {strict, T}} : Bound#{V => {loose, erl_types:t_sup(OldT, T)}};
        error ->
            Bound#{V => {InStruct ? strict : loose, T}}
    end;
match_form_vars({type, _, union, Ts}, T, C, InStruct, Bound) ->
    lists:foldl(fun(Sub, Acc) -> match_form_vars(Sub, T, C, InStruct, Acc) end, Bound, Ts);
match_form_vars({type, _, list, [ElemForm]}, T, C, _InStruct, Bound) ->
    case erl_types:t_is_list(T) of
        true -> match_form_vars(ElemForm, erl_types:t_list_elements(T), C#{depth := C.depth - 1}, true, Bound);
        false -> Bound
    end;
match_form_vars({type, _, map, Fields}, T, C, _InStruct, Bound) when is_list(Fields) ->
    case erl_types:t_is_map(T) of
        false -> Bound;
        true ->
            lists:foldl(fun
                ({type, _, _, [KForm, VForm]}, Acc) ->
                    KType = type(KForm, C),
                    case erl_types:t_is_singleton(KType) of
                        true ->
                            case erl_types:t_map_get(KType, T) of
                                ?NONE -> Acc;
                                VT -> match_form_vars(VForm, VT, C#{depth := C.depth - 1}, true, Acc)
                            end;
                        false -> Acc
                    end;
                (_, Acc) -> Acc
            end, Bound, Fields)
    end;
match_form_vars({type, _, Name, Args}, T, #{module := M} = C, _InStruct, Bound) when is_list(Args), Args !== [] ->
    match_named_vars(M, Name, Args, T, C, Bound);
match_form_vars({user_type, _, Name, Args}, T, #{module := M} = C, _InStruct, Bound) when is_list(Args), Args !== [] ->
    match_named_vars(M, Name, Args, T, C, Bound);
match_form_vars({remote_type, _, [{atom, _, TM}, {atom, _, Name}, Args]}, T, C, _InStruct, Bound) when is_list(Args), Args !== [] ->
    match_named_vars(TM, Name, Args, T, C, Bound);
match_form_vars(_, _, _, _, Bound) -> Bound.

-spec match_named_vars(module(), atom(), [form()], t(), context(), #{atom() => {strict | loose, t()}}) -> #{atom() => {strict | loose, t()}}.
match_named_vars(TM, Name, Args, T, #{depth := D} = C, Bound) when D > 0 ->
    Key = {Name, length(Args)},
    case info(TM) of
        #{types := #{Key := {ParamVars, BodyForm}}} ->
            Subst = maps:from_list(lists:zip(ParamVars, Args)),
            BodySub = subst_type_vars(BodyForm, Subst),
            match_form_vars(BodySub, T, C#{module => TM, depth := D - 1}, true, Bound);
        _ -> Bound
    end;
match_named_vars(_, _, _, _, _, Bound) -> Bound.

-spec subst_type_vars(form() | [form()] | tuple(), #{atom() => form()}) -> form() | [form()] | tuple().
subst_type_vars({var, _, V} = Orig, Subst) -> maps:get(V, Subst, Orig);
subst_type_vars([H | T], Subst) -> [subst_type_vars(H, Subst) | subst_type_vars(T, Subst)];
subst_type_vars(Tuple, Subst) when is_tuple(Tuple) ->
    list_to_tuple([subst_type_vars(E, Subst) || E <- tuple_to_list(Tuple)]);
subst_type_vars(Other, _Subst) -> Other.

-spec record_fields(atom()) -> [{atom(), t()}] | none.
record_fields(Name) ->
    case info(get(types_module)) of
        #{records := #{Name := Fields}} -> declared(Name, Fields, #{module => get(types_module), vars => #{}, depth => 5});
        _ -> none
    end.

-spec declared(atom(), [form()], context()) -> [{atom(), t()}].
declared(Name, Fields, #{module := M, depth := D} = C) ->
    case get({types_record, M, Name, D}) of
        undefined ->
            Ts = [case F of
                {typed_record_field, F1, T} -> {field_name(F1), fit(type(T, C), 6)};
                _ -> {field_name(F), ?ANY}
            end || F <- Fields],
            put({types_record, M, Name, D}, Ts),
            Ts;
        Ts -> Ts
    end.

-spec field_name(form()) -> atom().
field_name(F) -> element(3, element(3, F)).

%% A type as written, into one of erl_types. What is not known, or too deep, is any().
-spec type(form(), context()) -> t().
type({ann_type, _, [_, T]}, C) -> type(T, C);
type({paren_type, _, [T]}, C) -> type(T, C);
type({atom, _, A}, _) -> erl_types:t_atom(A);
type({char, _, I}, _) -> erl_types:t_integer(I);
type({integer, _, I}, _) -> erl_types:t_integer(I);
type({op, _, _, _} = E, _) -> constant(E);
type({op, _, _, _, _} = E, _) -> constant(E);
type({var, _, V}, #{vars := Vars} = C) ->
    case Vars of
        #{V := {form, T}} -> type(T, C#{vars := Vars.remove(V)});
        #{V := {type, T}} -> T;
        _ -> ?ANY
    end;
type({type, _, union, Ts}, C) -> erl_types:t_sup([type(T, C) || T <- Ts]);
type({type, _, tuple, any}, _) -> erl_types:t_tuple();
type({type, _, tuple, Ts}, C) -> erl_types:t_tuple([type(T, C) || T <- Ts]);
type({type, _, record, [{atom, _, Name} | Given]}, #{module := M, depth := D} = C) ->
    case D > 0 andalso info(M) of
        #{records := #{Name := Fields}} ->
            Own = #{F => type(T, C) || {type, _, field_type, [{atom, _, F}, T]} <- Given},
            erl_types:t_tuple([erl_types:t_atom(Name) | [maps:get(F, Own, T) || {F, T} <- declared(Name, Fields, C#{vars := #{}, depth := D - 1})]]);
        _ -> ?ANY
    end;
type({type, _, map, any}, _) -> erl_types:t_map();
type({type, _, map, Fields}, C) ->
    Pairs = [{case Kind of map_field_exact -> mandatory; _ -> optional end, type(K, C), type(V, C)} || {type, _, Kind, [K, V]} <- Fields],
    %% In #{args := A, atom() => B} the value of args is A: B is of the other keys.
    {Own, Others} = lists:partition(({_, K, _}) -> erl_types:t_is_singleton(K), Pairs),
    erl_types:t_map(lists:ukeysort(1, [{K, Kind, V} || {Kind, K, V} <- Own]), erl_types:t_sup([K || {_, K, _} <- Others]), erl_types:t_sup([V || {_, _, V} <- Others]));
type({type, _, F, []}, _) when F in ['fun', function] -> erl_types:t_fun();
type({type, _, 'fun', [{type, _, any}, R]}, C) -> erl_types:t_fun(type(R, C));
type({type, _, 'fun', [{type, _, product, As}, R]}, C) -> erl_types:t_fun([type(A, C) || A <- As], type(R, C));
type({type, _, binary, [B, U]}, _) -> erl_types:t_bitstr(number(U), number(B));
type({type, _, range, [A, B]}, _) -> erl_types:t_from_range(number(A), number(B));
%% A module may have its own port() or timeout(), and the one of Erlang is not seen there. The module erlang declares all
%% of them, only for the documentation.
type({type, _, Name, Args}, #{module := M} = C) ->
    Types = [type(A, C) || A <- Args],
    Key = {Name, length(Args)},
    case M !== erlang andalso info(M) of
        #{types := #{Key := _}} -> named(M, Name, Types, C);
        _ -> builtin(Name, Types)
    end;
type({user_type, _, Name, Args}, #{module := M} = C) -> named(M, Name, [type(A, C) || A <- Args], C);
type({remote_type, _, [{atom, _, M}, {atom, _, Name}, Args]}, C) -> named(M, Name, [type(A, C) || A <- Args], C);
type(_, _) -> ?ANY.

-spec number(form()) -> integer().
number(E) -> {integer, _, N} = erl_eval:partial_eval(E), N.
-spec constant(form()) -> t().
constant(E) -> erl_types:t_integer(number(E)).

-spec named(module(), atom(), [t()], context()) -> t().
named(M, Name, Args, #{depth := D}) ->
    Key = {types_named, M, Name, Args, D},
    case get(Key) of
        undefined ->
            Arity = length(Args),
            T = case D > 0 andalso info(M) of
                #{types := #{{Name, Arity} := {Vars, Form}}} ->
                    Bound = Vars.zip([{type, A} || A <- Args]).to_map(),
                    fit(type(Form, #{module => M, vars => Bound, depth => D - 1}), 6);
                _ -> ?ANY
            end,
            put(Key, T),
            T;
        T -> T
    end.

%% A type that contains itself in many places, as that of a syntax tree, grows by all of them at each level: it keeps
%% the levels that fit in LIMIT words. Every part of T went through here before, and so T is never huge.
-spec fit(t(), Levels :: pos_integer()) -> t().
fit(T, Levels) ->
    T1 = erl_types:t_limit(T, Levels),
    Levels > 1 andalso erts_debug:flat_size(T1) > ?TYPE_LIMIT ? fit(T1, Levels - 1) : T1.

-spec builtin(atom(), [t()]) -> t().
builtin(list, [T]) -> erl_types:t_list(T);
builtin(nonempty_list, [T]) -> erl_types:t_nonempty_list(T);
builtin(maybe_improper_list, [_, _]) -> erl_types:t_maybe_improper_list();
builtin(Name, [_, _]) when Name in [nonempty_maybe_improper_list, nonempty_improper_list] -> erl_types:t_cons();
builtin(Name, []) ->
    case Name of
        none -> ?NONE;
        no_return -> ?NONE;
        atom -> erl_types:t_atom();
        binary -> erl_types:t_binary();
        nonempty_binary -> erl_types:t_bitstr(8, 8);
        bitstring -> erl_types:t_bitstr();
        nonempty_bitstring -> erl_types:t_bitstr(1, 1);
        boolean -> erl_types:t_boolean();
        byte -> erl_types:t_byte();
        char -> erl_types:t_char();
        float -> erl_types:t_float();
        function -> erl_types:t_fun();
        identifier -> erl_types:t_identifier();
        integer -> erl_types:t_integer();
        iodata -> erl_types:t_iodata();
        iolist -> erl_types:t_iolist();
        list -> erl_types:t_list();
        map -> erl_types:t_map();
        maybe_improper_list -> erl_types:t_maybe_improper_list();
        mfa -> erl_types:t_mfa();
        module -> erl_types:t_atom();
        neg_integer -> erl_types:t_neg_integer();
        nil -> erl_types:t_nil();
        node -> erl_types:t_atom();
        non_neg_integer -> erl_types:t_non_neg_integer();
        nonempty_list -> erl_types:t_nonempty_list();
        nonempty_string -> erl_types:t_nonempty_string();
        number -> erl_types:t_number();
        pid -> erl_types:t_pid();
        port -> erl_types:t_port();
        pos_integer -> erl_types:t_pos_integer();
        reference -> erl_types:t_reference();
        string -> erl_types:t_string();
        timeout -> erl_types:t_timeout();
        tuple -> erl_types:t_tuple();
        arity -> erl_types:t_byte();
        _ -> ?ANY
    end;
builtin(_, _) -> ?ANY.

%% A part of a binary: what it accepts (any), or what it gives in a pattern (value).
-spec segment_type(default | [atom() | {unit, pos_integer()}], any | value) -> t().
segment_type(Types, Use) ->
    Has = fun(Names) -> is_list(Types) andalso Names.any(N -> N in Types) end,
    case {Has([binary, bytes]), Has([bitstring, bits]), Has([float]), Has([signed])} of
        {true, _, _, _} -> erl_types:t_bitstr();
        {_, true, _, _} -> erl_types:t_bitstr();
        {_, _, true, _} when Use === any -> erl_types:t_number();
        {_, _, true, _} -> erl_types:t_float();
        {_, _, _, false} when Use === value -> erl_types:t_non_neg_integer();
        _ -> erl_types:t_integer()
    end.

%% -------------------------------------------------------------------
%% Slow Constructions
%%
%% What makes a loop cost the square of its size. Only the shape of the
%% program is seen, and a warning needs all of it: the loop (a function that
%% ends by calling itself, the fun of a fold, a comprehension) and the
%% expression that goes through everything again in each turn. Works without Dialyzer: nothing here uses erl_types.
%% -------------------------------------------------------------------

-define(FOLDS, [{lists, foldl}, {lists, foldr}, {maps, fold}, {dict, fold}, {sets, fold}, {ordsets, fold}, {gb_sets, fold},
    {ets, foldl}, {ets, foldr}, {array, foldl}, {array, foldr}, {queue, fold}]).
-define(LOOPS, [{lists, Fn} || Fn <- [map, foreach, filter, filtermap, flatmap, any, all, partition, mapfoldl, mapfoldr, foldl, foldr]]
    ++ [{maps, Fn} || Fn <- [map, filter, filtermap, foreach, fold]]).

-spec slow_function(fa(), [form()]) -> ok.
slow_function({F, A}, Clauses) ->
    put(types_function, {F, A}), put(types_silent, false),
    slow_loop({atom, F}, A, Clauses),
    slow_inside(Clauses).

%% List.fold(0, F) of a .ks as the lists:foldl(F, 0, List) that it is. Not .size(), that for a map or a binary costs nothing.
-spec without_methods(T) -> T.
without_methods({call, L, {atom, L1, F}, [Value | Args]}) ->
    Lists = fun(Name, As) -> {call, L, {remote, L1, {atom, L1, lists}, {atom, L1, Name}}, without_methods(As)} end,
    case {F, Args} of
        {'.fold', [Start, Fun]} -> Lists(foldl, [Fun, Start, Value]);
        {'.append', [_]} -> Lists(append, [Value | Args]);
        {'.last', []} -> Lists(last, [Value]);
        {'.nth', [N]} -> Lists(nth, [N, Value]);
        {_, [Fun]} when F in ['.map', '.filter', '.foreach', '.flatmap', '.any', '.all', '.partition'] -> Lists(list_to_atom(tl(atom_to_list(F))), [Fun, Value]);
        _ -> {call, L, {atom, L1, F}, without_methods([Value | Args])}
    end;
without_methods([H | T]) -> [without_methods(H) | without_methods(T)];
without_methods(T) when is_tuple(T) -> list_to_tuple(without_methods(tuple_to_list(T)));
without_methods(T) -> T.

%% The loops inside the function: funs and comprehensions.
-spec slow_inside(form() | [form()] | tuple()) -> ok.
slow_inside({named_fun, _, Name, [{clause, _, Ps, _, _} | _] = Cs}) ->
    slow_loop({var, Name}, length(Ps), Cs),
    slow_inside(Cs);
slow_inside({call, _, {remote, _, {atom, _, M}, {atom, _, F}}, [{'fun', _, {clauses, Cs}} | Args]} = Call) ->
    %% A list written in the program is short.
    Short = Args !== [] andalso written(lists:last(Args)),
    [slow_fold(C) || not Short, lists:member({M, F}, ?FOLDS), C <- Cs],
    [slow_outer(Cs) || not Short, lists:member({M, F}, ?LOOPS)],
    slow_inside(tuple_to_list(Call));
slow_inside({C, _, Template, [First | Qs]} = E) when C in [lc, bc, mc] ->
    %% What the first generator goes through is computed only once.
    case First of
        {_, _, Pattern, From} -> [slow_outer([{match, 0, Pattern, {nil, 0}}, Template | Qs]) || not written(From)];
        _ -> ok
    end,
    slow_inside(tuple_to_list(E));
slow_inside([H | T]) -> slow_inside(H), slow_inside(T);
slow_inside(T) when is_tuple(T) -> slow_inside(tuple_to_list(T));
slow_inside(_) -> ok.

-spec written(form()) -> boolean().
written({nil, _}) -> true;
written({cons, _, _, T}) -> written(T);
written({string, _, _}) -> true;
written(_) -> false.

%% The accumulator is the last argument in all of the folds.
-spec slow_fold(form()) -> [ok | tuple()].
slow_fold({clause, _, [], _, _}) -> [];
slow_fold({clause, _, Ps, _, Body}) ->
    P = lists:last(Ps),
    [grows(P, E, Seen, true, 3) || {E, Seen} <- tails(Body, [])].

%% What is repeated goes through a list that comes from outside, always the same.
-spec slow_outer([form()]) -> [ok | tuple() | [tuple()]].
slow_outer(Es) ->
    Inside = bound(Es, []),
    [report(L, {slow, Walk, V}) || {L, Walk, V} <- walks(Es, []), V not in Inside].

-spec slow_loop({atom | var, atom()}, arity(), [form()]) -> ok.
slow_loop(Name, Arity, Clauses) ->
    Loops = lists:append([[{Ps, Guards, E, Seen} || {E, Seen} <- tails(Body, [Gs])]
        || {clause, _, Ps, Gs, Body, Guards} <- with_guards(Clauses, [])]),
    lists:foreach(fun({Ps, Guards, E, Seen}) ->
        case self_call(E, Name, Arity) of
            {true, Args} ->
                %% A call that this clause does not take, as one that fills in a default, is no loop.
                case Ps.zip(Args).any(({P, Arg}) -> clash(P, resolve(Arg, Seen))) of
                    true -> ok;
                    false -> slow_turn(Ps, Args, Guards, Seen)
                end;
            false -> slow_result(E, Name, Arity, Ps, Seen)
        end
    end, Loops).

-spec slow_turn([form()], [form()], Guards :: [{[form()], [[form()]]}], seen()) -> [ok].
slow_turn(Ps, Args, Guards, Seen) ->
    Pairs = Ps.zip(Args),
    Walking = Pairs.any(({P, Arg}) -> advances(P, Arg)),
    %% An atom where the clause takes anything is another way to go on, and not one more turn.
    Changes = not Walking andalso Pairs.any(fun({{var, _, _}, {atom, _, _}}) -> true; (_) -> false end),
    [grows(P, Arg, Seen, Walking, 3) || not Changes, {P, Arg} <- Pairs],
    %% The lists that go on to the next turn, by position.
    Goes = [same_list(P, Arg) || {P, Arg} <- Pairs],
    %% Who waits for a message in each turn does not turn that often, and a call that does not advance may be the only one.
    [lists:foreach(fun({Ps1, Es}) ->
        Names = lists:append([list_names(P) || {P, true} <- Ps1.zip(Goes)]),
        [report(L, {slow, Walk, V}) || {L, Walk, V} <- walks(Es, []), V in Names]
    end, [{Ps, [Args | Seen]} | Guards]) || Walking, 'receive' not in Seen].

%% f([H | T]) -> f(T) ++ [H].
-spec slow_result(form(), {atom | var, atom()}, arity(), [form()], seen()) -> ok | boolean() | [ok].
slow_result(E, Name, Arity, Ps, Seen) ->
    maybe
        {L, Left, Right} ?= append_of(E),
        {true, Args} ?= self_call(resolve(Left, Seen), Name, Arity),
        true ?= Ps.zip(Args).any(({P, Arg}) -> advances(P, Arg)),
        false ?= calls_itself(Right, Name, Arity),
        report(L, {slow, result, get(types_function)})
    end.

-spec calls_itself(form() | [form()] | tuple(), {atom | var, atom()}, arity()) -> boolean().
calls_itself(E, Name, Arity) ->
    self_call(E, Name, Arity) !== false orelse case E of
        [H | T] -> calls_itself(H, Name, Arity) orelse calls_itself(T, Name, Arity);
        _ when is_tuple(E) -> calls_itself(tuple_to_list(E), Name, Arity);
        _ -> false
    end.

-spec self_call(form() | tuple(), {atom | var, atom()}, arity()) -> {true, [form()]} | false.
self_call({call, _, {Kind, _, Name}, Args}, {Kind, Name}, Arity) when length(Args) === Arity -> {true, Args};
self_call(_, _, _) -> false.

%% Each clause with the guards that were tried before it, each with its arguments.
-spec with_guards([form()], [{[form()], [[form()]]}]) -> [{clause, erl_anno:anno(), [form()], [[form()]], [form()], [{[form()], [[form()]]}]}].
with_guards([{clause, L, Ps, Gs, Body} | Cs], Before) ->
    Tried = [G || {Ps1, _} = G <- Before, not Ps1.zip(Ps).any(({P1, P}) -> clash(P1, P))],
    [{clause, L, Ps, Gs, Body, Tried} | with_guards(Cs, [{Ps, Gs} | Before])];
with_guards([], _) -> [].

%% The expressions that can be the last one, each with what is evaluated before it.
-spec tails([form()], seen()) -> [{form(), seen()}].
tails([E], Seen) -> tail(E, Seen);
tails([E | Es], Seen) -> tails(Es, [E | Seen]);
tails([], _) -> [].

-spec tail(form(), seen()) -> [{form(), seen()}].
tail({'case', _, E, Cs}, Seen) -> tail_clauses(Cs, [E | Seen]);
tail({'if', _, Cs}, Seen) -> tail_clauses(Cs, Seen);
tail({block, _, Es}, Seen) -> tails(Es, Seen);
tail({'receive', _, Cs}, Seen) -> tail_clauses(Cs, ['receive' | Seen]);
tail({'receive', _, Cs, _, After}, Seen) -> tail_clauses(Cs, ['receive' | Seen]) ++ tails(After, ['receive' | Seen]);
tail({'try', _, Es, Cs, Catches, _}, Seen) -> tail_clauses(Cs, lists:reverse(Es, Seen)) ++ tail_clauses(Catches, Seen);
tail({op, _, Op, A, B}, Seen) when Op in ['andalso', 'orelse'] -> tail(B, [A | Seen]);
tail(E, Seen) -> [{E, Seen}].

-spec tail_clauses([form()], seen()) -> [{form(), seen()}].
tail_clauses(Cs, Seen) -> lists:append([tails(Body, [Gs | Seen]) || {clause, _, _, Gs, Body} <- Cs]).

%% A variable is what was matched with it.
-spec resolve(form(), seen()) -> form().
resolve({var, _, V} = E, Seen) ->
    case Seen.partition(fun({match, _, {var, _, V1}, _}) -> V1 === V; (_) -> false end) of
        {[{match, _, _, X} | _], Others} -> resolve(X, Others);
        {[], _} -> E
    end;
resolve(E, _) -> E.

%% Warns when the next value of an accumulator copies the one it has. Walking: the loop goes through something. Without
%% that, what is added has to come from outside, and a binary may be the digits of a number.
-spec grows(form(), form(), seen(), Walking :: boolean(), Depth :: non_neg_integer()) -> ok | boolean() | [ok].
grows(_, _, _, _, 0) -> ok;
grows({tuple, _, Ps}, {tuple, _, Es}, Seen, Walking, Depth) when length(Ps) === length(Es) ->
    [grows(P, E, Seen, Walking, Depth) || {P, E} <- Ps.zip(Es)];
grows(P, E, Seen, Walking, Depth) ->
    case {resolve(E, Seen), whole_names(P)} of
        {{tuple, _, _} = T, _} when element(1, P) === tuple -> grows(P, T, Seen, Walking, Depth - 1);
        {_, []} -> ok;
        {{Kind, _, _, _} = C, _} when Kind === 'case' -> [grows(P, E1, Seen1, Walking, Depth - 1) || {E1, Seen1} <- tail(C, Seen)];
        {{'if', _, _} = C, _} -> [grows(P, E1, Seen1, Walking, Depth - 1) || {E1, Seen1} <- tail(C, Seen)];
        {{bin, L, [_ | Parts]}, Names} when Walking, Parts !== [] ->
            case lists:last(Parts) of
                {bin_element, _, {var, _, V}, default, [Type | _]} when Type in [binary, bytes, bitstring, bits] ->
                    [report(L, {slow, prepend, V}) || V in Names];
                _ -> ok
            end;
        {X, Names} ->
            case append_of(X) of
                {L, Left, Right} ->
                    [report(L, {slow, append, V}) || Walking orelse bound([{match, 0, Right, 0}], []) !== [] orelse calls(Right),
                        V <- [leftmost(Left, Seen)], V in Names];
                false -> ok
            end
    end.

-spec leftmost(form(), seen()) -> atom().
leftmost(E, Seen) ->
    case resolve(E, Seen) of
        {var, _, V} -> V;
        X -> case append_of(X) of {_, Left, _} -> leftmost(Left, Seen); false -> none end
    end.

-spec append_of(form()) -> {erl_anno:anno(), form(), form()} | false.
append_of({op, L, '++', A, B}) -> {L, A, B};
append_of({call, L, {remote, _, {atom, _, lists}, {atom, _, append}}, [A, B]}) -> {L, A, B};
append_of({call, L, {remote, _, {atom, _, lists}, {atom, _, append}}, [{cons, _, A, B}]}) -> {L, A, B};
append_of(_) -> false.

-spec calls(form() | [form()] | tuple()) -> boolean().
calls({call, _, _, _}) -> true;
calls([H | T]) -> calls(H) orelse calls(T);
calls(T) when is_tuple(T) -> calls(tuple_to_list(T));
calls(_) -> false.

%% The calls that go through a list held by a variable.
-spec walks(form() | [form()] | tuple(), [{erl_anno:anno(), length | last | nth, atom()}]) -> [{erl_anno:anno(), length | last | nth, atom()}].
walks({call, L, F, Args} = Call, Acc) ->
    Acc1 = case {F, Args} of
        {{atom, _, length}, [{var, _, V}]} ->
            is_map_key({length, 1}, get(types_functions)) ? Acc : [{L, length, V} | Acc];
        {{remote, _, {atom, _, erlang}, {atom, _, length}}, [{var, _, V}]} -> [{L, length, V} | Acc];
        {{remote, _, {atom, _, lists}, {atom, _, last}}, [{var, _, V}]} -> [{L, last, V} | Acc];
        {{remote, _, {atom, _, lists}, {atom, _, nth}}, [N, {var, _, V}]} when element(1, N) !== integer -> [{L, nth, V} | Acc];
        _ -> Acc
    end,
    walks(tuple_to_list(Call), Acc1);
walks([H | T], Acc) -> walks(T, walks(H, Acc));
walks(T, Acc) when is_tuple(T) -> walks(tuple_to_list(T), Acc);
walks(_, Acc) -> Acc.

%% The variables of all patterns.
-spec bound(form() | [form()] | tuple(), [atom()]) -> [atom()].
bound({match, _, P, E}, Acc) -> bound(E, variables(P, Acc));
bound({clause, _, Ps, Gs, Body}, Acc) -> bound([Gs, Body], variables(Ps, Acc));
bound({G, _, P, E}, Acc) when G in [generate, b_generate, m_generate, generate_strict, b_generate_strict, m_generate_strict] -> bound(E, variables(P, Acc));
bound([H | T], Acc) -> bound(T, bound(H, Acc));
bound(T, Acc) when is_tuple(T) -> bound(tuple_to_list(T), Acc);
bound(_, Acc) -> Acc.

-spec variables(form() | [form()] | tuple(), [atom()]) -> [atom()].
variables({var, _, V}, Acc) -> [V | Acc];
variables([H | T], Acc) -> variables(T, variables(H, Acc));
variables(T, Acc) when is_tuple(T) -> variables(tuple_to_list(T), Acc);
variables(_, Acc) -> Acc.

%% The names that a pattern gives to all of the value, and those of the list or of what follows its first elements.
-spec whole_names(form()) -> [atom()].
whole_names({var, _, '_'}) -> [];
whole_names({var, _, V}) -> [V];
whole_names({match, _, A, B}) -> whole_names(A) ++ whole_names(B);
whole_names(_) -> [].

-spec list_names(form()) -> [atom()].
list_names({match, _, A, B}) -> list_names(A) ++ list_names(B);
list_names({cons, _, _, T}) -> list_names(T);
list_names(P) -> whole_names(P).

-spec same_list(form(), form()) -> boolean().
same_list(P, {cons, _, _, T}) -> same_list(P, T);
same_list(P, {var, _, V}) -> V in list_names(P);
same_list(_, _) -> false.

%% The argument is what follows the first elements of the list or of the binary, or a counter.
-spec advances(form(), form()) -> boolean().
advances(P, {var, _, V}) -> V in rest_names(P);
advances(P, {op, _, Op, {var, _, V}, {integer, _, _}}) when Op in ['+', '-'] -> V in whole_names(P);
advances(P, {call, _, {atom, _, tl}, [{var, _, V}]}) -> V in whole_names(P);
advances(_, _) -> false.

-spec rest_names(form()) -> [atom()].
rest_names({match, _, A, B}) -> rest_names(A) ++ rest_names(B);
rest_names({cons, _, _, T}) -> list_names(T);
rest_names({bin, _, [_, _ | _] = Es}) -> case lists:last(Es) of {bin_element, _, E, _, _} -> whole_names(E); _ -> [] end;
rest_names(_) -> [].

%% Whether the two, patterns or expressions, certainly have different values.
-spec clash(form(), form()) -> boolean().
clash({match, _, A, B}, E) -> clash(A, E) orelse clash(B, E);
clash(P, {match, _, A, B}) -> clash(P, A) orelse clash(P, B);
clash(A, B) ->
    case {shape(A), shape(B)} of
        {any, _} -> false;
        {_, any} -> false;
        {{integer, I}, {integer, any}} when I < 0 -> true;
        {{K, any}, {K, _}} -> false;
        {{K, _}, {K, any}} -> false;
        {S, S1} -> S !== S1
    end.

-spec shape(form()) -> any | binary | cons | map | nil | {atom, atom()} | {integer, any | integer()} | {tuple, arity()}.
shape({atom, _, A}) -> {atom, A};
shape({integer, _, I}) -> {integer, I};
shape({op, _, '-', {integer, _, I}}) -> {integer, -I};
shape({call, _, {atom, _, length}, [_]}) -> {integer, any};
shape({nil, _}) -> nil;
shape({string, _, []}) -> nil;
shape({string, _, _}) -> cons;
shape({cons, _, _, _}) -> cons;
shape({tuple, _, Es}) -> {tuple, length(Es)};
shape({bin, _, _}) -> binary;
shape({map, _, _}) -> map;
shape(_) -> any.
