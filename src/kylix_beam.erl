%%%-------------------------------------------------------------------
%%% Kylix Compiler - File 3 of 3: Back-End (BEAM Codegen, IFF Assembler, CLI)
%%% Emits deterministic Erlang/OTP 29 .beam bytecode directly.
%%%-------------------------------------------------------------------
-module(kylix_beam).
-export([compile_file/1, compile_file/2, compile_string/3, compile_forms/2,
         erl_file/2, erl_forms/2, format_error/1, emit/2, main/1]).

%% ===================================================================
%% Public Driver API & CLI
%% ===================================================================

compile_file(File) ->
    compile_file(File, []).

compile_file(File, Opts) ->
    FilePath = resolve_erl_file(File),
    case kylix_front:parse_file(FilePath, Opts) of
        {ok, ModAST} -> compile_ast(ModAST, Opts);
        Err -> Err
    end.

compile_string(Src, File, Opts) ->
    case kylix_front:parse_string(Src, File, Opts) of
        {ok, ModAST} -> compile_ast(ModAST, Opts);
        Err -> Err
    end.

compile_forms(AbsForms, Opts) ->
    case kylix_front:parse_abs_forms(AbsForms, Opts) of
        {ok, ModAST} -> compile_ast(ModAST, Opts);
        Err -> Err
    end.

%% Standard OTP compile:file/2 & compile:forms/2 compatible return values (for rebar3 / erlc / qlc)
erl_file(File, Opts0) ->
    Opts = normalize_opts(Opts0),
    FilePath = resolve_erl_file(File),
    Res = compile_file(FilePath, Opts),
    format_compile_res(Res, FilePath, Opts).

erl_forms(AbsForms, Opts0) ->
    Opts = normalize_opts(Opts0),
    Res = compile_forms(AbsForms, Opts),
    format_compile_res(Res, "nofile", Opts).

format_error(Reason) ->
    io_lib:format("~p", [Reason]).

resolve_erl_file(File) when is_atom(File) ->
    resolve_erl_file(atom_to_list(File));
resolve_erl_file(File) when is_list(File) ->
    case filelib:is_regular(File) of
        true -> File;
        false ->
            WithExt = File ++ ".erl",
            case filelib:is_regular(WithExt) of
                true -> WithExt;
                false -> File
            end
    end.

normalize_opts(Opts) when is_list(Opts) -> Opts;
normalize_opts(Opt) -> [Opt].

format_compile_res({ok, Mod}, _File, Opts) ->
    case want_warnings(Opts) of
        true -> {ok, Mod, []};
        false -> {ok, Mod}
    end;
format_compile_res({ok, Mod, Bin}, _File, Opts) ->
    case want_warnings(Opts) of
        true -> {ok, Mod, Bin, []};
        false -> {ok, Mod, Bin}
    end;
format_compile_res({error, Reason}, File, Opts) ->
    case lists:member(report, Opts) orelse lists:member(report_errors, Opts) of
        true -> io:format("~s: kylix error: ~p~n", [File, Reason]);
        false -> ok
    end,
    case lists:member(return, Opts) orelse lists:member(return_errors, Opts) of
        true -> {error, [{File, [{1, kylix_beam, Reason}]}], []};
        false -> error
    end.

want_warnings(Opts) ->
    lists:member(return, Opts) orelse lists:member(return_warnings, Opts).

compile_ast(ModAST, Opts) ->
    case kylix_mid:lower(ModAST, Opts) of
        {ok, IRMod} ->
            Mod = maps:get(module, IRMod),
            case lists:member(strong_validation, Opts) of
                true -> {ok, Mod};
                false ->
                    case emit(IRMod, Opts) of
                        {ok, BeamBin} ->
                            case lists:member(binary, Opts) of
                                true -> {ok, Mod, BeamBin};
                                false ->
                                    OutDir = proplists:get_value(outdir, Opts, "."),
                                    OutFile = filename:join(OutDir, atom_to_list(Mod) ++ ".beam"),
                                    ok = filelib:ensure_dir(OutFile),
                                    case file:write_file(OutFile, BeamBin) of
                                        ok -> {ok, Mod};
                                        {error, R} -> {error, {write_beam, OutFile, R}}
                                    end
                            end;
                        Err -> Err
                    end
            end;
        Err -> Err
    end.

main(["--version"]) ->
    io:format("Kylix 1.0.0 (Erlang/OTP ~s compatible)~n", [erlang:system_info(otp_release)]);
main(["-v"]) ->
    io:format("Kylix 1.0.0 (Erlang/OTP ~s compatible)~n", [erlang:system_info(otp_release)]);
main(Args) ->
    {Opts, Files} = parse_cli_args(Args, [], []),
    Results = [compile_file(F, Opts) || F <- Files],
    case [E || {error, _} = E <- Results] of
        [] -> ok;
        Errs ->
            lists:foreach(fun(E) -> io:format(standard_error, "kylix error: ~p~n", [E]) end, Errs),
            halt(1)
    end.

parse_cli_args([], Opts, Files) -> {lists:reverse(Opts), lists:reverse(Files)};
parse_cli_args(["-o", Dir | T], Opts, Files) -> parse_cli_args(T, [{outdir, Dir} | Opts], Files);
parse_cli_args(["-I", Dir | T], Opts, Files) -> parse_cli_args(T, [{i, Dir} | Opts], Files);
parse_cli_args(["-D" ++ Def | T], Opts, Files) ->
    Opt = case string:split(Def, "=") of
        [K, V] -> {d, list_to_atom(K), V};
        [K] -> {d, list_to_atom(K)}
    end,
    parse_cli_args(T, [Opt | Opts], Files);
parse_cli_args([File | T], Opts, Files) -> parse_cli_args(T, Opts, [File | Files]).

%% ===================================================================
%% 1. IR -> BEAM Assembly Code Generator
%% ===================================================================

emit(IRMod, Opts) ->
    Mod = maps:get(module, IRMod),
    File = maps:get(file, IRMod),
    Fns = maps:get(functions, IRMod),
    Exports = maps:get(exports, IRMod),
    Attrs = maps:get(attrs, IRMod),
    NativeRecs = maps:get(native_records, IRMod),
    OnLoad = maps:get(on_load, IRMod),
    Nifs = maps:get(nifs, IRMod),

    %% Pre-assign fail and entry labels for all functions so local calls & funs can reference them
    {FuncLabels, NextLbl0} = lists:foldl(fun(#{name := N, arity := A}, {Map, L}) ->
        {Map#{{N, A} => {L, L + 1}}, L + 2}
    end, {#{}, 1}, Fns),

    {AsmFns, FinalLbl} = lists:mapfoldl(fun(Fn, Lbl0) ->
        gen_function(Fn, Mod, File, FuncLabels, OnLoad, Nifs, Lbl0)
    end, NextLbl0, Fns),

    BeamBin = assemble_module(Mod, File, Exports, Attrs, NativeRecs, AsmFns, FinalLbl, Opts),
    {ok, BeamBin}.

gen_function(#{name := Name, arity := Arity, line := Line, params := Params, body := Body},
             Mod, File, FuncLabels, OnLoad, Nifs, NextLbl0) ->
    {FailLbl, EntryLbl} = maps:get({Name, Arity}, FuncLabels),
    %% Map param VarIds to y(0)..y(Arity-1)
    {VarMap0, NextY0} = lists:foldl(fun(PId, {VM, Y}) ->
        {VM#{PId => Y}, Y + 1}
    end, {#{}, 0}, Params),
    St0 = #{
        mod => Mod,
        file => File,
        func_labels => FuncLabels,
        fail_lbl => FailLbl,
        arity => Arity,
        param_ys => [maps:get(P, VarMap0) || P <- Params],
        var_map => VarMap0,
        next_y => NextY0,
        max_y => NextY0,
        next_tmp => 0,
        max_tmp => 0,
        try_depth => 0,
        max_try => 0,
        next_lbl => NextLbl0,
        code => []
    },
    St1 = gen_expr(Body, true, St0),
    MaxVar = maps:get(max_y, St1),
    MaxTmp = maps:get(max_tmp, St1),
    MaxTry = maps:get(max_try, St1),
    FrameSize = MaxVar + MaxTmp + MaxTry,
    BodyCode0 = lists:reverse(maps:get(code, St1)),
    BodyCode = patch_frame(BodyCode0, FrameSize, MaxVar, MaxTmp, MaxTry),
    ParamMoves = [{move, {x, I}, {y, I}} || I <- lists:seq(0, Arity - 1)],
    InitY = case FrameSize > Arity of
        true -> [{init_yregs, {list, [{y, I} || I <- lists:seq(Arity, FrameSize - 1)]}}];
        false -> []
    end,
    OnLoadInstr = case OnLoad of
        {Name, 0} -> [on_load];
        _ -> []
    end,
    NifInstr = case lists:member({Name, Arity}, Nifs) of
        true -> [nif_start];
        false -> []
    end,
    Header = [
        {label, FailLbl},
        {line, line_loc(File, Line)},
        {func_info, {atom, Mod}, {atom, Name}, Arity},
        {label, EntryLbl}
    ] ++ OnLoadInstr ++ NifInstr ++ [
        {allocate, FrameSize, Arity}
    ] ++ ParamMoves ++ InitY,
    {{function, Name, Arity, EntryLbl, Header ++ BodyCode}, maps:get(next_lbl, St1)}.

patch_frame([], _F, _MV, _MTmp, _MTry) -> [];
patch_frame([deallocate_f | T], F, MV, MTmp, MTry) -> [{deallocate, F} | patch_frame(T, F, MV, MTmp, MTry)];
patch_frame([{call_last_f, A, Lbl} | T], F, MV, MTmp, MTry) -> [{call_last, A, Lbl, F} | patch_frame(T, F, MV, MTmp, MTry)];
patch_frame([{call_ext_last_f, A, MFA} | T], F, MV, MTmp, MTry) -> [{call_ext_last, A, MFA, F} | patch_frame(T, F, MV, MTmp, MTry)];
patch_frame([{apply_last_f, A} | T], F, MV, MTmp, MTry) -> [{apply_last, A, F} | patch_frame(T, F, MV, MTmp, MTry)];
patch_frame([I | T], F, MV, MTmp, MTry) -> [patch_reg(I, MV, MTmp, MTry) | patch_frame(T, F, MV, MTmp, MTry)].

patch_reg({y, {tmp_y, T}}, MV, _MTmp, _MTry) -> {y, MV + T};
patch_reg({try_y, D}, MV, MTmp, MTry) -> {y, MV + MTmp + MTry - 1 - D};
patch_reg({literal, _} = Lit, _MV, _MTmp, _MTry) -> Lit;
patch_reg(T, MV, MTmp, MTry) when is_tuple(T) ->
    list_to_tuple([patch_reg(E, MV, MTmp, MTry) || E <- tuple_to_list(T)]);
patch_reg(L, MV, MTmp, MTry) when is_list(L) ->
    [patch_reg(E, MV, MTmp, MTry) || E <- L];
patch_reg(X, _MV, _MTmp, _MTry) -> X.

push_try(St) ->
    D = maps:get(try_depth, St),
    ND = D + 1,
    MT = max(maps:get(max_try, St), ND),
    {{try_y, D}, St#{try_depth => ND, max_try => MT}}.

pop_try(St) ->
    St#{try_depth => maps:get(try_depth, St) - 1}.

line_loc(_File, 0) -> [];
line_loc(File, L) -> [{location, File, L}].

emit_i(Instr, St) ->
    St#{code => [Instr | maps:get(code, St)]}.

emit_is(Instrs, St) ->
    St#{code => lists:reverse(Instrs) ++ maps:get(code, St)}.

new_lbl(St) ->
    L = maps:get(next_lbl, St),
    {L, St#{next_lbl => L + 1}}.

alloc_y(St) ->
    T = maps:get(next_tmp, St),
    NT = T + 1,
    MT = max(maps:get(max_tmp, St), NT),
    {{tmp_y, T}, St#{next_tmp => NT, max_tmp => MT}}.

var_y(VarId, St) ->
    VM = maps:get(var_map, St),
    case maps:find(VarId, VM) of
        {ok, Y} -> {Y, St};
        error ->
            Y = maps:get(next_y, St),
            NY = Y + 1,
            MY = max(maps:get(max_y, St), NY),
            {Y, St#{var_map => VM#{VarId => Y}, next_y => NY, max_y => MY}}
    end.

lit_op([]) -> nil;
lit_op(A) when is_atom(A) -> {atom, A};
lit_op(N) when is_integer(N) -> {integer, N};
lit_op(F) when is_float(F) -> {float, F};
lit_op(Term) -> {literal, Term}.

finish_tail(true, St) -> emit_is([deallocate_f, return], St);
finish_tail(false, St) -> St.

%% ===================================================================
%% Expression Code Generation (Result always lands in {x, 0})
%% ===================================================================

gen_expr(Expr, IsTail, St0) ->
    BaseTmp = maps:get(next_tmp, St0),
    St1 = gen_expr_1(Expr, IsTail, St0),
    St1#{next_tmp => BaseTmp}.

gen_expr_1({lit, Val}, IsTail, St0) ->
    St1 = emit_i({move, lit_op(Val), {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr_1({var, Id}, IsTail, St0) ->
    {Y, St1} = var_y(Id, St0),
    St2 = emit_i({move, {y, Y}, {x, 0}}, St1),
    finish_tail(IsTail, St2);
gen_expr_1({assign, Id, Expr}, IsTail, St0) ->
    St1 = gen_expr(Expr, false, St0),
    {Y, St2} = var_y(Id, St1),
    St3 = emit_i({move, {x, 0}, {y, Y}}, St2),
    finish_tail(IsTail, St3);
gen_expr_1({seq, E1, E2}, IsTail, St0) ->
    St1 = gen_expr(E1, false, St0),
    gen_expr(E2, IsTail, St1);
gen_expr_1({bind, Id, E1, E2}, IsTail, St0) ->
    St1 = gen_expr(E1, false, St0),
    {Y, St2} = var_y(Id, St1),
    St3 = emit_i({move, {x, 0}, {y, Y}}, St2),
    gen_expr(E2, IsTail, St3);
gen_expr_1({match, L, Pat, Expr}, IsTail, St0) ->
    St1 = gen_expr(Expr, false, St0),
    {ValY, St2} = alloc_y(St1),
    St3 = emit_i({move, {x, 0}, {y, ValY}}, St2),
    {FailLbl, St4} = new_lbl(St3),
    {OkLbl, St5} = new_lbl(St4),
    St6 = gen_pat_match(Pat, ValY, FailLbl, St5),
    St7 = emit_is([
        {move, {y, ValY}, {x, 0}},
        {jump, {f, OkLbl}},
        {label, FailLbl},
        {line, line_loc(maps:get(file, St6), L)},
        {badmatch, {y, ValY}},
        {label, OkLbl}
    ], St6),
    finish_tail(IsTail, St7);
gen_expr_1({tuple, []}, IsTail, St0) ->
    St1 = emit_i({move, {literal, {}}, {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr_1({tuple, Es}, IsTail, St0) ->
    {Ys, St1} = eval_to_ys(Es, St0),
    N = length(Ys),
    St2 = emit_is([
        {test_heap, N + 1, 0},
        {put_tuple2, {x, 0}, {list, [{y, Y} || Y <- Ys]}}
    ], St1),
    finish_tail(IsTail, St2);
gen_expr_1({cons, H, T}, IsTail, St0) ->
    {HY, St1} = eval_to_y(H, St0),
    {TY, St2} = eval_to_y(T, St1),
    St3 = emit_is([
        {test_heap, 2, 0},
        {put_list, {y, HY}, {y, TY}, {x, 0}}
    ], St2),
    finish_tail(IsTail, St3);
gen_expr_1({map_new, _L, []}, IsTail, St0) ->
    St1 = emit_i({move, {literal, #{}}, {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr_1({map_new, _L, Fields}, IsTail, St0) ->
    {KVs, St1} = eval_map_kvs(Fields, St0),
    {MapY, St2} = alloc_y(St1),
    St3 = emit_i({move, {literal, #{}}, {y, MapY}}, St2),
    St4 = lists:foldl(fun({_, KY, VY}, S) ->
        emit_i({put_map_assoc, {f, 0}, {y, MapY}, {y, MapY}, 0, {list, [{y, KY}, {y, VY}]}}, S)
    end, St3, KVs),
    St5 = emit_i({move, {y, MapY}, {x, 0}}, St4),
    finish_tail(IsTail, St5);
gen_expr_1({map_put, L, Base, Fields}, IsTail, St0) ->
    {BaseY, St1} = eval_to_y(Base, St0),
    {KVs, St2} = eval_map_kvs(Fields, St1),
    {BadMapLbl, St3} = new_lbl(St2),
    {OkLbl, St4} = new_lbl(St3),
    St5 = emit_i({test, is_map, {f, BadMapLbl}, [{y, BaseY}]}, St4),
    St6 = lists:foldl(fun({Op, KY, VY}, S) ->
        Instr = case Op of
            assoc -> {put_map_assoc, {f, 0}, {y, BaseY}, {y, BaseY}, 0, {list, [{y, KY}, {y, VY}]}};
            exact -> {put_map_exact, {f, 0}, {y, BaseY}, {y, BaseY}, 0, {list, [{y, KY}, {y, VY}]}}
        end,
        emit_is([{line, line_loc(maps:get(file, S), L)}, Instr], S)
    end, St5, KVs),
    St7 = emit_is([
        {move, {y, BaseY}, {x, 0}},
        {jump, {f, OkLbl}},
        {label, BadMapLbl},
        {line, line_loc(maps:get(file, St6), L)},
        {test_heap, 3, 0},
        {put_tuple2, {x, 0}, {list, [{atom, badmap}, {y, BaseY}]}},
        {call_ext, 1, {extfunc, erlang, error, 1}},
        {label, OkLbl}
    ], St6),
    finish_tail(IsTail, St7);
gen_expr_1({bin_build, _L, []}, IsTail, St0) ->
    St1 = emit_i({move, {literal, <<>>}, {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr_1({bin_build, L, Segs}, IsTail, St0) ->
    {SegOps, St1} = eval_bin_build_segs(Segs, 1, St0, []),
    St2 = emit_is([
        {line, line_loc(maps:get(file, St1), L)},
        {bs_create_bin, {f, 0}, 0, 0, 1, {x, 0}, {list, SegOps}}
    ], St1),
    finish_tail(IsTail, St2);
%% OTP 29 Native Records
gen_expr_1({rec_new, L, Id, Fields}, IsTail, St0) ->
    {FVs, St1} = eval_rec_kvs(Fields, St0),
    Flat = lists:append([[{atom, F}, {y, VY}] || {F, VY} <- FVs]),
    St2 = emit_is([
        {line, line_loc(maps:get(file, St1), L)},
        {put_record, {f, 0}, rec_id_op(Id), nil, {x, 0}, 0, {list, Flat}}
    ], St1),
    finish_tail(IsTail, St2);
gen_expr_1({rec_upd, L, RecE, Id, Fields}, IsTail, St0) ->
    {RecY, St1} = eval_to_y(RecE, St0),
    {FVs, St2} = eval_rec_kvs(Fields, St1),
    Flat = lists:append([[{atom, F}, {y, VY}] || {F, VY} <- FVs]),
    St3 = emit_is([
        {line, line_loc(maps:get(file, St2), L)},
        {put_record, {f, 0}, rec_id_op(Id), {y, RecY}, {x, 0}, 0, {list, Flat}}
    ], St2),
    finish_tail(IsTail, St3);
gen_expr_1({rec_get, L, RecE, Id, Field}, IsTail, St0) ->
    {RecY, St1} = eval_to_y(RecE, St0),
    St2 = emit_is([
        {line, line_loc(maps:get(file, St1), L)},
        {get_record_field, {f, 0}, {y, RecY}, rec_id_op(Id), {atom, Field}, {x, 0}}
    ], St1),
    finish_tail(IsTail, St2);
%% Calls & Send
gen_expr_1({send, L, Dest, Msg}, IsTail, St0) ->
    {DY, St1} = eval_to_y(Dest, St0),
    {MY, St2} = eval_to_y(Msg, St1),
    St3 = emit_is([
        {move, {y, DY}, {x, 0}},
        {move, {y, MY}, {x, 1}},
        {line, line_loc(maps:get(file, St2), L)},
        send
    ], St2),
    finish_tail(IsTail, St3);
gen_expr_1({call_local, L, Name, Arity, Args}, IsTail, St0) ->
    {Ys, St1} = eval_to_ys(Args, St0),
    Moves = [{move, {y, Y}, {x, I}} || {I, Y} <- lists:zip(lists:seq(0, Arity - 1), Ys)],
    case maps:find({Name, Arity}, maps:get(func_labels, St1)) of
        {ok, {_, TargetLbl}} ->
            CallI = case IsTail of
                true -> [{call_last_f, Arity, {f, TargetLbl}}];
                false -> [{line, line_loc(maps:get(file, St1), L)}, {call, Arity, {f, TargetLbl}}]
            end,
            emit_is(Moves ++ CallI, St1);
        error ->
            %% Unresolved local call -> emit remote call to own module so undef is raised cleanly
            Mod = maps:get(mod, St1),
            CallI = case IsTail of
                true -> [{line, line_loc(maps:get(file, St1), L)}, {call_ext_last_f, Arity, {extfunc, Mod, Name, Arity}}];
                false -> [{line, line_loc(maps:get(file, St1), L)}, {call_ext, Arity, {extfunc, Mod, Name, Arity}}]
            end,
            emit_is(Moves ++ CallI, St1)
    end;
gen_expr_1({call_ext, L, M, F, Args}, IsTail, St0) ->
    Arity = length(Args),
    {Ys, St1} = eval_to_ys(Args, St0),
    Moves = [{move, {y, Y}, {x, I}} || {I, Y} <- lists:zip(lists:seq(0, Arity - 1), Ys)],
    CallI = case IsTail of
        true ->
            [{line, line_loc(maps:get(file, St1), L)},
             {call_ext_last_f, Arity, {extfunc, M, F, Arity}}];
        false ->
            [{line, line_loc(maps:get(file, St1), L)},
             {call_ext, Arity, {extfunc, M, F, Arity}}]
    end,
    emit_is(Moves ++ CallI, St1);
gen_expr_1({apply_dyn, L, ModE, FunE, Args}, IsTail, St0) ->
    Arity = length(Args),
    {MY, St1} = eval_to_y(ModE, St0),
    {FY, St2} = eval_to_y(FunE, St1),
    {ArgYs, St3} = eval_to_ys(Args, St2),
    Moves = [{move, {y, Y}, {x, I}} || {I, Y} <- lists:zip(lists:seq(0, Arity - 1), ArgYs)]
            ++ [{move, {y, MY}, {x, Arity}}, {move, {y, FY}, {x, Arity + 1}}],
    CallI = case IsTail of
        true -> [{line, line_loc(maps:get(file, St3), L)}, {apply_last_f, Arity}];
        false -> [{line, line_loc(maps:get(file, St3), L)}, {apply, Arity}]
    end,
    emit_is(Moves ++ CallI, St3);
gen_expr_1({call_fun, L, FunE, Args}, IsTail, St0) ->
    Arity = length(Args),
    {FY, St1} = eval_to_y(FunE, St0),
    {ArgYs, St2} = eval_to_ys(Args, St1),
    Moves = [{move, {y, Y}, {x, I}} || {I, Y} <- lists:zip(lists:seq(0, Arity - 1), ArgYs)]
            ++ [{move, {y, FY}, {x, Arity}}],
    St3 = emit_is(Moves ++ [
        {line, line_loc(maps:get(file, St2), L)},
        {call_fun, Arity}
    ], St2),
    finish_tail(IsTail, St3);
gen_expr_1({make_fun, _L, LiftName, Arity, FreeVarIds}, IsTail, St0) ->
    NumFree = length(FreeVarIds),
    {_, TargetLbl} = maps:get({LiftName, Arity + NumFree}, maps:get(func_labels, St0)),
    {FreeYs, St1} = lists:mapfoldl(fun(VId, S) -> var_y(VId, S) end, St0, FreeVarIds),
    St2 = emit_is([
        {test_heap, {alloc, [{words, NumFree}, {floats, 0}, {funs, 1}]}, 0},
        {make_fun3, {f, TargetLbl}, 0, 0, {x, 0}, {list, [{y, Y} || Y <- FreeYs]}}
    ], St1),
    finish_tail(IsTail, St2);
%% Generalized Case (function_clause, case_clause, if_clause, try_clause, else_clause)
gen_expr_1({case_e, L, Scrutinees, Clauses, FailKind}, IsTail, St0) ->
    {ScrutYs, St1} = eval_to_ys(Scrutinees, St0),
    {EndLbl, St2} = new_lbl(St1),
    St3 = gen_case_clauses(Clauses, ScrutYs, EndLbl, IsTail, St2),
    St4 = gen_case_fail(FailKind, L, ScrutYs, St3),
    case IsTail of
        true -> St4;
        false -> emit_i({label, EndLbl}, St4)
    end;
%% Receive
gen_expr_1({receive_e, _L, Clauses, Timeout}, IsTail, St0) ->
    {TimeoutYOpt, St1} = case Timeout of
        none -> {none, St0};
        {TE, _} ->
            {TY, Sa} = eval_to_y(TE, St0),
            {TY, Sa}
    end,
    {LoopLbl, St2} = new_lbl(St1),
    {WaitLbl, St3} = new_lbl(St2),
    {EndLbl, St4} = new_lbl(St3),
    {MsgY, St5} = alloc_y(St4),
    St6 = emit_is([
        {label, LoopLbl},
        {loop_rec, {f, WaitLbl}, {x, 0}},
        {move, {x, 0}, {y, MsgY}}
    ], St5),
    St7 = gen_recv_clauses(Clauses, MsgY, EndLbl, IsTail, St6),
    St8 = emit_is([
        {loop_rec_end, {f, LoopLbl}},
        {label, WaitLbl}
    ], St7),
    St9 = case Timeout of
        none ->
            emit_i({wait, {f, LoopLbl}}, St8);
        {_, AfterIR} ->
            St9a = emit_is([{wait_timeout, {f, LoopLbl}, {y, TimeoutYOpt}}, timeout], St8),
            St9b = gen_expr(AfterIR, IsTail, St9a),
            case IsTail of
                true -> St9b;
                false -> emit_i({jump, {f, EndLbl}}, St9b)
            end
    end,
    case IsTail of
        true -> St9;
        false -> emit_i({label, EndLbl}, St9)
    end;
%% Legacy catch Expr
gen_expr_1({old_catch, _L, Expr}, IsTail, St0) ->
    {TagY, St1} = push_try(St0),
    {CatchLbl, St2} = new_lbl(St1),
    St3 = emit_i({'catch', TagY, {f, CatchLbl}}, St2),
    St4 = gen_expr(Expr, false, St3),
    St5 = pop_try(emit_is([
        {label, CatchLbl},
        {catch_end, TagY}
    ], St4)),
    finish_tail(IsTail, St5);
%% Try ... [of ...] [catch ...] [after ...] end
gen_expr_1({try_e, L, Body, OfClauses, CatchClauses, AfterIR}, IsTail, St0) ->
    case AfterIR of
        none ->
            gen_try_no_after(L, Body, OfClauses, CatchClauses, IsTail, St0);
        _ ->
            %% Outer try ensures AfterIR always executes on both normal exit and uncaught exception
            {OuterTagY, St1} = push_try(St0),
            {OuterCatchLbl, St2} = new_lbl(St1),
            {ResY, St3} = alloc_y(St2),
            {ClassY, St4} = alloc_y(St3),
            {ReasonY, St5} = alloc_y(St4),
            {StackY, St6} = alloc_y(St5),
            St7 = emit_i({'try', OuterTagY, {f, OuterCatchLbl}}, St6),
            St8 = case CatchClauses of
                [] ->
                    Sa = gen_expr(Body, false, St7),
                    case OfClauses of
                        [] -> Sa;
                        _ ->
                            {OfY, Sb} = alloc_y(Sa),
                            Sc = emit_i({move, {x, 0}, {y, OfY}}, Sb),
                            {OfEnd, Sd} = new_lbl(Sc),
                            Se = gen_case_clauses(OfClauses, [OfY], OfEnd, false, Sd),
                            Sf = gen_case_fail(try_clause, L, [OfY], Se),
                            emit_i({label, OfEnd}, Sf)
                    end;
                _ ->
                    gen_try_no_after(L, Body, OfClauses, CatchClauses, false, St7)
            end,
            St9 = pop_try(emit_is([
                {try_end, OuterTagY},
                {move, {x, 0}, {y, ResY}}
            ], St8)),
            St10 = gen_expr(AfterIR, false, St9),
            {DoneLbl, St11} = new_lbl(St10),
            St12 = emit_is([
                {move, {y, ResY}, {x, 0}},
                {jump, {f, DoneLbl}},
                {label, OuterCatchLbl},
                {try_case, OuterTagY},
                {move, {x, 0}, {y, ClassY}},
                {move, {x, 1}, {y, ReasonY}},
                {move, {x, 2}, {y, StackY}}
            ], St11),
            St13 = gen_expr(AfterIR, false, St12),
            St14 = emit_is([
                {move, {y, ClassY}, {x, 0}},
                {move, {y, ReasonY}, {x, 1}},
                {move, {y, StackY}, {x, 2}},
                raw_raise,
                {case_end, {x, 0}},
                {label, DoneLbl}
            ], St13),
            finish_tail(IsTail, St14)
    end.

gen_try_no_after(L, Body, OfClauses, CatchClauses, IsTail, St0) ->
    {TagY, St1} = push_try(St0),
    {CatchLbl, St2} = new_lbl(St1),
    {EndLbl, St3} = new_lbl(St2),
    {ClassY, St4} = alloc_y(St3),
    {ReasonY, St5} = alloc_y(St4),
    {RawStackY, St6} = alloc_y(St5),
    {CookedStackY, St7} = alloc_y(St6),
    St8 = emit_i({'try', TagY, {f, CatchLbl}}, St7),
    St9 = gen_expr(Body, false, St8),
    St10 = pop_try(emit_i({try_end, TagY}, St9)),
    St11 = case OfClauses of
        [] ->
            case IsTail of
                true -> emit_is([deallocate_f, return], St10);
                false -> emit_i({jump, {f, EndLbl}}, St10)
            end;
        _ ->
            {ValY, Sa} = alloc_y(St10),
            Sb = emit_i({move, {x, 0}, {y, ValY}}, Sa),
            Sc = gen_case_clauses(OfClauses, [ValY], EndLbl, IsTail, Sb),
            gen_case_fail(try_clause, L, [ValY], Sc)
    end,
    NeedsStack = lists:any(fun({ir_clause, _, [_, _, SP], _, _}) -> SP =/= {p_wild} end, CatchClauses),
    BuildStack = case NeedsStack of
        true -> [{move, {y, RawStackY}, {x, 0}}, build_stacktrace, {move, {x, 0}, {y, CookedStackY}}];
        false -> []
    end,
    St12 = emit_is([
        {label, CatchLbl},
        {try_case, TagY},
        {move, {x, 0}, {y, ClassY}},
        {move, {x, 1}, {y, ReasonY}},
        {move, {x, 2}, {y, RawStackY}}
    ] ++ BuildStack, St11),
    St13 = gen_case_clauses(CatchClauses, [ClassY, ReasonY, CookedStackY], EndLbl, IsTail, St12),
    %% Uncaught -> re-raise with raw_raise
    St14 = emit_is([
        {move, {y, ClassY}, {x, 0}},
        {move, {y, ReasonY}, {x, 1}},
        {move, {y, RawStackY}, {x, 2}},
        raw_raise,
        {case_end, {x, 0}}
    ], St13),
    case IsTail of
        true -> St14;
        false -> emit_i({label, EndLbl}, St14)
    end.

eval_to_y(Expr, St0) ->
    {Y, St1} = alloc_y(St0),
    St2 = gen_expr(Expr, false, St1),
    {Y, emit_i({move, {x, 0}, {y, Y}}, St2)}.

eval_to_ys([], St) -> {[], St};
eval_to_ys([E | Rest], St0) ->
    {Y, St1} = eval_to_y(E, St0),
    {Ys, St2} = eval_to_ys(Rest, St1),
    {[Y | Ys], St2}.

eval_map_kvs([], St) -> {[], St};
eval_map_kvs([{Op, K, V} | Rest], St0) ->
    {KY, St1} = eval_to_y(K, St0),
    {VY, St2} = eval_to_y(V, St1),
    {RestKVs, St3} = eval_map_kvs(Rest, St2),
    {[{Op, KY, VY} | RestKVs], St3}.

eval_rec_kvs([], St) -> {[], St};
eval_rec_kvs([{F, V} | Rest], St0) ->
    {VY, St1} = eval_to_y(V, St0),
    {RestKVs, St2} = eval_rec_kvs(Rest, St1),
    {[{F, VY} | RestKVs], St2}.

rec_id_op({local, Name}) -> {atom, Name};
rec_id_op({remote, Mod, Name}) -> {literal, {Mod, Name}};
rec_id_op(wildcard) -> {atom, '_'}.

%% Binary Construction Segments
eval_bin_build_segs([], _Idx, St, Acc) ->
    {lists:append(lists:reverse(Acc)), St};
eval_bin_build_segs([{bin_seg, _L, {lit, Str}, {lit, 8}, #{type := integer, is_str := true, endian := big, unit := 1}} | Rest], Idx, St, Acc)
  when is_list(Str) ->
    case lists:all(fun(C) -> is_integer(C) andalso C >= 0 andalso C =< 255 end, Str) of
        true ->
            Bin = list_to_binary(Str),
            Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
            eval_bin_build_segs(Rest, Idx + 1, St, [Op | Acc]);
        false ->
            Ops = [[{atom, integer}, Idx, 1, nil, {integer, C}, {integer, 8}] || C <- Str],
            eval_bin_build_segs(Rest, Idx + 1, St, [lists:append(Ops) | Acc])
    end;
eval_bin_build_segs([{bin_seg, _L, {lit, Str}, _, #{type := T, is_str := true, endian := End0}} | Rest], Idx, St, Acc)
  when is_list(Str), (T =:= utf8 orelse T =:= utf16 orelse T =:= utf32) ->
    End = case End0 of native -> little; _ -> End0 end,
    Enc = case T of
        utf8 -> utf8;
        utf16 -> {utf16, End};
        utf32 -> {utf32, End}
    end,
    Bin = unicode:characters_to_binary(Str, unicode, Enc),
    Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
    eval_bin_build_segs(Rest, Idx + 1, St, [Op | Acc]);
eval_bin_build_segs([{bin_seg, _L, ValIR, SizeIR, Spec} | Rest], Idx, St0, Acc) ->
    Type0 = maps:get(type, Spec),
    Type = case Type0 of bitstring -> binary; _ -> Type0 end,
    Unit = case Type of
        T when T =:= utf8; T =:= utf16; T =:= utf32 -> 0;
        _ -> maps:get(unit, Spec)
    end,
    Flags = bin_flags_op(Spec),
    {ValOp, St1} = case ValIR of
        {lit, V} when is_integer(V); is_float(V); is_binary(V); is_bitstring(V) ->
            {lit_op(V), St0};
        _ ->
            {VY, Sv} = eval_to_y(ValIR, St0),
            {{y, VY}, Sv}
    end,
    {SzOp, St2} = case SizeIR of
        {lit, all} -> {{atom, all}, St1};
        {lit, undefined} -> {{atom, undefined}, St1};
        {lit, N} when is_integer(N) -> {{integer, N}, St1};
        _ ->
            {SY, Sa} = eval_to_y(SizeIR, St1),
            {{y, SY}, Sa}
    end,
    Op = [{atom, Type}, Idx, Unit, Flags, ValOp, SzOp],
    eval_bin_build_segs(Rest, Idx + 1, St2, [Op | Acc]).

bin_flags_op(Spec) ->
    F1 = case maps:get(endian, Spec) of
        big -> [];
        little -> [little];
        native -> [native]
    end,
    F2 = case maps:get(signed, Spec) of
        unsigned -> F1;
        signed -> F1 ++ [signed]
    end,
    case F2 of
        [] -> nil;
        _ -> {literal, F2}
    end.

bin_field_flags(Spec) ->
    F1 = case maps:get(endian, Spec) of
        big -> [];
        little -> [little];
        native -> [native]
    end,
    F2 = case maps:get(signed, Spec) of
        unsigned -> F1;
        signed -> F1 ++ [signed]
    end,
    {field_flags, F2}.

%% ===================================================================
%% Case & Receive Clauses + Pattern Matching Code Generation
%% ===================================================================

gen_case_clauses(Clauses, ScrutYs, EndLbl, IsTail, St0) ->
    St1 = prealloc_clause_assigns(Clauses, St0),
    BaseY = maps:get(next_y, St1),
    BaseTmp = maps:get(next_tmp, St1),
    BaseVM = maps:get(var_map, St1),
    St2 = gen_case_clauses_1(Clauses, ScrutYs, EndLbl, IsTail, BaseY, BaseTmp, BaseVM, St1),
    St2#{next_y => BaseY, next_tmp => BaseTmp, var_map => BaseVM}.

gen_case_clauses_1([], _ScrutYs, _EndLbl, _IsTail, _BaseY, _BaseTmp, _BaseVM, St) -> St;
gen_case_clauses_1([{ir_clause, _L, Pats, Guards, Body} | Rest], ScrutYs, EndLbl, IsTail, BaseY, BaseTmp, BaseVM, St0) ->
    St1 = St0#{next_y => BaseY, next_tmp => BaseTmp, var_map => BaseVM},
    {NextLbl, St2} = new_lbl(St1),
    St3 = gen_pats_match(Pats, ScrutYs, NextLbl, St2),
    St4 = gen_guard_seq(Guards, NextLbl, St3#{next_tmp => BaseTmp}),
    St5 = gen_expr(Body, IsTail, St4#{next_tmp => BaseTmp}),
    St6 = case IsTail of
        true -> St5;
        false -> emit_i({jump, {f, EndLbl}}, St5)
    end,
    St7 = emit_i({label, NextLbl}, St6),
    gen_case_clauses_1(Rest, ScrutYs, EndLbl, IsTail, BaseY, BaseTmp, BaseVM, St7).

gen_recv_clauses(Clauses, MsgY, EndLbl, IsTail, St0) ->
    St1 = prealloc_clause_assigns(Clauses, St0),
    BaseY = maps:get(next_y, St1),
    BaseTmp = maps:get(next_tmp, St1),
    BaseVM = maps:get(var_map, St1),
    St2 = gen_recv_clauses_1(Clauses, MsgY, EndLbl, IsTail, BaseY, BaseTmp, BaseVM, St1),
    St2#{next_y => BaseY, next_tmp => BaseTmp, var_map => BaseVM}.

gen_recv_clauses_1([], _MsgY, _EndLbl, _IsTail, _BaseY, _BaseTmp, _BaseVM, St) -> St;
gen_recv_clauses_1([{ir_clause, _L, [Pat], Guards, Body} | Rest], MsgY, EndLbl, IsTail, BaseY, BaseTmp, BaseVM, St0) ->
    St1 = St0#{next_y => BaseY, next_tmp => BaseTmp, var_map => BaseVM},
    {NextLbl, St2} = new_lbl(St1),
    St3 = gen_pat_match(Pat, MsgY, NextLbl, St2),
    St4 = gen_guard_seq(Guards, NextLbl, St3#{next_tmp => BaseTmp}),
    St5 = emit_i(remove_message, St4),
    St6 = gen_expr(Body, IsTail, St5#{next_tmp => BaseTmp}),
    St7 = case IsTail of
        true -> St6;
        false -> emit_i({jump, {f, EndLbl}}, St6)
    end,
    St8 = emit_i({label, NextLbl}, St7),
    gen_recv_clauses_1(Rest, MsgY, EndLbl, IsTail, BaseY, BaseTmp, BaseVM, St8).

prealloc_clause_assigns([], St) -> St;
prealloc_clause_assigns([{ir_clause, _, _, _, Body} | Rest], St0) ->
    St1 = prealloc_expr_assigns(Body, St0),
    prealloc_clause_assigns(Rest, St1).

prealloc_expr_assigns({assign, Id, E}, St0) ->
    {_, St1} = var_y(Id, St0),
    prealloc_expr_assigns(E, St1);
prealloc_expr_assigns({seq, E1, E2}, St0) ->
    prealloc_expr_assigns(E2, prealloc_expr_assigns(E1, St0));
prealloc_expr_assigns({bind, _, E1, E2}, St0) ->
    prealloc_expr_assigns(E2, prealloc_expr_assigns(E1, St0));
prealloc_expr_assigns(_, St) -> St.

gen_case_fail(function_clause, _L, _ScrutYs, St) ->
    ParamYs = maps:get(param_ys, St),
    Arity = maps:get(arity, St),
    FailLbl = maps:get(fail_lbl, St),
    Moves = [{move, {y, Y}, {x, I}} || {I, Y} <- lists:zip(lists:seq(0, Arity - 1), ParamYs)],
    emit_is(Moves ++ [deallocate_f, {jump, {f, FailLbl}}], St);
gen_case_fail(case_clause, L, [SY], St) ->
    emit_is([{line, line_loc(maps:get(file, St), L)}, {case_end, {y, SY}}], St);
gen_case_fail(case_clause, L, SYs, St) ->
    N = length(SYs),
    emit_is([
        {line, line_loc(maps:get(file, St), L)},
        {test_heap, N + 1, 0},
        {put_tuple2, {x, 0}, {list, [{y, Y} || Y <- SYs]}},
        {case_end, {x, 0}}
    ], St);
gen_case_fail(if_clause, L, _, St) ->
    emit_is([{line, line_loc(maps:get(file, St), L)}, if_end], St);
gen_case_fail(try_clause, L, [SY], St) ->
    emit_is([{line, line_loc(maps:get(file, St), L)}, {try_case_end, {y, SY}}], St);
gen_case_fail(else_clause, L, [SY], St) ->
    emit_is([
        {line, line_loc(maps:get(file, St), L)},
        {test_heap, 3, 0},
        {put_tuple2, {x, 0}, {list, [{atom, else_clause}, {y, SY}]}},
        {call_ext_last_f, 1, {extfunc, erlang, error, 1}}
    ], St).

gen_pats_match([], [], _Fail, St) -> St;
gen_pats_match([P | Ps], [Y | Ys], Fail, St0) ->
    St1 = gen_pat_match(P, Y, Fail, St0),
    gen_pats_match(Ps, Ys, Fail, St1).

gen_pat_match({p_wild}, _ValY, _Fail, St) -> St;
gen_pat_match({p_var, Id}, ValY, _Fail, St0) ->
    {Y, St1} = var_y(Id, St0),
    emit_i({move, {y, ValY}, {y, Y}}, St1);
gen_pat_match({p_bound, Id}, ValY, Fail, St0) ->
    {Y, St1} = var_y(Id, St0),
    emit_i({test, is_eq_exact, {f, Fail}, [{y, ValY}, {y, Y}]}, St1);
gen_pat_match({p_lit, []}, ValY, Fail, St) ->
    emit_i({test, is_nil, {f, Fail}, [{y, ValY}]}, St);
gen_pat_match({p_lit, Term}, ValY, Fail, St) ->
    emit_i({test, is_eq_exact, {f, Fail}, [{y, ValY}, lit_op(Term)]}, St);
gen_pat_match({p_alias, P1, P2}, ValY, Fail, St0) ->
    St1 = gen_pat_match(P1, ValY, Fail, St0),
    gen_pat_match(P2, ValY, Fail, St1);
gen_pat_match({p_cons, HP, TP}, ValY, Fail, St0) ->
    {HY, St1} = alloc_y(St0),
    {TY, St2} = alloc_y(St1),
    St3 = emit_is([
        {test, is_nonempty_list, {f, Fail}, [{y, ValY}]},
        {get_list, {y, ValY}, {y, HY}, {y, TY}}
    ], St2),
    St4 = gen_pat_match(HP, HY, Fail, St3),
    gen_pat_match(TP, TY, Fail, St4);
gen_pat_match({p_tuple, Ps}, ValY, Fail, St0) ->
    N = length(Ps),
    St1 = emit_is([
        {test, is_tuple, {f, Fail}, [{y, ValY}]},
        {test, test_arity, {f, Fail}, [{y, ValY}, N]}
    ], St0),
    gen_tuple_elems(Ps, 0, ValY, Fail, St1);
gen_pat_match({p_map, []}, ValY, Fail, St) ->
    emit_i({test, is_map, {f, Fail}, [{y, ValY}]}, St);
gen_pat_match({p_map, Fields}, ValY, Fail, St0) ->
    %% Evaluate all key expressions first into y regs
    {KeyPairs, St1} = lists:mapfoldl(fun({KExpr, VPat}, S0) ->
        {KY, S1} = eval_to_y(KExpr, S0),
        {{KY, VPat}, S1}
    end, St0, Fields),
    %% Check is_map, then extract each key (repeating is_map before get_map_elements is validator-safe)
    St2 = emit_i({test, is_map, {f, Fail}, [{y, ValY}]}, St1),
    {ValPairs, St3} = lists:mapfoldl(fun({KY, VPat}, S0) ->
        {VY, S1} = alloc_y(S0),
        S2 = emit_is([
            {get_map_elements, {f, Fail}, {y, ValY}, {list, [{y, KY}, {x, 0}]}},
            {move, {x, 0}, {y, VY}}
        ], S1),
        {{VPat, VY}, S2}
    end, St2, KeyPairs),
    lists:foldl(fun({VPat, VY}, S) -> gen_pat_match(VPat, VY, Fail, S) end, St3, ValPairs);
gen_pat_match({p_nrec, Id, Fields}, ValY, Fail, St0) ->
    Mod = maps:get(mod, St0),
    St1 = case Id of
        {local, Name} ->
            emit_is([
                {test, is_any_native_record, {f, Fail}, [{y, ValY}]},
                {test, is_native_record, {f, Fail}, [{y, ValY}, {atom, Mod}, {atom, Name}]}
            ], St0);
        {remote, RMod, Name} ->
            emit_is([
                {test, is_any_native_record, {f, Fail}, [{y, ValY}]},
                {test, is_native_record, {f, Fail}, [{y, ValY}, {atom, RMod}, {atom, Name}]},
                {test, is_record_accessible, {f, Fail}, [{y, ValY}, {atom, external}]}
            ], St0);
        wildcard ->
            emit_is([
                {test, is_any_native_record, {f, Fail}, [{y, ValY}]},
                {test, is_record_accessible, {f, Fail}, [{y, ValY}, {atom, auto_local}]}
            ], St0)
    end,
    case Fields of
        [] -> St1;
        _ ->
            {Pairs, St2} = lists:mapfoldl(fun({F, P}, S0) ->
                {VY, S1} = alloc_y(S0),
                {{F, VY, P}, S1}
            end, St1, Fields),
            Flat = lists:append([[{atom, F}, {y, VY}] || {F, VY, _} <- Pairs]),
            St3 = emit_i({get_record_elements, {f, Fail}, {y, ValY}, {list, Flat}}, St2),
            lists:foldl(fun({_, VY, P}, S) -> gen_pat_match(P, VY, Fail, S) end, St3, Pairs)
    end;
gen_pat_match({p_bin, Segs}, ValY, Fail, St0) ->
    %% Keep match context strictly in {x, 0} while scanning segments; extract into y regs!
    %% First pre-evaluate any constant/outer-var sizes? Wait: sizes might reference earlier
    %% segments in the same binary! Handle simple {lit, N} and {var, Id} inline!
    St1 = emit_i({test, bs_start_match3, {f, Fail}, 0, [{y, ValY}], {x, 0}}, St0),
    {PostMatches, NeedTailCheck, St2} = gen_bin_pat_segs(Segs, Fail, St1, []),
    St3 = case NeedTailCheck of
        true -> emit_i({test, bs_test_tail2, {f, Fail}, [{x, 0}, 0]}, St2);
        false -> St2
    end,
    %% Match context in {x, 0} is now dead; run any non-trivial sub-pattern matches safely
    lists:foldl(fun({SubPat, SegY}, S) -> gen_pat_match(SubPat, SegY, Fail, S) end, St3, PostMatches).

gen_tuple_elems([], _Idx, _ValY, _Fail, St) -> St;
gen_tuple_elems([{p_wild} | Rest], Idx, ValY, Fail, St) ->
    gen_tuple_elems(Rest, Idx + 1, ValY, Fail, St);
gen_tuple_elems([P | Rest], Idx, ValY, Fail, St0) ->
    {EY, St1} = alloc_y(St0),
    St2 = emit_i({get_tuple_element, {y, ValY}, Idx, {y, EY}}, St1),
    St3 = gen_pat_match(P, EY, Fail, St2),
    gen_tuple_elems(Rest, Idx + 1, ValY, Fail, St3).

gen_bin_pat_segs([], _Fail, St, Acc) ->
    {lists:reverse(Acc), true, St};
%% Literal string inside binary pattern: <<"abc", Rest/binary>>
gen_bin_pat_segs([{p_bin_seg, _L, {p_lit, Str}, {lit, 8}, #{type := integer, is_str := true}} | Rest], Fail, St0, Acc)
  when is_list(Str) ->
    Bin = list_to_binary(Str),
    Bits = byte_size(Bin) * 8,
    St1 = emit_i({test, bs_match_string, {f, Fail}, [{x, 0}, Bits, {string, Bin}]}, St0),
    gen_bin_pat_segs(Rest, Fail, St1, Acc);
gen_bin_pat_segs([{p_bin_seg, _L, {p_lit, Str}, _, #{type := T, is_str := true, endian := End}} | Rest], Fail, St0, Acc)
  when is_list(Str), (T =:= utf8 orelse T =:= utf16 orelse T =:= utf32) ->
    Enc = case T of utf8 -> utf8; utf16 -> {utf16, End}; utf32 -> {utf32, End} end,
    Bin = unicode:characters_to_binary(Str, unicode, Enc),
    Bits = byte_size(Bin) * 8,
    St1 = emit_i({test, bs_match_string, {f, Fail}, [{x, 0}, Bits, {string, Bin}]}, St0),
    gen_bin_pat_segs(Rest, Fail, St1, Acc);
gen_bin_pat_segs([{p_bin_seg, _L, Pat, SizeIR, Spec} | Rest], Fail, St0, Acc) ->
    Type = maps:get(type, Spec),
    Unit = maps:get(unit, Spec),
    Flags = bin_field_flags(Spec),
    case {Type, SizeIR, Pat} of
        {T, {lit, all}, {p_wild}} when T =:= binary; T =:= bitstring ->
            St1 = case Unit of
                1 -> St0;
                U -> emit_i({test, bs_get_binary2, {f, Fail}, 1, [{x, 0}, {atom, all}, U, Flags], {x, 1}}, St0)
            end,
            {lists:reverse(Acc), false, St1};
        {T, _, {p_wild}} when T =:= integer; T =:= float; T =:= binary; T =:= bitstring ->
            {SzOp, St1} = bin_pat_size_op(SizeIR, St0),
            OpName = bin_get_op(T),
            St2 = emit_i({test, OpName, {f, Fail}, 1, [{x, 0}, SzOp, Unit, Flags], {x, 1}}, St1),
            gen_bin_pat_segs(Rest, Fail, St2, Acc);
        {T, _, {p_lit, LitV}} when (T =:= integer orelse T =:= float orelse T =:= binary orelse T =:= bitstring),
                                   (is_integer(LitV) orelse is_float(LitV) orelse is_binary(LitV)) ->
            {SzOp, St1} = bin_pat_size_op(SizeIR, St0),
            OpName = bin_get_op(T),
            St2 = emit_is([
                {test, OpName, {f, Fail}, 1, [{x, 0}, SzOp, Unit, Flags], {x, 1}},
                {test, is_eq_exact, {f, Fail}, [{x, 1}, lit_op(LitV)]}
            ], St1),
            gen_bin_pat_segs(Rest, Fail, St2, Acc);
        _ ->
            {DstY, Post, St1} = case Pat of
                {p_var, Id} ->
                    {VY, Sa} = var_y(Id, St0),
                    {VY, none, Sa};
                _ ->
                    {TY, Sa} = alloc_y(St0),
                    {TY, {Pat, TY}, Sa}
            end,
            Acc2 = case Post of none -> Acc; _ -> [Post | Acc] end,
            case {Type, SizeIR} of
                {T, {lit, all}} when T =:= binary; T =:= bitstring ->
                    St2 = case Unit of
                        1 -> emit_is([{bs_get_tail, {x, 0}, {x, 1}, 1}, {move, {x, 1}, {y, DstY}}], St1);
                        U -> emit_is([
                                {test, bs_get_binary2, {f, Fail}, 1, [{x, 0}, {atom, all}, U, Flags], {x, 1}},
                                {move, {x, 1}, {y, DstY}}
                             ], St1)
                    end,
                    {lists:reverse(Acc2), false, St2};
                {utf8, _} ->
                    St2 = emit_is([
                        {test, bs_get_utf8, {f, Fail}, 1, [{x, 0}, Flags], {x, 1}},
                        {move, {x, 1}, {y, DstY}}
                    ], St1),
                    gen_bin_pat_segs(Rest, Fail, St2, Acc2);
                {utf16, _} ->
                    St2 = emit_is([
                        {test, bs_get_utf16, {f, Fail}, 1, [{x, 0}, Flags], {x, 1}},
                        {move, {x, 1}, {y, DstY}}
                    ], St1),
                    gen_bin_pat_segs(Rest, Fail, St2, Acc2);
                {utf32, _} ->
                    St2 = emit_is([
                        {test, bs_get_utf32, {f, Fail}, 1, [{x, 0}, Flags], {x, 1}},
                        {move, {x, 1}, {y, DstY}}
                    ], St1),
                    gen_bin_pat_segs(Rest, Fail, St2, Acc2);
                _ ->
                    {SzOp, St2} = bin_pat_size_op(SizeIR, St1),
                    OpName = bin_get_op(Type),
                    St3 = emit_is([
                        {test, OpName, {f, Fail}, 1, [{x, 0}, SzOp, Unit, Flags], {x, 1}},
                        {move, {x, 1}, {y, DstY}}
                    ], St2),
                    gen_bin_pat_segs(Rest, Fail, St3, Acc2)
            end
    end.

bin_get_op(integer) -> bs_get_integer2;
bin_get_op(float) -> bs_get_float2;
bin_get_op(binary) -> bs_get_binary2;
bin_get_op(bitstring) -> bs_get_binary2.

bin_pat_size_op({lit, N}, St) when is_integer(N) -> {{integer, N}, St};
bin_pat_size_op({var, Id}, St) ->
    {Y, St1} = var_y(Id, St),
    {{y, Y}, St1};
bin_pat_size_op(Other, St) ->
    %% Size expressions may clobber x0, which holds the match context.
    {Ctx, St0} = alloc_y(St),
    {Y, St1} = eval_to_y(Other, emit_i({move, {x, 0}, {y, Ctx}}, St0)),
    {{y, Y}, emit_i({move, {y, Ctx}, {x, 0}}, St1)}.

%% ===================================================================
%% Guard Code Generation (Non-crashing BIFs/Tests with {f, FailLbl})
%% ===================================================================

gen_guard_seq([], _Fail, St) -> St;
gen_guard_seq([SingleConj], Fail, St) ->
    gen_guard_conj(SingleConj, Fail, St);
gen_guard_seq(OrBranches, Fail, St0) ->
    {PassLbl, St1} = new_lbl(St0),
    St2 = gen_guard_or(OrBranches, PassLbl, Fail, St1),
    emit_i({label, PassLbl}, St2).

gen_guard_or([Last], _PassLbl, Fail, St) ->
    gen_guard_conj(Last, Fail, St);
gen_guard_or([Conj | Rest], PassLbl, Fail, St0) ->
    {NextOr, St1} = new_lbl(St0),
    St2 = gen_guard_conj(Conj, NextOr, St1),
    St3 = emit_is([{jump, {f, PassLbl}}, {label, NextOr}], St2),
    gen_guard_or(Rest, PassLbl, Fail, St3).

gen_guard_conj([], _Fail, St) -> St;
gen_guard_conj([G | Rest], Fail, St0) ->
    BaseTmp = maps:get(next_tmp, St0),
    St1 = gen_guard_test(G, Fail, St0),
    gen_guard_conj(Rest, Fail, St1#{next_tmp => BaseTmp}).

gen_guard_test({g_lit, true}, _Fail, St) -> St;
gen_guard_test({g_lit, _}, Fail, St) -> emit_i({jump, {f, Fail}}, St);
gen_guard_test({g_andalso, A, B}, Fail, St0) ->
    BaseTmp = maps:get(next_tmp, St0),
    St1 = gen_guard_test(A, Fail, St0),
    gen_guard_test(B, Fail, St1#{next_tmp => BaseTmp});
gen_guard_test({g_orelse, A, B}, Fail, St0) ->
    BaseTmp = maps:get(next_tmp, St0),
    {PassLbl, St1} = new_lbl(St0),
    {TryB, St2} = new_lbl(St1),
    St3 = gen_guard_test(A, TryB, St2),
    St4 = emit_is([{jump, {f, PassLbl}}, {label, TryB}], St3#{next_tmp => BaseTmp}),
    St5 = gen_guard_test(B, Fail, St4),
    emit_i({label, PassLbl}, St5#{next_tmp => BaseTmp});
gen_guard_test(G, Fail, St0) ->
    BaseTmp = maps:get(next_tmp, St0),
    {ResY, St1} = gen_guard_val(G, Fail, St0),
    St2 = emit_i({test, is_eq_exact, {f, Fail}, [{y, ResY}, {atom, true}]}, St1),
    St2#{next_tmp => BaseTmp}.

gen_guard_val({g_lit, V}, _Fail, St0) ->
    {Y, St1} = alloc_y(St0),
    {Y, emit_i({move, lit_op(V), {y, Y}}, St1)};
gen_guard_val({g_var, Id}, _Fail, St) ->
    var_y(Id, St);
gen_guard_val({g_tuple, []}, _Fail, St0) ->
    {Y, St1} = alloc_y(St0),
    {Y, emit_i({move, {literal, {}}, {y, Y}}, St1)};
gen_guard_val({g_tuple, Gs}, Fail, St0) ->
    {Ys, St1} = gen_guard_vals(Gs, Fail, St0),
    {DstY, St2} = alloc_y(St1),
    N = length(Ys),
    St3 = emit_is([
        {test_heap, N + 1, 0},
        {put_tuple2, {x, 0}, {list, [{y, Y} || Y <- Ys]}},
        {move, {x, 0}, {y, DstY}}
    ], St2),
    {DstY, St3};
gen_guard_val({g_cons, H, T}, Fail, St0) ->
    {HY, St1} = gen_guard_val(H, Fail, St0),
    {TY, St2} = gen_guard_val(T, Fail, St1),
    {DstY, St3} = alloc_y(St2),
    St4 = emit_is([
        {test_heap, 2, 0},
        {put_list, {y, HY}, {y, TY}, {x, 0}},
        {move, {x, 0}, {y, DstY}}
    ], St3),
    {DstY, St4};
gen_guard_val({g_map, none, []}, _Fail, St0) ->
    {Y, St1} = alloc_y(St0),
    {Y, emit_i({move, {literal, #{}}, {y, Y}}, St1)};
gen_guard_val({g_map, Base, Fs}, Fail, St0) ->
    {BaseY, St1} = case Base of
        none ->
            {BY, Sa} = alloc_y(St0),
            {BY, emit_i({move, {literal, #{}}, {y, BY}}, Sa)};
        _ ->
            {BY, Sa} = gen_guard_val(Base, Fail, St0),
            {BY, emit_i({test, is_map, {f, Fail}, [{y, BY}]}, Sa)}
    end,
    {KVs, St2} = lists:mapfoldl(fun({Op, K, V}, S0) ->
        {KY, S1} = gen_guard_val(K, Fail, S0),
        {VY, S2} = gen_guard_val(V, Fail, S1),
        {{Op, KY, VY}, S2}
    end, St1, Fs),
    St3 = emit_i({test, is_map, {f, Fail}, [{y, BaseY}]}, St2),
    St4 = lists:foldl(fun({Op, KY, VY}, S) ->
        Instr = case Op of
            assoc -> {put_map_assoc, {f, Fail}, {y, BaseY}, {y, BaseY}, 0, {list, [{y, KY}, {y, VY}]}};
            exact -> {put_map_exact, {f, Fail}, {y, BaseY}, {y, BaseY}, 0, {list, [{y, KY}, {y, VY}]}}
        end,
        emit_i(Instr, S)
    end, St3, KVs),
    {BaseY, St4};
gen_guard_val({g_trad_rec_get, E, Name, Size, Idx}, Fail, St0) ->
    {RY, St1} = gen_guard_val(E, Fail, St0),
    {DstY, St2} = alloc_y(St1),
    St3 = emit_is([
        {test, is_tagged_tuple, {f, Fail}, [{y, RY}, Size, {atom, Name}]},
        {get_tuple_element, {y, RY}, Idx - 1, {y, DstY}}
    ], St2),
    {DstY, St3};
gen_guard_val({g_nrec_get, E, Id, Field}, Fail, St0) ->
    {RY, St1} = gen_guard_val(E, Fail, St0),
    {DstY, St2} = alloc_y(St1),
    St3 = emit_i({get_record_field, {f, Fail}, {y, RY}, rec_id_op(Id), {atom, Field}, {y, DstY}}, St2),
    {DstY, St3};
gen_guard_val({g_andalso, A, B}, Fail, St0) ->
    {DstY, St1} = alloc_y(St0),
    BaseTmp = maps:get(next_tmp, St1),
    {AY, St2} = gen_guard_val(A, Fail, St1),
    {IsFalse, St3} = new_lbl(St2),
    {Done, St4} = new_lbl(St3),
    St5 = emit_i({test, is_eq_exact, {f, IsFalse}, [{y, AY}, {atom, true}]}, St4),
    {BY, St6} = gen_guard_val(B, Fail, St5#{next_tmp => BaseTmp}),
    St7 = emit_is([
        {move, {y, BY}, {y, DstY}},
        {jump, {f, Done}},
        {label, IsFalse},
        {test, is_eq_exact, {f, Fail}, [{y, AY}, {atom, false}]},
        {move, {atom, false}, {y, DstY}},
        {label, Done}
    ], St6),
    {DstY, St7#{next_tmp => BaseTmp}};
gen_guard_val({g_orelse, A, B}, Fail, St0) ->
    {DstY, St1} = alloc_y(St0),
    BaseTmp = maps:get(next_tmp, St1),
    {AY, St2} = gen_guard_val(A, Fail, St1),
    {IsTrue, St3} = new_lbl(St2),
    {Done, St4} = new_lbl(St3),
    St5 = emit_i({test, is_eq_exact, {f, IsTrue}, [{y, AY}, {atom, false}]}, St4),
    {BY, St6} = gen_guard_val(B, Fail, St5#{next_tmp => BaseTmp}),
    St7 = emit_is([
        {move, {y, BY}, {y, DstY}},
        {jump, {f, Done}},
        {label, IsTrue},
        {test, is_eq_exact, {f, Fail}, [{y, AY}, {atom, true}]},
        {move, {atom, true}, {y, DstY}},
        {label, Done}
    ], St6),
    {DstY, St7#{next_tmp => BaseTmp}};
gen_guard_val({g_bif, Bif, Args}, Fail, St0) ->
    {DstY, St1} = alloc_y(St0),
    BaseTmp = maps:get(next_tmp, St1),
    {ArgYs, St2} = gen_guard_vals(Args, Fail, St1),
    ArgOps = [{y, Y} || Y <- ArgYs],
    Arity = length(ArgOps),
    Instr = case is_gc_guard_bif(Bif, Arity) of
        true -> {gc_bif, Bif, {f, Fail}, 0, ArgOps, {y, DstY}};
        false -> {bif, Bif, {f, Fail}, ArgOps, {y, DstY}}
    end,
    {DstY, (emit_i(Instr, St2))#{next_tmp => BaseTmp}};
gen_guard_val({g_bin, []}, _Fail, St0) ->
    {Y, St1} = alloc_y(St0),
    {Y, emit_i({move, {literal, <<>>}, {y, Y}}, St1)};
gen_guard_val({g_bin, Segs}, Fail, St0) ->
    {SegOps, St1} = eval_guard_bin_segs(Segs, 1, Fail, St0, []),
    {DstY, St2} = alloc_y(St1),
    St3 = emit_is([
        {bs_create_bin, {f, Fail}, 0, 0, 1, {x, 0}, {list, SegOps}},
        {move, {x, 0}, {y, DstY}}
    ], St2),
    {DstY, St3}.

gen_guard_vals([], _Fail, St) -> {[], St};
gen_guard_vals([G | Rest], Fail, St0) ->
    {Y, St1} = gen_guard_val(G, Fail, St0),
    {Ys, St2} = gen_guard_vals(Rest, Fail, St1),
    {[Y | Ys], St2}.

eval_guard_bin_segs([], _Idx, _Fail, St, Acc) ->
    {lists:append(lists:reverse(Acc)), St};
eval_guard_bin_segs([{g_bin_seg, _L, {g_lit, Str}, {g_lit, 8}, #{type := integer, is_str := true, endian := big, unit := 1}} | Rest], Idx, Fail, St, Acc)
  when is_list(Str) ->
    Bin = list_to_binary(Str),
    Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
    eval_guard_bin_segs(Rest, Idx + 1, Fail, St, [Op | Acc]);
eval_guard_bin_segs([{g_bin_seg, _L, {g_lit, Str}, _, #{type := T, is_str := true, endian := End}} | Rest], Idx, Fail, St, Acc)
  when is_list(Str), (T =:= utf8 orelse T =:= utf16 orelse T =:= utf32) ->
    Enc = case T of utf8 -> utf8; utf16 -> {utf16, End}; utf32 -> {utf32, End} end,
    Bin = unicode:characters_to_binary(Str, unicode, Enc),
    Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
    eval_guard_bin_segs(Rest, Idx + 1, Fail, St, [Op | Acc]);
eval_guard_bin_segs([{g_bin_seg, _L, ValG, SizeG, Spec} | Rest], Idx, Fail, St0, Acc) ->
    Type0 = maps:get(type, Spec),
    Type = case Type0 of bitstring -> binary; _ -> Type0 end,
    Unit = case Type of
        T when T =:= utf8; T =:= utf16; T =:= utf32 -> 0;
        _ -> maps:get(unit, Spec)
    end,
    Flags = bin_flags_op(Spec),
    {VY, St1} = gen_guard_val(ValG, Fail, St0),
    {SzOp, St2} = case SizeG of
        {g_lit, all} -> {{atom, all}, St1};
        {g_lit, undefined} -> {{atom, undefined}, St1};
        {g_lit, N} when is_integer(N) -> {{integer, N}, St1};
        _ ->
            {SY, Sa} = gen_guard_val(SizeG, Fail, St1),
            {{y, SY}, Sa}
    end,
    Op = [{atom, Type}, Idx, Unit, Flags, {y, VY}, SzOp],
    eval_guard_bin_segs(Rest, Idx + 1, Fail, St2, [Op | Acc]).

is_gc_guard_bif(hd, 1) -> false;
is_gc_guard_bif(tl, 1) -> false;
is_gc_guard_bif(self, 0) -> false;
is_gc_guard_bif(max, 2) -> false;
is_gc_guard_bif(min, 2) -> false;
is_gc_guard_bif(node, 0) -> false;
is_gc_guard_bif(node, 1) -> false;
is_gc_guard_bif(element, 2) -> false;
is_gc_guard_bif(is_map_key, 2) -> false;
is_gc_guard_bif(is_integer, 3) -> false;
is_gc_guard_bif(map_get, 2) -> false;
is_gc_guard_bif(tuple_size, 1) -> false;
is_gc_guard_bif(Op, 1) when Op =:= 'not'; Op =:= is_atom; Op =:= is_binary;
                             Op =:= is_bitstring; Op =:= is_boolean; Op =:= is_float;
                             Op =:= is_function; Op =:= is_integer; Op =:= is_list;
                             Op =:= is_map; Op =:= is_number; Op =:= is_pid;
                             Op =:= is_port; Op =:= is_record; Op =:= is_reference;
                             Op =:= is_tuple -> false;
is_gc_guard_bif(Op, 2) when Op =:= 'and'; Op =:= 'or'; Op =:= 'xor';
                             Op =:= '=='; Op =:= '/='; Op =:= '=<'; Op =:= '<';
                             Op =:= '>='; Op =:= '>'; Op =:= '=:='; Op =:= '=/=';
                             Op =:= is_function; Op =:= is_record -> false;
is_gc_guard_bif(is_record, 3) -> false;
is_gc_guard_bif(_, _) -> true.

%% ===================================================================
%% 2. BEAM Bytecode Encoder & IFF File Assembler (OTP 29 Format)
%% ===================================================================

assemble_module(Mod, File, Exports, Attrs, NativeRecs, AsmFns, NumLabels, _Opts) ->
    Dict0 = new_dict(),
    {1, Dict1} = dict_atom(Mod, Dict0),
    {0, Dict2} = dict_fname(File, Dict1),
    ExpSet = sets:from_list(Exports),
    {CodeBin, Dict3} = assemble_fns(AsmFns, ExpSet, Dict2, []),
    {RecChunk, Dict4} = build_recs_chunk(NativeRecs, Dict3),

    NumFuncs = length(AsmFns),
    HighOp = maps:get(highest_op, Dict4),
    CodeChunk = iff_chunk(<<"Code">>, <<16:32, 0:32, HighOp:32, NumLabels:32, NumFuncs:32>>, CodeBin),
    AtomChunk = build_atom_chunk(Dict4),
    ImpChunk = build_import_chunk(Dict4),
    ExpChunk = build_export_chunk(Dict4),
    LocChunk = build_local_chunk(Dict4),
    StrChunk = iff_chunk(<<"StrT">>, maps:get(strings, Dict4)),
    FunChunk = build_fun_chunk(Dict4),
    LitChunk = build_lit_chunk(Dict4),
    LineChunk = build_line_chunk(Dict4),

    Essentials0 = [AtomChunk, CodeChunk, StrChunk, ImpChunk, ExpChunk, FunChunk, LitChunk, RecChunk],
    Essentials1 = [iolist_to_binary(C) || C <- Essentials0],
    MD5 = module_md5(Essentials1),
    Essentials = patch_fun_uniq(Essentials1, MD5),

    AttrList = case lists:keymember(vsn, 1, Attrs) of
        true -> Attrs;
        false ->
            <<VsnNum:128>> = MD5,
            [{vsn, [VsnNum]} | Attrs]
    end,
    AttrChunk = iff_chunk(<<"Attr">>, term_to_binary(AttrList, [{minor_version, 2}, deterministic])),
    CInfChunk = iff_chunk(<<"CInf">>, term_to_binary([{version, "kylix-1.0.0"}], [{minor_version, 2}, deterministic])),

    AllChunks = iolist_to_binary([Essentials, LocChunk, AttrChunk, CInfChunk, LineChunk]),
    Size = byte_size(AllChunks),
    <<"FOR1", (Size + 4):32, "BEAM", AllChunks/binary>>.

new_dict() ->
    #{
        atoms => #{},
        exports => [],
        locals => [],
        imports => #{},
        next_imp => 0,
        strings => <<>>,
        lambdas => [],
        lambda_map => #{},
        next_lambda => 0,
        literals => #{},
        next_lit => 0,
        fnames => #{},
        lines => #{},
        num_lines => 0,
        highest_op => 0
    }.

dict_op(Op, D) ->
    case maps:get(highest_op, D) >= Op of
        true -> D;
        false -> D#{highest_op => Op}
    end.

dict_atom(Atom, D) when is_atom(Atom) ->
    As = maps:get(atoms, D),
    case maps:find(Atom, As) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = maps:size(As) + 1,
            {Idx, D#{atoms => As#{Atom => Idx}}}
    end.

dict_export(F, A, L, D0) ->
    {Idx, D1} = dict_atom(F, D0),
    D1#{exports => [{Idx, A, L} | maps:get(exports, D1)]}.

dict_local(F, A, L, D0) ->
    {Idx, D1} = dict_atom(F, D0),
    D1#{locals => [{Idx, A, L} | maps:get(locals, D1)]}.

dict_import(M, F, A, D0) ->
    {MI, D1} = dict_atom(M, D0),
    {FI, D2} = dict_atom(F, D1),
    Key = {MI, FI, A},
    Imps = maps:get(imports, D2),
    case maps:find(Key, Imps) of
        {ok, Idx} -> {Idx, D2};
        error ->
            Idx = maps:get(next_imp, D2),
            {Idx, D2#{imports => Imps#{Key => Idx}, next_imp => Idx + 1}}
    end.

dict_string(Bin, D) ->
    Pool = maps:get(strings, D),
    Off = byte_size(Pool),
    {Off, D#{strings => <<Pool/binary, Bin/binary>>}}.

dict_lambda(Lbl, NumFree, D) ->
    LMap = maps:get(lambda_map, D),
    case maps:find(Lbl, LMap) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = maps:get(next_lambda, D),
            Lams = [{Lbl, Idx, NumFree} | maps:get(lambdas, D)],
            {Idx, D#{lambda_map => LMap#{Lbl => Idx}, lambdas => Lams, next_lambda => Idx + 1}}
    end.

dict_literal(Lit, D) ->
    Key = case is_float(Lit) of
        true -> {bin, term_to_binary(Lit, [{minor_version, 2}, deterministic])};
        false -> {term, Lit}
    end,
    Lits = maps:get(literals, D),
    case maps:find(Key, Lits) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = maps:get(next_lit, D),
            {Idx, D#{literals => Lits#{Key => Idx}, next_lit => Idx + 1}}
    end.

dict_fname(Name, D) ->
    Fs = maps:get(fnames, D),
    case maps:find(Name, Fs) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = maps:size(Fs),
            {Idx, D#{fnames => Fs#{Name => Idx}}}
    end.

dict_line([], D) ->
    {0, D#{num_lines => maps:get(num_lines, D) + 1}};
dict_line([{location, File, Line} | _], D0) ->
    {FI, D1} = dict_fname(File, D0),
    Key = {FI, Line},
    Lines = maps:get(lines, D1),
    N = maps:get(num_lines, D1) + 1,
    case maps:find(Key, Lines) of
        {ok, Idx} -> {Idx, D1#{num_lines => N}};
        error ->
            Idx = maps:size(Lines) + 1,
            {Idx, D1#{lines => Lines#{Key => Idx}, num_lines => N}}
    end.

assemble_fns([], _ExpSet, D0, Acc) ->
    {EndOp, D1} = encode_instr(int_code_end, D0),
    {iolist_to_binary(lists:reverse([EndOp | Acc])), D1};
assemble_fns([{function, Name, Arity, Entry, Instrs} | Rest], ExpSet, D0, Acc) ->
    D1 = case sets:is_element({Name, Arity}, ExpSet) of
        true -> dict_export(Name, Arity, Entry, D0);
        false -> dict_local(Name, Arity, Entry, D0)
    end,
    {Acc2, D2} = assemble_instrs(Instrs, Acc, D1),
    assemble_fns(Rest, ExpSet, D2, Acc2).

assemble_instrs([], Acc, D) -> {Acc, D};
assemble_instrs([I | Rest], Acc, D0) ->
    {Bin, D1} = encode_instr(I, D0),
    assemble_instrs(Rest, [Bin | Acc], D1).

encode_instr({line, Loc}, D0) ->
    {Idx, D1} = dict_line(Loc, D0),
    enc_op(line, [Idx], D1);
encode_instr({bif, Bif, _Fail, [], Dst}, D) ->
    enc_op(bif0, [{extfunc, erlang, Bif, 0}, Dst], D);
encode_instr({bif, Bif, Fail, [A1, A2, A3], Dst}, D) ->
    enc_op(gc_bif3, [Fail, 0, {extfunc, erlang, Bif, 3}, A1, A2, A3, Dst], D);
encode_instr({bif, Bif, Fail, Args, Dst}, D) ->
    Arity = length(Args),
    Op = case Arity of 1 -> bif1; 2 -> bif2 end,
    enc_op(Op, [Fail, {extfunc, erlang, Bif, Arity} | Args ++ [Dst]], D);
encode_instr({gc_bif, Bif, Fail, Live, Args, Dst}, D) ->
    Arity = length(Args),
    Op = case Arity of 1 -> gc_bif1; 2 -> gc_bif2; 3 -> gc_bif3 end,
    enc_op(Op, [Fail, Live, {extfunc, erlang, Bif, Arity} | Args ++ [Dst]], D);
encode_instr({test, Cond, Fail, Live, [Ctx | Ops], Dst}, D) ->
    enc_op(Cond, [Fail, Ctx, Live | Ops ++ [Dst]], D);
encode_instr({test, Cond, Fail, Ops}, D) ->
    enc_op(Cond, [Fail | Ops], D);
encode_instr({make_fun3, {f, Lbl}, _, _, Dst, {list, Env}}, D0) ->
    {FunIdx, D1} = dict_lambda(Lbl, length(Env), D0),
    enc_op(make_fun3, [FunIdx, Dst, {list, Env}], D1);
encode_instr(Op, D) when is_atom(Op) ->
    enc_op(Op, [], D);
encode_instr(Tuple, D) when is_tuple(Tuple) ->
    [Name | Args] = tuple_to_list(Tuple),
    enc_op(Name, Args, D).

enc_op(Name, Args, D0) ->
    OpNum = opcode(Name, length(Args)),
    D1 = dict_op(OpNum, D0),
    enc_args(Args, D1, [OpNum]).

enc_args([], D, Acc) -> {Acc, D};
enc_args([A | Rest], D0, Acc) ->
    {Enc, D1} = enc_arg(A, D0),
    enc_args(Rest, D1, [Acc, Enc]).

%% BEAM Operand Tag Encoding: u=0, i=1, a=2, x=3, y=4, f=5, z=7
enc_arg({x, X}, D) -> {enc_val(3, X), D};
enc_arg({y, Y}, D) -> {enc_val(4, Y), D};
enc_arg({f, F}, D) -> {enc_val(5, F), D};
enc_arg(nil, D) -> {enc_val(2, 0), D};
enc_arg({atom, A}, D0) ->
    {Idx, D1} = dict_atom(A, D0),
    {enc_val(2, Idx), D1};
enc_arg({integer, N}, D) when N >= -(1 bsl 128) + 1, N < (1 bsl 128) ->
    {enc_val(1, N), D};
enc_arg({integer, N}, D) ->
    enc_lit(N, D);
enc_arg({float, F}, D) ->
    enc_lit(F, D);
enc_arg({literal, []}, D) -> {enc_val(2, 0), D};
enc_arg({literal, A}, D) when is_atom(A) -> enc_arg({atom, A}, D);
enc_arg({literal, N}, D) when is_integer(N) -> enc_arg({integer, N}, D);
enc_arg({literal, Term}, D) -> enc_lit(Term, D);
enc_arg({string, Bin}, D0) ->
    {Off, D1} = dict_string(Bin, D0),
    {enc_val(0, Off), D1};
enc_arg({extfunc, M, F, A}, D0) ->
    {Idx, D1} = dict_import(M, F, A, D0),
    {enc_val(0, Idx), D1};
enc_arg({list, Items}, D0) ->
    {EncItems, D1} = enc_list(Items, D0, []),
    {[enc_val(7, 1), enc_val(0, length(Items)) | EncItems], D1};
enc_arg({alloc, Items}, D) ->
    Bin = iolist_to_binary([enc_alloc_item(I) || I <- Items]),
    {[enc_val(7, 3), enc_val(0, length(Items)), Bin], D};
enc_arg({field_flags, Flags}, D) ->
    Bits = lists:foldl(fun(Fl, S) -> S bor flag_bit(Fl) end, 0, Flags),
    {enc_val(0, Bits), D};
enc_arg(N, D) when is_integer(N) ->
    {enc_val(0, N), D}.

enc_lit(Term, D0) ->
    {Idx, D1} = dict_literal(Term, D0),
    {[enc_val(7, 4), enc_val(0, Idx)], D1}.

enc_list([], D, Acc) -> {lists:reverse(Acc), D};
enc_list([H | T], D0, Acc) ->
    {Enc, D1} = enc_arg(H, D0),
    enc_list(T, D1, [Enc | Acc]).

enc_alloc_item({words, W}) -> [enc_val(0, 0), enc_val(0, W)];
enc_alloc_item({floats, F}) -> [enc_val(0, 1), enc_val(0, F)];
enc_alloc_item({funs, F}) -> [enc_val(0, 2), enc_val(0, F)].

flag_bit(little) -> 2;
flag_bit(signed) -> 4;
flag_bit(native) -> 16;
flag_bit(_) -> 0.

enc_val(Tag, N) when N < 0 ->
    enc_bytes(Tag, neg_bytes(N));
enc_val(Tag, N) when N < 16 ->
    (N bsl 4) bor Tag;
enc_val(Tag, N) when N < 2048 ->
    [((N bsr 3) band 224) bor Tag bor 8, N band 255];
enc_val(Tag, N) ->
    enc_bytes(Tag, pos_bytes(N)).

enc_bytes(Tag, Bytes) ->
    Len = iolist_size(Bytes),
    if
        Len =< 8 -> [((Len - 2) bsl 5) bor 24 bor Tag | Bytes];
        true -> [248 bor Tag, enc_val(0, Len - 9) | Bytes]
    end.

pos_bytes(N) ->
    Bin = binary:encode_unsigned(N),
    case Bin of
        <<0:1, _/bits>> -> Bin;
        <<1:1, _/bits>> -> [0, Bin]
    end.

neg_bytes(N) when N >= -32768 -> <<N:16>>;
neg_bytes(N) ->
    Bytes = byte_size(binary:encode_unsigned(-N)),
    Bin = <<N:Bytes/unit:8>>,
    case Bin of
        <<0:1, _/bits>> -> [255, Bin];
        <<1:1, _/bits>> -> Bin
    end.

%% Chunk Builders
build_atom_chunk(D) ->
    Sorted = lists:keysort(2, maps:to_list(maps:get(atoms, D))),
    Num = length(Sorted),
    Body = [[enc_val(0, byte_size(B)), B] || {A, _} <- Sorted, B <- [atom_to_binary(A, utf8)]],
    iff_chunk(<<"AtU8">>, <<-Num:32>>, Body).

build_import_chunk(D) ->
    Sorted = lists:keysort(2, maps:to_list(maps:get(imports, D))),
    Num = length(Sorted),
    Body = [<<M:32, F:32, A:32>> || {{M, F, A}, _} <- Sorted],
    iff_chunk(<<"ImpT">>, <<Num:32>>, Body).

build_export_chunk(D) ->
    Exps = lists:reverse(maps:get(exports, D)),
    Body = [<<F:32, A:32, L:32>> || {F, A, L} <- Exps],
    iff_chunk(<<"ExpT">>, <<(length(Exps)):32>>, Body).

build_local_chunk(D) ->
    Locs = lists:reverse(maps:get(locals, D)),
    Body = [<<F:32, A:32, L:32>> || {F, A, L} <- Locs],
    iff_chunk(<<"LocT">>, <<(length(Locs)):32>>, Body).

build_fun_chunk(D) ->
    case maps:get(lambdas, D) of
        [] -> [];
        Lams ->
            AllFns = maps:from_list([{L, {F, A}} || {F, A, L} <- maps:get(locals, D) ++ maps:get(exports, D)]),
            Sorted = lists:keysort(2, Lams),
            Body = [begin
                {F, A} = maps:get(Lbl, AllFns),
                <<F:32, A:32, Lbl:32, Idx:32, NumFree:32, 0:32>>
            end || {Lbl, Idx, NumFree} <- Sorted],
            iff_chunk(<<"FunT">>, <<(length(Sorted)):32>>, Body)
    end.

build_lit_chunk(D) ->
    Lits = maps:get(literals, D),
    case maps:size(Lits) of
        0 -> [];
        Num ->
            Sorted = lists:keysort(2, maps:to_list(Lits)),
            Body = [begin
                Bin = case K of
                    {bin, B} -> B;
                    {term, T} -> term_to_binary(T, [{minor_version, 2}, deterministic])
                end,
                [<<(byte_size(Bin)):32>>, Bin]
            end || {K, _} <- Sorted],
            %% OTP 28/29 uncompressed literal chunk format (0:32 header)
            iff_chunk(<<"LitT">>, <<0:32, Num:32>>, Body)
    end.

build_line_chunk(D) ->
    NumLineInstrs = maps:get(num_lines, D),
    FnamesSorted = lists:keysort(2, maps:to_list(maps:get(fnames, D))),
    [_ | ExtraFnames] = [Name || {Name, _} <- FnamesSorted],
    FnamesBin = iolist_to_binary([begin
        B = unicode:characters_to_binary(F),
        <<(byte_size(B)):16, B/binary>>
    end || F <- ExtraFnames]),
    LinesSorted = lists:keysort(2, maps:to_list(maps:get(lines, D))),
    LineItems = enc_line_items([Key || {Key, _} <- LinesSorted], 0),
    LinesBin = iolist_to_binary(LineItems),
    Body = <<0:32, 0:32, NumLineInstrs:32, (length(LinesSorted)):32, (length(ExtraFnames)):32,
             LinesBin/binary, FnamesBin/binary>>,
    iff_chunk(<<"Line">>, Body).

enc_line_items([], _) -> [];
enc_line_items([{F, L} | T], F) -> [enc_val(1, L) | enc_line_items(T, F)];
enc_line_items([{F, L} | T], _) -> [enc_val(2, F), enc_val(1, L) | enc_line_items(T, F)].

build_recs_chunk([], D) -> {[], D};
build_recs_chunk(Recs, D0) ->
    {Encoded, D1} = lists:mapfoldl(fun({Name, IsExp, Fs}, Da) ->
        DefItems = lists:append([case Def of
            none -> [{atom, F}, 0];
            Val -> [{atom, F}, {literal, Val}]
        end || {F, Def} <- Fs]),
        enc_op(call_last, [{atom, Name}, {atom, IsExp}, {list, DefItems}], Da)
    end, D0, Recs),
    NumFields = lists:sum([length(Fs) || {_, _, Fs} <- Recs]),
    Body = <<0:32, (length(Recs)):32, NumFields:32, (iolist_to_binary(Encoded))/binary>>,
    {iff_chunk(<<"Recs">>, Body), D1}.

iff_chunk(Id, Content) ->
    Bin = iolist_to_binary(Content),
    Sz = byte_size(Bin),
    [<<Id/binary, Sz:32>>, Bin, pad4(Sz)].

iff_chunk(Id, Head, Content) ->
    Bin = iolist_to_binary([Head, Content]),
    Sz = byte_size(Bin),
    [<<Id/binary, Sz:32>>, Bin, pad4(Sz)].

pad4(Sz) ->
    case Sz rem 4 of
        0 -> <<>>;
        R -> binary:copy(<<0>>, 4 - R)
    end.

module_md5(Chunks) ->
    Data = [D || <<_:4/binary, Sz:32, D:Sz/binary, _/binary>> <- Chunks],
    erlang:md5(Data).

patch_fun_uniq(Chunks, MD5) ->
    <<Uniq:27, _:101/bits>> = MD5,
    [case C of
        <<"FunT", Keep:8/binary, Tab/binary>> ->
            <<"FunT", Keep/binary, (patch_fun_entries(Tab, Uniq, <<>>))/binary>>;
        _ -> C
    end || C <- Chunks].

patch_fun_entries(<<>>, _, Acc) -> Acc;
patch_fun_entries(<<Keep:20/binary, 0:32, Rest/binary>>, Uniq, Acc) ->
    patch_fun_entries(Rest, Uniq, <<Acc/binary, Keep/binary, Uniq:32>>).

%% OTP 29 BEAM Opcode Table (from genop.tab)
opcode(label, 1) -> 1;
opcode(func_info, 3) -> 2;
opcode(int_code_end, 0) -> 3;
opcode(call, 2) -> 4;
opcode(call_last, 3) -> 5;
opcode(call_only, 2) -> 6;
opcode(call_ext, 2) -> 7;
opcode(call_ext_last, 3) -> 8;
opcode(bif0, 2) -> 9;
opcode(bif1, 4) -> 10;
opcode(bif2, 5) -> 11;
opcode(allocate, 2) -> 12;
opcode(allocate_heap, 3) -> 13;
opcode(test_heap, 2) -> 16;
opcode(deallocate, 1) -> 18;
opcode(return, 0) -> 19;
opcode(send, 0) -> 20;
opcode(remove_message, 0) -> 21;
opcode(timeout, 0) -> 22;
opcode(loop_rec, 2) -> 23;
opcode(loop_rec_end, 1) -> 24;
opcode(wait, 1) -> 25;
opcode(wait_timeout, 2) -> 26;
opcode(is_lt, 3) -> 39;
opcode(is_ge, 3) -> 40;
opcode(is_eq, 3) -> 41;
opcode(is_ne, 3) -> 42;
opcode(is_eq_exact, 3) -> 43;
opcode(is_ne_exact, 3) -> 44;
opcode(is_integer, 2) -> 45;
opcode(is_float, 2) -> 46;
opcode(is_number, 2) -> 47;
opcode(is_atom, 2) -> 48;
opcode(is_pid, 2) -> 49;
opcode(is_reference, 2) -> 50;
opcode(is_port, 2) -> 51;
opcode(is_nil, 2) -> 52;
opcode(is_binary, 2) -> 53;
opcode(is_list, 2) -> 55;
opcode(is_nonempty_list, 2) -> 56;
opcode(is_tuple, 2) -> 57;
opcode(test_arity, 3) -> 58;
opcode(select_val, 3) -> 59;
opcode(select_tuple_arity, 3) -> 60;
opcode(jump, 1) -> 61;
opcode('catch', 2) -> 62;
opcode(catch_end, 1) -> 63;
opcode(move, 2) -> 64;
opcode(get_list, 3) -> 65;
opcode(get_tuple_element, 3) -> 66;
opcode(put_list, 3) -> 69;
opcode(badmatch, 1) -> 72;
opcode(if_end, 0) -> 73;
opcode(case_end, 1) -> 74;
opcode(call_fun, 1) -> 75;
opcode(is_function, 2) -> 77;
opcode(call_ext_only, 2) -> 78;
opcode('try', 2) -> 104;
opcode(try_end, 1) -> 105;
opcode(try_case, 1) -> 106;
opcode(try_case_end, 1) -> 107;
opcode(raise, 2) -> 108;
opcode(apply, 1) -> 112;
opcode(apply_last, 2) -> 113;
opcode(is_boolean, 2) -> 114;
opcode(is_function2, 3) -> 115;
opcode(bs_get_integer2, 7) -> 117;
opcode(bs_get_float2, 7) -> 118;
opcode(bs_get_binary2, 7) -> 119;
opcode(bs_skip_bits2, 5) -> 120;
opcode(bs_test_tail2, 3) -> 121;
opcode(gc_bif1, 5) -> 124;
opcode(gc_bif2, 6) -> 125;
opcode(is_bitstr, 2) -> 129;
opcode(bs_match_string, 4) -> 132;
opcode(bs_get_utf8, 5) -> 138;
opcode(bs_get_utf16, 5) -> 140;
opcode(bs_get_utf32, 5) -> 142;
opcode(on_load, 0) -> 149;
opcode(gc_bif3, 7) -> 152;
opcode(line, 1) -> 153;
opcode(put_map_assoc, 5) -> 154;
opcode(put_map_exact, 5) -> 155;
opcode(is_map, 2) -> 156;
opcode(has_map_fields, 3) -> 157;
opcode(get_map_elements, 3) -> 158;
opcode(is_tagged_tuple, 4) -> 159;
opcode(build_stacktrace, 0) -> 160;
opcode(raw_raise, 0) -> 161;
opcode(get_hd, 2) -> 162;
opcode(get_tl, 2) -> 163;
opcode(put_tuple2, 2) -> 164;
opcode(bs_get_tail, 3) -> 165;
opcode(bs_start_match3, 4) -> 166;
opcode(bs_get_position, 3) -> 167;
opcode(bs_set_position, 2) -> 168;
opcode(swap, 2) -> 169;
opcode(make_fun3, 3) -> 171;
opcode(init_yregs, 1) -> 172;
opcode(bs_create_bin, 6) -> 177;
opcode(nif_start, 0) -> 179;
opcode(badrecord, 1) -> 180;
opcode(bif3, 6) -> 185;
opcode(is_any_native_record, 2) -> 186;
opcode(is_native_record, 4) -> 187;
opcode(get_record_elements, 3) -> 188;
opcode(put_record, 6) -> 189;
opcode(is_record_accessible, 3) -> 190;
opcode(get_record_field, 5) -> 191.
