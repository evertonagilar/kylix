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
    {ok, _, Asm} = kylix_beam:compile_file(KylixSrc, [to_asm, binary]),
    ok = beam_validator:validate(Asm, strong),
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
    {Funs, Rp} = gen_funs(1, N, R0, []),
    {Packets, Rq} = gen_packets(120, Rp),
    {Guards, R1} = gen_guards(300, Rq),
    Exports = lists:join(", ", [io_lib:format("f_~p/0", [I]) || I <- lists:seq(1, N)]),
    Src = lists:flatten([
        "-module(", atom_to_list(ModName), ").\n",
        "-export([run_all/0, main/1, ", Exports, "]).\n\n",
        "-record(r, {a, b, c = {y}}).\n\n",
        "main([OutFile]) ->\n",
        "    Res = run_all(),\n",
        "    ok = file:write_file(OutFile, term_to_binary(Res, [{minor_version, 2}, deterministic])),\n",
        "    ok.\n\n",
        "run_all() ->\n",
        "    [safe(fun() -> apply(?MODULE, list_to_atom(\"f_\" ++ integer_to_list(I)), []) end) || I <- lists:seq(1, ", integer_to_list(N), ")] ++ fixed() ++ packets() ++ guards().\n\n",
        fixed_cases(),
        "safe(F) ->\n",
        "    try {ok, F()}\n",
        "    catch C:R -> {exc, C, norm_exc(R)}\n",
        "    end.\n\n",
        "norm_exc({badmatch, V}) -> {badmatch, V};\n",
        "norm_exc({badkey, K}) -> {badkey, K};\n",
        "norm_exc(A) when is_atom(A) -> A;\n",
        "norm_exc(Other) -> Other.\n\n",
        Funs, Packets, Guards
    ]),
    {Src, R1}.

%% Functions with many clauses about the bytes of an argument, that a second one calls with the rest of a binary: there the
%% argument is a match context, and each clause must read from its start, wherever the ones before stopped.
rnd(Low, High, R0) ->
    {N, R1} = rand:uniform_s(High - Low + 1, R0),
    {Low + N - 1, R1}.

gen_packets(N, R0) ->
    {Bins, R1} = lists:mapfoldl(fun(_, Ra) ->
        {Size, Rb} = rnd(0, 7, Ra),
        lists:mapfoldl(fun(_, Rc) -> rnd(0, 3, Rc) end, Rb, lists:seq(0, Size))
    end, R0, lists:seq(1, 40)),
    {Funs, R2} = lists:mapfoldl(fun gen_packet/2, R1, lists:seq(1, N)),
    {["packets() ->\n    Bins = ", io_lib:format("~w", [Bins]), ",\n",
      "    [safe(fun() -> F(A, list_to_binary(B)) end) || F <- [", lists:join(", ", [io_lib:format("fun q_~p/2", [I]) || I <- lists:seq(1, N)]), "], A <- [a, 1], B <- Bins].\n\n",
      Funs], R2}.

%% Guards with tests inside others, where a part may fail or give something that is no boolean: which of the two it was
%% changes what an orelse does.
gen_guards(N, R0) ->
    {Funs, R1} = lists:mapfoldl(fun(I, Ra) ->
        {Some, Rb} = rnd(1, 3, Ra),
        {Gs, Rc} = lists:mapfoldl(fun(_, R) -> gen_test(4, R) end, Rb, lists:seq(1, Some)),
        {Sep, Rd} = rnd(1, 2, Rc),
        {Kind, Re} = rnd(1, 3, Rd),
        G = lists:join(element(Sep, {", ", "; "}), Gs),
        {io_lib:format(element(Kind, {"g_~p(X, Y) when ~s -> yes; g_~p(_, _) -> no.\n", "g_~p(X, Y) -> if ~s -> yes; true -> {~p, no} end.\n",
            "g_~p(X, Y) -> case Y of _ when ~s -> yes; _ -> {~p, no} end.\n"}), [I, G, I]), Re}
    end, R0, lists:seq(1, N)),
    {["guards() ->\n    Vs = [[], [1], [a, 1], true, false, a, 1, 2.0, {1}, <<97>>, 98],\n",
      "    [safe(fun() -> F(X, Y) end) || F <- [", lists:join(", ", [io_lib:format("fun g_~p/2", [I]) || I <- lists:seq(1, N)]), "], X <- Vs, Y <- Vs].\n\n", Funs], R1}.

gen_test(0, R0) ->
    {K, R1} = rnd(1, 12, R0),
    {V, R2} = rnd(1, 2, R1),
    {N, R3} = rnd(0, 3, R2),
    X = element(V, {"X", "Y"}),
    {io_lib:format(element(K, {"~s", "(hd(~s) =:= 1)", "(~s =:= 1)", "(~s > 1)", "is_list(~s)", "is_integer(hd(~s))", "(length(~s) >= 1)", "is_function(a, ~s)",
        "(element(1, ~s) == 1)", element(N + 1, {"~s", "true", "false", "(~s /= a)"}), "is_boolean(~s)", "((~s =:= 1) or (X =:= 97) or (X =:= 98) or (X =:= 99) or (X =:= a))"}),
        [X || element(K, {1, 1, 1, 1, 1, 1, 1, 1, 1, case N of 1 -> 0; 2 -> 0; _ -> 1 end, 1, 1}) =:= 1]), R3};
gen_test(Depth, R0) ->
    {K, R1} = rnd(1, 8, R0),
    {A, R2} = gen_test(Depth - 1, R1),
    {B, R3} = gen_test(Depth - 1, R2),
    case K of
        1 -> {["(not ", A, ")"], R2};
        2 -> gen_test(0, R1);
        3 -> {["((", A, ") =:= (", B, "))"], R3};
        _ -> {["(", A, element(K - 3, {" andalso ", " orelse ", " and ", " or ", " orelse "}), B, ")"], R3}
    end.

gen_packet(I, R0) ->
    {Many, R1} = rnd(1, 4, R0),
    {Clauses, R2} = rnd(1, case Many of 1 -> 60; _ -> 8 end, R1),
    {IsFirst, R3} = rnd(0, 1, R2),
    {Cs, R4} = lists:mapfoldl(fun(C, R) -> gen_packet_clause(I, C, IsFirst, R) end, R3, lists:seq(1, Clauses)),
    Args = case IsFirst of 1 -> "R, A"; 0 -> "A, R" end,
    {[io_lib:format("q_~p(A, <<_, R/binary>>) -> p_~p(~s).\n", [I, I, Args]), Cs, io_lib:format("p_~p(_, _) -> none.\n\n", [I])], R4}.

gen_packet_clause(I, C, IsFirst, R0) ->
    {N, R1} = rnd(0, 4, R0),
    {Segs, {Vars, R2}} = lists:mapfoldl(fun(J, {Vs, R}) -> gen_segment(J, Vs, R) end, {[], R1}, lists:seq(1, N)),
    {T, R3} = rnd(1, 5, R2),
    {Tail, Vars1} = case T of 1 -> {[], Vars}; 2 -> {["_/bits"], Vars}; 3 -> {["_/binary"], Vars}; _ -> {["T/binary"], ["T" | Vars]} end,
    {K, R4} = rnd(1, 6, R3),
    A = case K of 1 -> "a"; 2 -> "1"; 3 -> "A"; _ -> "_" end,
    {W, R5} = rnd(1, 6, R4),
    {All, Vars2} = case W of 1 -> {" = All", ["All" | Vars1]}; _ -> {"", Vars1} end,
    {G, R6} = rnd(1, 5, R5),
    Guard = case [V || [$V | _] = V <- Vars] of
        [V | _] when G =:= 1 -> [" when ", V, " > 1"];
        _ when G =:= 2, T > 3 -> " when byte_size(T) > 2";
        _ when G =:= 3, K =:= 3 -> " when A =:= a";
        _ -> ""
    end,
    Bin = ["<<", lists:join(", ", Segs ++ Tail), ">>", All],
    Head = case IsFirst of 1 -> [Bin, ", ", A]; 0 -> [A, ", ", Bin] end,
    Vars3 = case K of 3 -> ["A" | Vars2]; _ -> Vars2 end,
    {[io_lib:format("p_~p(", [I]), Head, ")", Guard, io_lib:format(" -> {~p", [C]), [[", ", V] || V <- Vars3], "};\n"], R6}.

gen_segment(J, Vars, R0) ->
    {K, R1} = rnd(1, 12, R0),
    {B, R2} = rnd(0, 3, R1),
    V = "V" ++ integer_to_list(J),
    case K of
        1 -> {V, {[V | Vars], R2}};
        2 -> {"_", {Vars, R2}};
        3 -> {["_:4, ", integer_to_list(B), ":4"], {Vars, R2}};
        4 -> {["0:4, ", V, ":4"], {[V | Vars], R2}};
        5 -> {["_:7, ", integer_to_list(B band 1), ":1"], {Vars, R2}};
        6 -> {[V, ":16"], {[V | Vars], R2}};
        7 when Vars =/= [] -> {["B", V, ":", hd(Vars), "/binary"], {Vars ++ ["B" ++ V], R2}};
        _ -> {integer_to_list(B), {Vars, R2}}
    end.

%% Written by hand: what the generator does not reach, or did not when it failed.
fixed_cases() ->
    "fixed() ->\n"
    "    B = binary:copy(<<1, 2, 3, 200>>, 20),\n"
    "    Bins = [<<>>, <<$;>>, <<\"a;b;;c\">>, <<\"abc\">>, <<\"\\\"a\\\\n\\\\\\\"b\\\" 1\">>, <<\"-12.5e3 x\">>, <<\"true\">>, <<\"trux\">>, <<233/utf8, 8364/utf8, 66376/utf8, $z>>, <<200, 1>>,\n"
    "            <<1:1>>, <<\"ab;\", 3:5>>, <<2, 0, 3, \"abcde\">>, <<1, 9>>, <<0:64>>, <<1.5/float, 7>>, B, a, 12, [], \"ab\", {<<\"a\">>}],\n"
    "    [safe(fun() -> little(N, V) end) || N <- [1, 3, 7, 9, 12, 15, 17, 20, 31, 33, 63, 65, 70], V <- [1, -2, 300, 123456789]] ++\n"
    "    [safe(fun() -> made(N, V, X) end) || N <- [0, 1, 5, 8, 24, 63, 64, 65, -1, a], V <- [1, -2, 1 bsl 40, -1 bsl 63, 1 bsl 70, x], X <- [<<>>, <<\"abc\">>, <<5:3>>, binary:part(B, 3, 9), binary:part(B, 1, 62), B, y]] ++\n"
    "    [safe(fun() -> sized(N, B) end) || N <- [0, 1, 8, 13, 64, 100, 9999, -1, a]] ++\n"
    "    [safe(fun() -> left(<<1, 2, 3, 4, 5>>) end), safe(fun() -> left_bits(<<1:3, 2:9, 5:7>>) end)] ++\n"
    "    [traced(fun() -> F(X) end) || X <- Bins,\n"
    "        F <- [fun(V) -> count(V, 0) end, fun kind/1, fun token/1, fun(V) -> str(V, []) end, fun(V) -> keep(V, V) end, fun chars/1, fun packet/1,\n"
    "              fun(V) -> two(V, <<\"xa\">>) end, fun(V) -> two(<<\"ab\">>, V) end, fun nested/1, fun(V) -> even(V, 0) end, fun aliased/1, fun last/1,\n"
    "              fun(V) -> skip(V, 2) end, fun(V) -> later(V, 3) end, fun(V) -> closure(V) end, fun(V) -> safe_read(V) end, fun floats/1, fun(V) -> header(V, {1}) end]] ++\n"
    "    [traced(fun() -> F(X) end) || X <- [#r{}, #r{a = 1, b = 2}, #r{c = {x}}, {r, 1}, {q, 1, 2, 3}, r, {r, 1, 2, 3, 4}],\n"
    "        F <- [fun rec1/1, fun rec2/1, fun rec3/1, fun rec4/1, fun rec5/1]] ++\n"
    "    [safe(fun() -> F(X, K) end) || X <- [#r{a = {1, 2, 3}, b = #{k => 1}, c = [1]}, #r{a = {x}, b = #{}, c = []}, #r{a = 1, b = 2}, x], K <- [1, 3, k],\n"
    "        F <- [fun mtake1/2, fun mtake2/2, fun mtake3/2, fun mtake4/2, fun mtake5/2, fun mtake6/2, fun mtake7/2, fun mtake8/2, fun mtake9/2, fun mtake10/2, fun take1/2, fun take2/2, fun take3/2, fun take4/2, fun take5/2, fun take6/2, fun take7/2, fun take8/2, fun take9/2]] ++\n"
    "    [whole(fun() -> F(X) end) || X <- [<<>>, <<\"b\">>, 1, -1, 2.5, \"ab\", [], [[]], {}, {1, 2}, {r, 1}, #r{a = 1, b = [x]}, #r{a = {}, b = 7}, a, true, false, #{}, B, <<5:3>>, <<\"12+7,x\">>, <<\"3\">>],\n"
    "        F <- [fun near1/1, fun near2/1, fun near3/1, fun near4/1, fun near5/1, fun near6/1, fun near7/1, fun near8/1, fun near9/1, fun near10/1, fun near11/1,\n"
    "              fun bins1/1, fun bins2/1, fun bins3/1, fun bins4/1, fun answers/1]] ++\n"
    "    [begin put(log, []), R = safe(fun() -> logged(X) end), {R, get(log)} end || X <- [#r{}, {r, 1}, x]] ++\n"
    "    [safe(fun() -> F(X) end) || X <- [#{}, #{a => 1}, #{a => 1, b => 2, c => 3}, #{b => 1, 1 => x, 1.0 => y}, x],\n"
    "        F <- [fun map1/1, fun map2/1, fun map3/1, fun map4/1, fun map5/1, fun map6/1]] ++\n"
    "    [safe(fun() -> {<<V:S/float>>, <<V:S/float-little>>} end) || V <- [0, -0.0, 1.5, 65519.9, 65520, 1.0e40, 1 bsl 2000, 2.98e-8, 8.95e-8, 0.1,\n"
    "        1.00048828125, 1.00048828126, 1.00146484375, 6.1e-5], S <- [16, 32, 64, 24]] ++\n"
    "    [safe(fun() -> <<F:16/float>> = <<N:16>>, F end) || N <- [0, 1, 32768, 15360, 31743, 31744, 32256, 1024, 1023, 64511, 13653]] ++\n"
    "    [safe(fun() -> {list_to_integer(T, N), binary_to_integer(list_to_binary(T), N)} end) || N <- [2, 10, 16, 36, 37], T <- [\"\", \"-\", \"--1\", \" 12\", \"12 \", \"+12\", \"-0\",\n"
    "        \"9223372036854775807\", \"-9223372036854775809\", \"123456789012345678901234567890123456789012345\", \"10110\", \"fF\", \"zz\", \"1_0\"]] ++\n"
    "    [safe(fun() -> joined(X) end) || X <- [1, 2, 3, 4, 5, {a, 1}, {b, 2}, throw]].\n"
    "\n"
    "%% With the function and the arguments of a function_clause\n"
    "traced(F) ->\n"
    "    try {ok, F()}\n"
    "    catch C:R:St -> Top = hd(St), {exc, C, norm_exc(R), setelement(1, setelement(4, Top, []), m)}\n"
    "    end.\n"
    "\n"
    "%% With all of the stack trace that is of this module\n"
    "whole(F) ->\n"
    "    try {ok, F()}\n"
    "    catch C:R:St -> {exc, C, norm_exc(R), [{case M of ?MODULE -> m; _ -> M end, N, A, proplists:get_value(line, L)} || {M, N, A, L} <- St, hd(atom_to_list(N)) =/= $-, N =/= run_all, N =/= main, N =/= fixed, N =/= whole, N =/= safe, M =:= ?MODULE orelse M =:= erlang]}\n"
    "    end.\n"
    "\n"
    "%% Small functions, whose clauses go where they are called\n"
    "join(C, <<>>) when is_integer(C) -> [C];\n"
    "join(C, <<>>) when is_list(C) -> C;\n"
    "join(C, B) when is_binary(B) -> [C, B];\n"
    "join(C, S) when is_integer(C) -> [C | S];\n"
    "join(G, S) when is_list(G) -> G ++ S.\n"
    "near1(X) -> A = join(1, X), B = join(X, X), {A, B, join(X, \"z\")}.\n"
    "near2(X) -> [join(X, <<>>)].\n"
    "near3(X) -> join(X, X).\n"
    "sign(X) when X < 0 -> minus;\n"
    "sign(0) -> zero;\n"
    "sign(X) when is_number(X) -> plus.\n"
    "near4(X) ->\n"
    "    {sign(1), sign(0.0),\n"
    "     sign(X)}.\n"
    "near5(X) -> case sign(X) of minus -> sign(-X); S -> {S, X} end.\n"
    "same(X, X) -> yes;\n"
    "same(_, _) -> no.\n"
    "near6(X) -> {same(X, 1), same(X, X), same({X}, {element(1, {X, 2})}), same(note([X]), note([X, 1]))}.\n"
    "field(#r{a = A}) -> A;\n"
    "field({A, _}) -> A.\n"
    "near7(X) -> A = field(X), try field(A) catch error:function_clause -> {A, field({X, 1})} end.\n"
    "over(X) -> R = {X, X}, case X of [H | T] when T =/= [] -> {H, R}; [_] -> over({X}); {A, B} -> A + B; {_} -> sign(X); #r{a = A, b = B} -> [A | B] end.\n"
    "near8(X) -> [over(X), over({1, X})].\n"
    "near9(X) -> over(X).\n"
    "fail(X, _) when is_atom(X) -> ok;\n"
    "fail(X, Y) -> hd(X) + Y.\n"
    "near10(X) -> A = fail(X, 1), {A, fail(ok, X)}.\n"
    "up(X) -> R = #r{a = X}, R#r.a.\n"
    "near11(X) -> F = fun sign/1, {up(X), up(up(X)), try F(X) catch _:E -> E end, length(join(hd(X), tl(X)))}.\n"
    "\n"
    "%% Parameters that every call gives a binary, and one that only most do\n"
    "bins1(X) when is_binary(X) -> num(X, X, 0);\n"
    "bins1(X) -> num(<<X:16>>, X, 0).\n"
    "num(<<D, R/bits>>, O, N) when D >= $0, D =< $9 -> num(R, O, N + 1);\n"
    "num(<<$+, R/bits>>, O, N) -> {plus, num(R, O, N)};\n"
    "num(<<$,, _/bits>> = R, O, N) -> {R, O, N};\n"
    "num(R, O, N) -> rest(R, O, N).\n"
    "rest(R, O, N) when N > 0 -> {R, binary_part(O, 0, N)};\n"
    "rest(<<A:4, R/bits>>, _, _) -> {A, R};\n"
    "rest(R, _, _) -> R.\n"
    "bins2(X) -> mixed(<<\"12;\">>, X, 1).\n"
    "mixed(<<$1, R/binary>>, X, N) -> mixed(R, X, N + 1);\n"
    "mixed(<<$;, _/binary>>, X, N) -> mixed(X, <<>>, -N);\n"
    "mixed(<<_, R/binary>>, X, N) -> mixed(R, X, N);\n"
    "mixed(R, X, N) -> {R, X, N}.\n"
    "bins3(X) -> B = case X of <<_, T/binary>> -> T; [_ | _] -> <<\"list\">>; _ -> X end, half(B, []).\n"
    "half(<<A, _, R/binary>>, Acc) -> half(R, [A | Acc]);\n"
    "half(R, Acc) -> {R, Acc}.\n"
    "bins4(X) -> F = fun() -> weigh(<<\"abc\">>, 0) end, {F(), weigh(term_to_binary(a), 1), try weigh(iolist_to_binary(X), 2) catch C:_ -> C end}.\n"
    "weigh(<<A, B/binary>>, N) -> weigh(B, A + N);\n"
    "weigh(<<>>, N) -> N.\n"
    "\n"
    "answers(X) ->\n"
    "    A = case X =:= 1 of true -> one; false -> other end, B = case is_list(X) of false -> no; true -> yes end,\n"
    "    C = case X < a of true -> case X >= 2 andalso X /= 2.5 of true -> x; false -> y end; false -> z end,\n"
    "    D = case is_tuple(X) orelse X == 1.0 of false -> [X =< 3]; true -> t end,\n"
    "    E = case not (X =:= a) of true when A =:= one -> 1; true -> 2; false -> 3 end, {A, B, C, D, E, case is_record(X, r) of true -> r; false -> X > 1 end}.\n"
    "\n"
    "little(N, V) -> B = <<V:N/little, 5:3>>, <<U:N/little, _/bits>> = B, <<S:N/little-signed, _/bits>> = B, {B, U, S}.\n"
    "made(N, V, X) ->\n"
    "    F = fun(G) -> try G() catch error:R -> R end end,\n"
    "    [F(fun() -> <<V:N, 1:3, V:16>> end), F(fun() -> <<V:16/little, \"ab\", V:N/unit:1>> end), F(fun() -> <<X/binary, \"abcdefghi\", V:8>> end), F(fun() -> <<1:4, V:64, 3:4, X/binary>> end),\n"
    "     F(fun() -> <<\"x\", X/binary, N:8, X/binary>> end), F(fun() -> <<X/bits, 0:0, V:32/little>> end), F(fun() -> <<V:7, V:63, V:58, X/binary, V:1>> end), F(fun() -> <<V:64, V:56, X/binary>> end)].\n"
    "sized(N, B) -> <<I:N, R/bits>> = B, {I, bit_size(R)}.\n"
    "left(<<A, R/binary>>) when byte_size(R) > 1 -> [{A, byte_size(R)} | left(R)];\n"
    "left(R) -> [byte_size(R)].\n"
    "left_bits(<<A:3, R/bits>>) when bit_size(R) > 5, byte_size(R) > 0 -> [{A, bit_size(R), byte_size(R)} | left_bits(R)];\n"
    "left_bits(R) -> [bit_size(R)].\n"
    "\n"
    "count(<<$;, R/binary>>, N) -> count(R, N + 1);\n"
    "count(<<_, R/binary>>, N) -> count(R, N);\n"
    "count(<<>>, N) -> N.\n"
    "\n"
    "kind(<<\"tru\", X, _/binary>>) -> {tru, X};\n"
    "kind(<<\"ab\", R/bits>>) -> {ab, R};\n"
    "kind(<<$a, C, R/bits>>) when C > $b -> {a, C, R};\n"
    "kind(<<1:1, R/bits>>) -> {one, R};\n"
    "kind(<<A:4, B:4, 0, R/binary>>) -> {A, B, R};\n"
    "kind(<<A:16/little, R/binary>>) -> {A, R};\n"
    "kind(<<A:16/signed, _:3>>) -> A;\n"
    "kind(<<A>>) -> A;\n"
    "kind(<<>>) -> empty;\n"
    "kind(B) when is_bitstring(B) -> {other, bit_size(B)}.\n"
    "\n"
    "token(<<$\", R/binary>>) -> token_str(R, 0, R);\n"
    "token(<<$-, R/binary>>) -> {neg, token(R)};\n"
    "token(<<C, _/binary>> = All) when C >= $0, C =< $9 -> token_num(All, 0);\n"
    "token(<<\"true\", R/bits>>) -> {true, R};\n"
    "token(<<\"false\", R/bits>>) -> {false, R}.\n"
    "token_str(<<$\", R/binary>>, N, From) -> <<S:N/binary, _/binary>> = From, {S, R};\n"
    "token_str(<<$\\\\, _, R/binary>>, N, From) -> token_str(R, N + 2, From);\n"
    "token_str(<<C, R/binary>>, N, From) when C >= 32 -> token_str(R, N + 1, From).\n"
    "token_num(<<C, R/binary>>, N) when C >= $0, C =< $9 -> token_num(R, N * 10 + C - $0);\n"
    "token_num(<<$., R/binary>>, N) -> {float, N, R};\n"
    "token_num(R, N) -> {N, R}.\n"
    "\n"
    "str(<<C, R/bits>>, Acc) when C < 128 -> str(R, [C | Acc]);\n"
    "str(<<C/utf8, R/bits>>, Acc) -> str(R, [{u, C} | Acc]);\n"
    "str(R, Acc) -> {R, Acc}.\n"
    "\n"
    "keep(<<_, R/binary>> = B, All) when byte_size(B) > 2 -> keep(R, All);\n"
    "keep(B, All) -> {B, All}.\n"
    "\n"
    "chars(<<C/utf8, R/binary>>) -> [C | chars(R)];\n"
    "chars(<<C, R/binary>>) -> [{bad, C} | chars(R)];\n"
    "chars(<<>>) -> [].\n"
    "\n"
    "packet(<<1, N, D:N/binary, R/binary>>) -> {one, D, R};\n"
    "packet(<<2, N:16, D:N/binary, R/binary>>) -> {two, D, R};\n"
    "packet(<<2, N:16/little, _/binary>>) -> {short, N};\n"
    "packet(<<1, N, D/binary>>) -> {more, N, D};\n"
    "packet(_) -> bad.\n"
    "\n"
    "two(<<X, A/binary>>, <<X, B/binary>>) -> {same, X, A, B};\n"
    "two(<<X, A/binary>>, <<_, X, B/binary>>) -> {next, X, A, B};\n"
    "two(<<_, _/bits>> = A, <<_, B/binary>>) -> two(B, A);\n"
    "two(A, <<>>) -> {end_, A};\n"
    "two(<<>>, B) -> {end2, B}.\n"
    "\n"
    "nested(<<A, R/binary>>) ->\n"
    "    X = case R of\n"
    "        <<A, _/binary>> -> same;\n"
    "        <<B, C, _/binary>> when B < C -> up;\n"
    "        <<B, _/binary>> -> {down, B};\n"
    "        <<>> -> none\n"
    "    end,\n"
    "    Y = case R of <<_, T/binary>> -> nested(T); _ -> R end,\n"
    "    {A, X, Y, R}.\n"
    "\n"
    "even(<<_, R/binary>>, N) -> odd(R, N + 1);\n"
    "even(R, N) -> {even, R, N}.\n"
    "odd(<<_, R/binary>>, N) -> even(R, N + 1);\n"
    "odd(<<>>, N) -> {odd, N}.\n"
    "\n"
    "aliased(<<A, B, _/bits>> = <<_, R/binary>>) -> {A, B, R};\n"
    "aliased(<<R/bits>>) -> {bits, R}.\n"
    "\n"
    "last(<<X>>) -> X;\n"
    "last(<<_, R/binary>>) -> last(R).\n"
    "\n"
    "skip(B, 0) -> B;\n"
    "skip(<<_:12, R/bits>>, N) -> skip(R, N - 1);\n"
    "skip(<<_:3, R/bits>>, N) -> skip(R, N - 1).\n"
    "\n"
    "later(<<_, R/binary>>, N) when N > 0 -> S = self(), S ! N, receive N -> ok end, later(R, N - 1);\n"
    "later(B, N) -> {N, B, byte_size(B)}.\n"
    "\n"
    "closure(<<A, R/binary>>) -> F = fun(X) -> <<X, R/binary>> end, {F(A), closure2(R, F)}.\n"
    "closure2(<<A, R/binary>>, F) -> {F(A), R};\n"
    "closure2(R, F) -> {F(0), R}.\n"
    "\n"
    "safe_read(B) -> try B of <<A, R/binary>> -> {A, try read1(R) catch error:_ -> {bad, R} end}; _ -> no catch _:_ -> never end.\n"
    "read1(<<_, _, R/binary>>) -> read1(R);\n"
    "read1(<<>>) -> done.\n"
    "\n"
    "header(<<A:4, B:1, C:1, D:1, E:1, F:1, G:3, H:2, I:2, J:7, K:1, L:5, M:3, N:2, O:6, P:3, Q:5, R/bits>> = All, T) when A > 0, element(1, T) =:= 1 ->\n"
    "    {header(All, {T}, [A, B, C, D, E, F, G, H, I, J, K, L, M, N, O, P, Q]), R};\n"
    "header(R, _) -> R.\n"
    "header(<<A, R/binary>>, T, L) when A > 100 -> header(R, T, [A | L]);\n"
    "header(B, T, L) -> {B, T, L}.\n"
    "\n"
    "floats(<<F/float, R/binary>>) when F > 1.0 -> {F, R};\n"
    "floats(<<I:64, R/binary>>) -> {I, R};\n"
    "floats(<<F:16/float, R/binary>>) -> {F, R}.\n"
    "\n"
    "rec1(R) -> R#r{b = R#r.a, a = 1}.\n"
    "rec2(#r{a = 1} = R) -> R#r{a = 2};\n"
    "rec2(#r{c = {x}}) -> x;\n"
    "rec2(R) -> R#r.c.\n"
    "rec3(R) when R#r.a =:= 1; is_record(R, r) -> {R#r.a, R#r{}};\n"
    "rec3(R) when element(1, R) =:= r -> tuple_size(R).\n"
    "rec4(R) -> R1 = R#r{a = 5}, R2 = R1#r{b = R1#r.a + 1}, {R, R1, R2, case R2 of #r{a = 5, b = B} -> B end}.\n"
    "rec5(R) -> case {R, 1} of {#r{}, 1} -> r; {{r, _}, _} -> short; {T, N} when is_tuple(T) -> {T, N}; {X, _} -> X end.\n"
    %% The field of a record that gets another value: the VM may take it out before, and nobody may notice.
    "copy(R) -> list_to_tuple(tuple_to_list(R)).\n"
    "take1(R0, K) -> R = copy(R0), R#r{a = setelement(K, R#r.a, new)}.\n"
    "take2(R0, K) -> R = copy(R0), Old = [R], New = R#r{a = setelement(K, R#r.a, new)}, {Old, New}.\n"
    "take3(R0, K) -> R = copy(R0), try R#r{a = setelement(K, R#r.a, new)} catch _:_ -> {failed, R} end.\n"
    "take4(R0, K) -> R = copy(R0), B = R#r.b, R1 = case B of #{K := V} -> R#r{b = B#{K := {V}}}; _ -> R end, {R1, R1#r.b}.\n"
    "take5(R0, K) -> R = copy(R0), A = setelement(K, R#r.a, new), case K of 1 -> R#r{a = A}; _ -> {A, R#r.a, R#r{c = A}} end.\n"
    "take6(R0, K) -> R = copy(R0), F = fun() -> R#r.a end, R1 = R#r{a = setelement(K, R#r.a, new)}, {F(), R1}.\n"
    "take7(R0, K) -> self() ! {r7, R0}, R = receive {r7, X} -> X end, C = R#r.c, R1 = R#r{c = [K | C]}, R2 = R1#r{c = [K | R1#r.c]}, {R0, R1, R2}.\n"
    "take8(R0, K) -> take8(copy(R0), K, 3).\n"
    "take8(R, _, 0) -> R;\n"
    "take8(R, K, N) when N rem 2 =:= 0 -> take8(R#r{a = setelement(K, R#r.a, {N, R#r.b})}, K, N - 1);\n"
    "take8(R, K, N) -> #r{a = A, b = B} = R, put(r8, R), R1 = take8(R#r{b = {A, B}, a = setelement(K, A, B)}, K, N - 1), {get(r8), R1}.\n"
    "take9(R0, K) -> R = copy(R0), T = R#r.a, R1 = try R#r{a = setelement(K, T, new)} catch _:E -> E end, R2 = R#r{a = {T, T}}, {R1, R2, element(1, R)}.\n"
    "map(#r{a = A, b = B}) -> maps:from_list([{k, A}, {1, B}, {1.0, #{x => A}}, {3, [B]}, {j, A}]).\n"
    "mtake1(R, K) -> M = map(R), #{K := V} = M, M#{K := {V}}.\n"
    "mtake2(R, K) -> M = map(R), #{K := V, k := W} = M, {M#{K := {V, W}, k := [W]}, V, W}.\n"
    "mtake3(R, K) -> M = map(R), #{1.0 := V} = M, M1 = M#{1.0 := V#{K => K}}, {M1, maps:get(1, M1)}.\n"
    "mtake4(R, K) -> M = map(R), #{k := V} = M, S = case K of 1 -> M#{k := setelement(1, V, M)}; _ -> maps:size(M) end, {S, V}.\n"
    "mtake5(R, K) -> M = map(R), try maps:put(K, setelement(1, maps:get(K, M), new), M) catch C:E -> {C, E, M} end.\n"
    "mtake6(R, K) -> M = map(R), maps:put(K, setelement(1, maps:get(K, M), new), M).\n"
    "mtake7(R, K) -> M = map(R), Old = {M}, M1 = maps:update_with(K, fun(V) -> {V, V} end, M), M2 = maps:update_with(K, fun({V, _}) -> V end, M1), {M1, M2, Old}.\n"
    "mtake8(R, K) -> M = map(R), K1 = case K of k -> j; _ -> k end, #{K := V} = M, #{K1 := W} = M, M1 = M#{K1 := {W, V}}, M1#{K := {V, map_get(K1, M1)}}.\n"
    "mtake9(R, K) -> maps:put(K, R, R).\n"
    "mtake10(R, K) -> M = map(R), lists:foldl(fun(I, A) -> A#{K := [I | maps:get(K, A)]} end, M#{K => []}, [1, 2, 3]).\n"
    "logged(R) -> R#r{b = note(1), a = note(2)}.\n"
    "note(X) -> put(log, [X | get(log)]), X.\n"
    "\n"
    %% Not two atoms: their order depends on which one the system had first.
    "map1(M) -> M#{b := 1, 1 := 2}.\n"
    "map2(M) -> M#{a => 1, a := 2, c => 3, 1 => 4, 1.0 => 5, a => M}.\n"
    "map3(#{a := A, b := B}) -> {A, B};\n"
    "map3(#{a := A}) -> A;\n"
    "map3(#{1 := A, 1.0 := B}) -> {A, B}.\n"
    "map4(M) -> K = hd(lists:sort(maps:keys(M))), #{K := V} = M, #{K => {V}, z => M, K => V}.\n"
    "map5(M) when M#{a := 1} =:= M -> yes;\n"
    "map5(M) when map_size(M#{x => 1, y => 2}) > 3 -> more;\n"
    "map5(_) -> no.\n"
    "map6(M) -> N = M#{a => 0}, {M, N, N#{a := 1}, N#{q => 1, r => 2}}.\n"
    "\n"
    "joined(X) ->\n"
    "    A = case X of 1 -> one; 2 -> {two, X}; 3 -> note2(X); 4 -> if X > 3 -> big; true -> small end; {a, V} -> V; _ -> X end,\n"
    "    B = try note2(X) of 1 -> x; R when is_integer(R) -> R + 1; Z -> Z catch throw:T -> {thrown, T} end,\n"
    "    C = try note2(X) catch T2 -> T2 after put(log, X) end,\n"
    "    self() ! X,\n"
    "    D = receive {b, W} -> W; W when is_atom(W) -> {W}; W -> [W] after 0 -> none end,\n"
    "    {A, B, C, D, get(log)}.\n"
    "note2(throw) -> throw(t);\n"
    "note2(X) -> X.\n"
    "\n".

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
