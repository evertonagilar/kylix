%%%-------------------------------------------------------------------
%%% Kylix Compiler - File 3 of 3: Back-End (BEAM Codegen, IFF Assembler, CLI)
%%% Emits deterministic Erlang/OTP 29 .beam bytecode directly.
%%%-------------------------------------------------------------------
-module(kylix_beam).
-export([compile_file/1, compile_file/2, compile_string/3, compile_forms/2,
         erl_file/2, erl_forms/2, erl_module/4, warnings/2, werror/2, format_error/1, emit/2, main/1]).

%% ===================================================================
%% Types: the code before and after its registers
%% ===================================================================

-type fa() :: kylix_front:fa().
-type ir() :: kylix_mid:ir().
-type ir_clause() :: kylix_mid:ir_clause().
%% g_test: a test that a `case` becomes, whose operands are in their places already.
-type ir_guard() :: kylix_mid:ir_guard() | {g_test, atom(), [operand()]}.
-type ir_pattern() :: kylix_mid:ir_pattern().
-type compile_opt() :: atom() | {atom(), atom() | integer() | boolean() | binary() | charlist() | [atom() | tuple()] | tuple()} | {kylix_chunks, [{binary(), binary()}], [literal_val()]}.
-type literal_val() :: atom() | number() | bitstring() | [literal_val()] | tuple() | #{literal_val() => literal_val()}.
-type error_reason() :: atom() | binary() | charlist() | tuple().
-type opts() :: [compile_opt()].
%% With to_asm, what beam_validator reads takes the place of the binary.
-type asm_module() :: {module(), [fa()], [{atom(), literal_val()}], map(), [tuple()], label()}.
-type compiled() :: {ok, module()} | {ok, module(), binary() | asm_module()} | {error, Reason :: error_reason()}.
%% As compile:file/2 of the OTP.
-type otp_result() :: {ok, module()} | {ok, module(), binary() | asm_module() | []} | {ok, module(), binary() | asm_module(), []}
    | {error, [{file:filename(), [{pos_integer(), module(), error_reason()}]}], []} | error.

-type label() :: non_neg_integer().
%% An instruction of the BEAM, or one of those that exist only until `finish`: moves, no_clause, protect, deallocate_f...
-type instr() :: atom() | tuple().
-type code() :: [instr()].
%% The generator gives each value a Y register of its own: a number, or {tmp_y, N}. Those of a `try` are {try_y, Depth}.
-type value() :: integer() | {tmp_y, integer()}.
-type operand() :: nil | {atom(), literal_val()}.
%% Where the clauses of a `case` meet: the label, and the register with their result.
-type meeting() :: {label(), value()}.
%% The state of the generator. The code is there in reverse order, until the function ends.
-type gen() :: #{mod := module(), file := file:filename(), func_labels := #{fa() => {Fail :: label(), Entry :: label()}}, fail_lbl := label(),
    entry_lbl := label(), name := atom(), line := non_neg_integer(), arity := arity(), param_ys := [value()], var_map := #{kylix_mid:var_id() => value()},
    next_y := non_neg_integer(), try_depth := non_neg_integer(), max_try := non_neg_integer(), next_lbl := label(), code := code()}.
-type function_code() :: {function, atom(), arity(), Entry :: label(), code()}.

%% What the tests have found out: see "What the tests before have found out".
-type facts() :: #{literal_val() => literal_val()}.
-type position() :: [literal_val()].
-type known() :: {Depth :: non_neg_integer(), facts(), Before :: none | known(), {Matching :: literal_val(), position(), #{literal_val() => position() | true}}}.
-type known_at() :: #{label() => known()}.
%% The code after each label, where each register is read, and the options of known_facts/2.
-type code_at() :: #{literal_val() => literal_val()}.
%% The parameters that a function takes as a match context, by its label.
-type params() :: #{label() => [arity()]}.
-type call() :: {From :: label(), To :: label(), #{arity() => boolean() | {param, arity()}}}.

%% The allocation of registers. A register is a number for a value, and {x, N} for an X.
-type reg() :: value() | {x, non_neg_integer()}.
-type live() :: #{reg() => true}.
-type framed() :: {instr(), Frame :: boolean()}.
-type lived() :: {instr(), Frame :: boolean(), Live :: live(), Kept :: live()}.
-type stack() :: all | live().
%% A value before the frame starts, and after.
-type place() :: {v, integer()} | {s, integer()} | {x, non_neg_integer()}.
-type conflicts() :: #{place() => [[place()]]}.
-type hints() :: #{place() => [place()]}.
-type colors() :: #{place() => non_neg_integer()}.
-type valid() :: #{non_neg_integer() => true}.
-type registers() :: #{x := #{integer() => non_neg_integer()}, y := #{integer() => non_neg_integer()}, stack := stack(), slots := non_neg_integer(),
    tags := non_neg_integer(), at := #{label() => valid()}}.

%% The tables of a .beam while its code is encoded.
-type dict() :: #{atoms := #{atom() => pos_integer()}, exports := [tuple()], locals := [tuple()], imports := map(), next_imp := non_neg_integer(),
    strings := binary(), lambdas := [tuple()], lambda_map := map(), next_lambda := non_neg_integer(), literals := map(), next_lit := non_neg_integer(),
    fnames := map(), lines := map(), num_lines := non_neg_integer(), highest_op := pos_integer()}.

%% ===================================================================
%% Public Driver API & CLI
%% ===================================================================

-spec compile_file(file:filename()) -> compiled().
compile_file(File) ->
    compile_file(File, []).

-spec compile_file(file:filename() | module(), opts()) -> compiled().
compile_file(File, Opts) ->
    FilePath = resolve_erl_file(File),
    case filename:extension(FilePath) of
        [$., $S] -> assemble_file(FilePath, Opts);
        ".S" -> assemble_file(FilePath, Opts);
        _ ->
            case kylix_front:parse_file(FilePath, Opts) of
                {ok, ModAST} ->
                    case filename:extension(FilePath) of
                        ".erl" -> compile_erl_file(ModAST, FilePath, Opts);
                        [$., $e, $r, $l] -> compile_erl_file(ModAST, FilePath, Opts);
                        _ -> compile_ast(ModAST, Opts)
                    end;
                Err -> Err
            end
    end.

-spec compile_erl_file(kylix_front:module_ast(), file:filename(), opts()) -> compiled().
compile_erl_file(ModAST, File, Opts) ->
    case epp:parse_file(File, epp_opts(Opts)) of
        {ok, Forms} -> compile_ast(ModAST, with_kspc_opts(Forms, Opts));
        {error, Reason} -> {error, {parse_kspc, File, Reason}}
    end.

%% BEAM assembly, as in erlc +from_asm.
-spec assemble_file(file:filename(), opts()) -> compiled().
assemble_file(File, Opts) ->
    case file:consult(File) of
        {ok, [{module, Mod}, {exports, Exports}, {attributes, Attrs}, {labels, NumLabels} | Code]} ->
            Bin = assemble_module(Mod, File, Exports, Attrs, [], asm_functions(Code), NumLabels, Opts),
            write_beam(Mod, Bin, Opts);
        {ok, _} -> {error, {bad_assembly, File}};
        {error, Reason} -> {error, {File, Reason}}
    end.

-spec asm_functions([instr()]) -> [function_code()].
asm_functions([]) -> [];
asm_functions([{function, Name, Arity, Entry} | Rest]) ->
    {Is, Next} = lists:splitwith(I -> element(1, I) !== function, [as_tuple(I) || I <- Rest]),
    [{function, Name, Arity, Entry, [I || I <- Is, element(1, I) !== '%']} | asm_functions(Next)].

-spec as_tuple(instr()) -> tuple().
as_tuple(I) when is_atom(I) -> {I};
as_tuple({bif, raise, _Fail, [Stack, Reason], _Dst}) -> {raise, Stack, Reason};
as_tuple(I) -> I.

-spec compile_string(charlist(), file:filename(), opts()) -> compiled().
compile_string(Src, File, Opts) ->
    case kylix_front:parse_string(Src, File, Opts) of
        {ok, ModAST} -> compile_ast(ModAST, Opts);
        Err -> Err
    end.

-spec compile_forms([tuple()], opts()) -> compiled().
compile_forms(AbsForms, Opts) ->
    case kylix_front:parse_abs_forms(AbsForms, Opts) of
        {ok, ModAST} -> compile_ast(ModAST, Opts);
        Err -> Err
    end.

%% Standard OTP compile:file/2 & compile:forms/2 compatible return values (for rebar3 / erlc / qlc)
-spec erl_file(file:filename() | module(), opts() | compile_opt()) -> otp_result().
erl_file(File, Opts0) ->
    Opts = normalize_opts(Opts0),
    FilePath = resolve_erl_file(File),
    Res = compile_file(FilePath, Opts),
    format_compile_res(Res, unicode:characters_to_list(FilePath), Opts).

-spec erl_forms([tuple()], opts() | compile_opt()) -> otp_result().
erl_forms(AbsForms, Opts0) ->
    Opts = [binary | normalize_opts(Opts0)],
    Res = compile_forms(AbsForms, Opts),
    format_compile_res(Res, [$n, $o, $f, $i, $l, $e], Opts).

%% The code generator behind OTP's own compile module, which has done the rest:
%% options, preprocessor, parse transforms, lint and the additional chunks.
-spec erl_module([tuple()], Chunks :: [{binary(), binary()}], CompileInfo :: [literal_val()], opts()) -> {ok, binary() | asm_module()} | {error, Reason :: error_reason()}.
erl_module(Forms, Chunks, CompileInfo, Opts0) ->
    AllChunks = with_kspc_chunks(Forms, Chunks),
    Opts = [binary, {kylix_chunks, AllChunks, CompileInfo} | [O || O <- Opts0, not is_tuple(O) orelse element(1, O) !== parse_transform]],
    case compile_forms(Forms, Opts) of
        {ok, _, Bin} -> {ok, Bin};
        {error, _} = Err -> Err
    end.

-spec epp_opts(opts()) -> [compile_opt()].
epp_opts(Opts) ->
    Includes = [from {i, Dir} in Opts select Dir],
    Macros = [from {d, Name, Value} in Opts select {Name, Value}] ++ [from {d, Name} in Opts select Name],
    [{includes, Includes}, {macros, Macros}].

-spec with_kspc_chunks([tuple()], [{binary() | erlang:string(), binary()}]) -> [{binary(), binary()}].
with_kspc_chunks(Forms, Chunks) ->
    Chunk = {<<"KSpc">>, term_to_binary(kspc(Forms), [compressed, deterministic])},
    [Chunk | [C || {Id, _} = C <- Chunks, Id !== <<"KSpc">>, Id !== "KSpc"]].

-spec with_kspc_opts([tuple()], opts()) -> opts().
with_kspc_opts(Forms, Opts) ->
    Chunk = {<<"KSpc">>, term_to_binary(kspc(Forms), [compressed, deterministic])},
    case lists:keyfind(kylix_chunks, 1, Opts) of
        {kylix_chunks, Chunks, CompileInfo} ->
            [{kylix_chunks, [Chunk | [C || {Id, _} = C <- Chunks, Id !== <<"KSpc">>, Id !== "KSpc"]], CompileInfo} |
                lists:keydelete(kylix_chunks, 1, Opts)];
        false -> [{kylix_chunks, [Chunk], []} | Opts]
    end.

-spec kspc([tuple()]) -> [tuple()].
kspc(Forms) ->
    Mod = case [from {attribute, _, module, M} in Forms select M] of [M | _] -> M; [] -> undefined end,
    Exports = lists:append([from {attribute, _, export, FAs} in Forms select FAs]),
    Kept = [from {attribute, _, Kind, Value} = Form in Forms
            where kspc_keep(Kind, Value, Mod, Exports)
            select erl_parse:map_anno(fun(_) -> 0 end, Form)],
    IsKs = lists:any(fun
        ({attribute, _, file, {File, _}}) when is_list(File) -> lists:suffix([$., $k, $s], File);
        (_) -> false
    end, Forms),
    Hash = erlang:md5(term_to_binary({Exports, Kept}, [deterministic])),
    [{attribute, 0, kylix_interface, {IsKs, Hash}} | Kept].

-spec kspc_keep(atom(), literal_val(), module(), [fa()]) -> boolean().
kspc_keep(export_type, _, _, _) -> true;
kspc_keep(spec, {{F, A}, _}, _, Exports) -> {F, A} in Exports;
kspc_keep(spec, {{M, F, A}, _}, M, Exports) -> {F, A} in Exports;
kspc_keep(Kind, _, _, _) -> Kind in [type, opaque, nominal, record, kylix_type, type_helper].

%% What the official compiler finds after erl_lint, with its own passes, and what the types say. Nobody pays for it
%% when the warnings are not wanted, as when a program compiles something while it runs.
-spec warnings([tuple()], opts()) -> [{file:filename(), [tuple()]}].
warnings(Forms, Opts) ->
    case lists:any(O -> O in Opts, [report_warnings, return_warnings, warnings_as_errors, type_errors]) of
        false -> [];
        true ->
            Core = nowarn_core in Opts ? [] : core_warnings(Forms, Opts),
            %% The two find some of the same errors. With type_errors those of types count, so they stay.
            Seen = [{File, line(L)} || type_errors not in Opts, {File, Ws} <- Core, {L, _, {Kind, _}} <- Ws, Kind === failed orelse Kind === nomatch],
            Core ++ [{File, [W || {L, _, _} = W <- Ws, {File, line(L)} not in Seen]} || {File, Ws} <- kylix_mid:type_warnings(Forms, Opts)]
    end.

-spec core_warnings([tuple()], opts()) -> [{file:filename(), [tuple()]}].
core_warnings(Forms, Opts) ->
    try
        {ok, Core, Ws1} = v3_core:module(erl_expand_records:module(Forms, Opts), Opts),
        {ok, Folded, Ws2} = sys_core_fold:module(Core, Opts),
        {ok, _, Ws3} = beam_core_to_ssa:module(Folded, Opts),
        Ws1 ++ Ws2 ++ Ws3
    catch _:_ -> []
    end.

-spec line(erl_anno:location() | integer()) -> erl_anno:location() | integer().
line({L, _}) -> L;
line(L) -> L.

%% A warning about types does not stop a build that warnings_as_errors watches: type_errors does. One about a slow
%% construction never stops it: the program is right.
-spec werror([{file:filename(), [tuple()]}], opts()) -> boolean().
werror(Warnings, Opts) ->
    {Types, Others} = lists:append([Ws || {_, Ws} <- Warnings]).partition(({_, M, _}) -> M === kylix_mid),
    [W || {_, _, D} = W <- Types, element(1, D) not in [slow, missing]] !== [] andalso type_errors in Opts orelse Others !== [] andalso warnings_as_errors in Opts.

-spec format_error(error_reason()) -> iolist().
format_error(Reason) ->
    io_lib:format("~p", [Reason]).

-spec resolve_erl_file(file:filename() | module()) -> file:filename().
resolve_erl_file(File) when is_atom(File) ->
    resolve_erl_file(atom_to_list(File));
resolve_erl_file(File) when is_list(File) ->
    case filelib:is_regular(File) of
        true -> File;
        false ->
            WithExt = unicode:characters_to_list([File, ".erl"]),
            case filelib:is_regular(WithExt) of
                true -> WithExt;
                false -> File
            end
    end.

-spec normalize_opts(opts() | compile_opt()) -> opts().
normalize_opts(Opts) when is_list(Opts) -> Opts;
normalize_opts(Opt) -> [Opt].

-spec format_compile_res(compiled(), file:filename(), opts()) -> otp_result().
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
    case report in Opts orelse report_errors in Opts of
        true -> io:format("~s: kylix error: ~p~n", [File, Reason]);
        false -> ok
    end,
    case return in Opts orelse return_errors in Opts of
        true -> {error, [{File, [{1, kylix_beam, Reason}]}], []};
        false -> error
    end.

-spec want_warnings(opts()) -> boolean().
want_warnings(Opts) ->
    return in Opts orelse return_warnings in Opts.

-spec compile_ast(kylix_front:module_ast(), opts()) -> compiled().
compile_ast(ModAST, Opts) ->
    case kylix_mid:lower(ModAST, Opts) of
        {ok, IRMod} ->
            Mod = IRMod.module,
            case strong_validation in Opts of
                true -> {ok, Mod};
                false ->
                    {ok, BeamBin} = emit(IRMod, Opts),
                    write_beam(Mod, BeamBin, Opts)
            end;
        Err -> Err
    end.

-spec write_beam(module(), binary() | asm_module(), opts()) -> compiled().
write_beam(Mod, BeamBin, Opts) ->
    case binary in Opts of
        true -> {ok, Mod, BeamBin};
        false ->
            OutDir = proplists:get_value(outdir, Opts, [$.]),
            OutFile = filename:join(OutDir, unicode:characters_to_list([atom_to_list(Mod), ".beam"])),
            ok = filelib:ensure_dir(OutFile),
            case file:write_file(OutFile, BeamBin) of
                ok -> {ok, Mod};
                {error, R} -> {error, {write_beam, OutFile, R}}
            end
    end.

-spec main([charlist()]) -> ok.
main(Args) ->
    case [unicode:characters_to_binary(A) || A <- Args] of
        ["--version"] -> io:format("Kylix 1.0.5 (Erlang/OTP ~s compatible)~n", [erlang:system_info(otp_release)]);
        ["-v"] -> io:format("Kylix 1.0.5 (Erlang/OTP ~s compatible)~n", [erlang:system_info(otp_release)]);
        _ ->
            {Opts, Files} = parse_cli_args(Args, [], []),
            Results = [compile_file(F, Opts) || F <- Files],
            case [E || {error, _} = E <- Results] of
                [] -> ok;
                Errs ->
                    Errs.foreach(E -> io:format(standard_error, "kylix error: ~p~n", [E])),
                    halt(1)
            end
    end.

-spec parse_cli_args([charlist()], opts(), [charlist()]) -> {opts(), Files :: [charlist()]}.
parse_cli_args([], Opts, Files) -> {Opts.reverse(), Files.reverse()};
parse_cli_args([Flag, Dir | T], Opts, Files) when Flag =:= [$-, $o]; Flag =:= "-o" -> parse_cli_args(T, [{outdir, Dir} | Opts], Files);
parse_cli_args([Flag, Dir | T], Opts, Files) when Flag =:= [$-, $I]; Flag =:= "-I" -> parse_cli_args(T, [{i, Dir} | Opts], Files);
parse_cli_args([[$-, $D | Def] | T], Opts, Files) ->
    Opt = case string:split(Def, "=") of
        [K, V] -> {d, list_to_atom(K), V};
        [K] -> {d, list_to_atom(K)}
    end,
    parse_cli_args(T, [Opt | Opts], Files);
parse_cli_args([<<"-D", Def/binary>> | T], Opts, Files) ->
    Opt = case string:split(unicode:characters_to_list(Def), "=") of
        [K, V] -> {d, list_to_atom(K), V};
        [K] -> {d, list_to_atom(K)}
    end,
    parse_cli_args(T, [Opt | Opts], Files);
parse_cli_args([File | T], Opts, Files) -> parse_cli_args(T, Opts, [File | Files]).

%% ===================================================================
%% 1. IR -> BEAM Assembly Code Generator
%% ===================================================================

-spec emit(kylix_mid:ir_module(), opts()) -> {ok, binary() | asm_module()}.
emit(IRMod, Opts) ->
    Mod = IRMod.module,
    File = IRMod.file,
    Fns = IRMod.functions,
    Exports = IRMod.exports,
    Attrs = IRMod.attrs,
    NativeRecs = IRMod.native_records,
    OnLoad = IRMod.on_load,
    Nifs = IRMod.nifs,

    %% Pre-assign fail and entry labels for all functions so local calls & funs can reference them
    {FuncLabels, NextLbl0} = lists:foldl(fun(#{name := N, arity := A}, {Map, L}) ->
        {Map#{{N, A} => {L, L + 1}}, L + 2}
    end, {#{}, 1}, Fns),

    {Codes, NextLbl1} = lists:mapfoldl(fun(Fn, Lbl0) ->
        St = gen_function(Fn, Mod, maps:get(file, Fn, File), FuncLabels, Lbl0),
        {St, St.next_lbl}
    end, NextLbl0, Fns),
    Always = case OnLoad === undefined andalso Nifs === [] of
        true -> binary_params(Codes, Exports);
        false -> #{}
    end,
    Contexts = maps:from_list([{St.entry_lbl, Vs} || St <- Codes, [_ | _] = Vs <- [context_params(St, Always)]]),
    {AsmFns, FinalLbl} = lists:mapfoldl(fun(St, Lbl0) ->
        finish_function(St, Contexts, Always, OnLoad, Nifs, Lbl0)
    end, NextLbl1, Codes),

    case to_asm in Opts of
        %% With binary, as in compile(3): what beam_validator checks.
        true ->
            Records = [{N, E, [{F, V} || {F, V} <- Fs]} || {N, E, Fs} <- NativeRecs],
            {ok, {Mod, Exports, Attrs, #{records => Records}, [as_asm(F, Contexts) || F <- AsmFns], FinalLbl}};
        false -> {ok, assemble_module(Mod, File, Exports, Attrs, NativeRecs, AsmFns, FinalLbl, [{inlined, IRMod.inlined} | Opts])}
    end.

%% As beam_asm expects it: it adds on_load, and parameters that may be match contexts are declared.
-spec as_asm(function_code(), params()) -> function_code().
as_asm({function, Name, Arity, Entry, Is}, Contexts) ->
    Accept = [{'%', {var_info, {x, V}, [accepts_match_context]}} || V <- maps:get(Entry, Contexts, [])],
    {function, Name, Arity, Entry, lists:append([case I of
        {label, Entry} -> [I | Accept];
        on_load -> [];
        {get_record_field, Fail, Src, Id, Field, Dst} -> [{bif, get_record_field, Fail, [Src, Id, Field], Dst}];
        {test, bs_test_unit, Fail, [Ctx, U]} -> [{bs_match, Fail, Ctx, {commands, [{ensure_at_least, 0, U}]}}];
        _ -> [I]
    end || I <- Is])}.

%% The code of a function in the order of its instructions, before registers
-spec gen_function(kylix_mid:ir_function(), module(), file:filename(), #{fa() => {label(), label()}}, label()) -> gen().
gen_function(#{name := Name, arity := Arity, line := Line, params := Params, body := Body}, Mod, File, FuncLabels, NextLbl0) ->
    {FailLbl, EntryLbl} = maps:get({Name, Arity}, FuncLabels),
    {ParamYs, VarMap} = lists:mapfoldl(({Y, PId}, VM) -> {Y, VM#{PId => Y}}, #{}, lists:enumerate(0, Params)),
    St0 = #{
        mod => Mod,
        file => File,
        func_labels => FuncLabels,
        fail_lbl => FailLbl,
        entry_lbl => EntryLbl,
        name => Name,
        line => Line,
        arity => Arity,
        param_ys => ParamYs,
        var_map => VarMap,
        next_y => Arity,
        try_depth => 0,
        max_try => 0,
        next_lbl => NextLbl0,
        code => []
    },
    St1 = gen_expr(Body, true, St0),
    St1#{code := no_copies(reached(St1.code.reverse(), true), Arity)}.

%% A register that is only a copy of another one, when each gets its value in one place: all that reads
%% it reads the other. Each copy would be one more owner of the value, that then cannot change in place.
-spec no_copies(code(), arity()) -> code().
no_copies(Code, Arity) ->
    Defs = lists:foldl(fun(I, Acc) ->
        lists:foldl((Y, A) -> A#{Y => maps:get(Y, A, 0) + 1}, Acc, [reg_id(D) || {y, D} <- element(2, uses_defs(I))])
    end, #{I => 1 || I <- lists:seq(0, Arity - 1)}, Code),
    Once = fun(R) -> maps:get(R, Defs, 0) === 1 end,
    case lists:foldl(fun
        ({move, {y, S0}, {y, D0}}, Acc) ->
            {S, D} = {reg_id(S0), reg_id(D0)},
            S !== D andalso Once(S) andalso Once(D) ? Acc#{D => maps:get(S, Acc, {y, S})} : Acc;
        (_, Acc) -> Acc
    end, #{}, Code) of
        Same when map_size(Same) === 0 -> Code;
        Same -> [same(I, Same) || I <- Code, case I of {move, _, {y, D}} -> not is_map_key(reg_id(D), Same); _ -> true end]
    end.

%% Without what comes after an instruction that never goes on. A copy by way of {x,0} is made direct.
-spec reached(code(), Reached :: boolean()) -> code().
reached([{move, {y, _} = S, {x, 0} = X}, {move, X, D} | T], true) -> [{move, S, X} | reached([{move, S, D} | T], true)];
reached([{label, _} = I | T], _) -> [I | reached(T, true)];
reached([{Op, _} = I | T], Reached) when Op in [protect, unprotect] -> [I | reached(T, Reached)];
reached([I | T], true) -> [I | reached(T, falls(I))];
reached([_ | T], false) -> reached(T, false);
reached([], _) -> [].

-spec same(T, #{value() => tuple()}) -> T when T :: term().
same({y, Y} = R, Same) -> maps:get(reg_id(Y), Same, R);
same({literal, _} = L, _) -> L;
same({_, V} = T, _) when is_integer(V); is_atom(V) -> T;
same(T, Same) when is_tuple(T) -> list_to_tuple(same(tuple_to_list(T), Same));
same([H | T], Same) -> [same(H, Same) | same(T, Same)];
same(T, _) -> T.

-spec finish_function(gen(), params(), Always :: params(), OnLoad :: undefined | fa(), Nifs :: [fa()], label()) -> {function_code(), label()}.
finish_function(#{name := Name, arity := Arity, line := Line, mod := Mod, file := File, code := Code, fail_lbl := FailLbl, entry_lbl := EntryLbl,
                  max_try := Tags, next_y := NextY}, Contexts, Always, OnLoad, Nifs, NextLbl0) ->
    Known = known_facts(Code, #{contexts => Contexts, mine => maps:get(EntryLbl, Contexts, []), always => maps:get(EntryLbl, Always, []), next_y => NextY}),
    {BodyCode, NextLbl} = allocate_registers(Known, Arity, Tags, NextLbl0),
    OnLoadInstr = case OnLoad of
        {Name, 0} -> [on_load];
        _ -> []
    end,
    NifInstr = case {Name, Arity} in Nifs of
        true -> [nif_start];
        false -> []
    end,
    Header = [
        {label, FailLbl},
        {line, line_loc(File, Line)},
        {func_info, {atom, Mod}, {atom, Name}, Arity},
        {label, EntryLbl}
    ] ++ OnLoadInstr ++ NifInstr,
    {{function, Name, Arity, EntryLbl, Header ++ BodyCode}, NextLbl}.

-spec push_try(gen()) -> {{try_y, non_neg_integer()}, gen()}.
push_try(St) ->
    D = St.try_depth,
    ND = D + 1,
    MT = max(St.max_try, ND),
    {{try_y, D}, St#{try_depth => ND, max_try => MT}}.

-spec pop_try(gen()) -> gen().
pop_try(St) ->
    St#{try_depth => St.try_depth - 1}.

-spec line_loc(file:filename(), non_neg_integer()) -> [{location, file:filename(), pos_integer()}].
line_loc(_File, 0) -> [];
line_loc(File, L) -> [{location, File, L}].

-spec emit_i(instr(), gen()) -> gen().
emit_i(Instr, St) ->
    St#{code => [Instr | St.code]}.

-spec emit_is(code(), gen()) -> gen().
emit_is(Instrs, St) ->
    St#{code => Instrs.reverse() ++ St.code}.

-spec new_lbl(gen()) -> {label(), gen()}.
new_lbl(St) ->
    L = St.next_lbl,
    {L, St#{next_lbl => L + 1}}.

%% The code uses as many Y registers as it likes, one for each value:
%% allocate_registers/4 finds the real ones.
-spec alloc_y(gen()) -> {value(), gen()}.
alloc_y(St) ->
    Y = St.next_y,
    {{tmp_y, Y}, St#{next_y => Y + 1}}.

-spec var_y(kylix_mid:var_id(), gen()) -> {value(), gen()}.
var_y(VarId, St) ->
    VM = St.var_map,
    case maps:find(VarId, VM) of
        {ok, Y} -> {Y, St};
        error ->
            Y = St.next_y,
            {Y, St#{var_map => VM#{VarId => Y}, next_y => Y + 1}}
    end.

-spec lit_op(literal_val()) -> operand().
lit_op([]) -> nil;
lit_op(A) when is_atom(A) -> {atom, A};
lit_op(N) when is_integer(N) -> {integer, N};
lit_op(F) when is_float(F) -> {float, F};
lit_op(Term) -> {literal, Term}.

-spec finish_tail(IsTail :: boolean(), gen()) -> gen().
finish_tail(true, St) -> emit_is([deallocate_f, return], St);
finish_tail(false, St) -> St.

%% ===================================================================
%% Expression Code Generation (Result always lands in {x, 0})
%% ===================================================================

-spec gen_expr(ir(), IsTail :: boolean(), gen()) -> gen().
gen_expr({lit, Val}, IsTail, St0) ->
    St1 = emit_i({move, lit_op(Val), {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr({var, Id}, IsTail, St0) ->
    {Y, St1} = var_y(Id, St0),
    St2 = emit_i({move, {y, Y}, {x, 0}}, St1),
    finish_tail(IsTail, St2);
gen_expr({assign, Id, Expr}, IsTail, St0) ->
    St1 = gen_expr(Expr, false, St0),
    {Y, St2} = var_y(Id, St1),
    St3 = emit_i({move, {x, 0}, {y, Y}}, St2),
    finish_tail(IsTail, St3);
gen_expr({seq, {assign, Id, Expr}, E2}, IsTail, St0) ->
    {Y, St1} = var_y(Id, gen_expr(Expr, false, St0)),
    gen_expr(E2, IsTail, move_result(Y, St1));
gen_expr({seq, {match, _, {p_var, Id}, Expr}, E2}, IsTail, St0) ->
    {Y, St1} = var_y(Id, gen_expr(Expr, false, St0)),
    gen_expr(E2, IsTail, move_result(Y, St1));
gen_expr({seq, E1, E2}, IsTail, St0) ->
    St1 = gen_expr(E1, false, St0),
    gen_expr(E2, IsTail, St1);
gen_expr({bind, Id, E1, E2}, IsTail, St0) ->
    %% Nothing reads the variables a clause exports after the end of the
    %% function. Without them its last call is a tail call.
    case IsTail andalso only_exports(E2, Id) of
        true -> gen_expr(E1, true, St0);
        false ->
            St1 = gen_expr(E1, false, St0),
            {Y, St2} = var_y(Id, St1),
            gen_expr(E2, IsTail, move_result(Y, St2))
    end;
gen_expr({match, _L, {p_var, _}, Expr}, true, St) ->
    gen_expr(Expr, true, St);
gen_expr({match, _L, {p_var, Id}, Expr}, false, St0) ->
    St1 = gen_expr(Expr, false, St0),
    {Y, St2} = var_y(Id, St1),
    emit_i({move, {x, 0}, {y, Y}}, St2);
gen_expr({match, L, Pat, Expr}, IsTail, St0) ->
    St1 = gen_expr(Expr, false, St0),
    {ValY, St2} = alloc_y(St1),
    St3 = emit_i({move, {x, 0}, {y, ValY}}, St2),
    {FailLbl, St4} = new_lbl(St3),
    {OkLbl, St5} = new_lbl(St4),
    St6 = gen_pat_match(Pat, ValY, FailLbl, St5),
    St7 = emit_is([
        {jump, {f, OkLbl}},
        {label, FailLbl},
        {line, line_loc(St6.file, L)},
        {badmatch, {y, ValY}},
        {label, OkLbl},
        {move, {y, ValY}, {x, 0}}
    ], St6),
    finish_tail(IsTail, St7);
gen_expr({tuple, []}, IsTail, St0) ->
    St1 = emit_i({move, {literal, {}}, {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr({tuple, Es}, IsTail, St0) ->
    {Ops, St1} = eval_to_ops(Es, St0),
    N = length(Ops),
    St2 = emit_is([
        {test_heap, N + 1, 0},
        {put_tuple2, {x, 0}, {list, Ops}}
    ], St1),
    finish_tail(IsTail, St2);
gen_expr({cons, H, T}, IsTail, St0) ->
    {HOp, St1} = eval_to_op(H, St0),
    {TOp, St2} = eval_to_op(T, St1),
    St3 = emit_is([
        {test_heap, 2, 0},
        {put_list, HOp, TOp, {x, 0}}
    ], St2),
    finish_tail(IsTail, St3);
gen_expr({map_new, _L, []}, IsTail, St0) ->
    St1 = emit_i({move, {literal, #{}}, {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr({map_new, _L, Fields}, IsTail, St0) ->
    {KVs, St1} = eval_map_kvs([{assoc, K, V} || {_, K, V} <- Fields], St0),
    {ResY, St2} = put_maps(KVs, {literal, #{}}, 0, [], St1),
    St3 = emit_i({move, ResY, {x, 0}}, St2),
    finish_tail(IsTail, St3);
gen_expr({map_put, L, Base, Fields}, IsTail, St0) ->
    {BaseY, St1} = eval_to_y(Base, St0),
    {KVs, St2} = eval_map_kvs(Fields, St1),
    {BadMapLbl, St3} = new_lbl(St2),
    {OkLbl, St4} = new_lbl(St3),
    St5 = emit_i({test, is_map, {f, BadMapLbl}, [{y, BaseY}]}, St4),
    {ResY, St6} = put_maps(KVs, {y, BaseY}, 0, [{line, line_loc(St5.file, L)}], St5),
    St7 = emit_is([
        {jump, {f, OkLbl}},
        {label, BadMapLbl},
        {line, line_loc(St6.file, L)},
        {test_heap, 3, 0},
        {put_tuple2, {x, 0}, {list, [{atom, badmap}, {y, BaseY}]}},
        {call_ext, 1, {extfunc, erlang, error, 1}},
        {label, OkLbl},
        {move, ResY, {x, 0}}
    ], St6),
    finish_tail(IsTail, St7);
gen_expr({bin_build, _L, []}, IsTail, St0) ->
    St1 = emit_i({move, {literal, <<>>}, {x, 0}}, St0),
    finish_tail(IsTail, St1);
gen_expr({bin_build, L, Segs}, IsTail, St0) ->
    {SegOps, St1} = eval_bin_build_segs(Segs, 1, St0, []),
    St2 = emit_is([
        {line, line_loc(St1.file, L)},
        {bs_create_bin, {f, 0}, 0, 0, 1, {x, 0}, {list, SegOps}}
    ], St1),
    finish_tail(IsTail, St2);
%% OTP 29 Native Records
gen_expr({rec_new, L, Id, Fields}, IsTail, St0) ->
    {FVs, St1} = eval_rec_kvs(Fields, St0),
    Flat = lists:append([[{atom, F}, {y, VY}] || {F, VY} <- FVs]),
    St2 = emit_is([
        {line, line_loc(St1.file, L)},
        {put_record, {f, 0}, rec_id_op(Id), nil, {x, 0}, 0, {list, Flat}}
    ], St1),
    finish_tail(IsTail, St2);
gen_expr({rec_upd, L, RecE, Id, Fields}, IsTail, St0) ->
    {RecY, St1} = eval_to_y(RecE, St0),
    {FVs, St2} = eval_rec_kvs(Fields, St1),
    Flat = lists:append([[{atom, F}, {y, VY}] || {F, VY} <- FVs]),
    St3 = emit_is([
        {line, line_loc(St2.file, L)},
        {put_record, {f, 0}, rec_id_op(Id), {y, RecY}, {x, 0}, 0, {list, Flat}}
    ], St2),
    finish_tail(IsTail, St3);
gen_expr({rec_get, L, RecE, Id, Field}, IsTail, St0) ->
    {RecY, St1} = eval_to_y(RecE, St0),
    St2 = emit_is([
        {line, line_loc(St1.file, L)},
        {get_record_field, {f, 0}, {y, RecY}, rec_id_op(Id), {atom, Field}, {x, 0}}
    ], St1),
    finish_tail(IsTail, St2);
%% The new values come before the test of the record, as in OTP.
gen_expr({trad_rec_upd, L, Name, Size, {var, _} = RecE, Fields}, IsTail, St0) ->
    {RecY, St1} = eval_to_y(RecE, St0),
    {Ops, St2} = eval_to_ops([V || {_, V} <- Fields], St1),
    {BadLbl, St3} = new_lbl(St2),
    {OkLbl, St4} = new_lbl(St3),
    St5 = gen_record_test(RecY, Name, Size, BadLbl, St4),
    New = lists:zip([I || {I, _} <- Fields], Ops).sort(),
    Update = case New of
        [] -> {move, {y, RecY}, {x, 0}};
        _ -> {update_record, {atom, copy}, Size, {y, RecY}, {x, 0}, {list, lists:append([[I, Op] || {I, Op} <- New])}}
    end,
    Heap = [{test_heap, Size + 1, 0} || New !== []],
    St6 = finish_tail(IsTail, emit_is(Heap ++ [Update], St5)),
    St7 = emit_is((IsTail ? [] : [{jump, {f, OkLbl}}]) ++ [
        {label, BadLbl},
        {line, line_loc(St6.file, L)},
        {badrecord, {y, RecY}},
        {label, OkLbl}
    ], St6),
    St7;
%% Calls & Send
gen_expr({send, L, Dest, Msg}, IsTail, St0) ->
    {DOp, St1} = eval_to_op(Dest, St0),
    {MOp, St2} = eval_to_op(Msg, St1),
    St3 = emit_is([
        {moves, [{DOp, {x, 0}}, {MOp, {x, 1}}]},
        {line, line_loc(St2.file, L)},
        send
    ], St2),
    finish_tail(IsTail, St3);
gen_expr({call_local, L, Name, Arity, Args}, IsTail, St0) ->
    {Ops, St1} = eval_to_ops(Args, St0),
    Moves = arg_moves(Ops),
    case maps:find({Name, Arity}, St1.func_labels) of
        {ok, {_, TargetLbl}} ->
            CallI = case IsTail of
                true -> [{call_last_f, Arity, {f, TargetLbl}}];
                false -> [{line, line_loc(St1.file, L)}, {call, Arity, {f, TargetLbl}}]
            end,
            emit_is(Moves ++ CallI, St1);
        error ->
            %% Unresolved local call -> emit remote call to own module so undef is raised cleanly
            Mod = St1.mod,
            CallI = case IsTail of
                true -> [{line, line_loc(St1.file, L)}, {call_ext_last_f, Arity, {extfunc, Mod, Name, Arity}}];
                false -> [{line, line_loc(St1.file, L)}, {call_ext, Arity, {extfunc, Mod, Name, Arity}}]
            end,
            emit_is(Moves ++ CallI, St1)
    end;
gen_expr({call_ext, L, erlang, error, [{tuple, [{lit, badrecord}, E]}]}, _IsTail, St0) ->
    {Y, St1} = eval_to_y(E, St0),
    emit_is([{line, line_loc(St1.file, L)}, {badrecord, {y, Y}}], St1);
gen_expr({call_ext, L, erlang, F, [_ | _] = Args}, IsTail, St0) ->
    case is_inline_bif(F, length(Args)) of
        true ->
            {Ops, St1} = eval_bif_ops(Args, St0),
            St2 = emit_is([
                {line, line_loc(St1.file, L)},
                bif_instr(F, 0, Ops, {x, 0})
            ], St1),
            finish_tail(IsTail, St2);
        false -> gen_call_ext(L, erlang, F, Args, IsTail, St0)
    end;
gen_expr({call_ext, L, maps, get, [_, _] = Args}, IsTail, St0) ->
    gen_expr({call_ext, L, erlang, map_get, Args}, IsTail, St0);
gen_expr({call_ext, L, maps, is_key, [_, _] = Args}, IsTail, St0) ->
    gen_expr({call_ext, L, erlang, is_map_key, Args}, IsTail, St0);
%% The call is only for its error.
gen_expr({call_ext, L, maps, put, [KE, VE, ME]}, IsTail, St00) ->
    {[K, V], St0} = eval_to_ops([KE, VE], St00),
    {M, St1} = eval_to_y(ME, St0),
    {BadLbl, St2} = new_lbl(St1),
    {OkLbl, St3} = new_lbl(St2),
    Loc = {line, line_loc(St3.file, L)},
    St4 = emit_is([{test, is_map, {f, BadLbl}, [{y, M}]}, Loc, {put_map_assoc, {f, 0}, {y, M}, {x, 0}, 0, {list, [K, V]}}], St3),
    St5 = finish_tail(IsTail, St4),
    emit_is([{jump, {f, OkLbl}} || not IsTail] ++ [{label, BadLbl} | arg_moves([K, V, {y, M}])] ++ [Loc, {call_ext, 3, {extfunc, maps, put, 3}}]
        ++ [I || IsTail, I <- [deallocate_f, return]] ++ [{label, OkLbl} || not IsTail], St5);
gen_expr({call_ext, L, M, F, Args}, IsTail, St0) ->
    gen_call_ext(L, M, F, Args, IsTail, St0);
gen_expr({apply_dyn, L, ModE, FunE, Args}, IsTail, St0) ->
    Arity = length(Args),
    {MOp, St1} = eval_to_op(ModE, St0),
    {FOp, St2} = eval_to_op(FunE, St1),
    {ArgOps, St3} = eval_to_ops(Args, St2),
    Moves = arg_moves(ArgOps ++ [MOp, FOp]),
    CallI = case IsTail of
        true -> [{line, line_loc(St3.file, L)}, {apply_last_f, Arity}];
        false -> [{line, line_loc(St3.file, L)}, {apply, Arity}]
    end,
    emit_is(Moves ++ CallI, St3);
gen_expr({call_fun, L, FunE, Args}, IsTail, St0) ->
    Arity = length(Args),
    {FOp, St1} = eval_to_op(FunE, St0),
    {ArgOps, St2} = eval_to_ops(Args, St1),
    Moves = arg_moves(ArgOps ++ [FOp]),
    St3 = emit_is(Moves ++ [
        {line, line_loc(St2.file, L)},
        {call_fun, Arity}
    ], St2),
    finish_tail(IsTail, St3);
gen_expr({make_fun, _L, LiftName, Arity, FreeVarIds}, IsTail, St0) ->
    NumFree = length(FreeVarIds),
    {_, TargetLbl} = maps:get({LiftName, Arity + NumFree}, St0.func_labels),
    {FreeYs, St1} = lists:mapfoldl((VId, S) -> var_y(VId, S), St0, FreeVarIds),
    St2 = emit_is([
        {test_heap, {alloc, [{words, NumFree}, {floats, 0}, {funs, 1}]}, 0},
        {make_fun3, {f, TargetLbl}, 0, 0, {x, 0}, {list, [{y, Y} || Y <- FreeYs]}}
    ], St1),
    finish_tail(IsTail, St2);
%% A comparison with a clause for each answer is a test: nobody needs true or false.
gen_expr({case_e, L, [{call_ext, _, erlang, F, Args}], [{ir_clause, L1, [{p_lit, A}], [], BodyA}, {ir_clause, L2, [{p_lit, B}], [], BodyB} | _], _} = E, IsTail, St0)
  when is_boolean(A), is_boolean(B), A !== B ->
    Test = case Args of
        [_] -> is_type_test(F);
        [_, _] -> compare_test(F, a, b);
        _ -> false
    end,
    case Test of
        false -> gen_case(E, IsTail, St0);
        _ ->
            {Ops, St1} = eval_bif_ops(Args, St0),
            G = case {Ops, Test} of
                {[X, Y], _} -> {I, Os} = compare_test(F, X, Y), {g_test, I, Os};
                {_, I} -> {g_test, I, Ops}
            end,
            {Yes, No} = A ? {BodyA, BodyB} : {BodyB, BodyA},
            gen_case({case_e, L, [], [{ir_clause, L1, [], [[G]], Yes}, {ir_clause, L2, [], [], No}], if_clause}, IsTail, St1)
    end;
%% Generalized Case (function_clause, case_clause, if_clause, try_clause, else_clause)
gen_expr({case_e, _, _, _, _} = E, IsTail, St) -> gen_case(E, IsTail, St);
%% With no clauses no message is looked at.
gen_expr({receive_e, _L, [], {{lit, 0}, After}}, IsTail, St) -> gen_expr(After, IsTail, St);
gen_expr({receive_e, _L, [], Timeout}, IsTail, St0) ->
    {Wait, After, St1} = case Timeout of
        none -> {fun(Lbl) -> [{wait, {f, Lbl}}] end, none, St0};
        {TE, AfterIR} -> {Y, Sa} = eval_to_y(TE, St0), {fun(Lbl) -> [{wait_timeout, {f, Lbl}, {y, Y}}, timeout] end, AfterIR, Sa}
    end,
    {Lbl, St2} = new_lbl(St1),
    St3 = emit_is([frame, {label, Lbl} | Wait(Lbl)], St2),
    After === none ? St3 : gen_expr(After, IsTail, St3);
%% Receive
gen_expr({receive_e, _L, Clauses, Timeout}, IsTail, St0) ->
    {TimeoutYOpt, St1} = case Timeout of
        none -> {none, St0};
        {TE, _} ->
            {TY, Sa} = eval_to_y(TE, St0),
            {TY, Sa}
    end,
    {LoopLbl, St2} = new_lbl(St1),
    {WaitLbl, St3} = new_lbl(St2),
    {End, St4} = new_end(St3),
    {MsgY, St5} = alloc_y(St4),
    %% All the clauses want a message with the value of one variable: if it is a reference made here, the messages from
    %% before are not looked at.
    {Seek, St5a} = case wanted(Clauses) of
        [] -> {[], St5};
        [Id | _] -> {V, Sv} = var_y(Id, St5), {[{recv_marker_use, {y, V}}], Sv}
    end,
    St6 = emit_is([frame | Seek] ++ [
        {label, LoopLbl},
        {loop_rec, {f, WaitLbl}, {x, 0}},
        {move, {x, 0}, {y, MsgY}}
    ], St5a),
    St7 = gen_recv_clauses(Clauses, MsgY, End, IsTail, St6),
    St8 = emit_is([
        {loop_rec_end, {f, LoopLbl}},
        {label, WaitLbl}
    ], St7),
    St9 = case Timeout of
        none ->
            emit_i({wait, {f, LoopLbl}}, St8);
        {_, AfterIR} ->
            St9a = emit_is([{wait_timeout, {f, LoopLbl}, {y, TimeoutYOpt}}, timeout], St8),
            to_end(IsTail, End, gen_expr(AfterIR, IsTail, St9a))
    end,
    at_end(IsTail, End, St9);
%% Legacy catch Expr
gen_expr({old_catch, _L, Expr}, IsTail, St0) ->
    {TagY, St1} = push_try(St0),
    {CatchLbl, St2} = new_lbl(St1),
    St3 = emit_is([{protect, CatchLbl}, {'catch', TagY, {f, CatchLbl}}], St2),
    St4 = gen_expr(Expr, false, St3),
    St5 = pop_try(emit_is([
        {unprotect, CatchLbl},
        {label, CatchLbl},
        {catch_end, TagY}
    ], St4)),
    finish_tail(IsTail, St5);
%% Try ... [of ...] [catch ...] [after ...] end
gen_expr({try_e, L, Body, OfClauses, CatchClauses, AfterIR}, IsTail, St0) ->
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
            St7 = emit_is([{protect, OuterCatchLbl}, {'try', OuterTagY, {f, OuterCatchLbl}}], St6),
            St8 = case CatchClauses of
                [] ->
                    Sa = gen_expr(Body, false, St7),
                    case OfClauses of
                        [] -> Sa;
                        _ ->
                            {OfY, Sb} = alloc_y(Sa),
                            Sc = emit_i({move, {x, 0}, {y, OfY}}, Sb),
                            {OfEnd, Sd} = new_end(Sc),
                            Se = gen_case_clauses(OfClauses, [OfY], OfEnd, false, Sd),
                            at_end(false, OfEnd, gen_case_fail(try_clause, L, [OfY], Se))
                    end;
                _ ->
                    gen_try_no_after(L, Body, OfClauses, CatchClauses, false, St7)
            end,
            St9 = pop_try(emit_is([
                {try_end, OuterTagY},
                {unprotect, OuterCatchLbl},
                {move, {x, 0}, {y, ResY}}
            ], St8)),
            St10 = gen_expr(AfterIR, false, St9),
            {DoneLbl, St11} = new_lbl(St10),
            St12 = emit_is([
                {jump, {f, DoneLbl}},
                {label, OuterCatchLbl},
                {try_case, OuterTagY},
                {moves, [{{x, 0}, {y, ClassY}}, {{x, 1}, {y, ReasonY}}, {{x, 2}, {y, StackY}}]}
            ], St11),
            St13 = gen_expr(AfterIR, false, St12),
            St14 = emit_is([
                {moves, [{{y, ClassY}, {x, 0}}, {{y, ReasonY}, {x, 1}}, {{y, StackY}, {x, 2}}]},
                raw_raise,
                {case_end, {x, 0}},
                {label, DoneLbl},
                {move, {y, ResY}, {x, 0}}
            ], St13),
            finish_tail(IsTail, St14)
    end.

-spec gen_case(ir(), IsTail :: boolean(), gen()) -> gen().
gen_case({case_e, L, Scrutinees, Clauses, FailKind}, IsTail, St0) ->
    {ScrutYs, St1} = eval_to_ys(Scrutinees, St0),
    {End, St2} = new_end(St1),
    St3 = gen_case_clauses(Clauses, ScrutYs, End, IsTail, St2),
    at_end(IsTail, End, gen_case_fail(FailKind, L, ScrutYs, St3)).

-spec gen_try_no_after(non_neg_integer(), ir(), Of :: [ir_clause()], Catch :: [ir_clause()], IsTail :: boolean(), gen()) -> gen().
gen_try_no_after(L, Body, OfClauses, CatchClauses, IsTail, St0) ->
    {TagY, St1} = push_try(St0),
    {CatchLbl, St2} = new_lbl(St1),
    {End, St3} = new_end(St2),
    {ClassY, St4} = alloc_y(St3),
    {ReasonY, St5} = alloc_y(St4),
    {RawStackY, St6} = alloc_y(St5),
    {CookedStackY, St7} = alloc_y(St6),
    St8 = emit_is([{protect, CatchLbl}, {'try', TagY, {f, CatchLbl}}], St7),
    St9 = gen_expr(Body, false, St8),
    St10 = pop_try(emit_is([{try_end, TagY}, {unprotect, CatchLbl}], St9)),
    St11 = case OfClauses of
        [] ->
            to_end(IsTail, End, finish_tail(IsTail, St10));
        _ ->
            {ValY, Sa} = alloc_y(St10),
            Sb = emit_i({move, {x, 0}, {y, ValY}}, Sa),
            Sc = gen_case_clauses(OfClauses, [ValY], End, IsTail, Sb),
            gen_case_fail(try_clause, L, [ValY], Sc)
    end,
    NeedsStack = CatchClauses.any(({ir_clause, _, [_, _, SP], _, _}) -> SP !== {p_wild}),
    BuildStack = case NeedsStack of
        true -> [{move, {y, RawStackY}, {x, 0}}, build_stacktrace, {move, {x, 0}, {y, CookedStackY}}];
        false -> []
    end,
    St12 = emit_is([
        {label, CatchLbl},
        {try_case, TagY},
        {moves, [{{x, 0}, {y, ClassY}}, {{x, 1}, {y, ReasonY}}, {{x, 2}, {y, RawStackY}}]}
    ] ++ BuildStack, St11),
    St13 = gen_case_clauses(CatchClauses, [ClassY, ReasonY, CookedStackY], End, IsTail, St12),
    %% Uncaught -> re-raise with raw_raise
    St14 = emit_is([
        {moves, [{{y, ClassY}, {x, 0}}, {{y, ReasonY}, {x, 1}}, {{y, RawStackY}, {x, 2}}]},
        raw_raise,
        {case_end, {x, 0}}
    ], St13),
    at_end(IsTail, End, St14).

%% Where the clauses meet: a label, and the register that has their result there
-spec new_end(gen()) -> {meeting(), gen()}.
new_end(St0) ->
    {L, St1} = new_lbl(St0),
    {Y, St2} = alloc_y(St1),
    {{L, Y}, St2}.

-spec to_end(IsTail :: boolean(), meeting(), gen()) -> gen().
to_end(true, _, St) -> St;
to_end(false, {L, Y}, St) -> emit_i({jump, {f, L}}, move_result(Y, St)).

-spec at_end(IsTail :: boolean(), meeting(), gen()) -> gen().
at_end(true, _, St) -> St;
at_end(false, {L, Y}, St) -> emit_is([{label, L}, {move, {y, Y}, {x, 0}}], St).

-spec gen_call_ext(non_neg_integer(), module(), atom(), [ir()], IsTail :: boolean(), gen()) -> gen().
gen_call_ext(L, M, F, Args, IsTail, St0) ->
    Arity = length(Args),
    {Ops, St1} = eval_to_ops(Args, St0),
    Moves = arg_moves(Ops),
    CallI = case IsTail of
        true ->
            [{line, line_loc(St1.file, L)},
             {call_ext_last_f, Arity, {extfunc, M, F, Arity}}];
        false ->
            [{line, line_loc(St1.file, L)},
             {call_ext, Arity, {extfunc, M, F, Arity}}]
    end,
    emit_is(Moves ++ CallI, St1).

%% Variables never change, so their own register serves.
-spec eval_to_y(ir(), gen()) -> {value(), gen()}.
eval_to_y({var, Id}, St) ->
    var_y(Id, St);
eval_to_y(Expr, St0) ->
    {Y, St1} = alloc_y(St0),
    {Y, move_result(Y, gen_expr(Expr, false, St1))}.

%% Store the result of an expression that nothing else needs in {x, 0}
-spec move_result(value(), gen()) -> gen().
move_result(Y, St) ->
    [I | Code] = St.code,
    case I of
        {move, Src, {x, 0}} -> St#{code => [{move, Src, {y, Y}} | Code]};
        {gc_bif, F, Fail, Live, Ops, {x, 0}} -> St#{code => [{gc_bif, F, Fail, Live, Ops, {y, Y}} | Code]};
        {bif, F, Fail, Ops, {x, 0}} -> St#{code => [{bif, F, Fail, Ops, {y, Y}} | Code]};
        {put_tuple2, {x, 0}, Es} -> St#{code => [{put_tuple2, {y, Y}, Es} | Code]};
        {put_map_assoc, F, Src, {x, 0}, Live, Es} -> St#{code => [{put_map_assoc, F, Src, {y, Y}, Live, Es} | Code]};
        {put_map_exact, F, Src, {x, 0}, Live, Es} -> St#{code => [{put_map_exact, F, Src, {y, Y}, Live, Es} | Code]};
        {put_list, H, T, {x, 0}} -> St#{code => [{put_list, H, T, {y, Y}} | Code]};
        {make_fun3, L, N, U, {x, 0}, Env} -> St#{code => [{make_fun3, L, N, U, {y, Y}, Env} | Code]};
        {bs_create_bin, F, A, L, U, {x, 0}, Es} -> St#{code => [{bs_create_bin, F, A, L, U, {y, Y}, Es} | Code]};
        {update_record, H, N, Src, {x, 0}, Es} -> St#{code => [{update_record, H, N, Src, {y, Y}, Es} | Code]};
        {put_record, F, Id, Src, {x, 0}, L, Es} -> St#{code => [{put_record, F, Id, Src, {y, Y}, L, Es} | Code]};
        {get_record_field, F, Src, Id, Field, {x, 0}} -> St#{code => [{get_record_field, F, Src, Id, Field, {y, Y}} | Code]};
        _ -> emit_i({move, {x, 0}, {y, Y}}, St)
    end.

-spec eval_to_op(ir(), gen()) -> {operand(), gen()}.
eval_to_op({lit, Val}, St) -> {lit_op(Val), St};
eval_to_op(Expr, St0) ->
    {Y, St1} = eval_to_y(Expr, St0),
    {{y, Y}, St1}.

%% Operands of an instruction, not all of them constants
-spec eval_bif_ops([ir()], gen()) -> {[operand()], gen()}.
eval_bif_ops([{lit, _} = Lit], St0) ->
    {Y, St1} = eval_to_y(Lit, St0),
    {[{y, Y}], St1};
eval_bif_ops([{lit, _} = Lit, {lit, Val}], St0) ->
    {Y, St1} = eval_to_y(Lit, St0),
    {[{y, Y}, lit_op(Val)], St1};
eval_bif_ops(Es, St) -> eval_to_ops(Es, St).

-spec bif_instr(atom(), Fail :: label(), [operand()], operand()) -> instr().
bif_instr(F, Fail, Ops, Dst) ->
    %% With three operands there is no other instruction.
    case length(Ops) === 3 orelse is_gc_guard_bif(F, length(Ops)) of
        true -> {gc_bif, F, {f, Fail}, 0, Ops, Dst};
        false -> {bif, F, {f, Fail}, Ops, Dst}
    end.

%% BIFs with an instruction of their own outside guards too
-spec is_inline_bif(atom(), arity()) -> boolean().
is_inline_bif(F, 2) ->
    lists:member(F, ['+', '-', '*', '/', 'div', 'rem', 'band', 'bor', 'bxor', 'bsl', 'bsr',
                     '==', '/=', '=<', '<', '>=', '>', '=:=', '=/=', 'and', 'or', 'xor',
                     element, map_get, is_map_key, min, max]);
is_inline_bif(F, 1) ->
    lists:member(F, ['+', '-', 'bnot', 'not', hd, tl, length, tuple_size, map_size, byte_size, bit_size,
                     abs, float, round, trunc, ceil, floor]) orelse is_type_test(F) !== false;
is_inline_bif(_, _) -> false.

-spec is_type_test(atom()) -> atom().
is_type_test(is_atom) -> is_atom;
is_type_test(is_binary) -> is_binary;
is_type_test(is_bitstring) -> is_bitstr;
is_type_test(is_boolean) -> is_boolean;
is_type_test(is_float) -> is_float;
is_type_test(is_function) -> is_function;
is_type_test(is_integer) -> is_integer;
is_type_test(is_list) -> is_list;
is_type_test(is_map) -> is_map;
is_type_test(is_number) -> is_number;
is_type_test(is_pid) -> is_pid;
is_type_test(is_port) -> is_port;
is_type_test(is_reference) -> is_reference;
is_type_test(is_tuple) -> is_tuple;
is_type_test(_) -> false.

%% The test instruction of a comparison
-spec compare_test(atom(), T, T) -> {atom(), [T]} | false when T :: a | b | operand().
compare_test('<', A, B) -> {is_lt, [A, B]};
compare_test('>', A, B) -> {is_lt, [B, A]};
compare_test('>=', A, B) -> {is_ge, [A, B]};
compare_test('=<', A, B) -> {is_ge, [B, A]};
compare_test('=:=', A, B) -> {is_eq_exact, [A, B]};
compare_test('=/=', A, B) -> {is_ne_exact, [A, B]};
compare_test('==', A, B) -> {is_eq, [A, B]};
compare_test('/=', A, B) -> {is_ne, [A, B]};
compare_test(_, _, _) -> false.

-spec eval_to_ops([ir()], gen()) -> {[operand()], gen()}.
eval_to_ops(Es, St) -> lists:mapfoldl(fun eval_to_op/2, St, Es).

-spec arg_moves([operand()]) -> code().
arg_moves(Ops) -> [{moves, [{Op, {x, I}} || {I, Op} <- lists:enumerate(0, Ops)]}].

%% Whether an expression only copies variables bound by a clause, giving Id
-spec only_exports(ir(), kylix_mid:var_id()) -> boolean().
only_exports({seq, {assign, _, {var, _}}, Rest}, Id) -> only_exports(Rest, Id);
only_exports(E, Id) -> E === {var, Id}.

-spec eval_to_ys([ir()], gen()) -> {[value()], gen()}.
eval_to_ys([], St) -> {[], St};
eval_to_ys([E | Rest], St0) ->
    {Y, St1} = eval_to_y(E, St0),
    {Ys, St2} = eval_to_ys(Rest, St1),
    {[Y | Ys], St2}.

-spec eval_map_kvs([{assoc | exact, ir(), ir()}], gen()) -> {[{assoc | exact, operand(), operand()}], gen()}.
eval_map_kvs([], St) -> {[], St};
eval_map_kvs([{Op, K, V} | Rest], St0) ->
    {KOp, St1} = eval_to_op(K, St0),
    {VOp, St2} = eval_to_op(V, St1),
    {RestKVs, St3} = eval_map_kvs(Rest, St2),
    {[{Op, KOp, VOp} | RestKVs], St3}.

%% The updates of a map, as few instructions as possible. Each result has a
%% register of its own, since the source may be a variable.
-spec put_maps([{assoc | exact, operand(), operand()}], Source :: operand(), Fail :: label(), Line :: code(), gen()) -> {operand(), gen()}.
put_maps([], Src, _Fail, _Line, St) -> {Src, St};
put_maps([{Op, _, _} | _] = KVs, Src, Fail, Line, St0) ->
    {Same, Rest} = same_put(KVs, Op, []),
    {ResY, St1} = alloc_y(St0),
    {Name, To} = case Op of assoc -> {put_map_assoc, 0}; exact -> {put_map_exact, Fail} end,
    Es = lists:append([[K, V] || {_, {K, V}} <- lists:keysort(1, [{const_value(K), {K, V}} || {_, K, V} <- Same.reverse()])]),
    put_maps(Rest, {y, ResY}, Fail, Line, emit_is(Line ++ [{Name, {f, To}, Src, {y, ResY}, 0, {list, Es}}], St1)).

%% Different constants can go together. In order, as OTP: the first one missing
%% is the one in the error.
-spec same_put([KV], assoc | exact, [KV]) -> {Same :: [KV], Rest :: [KV]} when KV :: {assoc | exact, operand(), operand()}.
same_put([{Op, K, _} = KV | Rest], Op, Acc) ->
    case is_const(K) of
        true ->
            case lists:keymember(K, 2, Acc) of
                true -> {Acc, [KV | Rest]};
                false -> same_put(Rest, Op, [KV | Acc])
            end;
        false when Acc === [] -> {[KV], Rest};
        false -> {Acc, [KV | Rest]}
    end;
same_put(Rest, _, Acc) -> {Acc, Rest}.

-spec is_const(operand()) -> boolean().
is_const({y, _}) -> false;
is_const(_) -> true.

-spec const_value(operand()) -> literal_val().
const_value({_, V}) -> V;
const_value(nil) -> [].

-spec eval_rec_kvs([{atom(), ir()}], gen()) -> {[{atom(), value()}], gen()}.
eval_rec_kvs([], St) -> {[], St};
eval_rec_kvs([{F, V} | Rest], St0) ->
    {VY, St1} = eval_to_y(V, St0),
    {RestKVs, St2} = eval_rec_kvs(Rest, St1),
    {[{F, VY} | RestKVs], St2}.

-spec rec_id_op(kylix_mid:record_id()) -> operand().
rec_id_op({local, Name}) -> {atom, Name};
rec_id_op({remote, Mod, Name}) -> {literal, {Mod, Name}};
rec_id_op(wildcard) -> {atom, '_'}.

%% Binary Construction Segments
-spec eval_bin_build_segs([kylix_mid:segment()], pos_integer(), gen(), [[literal_val()]]) -> {[literal_val()], gen()}.
eval_bin_build_segs([], _Idx, St, Acc) ->
    {lists:append(Acc.reverse()), St};
eval_bin_build_segs([{bin_seg, _L, {lit, Str}, {lit, 8}, #{type := integer, is_str := true, endian := big, unit := 1}} | Rest], Idx, St, Acc)
  when is_list(Str) ->
    Bin = list_to_binary(Str),
    Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
    eval_bin_build_segs(Rest, Idx + 1, St, [Op | Acc]);
eval_bin_build_segs([{bin_seg, _L, {lit, Str}, _, #{type := T, is_str := true, endian := End}} | Rest], Idx, St, Acc)
  when is_list(Str), (T === utf8 orelse T === utf16 orelse T === utf32) ->
    Enc = case T of
        utf8 -> utf8;
        utf16 -> {utf16, End};
        utf32 -> {utf32, End}
    end,
    Bin = unicode:characters_to_binary(Str, unicode, Enc),
    Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
    eval_bin_build_segs(Rest, Idx + 1, St, [Op | Acc]);
eval_bin_build_segs([{bin_seg, _L, ValIR, SizeIR, Spec} | Rest], Idx, St0, Acc) ->
    Type0 = Spec.type,
    Type = case Type0 of bitstring -> binary; _ -> Type0 end,
    Unit = case Type of
        T when T in [utf8, utf16, utf32] -> 0;
        _ -> Spec.unit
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

-spec bin_flags_op(map()) -> operand().
bin_flags_op(Spec) ->
    F1 = case Spec.endian of
        big -> [];
        little -> [little];
        native -> [native]
    end,
    F2 = case Spec.signed of
        unsigned -> F1;
        signed -> F1 ++ [signed]
    end,
    case F2 of
        [] -> nil;
        _ -> {literal, F2}
    end.

-spec bin_field_flags(map()) -> {field_flags, [little | native | signed]}.
bin_field_flags(Spec) ->
    F1 = case Spec.endian of
        big -> [];
        little -> [little];
        native -> [native]
    end,
    F2 = case Spec.signed of
        unsigned -> F1;
        signed -> F1 ++ [signed]
    end,
    {field_flags, F2}.

%% ===================================================================
%% Case & Receive Clauses + Pattern Matching Code Generation
%% ===================================================================

-spec gen_case_clauses([ir_clause()], [value()], meeting(), IsTail :: boolean(), gen()) -> gen().
gen_case_clauses(Clauses, ScrutYs, End, IsTail, St0) ->
    St1 = prealloc_clause_assigns(Clauses, St0),
    BaseVM = St1.var_map,
    St2 = gen_case_clauses_1(Clauses, ScrutYs, End, IsTail, BaseVM, St1),
    St2#{var_map => BaseVM}.

-spec gen_case_clauses_1([ir_clause()], [value()], meeting(), IsTail :: boolean(), Outside :: map(), gen()) -> gen().
gen_case_clauses_1([], _ScrutYs, _EndLbl, _IsTail, _BaseVM, St) -> St;
gen_case_clauses_1([{ir_clause, _L, Pats, Guards, Body} | Rest], ScrutYs, End, IsTail, BaseVM, St0) ->
    St1 = St0#{var_map => BaseVM},
    {NextLbl, St2} = new_lbl(St1),
    St3 = gen_pats_match(Pats, ScrutYs, NextLbl, St2),
    St4 = gen_guard_seq(Guards, NextLbl, St3),
    St5 = gen_expr(Body, IsTail, St4),
    St6 = to_end(IsTail, End, St5),
    St7 = emit_i({label, NextLbl}, St6),
    gen_case_clauses_1(Rest, ScrutYs, End, IsTail, BaseVM, St7).

-spec gen_recv_clauses([ir_clause()], Message :: value(), meeting(), IsTail :: boolean(), gen()) -> gen().
gen_recv_clauses(Clauses, MsgY, End, IsTail, St0) ->
    St1 = prealloc_clause_assigns(Clauses, St0),
    BaseVM = St1.var_map,
    St2 = gen_recv_clauses_1(Clauses, MsgY, End, IsTail, BaseVM, St1),
    St2#{var_map => BaseVM}.

%% The variables whose values any message for these clauses has.
-spec wanted([ir_clause()]) -> [non_neg_integer()].
wanted([]) -> [];
wanted([{ir_clause, _, [P], _, _}]) -> bound(P);
wanted([{ir_clause, _, [P], _, _} | T]) ->
    Others = wanted(T),
    [Id || Id <- bound(P), Id in Others].

-spec bound(ir_pattern()) -> [non_neg_integer()].
bound({p_bound, Id}) -> [Id];
bound({p_tuple, Ps}) -> Ps.flatmap(fun bound/1);
bound({p_cons, H, T}) -> bound(H) ++ bound(T);
bound({p_alias, A, B}) -> bound(A) ++ bound(B);
bound({p_map, Fields}) -> [Id || {_, P} <- Fields, Id <- bound(P)];
bound(_) -> [].

-spec gen_recv_clauses_1([ir_clause()], Message :: value(), meeting(), IsTail :: boolean(), Outside :: map(), gen()) -> gen().
gen_recv_clauses_1([], _MsgY, _EndLbl, _IsTail, _BaseVM, St) -> St;
gen_recv_clauses_1([{ir_clause, _L, [Pat], Guards, Body} | Rest], MsgY, End, IsTail, BaseVM, St0) ->
    St1 = St0#{var_map => BaseVM},
    {NextLbl, St2} = new_lbl(St1),
    St3 = gen_pat_match(Pat, MsgY, NextLbl, St2),
    St4 = gen_guard_seq(Guards, NextLbl, St3),
    St5 = emit_i(remove_message, St4),
    St6 = gen_expr(Body, IsTail, St5),
    St7 = to_end(IsTail, End, St6),
    St8 = emit_i({label, NextLbl}, St7),
    gen_recv_clauses_1(Rest, MsgY, End, IsTail, BaseVM, St8).

-spec prealloc_clause_assigns([ir_clause()], gen()) -> gen().
prealloc_clause_assigns([], St) -> St;
prealloc_clause_assigns([{ir_clause, _, _, _, Body} | Rest], St0) ->
    St1 = prealloc_expr_assigns(Body, St0),
    prealloc_clause_assigns(Rest, St1).

-spec prealloc_expr_assigns(ir(), gen()) -> gen().
prealloc_expr_assigns({assign, Id, E}, St0) ->
    {_, St1} = var_y(Id, St0),
    prealloc_expr_assigns(E, St1);
prealloc_expr_assigns({seq, E1, E2}, St0) ->
    prealloc_expr_assigns(E2, prealloc_expr_assigns(E1, St0));
prealloc_expr_assigns({bind, _, E1, E2}, St0) ->
    prealloc_expr_assigns(E2, prealloc_expr_assigns(E1, St0));
prealloc_expr_assigns(_, St) -> St.

-spec gen_case_fail(kylix_mid:fail_kind(), non_neg_integer(), [value()], gen()) -> gen().
gen_case_fail(function_clause, _L, _ScrutYs, St) ->
    ParamYs = St.param_ys,
    Arity = St.arity,
    FailLbl = St.fail_lbl,
    emit_is(arg_moves([{y, Y} || Y <- ParamYs]) ++ [{no_clause, Arity, {f, FailLbl}}], St);
gen_case_fail(case_clause, L, [SY], St) ->
    emit_is([{line, line_loc(St.file, L)}, {case_end, {y, SY}}], St);
gen_case_fail(case_clause, L, SYs, St) ->
    N = length(SYs),
    emit_is([
        {line, line_loc(St.file, L)},
        {test_heap, N + 1, 0},
        {put_tuple2, {x, 0}, {list, [{y, Y} || Y <- SYs]}},
        {case_end, {x, 0}}
    ], St);
gen_case_fail(if_clause, L, _, St) ->
    emit_is([{line, line_loc(St.file, L)}, if_end], St);
gen_case_fail(try_clause, L, [SY], St) ->
    emit_is([{line, line_loc(St.file, L)}, {try_case_end, {y, SY}}], St);
gen_case_fail(else_clause, L, [SY], St) ->
    emit_is([
        {line, line_loc(St.file, L)},
        {test_heap, 3, 0},
        {put_tuple2, {x, 0}, {list, [{atom, else_clause}, {y, SY}]}},
        {call_ext_last_f, 1, {extfunc, erlang, error, 1}}
    ], St).

-spec gen_pats_match([ir_pattern()], [value()], Fail :: label(), gen()) -> gen().
gen_pats_match([], [], _Fail, St) -> St;
gen_pats_match([P | Ps], [Y | Ys], Fail, St0) ->
    St1 = gen_pat_match(P, Y, Fail, St0),
    gen_pats_match(Ps, Ys, Fail, St1).

-spec gen_pat_match(ir_pattern(), value(), Fail :: label(), gen()) -> gen().
gen_pat_match({p_wild}, _ValY, _Fail, St) -> St;
gen_pat_match({p_var, Id}, ValY, _Fail, St0) ->
    VM = St0.var_map,
    case is_integer(ValY) andalso not is_map_key(Id, VM) of
        %% Another name for a variable
        true -> St0#{var_map => VM#{Id => ValY}};
        false ->
            {Y, St1} = var_y(Id, St0),
            emit_i({move, {y, ValY}, {y, Y}}, St1)
    end;
gen_pat_match({p_bound, Id}, ValY, Fail, St0) ->
    {Y, St1} = var_y(Id, St0),
    emit_i({test, is_eq_exact, {f, Fail}, [{y, ValY}, {y, Y}]}, St1);
gen_pat_match({p_lit, []}, ValY, Fail, St) ->
    emit_i({test, is_nil, {f, Fail}, [{y, ValY}]}, St);
gen_pat_match({p_lit, <<>>}, ValY, Fail, St0) ->
    {CtxY, St1} = alloc_y(St0),
    {PosY, St2} = alloc_y(St1),
    {Other, St3} = new_lbl(St2),
    emit_i({test, empty_binary, {f, Fail}, [{y, ValY}], {y, CtxY}, {{y, PosY}, Other}}, St3);
gen_pat_match({p_lit, Term}, ValY, Fail, St) ->
    emit_i({test, is_eq_exact, {f, Fail}, [{y, ValY}, lit_op(Term)]}, St);
gen_pat_match({p_alias, P1, P2}, ValY, Fail, St0) ->
    St1 = gen_pat_match(P1, ValY, Fail, St0),
    gen_pat_match(P2, ValY, Fail, St1);
gen_pat_match({p_cons, HP, TP}, ValY, Fail, St0) ->
    {HY, HP1, St1} = pat_y(HP, St0),
    {TY, TP1, St2} = pat_y(TP, St1),
    Get = case {HP, TP} of
        {{p_wild}, {p_wild}} -> [];
        {{p_wild}, _} -> [{get_tl, {y, ValY}, {y, TY}}];
        {_, {p_wild}} -> [{get_hd, {y, ValY}, {y, HY}}];
        _ -> [{get_list, {y, ValY}, {y, HY}, {y, TY}}]
    end,
    St3 = emit_is([{test, is_nonempty_list, {f, Fail}, [{y, ValY}]} | Get], St2),
    St4 = gen_pat_match(HP1, HY, Fail, St3),
    gen_pat_match(TP1, TY, Fail, St4);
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
        {KOp, S1} = eval_to_op(KExpr, S0),
        {{KOp, VPat}, S1}
    end, St0, Fields),
    %% Check is_map, then extract each key (repeating is_map before get_map_elements is validator-safe)
    St2 = emit_i({test, is_map, {f, Fail}, [{y, ValY}]}, St1),
    {Parts, St3} = lists:mapfoldl(fun({KOp, VPat}, S0) ->
        {VY, VPat1, S1} = pat_y(VPat, S0),
        {{KOp, VPat1, VY}, S1}
    end, St2, KeyPairs),
    St4 = emit_is([{get_map_elements, {f, Fail}, {y, ValY}, {list, Es}} || Es <- same_gets(Parts, [])], St3),
    Parts.fold(St4, ({_, VPat, VY}, S) -> gen_pat_match(VPat, VY, Fail, S));
gen_pat_match({p_nrec, Id, Fields}, ValY, Fail, St0) ->
    Mod = St0.mod,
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
            Pairs.fold(St3, ({_, VY, P}, S) -> gen_pat_match(P, VY, Fail, S))
    end;
gen_pat_match({p_bin, Segs}, ValY, Fail, St0) ->
    {CtxY, Sa} = alloc_y(St0),
    Ctx = {y, CtxY},
    {Other, Sb} = new_lbl(Sa),
    St1 = emit_position(Ctx, emit_i({test, bs_start_match3, {f, Fail}, {other, Other}, [{y, ValY}], Ctx}, Sb)),
    {PostMatches, NeedTailCheck, St2} = gen_bin_pat_segs(Segs, Ctx, Fail, St1, []),
    St3 = case NeedTailCheck of
        true -> emit_i({test, bs_test_tail2, {f, Fail}, [Ctx, 0]}, St2);
        false -> St2
    end,
    %% The other patterns inside the segments, once the context is no longer needed
    PostMatches.fold(St3, ({SubPat, SegY}, S) -> gen_pat_match(SubPat, SegY, Fail, S)).

%% Different constant keys are read together, the others one by one.
-spec same_gets([{literal_val(), ir_pattern(), value()}], [literal_val()]) -> [[literal_val()]].
same_gets([], []) -> [];
same_gets([], Es) -> [lists:append(Es.reverse())];
same_gets([{K, _, Y} | Rest], Es) ->
    case is_const(K) andalso not Es.any(([K1, _]) -> K1 === K) of
        true -> same_gets(Rest, [[K, {y, Y}] | Es]);
        false -> [[K, {y, Y}] | same_gets(Rest, Es)]
    end.

%% Where to put a part of a value, and what is left to match
-spec pat_y(ir_pattern(), gen()) -> {value(), ToMatch :: ir_pattern(), gen()}.
pat_y({p_var, Id}, St0) ->
    {Y, St1} = var_y(Id, St0),
    {Y, {p_wild}, St1};
pat_y(P, St0) ->
    {Y, St1} = alloc_y(St0),
    {Y, P, St1}.

-spec gen_tuple_elems([ir_pattern()], non_neg_integer(), value(), Fail :: label(), gen()) -> gen().
gen_tuple_elems([], _Idx, _ValY, _Fail, St) -> St;
gen_tuple_elems([{p_wild} | Rest], Idx, ValY, Fail, St) ->
    gen_tuple_elems(Rest, Idx + 1, ValY, Fail, St);
gen_tuple_elems([P | Rest], Idx, ValY, Fail, St0) ->
    {EY, P1, St1} = pat_y(P, St0),
    St2 = emit_i({get_tuple_element, {y, ValY}, Idx, {y, EY}}, St1),
    St3 = gen_pat_match(P1, EY, Fail, St2),
    gen_tuple_elems(Rest, Idx + 1, ValY, Fail, St3).

-spec gen_bin_pat_segs([tuple()], Context :: operand(), Fail :: label(), gen(), [{ir_pattern(), value()}]) -> {[{ir_pattern(), value()}], boolean(), gen()}.
gen_bin_pat_segs([], _Ctx, _Fail, St, Acc) ->
    {Acc.reverse(), true, St};
%% Literal string inside binary pattern: <<"abc", Rest/binary>>
gen_bin_pat_segs([{p_bin_seg, L, {p_lit, [C]}, {lit, 8}, #{type := integer, is_str := true} = Spec} | Rest], Ctx, Fail, St, Acc) ->
    %% One character is a number, which other clauses may share.
    gen_bin_pat_segs([{p_bin_seg, L, {p_lit, C}, {lit, 8}, Spec#{is_str := false, unit := 1}} | Rest], Ctx, Fail, St, Acc);
gen_bin_pat_segs([{p_bin_seg, _L, {p_lit, Str}, Size, #{type := T, is_str := true, endian := End}} | Rest], Ctx, Fail, St0, Acc)
  when is_list(Str), (T === integer andalso Size === {lit, 8}) orelse T === utf8 orelse T === utf16 orelse T === utf32 ->
    Bin = case T of
        integer -> list_to_binary(Str);
        utf8 -> unicode:characters_to_binary(Str);
        _ -> unicode:characters_to_binary(Str, unicode, {T, End})
    end,
    St1 = emit_position(Ctx, emit_i({test, bs_match_string, {f, Fail}, [Ctx, bit_size(Bin), {string, Bin}]}, St0)),
    gen_bin_pat_segs(Rest, Ctx, Fail, St1, Acc);
gen_bin_pat_segs([{p_bin_seg, _L, Pat, {lit, all}, #{type := T, unit := Unit}}], Ctx, Fail, St0, Acc) when T in [binary, bitstring] ->
    St1 = case Unit of
        1 -> St0;
        _ -> emit_i({test, bs_test_unit, {f, Fail}, [Ctx, Unit]}, St0)
    end,
    case Pat of
        {p_wild} -> {Acc.reverse(), false, St1};
        _ ->
            {Y, Pat1, St2} = pat_y(Pat, St1),
            {post(Pat1, Y, Acc).reverse(), false, emit_i({bs_get_tail, Ctx, {y, Y}, 1}, St2)}
    end;
gen_bin_pat_segs([{p_bin_seg, _L, Pat, SizeIR, Spec} | Rest], Ctx, Fail, St0, Acc) ->
    #{type := Type, unit := Unit} = Spec,
    Flags = bin_field_flags(Spec),
    case {Type, Pat} of
        {T, _} when T in [utf8, utf16, utf32] ->
            {Y, Pat1, St1} = pat_y(Pat, St0),
            Op = case T of utf8 -> bs_get_utf8; utf16 -> bs_get_utf16; utf32 -> bs_get_utf32 end,
            St2 = emit_position(Ctx, emit_i({test, Op, {f, Fail}, 1, [Ctx, Flags], {y, Y}}, St1)),
            gen_bin_pat_segs(Rest, Ctx, Fail, St2, post(Pat1, Y, Acc));
        {T, {p_wild}} when T !== float ->
            {SzOp, St1} = bin_pat_size_op(SizeIR, St0),
            St2 = emit_position(Ctx, emit_i({test, bs_skip_bits2, {f, Fail}, [Ctx, SzOp, Unit, Flags]}, St1)),
            gen_bin_pat_segs(Rest, Ctx, Fail, St2, Acc);
        _ ->
            {SzOp, St1} = bin_pat_size_op(SizeIR, St0),
            {Y, Pat1, St2} = pat_y(Pat, St1),
            St3 = emit_position(Ctx, emit_i({test, bin_get_op(Type), {f, Fail}, 1, [Ctx, SzOp, Unit, Flags], {y, Y}}, St2)),
            case Pat of
                {p_lit, V} when is_integer(V); is_float(V); is_binary(V) ->
                    gen_bin_pat_segs(Rest, Ctx, Fail, emit_i({test, is_eq_exact, {f, Fail}, [{y, Y}, lit_op(V)]}, St3), Acc);
                _ -> gen_bin_pat_segs(Rest, Ctx, Fail, St3, post(Pat1, Y, Acc))
            end
    end.

-spec post(ir_pattern(), value(), [{ir_pattern(), value()}]) -> [{ir_pattern(), value()}].
post({p_wild}, _, Acc) -> Acc;
post(Pat, Y, Acc) -> [{Pat, Y} | Acc].

%% Each step says where it ended, for the clauses that go on from there. What
%% nobody reads is left out later.
-spec emit_position(Context :: operand(), gen()) -> gen().
emit_position(Ctx, St0) ->
    {Y, St1} = alloc_y(St0),
    emit_i({bs_get_position, Ctx, {y, Y}, 1}, St1).

-spec bin_get_op(atom()) -> atom().
bin_get_op(integer) -> bs_get_integer2;
bin_get_op(float) -> bs_get_float2;
bin_get_op(binary) -> bs_get_binary2;
bin_get_op(bitstring) -> bs_get_binary2.

-spec bin_pat_size_op(ir(), gen()) -> {operand(), gen()}.
bin_pat_size_op({lit, N}, St) when is_integer(N) -> {{integer, N}, St};
bin_pat_size_op({var, Id}, St) ->
    {Y, St1} = var_y(Id, St),
    {{y, Y}, St1};
bin_pat_size_op(Other, St0) ->
    {Y, St1} = eval_to_y(Other, St0),
    {{y, Y}, St1}.

%% ===================================================================
%% Guard Code Generation (Non-crashing BIFs/Tests with {f, FailLbl})
%% ===================================================================

-spec gen_guard_seq([[ir_guard()]], Fail :: label(), gen()) -> gen().
gen_guard_seq([], _Fail, St) -> St;
gen_guard_seq([SingleConj], Fail, St) ->
    gen_guard_conj(SingleConj, Fail, St);
gen_guard_seq(OrBranches, Fail, St0) ->
    {PassLbl, St1} = new_lbl(St0),
    St2 = gen_guard_or(OrBranches, PassLbl, Fail, St1),
    emit_i({label, PassLbl}, St2).

-spec gen_guard_or([[ir_guard()]], Pass :: label(), Fail :: label(), gen()) -> gen().
gen_guard_or([Last], _PassLbl, Fail, St) ->
    gen_guard_conj(Last, Fail, St);
gen_guard_or([Conj | Rest], PassLbl, Fail, St0) ->
    {NextOr, St1} = new_lbl(St0),
    St2 = gen_guard_conj(Conj, NextOr, St1),
    St3 = emit_is([{jump, {f, PassLbl}}, {label, NextOr}], St2),
    gen_guard_or(Rest, PassLbl, Fail, St3).

-spec gen_guard_conj([ir_guard()], Fail :: label(), gen()) -> gen().
gen_guard_conj([], _Fail, St) -> St;
gen_guard_conj([G | Rest], Fail, St0) ->
    St1 = gen_guard_test(G, Fail, Fail, St0),
    gen_guard_conj(Rest, Fail, St1).

%% A test may say no, and go to No, or fail, and go to Fail. For the guard it is the same, but not for the other side of an
%% orelse: a test that fails there ends the guard.
-spec gen_guard_test(ir_guard(), No :: label(), Fail :: label(), gen()) -> gen().
gen_guard_test({g_lit, true}, _, _, St) -> St;
gen_guard_test({g_lit, false}, No, _, St) -> emit_i({jump, {f, No}}, St);
gen_guard_test({g_lit, _}, _, Fail, St) -> emit_i({jump, {f, Fail}}, St);
gen_guard_test({g_test, Test, Ops}, No, _, St) -> emit_i({test, Test, {f, No}, Ops}, St);
gen_guard_test({g_andalso, A, B}, No, Fail, St0) ->
    St1 = gen_guard_test(A, No, Fail, St0),
    gen_guard_test(B, No, Fail, St1);
gen_guard_test({g_orelse, A, B}, No, Fail, St0) ->
    {PassLbl, St1} = new_lbl(St0),
    {TryB, St2} = new_lbl(St1),
    St3 = gen_guard_test(A, TryB, Fail, St2),
    St4 = emit_is([{jump, {f, PassLbl}}, {label, TryB}], St3),
    St5 = gen_guard_test(B, No, Fail, St4),
    emit_i({label, PassLbl}, St5);
gen_guard_test({g_bif, 'not', [A]}, No, Fail, St0) ->
    {PassLbl, St1} = new_lbl(St0),
    St2 = gen_guard_test(A, PassLbl, Fail, St1),
    emit_is([{jump, {f, No}}, {label, PassLbl}], St2);
%% These two want both sides, but when one of them cannot fail it may come later, and only if it is needed. There are
%% libraries that ask in this way whether a character is one of eighty.
gen_guard_test({g_bif, Op, [A, B]} = G, No, Fail, St) when Op === 'or'; Op === 'and' ->
    Lazy = Op === 'or' ? g_orelse : g_andalso,
    case {is_sure(B), is_sure(A)} of
        {true, _} -> gen_guard_test({Lazy, A, B}, No, Fail, St);
        {_, true} -> gen_guard_test({Lazy, B, A}, No, Fail, St);
        _ -> gen_guard_value_test(G, No, Fail, St)
    end;
gen_guard_test({g_bif, F, [A]} = G, No, Fail, St0) ->
    case is_type_test(F) of
        false -> gen_guard_value_test(G, No, Fail, St0);
        Test ->
            {Y, St1} = gen_guard_val(A, Fail, St0),
            emit_i({test, Test, {f, No}, [{y, Y}]}, St1)
    end;
gen_guard_test({g_bif, is_record, [E, {g_lit, Name}, {g_lit, Size}]}, No, Fail, St0) when is_atom(Name), is_integer(Size), Size > 0 ->
    {Y, St1} = gen_guard_val(E, Fail, St0),
    gen_record_test(Y, Name, Size, No, St1);
gen_guard_test({g_bif, is_function, [E, {g_lit, N}]}, No, Fail, St0) when is_integer(N), N >= 0 ->
    {Y, St1} = gen_guard_val(E, Fail, St0),
    emit_i({test, is_function2, {f, No}, [{y, Y}, {integer, N}]}, St1);
gen_guard_test({g_bif, is_function, [_, _] = As}, Fail, Fail, St0) ->
    {Ops, St1} = gen_guard_ops(As, Fail, St0),
    emit_i({test, is_function2, {f, Fail}, Ops}, St1);
gen_guard_test({g_bif, F, [A, B]} = G, No, Fail, St0) ->
    case compare_test(F, a, b) of
        false -> gen_guard_value_test(G, No, Fail, St0);
        _ ->
            {[OpA, OpB], St1} = gen_guard_ops([A, B], Fail, St0),
            {Test, Ops} = compare_test(F, OpA, OpB),
            emit_i({test, Test, {f, No}, Ops}, St1)
    end;
gen_guard_test(G, No, Fail, St0) ->
    gen_guard_value_test(G, No, Fail, St0).

%% Whether it gives true or false, whatever the variables have
-spec is_sure(ir_guard()) -> boolean().
is_sure({g_lit, V}) -> is_boolean(V);
is_sure({Op, A, B}) when Op === g_andalso; Op === g_orelse -> is_sure(A) andalso is_sure(B);
is_sure({g_bif, 'not', [A]}) -> is_sure(A);
is_sure({g_bif, Op, [A, B]}) when Op in ['and', 'or', 'xor'] -> is_sure(A) andalso is_sure(B);
is_sure({g_bif, F, [A]}) -> is_type_test(F) =/= false andalso is_plain(A);
is_sure({g_bif, F, [A, B]}) -> compare_test(F, a, b) =/= false andalso is_plain(A) andalso is_plain(B);
is_sure(_) -> false.

-spec is_plain(ir_guard()) -> boolean().
is_plain({Is, _}) -> Is === g_var orelse Is === g_lit;
is_plain(_) -> false.

%% In steps: some of them may be known already.
-spec gen_record_test(value(), atom(), pos_integer(), Fail :: label(), gen()) -> gen().
gen_record_test(Y, Name, Size, Fail, St) ->
    gen_pat_match({p_tuple, [{p_lit, Name} | lists:duplicate(Size - 1, {p_wild})]}, Y, Fail, St).

-spec gen_guard_value_test(ir_guard(), No :: label(), Fail :: label(), gen()) -> gen().
gen_guard_value_test(G, Fail, Fail, St0) ->
    {Y, St1} = gen_guard_val(G, Fail, St0),
    emit_i({test, is_eq_exact, {f, Fail}, [{y, Y}, {atom, true}]}, St1);
gen_guard_value_test(G, No, Fail, St0) ->
    {Y, St1} = gen_guard_val(G, Fail, St0),
    {Other, St2} = new_lbl(St1),
    {PassLbl, St3} = new_lbl(St2),
    emit_is([{test, is_eq_exact, {f, Other}, [{y, Y}, {atom, true}]}, {jump, {f, PassLbl}}, {label, Other},
        {test, is_eq_exact, {f, Fail}, [{y, Y}, {atom, false}]}, {jump, {f, No}}, {label, PassLbl}], St3).

%% Operands of an instruction, not all of them constants
-spec gen_guard_ops([ir_guard()], Fail :: label(), gen()) -> {[operand()], gen()}.
gen_guard_ops([{g_lit, _} = A], Fail, St) -> gen_guard_ops_1([A], [], Fail, St);
gen_guard_ops([{g_lit, _} = A, {g_lit, V}], Fail, St) -> gen_guard_ops_1([A], [lit_op(V)], Fail, St);
gen_guard_ops(Gs, Fail, St) -> gen_guard_operands(Gs, Fail, St).

-spec gen_guard_operands([ir_guard()], Fail :: label(), gen()) -> {[operand()], gen()}.
gen_guard_operands(Gs, Fail, St) ->
    lists:mapfoldl(fun
        ({g_lit, V}, S) -> {lit_op(V), S};
        (G, S0) -> {Y, S1} = gen_guard_val(G, Fail, S0), {{y, Y}, S1}
    end, St, Gs).

-spec gen_guard_ops_1([ir_guard()], More :: [operand()], Fail :: label(), gen()) -> {[operand()], gen()}.
gen_guard_ops_1(Gs, More, Fail, St0) ->
    {Ys, St1} = gen_guard_vals(Gs, Fail, St0),
    {[{y, Y} || Y <- Ys] ++ More, St1}.

-spec gen_guard_val(ir_guard(), Fail :: label(), gen()) -> {value(), gen()}.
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
        {put_tuple2, {y, DstY}, {list, [{y, Y} || Y <- Ys]}}
    ], St2),
    {DstY, St3};
gen_guard_val({g_cons, H, T}, Fail, St0) ->
    {HY, St1} = gen_guard_val(H, Fail, St0),
    {TY, St2} = gen_guard_val(T, Fail, St1),
    {DstY, St3} = alloc_y(St2),
    St4 = emit_is([
        {test_heap, 2, 0},
        {put_list, {y, HY}, {y, TY}, {y, DstY}}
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
        _ -> gen_guard_val(Base, Fail, St0)
    end,
    {KVs, St2} = lists:mapfoldl(fun({Op, K, V}, S0) ->
        {[KOp, VOp], S1} = gen_guard_operands([K, V], Fail, S0),
        {{Op, KOp, VOp}, S1}
    end, St1, Fs),
    St3 = emit_i({test, is_map, {f, Fail}, [{y, BaseY}]}, St2),
    {{y, ResY}, St4} = put_maps(KVs, {y, BaseY}, Fail, [], St3),
    {ResY, St4};
gen_guard_val({g_trad_rec_get, E, Name, Size, Idx}, Fail, St0) ->
    {RY, St1} = gen_guard_val(E, Fail, St0),
    {DstY, St2} = alloc_y(St1),
    St3 = gen_record_test(RY, Name, Size, Fail, St2),
    {DstY, emit_i({get_tuple_element, {y, RY}, Idx - 1, {y, DstY}}, St3)};
gen_guard_val({g_nrec_get, E, Id, Field}, Fail, St0) ->
    {RY, St1} = gen_guard_val(E, Fail, St0),
    {DstY, St2} = alloc_y(St1),
    St3 = emit_i({get_record_field, {f, Fail}, {y, RY}, rec_id_op(Id), {atom, Field}, {y, DstY}}, St2),
    {DstY, St3};
gen_guard_val({g_andalso, A, B}, Fail, St0) ->
    {DstY, St1} = alloc_y(St0),
    {AY, St2} = gen_guard_val(A, Fail, St1),
    {IsFalse, St3} = new_lbl(St2),
    {Done, St4} = new_lbl(St3),
    St5 = emit_i({test, is_eq_exact, {f, IsFalse}, [{y, AY}, {atom, true}]}, St4),
    {BY, St6} = gen_guard_val(B, Fail, St5),
    St7 = emit_is([
        {move, {y, BY}, {y, DstY}},
        {jump, {f, Done}},
        {label, IsFalse},
        {test, is_eq_exact, {f, Fail}, [{y, AY}, {atom, false}]},
        {move, {atom, false}, {y, DstY}},
        {label, Done}
    ], St6),
    {DstY, St7};
gen_guard_val({g_orelse, A, B}, Fail, St0) ->
    {DstY, St1} = alloc_y(St0),
    {AY, St2} = gen_guard_val(A, Fail, St1),
    {IsTrue, St3} = new_lbl(St2),
    {Done, St4} = new_lbl(St3),
    St5 = emit_i({test, is_eq_exact, {f, IsTrue}, [{y, AY}, {atom, false}]}, St4),
    {BY, St6} = gen_guard_val(B, Fail, St5),
    St7 = emit_is([
        {move, {y, BY}, {y, DstY}},
        {jump, {f, Done}},
        {label, IsTrue},
        {test, is_eq_exact, {f, Fail}, [{y, AY}, {atom, true}]},
        {move, {atom, true}, {y, DstY}},
        {label, Done}
    ], St6),
    {DstY, St7};
gen_guard_val({g_bif, Bif, Args}, Fail, St0) ->
    {DstY, St1} = alloc_y(St0),
    {ArgOps, St2} = case length(Args) =< 2 of
        true -> gen_guard_ops(Args, Fail, St1);
        false -> gen_guard_ops_1(Args, [], Fail, St1)
    end,
    {DstY, emit_i(bif_instr(Bif, Fail, ArgOps, {y, DstY}), St2)};
gen_guard_val({g_bin, []}, _Fail, St0) ->
    {Y, St1} = alloc_y(St0),
    {Y, emit_i({move, {literal, <<>>}, {y, Y}}, St1)};
gen_guard_val({g_bin, Segs}, Fail, St0) ->
    {SegOps, St1} = eval_guard_bin_segs(Segs, 1, Fail, St0, []),
    {DstY, St2} = alloc_y(St1),
    {DstY, emit_i({bs_create_bin, {f, Fail}, 0, 0, 1, {y, DstY}, {list, SegOps}}, St2)}.

-spec gen_guard_vals([ir_guard()], Fail :: label(), gen()) -> {[value()], gen()}.
gen_guard_vals([], _Fail, St) -> {[], St};
gen_guard_vals([G | Rest], Fail, St0) ->
    {Y, St1} = gen_guard_val(G, Fail, St0),
    {Ys, St2} = gen_guard_vals(Rest, Fail, St1),
    {[Y | Ys], St2}.

-spec eval_guard_bin_segs([tuple()], pos_integer(), Fail :: label(), gen(), [[literal_val()]]) -> {[literal_val()], gen()}.
eval_guard_bin_segs([], _Idx, _Fail, St, Acc) ->
    {lists:append(Acc.reverse()), St};
eval_guard_bin_segs([{g_bin_seg, _L, {g_lit, Str}, {g_lit, 8}, #{type := integer, is_str := true, endian := big, unit := 1}} | Rest], Idx, Fail, St, Acc)
  when is_list(Str) ->
    Bin = list_to_binary(Str),
    Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
    eval_guard_bin_segs(Rest, Idx + 1, Fail, St, [Op | Acc]);
eval_guard_bin_segs([{g_bin_seg, _L, {g_lit, Str}, _, #{type := T, is_str := true, endian := End}} | Rest], Idx, Fail, St, Acc)
  when is_list(Str), (T === utf8 orelse T === utf16 orelse T === utf32) ->
    Enc = case T of utf8 -> utf8; utf16 -> {utf16, End}; utf32 -> {utf32, End} end,
    Bin = unicode:characters_to_binary(Str, unicode, Enc),
    Op = [{atom, string}, 0, 8, nil, {string, Bin}, {integer, byte_size(Bin)}],
    eval_guard_bin_segs(Rest, Idx + 1, Fail, St, [Op | Acc]);
eval_guard_bin_segs([{g_bin_seg, _L, ValG, SizeG, Spec} | Rest], Idx, Fail, St0, Acc) ->
    Type0 = Spec.type,
    Type = case Type0 of bitstring -> binary; _ -> Type0 end,
    Unit = case Type of
        T when T in [utf8, utf16, utf32] -> 0;
        _ -> Spec.unit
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

-spec is_gc_guard_bif(atom(), arity()) -> boolean().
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
is_gc_guard_bif(Op, 1) when Op in ['not', is_atom, is_binary, is_bitstring, is_boolean, is_float, is_function, is_integer, is_list, is_map, is_number, is_pid, is_port, is_record, is_reference, is_tuple] -> false;
is_gc_guard_bif(Op, 2) when Op in ['and', 'or', 'xor', '==', '/=', '=<', '<', '>=', '>', '=:=', '=/=', is_function, is_record] -> false;
is_gc_guard_bif(is_record, 3) -> false;
is_gc_guard_bif(_, _) -> true.

%% ===================================================================
%% What the tests before have found out
%% ===================================================================

%% Each clause tests its patterns from the start. This leaves out the tests
%% whose answer is known and the parts of a value that a register has already.
%% A state is {Depth, Facts, State before the last fact}. Where paths join, what
%% holds is the state they have in common: values do not change, so that a fact
%% is true from there on. The only jumps back are to the loop of a receive, whose
%% message no fact before it is about.
%%
%% The fourth part of a state is not a fact, for it changes: the pattern of a
%% binary that is being matched, how far it is, and where each context is.
-spec known_facts(code(), #{atom() => literal_val()}) -> code().
known_facts(Code, Opts) ->
    Started = maps:from_list([{{started, V}, true} || {test, bs_start_match3, _, _, [{y, V}], _} <- Code]),
    known_facts(Code, {0, #{}, none, {none, [], #{}}}, #{}, code_at(Code, none, Opts.merge(Started))).

%% The parameters of a function that can be a match context instead of a binary:
%% it starts to match them before anything else.
-spec context_params(gen(), Always :: params()) -> [arity()].
context_params(#{code := Code, arity := Arity, next_y := NextY, entry_lbl := L}, Always) ->
    context_params(Code, case lists:keymember(protect, 1, [I || I <- Code, is_tuple(I)]) of
        true -> [];
        false -> lists:usort([V || {test, bs_start_match3, _, _, [{y, V}], _} <- Code, is_integer(V), V < Arity])
    end, NextY, maps:get(L, Always, [])).

-spec context_params(code(), [arity()], NextY :: non_neg_integer(), Always :: [arity()]) -> [arity()].
context_params(_, [], _, _) -> [];
context_params(Code, Vs, NextY, Always) ->
    try known_facts(Code, #{contexts => #{}, mine => Vs, always => Always, next_y => NextY}) of
        _ -> Vs
    catch
        throw:{not_a_context, V} -> context_params(Code, Vs -- [V], NextY, Always)
    end.

%% The parameters that are a binary, or a match context, in every call: #{Entry label => [Parameter]}. Only
%% for functions that nothing outside of the module calls. All of them are, until a call shows otherwise.
-spec binary_params([gen()], Exports :: [fa()]) -> params().
binary_params(Codes, Exports) ->
    Funs = maps:from_list([{L, true} || #{code := Code} <- Codes, {make_fun3, {f, L}, _, _, _, _} <- Code]),
    Inner = maps:from_list([{L, lists:seq(0, A - 1)} || #{name := N, arity := A, entry_lbl := L} <- Codes,
        A > 0, not is_map_key(L, Funs), {N, A} not in Exports]),
    Read = [L || #{code := Code, arity := A, entry_lbl := L} <- Codes, is_map_key(L, Inner),
        Code.any(fun({test, bs_start_match3, _, _, [{y, V}], _}) -> is_integer(V) andalso V < A; (_) -> false end)],
    {Called, Calls} = calls_to(Read, Codes, Inner, #{}, []),
    only_binaries(Inner.with(Called.keys()), Calls).

%% The calls to these functions, and to those that give them a parameter of their own
-spec calls_to([label()], [gen()], Inner :: params(), Done :: #{label() => true}, [call()]) -> {#{label() => true}, [call()]}.
calls_to([], _, _, Done, Calls) -> {Done, Calls};
calls_to(Ls, Codes, Inner, Done0, Calls0) ->
    Now = maps:from_keys(Ls, true),
    Done = Done0.merge(Now),
    Calls = lists:append([calls(St, Now) || St <- Codes]),
    More = lists:usort([From || {From, _, Kinds} <- Calls, is_map_key(From, Inner), not is_map_key(From, Done), {param, _} <- Kinds.values()]),
    calls_to(More, Codes, Inner, Done, Calls ++ Calls0).

-spec only_binaries(params(), [call()]) -> params().
only_binaries(Params, Calls) ->
    Left = lists:foldl(fun({From, To, Kinds}, Acc) ->
        Mine = maps:get(From, Acc, []),
        Acc#{To := [N || N <- Acc[To], case maps:get(N, Kinds, false) of {param, V} -> V in Mine; Is -> Is end]}
    end, Params, Calls),
    case Left of
        Params -> Params;
        _ -> only_binaries(Left, Calls)
    end.

%% The calls to these functions: {Caller, Function, #{Argument => true, if it is a binary, or false or {param, N}}}
-spec calls(gen(), Inner :: #{label() => true}) -> [call()].
calls(#{code := Code, arity := Arity, next_y := NextY, entry_lbl := From}, Inner) ->
    case [L || {Op, _, {f, L}} <- Code, Op === call orelse Op === call_last_f, is_map_key(L, Inner)] of
        [] -> [];
        _ ->
            Made = lists:foldl(fun(I, Acc) ->
                IsBin = case I of {bs_create_bin, _, _, _, _, _, _} -> true; {test, bs_get_binary2, _, _, _, _} -> true; _ -> false end,
                lists:foldl((Y, A) -> A#{Y => IsBin andalso not is_map_key(Y, A)}, Acc, [reg_id(D) || {y, D} <- element(2, uses_defs(I))])
            end, #{}, Code),
            calls(known_facts(Code, #{contexts => #{}, mine => [], always => [], next_y => NextY, arguments => {Arity, Made}}), From, Inner, #{})
    end.

-spec calls(code(), From :: label(), Inner :: #{label() => true}, Kinds :: map()) -> [call()].
calls([{arguments, Kinds} | T], From, Inner, _) -> calls(T, From, Inner, Kinds);
calls([{Op, _, {f, L}} | T], From, Inner, Kinds) when Op === call orelse Op === call_last_f, is_map_key(L, Inner) ->
    [{From, L, Kinds} | calls(T, From, Inner, #{})];
calls([_ | T], From, Inner, Kinds) -> calls(T, From, Inner, Kinds);
calls([], _, _, _) -> [].

-spec is_bin(operand(), {arity(), #{value() => boolean()}}, known()) -> boolean() | {param, arity()}.
is_bin({literal, B}, _, _) -> is_bitstring(B);
is_bin({y, Y0}, {Arity, Made}, {_, Facts, _, _}) ->
    Y = alias(reg_id(Y0), Facts),
    case Facts of
        #{{rest_of, Y} := _} -> true;
        #{{ctx, Y} := C} -> C !== false;
        #{{class, Y} := C} -> C === is_binary orelse C === is_bitstr;
        _ when map_get(Y, Made) -> true;
        _ when is_integer(Y), Y < Arity -> {param, Y};
        _ -> false
    end;
is_bin(_, _, _) -> false.

%% The steps of the test of a record in one instruction
-spec tagged_tuples(code()) -> code().
tagged_tuples([{test, is_tuple, F, [R]}, {test, test_arity, F, [R, N]}, {get_tuple_element, R, 0, _} = Get,
               {test, is_eq_exact, F, [E, {atom, _} = Tag]} | T]) when E === element(4, Get) ->
    [{test, is_tagged_tuple, F, [R, N, Tag]}, Get | tagged_tuples(T)];
tagged_tuples([I | T]) -> [I | tagged_tuples(T)];
tagged_tuples([]) -> [].

%% The code after each label, and for each register the only label after which it
%% is read, or `many`.
-spec code_at(code(), Label :: none | label(), code_at()) -> code_at().
code_at([{label, L} | T], _, At) -> code_at(T, L, At#{L => T});
code_at([I | T], L, At0) ->
    At = lists:foldl(fun
        ({x, _}, Acc) -> Acc;
        (Y, Acc) ->
            case Acc of
                #{{read, Y} := L1} when L1 !== L -> Acc#{{read, Y} := many};
                _ -> Acc#{{read, Y} => L}
            end
    end, At0, regs(element(1, uses_defs(I)))),
    code_at(T, L, At);
code_at([], _, At) -> At.

-spec known_facts(code(), dead | known(), known_at(), code_at()) -> code().
known_facts([], _, Ls, At) ->
    lists:append([[{label, L} | known_facts(Code, S, #{}, At)] || {{other, L}, {Code, S}} <- Ls.to_list().sort()]);
known_facts([{label, L} = I | T], S0, Ls, At) ->
    case Ls of
        #{L := S1} when S0 === dead -> [I | known_facts(T, S1, Ls, At)];
        #{L := S1} -> [I | known_facts(T, common(S0, S1), Ls, At)];
        _ when S0 === dead -> known_facts(T, dead, Ls, At);
        _ -> [I | known_facts(T, S0, Ls, At)]
    end;
known_facts([{Op, _} = I | T], S, Ls, At) when Op in [protect, unprotect] -> [I | known_facts(T, S, Ls, At)];
known_facts([_ | T], dead, Ls, At) -> known_facts(T, dead, Ls, At);
known_facts([{test, empty_binary, F, [{y, Y} = V], X, {Pos, Other}} | T], S, Ls, At) ->
    case is_map_key({started, Y}, At) of
        true -> known_facts([{test, bs_start_match3, F, {other, Other}, [V], X}, {bs_get_position, X, Pos, 1}, {test, bs_test_tail2, F, [X, 0]} | T], S, Ls, At);
        false -> known_facts([{test, is_eq_exact, F, [V, {literal, <<>>}]} | T], S, Ls, At)
    end;
known_facts([{moves, Ms} = I | T], S, Ls, #{arguments := Which} = At) ->
    [{arguments, maps:from_list([{N, is_bin(A, Which, S)} || {A, {x, N}} <- Ms])}, I | known_facts(T, S, Ls, At)];
known_facts([{moves, Ms} | T], S0, Ls, #{contexts := Contexts} = At) ->
    Takes = case T of
        [{Op, _, {f, L}} | _] when Op in [call, call_last_f] -> maps:get(L, Contexts, []);
        [{line, _}, {call, _, {f, L}} | _] -> maps:get(L, Contexts, []);
        _ -> []
    end,
    %% First make the binaries, then move the contexts to where they are to be read.
    {Ms1, _, _} = pass_contexts(Ms, Takes, S0, At),
    {Is, _, S1} = whole({moves, Ms1}, S0, At),
    {Ms2, Seeks, S2} = pass_contexts(Ms, Takes, S1, At),
    {[], {moves, Ms3}, _} = whole({moves, Ms2}, S2, At),
    Is ++ Seeks ++ [{moves, Ms3} | known_facts(T, S2, Ls, At)];
known_facts([I | T], S, Ls, At) ->
    case bin_step(I, S) of
        none ->
            {Is, I1, S1} = whole(I, S, At),
            Is ++ known_facts_1([I1 | T], S1, Ls, At);
        {true, Is, S1} -> Is ++ known_facts(T, S1, Ls, At);
        {false, L} ->
            L1 = follow(L, S, At),
            [{jump, {f, L1}} | known_facts(T, dead, reach(L1, S, Ls), At)];
        {unknown, [], {test, bs_start_match3, _, {other, Other}, [{y, V}] = Vs, X}, L, Failed, Passed0} ->
            %% A context that came as an argument starts where it is, and here it was already used.
            is_param(Vs, At) andalso is_map_key({started, V}, element(3, element(4, S))) andalso throw({not_a_context, V}),
            Passed = started(V, Passed0),
            %% To the end of the function, for a long one too: only what is apart from the others can have what is no binary.
            L1 = follow(maps:get(L, At), L, Failed, At, 100000),
            Apart = case is_always(Vs, At) of
                true -> [if_end];
                false -> is_param(Vs, At) andalso last_steps(maps:get(L1, At), 20, [])
            end,
            {L2, Ls1} = case Apart of
                false -> {L1, reach(L1, Failed, Ls)};
                Code -> {Other, Ls#{{other, Other} => {Code, Failed}}}
            end,
            [{test, bs_start_match3, {f, L2}, 0, Vs, X} | known_facts(T, Passed, Ls1, At)];
        {unknown, Is, I1, L, Failed, Passed} ->
            L1 = follow(L, Failed, At),
            Is ++ [setelement(3, I1, {f, L1}) | known_facts(T, Passed, reach(L1, Failed, Ls), At)]
    end.

-spec known_facts_1(code(), known(), known_at(), code_at()) -> code().
known_facts_1([{test, Op, {f, L}, [{y, Y} | More]} | T], {_, Facts, _, _} = S, Ls, At) when L > 0 ->
    V = alias(Y, Facts),
    case answer(Op, V, More, Facts) of
        true -> known_facts(T, S, Ls, At);
        false ->
            L1 = follow(L, S, At),
            [{jump, {f, L1}} | known_facts(T, dead, reach(L1, S, Ls), At)];
        unknown ->
            Failed = learn({Op, V, More}, false, S),
            L1 = follow(L, Failed, At),
            Ls1 = reach(L1, Failed, Ls),
            [{test, Op, {f, L1}, [{y, V} | More]} | known_facts(T, passed(Op, V, More, S), Ls1, At)]
    end;
known_facts_1([{get_tuple_element, {y, Y}, N, {y, D}} | T], S, Ls, At) ->
    part({get_tuple_element, {y, alias(Y, element(2, S))}, N, {y, D}}, {N, alias(Y, element(2, S))}, D, T, S, Ls, At);
known_facts_1([{get_hd, {y, Y}, {y, D}} | T], S, Ls, At) ->
    part({get_hd, {y, alias(Y, element(2, S))}, {y, D}}, {hd, alias(Y, element(2, S))}, D, T, S, Ls, At);
known_facts_1([{get_tl, {y, Y}, {y, D}} | T], S, Ls, At) ->
    part({get_tl, {y, alias(Y, element(2, S))}, {y, D}}, {tl, alias(Y, element(2, S))}, D, T, S, Ls, At);
%% A path sets each register once, but for the result of a map update.
known_facts_1([{move, {y, Y}, {y, D}} = I | T], S, Ls, At) ->
    [I | known_facts(T, learn({alias, D}, alias(Y, element(2, S)), S), Ls, At)];
known_facts_1([{move, Lit, {y, D}} = I | T], S, Ls, At) ->
    [I | known_facts(T, passed(is_eq_exact, D, [Lit], S), Ls, At)];
known_facts_1([{put_tuple2, {y, D}, {list, Es}} = I | T], S, Ls, At) ->
    [I | known_facts(T, learn({arity, D}, length(Es), learn({class, D}, is_tuple, S)), Ls, At)];
known_facts_1([{update_record, _, N, _, {y, D}, _} = I | T], S, Ls, At) ->
    [I | known_facts(T, learn({arity, D}, N, learn({class, D}, is_tuple, S)), Ls, At)];
known_facts_1([{put_map_assoc, _, _, {y, D}, _, _} = I | T], S, Ls, At) ->
    [I | known_facts(T, learn({class, D}, is_map, S), Ls, At)];
known_facts_1([{put_map_exact, {f, 0}, _, {y, D}, _, _} = I | T], S, Ls, At) ->
    [I | known_facts(T, learn({class, D}, is_map, S), Ls, At)];
%% It did not fail.
known_facts_1([{bif, map_get, {f, 0}, [_, {y, M}], _} = I | T], S, Ls, At) ->
    [I | known_facts(T, learn({class, alias(M, element(2, S))}, is_map, S), Ls, At)];
known_facts_1([{get_list, {y, Y}, {y, H}, {y, Tl}} | T], {_, Facts, _, _} = S, Ls, At) ->
    V = alias(Y, Facts),
    case is_map_key({hd, V}, Facts) orelse is_map_key({tl, V}, Facts) of
        true -> known_facts([{get_hd, {y, V}, {y, H}}, {get_tl, {y, V}, {y, Tl}} | T], S, Ls, At);
        false -> [{get_list, {y, V}, {y, H}, {y, Tl}} | known_facts(T, learn({hd, V}, H, learn({tl, V}, Tl, S)), Ls, At)]
    end;
known_facts_1([I | T], S0, Ls0, At) ->
    %% A loop and an exception come from where contexts may have moved.
    S = case I of
        {Op, _, _} when Op in [loop_rec, 'try', 'catch'] -> moved(S0);
        _ -> S0
    end,
    Ls = jumps(I).fold(Ls0, (L, Acc) -> reach(L, S, Acc)),
    [I | known_facts(T, falls(I) ? S : dead, Ls, At)].

-spec part(instr(), Key :: literal_val(), value(), code(), known(), known_at(), code_at()) -> code().
part(I, Key, D, T, {_, Facts, _, _} = S, Ls, At) ->
    case Facts of
        #{Key := R} -> [{move, {y, R}, {y, D}} | known_facts(T, learn({alias, D}, R, S), Ls, At)];
        _ -> [I | known_facts(T, learn(Key, D, S), Ls, At)]
    end.

%% Without what may have changed
-spec moved(known()) -> known().
moved({D, Facts, Up, {_, _, At}}) -> {D, Facts, Up, {none, [], At.filter((K, _) -> is_started(K))}}.

%% In some path to here a context has read this value.
-spec started(value(), known()) -> known().
started(V, {_, _, _, {X, P, At}} = S) -> matching(X, P, At#{{started, V} => true}, S).

-spec is_started(literal_val()) -> boolean().
is_started({started, _}) -> true;
is_started(_) -> false.

%% ---- Binaries. A context C reads the value V: they are the facts {ctx, V} and
%% {value_of, C}. A position is the list of the sizes before it, the last one first,
%% and numbers of bits are added up. Facts, for a position P:
%%   {at, V, P}          the register with it: something has read up to there
%%   {seg, V, P, Read}   the register with what it read, or false if it failed
%%   {nofit, V, P1}      the number of bits after P1 that V does not have
%%   {tail, V, P}        whether V ends there
%%   {rest, V, P}        the register with all that follows; {rest_of, R} is {V, P}
%%   {unit, V, P1, N, U} whether what follows P1 and N bits is a multiple of U
%%
%% Gives none, if it is something else; {true, Instructions instead, State};
%% {false, Label}; or {unknown, Instructions before, Instruction, Label, State if
%% it fails, State if not}.
-spec bin_step(instr(), known()) -> none | {true, code(), known()} | {false, label()} | {unknown, code(), instr(), label(), Failed :: known(), Passed :: known()}.
bin_step({test, bs_start_match3, {f, L}, _, [{y, Y}], {y, X}} = I, {_, Facts, _, {_, _, At}} = S) ->
    V = alias(Y, Facts),
    case Facts of
        #{{ctx, V} := C, {at, V, []} := _} -> {true, [], matching(X, [], At, add_fact({alias, X}, C, S))};
        #{{ctx, V} := false} -> {false, L};
        _ ->
            case answer(is_bitstr, V, [], Facts) of
                false -> {false, L};
                _ -> {unknown, [], setelement(5, I, [{y, V}]), L, add_fact({ctx, V}, false, S),
                      matching(X, [], At#{X => []}, add_fact({value_of, X}, V, add_fact({ctx, V}, X, S)))}
            end
    end;
bin_step({bs_get_position, {y, X}, {y, D}, Live}, {_, Facts, _, {X, P, _}} = S) ->
    {C, V} = context(X, S),
    case Facts of
        #{{at, V, P} := _} -> {true, [], S};
        _ -> {true, [{bs_get_position, {y, C}, {y, D}, Live}], add_fact({at, V, P}, D, S)}
    end;
bin_step({bs_get_tail, {y, X}, {y, D}, Live}, {_, Facts, _, {X, P, _}} = S) ->
    {C, V} = context(X, S),
    case Facts of
        #{{rest, V, P} := R} -> {true, [{move, {y, R}, {y, D}}], learn({alias, D}, R, S)};
        _ ->
            {Is, S1} = seek(C, V, P, S),
            {true, Is ++ [{bs_get_tail, {y, C}, {y, D}, Live}], learn({rest, V, P}, D, learn({rest_of, D}, {V, P}, S1))}
    end;
bin_step({test, bs_test_tail2, {f, L}, [{y, X}, 0]}, {_, Facts, _, {X, P, _}} = S) ->
    {C, V} = context(X, S),
    {N, P1} = split(P),
    case Facts of
        #{{tail, V, P} := true} -> {true, [], S};
        #{{tail, V, P} := false} -> {false, L};
        _ ->
            {Is, S1} = seek(C, V, P, S),
            {unknown, Is, {test, bs_test_tail2, {f, L}, [{y, C}, 0]}, L, learn({tail, V, P}, false, S1),
             learn({nofit, V, P1}, N + 1, learn({tail, V, P}, true, S1))}
    end;
bin_step({test, bs_test_unit, {f, L}, [{y, X}, U]}, {_, Facts, _, {X, P, _}} = S) ->
    {C, V} = context(X, S),
    {N, P1} = split(P),
    Key = {unit, V, P1, N rem U, U},
    case Facts of
        #{Key := true} -> {true, [], S};
        #{Key := false} -> {false, L};
        _ ->
            {Is, S1} = seek(C, V, P, S),
            {unknown, Is, {test, bs_test_unit, {f, L}, [{y, C}, U]}, L, learn(Key, false, S1), learn(Key, true, S1)}
    end;
bin_step({test, Op, {f, L}, [{y, X} | Args]}, {_, _, _, {X, P, _}} = S) when Op in [bs_skip_bits2, bs_match_string] ->
    bin_read(Op, Args, none, C -> {test, Op, {f, L}, [{y, C} | Args]}, L, X, P, S);
bin_step({test, Op, {f, L}, Live, [{y, X} | Args], {y, D}}, {_, _, _, {X, P, _}} = S) ->
    bin_read(Op, Args, D, C -> {test, Op, {f, L}, Live, [{y, C} | Args], {y, D}}, L, X, P, S);
bin_step(_, _) -> none.

-spec bin_read(atom(), [literal_val()], none | value(), fun((value()) -> instr()), label(), value(), position(), known()) -> {true, code(), known()} | {false, label()} | {unknown, code(), instr(), label(), Failed :: known(), Passed :: known()}.
bin_read(Op, Args, D, Instr, L, X, P, {_, Facts, _, {_, _, At}} = S) ->
    {C, V} = context(X, S),
    {Size, P1} = after_read(Op, Args, P, Facts),
    Key = {seg, V, P, {Op, case Args of [{y, Y} | More] -> [{y, alias(Y, Facts)} | More]; _ -> Args end}},
    {N, Before} = split(P1),
    Fits = case Facts of #{{nofit, V, Before} := M} -> N < M; _ -> true end,
    case Facts of
        #{Key := false} -> {false, L};
        _ when not Fits, is_integer(Size) -> {false, L};
        #{{at, V, P1} := _} when Op === bs_skip_bits2 -> {true, [], matching(X, P1, At, S)};
        #{Key := true, {at, V, P1} := _} -> {true, [], matching(X, P1, At, S)};
        #{Key := R, {at, V, P1} := _} -> {true, [{move, {y, R}, {y, D}}], matching(X, P1, At, learn({alias, D}, R, S))};
        _ ->
            {Is, S1} = seek(C, V, P, S),
            Failed = learn(Key, false, moved(S1)),
            %% These fail only for lack of bits.
            Sized = is_integer(Size) andalso Op in [bs_skip_bits2, bs_get_integer2, bs_get_binary2],
            Passed = learn(Key, case D of none -> true; _ -> D end, matching(X, P1, At#{C => P1}, S1)),
            {unknown, Is, Instr(C), L,
             Sized ? learn({nofit, V, Before}, N, Failed) : Failed,
             is_integer(Size) andalso Size > 0 ? learn({tail, V, P}, false, Passed) : Passed}
    end.

%% The size of a read in bits, if it is known, and the position after it
-spec after_read(atom(), [literal_val()], position(), facts()) -> {Bits :: none | integer(), position()}.
after_read(bs_match_string, [Bits, _], P, _) -> {Bits, add_bits(Bits, P)};
after_read(_, [{integer, N}, Unit, _], P, _) when N >= 0 -> {N * Unit, add_bits(N * Unit, P)};
after_read(_, [{y, Y}, Unit, _], P, Facts) -> {none, [{alias(Y, Facts), Unit} | P]};
after_read(Op, Args, P, _) -> {none, [{Op, Args} | P]}.

-spec add_bits(integer(), position()) -> position().
add_bits(0, P) -> P;
add_bits(N, P) -> {N0, P1} = split(P), [N0 + N | P1].

-spec split(position()) -> {integer(), position()}.
split([N | P]) when is_integer(N) -> {N, P};
split(P) -> {0, P}.

-spec matching(literal_val(), position(), #{literal_val() => position() | true}, known()) -> known().
matching(X, P, At, S) -> setelement(4, S, {X, P, At}).

-spec context(value(), known()) -> {Context :: value(), Value :: value()}.
context(X, {_, Facts, _, _}) ->
    C = alias(X, Facts),
    {C, maps:get({value_of, C}, Facts)}.

%% Take the context there, if it is not.
-spec seek(Context :: value(), Value :: value(), position(), known()) -> {code(), known()}.
seek(C, V, P, {_, Facts, _, {X, P0, At}} = S) ->
    case At of
        #{C := P} -> {[], S};
        _ -> {[{bs_set_position, {y, C}, {y, maps:get({at, V, P}, Facts)}}], setelement(4, S, {X, P0, At#{C => P}})}
    end.

%% Arguments that are the rest of what a context reads become the context, if
%% the function takes it. The function moves it.
-spec pass_contexts([{operand(), {x, arity()}}], Takes :: [arity()], known(), code_at()) -> {[{operand(), {x, arity()}}], code(), known()}.
pass_contexts(Ms, [], {_, Facts, _, _} = S, _) -> {[{known_as(A, Facts), X} || {A, X} <- Ms], [], S};
pass_contexts(Ms, Takes, {_, Facts, _, _} = S0, #{mine := Mine}) ->
    {Ms1, {Seeks, S, Cs}} = lists:mapfoldl(fun({A, {x, N} = X}, {Is, S, Cs}) ->
        A1 = known_as(A, Facts),
        case N in Takes andalso reader(A1, Mine, S) of
            {C, V, P} ->
                case C in Cs of
                    true -> {{A1, X}, {Is, S, Cs}};
                    false ->
                        {Is1, S1} = seek(C, V, P, S),
                        {{{y, C}, X}, {Is1 ++ Is, S1, [C | Cs]}}
                end;
            _ -> {{A1, X}, {Is, S, Cs}}
        end
    end, {[], S0, []}, Ms),
    {X0, P0, At} = element(4, S),
    {Ms1, Seeks, matching(X0, P0, At.without(Cs), S)}.

-spec known_as(operand(), facts()) -> operand().
known_as({y, Y}, Facts) when is_integer(Y); element(1, Y) === tmp_y -> {y, alias(Y, Facts)};
known_as(A, _) -> A.

%% Where a parameter is no binary, the end of the function that others reach with
%% a context has to be apart: only there its value is as it came.
-spec is_param([literal_val()], code_at()) -> boolean().
is_param([{y, V}], #{mine := Mine}) -> V in Mine.

-spec is_always([literal_val()], code_at()) -> boolean().
is_always([{y, V}], #{always := Always}) -> V in Always.

-spec last_steps(code(), non_neg_integer(), code()) -> code() | false.
last_steps([{Op, _} | _], _, _) when Op in [label, protect, unprotect] -> false;
last_steps([I | T], N, Acc) when N > 0 ->
    case {jumps(I), falls(I)} of
        {[], true} -> last_steps(T, N - 1, [I | Acc]);
        {[], false} -> lists:reverse(Acc, [I]);
        _ -> false
    end;
last_steps(_, _, _) -> false.

%% The context that has this value from a position on
-spec reader(operand(), [arity()], known()) -> {Context :: value(), Value :: value(), position()} | none.
reader({y, R}, Mine, {_, Facts, _, {_, _, At}}) ->
    Rest = case Facts of
        #{{rest_of, R} := VP} -> VP;
        _ -> R in Mine ? {R, []} : none
    end,
    case Rest of
        {V, P} ->
            case Facts of
                #{{ctx, V} := C, {at, V, P} := _} when C !== false -> {C, V, P};
                #{{ctx, V} := C} when C !== false, map_get(C, At) === P -> {C, V, P};
                _ -> none
            end;
        none -> none
    end;
reader(_, _, _) -> none.

%% A parameter that may be a context is made a binary again where something else
%% needs it.
-spec whole(instr(), known(), code_at()) -> {code(), instr(), known()}.
whole(I, S, #{mine := []}) -> {[], I, S};
whole(I, {_, Facts, _, _} = S, #{mine := Mine, next_y := NextY}) ->
    {Uses, _} = uses_defs(I),
    {IsRev, I1, S1} = lists:foldl(fun(V, {Is, I0, S0}) ->
        case Facts of
            #{{ctx, V} := false} -> {Is, I0, S0};
            #{{ctx, V} := C, {at, V, []} := _} ->
                {Is1, Sa} = case element(2, S0) of
                    #{{whole, V} := _} -> {[], S0};
                    _ ->
                        {Seek, Sb} = seek(C, V, [], S0),
                        {Seek ++ [{bs_get_tail, {y, C}, {y, NextY + V}, 1}], add_fact({whole, V}, true, Sb)}
                end,
                {lists:reverse(Is1, Is), replace({y, V}, {y, NextY + V}, I0), Sa};
            _ -> throw({not_a_context, V})
        end
    end, {[], I, S}, [V || V <- Mine, {y, V} in Uses]),
    {lists:reverse(IsRev), I1, S1}.

-spec replace(literal_val(), literal_val(), T) -> T when T :: term().
replace(A, B, A) -> B;
replace(A, B, T) when is_tuple(T) -> list_to_tuple(replace(A, B, tuple_to_list(T)));
replace(A, B, [H | T]) -> [replace(A, B, H) | replace(A, B, T)];
replace(_, _, T) -> T.

%% Where to go instead of L: past the clauses that cannot match, given the facts.
%% A part of a value is passed over only if no other label needs its register.
-spec follow(label(), known(), code_at()) -> label().
follow(L, S, At) -> follow(maps:get(L, At), L, S, At, 40).

-spec follow(code(), label(), known(), code_at(), Steps :: non_neg_integer()) -> label().
follow([{label, L} | T], _, S, At, N) -> follow(T, L, S, At, N);
follow([{jump, {f, L}} | _], _, S, At, N) when N > 0 -> follow(maps:get(L, At), L, S, At, N - 1);
follow([{test, Op, {f, L1}, [{y, Y} | More]} | T], L, {_, Facts, _, _} = S, At, N) when N > 0, L1 > 0 ->
    case answer(Op, alias(Y, Facts), More, Facts) of
        true -> follow(T, L, S, At, N - 1);
        false -> follow(maps:get(L1, At), L1, S, At, N - 1);
        unknown -> L
    end;
follow([{get_tuple_element, {y, Y}, I, {y, D}} | T], L, {_, Facts, _, _} = S, At, N) when N > 0 ->
    V = alias(Y, Facts),
    Read = maps:get({read, reg_id(D)}, At, L),
    case Facts of
        #{{I, V} := R} when Read === L -> follow(T, L, learn({alias, D}, R, S), At, N - 1);
        _ -> L
    end;
follow([{test, empty_binary, {f, L1}, [{y, Y}], _, _} | T], L, {_, Facts, _, _} = S, At, N) when N > 0 ->
    V = alias(Y, Facts),
    case Facts of
        #{{ctx, V} := false} -> follow(maps:get(L1, At), L1, S, At, N - 1);
        #{{tail, V, []} := false} -> follow(maps:get(L1, At), L1, S, At, N - 1);
        #{{tail, V, []} := true} -> follow(T, L, S, At, N - 1);
        _ -> L
    end;
follow([I | T], L, S, At, N) when N > 0 ->
    case bin_step(I, S) of
        {false, L1} -> follow(maps:get(L1, At), L1, S, At, N - 1);
        {true, [], S1} -> follow(T, L, S1, At, N - 1);
        {true, [{move, _, {y, D}}], S1} ->
            case maps:get({read, reg_id(D)}, At, L) of
                L -> follow(T, L, S1, At, N - 1);
                _ -> L
            end;
        _ -> L
    end;
follow(_, L, _, _, _) -> L.

-spec alias(T, facts()) -> T when T :: term().
alias(Y, Facts) ->
    case Facts of
        #{{alias, Y} := V} -> V;
        _ -> Y
    end.

-spec learn(literal_val(), literal_val(), known()) -> known().
learn(Key, Value, {_, Facts, _, _} = S) when map_size(Facts) < 64 -> add_fact(Key, Value, S);
learn(_, _, S) -> S.

-spec add_fact(literal_val(), literal_val(), known()) -> known().
add_fact(Key, Value, {Depth, Facts, _, Match} = S) -> {Depth + 1, Facts#{Key => Value}, S, Match}.

-spec reach(label(), known(), known_at()) -> known_at().
reach(L, S, Ls) ->
    case Ls of
        #{L := S1} -> Ls#{L := common(S, S1)};
        _ -> Ls#{L => S}
    end.

-spec common(known(), known()) -> known().
common({_, _, _, {X1, P1, At1}} = S1, {_, _, _, {X2, P2, At2}} = S2) ->
    {X, P} = case {X1, P1} of {X2, P2} -> {X1, P1}; _ -> {none, []} end,
    At = maps:merge(At1.filter((C, Pos) -> is_started(C) orelse maps:get(C, At2, none) === Pos), At2.filter((C, _) -> is_started(C))),
    setelement(4, common_facts(S1, S2), {X, P, At}).

-spec common_facts(known(), known()) -> known().
common_facts({D, Facts, _, _} = S, {D, Facts, _, _}) -> S;
common_facts({D1, _, Up, _}, {D2, _, _, _} = S2) when D1 > D2 -> common_facts(Up, S2);
common_facts({D1, _, _, _} = S1, {D2, _, Up, _}) when D1 < D2 -> common_facts(S1, Up);
common_facts({_, _, Up1, _}, {_, _, Up2, _}) -> common_facts(Up1, Up2).

%% After a test that did not jump
-spec passed(atom(), literal_val(), [literal_val()], known()) -> known().
passed(test_arity, V, [N], S) -> learn({arity, V}, N, S);
passed(is_eq_exact, V, [Lit], S) ->
    case class(Lit) of
        unknown -> S;
        C -> learn({value, V}, Lit, learn({class, V}, C, S))
    end;
passed(is_function2, _, _, S) -> S;
passed(Op, V, [], S) ->
    case Op of
        is_tuple -> learn({class, V}, Op, S);
        is_nonempty_list -> learn({class, V}, Op, S);
        is_nil -> learn({class, V}, Op, S);
        is_atom -> learn({class, V}, Op, S);
        is_integer -> learn({class, V}, Op, S);
        is_map -> learn({class, V}, Op, S);
        is_binary -> learn({class, V}, Op, S);
        _ -> learn({Op, V, []}, true, S)
    end;
passed(_, _, _, S) -> S.

-spec class(literal_val()) -> is_atom | is_integer | is_nil | unknown.
class({atom, _}) -> is_atom;
class({integer, _}) -> is_integer;
class(nil) -> is_nil;
class(_) -> unknown.

-spec answer(atom(), literal_val(), [literal_val()], facts()) -> literal_val().
answer(Op, V, More, Facts) ->
    case Facts of
        #{{Op, V, More} := Known} -> Known;
        #{{arity, V} := N} when Op === test_arity -> [N] === More;
        #{{value, V} := Lit} when Op === is_eq_exact ->
            case class(hd(More)) of
                unknown -> unknown;
                _ -> [Lit] === More
            end;
        #{{class, V} := C} ->
            case Op of
                C -> true;
                is_eq_exact -> case class(hd(More)) of unknown -> unknown; C -> unknown; _ -> false end;
                is_list -> C === is_nonempty_list orelse C === is_nil;
                is_number -> C === is_integer;
                is_bitstr when C === is_binary -> true;
                is_boolean when C === is_atom -> unknown;
                is_tuple -> false;
                is_nonempty_list -> false;
                is_nil -> false;
                is_atom -> false;
                is_integer -> false;
                is_float -> false;
                is_map -> false;
                is_binary -> false;
                is_bitstr -> false;
                is_boolean -> false;
                _ -> unknown
            end;
        _ -> unknown
    end.

%% ===================================================================
%% Registers and stack frame
%% ===================================================================

%% The generator gives each value a Y register of its own and says nothing
%% about the frame. Here a value goes to an X register, or to the stack when
%% something is called while it is needed, and the frame starts only in the
%% paths that call. A function that calls nothing has none.
-spec allocate_registers(code(), arity(), Tags :: non_neg_integer(), label()) -> {code(), label()}.
allocate_registers(Code0, Arity, Tags, NextLbl0) ->
    Params = {moves, [{{x, I}, {y, I}} || I <- lists:seq(0, Arity - 1)]},
    Code = mark_calls(tagged_tuples(Code0)),
    {Is, NextLbl} = place_frames([Params | Code], NextLbl0),
    try assign_registers(Is, #{}, Arity, Tags) of
        Res -> make_selects(Res, NextLbl)
    catch
        throw:too_many_registers ->
            {Is1, NextLbl1} = place_frames([frame, Params | Code], NextLbl0),
            make_selects(assign_registers(Is1, all, Arity, Tags), NextLbl1)
    end.

%% `frame` goes where the frame is needed at the latest, before the arguments.
-spec mark_calls(code()) -> code().
mark_calls([{moves, _} = M, {line, _} = L, I | T]) ->
    case needs_frame(I) of
        true -> [frame, M, L, I | mark_calls(T)];
        false -> [M, L | mark_calls([I | T])]
    end;
mark_calls([{moves, _} = M, I | T]) ->
    case needs_frame(I) of
        true -> [frame, M, I | mark_calls(T)];
        false -> [M | mark_calls([I | T])]
    end;
mark_calls([I | T]) ->
    case needs_frame(I) of
        true -> [frame, I | mark_calls(T)];
        false -> [I | mark_calls(T)]
    end;
mark_calls([]) -> [].

-spec needs_frame(instr()) -> boolean().
needs_frame({call_ext, _, _} = I) -> not is_exit(I);
needs_frame(send) -> true;
needs_frame({call, _, _}) -> true;
needs_frame({call_fun, _}) -> true;
needs_frame({apply, _}) -> true;
needs_frame({apply_last_f, _}) -> true;
needs_frame({'catch', _, _}) -> true;
needs_frame({'try', _, _}) -> true;
needs_frame(_) -> false.

%% Calls that never return, as the OTP compiler sees them
-spec is_exit(instr()) -> boolean().
is_exit({call_ext, A, {extfunc, erlang, F, A}}) ->
    (F === error andalso (A === 1 orelse A === 2)) orelse (A === 1 andalso (F === exit orelse F === throw));
is_exit(_) -> false.

%% Gives [{Instruction, whether there is a frame before it}] without the code
%% that nothing reaches. But for the loop of a receive, which has a frame
%% already, every jump is forward: one pass knows the state at each label.
-spec place_frames(code(), label()) -> {[framed()], label()}.
place_frames(Code, NextLbl) ->
    {States, Late} = label_frames(Code, false, #{}, #{}),
    {Entries, NextLbl1} = lists:mapfoldl((L, N) -> {{L, N}, N + 1}, NextLbl, Late.keys().sort()),
    {place_frames(Code, false, States, Entries.to_map(), []), NextLbl1}.

%% States: labels reached => whether with a frame. Late: those with a frame
%% that some path reaches without one.
-spec label_frames(code(), State :: dead | boolean(), #{label() => boolean()}, #{label() => true}) -> {#{label() => boolean()}, #{label() => true}}.
label_frames([], _, States, Without) ->
    {States, Without.filter((L, _) -> maps:get(L, States))};
label_frames([I | T], State0, States0, Without0) ->
    State = case I of
        {label, L} ->
            case {State0, States0} of
                {dead, #{L := F}} -> F;
                {dead, _} -> dead;
                {_, #{L := F}} -> F orelse State0;
                _ -> State0
            end;
        frame when State0 !== dead -> true;
        _ -> State0
    end,
    case State of
        dead -> label_frames(T, dead, States0, Without0);
        _ ->
            Ls = case I of {label, L1} -> [L1]; _ -> jumps(I) end,
            From = case I of {label, _} when State0 !== dead -> State0; {label, _} -> true; _ -> State end,
            States = lists:foldl(fun(L2, S) ->
                case S of
                    #{L2 := true} -> S;
                    _ -> S#{L2 => State}
                end
            end, States0, Ls),
            Without = case From of
                true -> Without0;
                false -> Ls.fold(Without0, (L2, S) -> S#{L2 => true})
            end,
            label_frames(T, falls(I) ? State : dead, States, Without)
    end.

-spec place_frames(code(), State :: dead | boolean(), #{label() => boolean()}, Entries :: #{label() => label()}, [framed()]) -> [framed()].
place_frames([], _, _, _, Acc) -> Acc.reverse();
place_frames([{label, L} = I | T], State0, States, Entries, Acc) ->
    case {States, Entries} of
        {#{L := State}, #{L := Entry}} ->
            %% Paths without a frame get theirs here.
            Skip = case State0 of true -> [{{jump, {f, L}}, true}]; _ -> [] end,
            place_frames(T, State, States, Entries, [{I, true}, {allocate, false}, {{label, Entry}, false} | Skip ++ Acc]);
        {#{L := State}, _} -> place_frames(T, State, States, Entries, [{I, State} | Acc]);
        _ -> place_frames(T, dead, States, Entries, Acc)
    end;
place_frames([I | T], State, States, Entries, Acc) when element(1, I) === protect; element(1, I) === unprotect ->
    place_frames(T, State, States, Entries, [{I, State} | Acc]);
place_frames([_ | T], dead, States, Entries, Acc) ->
    place_frames(T, dead, States, Entries, Acc);
place_frames([frame | T], State, States, Entries, Acc) ->
    place_frames(T, true, States, Entries, State ? Acc : [{allocate, false} | Acc]);
place_frames([I0 | T], State, States, Entries, Acc) ->
    I = case State of true -> I0; false -> map_labels(L -> maps:get(L, Entries, L), I0) end,
    place_frames(T, falls(I) ? State : dead, States, Entries, [{I, State} | Acc]).

-spec falls(instr()) -> boolean().
falls({call_ext, _, _} = I) -> not is_exit(I);
falls(I) when is_tuple(I) -> falls(element(1, I));
falls(jump) -> false;
falls(no_clause) -> false;
falls(call_last_f) -> false;
falls(call_ext_last_f) -> false;
falls(apply_last_f) -> false;
falls(badmatch) -> false;
falls(badrecord) -> false;
falls(case_end) -> false;
falls(try_case_end) -> false;
falls(select_val) -> false;
falls(loop_rec_end) -> false;
falls(wait) -> false;
falls(return) -> false;
falls(call_only) -> false;
falls(call_last) -> false;
falls(call_ext_only) -> false;
falls(call_ext_last) -> false;
falls(apply_last) -> false;
falls(if_end) -> false;
falls(_) -> true.

%% Labels of the function an instruction may go to
-spec jumps(instr()) -> [label()].
jumps({jump, {f, L}}) -> [L];
jumps({test, _, {f, L}, _}) -> [L];
jumps({test, _, {f, L}, _, _, _}) -> [L];
jumps({select_val, _, {f, L}, {list, Cases}}) -> [L | [C || {f, C} <- Cases]];
jumps({Op, _, {f, L}}) when Op in ['try', 'catch'] -> [L];
jumps({Op, {f, L}, _}) when Op in [loop_rec, wait_timeout] -> [L];
jumps({Op, {f, L}}) when Op in [loop_rec_end, wait] -> [L];
jumps({bif, _, {f, L}, _, _}) when L > 0 -> [L];
jumps({gc_bif, _, {f, L}, _, _, _}) when L > 0 -> [L];
jumps(I) when is_tuple(I), tuple_size(I) >= 3 ->
    case lists:member(element(1, I), [put_map_assoc, put_map_exact, get_map_elements, bs_create_bin, put_record,
                                      get_record_field, get_record_elements]) andalso element(2, I) of
        {f, L} when L > 0 -> [L];
        _ -> []
    end;
jumps(_) -> [].

-spec map_labels(fun((label()) -> label()), instr()) -> instr().
map_labels(F, {select_val, S, {f, L}, {list, Cases}}) ->
    {select_val, S, {f, F(L)}, {list, [case C of {f, C1} -> {f, F(C1)}; _ -> C end || C <- Cases]}};
map_labels(F, I) ->
    case jumps(I) of
        [L] -> list_to_tuple([case E of {f, L} -> {f, F(L)}; _ -> E end || E <- tuple_to_list(I)]);
        [] -> I
    end.

%% What an instruction reads and writes
-spec uses_defs(instr()) -> {Uses :: [literal_val()], Defs :: [literal_val()]}.
uses_defs({moves, Ms}) -> lists:unzip(Ms);
uses_defs({move, S, D}) -> {[S], [D]};
uses_defs({get_list, S, H, T}) -> {[S], [H, T]};
uses_defs({get_hd, S, D}) -> {[S], [D]};
uses_defs({get_tl, S, D}) -> {[S], [D]};
uses_defs({get_tuple_element, S, _, D}) -> {[S], [D]};
uses_defs({put_list, H, T, D}) -> {[H, T], [D]};
uses_defs({put_tuple2, D, {list, Es}}) -> {Es, [D]};
uses_defs({gc_bif, _, _, _, Es, D}) -> {Es, [D]};
uses_defs({bif, _, _, Es, D}) -> {Es, [D]};
uses_defs({test, _, _, Es}) -> {Es, []};

uses_defs({Op, _, S, D, _, {list, Es}}) when Op in [put_map_assoc, put_map_exact] -> {[S | Es], [D]};
uses_defs({put_record, _, _, S, D, _, {list, Es}}) -> {[S | Es], [D]};
uses_defs({update_record, _, _, S, D, {list, Es}}) -> {[S | Es], [D]};
uses_defs({get_record_field, _, S, _, _, D}) -> {[S], [D]};
uses_defs({get_record_elements, _, S, {list, Es}}) -> {[S], element(2, keys_values(Es))};
uses_defs({get_map_elements, _, S, {list, Es}}) ->
    {Ks, Ds} = keys_values(Es),
    {[S | Ks], Ds};
uses_defs({bs_create_bin, _, _, _, _, D, {list, Es}}) -> {Es, [D]};
uses_defs({bs_get_tail, S, D, _}) -> {[S], [D]};
uses_defs({bs_get_position, S, D, _}) -> {[S], [D]};
uses_defs({bs_set_position, S, P}) -> {[S, P], []};
uses_defs({test, empty_binary, _, Es, _, _}) -> {Es, []};
uses_defs({test, _, _, _, Es, D}) -> {Es, [D]};
uses_defs({make_fun3, _, _, _, D, {list, Es}}) -> {Es, [D]};
uses_defs({select_val, S, _, _}) -> {[S], []};
uses_defs({wait_timeout, _, S}) -> {[S], []};
uses_defs({loop_rec, _, D}) -> {[], [D]};
uses_defs({recv_marker_use, S}) -> {[S], []};
uses_defs({Op, S}) when Op in [badmatch, badrecord, case_end, try_case_end] -> {[S], []};
uses_defs({Op, A, _}) when Op in [call, call_ext] -> {first_x(A), [{x, 0}]};
uses_defs({Op, A, _}) when Op in [call_last_f, call_ext_last_f, no_clause] -> {first_x(A), []};
uses_defs({call_fun, A}) -> {first_x(A + 1), [{x, 0}]};
uses_defs({apply, A}) -> {first_x(A + 2), [{x, 0}]};
uses_defs({apply_last_f, A}) -> {first_x(A + 2), []};
uses_defs({try_case, _}) -> {[], first_x(3)};
uses_defs({catch_end, _}) -> {[{x, 0}], [{x, 0}]};
uses_defs(send) -> {first_x(2), [{x, 0}]};
uses_defs(return) -> {[{x, 0}], []};
uses_defs(build_stacktrace) -> {[{x, 0}], [{x, 0}]};
uses_defs(raw_raise) -> {first_x(3), [{x, 0}]};
uses_defs(_) -> {[], []}.

-spec keys_values([literal_val()]) -> {[literal_val()], [literal_val()]}.
keys_values([K, V | T]) ->
    {Ks, Vs} = keys_values(T),
    {[K | Ks], [V | Vs]};
keys_values([]) -> {[], []}.

-spec first_x(non_neg_integer()) -> [{x, non_neg_integer()}].
first_x(N) -> [{x, I} || I <- lists:seq(0, N - 1)].

%% Instructions after which X registers have no value but what they write
-spec kills_x(instr()) -> boolean().
kills_x(I) when is_tuple(I) -> kills_x(element(1, I));
kills_x(call) -> true;
kills_x(call_ext) -> true;
kills_x(call_fun) -> true;
kills_x(apply) -> true;
kills_x(send) -> true;
kills_x(loop_rec) -> true;
kills_x(loop_rec_end) -> true;
kills_x(wait) -> true;
kills_x(wait_timeout) -> true;
kills_x(timeout) -> true;
kills_x(try_case) -> true;
kills_x(catch_end) -> true;
kills_x(build_stacktrace) -> true;
kills_x(raw_raise) -> true;
kills_x(_) -> false.

%% The registers of a list of operands, as numbers for Y and {x, N} for X
-spec regs([literal_val()]) -> [reg()].
regs([{x, _} = X | T]) -> [X | regs(T)];
regs([{y, {try_y, _}} | T]) -> regs(T);
regs([{y, Y} | T]) -> [reg_id(Y) | regs(T)];
regs([_ | T]) -> regs(T);
regs([]) -> [].

-spec reg_id(value()) -> integer().
reg_id({tmp_y, Y}) -> Y;
reg_id(Y) -> Y.

%% Stack: the values that something is called over, or `all` to put them all there
-spec assign_registers([framed()], stack(), arity(), Tags :: non_neg_integer()) -> code().
assign_registers(Is0, Stack0, Arity, Tags) ->
    {Is, Stack} = liveness(Is0.reverse(), Stack0, #{}),
    %% A value read on a path that does not set it: a defect of the passes before.
    case Is of
        [{_, _, _, In} | _] -> [] = [V || V <- In.keys(), is_integer(V)];
        [] -> ok
    end,
    {Conflicts, Hints} = Is.fold({#{}, #{}}, (I, Acc) -> conflicts(I, Stack, Acc)),
    {Xs, Ys} = color(Is, Stack, Conflicts, Hints),
    NumY = Ys.values().fold(0, (Y, M) -> max(Y + 1, M)),
    Valid = maps:from_list([{X, true} || {x, X} <- first_x(Arity)]),
    %% Where there is no telling from the code before which registers hold a term
    Unknown = maps:from_list([{L, #{}} || {{Op, _, _} = I, _, _, _} <- Is, Op === 'try' orelse Op === 'catch' orelse Op === wait_timeout, L <- jumps(I)]
        ++ [{L, #{}} || {{Op, _} = I, _, _, _} <- Is, Op === loop_rec_end orelse Op === wait, L <- jumps(I)]),
    thread_jumps(clean(rewrite(Is, #{x => Xs, y => Ys, stack => Stack, slots => NumY, tags => Tags, at => Unknown}, Valid, []), [])).

-spec on_stack(integer(), stack()) -> boolean().
on_stack(_, all) -> true;
on_stack(V, Stack) -> is_map_key(V, Stack).

%% Gives [{Instruction, Frame, Live, Kept}]: the registers needed after it (at a
%% label, from it on), and those that it must keep for any way it may go.
-spec liveness([framed()], stack(), Loops :: #{label() => live()}) -> {[lived()], stack()}.
liveness(Rev, Stack0, Loops0) ->
    {Is, Stack, Loops} = liveness(Rev, #{}, #{}, [], Stack0, Loops0, #{}, []),
    %% The start of a receive comes before the jumps to it only the second time.
    case Loops === Loops0 of
        true -> {Is, Stack};
        false -> liveness(Rev, Stack0, Loops)
    end.

-spec liveness([framed()], live(), #{label() => live()}, Handlers :: [live()], stack(), Loops :: #{label() => live()}, Back :: #{label() => live()}, [lived()]) -> {[lived()], stack(), #{label() => live()}}.
liveness([], _Live, _Labels, _Handlers, Stack, _Loops, Back, Is) -> {Is, Stack, Back};
liveness([{{unprotect, L}, _} | T], Live, Labels, Handlers, Stack0, Loops, Back, Is) ->
    %% Whatever fails until `protect` goes to L, where only the stack is left.
    Outer = case Handlers of [H | _] -> H; [] -> #{} end,
    Handler = Outer.merge(maps:get(L, Labels, #{}).filter((V, _) -> is_integer(V))),
    Stack = case Stack0 of all -> all; _ -> Stack0.merge(Handler) end,
    liveness(T, Live.merge(Handler), Labels, [Handler | Handlers], Stack, Loops, Back, Is);
liveness([{{protect, _}, _} | T], Live, Labels, [_ | Handlers], Stack, Loops, Back, Is) ->
    liveness(T, Live, Labels, Handlers, Stack, Loops, Back, Is);
liveness([{{label, L} = I, F} | T], Live, Labels, Handlers, Stack, Loops, Back0, Is) ->
    Back = case Back0 of #{L := _} -> Back0#{L => Live}; _ -> Back0 end,
    liveness(T, Live, Labels#{L => Live}, Handlers, Stack, Loops, Back, [{I, F, Live, Live} | Is]);
liveness([{I0, F} | T], Live0, Labels, Handlers, Stack0, Loops, Back0, Is) ->
    After = case falls(I0) of
        true -> Live0;
        false -> case Handlers of [H | _] -> H; [] -> #{} end
    end,
    case unused(I0, After) of
        none -> liveness(T, After, Labels, Handlers, Stack0, Loops, Back0, Is);
        I ->
            {Failed, Back} = lists:foldl(fun(L, {Acc, B}) ->
                case Labels of
                    #{L := At} -> {join(At, Acc), B};
                    _ -> {join(maps:get(L, Loops, #{}), Acc), B#{L => #{}}}
                end
            end, {#{}, Back0}, jumps(I)),
            {Uses, Defs} = uses_defs(I),
            Rest = After.without(regs(Defs)),
            Stack = case Stack0 !== all andalso kills_x(I) of
                true -> Stack0.merge(join(Rest, Failed).filter((V, _) -> is_integer(V)));
                false -> Stack0
            end,
            Kept = lists:foldl((R, M) -> M#{R => true}, join(Rest, Failed), regs(Uses)),
            liveness(T, Kept, Labels, Handlers, Stack, Loops, Back, [{I, F, After, Kept} | Is])
    end.

-spec join(live(), live()) -> live().
join(A, B) when map_size(B) === 0 -> A;
join(A, B) when map_size(A) === 0 -> B;
join(A, B) -> A.merge(B).

%% An instruction without the results that nothing needs
-spec unused(instr(), live()) -> instr() | none.
unused({moves, Ms}, Live) ->
    case [M || {_, D} = M <- Ms, needed(D, Live)] of
        [] -> none;
        Ms1 -> {moves, Ms1}
    end;
unused({get_list, S, H, T} = I, Live) ->
    case {needed(H, Live), needed(T, Live)} of
        {true, true} -> I;
        {true, false} -> {get_hd, S, H};
        {false, true} -> {get_tl, S, T};
        _ -> none
    end;
unused(I, Live) when element(1, I) === move; element(1, I) === get_hd; element(1, I) === get_tl; element(1, I) === get_tuple_element ->
    case needed(element(tuple_size(I), I), Live) of
        true -> I;
        false -> none
    end;
unused({Op, _, D, _} = I, Live) when Op in [bs_get_tail, bs_get_position] ->
    case needed(D, Live) of
        true -> I;
        false -> none
    end;
unused({test, Op, F, _, Args, D} = I, Live) when Op in [bs_get_integer2, bs_get_binary2] ->
    case needed(D, Live) of
        true -> I;
        false -> {test, bs_skip_bits2, F, Args}
    end;
unused(I, _) -> I.

-spec needed(operand(), live()) -> boolean().
needed({y, {try_y, _}}, _) -> true;
needed(R, Live) -> [Id] = regs([R]), is_map_key(Id, Live).

%% Values needed at the same time cannot share a register. A value on the
%% stack has two of them, {v, V} until the frame starts and {s, V} after it.
-spec conflicts(lived(), stack(), {conflicts(), hints()}) -> {conflicts(), hints()}.
conflicts({allocate, _, Live, _}, Stack, {Cs, Hints}) ->
    Vs = [{s, V} || V <- Live.keys(), is_integer(V), on_stack(V, Stack)],
    {add_conflicts(Vs, Vs, Cs), Hints};
conflicts({I, F, Live, Kept}, Stack, {Cs, Hints0}) ->
    {_, Defs} = uses_defs(I),
    case regs(Defs) of
        [] -> {Cs, Hints0};
        Ds0 ->
            Ds = places(Ds0, F, Stack),
            %% These may write some results before they fail.
            Alive0 = case I of
                {get_record_elements, _, _, _} -> Live.merge(Kept);
                {get_map_elements, _, _, _} -> Live.merge(Kept);
                _ -> Live
            end,
            Alive1 = places(Alive0.keys(), F, Stack),
            Alive = case Ds of [_] -> Alive1; _ -> Ds ++ Alive1 end,
            Copies = case I of
                {moves, Ms} -> Ms;
                {move, S, D} -> [{S, D}];
                _ -> []
            end,
            case [{A, B} || {S1, D1} <- Copies, [A] <- [places(regs([S1]), F, Stack)], [B] <- [places(regs([D1]), F, Stack)]] of
                [] -> {add_conflicts(Ds, Alive, Cs), Hints0};
                Pairs ->
                    Hints = Pairs.fold(Hints0, ({A, B}, Hs) -> add_hint(A, B, add_hint(B, A, Hs))),
                    %% A copy may share the register of its source, and of its other copies.
                    {lists:foldl(fun(D, Acc) ->
                        Same = case lists:keyfind(D, 2, Pairs) of
                            {S2, _} -> [S2 | [B || {A, B} <- Pairs, A === S2]];
                            false -> []
                        end,
                        add_conflicts([D], Alive -- Same, Acc)
                    end, Cs, Ds), Hints}
            end
    end.

-spec places([reg()], Frame :: boolean(), stack()) -> [place()].
places([R | T], true, Stack) when is_integer(R) ->
    [(on_stack(R, Stack) ? {s, R} : {v, R}) | places(T, true, Stack)];
places([R | T], F, Stack) when is_integer(R) -> [{v, R} | places(T, F, Stack)];
places([R | T], F, Stack) -> [R | places(T, F, Stack)];
places([], _, _) -> [].

-spec add_hint(place(), place(), hints()) -> hints().
add_hint({x, _}, _, Hs) -> Hs;
add_hint(A, B, Hs) -> Hs#{A => [B | maps:get(A, Hs, [])]}.

%% The values that each one is defined next to, as a list of lists. Those have a
%% register before it has, so they need not know, unless it is set again.
-spec add_conflicts([place()], Alive :: [place()], conflicts()) -> conflicts().
add_conflicts([], _, Cs) -> Cs;
add_conflicts([D | Ds], Alive, Cs) ->
    add_conflicts(Ds, Alive, case Cs of
        #{D := Lists} -> tell(D, Alive, Cs#{D := [Alive | Lists]});
        _ when element(1, D) === x -> tell(D, Alive, Cs);
        _ -> Cs#{D => [Alive]}
    end).

-spec tell(place(), [place()], conflicts()) -> conflicts().
tell(_, [], Cs) -> Cs;
tell(D, [A | T], Cs) when A === D; element(1, A) === x -> tell(D, T, Cs);
tell(D, [A | T], Cs) -> tell(D, T, Cs#{A => [[D] | maps:get(A, Cs, [])]}).

%% In the order of the code, the register of a copy or the first one free
-spec color([lived()], stack(), conflicts(), hints()) -> {X :: #{integer() => non_neg_integer()}, Y :: #{integer() => non_neg_integer()}}.
color(Is, Stack, Conflicts, Hints) ->
    Colors = lists:foldl(fun
        ({allocate, _, Live, _}, Acc) ->
            lists:foldl((V, A) -> color_one({s, V}, Conflicts, Hints, A), Acc,
                        [V || V <- Live.keys().sort(), is_integer(V), on_stack(V, Stack)]);
        ({I, F, _, _}, Acc) ->
            {_, Defs} = uses_defs(I),
            %% First those that a copy wants somewhere
            {Wanted, Others} = places(regs(Defs), F, Stack).partition(P -> is_map_key(P, Hints)),
            lists:foldl(fun({x, _}, A) -> A; (P, A) -> color_one(P, Conflicts, Hints, A) end, Acc, Wanted ++ Others)
    end, #{}, Is),
    Colors.fold({#{}, #{}}, fun({v, V}, N, {Xs, Ys}) -> {Xs#{V => N}, Ys}; ({s, V}, N, {Xs, Ys}) -> {Xs, Ys#{V => N}} end).

-spec color_one(place(), conflicts(), hints(), colors()) -> colors().
color_one(P, _, _, Colors) when is_map_key(P, Colors) -> Colors;
color_one(P, Conflicts, Hints, Colors) ->
    Taken = taken(maps:get(P, Conflicts, []), P, Colors, #{}),
    Wanted = [N || H <- maps:get(P, Hints, []).reverse(), (element(1, H) === s) === (element(1, P) === s),
                   N <- [color_of(H, Colors)], N !== none, not is_map_key(N, Taken)],
    N1 = case Wanted of
        [W | _] -> W;
        [] -> first_free(0, Taken)
    end,
    %% The VM follows the use of the first 128 registers.
    element(1, P) === v andalso N1 >= 120 andalso throw(too_many_registers),
    Colors#{P => N1}.

%% The registers of the same kind that others have
-spec taken([[place()]], place(), colors(), valid()) -> valid().
taken([], _, _, Taken) -> Taken;
taken([[] | Ls], P, Colors, Taken) -> taken(Ls, P, Colors, Taken);
taken([[A | T] | Ls], P, Colors, Taken) ->
    case (element(1, A) === s) === (element(1, P) === s) andalso A !== P andalso color_of(A, Colors) of
        N when is_integer(N) -> taken([T | Ls], P, Colors, Taken#{N => true});
        _ -> taken([T | Ls], P, Colors, Taken)
    end.

-spec color_of(place(), colors()) -> none | non_neg_integer().
color_of({x, N}, _) -> N;
color_of(P, Colors) -> maps:get(P, Colors, none).

-spec first_free(non_neg_integer(), valid()) -> non_neg_integer().
first_free(N, Taken) when is_map_key(N, Taken) -> first_free(N + 1, Taken);
first_free(N, _) -> N.

%% The instructions with their registers. Valid: X registers that hold a term
%% if there is a garbage collection now, or dead after what never goes on.
%% `at` has the same for the labels ahead.
-spec rewrite([lived()], registers(), dead | valid(), code()) -> code().
rewrite([], _, _, Acc) -> Acc.reverse();
rewrite([{{label, L}, F, Live, _} | T], #{at := At} = R, Valid0, Acc) ->
    Valid = case {Valid0, At} of
        {dead, #{L := V}} -> V;
        {dead, _} -> #{};
        {_, #{L := V}} -> maps:intersect(Valid0, V);
        _ -> Valid0
    end,
    rewrite(T, R, Valid.merge(live_x(Live, F, R)), [{label, L} | Acc]);
rewrite([{allocate, _, Live, _} | T], R, Valid0, Acc0) ->
    #{x := Xs, y := Ys, stack := Stack, slots := Slots, tags := Tags} = R,
    {N, Valid, Acc} = fill(live_x(Live, false, R), Valid0, Acc0),
    Saved = [{maps:get(V, Xs), maps:get(V, Ys)} || V <- Live.keys().sort(), is_integer(V), on_stack(V, Stack)],
    Init = case [{y, Y} || Y <- lists:seq(0, Slots + Tags - 1), not lists:keymember(Y, 2, Saved)] of
        [] -> [];
        Rest -> [{init_yregs, {list, Rest}}]
    end,
    rewrite(T, R, Valid, Init ++ [{move, {x, X}, {y, Y}} || {X, Y} <- Saved] ++ [{allocate, Slots + Tags, N} | Acc]);
rewrite([{{loop_rec_end, _} = I, F, _, Kept} | T], #{y := Ys, slots := Slots, stack := Stack} = R, _, Acc) ->
    %% The message stays in the queue: nothing on the stack may refer to it.
    Used = [maps:get(V, Ys) || V <- Kept.keys(), is_integer(V), on_stack(V, Stack)],
    Init = case [{y, Y} || F, Y <- lists:seq(0, Slots - 1), Y not in Used] of
        [] -> [];
        Rest -> [{init_yregs, {list, Rest}}]
    end,
    rewrite(T, R, dead, [I | Init ++ Acc]);
rewrite([{I0, F, _Live, Kept} | T], R0, Valid0, Acc0) ->
    I = real_registers(I0, F, R0),
    {_, Defs} = uses_defs(I),
    New = maps:from_list([{X, true} || {x, X} <- Defs]),
    {I1, Valid, Acc} = case live_position(I) of
        none -> {I, kills_x(I) ? #{} : Valid0, Acc0};
        Pos ->
            {N, Valid1, Acc1} = fill(live_x(Kept, F, R0), Valid0, Acc0),
            {setelement(Pos, I, N), Valid1, Acc1}
    end,
    R = R0#{at := lists:foldl(fun(L, At) ->
        case At of #{L := V} -> At#{L := maps:intersect(Valid, V)}; _ -> At#{L => Valid} end
    end, R0.at, jumps(I))},
    rewrite(T, R, falls(I) ? Valid.merge(New) : dead, finish(I1, F, R) ++ Acc).

%% Every register below the highest one in use has to hold a term.
-spec fill(valid(), dead | valid(), code()) -> {non_neg_integer(), valid(), code()}.
fill(Live, Valid, Acc) ->
    N = Live.fold(0, (X, _, M) -> max(X + 1, M)),
    First = lists:seq(0, N - 1),
    {N, maps:from_list([{X, true} || X <- First]), [{move, nil, {x, X}} || X <- First, not is_map_key(X, Valid)] ++ Acc}.

-spec live_x(live(), Frame :: boolean(), registers()) -> valid().
live_x(Live, F, #{x := Xs, stack := Stack}) ->
    maps:from_list([{case V of {x, N} -> N; _ -> maps:get(V, Xs) end, true} ||
        V <- Live.keys(), not is_integer(V) orelse not (F andalso on_stack(V, Stack))]).

-spec live_position(instr()) -> none | pos_integer().
live_position({gc_bif, _, _, _, _, _}) -> 4;
live_position({test, _, _, _, _, _}) -> 4;
live_position({test_heap, _, _}) -> 3;
live_position({bs_create_bin, _, _, _, _, _, _}) -> 4;
live_position({Op, _, _, _, _, _}) when Op in [put_map_assoc, put_map_exact] -> 5;
live_position({put_record, _, _, _, _, _, _}) -> 6;
live_position({bs_get_tail, _, _, _}) -> 4;
live_position({bs_get_position, _, _, _}) -> 4;
live_position(_) -> none.

%% In reverse order
-spec finish(instr(), Frame :: boolean(), registers()) -> code().
finish({moves, Ms}, _, _) -> order_moves(Ms).reverse();
finish({move, S, S}, _, _) -> [];
finish(deallocate_f, true, R) -> [{deallocate, frame_size(R)}];
finish(deallocate_f, false, _) -> [];
finish({no_clause, _, Fail}, F, R) -> [{jump, Fail} | finish(deallocate_f, F, R)];
finish({call_last_f, A, L}, true, R) -> [{call_last, A, L, frame_size(R)}];
finish({call_last_f, A, L}, false, _) -> [{call_only, A, L}];
finish({call_ext_last_f, A, E}, true, R) -> [{call_ext_last, A, E, frame_size(R)}];
finish({call_ext_last_f, A, E}, false, _) -> [{call_ext_only, A, E}];
finish({call_ext, A, E}, false, _) -> [{call_ext_only, A, E}];
finish({apply_last_f, A}, true, R) -> [{apply_last, A, frame_size(R)}];
finish(I, _, _) -> [I].

-spec frame_size(registers()) -> non_neg_integer().
frame_size(#{slots := Slots, tags := Tags}) -> Slots + Tags.

-spec real_registers(instr(), Frame :: boolean(), registers()) -> instr().
real_registers(I, F, R) when is_tuple(I) -> list_to_tuple([real_register(E, F, R) || E <- tuple_to_list(I)]);
real_registers(I, _, _) -> I.

-spec real_register(T, Frame :: boolean(), registers()) -> T when T :: term().
real_register({y, {try_y, D}}, _, #{slots := Slots, tags := Tags}) -> {y, Slots + Tags - 1 - D};
real_register({try_y, _} = Tag, F, R) -> real_register({y, Tag}, F, R);
real_register({y, Y}, F, #{x := Xs, y := Ys, stack := Stack}) ->
    V = reg_id(Y),
    case F andalso on_stack(V, Stack) of
        true -> {y, maps:get(V, Ys)};
        false -> {x, maps:get(V, Xs)}
    end;
real_register({literal, _} = L, _, _) -> L;
real_register({list, Es}, F, R) -> {list, [real_register(E, F, R) || E <- Es]};
real_register({S, D}, F, R) when is_tuple(D) -> {real_register(S, F, R), real_register(D, F, R)};
real_register(Es, F, R) when is_list(Es) -> [real_register(E, F, R) || E <- Es];
real_register(E, _, _) -> E.

%% Moves that happen at the same time, one after the other
-spec order_moves([{operand(), operand()}]) -> code().
order_moves(Ms) -> order_moves([M || {S, D} = M <- Ms, S !== D], []).

-spec order_moves([{operand(), operand()}], code()) -> code().
order_moves([], Acc) -> Acc.reverse();
order_moves(Ms, Acc) ->
    case lists:splitwith(({_, D}) -> lists:keymember(D, 1, Ms), Ms) of
        {Before, [{S, D} | After]} -> order_moves(Before ++ After, [{move, S, D} | Acc]);
        {[{S, D} | Rest], []} ->
            %% A cycle
            Rest1 = [{case S1 of S -> D; D -> S; _ -> S1 end, D1} || {S1, D1} <- Rest],
            order_moves([M || {S2, D2} = M <- Rest1, S2 !== D2], [{swap, S, D} | Acc])
    end.

%% A jump to a jump goes where that goes.
-spec thread_jumps(code()) -> code().
thread_jumps(Is) ->
    case jump_labels(Is, #{}) of
        To when map_size(To) === 0 -> Is;
        To -> [map_labels(L -> last_label(L, To), I) || I <- Is]
    end.

-spec jump_labels(code(), #{label() => label()}) -> #{label() => label()}.
jump_labels([{label, L}, {jump, {f, L1}} | T], To) -> jump_labels(T, To#{L => L1});
jump_labels([_ | T], To) -> jump_labels(T, To);
jump_labels([], To) -> To.

-spec last_label(label(), #{label() => label()}) -> label().
last_label(L, To) ->
    case To of
        #{L := L1} -> last_label(L1, To);
        _ -> L
    end.

%% Without jumps to the next instruction, nor reading from the stack what
%% an X register still has. Copies: [{Y register, X register}] of the last moves.
-spec clean(code(), [{operand(), operand()}]) -> code().
clean([], _) -> [];
clean([{jump, {f, L}}, {label, L} = I | T], _) -> [I | clean(T, [])];
clean([{move, S0, D} | T], Copies0) ->
    S = case lists:keyfind(S0, 1, Copies0) of {_, X} -> X; false -> S0 end,
    Copies = [C || {Y, X1} = C <- Copies0, Y !== D, X1 !== D],
    case {S, D} of
        {D, _} -> clean(T, Copies0);
        {{x, _}, {y, _}} -> [{move, S, D} | clean(T, [{D, S} | Copies])];
        _ -> [{move, S, D} | clean(T, Copies)]
    end;
clean([{Op, _} = I | T], Copies) when Op in [line, init_yregs] -> [I | clean(T, Copies)];
clean([I | T], _) -> [I | clean(T, [])].

%% When one value is compared with four atoms or integers, or more, one after
%% the other, a select_val jumps right to the one that is equal.
-spec make_selects(code(), label()) -> {code(), label()}.
make_selects(Is, NextLbl) ->
    case compares(Is, #{}) of
        At when map_size(At) < 3 -> {Is, NextLbl};
        At -> make_selects(Is, true, At, label_uses(Is, #{}), #{}, NextLbl, [])
    end.

%% The labels where a comparison starts
-spec compares(code(), #{label() => instr()}) -> #{label() => instr()}.
compares([{label, L}, {test, is_eq_exact, _, [_, Lit]} = I | T], At) ->
    case select_class(Lit) of
        none -> compares(T, At);
        _ -> compares(T, At#{L => I})
    end;
compares([_ | T], At) -> compares(T, At);
compares([], At) -> At.

-spec select_class(operand()) -> atom | integer | none.
select_class({atom, _}) -> atom;
select_class({integer, N}) when abs(N) < 1 bsl 27 -> integer;
select_class(_) -> none.

-spec label_uses(code(), #{label() => non_neg_integer()}) -> #{label() => non_neg_integer()}.
label_uses(Is, Uses) ->
    lists:foldl(fun(I, Acc) ->
        jumps(I).fold(Acc, (L, A) -> A#{L => maps:get(L, A, 0) + 1})
    end, Uses, Is).

%% Equal: labels of the comparisons that a select does => where to go when equal.
-spec make_selects(code(), Falls :: boolean(), #{label() => instr()}, Uses :: #{label() => integer()}, Equal :: #{label() => label()}, label(), code()) -> {code(), label()}.
make_selects([], _, _, _, _, NextLbl, Acc) -> {Acc.reverse(), NextLbl};
make_selects([{label, L} = I, {test, _, {f, Else}, _} = Test | T], Falls, At, Uses, Equal, Next, Acc) when is_map_key(L, Equal) ->
    To = {label, maps:get(L, Equal)},
    case Falls orelse maps:get(L, Uses) > 0 of
        true -> make_selects(T, true, At, Uses, Equal, Next, [To, Test, I | Acc]);
        false -> make_selects(T, true, At, Uses#{Else := maps:get(Else, Uses) - 1}, Equal, Next, [To | Acc])
    end;
make_selects([{test, is_eq_exact, {f, Else}, [R, Lit]} = I | T], _, At, Uses, Equal0, Next0, Acc) ->
    Class = select_class(Lit),
    case Class !== none andalso chain(Else, R, Class, At, [Lit]) of
        {[_, _, _ | _] = Cases, Last} ->
            {Equal, Next} = lists:foldl(fun
                ({L, _}, {E, N}) when is_map_key(L, E) -> {E, N};
                ({L, _}, {E, N}) -> {E#{L => N}, N + 1}
            end, {Equal0, Next0 + 1}, Cases),
            List = [Lit, {f, Next0} | lists:append([[Lit1, {f, maps:get(L, Equal)}] || {L, Lit1} <- Cases])],
            Uses1 = Uses#{Else := maps:get(Else, Uses) - 1},
            make_selects(T, true, At, Uses1#{Last := maps:get(Last, Uses1) + 1}, Equal, Next,
                         [{label, Next0}, {select_val, R, {f, Last}, {list, List}} | Acc]);
        _ -> make_selects(T, true, At, Uses, Equal0, Next0, [I | Acc])
    end;
make_selects([I | T], _, At, Uses, Equal, Next, Acc) ->
    make_selects(T, falls(I), At, Uses, Equal, Next, [I | Acc]).

%% The comparisons of the same register from a label on, and the label after them
-spec chain(label(), operand(), atom | integer, #{label() => instr()}, Seen :: [operand()]) -> {[{label(), operand()}], Last :: label()}.
chain(L, R, Class, At, Seen) ->
    case At of
        #{L := {test, _, {f, Else}, [R, Lit]}} ->
            case select_class(Lit) === Class andalso Lit not in Seen of
                true ->
                    {Cases, Last} = chain(Else, R, Class, At, [Lit | Seen]),
                    {[{L, Lit} | Cases], Last};
                false -> {[], L}
            end;
        _ -> {[], L}
    end.

%% ===================================================================
%% 2. BEAM Bytecode Encoder & IFF File Assembler (OTP 29 Format)
%% ===================================================================

-spec assemble_module(module(), file:filename(), [fa()], Attrs :: [{atom(), literal_val()}], NativeRecs :: [tuple()], [function_code()], label(), opts()) -> binary().
assemble_module(Mod, File, Exports, Attrs, NativeRecs, AsmFns, NumLabels, Opts) ->
    {Chunks, CompileInfo} = case lists:keyfind(kylix_chunks, 1, Opts) of
        {_, Chunks0, CompileInfo0} -> {[iff_chunk(Id, Data) || {Id, Data} <- Chunks0], CompileInfo0};
        false -> {[], []}
    end,
    Dict0 = new_dict(),
    {1, Dict1} = dict_atom(Mod, Dict0),
    {0, Dict2} = dict_fname(File, Dict1),
    ExpSet = sets:from_list(Exports),
    {CodeBin, Dict3} = assemble_fns(AsmFns, ExpSet, Dict2, []),
    {RecChunk, Dict4} = build_recs_chunk(NativeRecs, Dict3),

    NumFuncs = length(AsmFns),
    HighOp = Dict4.highest_op,
    CodeChunk = iff_chunk("Code", <<16:32, 0:32, HighOp:32, NumLabels:32, NumFuncs:32>>, CodeBin),
    AtomChunk = build_atom_chunk(Dict4),
    ImpChunk = build_import_chunk(Dict4),
    ExpChunk = build_export_chunk(Dict4),
    LocChunk = build_local_chunk(Dict4),
    StrChunk = iff_chunk("StrT", Dict4.strings),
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
    AttrChunk = iff_chunk("Attr", term_to_binary(AttrList, [{minor_version, 2}, deterministic])),
    %% As text, because the VM keeps this in memory: <<"append/2 rev/1">>
    Inlined = [{inlined, iolist_to_binary(lists:join(" ", [[atom_to_binary(F), $/, integer_to_list(A)] || {F, A} <- L]))} || {inlined, [_ | _] = L} <- Opts],
    CInfChunk = iff_chunk("CInf", term_to_binary([{version, binary_to_list("kylix-1.0.5")} | CompileInfo ++ Inlined], [{minor_version, 2}, deterministic])),

    AllChunks = iolist_to_binary([Essentials, LocChunk, AttrChunk, CInfChunk, LineChunk, Chunks]),
    Size = byte_size(AllChunks),
    <<"FOR1", (Size + 4):32, "BEAM", AllChunks/binary>>.

-spec new_dict() -> dict().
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
        %% Like beam_asm, mark the code with update_record/5 (OTP 26): the loader
        %% refuses a module whose highest opcode is too low as an old version.
        highest_op => 181
    }.

-spec dict_op(pos_integer(), dict()) -> dict().
dict_op(Op, D) ->
    case D.highest_op >= Op of
        true -> D;
        false -> D#{highest_op => Op}
    end.

-spec dict_atom(atom(), dict()) -> {pos_integer(), dict()}.
dict_atom(Atom, D) when is_atom(Atom) ->
    As = D.atoms,
    case maps:find(Atom, As) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = maps:size(As) + 1,
            {Idx, D#{atoms => As#{Atom => Idx}}}
    end.

-spec dict_export(atom(), arity(), label(), dict()) -> dict().
dict_export(F, A, L, D0) ->
    {Idx, D1} = dict_atom(F, D0),
    D1#{exports => [{Idx, A, L} | D1.exports]}.

-spec dict_local(atom(), arity(), label(), dict()) -> dict().
dict_local(F, A, L, D0) ->
    {Idx, D1} = dict_atom(F, D0),
    D1#{locals => [{Idx, A, L} | D1.locals]}.

-spec dict_import(module(), atom(), arity(), dict()) -> {non_neg_integer(), dict()}.
dict_import(M, F, A, D0) ->
    {MI, D1} = dict_atom(M, D0),
    {FI, D2} = dict_atom(F, D1),
    Key = {MI, FI, A},
    Imps = D2.imports,
    case maps:find(Key, Imps) of
        {ok, Idx} -> {Idx, D2};
        error ->
            Idx = D2.next_imp,
            {Idx, D2#{imports => Imps#{Key => Idx}, next_imp => Idx + 1}}
    end.

-spec dict_string(binary(), dict()) -> {non_neg_integer(), dict()}.
dict_string(Bin, D) ->
    Pool = D.strings,
    Off = byte_size(Pool),
    {Off, D#{strings => <<Pool/binary, Bin/binary>>}}.

-spec dict_lambda(label(), Free :: non_neg_integer(), dict()) -> {non_neg_integer(), dict()}.
dict_lambda(Lbl, NumFree, D) ->
    LMap = D.lambda_map,
    case maps:find(Lbl, LMap) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = D.next_lambda,
            Lams = [{Lbl, Idx, NumFree} | D.lambdas],
            {Idx, D#{lambda_map => LMap#{Lbl => Idx}, lambdas => Lams, next_lambda => Idx + 1}}
    end.

-spec dict_literal(literal_val(), dict()) -> {non_neg_integer(), dict()}.
dict_literal(Lit, D) ->
    Key = case is_float(Lit) of
        true -> {bin, term_to_binary(Lit, [{minor_version, 2}, deterministic])};
        false -> {term, Lit}
    end,
    Lits = D.literals,
    case maps:find(Key, Lits) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = D.next_lit,
            {Idx, D#{literals => Lits#{Key => Idx}, next_lit => Idx + 1}}
    end.

-spec dict_fname(file:filename(), dict()) -> {non_neg_integer(), dict()}.
dict_fname(Name, D) ->
    Fs = D.fnames,
    case maps:find(Name, Fs) of
        {ok, Idx} -> {Idx, D};
        error ->
            Idx = maps:size(Fs),
            {Idx, D#{fnames => Fs#{Name => Idx}}}
    end.

-spec dict_line([{location, file:filename(), pos_integer()}], dict()) -> {non_neg_integer(), dict()}.
dict_line([], D) ->
    {0, D#{num_lines => D.num_lines + 1}};
dict_line([{location, File, Line} | _], D0) ->
    {FI, D1} = dict_fname(File, D0),
    Key = {FI, Line},
    Lines = D1.lines,
    N = D1.num_lines + 1,
    case maps:find(Key, Lines) of
        {ok, Idx} -> {Idx, D1#{num_lines => N}};
        error ->
            Idx = maps:size(Lines) + 1,
            {Idx, D1#{lines => Lines#{Key => Idx}, num_lines => N}}
    end.

-spec assemble_fns([function_code()], sets:set(fa()), dict(), iolist()) -> {binary(), dict()}.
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

-spec assemble_instrs(code(), iolist(), dict()) -> {iolist(), dict()}.
assemble_instrs([], Acc, D) -> {Acc, D};
assemble_instrs([I | Rest], Acc, D0) ->
    {Bin, D1} = encode_instr(I, D0),
    assemble_instrs(Rest, [Bin | Acc], D1).

-spec encode_instr(instr(), dict()) -> {iolist(), dict()}.
encode_instr({line, Loc}, D0) ->
    {Idx, D1} = dict_line(Loc, D0),
    enc_op(line, [Idx], D1);
encode_instr({bif, Bif, _Fail, [], Dst}, D) ->
    enc_op(bif0, [{extfunc, erlang, Bif, 0}, Dst], D);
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
%% The OTP 29 loader has no instruction of its own for this any more.
encode_instr({test, bs_test_unit, Fail, [Ctx, U]}, D) ->
    enc_op(bs_match, [Fail, Ctx, {list, [{atom, ensure_at_least}, 0, U]}], D);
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

-spec enc_op(atom(), [literal_val()], dict()) -> {iolist(), dict()}.
enc_op(Name, Args, D0) ->
    OpNum = opcode(Name, length(Args)),
    D1 = dict_op(OpNum, D0),
    enc_args(Args, D1, [OpNum]).

-spec enc_args([literal_val()], dict(), iolist()) -> {iolist(), dict()}.
enc_args([], D, Acc) -> {Acc, D};
enc_args([A | Rest], D0, Acc) ->
    {Enc, D1} = enc_arg(A, D0),
    enc_args(Rest, D1, [Acc, Enc]).

%% BEAM Operand Tag Encoding: u=0, i=1, a=2, x=3, y=4, f=5, z=7
-spec enc_arg(literal_val(), dict()) -> {iodata(), dict()}.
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
    Bits = Flags.fold(0, (Fl, S) -> S bor flag_bit(Fl)),
    {enc_val(0, Bits), D};
enc_arg(N, D) when is_integer(N) ->
    {enc_val(0, N), D}.

-spec enc_lit(literal_val(), dict()) -> {iolist(), dict()}.
enc_lit(Term, D0) ->
    {Idx, D1} = dict_literal(Term, D0),
    {[enc_val(7, 4), enc_val(0, Idx)], D1}.

-spec enc_list([literal_val()], dict(), iolist()) -> {iolist(), dict()}.
enc_list([], D, Acc) -> {Acc.reverse(), D};
enc_list([H | T], D0, Acc) ->
    {Enc, D1} = enc_arg(H, D0),
    enc_list(T, D1, [Enc | Acc]).

-spec enc_alloc_item({atom(), non_neg_integer()}) -> iolist().
enc_alloc_item({words, W}) -> [enc_val(0, 0), enc_val(0, W)];
enc_alloc_item({floats, F}) -> [enc_val(0, 1), enc_val(0, F)];
enc_alloc_item({funs, F}) -> [enc_val(0, 2), enc_val(0, F)].

-spec flag_bit(atom()) -> non_neg_integer().
flag_bit(little) -> 2;
flag_bit(signed) -> 4;
flag_bit(native) -> 16;
flag_bit(_) -> 0.

-spec enc_val(Tag :: non_neg_integer(), integer()) -> byte() | iodata().
enc_val(Tag, N) when N < 0 ->
    enc_bytes(Tag, neg_bytes(N));
enc_val(Tag, N) when N < 16 ->
    (N bsl 4) bor Tag;
enc_val(Tag, N) when N < 2048 ->
    [((N bsr 3) band 224) bor Tag bor 8, N band 255];
enc_val(Tag, N) ->
    enc_bytes(Tag, pos_bytes(N)).

-spec enc_bytes(Tag :: non_neg_integer(), iodata()) -> iodata().
enc_bytes(Tag, Bytes) ->
    Len = iolist_size(Bytes),
    if
        Len =< 8 -> [((Len - 2) bsl 5) bor 24 bor Tag | Bytes];
        true -> [248 bor Tag, enc_val(0, Len - 9) | Bytes]
    end.

-spec pos_bytes(non_neg_integer()) -> iodata().
pos_bytes(N) ->
    Bin = binary:encode_unsigned(N),
    case Bin of
        <<0:1, _/bits>> -> Bin;
        <<1:1, _/bits>> -> [0, Bin]
    end.

-spec neg_bytes(neg_integer()) -> iodata().
neg_bytes(N) when N >= -32768 -> <<N:16>>;
neg_bytes(N) ->
    Bytes = byte_size(binary:encode_unsigned(-N)),
    Bin = <<N:Bytes/unit:8>>,
    case Bin of
        <<0:1, _/bits>> -> [255, Bin];
        <<1:1, _/bits>> -> Bin
    end.

%% Chunk Builders
-spec build_atom_chunk(dict()) -> iolist().
build_atom_chunk(D) ->
    Sorted = lists:keysort(2, D.atoms.to_list()),
    Num = length(Sorted),
    Body = [[enc_val(0, byte_size(B)), B] || {A, _} <- Sorted, B <- [atom_to_binary(A, utf8)]],
    iff_chunk("AtU8", <<-Num:32>>, Body).

-spec build_import_chunk(dict()) -> iolist().
build_import_chunk(D) ->
    Sorted = lists:keysort(2, D.imports.to_list()),
    Num = length(Sorted),
    Body = [<<M:32, F:32, A:32>> || {{M, F, A}, _} <- Sorted],
    iff_chunk("ImpT", <<Num:32>>, Body).

-spec build_export_chunk(dict()) -> iolist().
build_export_chunk(D) ->
    Exps = D.exports.reverse(),
    Body = [<<F:32, A:32, L:32>> || {F, A, L} <- Exps],
    iff_chunk("ExpT", <<(length(Exps)):32>>, Body).

-spec build_local_chunk(dict()) -> iolist().
build_local_chunk(D) ->
    Locs = D.locals.reverse(),
    Body = [<<F:32, A:32, L:32>> || {F, A, L} <- Locs],
    iff_chunk("LocT", <<(length(Locs)):32>>, Body).

-spec build_fun_chunk(dict()) -> iolist().
build_fun_chunk(D) ->
    case D.lambdas of
        [] -> [];
        Lams ->
            AllFns = maps:from_list([{L, {F, A}} || {F, A, L} <- D.locals ++ D.exports]),
            Sorted = lists:keysort(2, Lams),
            Body = [begin
                {F, A} = maps:get(Lbl, AllFns),
                <<F:32, A:32, Lbl:32, Idx:32, NumFree:32, 0:32>>
            end || {Lbl, Idx, NumFree} <- Sorted],
            iff_chunk("FunT", <<(length(Sorted)):32>>, Body)
    end.

-spec build_lit_chunk(dict()) -> iolist().
build_lit_chunk(D) ->
    Lits = D.literals,
    case maps:size(Lits) of
        0 -> [];
        Num ->
            Sorted = lists:keysort(2, Lits.to_list()),
            Body = [begin
                Bin = case K of
                    {bin, B} -> B;
                    {term, T} -> term_to_binary(T, [{minor_version, 2}, deterministic])
                end,
                [<<(byte_size(Bin)):32>>, Bin]
            end || {K, _} <- Sorted],
            %% OTP 28/29 uncompressed literal chunk format (0:32 header)
            iff_chunk("LitT", <<0:32, Num:32>>, Body)
    end.

-spec build_line_chunk(dict()) -> iolist().
build_line_chunk(D) ->
    NumLineInstrs = D.num_lines,
    FnamesSorted = lists:keysort(2, D.fnames.to_list()),
    [_ | ExtraFnames] = [Name || {Name, _} <- FnamesSorted],
    FnamesBin = iolist_to_binary([begin
        B = unicode:characters_to_binary(F),
        <<(byte_size(B)):16, B/binary>>
    end || F <- ExtraFnames]),
    LinesSorted = lists:keysort(2, D.lines.to_list()),
    LineItems = enc_line_items([Key || {Key, _} <- LinesSorted], 0),
    LinesBin = iolist_to_binary(LineItems),
    Body = <<0:32, 0:32, NumLineInstrs:32, (length(LinesSorted)):32, (length(ExtraFnames)):32,
             LinesBin/binary, FnamesBin/binary>>,
    iff_chunk("Line", Body).

-spec enc_line_items([{non_neg_integer(), pos_integer()}], File :: non_neg_integer()) -> iolist().
enc_line_items([], _) -> [];
enc_line_items([{F, L} | T], F) -> [enc_val(1, L) | enc_line_items(T, F)];
enc_line_items([{F, L} | T], _) -> [enc_val(2, F), enc_val(1, L) | enc_line_items(T, F)].

-spec build_recs_chunk([tuple()], dict()) -> {iolist(), dict()}.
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
    {iff_chunk("Recs", Body), D1}.

-spec iff_chunk(binary(), iodata()) -> iolist().
iff_chunk(Id, Content) ->
    Bin = iolist_to_binary(Content),
    Sz = byte_size(Bin),
    [<<Id/binary, Sz:32>>, Bin, pad4(Sz)].

-spec iff_chunk(binary(), Header :: iodata(), iodata()) -> iolist().
iff_chunk(Id, Head, Content) ->
    Bin = iolist_to_binary([Head, Content]),
    Sz = byte_size(Bin),
    [<<Id/binary, Sz:32>>, Bin, pad4(Sz)].

-spec pad4(non_neg_integer()) -> binary().
pad4(Sz) ->
    case Sz rem 4 of
        0 -> <<>>;
        R -> binary:copy(<<0>>, 4 - R)
    end.

-spec module_md5([binary()]) -> binary().
module_md5(Chunks) ->
    Data = [D || <<_:4/binary, Sz:32, D:Sz/binary, _/binary>> <- Chunks],
    erlang:md5(Data).

-spec patch_fun_uniq([binary()], MD5 :: binary()) -> [binary()].
patch_fun_uniq(Chunks, MD5) ->
    <<Uniq:27, _:101/bits>> = MD5,
    [case C of
        <<"FunT", Keep:8/binary, Tab/binary>> ->
            <<"FunT", Keep/binary, (patch_fun_entries(Tab, Uniq, <<>>))/binary>>;
        _ -> C
    end || C <- Chunks].

-spec patch_fun_entries(binary(), Uniq :: non_neg_integer(), Done :: binary()) -> binary().
patch_fun_entries(<<>>, _, Acc) -> Acc;
patch_fun_entries(<<Keep:20/binary, 0:32, Rest/binary>>, Uniq, Acc) ->
    patch_fun_entries(Rest, Uniq, <<Acc/binary, Keep/binary, Uniq:32>>).

%% OTP 29 BEAM Opcode Table (from genop.tab)
-spec opcode(atom(), arity()) -> pos_integer().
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
opcode(recv_marker_use, 1) -> 176;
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
opcode(bs_match, 3) -> 182;
opcode(badrecord, 1) -> 180;
opcode(update_record, 5) -> 181;
opcode(bif3, 6) -> 185;
opcode(is_any_native_record, 2) -> 186;
opcode(is_native_record, 4) -> 187;
opcode(get_record_elements, 3) -> 188;
opcode(put_record, 6) -> 189;
opcode(is_record_accessible, 3) -> 190;
opcode(get_record_field, 5) -> 191.
