%%%-------------------------------------------------------------------
%%% Kylix Differential Fuzzer (`erlc+erl` vs `kylix+BEAM` vs `kylix+kylix_vm`)
%%% Generates N random valid Erlang functions covering arithmetic/bignums,
%%% bitwise ops, precedence, guards, case/if, try/catch/after, maps,
%%% bitstrings, closures, comprehensions, maybe expressions and nested patterns.
%%% Asserts exact =:= equality across:
%%%   1. Official erlc on BEAM (oracle)
%%%   2. Kylix Stage 2 on BEAM (compiler parity)
%%%   3. Kylix Stage 2 on ./build/kylix_vm (VM runtime parity)
%%%   4. Official erlc on ./build/kylix_vm: it uses instructions that Kylix never emits
%%%-------------------------------------------------------------------
-module(kylix_fuzz_test).
-export([run/0, run/1]).

run() ->
    N = case os:getenv("KYLIX_FUZZ_CASES") of
        false -> 2000;
        S -> list_to_integer(S)
    end,
    run(N).

run(NumCases) ->
    Seed = case os:getenv("KYLIX_FUZZ_SEED") of
        false -> {1337, 42, 2026};
        SS -> {list_to_integer(SS), 42, 2026}
    end,
    io:format("~n=== Kylix Differential Fuzzer (~p random cases, seed=~p) ===~n~n", [NumCases, Seed]),
    OutDir = "build/fuzz",
    ok = filelib:ensure_dir(OutDir ++ "/x"),

    %% 1. Generate random module source
    {ModSrc, _St} = gen_module(fuzz_mod, NumCases, rand:seed_s(exsss, Seed)),
    ErlcSrc = filename:join(OutDir, "fuzz_erlc.erl"),
    KylixSrc = filename:join(OutDir, "fuzz_kylix.erl"),
    ok = file:write_file(ErlcSrc, re:replace(ModSrc, "fuzz_mod", "fuzz_erlc", [global, {return, binary}])),
    ok = file:write_file(KylixSrc, re:replace(ModSrc, "fuzz_mod", "fuzz_kylix", [global, {return, binary}])),

    %% 2. Compile with official erlc and with Kylix Stage 2
    {ok, fuzz_erlc} = compile:file(ErlcSrc, [{outdir, OutDir}]),
    {ok, fuzz_kylix} = kylix_beam:compile_file(KylixSrc, [{outdir, OutDir}]),
    code:add_patha(OutDir),
    code:purge(fuzz_erlc), code:delete(fuzz_erlc),
    code:purge(fuzz_kylix), code:delete(fuzz_kylix),
    {module, fuzz_erlc} = code:load_file(fuzz_erlc),
    {module, fuzz_kylix} = code:load_file(fuzz_kylix),

    %% 3. Run all N cases on BEAM: erlc (oracle) vs kylix (compiler parity)
    OracleRes = fuzz_erlc:run_all(),
    KylixBeamRes = fuzz_kylix:run_all(),
    CompMismatches = diff_results(1, OracleRes, KylixBeamRes, []),
    case CompMismatches of
        [] ->
            io:format("  [1/3] Compiler differential (kylix vs erlc on BEAM): PASS (~p/~p exact =:=)~n",
                      [NumCases, NumCases]);
        _ ->
            io:format("  [1/3] Compiler differential FAIL (~p mismatches):~n", [length(CompMismatches)]),
            lists:foreach(fun({I, O, K}) ->
                io:format("        case f_~p: erlc=~p  kylix=~p~n", [I, O, K])
            end, lists:sublist(CompMismatches, 10)),
            halt(1)
    end,

    %% 4. Run all N cases inside ./build/kylix_vm and compare exact =:= via ETF
    vm_differential("[2/3] VM differential (kylix on kylix_vm)", fuzz_kylix, OutDir, OracleRes),
    vm_differential("[3/3] VM differential (erlc on kylix_vm)", fuzz_erlc, OutDir, OracleRes),
    io:format("~n=== Differential Fuzzer: ALL ~p CASES EXACTLY EQUAL (erlc == kylix == kylix_vm) ===~n", [NumCases]),
    halt(0).

vm_differential(Title, Module, OutDir, OracleRes) ->
    VmOutFile = filename:absname(filename:join(OutDir, "vm_results.etf")),
    Cmd = lists:flatten(io_lib:format(
        "timeout 20 \"~s\" -pa \"~s\" -main ~s \"~s\" 2>&1; echo \"EXIT=$?\"",
        [filename:absname("build/kylix_vm"), filename:absname(OutDir), Module, VmOutFile])),
    VmLog = os:cmd(Cmd),
    case string:find(VmLog, "EXIT=0") of
        nomatch ->
            io:format("  ~s: FAIL (VM execution error):~n~s~n", [Title, VmLog]),
            halt(1);
        _ -> ok
    end,
    {ok, EtfBin} = file:read_file(VmOutFile),
    case diff_results(1, OracleRes, binary_to_term(EtfBin), []) of
        [] ->
            io:format("  ~s: PASS (~p exact =:=)~n", [Title, length(OracleRes)]);
        Mismatches ->
            io:format("  ~s: FAIL (~p mismatches):~n", [Title, length(Mismatches)]),
            [io:format("        case f_~p: erl=~p  kylix_vm=~p~n", [I, O, V]) || {I, O, V} <- lists:sublist(Mismatches, 10)],
            halt(1)
    end.

diff_results(_, [], [], Acc) -> lists:reverse(Acc);
diff_results(I, [A | TA], [B | TB], Acc) ->
    case A =:= B of
        true -> diff_results(I + 1, TA, TB, Acc);
        false -> diff_results(I + 1, TA, TB, [{I, A, B} | Acc])
    end.

%% ===================================================================
%% Random Valid Erlang Program Generator
%% ===================================================================

gen_module(ModName, N, R0) ->
    {Funs, R1} = gen_funs(1, N, R0, []),
    Exports = lists:join(", ", [io_lib:format("f_~p/0", [I]) || I <- lists:seq(1, N)]),
    Src = lists:flatten([
        "-module(", atom_to_list(ModName), ").\n",
        "-export([run_all/0, main/1, ", Exports, "]).\n\n",
        "main([OutFile]) ->\n",
        "    Res = run_all(),\n",
        "    ok = file:write_file(OutFile, term_to_binary(Res, [{minor_version, 2}, deterministic])),\n",
        "    ok.\n\n",
        "run_all() ->\n",
        "    [safe(fun() -> apply(?MODULE, list_to_atom(\"f_\" ++ integer_to_list(I)), []) end) || I <- lists:seq(1, ", integer_to_list(N), ")] ++ fixed().\n\n",
        fixed_cases(),
        "safe(F) ->\n",
        "    try {ok, F()}\n",
        "    catch C:R -> {exc, C, norm_exc(R)}\n",
        "    end.\n\n",
        "norm_exc({badmatch, V}) -> {badmatch, V};\n",
        "norm_exc({badkey, K}) -> {badkey, K};\n",
        "norm_exc(A) when is_atom(A) -> A;\n",
        "norm_exc(Other) -> Other.\n\n",
        Funs
    ]),
    {Src, R1}.

%% Written by hand: what the generator does not reach, or did not when it failed.
fixed_cases() ->
    "fixed() ->\n"
    "    B = binary:copy(<<1, 2, 3, 200>>, 20),\n"
    "    [safe(fun() -> little(N, V) end) || N <- [1, 3, 7, 9, 12, 15, 17, 20, 31, 33, 63, 65, 70], V <- [1, -2, 300, 123456789]] ++\n"
    "    [safe(fun() -> sized(N, B) end) || N <- [0, 1, 8, 13, 64, 100, 9999, -1, a]] ++\n"
    "    [safe(fun() -> left(<<1, 2, 3, 4, 5>>) end), safe(fun() -> left_bits(<<1:3, 2:9, 5:7>>) end)].\n\n"
    "little(N, V) -> B = <<V:N/little, 5:3>>, <<U:N/little, _/bits>> = B, <<S:N/little-signed, _/bits>> = B, {B, U, S}.\n"
    "sized(N, B) -> <<I:N, R/bits>> = B, {I, bit_size(R)}.\n"
    "left(<<A, R/binary>>) when byte_size(R) > 1 -> [{A, byte_size(R)} | left(R)];\n"
    "left(R) -> [byte_size(R)].\n"
    "left_bits(<<A:3, R/bits>>) when bit_size(R) > 5, byte_size(R) > 0 -> [{A, bit_size(R), byte_size(R)} | left_bits(R)];\n"
    "left_bits(R) -> [bit_size(R)].\n\n".

gen_funs(I, N, R, Acc) when I > N ->
    {lists:reverse(Acc), R};
gen_funs(I, N, R0, Acc) ->
    {Kind, R1} = rand_int(9, R0),
    {Body, R2} = case Kind of
        1 -> gen_arith_case(R1);
        2 -> gen_logic_cmp_case(R1);
        3 -> gen_guard_case(R1);
        4 -> gen_try_catch_case(R1);
        5 -> gen_map_case(R1);
        6 -> gen_bitstring_case(R1);
        7 -> gen_hof_comp_maybe_case(R1);
        _ -> gen_pattern_case(I, R1)
    end,
    Fn = io_lib:format("f_~p() -> ~s.\n", [I, Body]),
    gen_funs(I + 1, N, R2, [Fn | Acc]).

rand_int(Max, R0) ->
    rand:uniform_s(Max, R0).

pick(List, R0) ->
    {Idx, R1} = rand_int(length(List), R0),
    {lists:nth(Idx, List), R1}.

gen_int_lit(R0) ->
    {K, R1} = rand_int(6, R0),
    case K of
        1 -> {V, R2} = rand_int(21, R1), {integer_to_list(V - 11), R2};
        2 -> {V, R2} = rand_int(1000, R1), {integer_to_list(V - 500), R2};
        3 -> {"0", R1};
        4 -> {"16#FF", R1};
        5 -> {"(1 bsl 70)", R1};
        6 -> {"(-1 bsl 65)", R1}
    end.

gen_arith_expr(0, R0) ->
    gen_int_lit(R0);
gen_arith_expr(Depth, R0) ->
    {Op, R1} = pick(["+", "-", "*", "div", "rem", "band", "bor", "bxor", "bsl", "bsr"], R0),
    {L, R2} = gen_arith_expr(Depth - 1, R1),
    case Op of
        S when S =:= "bsl"; S =:= "bsr" ->
            {Sh, R3} = rand_int(17, R2),
            {io_lib:format("((~s) ~s ~p)", [L, Op, Sh - 5]), R3};
        _ ->
            {Ri, R3} = gen_arith_expr(Depth - 1, R2),
            {io_lib:format("((~s) ~s (~s))", [L, Op, Ri]), R3}
    end.

gen_arith_case(R0) ->
    {D, R1} = rand_int(3, R0),
    gen_arith_expr(D, R1).

gen_logic_cmp_case(R0) ->
    {A, R1} = gen_arith_expr(1, R0),
    {B, R2} = gen_arith_expr(1, R1),
    {C, R3} = gen_arith_expr(1, R2),
    {Op1, R4} = pick(["==", "/=", "=:=", "=/=", "<", "=<", ">", ">="], R3),
    {Op2, R5} = pick(["andalso", "orelse"], R4),
    {Op3, R6} = pick(["==", "=:=", "<", ">="], R5),
    {io_lib:format("(((~s) ~s (~s)) ~s (not ((~s) ~s (~s))))", [A, Op1, B, Op2, B, Op3, C]), R6}.

gen_guard_case(R0) ->
    {X, R1} = gen_arith_expr(1, R0),
    {Lo, R2} = rand_int(50, R1),
    {Hi, R3} = rand_int(50, R2),
    {D, R4} = rand_int(3, R3),
    Div = D - 1, %% 0, 1, or 2 -> tests failing guard 1 div 0!
    {io_lib:format(
        "begin V = ~s, case V of "
        "N when is_integer(N), N div ~p > 0 -> {div_ok, N}; "
        "N when is_integer(N), N >= ~p, N =< ~p -> {in_range, N}; "
        "N when is_integer(N) -> {other_int, N}; "
        "Other -> {other, Other} end end",
        [X, Div, Lo - 25, Hi + 25]), R4}.

gen_try_catch_case(R0) ->
    {A, R1} = gen_arith_expr(1, R0),
    {Mode, R2} = rand_int(4, R1),
    Act = case Mode of
        1 -> io_lib:format("throw({t, ~s})", [A]);
        2 -> io_lib:format("error({e, ~s})", [A]);
        3 -> io_lib:format("exit({x, ~s})", [A]);
        4 -> io_lib:format("{val, ~s}", [A])
    end,
    {io_lib:format(
        "begin put(fuzz_after, 0), "
        "R = try ~s of {val, V} -> {ok_of, V} "
        "catch throw:T -> {ct, T}; error:E -> {ce, E}; exit:X -> {cx, X} "
        "after put(fuzz_after, 1) end, {R, get(fuzz_after)} end",
        [Act]), R2}.

gen_map_case(R0) ->
    {V1, R1} = rand_int(100, R0),
    {V2, R2} = rand_int(100, R1),
    {V3, R3} = rand_int(100, R2),
    {Key, R4} = pick(["a", "b", "c", "missing"], R3),
    {io_lib:format(
        "begin M0 = #{a => ~p, b => ~p, 1 => ~p}, "
        "M1 = M0#{b := ~p, c => ~p}, "
        "M2 = maps:remove(a, M1), "
        "{map_size(M2), maps:get(~s, M2, def), maps:is_key(b, M2), lists:sort(maps:keys(M2))} end",
        [V1, V2, V3, V1 + V2, V2 + V3, Key]), R4}.

gen_bitstring_case(R0) ->
    {S1, R1} = rand_int(7, R0),
    {S2, R2} = rand_int(9, R1),
    S3 = 16 - ((S1 + S2) rem 8),
    {V1, R3} = rand_int(127, R2),
    {V2, R4} = rand_int(255, R3),
    {V3, R5} = rand_int(255, R4),
    {Sign, R6} = pick(["unsigned", "signed"], R5),
    {End, R7} = pick(["big", "little"], R6),
    {io_lib:format(
        "begin B = <<~p:~p/~s-~s, ~p:~p/unsigned, ~p:~p/signed-little>>, "
        "<<A:~p/~s-~s, C:~p/unsigned, D:~p/signed-little>> = B, {A, C, D, bit_size(B)} end",
        [V1 - 60, S1, Sign, End, V2, S2, V3 - 128, S3, S1, Sign, End, S2, S3]), R7}.

gen_hof_comp_maybe_case(R0) ->
    {Len, R1} = rand_int(6, R0),
    {K, R2} = rand_int(5, R1),
    {Tag, R3} = pick(["ok", "error"], R2),
    {io_lib:format(
        "begin L = lists:seq(1, ~p), "
        "F = fun(X) -> X * ~p + 1 end, "
        "C = [F(X) || X <- L, F(X) rem 2 =:= 1], "
        "Z = [{A, B} || A <- L && B <- lists:reverse(L)], "
        "Mb = maybe {ok, Q} ?= {~s, ~p}, {ok, Q + length(C)} else {error, E} -> {err, E} end, "
        "{C, Z, Mb, lists:foldl(fun(X, Acc) -> Acc + X end, 0, C)} end",
        [Len, K, Tag, K * 10]), R3}.

%% A function whose clauses have parts in common, with cases on what they bind.
%% It gets values made from its own patterns and others at random.
gen_pattern_case(I, R0) ->
    {Clauses, Pats, R1} = gen_clauses("V", 3, [], R0),
    {Values, R2} = lists:mapfoldl(fun(N, R) ->
        case N rem 4 of
            0 -> gen_term(3, R);
            _ -> {Pat, Ra} = pick(Pats, R), gen_value(Pat, Ra)
        end
    end, R1, lists:seq(1, 40)),
    P = io_lib:format("p_~p", [I]),
    {[io_lib:format("[safe(fun() -> ~s(V) end) || V <- ~0p]", [P, Values]), ".\n",
      lists:join(";\n", [[P, "(", Pat, ")", Rest] || {Pat, Rest} <- Clauses])], R2}.

%% Pre: where the names of the variables come from. Bound: those of the clauses around.
gen_clauses(Pre, Depth, Bound, R0) ->
    {N, R1} = rand_int(5, R0),
    {Cs, R2} = lists:mapfoldl(fun(C, R) ->
        Pre1 = Pre ++ integer_to_list(C),
        {Pat, Ra} = gen_pattern(Pre1, 3, R),
        Vars = vars(Pat),
        {Guard, Rb} = gen_pattern_guard(Vars, Ra),
        {Body, Pats, Rc} = gen_pattern_body(Pre1 ++ "_", Depth - 1, Vars, Vars ++ Bound, Rb),
        %% What the case inside looks for goes where its variable is.
        {{{pattern(Pat), [Guard, " -> ", Body]}, [Pat | [put_var(Pat, V, P) || {V, P} <- Pats]]}, Rc}
    end, R1, lists:seq(1, N)),
    {[C || {C, _} <- Cs], lists:append([Ps || {_, Ps} <- Cs]), R2}.

gen_pattern_guard([], R) -> {"", R};
gen_pattern_guard(Vars, R0) ->
    {Test, R1} = pick(["", "", "", "is_atom", "is_tuple", "is_list", "is_integer"], R0),
    {V, R2} = pick(Vars, R1),
    {case Test of "" -> ""; _ -> [" when ", Test, "(", V, ")"] end, R2}.

gen_pattern_body(Pre, Depth, Vars, Bound, R0) ->
    {K, R1} = rand_int(3, R0),
    Result = ["{", lists:join(", ", [["c", string:lowercase(Pre)] | Bound]), "}"],
    if
        K =:= 1; Depth =:= 0; Vars =:= [] -> {Result, [], R1};
        true ->
            {V, R2} = pick(Vars, R1),
            {Clauses, Pats, R3} = gen_clauses(Pre, Depth, Bound, R2),
            {["case ", V, " of ", lists:join("; ", [[P, Rest] || {P, Rest} <- Clauses]), " end"],
             [{V, P} || P <- Pats], R3}
    end.

%% A pattern: {var, Name}, {alias, Name, Pattern}, {tuple, Patterns}, {cons, H, T} or {lit, Term}
gen_pattern(Name, Depth, R0) ->
    {K, R1} = rand_int(case Depth of 0 -> 5; _ -> 11 end, R0),
    if
        K =< 2 -> {{var, Name}, R1};
        K =< 5 -> {L, R2} = pick([a, b, 1, [], '_'], R1), {{lit, L}, R2};
        K =< 9 ->
            {N, R2} = rand_int(3, R1),
            {Ps, R3} = lists:mapfoldl(fun(I, R) -> gen_pattern(Name ++ [$a + I], Depth - 1, R) end, R2, lists:seq(1, N)),
            {{tuple, Ps}, R3};
        K =:= 10 ->
            {H, R2} = gen_pattern(Name ++ "h", Depth - 1, R1),
            {T, R3} = gen_pattern(Name ++ "t", Depth - 1, R2),
            {{cons, H, T}, R3};
        true ->
            {P, R2} = gen_pattern(Name ++ "z", Depth - 1, R1),
            {{alias, Name, P}, R2}
    end.

pattern({var, V}) -> V;
pattern({alias, V, P}) -> [pattern(P), " = ", V];
pattern({lit, '_'}) -> "_";
pattern({lit, L}) -> io_lib:format("~0p", [L]);
pattern({tuple, Ps}) -> ["{", lists:join(", ", [pattern(P) || P <- Ps]), "}"];
pattern({cons, H, T}) -> ["[", pattern(H), " | ", pattern(T), "]"].

vars({var, V}) -> [V];
vars({alias, V, P}) -> [V | vars(P)];
vars({lit, _}) -> [];
vars({tuple, Ps}) -> lists:append([vars(P) || P <- Ps]);
vars({cons, H, T}) -> vars(H) ++ vars(T).

put_var({var, V}, V, P) -> P;
put_var({alias, V, _}, V, P) -> P;
put_var({alias, _, P0}, V, P) -> put_var(P0, V, P);
put_var({tuple, Ps}, V, P) -> {tuple, [put_var(P0, V, P) || P0 <- Ps]};
put_var({cons, H, T}, V, P) -> {cons, put_var(H, V, P), put_var(T, V, P)};
put_var(P0, _, _) -> P0.

gen_value({alias, _, P}, R) -> gen_value(P, R);
gen_value({tuple, Ps}, R0) ->
    {Es, R1} = lists:mapfoldl(fun gen_value/2, R0, Ps),
    {list_to_tuple(Es), R1};
gen_value({cons, H, T}, R0) ->
    {Hv, R1} = gen_value(H, R0),
    {Tv, R2} = gen_value(T, R1),
    {[Hv | Tv], R2};
gen_value({lit, L}, R) when L =/= '_' -> {L, R};
gen_value(_, R) -> gen_term(2, R).

gen_term(Depth, R0) ->
    {K, R1} = rand_int(case Depth of 0 -> 4; _ -> 8 end, R0),
    if
        K =< 4 -> pick([a, b, 1, []], R1);
        K =:= 8 -> {H, R2} = gen_term(Depth - 1, R1), {[H], R2};
        true ->
            {Es, R2} = lists:mapfoldl(fun(_, R) -> gen_term(Depth - 1, R) end, R1, lists:seq(5, K)),
            {list_to_tuple(Es), R2}
    end.
