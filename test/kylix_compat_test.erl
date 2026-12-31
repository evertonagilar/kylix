%%%-------------------------------------------------------------------
%%% Kylix Differential Compatibility Test Suite
%%% Compiles every test module with BOTH erlc (OTP 29) and self-hosted
%%% Stage-2 Kylix, executes both, and verifies 100% identical behavior.
%%%-------------------------------------------------------------------
-module(kylix_compat_test).
-export([run/0]).

run() ->
    io:format("~n=== Kylix vs erlc (OTP ~s) Differential Compatibility Suite ===~n~n",
              [erlang:system_info(otp_release)]),
    Suites = [
        {"literals_and_lexer", fun test_literals/0},
        {"preprocessor_macros", fun test_preprocessor/0},
        {"operators_and_precedence", fun test_operators/0},
        {"pattern_matching", fun test_patterns/0},
        {"guards_and_otp29_bifs", fun test_guards/0},
        {"control_flow_scoping_tco", fun test_control_flow/0},
        {"exceptions_try_catch_after", fun test_exceptions/0},
        {"files_and_lines_of_the_code", fun test_files/0},
        {"processes_and_receive", fun test_processes/0},
        {"funs_closures_and_chained_calls", fun test_funs/0},
        {"maps", fun test_maps/0},
        {"binaries_and_bitstrings", fun test_binaries/0},
        {"traditional_records", fun test_trad_records/0},
        {"otp29_native_records_eep79", fun test_native_records/0},
        {"comprehensions_otp28_otp29", fun test_comprehensions/0},
        {"generators_that_skip_and_zip", fun test_skips/0},
        {"known_funs_and_loops_without_lists", fun test_known/0},
        {"maybe_else", fun test_maybe/0},
        {"ecosystem_and_metadata", fun test_ecosystem/0},
        {"otp29_stdlib_dogfood", fun test_stdlib_dogfood/0}
    ],
    Results = [run_suite(Name, Fun) || {Name, Fun} <- Suites],
    Passed = length([ok || ok <- Results]),
    Failed = length(Results) - Passed,
    io:format("~n=== Summary: ~p/~p suites passed (~p failed) ===~n",
              [Passed, length(Results), Failed]),
    case Failed of
        0 -> halt(0);
        _ -> halt(1)
    end.

run_suite(Name, Fun) ->
    try
        Count = Fun(),
        io:format("  [PASS] ~-34s (~p checks)~n", [Name, Count]),
        ok
    catch
        Class:Reason:Stack ->
            io:format("  [FAIL] ~s~n         ~p:~p~n         ~p~n",
                      [Name, Class, Reason, lists:sublist(Stack, 4)]),
            fail
    end.

%% Differential oracle: compile Source with BOTH erlc and kylix, run Calls on both, compare strictly!
diff_test(BaseName, Source, Calls) ->
    ErlMod = list_to_atom(BaseName ++ "_erl"),
    KylMod = list_to_atom(BaseName ++ "_kyl"),
    ErlSrc = replace_module_name(Source, ErlMod),
    KylSrc = replace_module_name(Source, KylMod),
    TmpDir = "build/test/tmp",
    ok = filelib:ensure_dir(TmpDir ++ "/x"),
    ErlFile = TmpDir ++ "/" ++ atom_to_list(ErlMod) ++ ".erl",
    KylFile = TmpDir ++ "/" ++ atom_to_list(KylMod) ++ ".erl",
    ok = file:write_file(ErlFile, unicode:characters_to_binary(ErlSrc)),
    ok = file:write_file(KylFile, unicode:characters_to_binary(KylSrc)),

    %% Compile with official OTP 29 erlc
    {ok, ErlMod, ErlBin} = compile:file(ErlFile, [binary, return_errors]),
    {module, ErlMod} = code:load_binary(ErlMod, ErlFile, ErlBin),

    %% Compile with Stage-2 Kylix
    {ok, KylMod, KylBin} = kylix_beam:compile_file(KylFile, [binary]),
    {module, KylMod} = code:load_binary(KylMod, KylFile, KylBin),

    %% Execute every call on both and compare strictly (=:=)
    Same = fun({Fun, Args}) ->
        ResErl = safe_apply(ErlMod, Fun, Args),
        ResKyl = safe_apply(KylMod, Fun, Args),
        case ResErl =:= ResKyl of
            true -> ok;
            false ->
                erlang:error({diff_mismatch, BaseName, {Fun, Args},
                              {erlc, ResErl}, {kylix, ResKyl}})
        end
    end,
    lists:foreach(Same, Calls),

    %% The same, from the abstract forms of the official parser: the path of compile:file and of the parse transforms
    {ok, Forms} = epp:parse_file(KylFile, []),
    {ok, KylMod, FormsBin} = kylix_beam:compile_forms(Forms, [binary]),
    code:purge(KylMod),
    {module, KylMod} = code:load_binary(KylMod, KylFile, FormsBin),
    lists:foreach(Same, Calls),
    length(Calls).

replace_module_name(Src, NewMod) ->
    string:replace(Src, "__MOD__", atom_to_list(NewMod), all).

safe_apply(M, F, Args) ->
    try
        {ok, apply(M, F, Args)}
    catch
        Class:Reason -> {exc, Class, normalize_reason(Reason, M)}
    end.

normalize_reason(R, _M) -> R.

%% The file and the line of an error: of the module, of a header and after a -file.
test_files() ->
    ok = filelib:ensure_dir("build/test/tmp/x"),
    ok = file:write_file("build/test/tmp/t_files.hrl", "header() -> error(x), ok.\nname() -> ?FILE.\n"),
    Src = ~S""""
-module(__MOD__).
-export([places/0, own/0, header/0, own_again/0, other/0, last/0]).
own() -> error(x), ok.
-include("t_files.hrl").
own_again() -> error(x), ok.
-file("other.txt", 10).

other() -> error(x), ok.
-file("last.txt", 3).
last() -> error(x), ok.
places() -> {[place(F) || F <- [own, header, own_again, other, last]], filename:basename(name()), ?FILE, ?LINE}.
place(F) ->
    try ?MODULE:F() catch _:_:S -> [{_, _, _, I} | _] = S, {hide(filename:basename(proplists:get_value(file, I))), proplists:get_value(line, I)} end.
hide("t_files.hrl" = F) -> F;
hide("t_files" ++ _) -> own;
hide(F) -> F.
"""",
    diff_test("t_files", Src, [{places, []}]).

%% ===================================================================
%% 1. Literals, Numbers, Strings, Triple-Quoted Strings, Sigils
%% ===================================================================
test_literals() ->
    Src = ~S""""
-module(__MOD__).
-export([nums/0, floats/0, chars/0, strings/0, sigils/0, atoms/0, same/0, match/0]).

nums() ->
    [0, 42, -99, 1_000_000, 16#FF_AA, 2#1010_0101, 8#777, 36#ZZ,
     1234567890123456789012345678901234567890,
     -1234567890123456789012345678901234567890].

floats() ->
    [0.0, -0.0, 3.14159, -2.5e-3, 1_000.25e+2].

chars() ->
    [$a, $Z, $\n, $\t, $\r, $\\, $\', $\", $\^A, $\101, $\x41, $\x{1F600}].

strings() ->
    S1 = "hello" " " "world",
    S2 = """
        line1
          line2
        """,
    {S1, S2}.

sigils() ->
    {"hello\n", ~b"bin\t", ~B"raw\n", ~s"str\n", ~S"rawstr\n", ~(parens)}.

atoms() ->
    [ok, 'quoted atom', 'line\nbreak', 'foo@bar', true, false, undefined].

%% A text is a constant of the module, not something to build in each call.
table() -> #{"Host" => "host", <<"é"/utf8>> => ["x", {"y"}]}.
same() -> {erts_debug:same(table(), table()), table(), <<"a", "é€"/utf8, 1>>}.

match() -> [case B of "é" -> 1; <<"é">> -> 2; "" -> 3; <<"b"/utf8, R/binary>> -> R; _ -> 4 end || B <- ["é", <<233>>, <<>>, "bc", "c"]].
"""",
    diff_test("t_lit", Src, [
        {nums, []}, {floats, []}, {chars, []},
        {strings, []}, {sigils, []}, {atoms, []}, {same, []}, {match, []}
    ]).

%% ===================================================================
%% 2. Preprocessor (Macros, Conditionals, Include)
%% ===================================================================
test_preprocessor() ->
    Src = "
-module(__MOD__).
-include_lib(\"kernel/include/file.hrl\").
-define(CONST, 123).
-define(ADD(A, B), ((A) + (B))).
-define(STR(X), ??X).
-define(FLAG, true).
-export([macros/0, conds/0, inc_rec/0, predefs/0]).

macros() ->
    {?CONST, ?ADD(10, 20), ?ADD(1 + 2, 3 * 4), is_list(?STR(1 + 2))}.

-ifdef(FLAG).
cond_a() -> flag_set.
-else.
cond_a() -> flag_unset.
-endif.

-undef(FLAG).
-ifndef(FLAG).
cond_b() -> flag_cleared.
-else.
cond_b() -> still_set.
-endif.

-if(?OTP_RELEASE >= 29).
cond_c() -> otp29_plus.
-elif(?OTP_RELEASE >= 27).
cond_c() -> otp27_plus.
-else.
cond_c() -> older.
-endif.

conds() -> {cond_a(), cond_b(), cond_c()}.

inc_rec() ->
    FI = #file_info{size = 42, type = regular},
    {FI#file_info.size, FI#file_info.type}.

predefs() ->
    {is_atom(?MODULE), is_list(?MODULE_STRING), is_integer(?LINE),
     ?FUNCTION_NAME, ?FUNCTION_ARITY, ?OTP_RELEASE >= 29}.
",
    diff_test("t_pp", Src, [
        {macros, []}, {conds, []}, {inc_rec, []}, {predefs, []}
    ]) + circular_macros().

%% A macro that comes back to itself is an error, and not a compilation without end.
circular_macros() ->
    Defs = ["-define(A, ?B + 1).\n-define(B, ?A).\nf() -> ?A.\n", "-define(F(X), ?F(X + 1)).\nf() -> ?F(1).\n"],
    [{error, {pp, _, {circular_macro, _}}} = kylix_beam:compile_string("-module(t_circular).\n-export([f/0]).\n" ++ D, "t_circular.erl", [binary]) || D <- Defs],
    length(Defs).

%% ===================================================================
%% 3. Operators, Precedence, Associativity, Short-circuit
%% ===================================================================
test_operators() ->
    Src = "
-module(__MOD__).
-export([arith/0, bits/0, cmp/0, logic/0, lists_op/0, short_circuit/1, bad_logic/1]).

arith() ->
    [1 + 2 * 3, (1 + 2) * 3, 10 - 3 - 2, 17 div 5, 17 rem 5,
     -17 div 5, -17 rem 5, 7 / 2, - - 5, +5].

bits() ->
    [bnot 0, bnot 10, 16#FF band 16#0F, 16#F0 bor 16#0F,
     16#FF bxor 16#0F, 1 bsl 10, 1024 bsr 3].

cmp() ->
    [1 == 1.0, 1 =:= 1.0, 1 /= 1.0, 1 =/= 1.0,
     1 < 2, 2 =< 2, 3 > 2, 2 >= 2,
     1 < atom, atom < {}, {} < [], [] < [1], [1] < <<>>].

logic() ->
    [not true, not false, true and false, true or false,
     true xor false, true xor true,
     true andalso 42, false andalso (1 div 0),
     false orelse 99, true orelse (1 div 0)].

lists_op() ->
    {[1, 2] ++ [3, 4] ++ [5], [1, 2, 3, 2, 1] -- [2, 1]}.

short_circuit(X) ->
    {X > 0 andalso (10 div X) > 1, X =:= 0 orelse (10 div X) > 1}.

bad_logic(X) ->
    X andalso true.
",
    diff_test("t_ops", Src, [
        {arith, []}, {bits, []}, {cmp, []}, {logic, []}, {lists_op, []},
        {short_circuit, [0]}, {short_circuit, [2]}, {short_circuit, [20]},
        {bad_logic, [not_a_bool]}
    ]).

%% ===================================================================
%% 4. Pattern Matching
%% ===================================================================
test_patterns() ->
    Src = "
-module(__MOD__).
-export([match_all/1, prefix_pat/1, alias_pat/1, bound_pat/2, bad_match/1, outer_pat/1, applied/4]).

match_all({X, X}) -> {same, X};
match_all({X, Y}) -> {diff, X, Y};
match_all([H | T]) -> {list, H, T};
match_all([]) -> empty;
match_all(-1) -> neg_one;
match_all(1 + 2) -> three;
match_all(Other) -> {other, Other}.

prefix_pat(\"http://\" ++ Rest) -> {http, Rest};
prefix_pat(\"https://\" ++ Rest) -> {https, Rest};
prefix_pat(Other) -> {plain, Other}.

alias_pat({A, _} = Whole) -> {A, Whole};
alias_pat([H | _] = All) -> {H, All}.

bound_pat(X, Y) ->
    case Y of
        {X, Z} -> {matched, Z};
        _ -> nomatch
    end.

bad_match(X) ->
    {ok, V} = X,
    V.

applied(M, F, A, B) ->
    T = [B],
    Caught = fun(G) -> try G() catch C:R -> {C, R} end end,
    [apply(M, F, [A, B]), Caught(fun() -> erlang:apply(M, F, [A | T]) end), Caught(fun() -> apply(M, F, []) end), Caught(fun() -> erlang:apply(lists, F, [A | 1]) end), apply(fun(X) -> X end, [A]),
     erlang:apply(erlang, '-', [B, 1]), apply(erlang, self, []) =:= self()].

%% The last clause inside needs Form, which the tests of the first clause also read.
outer_pat({ok, {attribute, _, mode, native}}) -> native;
outer_pat(Parsed) ->
    case Parsed of
        {ok, Form} ->
            case Form of
                {attribute, _, record, _} -> {record, Form};
                _ -> {form, Form}
            end;
        {eof, L} -> L
    end.
",
    diff_test("t_pat", Src, [
        {match_all, [{5, 5}]}, {match_all, [{5, 6}]}, {match_all, [[1, 2, 3]]},
        {match_all, [[]]}, {match_all, [-1]}, {match_all, [3]}, {match_all, [foo]},
        {prefix_pat, ["http://a.b"]}, {prefix_pat, ["https://x.y"]}, {prefix_pat, ["ftp://z"]},
        {alias_pat, [{10, 20}]}, {alias_pat, [[1, 2]]},
        {bound_pat, [7, {7, ok}]}, {bound_pat, [7, {8, ok}]},
        {applied, [erlang, '+', 1, 2]}, {applied, [1, '+', 1, 2]}, {applied, [erlang, "f", 1, 2]}, {bad_match, [{ok, 123}]}, {bad_match, [{err, 123}]},
        {outer_pat, [{ok, {function, 1, main}}]}, {outer_pat, [{ok, {attribute, 1, export, []}}]},
        {outer_pat, [{ok, {attribute, 1, record, r}}]}, {outer_pat, [{ok, {attribute, 1, mode, native}}]}, {outer_pat, [{eof, 9}]}
    ]).

%% ===================================================================
%% 5. Guards & OTP 29 BIFs (is_integer/3, failing guards, etc.)
%% ===================================================================
test_guards() ->
    Src = "
-module(__MOD__).
-export([classify/1, range_check/1, guard_fail_safe/1, guard_bifs/1, guard_or_and/2]).

classify(X) when is_integer(X), X > 0 -> pos_int;
classify(X) when is_integer(X) -> nonpos_int;
classify(X) when is_float(X) -> flt;
classify(X) when is_boolean(X) -> bool;
classify(X) when is_atom(X) -> atm;
classify(X) when is_binary(X) -> bin;
classify(X) when is_bitstring(X) -> bits;
classify(X) when is_map(X) -> map;
classify(X) when is_tuple(X), tuple_size(X) =:= 2 -> pair;
classify(X) when is_tuple(X) -> tup;
classify(X) when is_list(X), length(X) > 2 -> long_list;
classify(X) when is_list(X) -> short_list;
classify(X) when is_function(X, 1) -> fun1;
classify(X) when is_function(X) -> fun_other;
classify(_) -> other.

%% OTP 29 is_integer/3 guard BIF!
range_check(X) when is_integer(X, 10, 20) -> in_range;
range_check(X) when is_integer(X) -> out_of_range;
range_check(_) -> not_int.

%% Failing guard expressions must NOT crash, just fail the guard
guard_fail_safe(X) when (10 div X) > 2 -> div_ok;
guard_fail_safe(X) when hd(X) =:= a -> hd_a;
guard_fail_safe(X) when element(3, X) =:= z -> elem3_z;
guard_fail_safe(X) when map_get(k, X) =:= v -> map_kv;
guard_fail_safe(_) -> fallback.

guard_bifs(X) when is_map(X), is_map_key(a, X), map_size(X) >= 1 ->
    {map_hit, map_get(a, X)};
guard_bifs(X) when is_binary(X), byte_size(X) >= 3, binary_part(X, 0, 2) =:= <<\"ab\">> ->
    bin_prefix;
guard_bifs(X) when is_number(X), abs(X) < 10, min(X, 5) =:= X ->
    small_num;
guard_bifs(_) -> none.

guard_or_and(A, B) when (A > 0 andalso B > 0); (A < 0 andalso B < 0) -> same_sign;
guard_or_and(A, B) when A =:= 0 orelse B =:= 0 -> has_zero;
guard_or_and(_, _) -> opp_sign.
",
    diff_test("t_guard", Src, [
        {classify, [5]}, {classify, [0]}, {classify, [1.5]}, {classify, [true]},
        {classify, [hello]}, {classify, [<<"hi">>]}, {classify, [<<1:3>>]},
        {classify, [#{a => 1}]}, {classify, [{1, 2}]}, {classify, [{1, 2, 3}]},
        {classify, [[1, 2, 3]]}, {classify, [[1]]},
        {classify, [fun(X) -> X end]}, {classify, [fun() -> ok end]},
        {range_check, [10]}, {range_check, [15]}, {range_check, [20]},
        {range_check, [9]}, {range_check, [21]}, {range_check, [15.0]}, {range_check, [foo]},
        {guard_fail_safe, [0]}, {guard_fail_safe, [2]}, {guard_fail_safe, [[]]},
        {guard_fail_safe, [[a, b]]}, {guard_fail_safe, [{1, 2}]},
        {guard_fail_safe, [{1, 2, z}]}, {guard_fail_safe, [#{k => v}]}, {guard_fail_safe, [#{}]},
        {guard_bifs, [#{a => 7}]}, {guard_bifs, [<<"abcdef">>]},
        {guard_bifs, [-3]}, {guard_bifs, [99]},
        {guard_or_and, [1, 2]}, {guard_or_and, [-1, -2]}, {guard_or_and, [0, 5]}, {guard_or_and, [1, -1]}
    ]).

%% ===================================================================
%% 6. Control Flow, Variable Export, Tail Call Optimization
%% ===================================================================
test_control_flow() ->
    Src = "
-module(__MOD__).
-export([if_test/1, case_export/1, if_export/1, tco_sum/1, fail_case/1, fail_if/1, fail_fn/1]).

if_test(X) ->
    if
        X < 0 -> neg;
        X =:= 0 -> zero;
        true -> pos
    end.

case_export(X) ->
    R = case X of
        {a, V} -> Tag = alpha, V + 1;
        {b, V} -> Tag = beta, V * 2
    end,
    {Tag, R}.

if_export(X) ->
    if
        X > 10 -> Label = big, Val = X - 10;
        true -> Label = small, Val = X + 10
    end,
    {Label, Val}.

tco_sum(N) -> tco_sum(N, 0).
tco_sum(0, Acc) -> Acc;
tco_sum(N, Acc) -> tco_sum(N - 1, Acc + N).

fail_case(X) ->
    case X of
        only_this -> ok
    end.

fail_if(X) ->
    if X > 10 -> ok end.

fail_fn(only_ok) -> ok.
",
    diff_test("t_ctrl", Src, [
        {if_test, [-5]}, {if_test, [0]}, {if_test, [5]},
        {case_export, [{a, 10}]}, {case_export, [{b, 10}]},
        {if_export, [15]}, {if_export, [3]},
        {tco_sum, [100000]},
        {fail_case, [nope]}, {fail_if, [1]}, {fail_fn, [bad]}
    ]).

%% ===================================================================
%% 7. Exceptions: try/of/catch/after, stacktraces, legacy catch
%% ===================================================================
test_exceptions() ->
    Src = "
-module(__MOD__).
-export([try_basic/1, try_of/1, try_after_ok/0, try_after_err/0, try_stack/0, old_catch/1]).

try_basic(F) ->
    try F()
    catch
        throw:T -> {thrown, T};
        error:E -> {errored, E};
        exit:X -> {exited, X}
    end.

try_of(X) ->
    try X + 1 of
        2 -> two;
        N when N > 10 -> big
    catch
        error:badarith -> bad_math
    end.

try_after_ok() ->
    put(after_flag, init),
    R = try
        42
    after
        put(after_flag, ran)
    end,
    {R, erase(after_flag)}.

try_after_err() ->
    put(after_flag2, init),
    R = try
        try
            error(boom)
        after
            put(after_flag2, ran_on_err)
        end
    catch
        error:boom -> caught_boom
    end,
    {R, erase(after_flag2)}.

try_stack() ->
    try
        error(my_err)
    catch
        error:my_err:Stack ->
            is_list(Stack) andalso length(Stack) > 0
    end.

old_catch(1) -> catch (10 + 5);
old_catch(2) -> catch throw(hello);
old_catch(3) -> catch exit(bye);
old_catch(4) ->
    case catch (1 div 0) of
        {'EXIT', {badarith, _}} -> badarith_exit;
        Other -> Other
    end.
",
    diff_test("t_exc", Src, [
        {try_basic, [fun() -> ok end]},
        {try_basic, [fun() -> throw(abc) end]},
        {try_basic, [fun() -> error(oops) end]},
        {try_basic, [fun() -> exit(quit) end]},
        {try_of, [1]}, {try_of, [20]}, {try_of, [5]}, {try_of, [atom]},
        {try_after_ok, []}, {try_after_err, []}, {try_stack, []},
        {old_catch, [1]}, {old_catch, [2]}, {old_catch, [3]}, {old_catch, [4]}
    ]) + bad_stacktrace_pattern().

bad_stacktrace_pattern() ->
    Bad = "-module(t_bad_st).\n-export([f/0]).\nf() -> try 1 catch C:R:[H|_] -> H end.\n",
    {error, _} = kylix_beam:compile_string(Bad, "t_bad_st.erl", [binary]),
    Ok = "-module(t_ok_st).\n-export([f/0]).\nf() -> try 1 catch _:_:_ -> ok end.\n",
    {ok, t_ok_st, _} = kylix_beam:compile_string(Ok, "t_ok_st.erl", [binary]),
    2.

%% ===================================================================
%% 8. Processes, Send, Selective Receive, Timeouts
%% ===================================================================
test_processes() ->
    Src = "
-module(__MOD__).
-export([selective/0, timeout_zero/0, ping_pong/0, recv_export/0]).

selective() ->
    self() ! {second, 2},
    self() ! {first, 1},
    A = receive {first, V1} -> V1 end,
    B = receive {second, V2} -> V2 end,
    {A, B}.

timeout_zero() ->
    receive
        never_sent_tag -> impossible
    after 0 -> timed_out
    end.

ping_pong() ->
    Me = self(),
    Pid = spawn(fun() ->
        receive
            {ping, From, N} -> From ! {pong, N * 2}
        end
    end),
    Pid ! {ping, Me, 21},
    receive
        {pong, Res} -> Res
    after 1000 -> fail
    end.

recv_export() ->
    self() ! {val, 77},
    receive
        {val, X} -> Tag = got
    after 100 ->
        X = 0, Tag = none
    end,
    {Tag, X}.
",
    diff_test("t_proc", Src, [
        {selective, []}, {timeout_zero, []}, {ping_pong, []}, {recv_export, []}
    ]).

%% ===================================================================
%% 9. Funs, Closures, Named Funs, OTP 29 Left-Associative f(X)(Y)
%% ===================================================================
test_funs() ->
    Src = "
-module(__MOD__).
-export([closure/1, named_fun/1, fun_refs/0, chained_otp29/0, dyn_mfa/3,
         fun_names_a/0, fun_names_b/0, fun_names_lc/0, fun_names_nested/0, fun_names_named/0]).

add_one(X) -> X + 1.

closure(Base) ->
    F = fun(X) ->
        G = fun(Y) -> Base + X + Y end,
        G(10)
    end,
    F(5).

named_fun(N) ->
    Fact = fun F(0) -> 1;
               F(K) -> K * F(K - 1)
           end,
    Fact(N).

fun_refs() ->
    F1 = fun add_one/1,
    F2 = fun lists:reverse/1,
    M = lists, Fn = seq, A = 2,
    F3 = fun M:Fn/A,
    {F1(41), F2([1, 2, 3]), F3(1, 4)}.

%% OTP 29 left-associative function application: f(X)(Y)(Z)
curry(A) ->
    fun(B) ->
        fun(C) -> {A, B, C, A + B + C} end
    end.

chained_otp29() ->
    curry(10)(20)(30).

dyn_mfa(M, F, X) ->
    M:F(X).

fun_names_a() ->
    F1 = fun() -> 1 end,
    F2 = fun() -> 2 end,
    {erlang:fun_info(F1, name), erlang:fun_info(F2, name)}.

fun_names_b() ->
    F = fun() -> 3 end,
    erlang:fun_info(F, name).

fun_names_lc() ->
    L = [fun() -> X end || X <- [1]],
    [erlang:fun_info(F, name) || F <- L].

fun_names_nested() ->
    F = fun() -> G = fun() -> 1 end, G end,
    {erlang:fun_info(F, name), erlang:fun_info(F(), name)}.

fun_names_named() ->
    F = fun Out() -> G = fun In(_) -> H = fun() -> In end, H end, {G, Out} end,
    {G, F} = F(),
    I = fun Out() -> Out end,
    [erlang:fun_info(X, name) || X <- [F, G, G(1), I]].
",
    diff_test("t_fun", Src, [
        {closure, [100]}, {named_fun, [6]}, {fun_refs, []},
        {chained_otp29, []}, {dyn_mfa, [lists, reverse, [a, b, c]]},
        {fun_names_a, []}, {fun_names_b, []}, {fun_names_lc, []}, {fun_names_nested, []}, {fun_names_named, []}
    ]).

%% ===================================================================
%% 10. Maps
%% ===================================================================
test_maps() ->
    Src = "
-module(__MOD__).
-export([build/2, update/2, match_map/2, bad_map/1, bad_key/1]).

build(K, V) ->
    M1 = #{a => 1, b => 2, a => 99},
    M2 = #{K => V, {k, 1} => [1, 2]},
    {M1, M2}.

update(M, K) ->
    M1 = M#{new_k => 10},
    M2 = M1#{K := 20},
    M2.

match_map(M, K) ->
    case M of
        #{K := V, a := A} -> {found, A, V};
        #{} -> empty_or_other;
        _ -> not_map
    end.

bad_map(X) -> X#{a => 1}.
bad_key(M) -> M#{missing := 1}.
",
    diff_test("t_map", Src, [
        {build, [x, 42]},
        {update, [#{a => 1}, a]},
        {match_map, [#{a => 1, b => 2}, b]},
        {match_map, [#{a => 1}, c]},
        {match_map, [not_a_map, a]},
        {bad_map, [123]},
        {bad_key, [#{a => 1}]}
    ]).

%% ===================================================================
%% 11. Binaries and Bitstrings
%% ===================================================================
test_binaries() ->
    Src = "
-module(__MOD__).
-export([make_bin/2, parse_bin/1, bit_level/0, utf_ops/0, dyn_len/1, float_bin/1, split_backtrack/1]).

make_bin(A, B) ->
    <<A:8, A:16/little, -5:8/signed, B/binary, \"ok\">>.

parse_bin(<<Tag:8, Val:16/little, S:8/signed, Rest/binary>>) ->
    {Tag, Val, S, Rest};
parse_bin(<<\"HDR\", N:8, Tail/binary>>) ->
    {hdr, N, Tail};
parse_bin(_) -> nomatch.

bit_level() ->
    B = <<3:3, 5:5, 1:1, 0:2>>,
    <<X:3, Y:5, Tail/bitstring>> = B,
    {bit_size(B), X, Y, Tail}.

utf_ops() ->
    B = <<\"olá\"/utf8, 16#1F600/utf8>>,
    <<C1/utf8, C2/utf8, C3/utf8, C4/utf8>> = B,
    {B, [C1, C2, C3, C4]}.

dyn_len(<<Len:8, Data:Len/binary, Rest/binary>>) ->
    {Len, Data, Rest};
dyn_len(_) -> bad.

float_bin(F) ->
    B = <<F:64/float, F:32/little-float>>,
    <<F1:64/float, F2:32/little-float>> = B,
    {F1, round(F2 * 100)}.

split_backtrack(Bin) ->
    Records = fun Records(<<N, R:N/binary, Rest/binary>>) ->
                      {L, Left} = Records(Rest),
                      {[R | L], Left};
                  Records(Left) ->
                      {[], Left}
              end,
    Records(Bin).
",
    diff_test("t_bin", Src, [
        {make_bin, [16#AB, <<"xy">>]},
        {parse_bin, [<<1, 2, 1, 255, "rest">>]},
        {parse_bin, [<<"HDR", 9, "abc">>]},
        {parse_bin, [<<1>>]},
        {bit_level, []},
        {utf_ops, []},
        {dyn_len, [<<3, "abc", "def">>]},
        {dyn_len, [<<10, "short">>]},
        {float_bin, [3.25]},
        {split_backtrack, [<<2, "ab", 3, "c">>]},
        {split_backtrack, [<<5, "hi">>]}
    ]).

%% ===================================================================
%% 12. Traditional Records
%% ===================================================================
test_trad_records() ->
    Src = "
-module(__MOD__).
-record(person, {name = \"anon\", age = 0, tag}).
-export([basic/0, update/1, pat/1, guard_rec/1, bad_rec/1, info/0]).

basic() ->
    P1 = #person{},
    P2 = #person{name = \"Ada\", age = 36},
    P3 = #person{age = 10, _ = x},
    {P1, P2, P3, P2#person.name, #person.age}.

update(P) ->
    P#person{age = P#person.age + 1, tag = updated}.

pat(#person{name = N, age = A}) when A >= 18 -> {adult, N};
pat(#person{name = N}) -> {minor, N};
pat(_) -> not_person.

guard_rec(P) when is_record(P, person), P#person.age > 20 -> over20;
guard_rec(P) when is_record(P, person) -> under20;
guard_rec(_) -> other.

bad_rec(X) -> X#person.name.

info() -> {record_info(size, person), record_info(fields, person)}.
",
    diff_test("t_rec", Src, [
        {basic, []},
        {update, [{person, "Bob", 20, undefined}]},
        {pat, [{person, "Ada", 36, ok}]},
        {pat, [{person, "Kid", 10, ok}]},
        {pat, [{other, 1, 2, 3}]},
        {guard_rec, [{person, "A", 25, ok}]},
        {guard_rec, [{person, "B", 15, ok}]},
        {guard_rec, [not_rec]},
        {bad_rec, [{wrong, 1, 2, 3}]},
        {info, []}
    ]).

%% ===================================================================
%% 13. OTP 29 Native Records (EEP-79)
%% ===================================================================
test_native_records() ->
    Src = "
-module(__MOD__).
-record #pt{x = 0, y = 0}.
-export_record([pt]).
-export([ops/1, match_pt/1, guard_pt/1, is_tup/0]).

ops(V) ->
    P1 = #pt{x = V},
    P2 = P1#pt{y = V * 2},
    #pt{x = X, y = Y} = P2,
    #_{x = X2} = P2,
    {X, Y, X2, P2#pt.x, P2#pt.y}.

match_pt(#pt{x = 0, y = Y}) -> {on_y, Y};
match_pt(#pt{x = X, y = Y}) -> {pt, X, Y};
match_pt(_) -> other.

guard_pt(P) when is_record(P, pt), P#pt.x > 0 -> pos_pt;
guard_pt(P) when is_record(P, pt) -> other_pt;
guard_pt(_) -> not_pt.

is_tup() ->
    P = #pt{x = 1, y = 2},
    {is_tuple(P), is_record(P, pt)}.
",
    diff_test("t_nrec", Src, [
        {ops, [7]},
        {match_pt, [{not_native, 0, 1}]},
        {is_tup, []},
        {guard_pt, [42]}
    ]) + begin
        %% Also test passing an actual native record between functions inside each module
        Src2 = "
-module(__MOD__).
-record #pt{x = 0, y = 0}.
-export([run_all/0]).
run_all() ->
    P0 = #pt{y = 5},
    P1 = #pt{x = 3, y = 4},
    P2 = #pt{x = -2, y = 1},
    {match_pt(P0), match_pt(P1), guard_pt(P1), guard_pt(P2), guard_pt({pt, 3, 4})}.
match_pt(#pt{x = 0, y = Y}) -> {on_y, Y};
match_pt(#pt{x = X, y = Y}) -> {pt, X, Y}.
guard_pt(P) when P#pt.x > 0 -> pos;
guard_pt(P) when is_record(P, pt) -> nonpos;
guard_pt(_) -> not_pt.
",
        diff_test("t_nrec2", Src2, [{run_all, []}])
    end.

%% ===================================================================
%% 14. Comprehensions (List, Map, Binary, Multi-Valued EEP-78, Strict, Zip, Assign)
%% ===================================================================
test_comprehensions() ->
    Src = "
-module(__MOD__).
-feature(compr_assign, enable).
-export([basic_lc/1, multi_eep78/1, assign_otp29/1, strict_lc/1, zip_lc/2,
         map_comp/1, bin_comp/1, bad_filt/0, bad_expr_filt/0]).

basic_lc(L) ->
    [{X, Y} || X <- L, X > 0, Y <- [a, b]].

%% OTP 29 EEP-78 multi-valued comprehensions!
multi_eep78(L) ->
    {[-I, I || I <- L],
     #{I => I * 10, -I => -I * 10 || I <- L}}.

%% OTP 29 compr_assign (P = E inside qualifier)
assign_otp29(L) ->
    [S || X <- L, S = X * X, S > 5].

%% OTP 28 strict generator (<:-)
strict_lc(L) ->
    [X || {ok, X} <:- L].

%% OTP 28 zip generator (&&)
zip_lc(A, B) ->
    [{X, Y} || X <- A && Y <- B].

map_comp(M) ->
    {lists:sort([{K, V} || K := V <- M]),
     #{K => V * 2 || K := V <- M, V > 1}}.

bin_comp(Bin) ->
    {<< <<(X + 1):8>> || <<X:8>> <= Bin >>,
     [X || <<X:8>> <= Bin, X rem 2 =:= 0]}.

bad_filt() ->
    [X || X <- [1, 2], not_bool].

ret_atom(_) -> not_bool.
bad_expr_filt() ->
    [X || X <- [1, 2], ret_atom(X)].
",
    diff_test("t_comp", Src, [
        {basic_lc, [[-1, 0, 1, 2]]},
        {multi_eep78, [[1, 2, 3]]},
        {assign_otp29, [[1, 2, 3, 4]]},
        {strict_lc, [[{ok, 1}, {ok, 2}]]},
        {strict_lc, [[{ok, 1}, {err, 2}]]},
        {zip_lc, [[1, 2, 3], [a, b, c]]},
        {zip_lc, [[1, 2], [a]]},
        {map_comp, [#{a => 1, b => 2, c => 3}]},
        {bin_comp, [<<1, 2, 3, 4>>]},
        {bad_filt, []},
        {bad_expr_filt, []}
    ]).

%% ===================================================================
%% 15. Maybe ... Else ... End
%% ===================================================================
test_maybe() ->
    Src = "
-module(__MOD__).
-export([m_plain/2, m_else/2, m_else_fail/1]).

m_plain(A, B) ->
    maybe
        {ok, X} ?= A,
        {ok, Y} ?= B,
        {sum, X + Y}
    end.

m_else(A, B) ->
    maybe
        {ok, X} ?= A,
        {ok, Y} ?= B,
        X + Y
    else
        {error, R} -> {failed, R};
        _ -> unknown_err
    end.

m_else_fail(A) ->
    maybe
        {ok, X} ?= A,
        X
    else
        {error, R} -> R
    end.
",
    diff_test("t_maybe", Src, [
        {m_plain, [{ok, 3}, {ok, 4}]},
        {m_plain, [{error, e1}, {ok, 4}]},
        {m_plain, [{ok, 3}, bad]},
        {m_else, [{ok, 3}, {ok, 4}]},
        {m_else, [{error, nope}, {ok, 4}]},
        {m_else, [{ok, 3}, weird]},
        {m_else_fail, [unhandled]}
    ]).

%% ===================================================================
%% 16. Ecosystem & Metadata (module_info, -import, export_all, -vsn, -on_load, beam_lib)
%% ===================================================================
test_ecosystem() ->
    Src = "
-module(__MOD__).
-import(lists, [reverse/1, sort/1]).
-compile([export_all, tuple_calls]).
-vsn(\"1.2.3\").
-custom_attr({hello, 29}).

use_imports(L) -> {reverse(L), sort(L)}.
plus(X, {_, Y}) -> X + Y;
plus(X, Y) -> [X, Y].
sum(X, Y, {_, Z}) -> {X, Y, Z}.
on_tuple(F, A) ->
    M = {__MOD__, 5},
    try {M:F(A), M:F(begin B = A, B + 1 end), M:sum(A, 7), __MOD__:F(A, 2), (element(1, M)):F(A, 3)} catch C:R -> {C, R} end.
check_info() ->
    Mod = __MOD__:module_info(module),
    Attrs = __MOD__:module_info(attributes),
    Exps = lists:sort(__MOD__:module_info(exports)),
    {is_atom(Mod), lists:keyfind(vsn, 1, Attrs), lists:keyfind(custom_attr, 1, Attrs),
     lists:member({use_imports, 1}, Exps)}.
is_local(N) -> N > 1.
check_functions() ->
    Local = [N || N <- [1, 2], is_local(N)],
    All = __MOD__:module_info(functions),
    {Local, lists:all(fun(F) -> lists:member(F, All) end, [{is_local, 1}, {sum, 3}, {module_info, 1}]),
     __MOD__:module_info(nifs), __MOD__:module_info(exports) -- All, try __MOD__:module_info(none) catch C:R -> {C, R} end}.
",
    N = diff_test("t_eco", Src, [{use_imports, [[3, 1, 2]]}, {check_info, []}, {check_functions, []}, {on_tuple, [plus, 1]}, {on_tuple, [none, 1]}]),
    %% Also verify beam_lib:chunks works cleanly on Kylix-generated .beam
    {ok, {kylix_beam, Chunks}} = beam_lib:chunks("build/stage2/kylix_beam.beam", [atoms, exports, imports, attributes]),
    true = length(Chunks) =:= 4,
    N + 1.

%% ===================================================================
%% What the compiler does without a fun, a list or a copy
%% ===================================================================
%% What a generator does with what does not match, by itself and with others (&&).
test_skips() ->
    diff_test("t_skips", """
-module(__MOD__).
-compile([nowarn_shadow_vars, nowarn_unused_vars]).
-export([r/0]).
t(F) -> try F() catch C:E -> {C, E} end.
r() -> B = id(<<1,2,3,1,4,5>>), L = id([a,b,c]), M = id(#{x => 1, y => 2}), S = id(8), One = id(1),
 [
 {1, t(fun() -> [X || <<1:8, X:8>> <= B] end)},
 {2, t(fun() -> [X || <<X:8, 1:8>> <= B] end)},
 {3, t(fun() -> [X || <<1:8, X:8, _:8>> <= B] end)},
 {4, t(fun() -> [X || <<1:8, X:S>> <= B] end)},
 {5, t(fun() -> [X || <<N:8, X:N/binary>> <= B] end)},
 {6, t(fun() -> [X || <<2:4, X:4>> <= B] end)},
 {7, t(fun() -> [X || <<1:8, X:8>> <:= B] end)},
 {8, t(fun() -> [X || <<X:16>> <:= B] end)},
 {9, t(fun() -> [X || <<X:32>> <:= B] end)},
 {10, t(fun() -> [X || <<X:32>> <= B] end)},
 {11, t(fun() -> [X || <<One:8, X:8>> <= B] end)},
 {12, t(fun() -> [X || <<N:8, N:8, X:8>> <= <<1,1,2,3,4,5,6,6,7>>] end)},
 {13, t(fun() -> [X || <<X:32/float>> <= <<1.0:32/float, 16#7FC00000:32, 2.0:32/float>>] end)},
 {14, t(fun() -> [X || <<X/utf8>> <= <<"ab", 255, "c">>] end)},
 {15, t(fun() -> << <<X>> || <<1:8, X:8>> <= B >> end)},
 {16, t(fun() -> #{X => 1 || <<1:8, X:8>> <= B} end)},
 {17, t(fun() -> [X || <<X:8, "z">> <= <<"azbzcycz">>] end)},
 {18, t(fun() -> [X || <<X:2/binary, 3:8>> <= <<1,2,3,1,2,4,5,6,3>>] end)},
 {20, t(fun() -> [X || <<N:8, 9:N, X:8>> <= <<8,9,1,8,8,2,8,9,3>>] end)},
 {31, t(fun() -> [{X, Y} || <<X:16>> <= B && Y <- L] end)},
 {32, t(fun() -> [{X, Y} || <<1:8, X:8>> <= B && Y <- L] end)},
 {33, t(fun() -> [{X, Y} || <<X:16>> <= B && Y <- [a, b]] end)},
 {34, t(fun() -> [{X, Y} || <<X:16>> <= B && Y <- [a, b, c, d]] end)},
 {35, t(fun() -> [{X, Y} || <<X:16>> <= B && b = Y <- L] end)},
 {36, t(fun() -> [{X, Y} || <<X:32>> <= B && Y <- [a]] end)},
 {37, t(fun() -> [{X, Y} || <<X:32>> <= B && Y <- [a, b]] end)},
 {38, t(fun() -> [{X, Y} || <<X:16>> <:= B && Y <- L] end)},
 {39, t(fun() -> [{X, Y} || <<1:8, X:8>> <:= B && Y <- L] end)},
 {40, t(fun() -> [{X, Y} || <<X:16>> <= B && b = Y <:- L] end)},
 {41, t(fun() -> [{X, Y} || <<X:16>> <= B && <<Y:8>> <= <<1,2,3>>] end)},
 {42, t(fun() -> [{X, Y} || <<X:16>> <= B && <<1:4, Y:4>> <= <<16#11,2,16#13>>] end)},
 {43, t(fun() -> [{X, Y, K} || <<X:24>> <= B && Y := K <- M] end)},
 {44, t(fun() -> [{X, Y, K} || <<X:24>> <= B && Y := 2 = K <- M] end)},
 {45, t(fun() -> [{X, Y, K} || <<X:24>> <= B && Y := 2 = K <:- M] end)},
 {46, t(fun() -> [{X, Y} || <<X:32>> <:= B && Y <- [a]] end)},
 {47, t(fun() -> << <<X, Y>> || <<X:8>> <= B && Y <- lists:seq(1, 6) >> end)},
 {48, t(fun() -> [{X, Y} || <<X:16>> <= B && Y <- L, X > 300] end)},
 {49, t(fun() -> [{X, Y} || X <- [1,2] && Y <- [1,2,3]] end)},
 {50, t(fun() -> [{X, Y} || X <- a && Y <- [1]] end)},
 {51, t(fun() -> [{X, Y} || <<X:8>> <= a && Y <- [1]] end)},
 {52, t(fun() -> [X || <<X:8>> <= a] end)},
 {53, t(fun() -> [{X, Y} || <<X:16>> <= <<1,2>> && Y <- [1|2]] end)},
 {54, t(fun() -> [{X, Y} || <<X:16>> <= <<1,2,3>> && Y <:- [1]] end)},
 {55, t(fun() -> [{X, Y} || <<X:16>> <= <<1,2,3>> && Y <:- [1,2]] end)},
 {56, t(fun() -> [{X, Y} || {a, X} <- [{a,1},{b,2},{a,3}] && Y <:- [1,2,3]] end)},
 {57, t(fun() -> [{X, Y} || {a, X} <:- [{a,1},{b,2},{a,3}] && Y <- [1,2,3]] end)},
 {58, t(fun() -> [{X, Y} || <<X:16>> <= <<1>> && <<Y:16>> <= <<1,2>>] end)},
 {59, t(fun() -> [{X, Y} || <<X:8>> <= a && Y <- []] end)},
 {60, t(fun() -> [{X, Y} || <<X:16>> <= <<1>> && <<Y:16>> <= <<2>>] end)},
 {61, t(fun() -> [{X, Y} || X := Y <- a && _ <- [1]] end)},
 {62, t(fun() -> [{X, Y} || {X, 1} := Y <- maps:iterator(#{{a,1} => 1, {b,2} => 2}, ordered) && _ <- [1,2]] end)},
 {63, t(fun() -> [{X, Y} || X := Y <- M && _ <- [1]] end)},
 {64, t(fun() -> [{X, Y} || X := Y <- M && _ <- [1,2,3]] end)},
 {65, t(fun() -> [{X, Y} || {a, X} <- [{b,1},{a,2}] && {a, Y} <:- [{a,1},{b,1}]] end)},
 {66, t(fun() -> [{X, Y} || {a, X} <- [{b,1},{a,2}] && {a, Y} <:- [{b,1},{a,1}]] end)},
 {67, t(fun() -> [{X, Y} || <<1:8, X:8>> <= <<3>> && Y <- []] end)},
 {68, t(fun() -> [{X, Y, Z} || <<N:4, X:N>> <= <<4:4, 5:4, 8:4, 9, 0:4>> && Y <- [a, b, c] && <<Z:2/binary, "|">> <= <<"ab|cde|fg|">>] end)},
 {69, t(fun() -> [X || <<X:8>> <:= a] end)},
 {70, t(fun() -> [X || <<$a:16, $b:16, X:8>> <= <<"a":16,"c":16,1,"ab":16,2>>] end)},
 {71, t(fun() -> [X || <<"é"/utf8, X:8>> <= <<"éa"/utf8, "êb"/utf8, "éc"/utf8>>] end)},
 {74, t(fun() -> [X || <<-1:8/signed, X:8>> <= <<2,2,255,3>>] end)},
 {75, t(fun() -> [X || <<1.5:32/float, X:8>> <= <<2.0:32/float,2,1.5:32/float,3>>] end)},
 {76, t(fun() -> [X || <<X:8, _:8, X:8>> <= <<1,2,1,3,4,5,6,7,6>>] end)},
 {77, t(fun() -> [{X,Y} || <<X:8, 1:8>> <= B, Y <- [X]] end)}
 ].

id(X) -> X.

""", [{r, []}]).


test_known() ->
    %% A jump over more operations than a distance of 16 bits can say.
    Long = [{move, {integer, I}, {x, 1 + I rem 2}} || I <- lists:seq(1, 40000)],
    Asm = {t_far, [{f, 1}], [], #{}, [{function, f, 1, 2, [{label, 1}, {func_info, {atom, t_far}, {atom, f}, 1}, {label, 2}, {test, is_tuple, {f, 3}, [{x, 0}]}
        | Long] ++ [{move, {x, 2}, {x, 0}}, return, {label, 3}, {move, {atom, far}, {x, 0}}, return]}], 4},
    {ok, t_far, Far} = compile:forms(Asm, [from_asm, binary]),
    {module, t_far} = code:load_binary(t_far, "t_far", Far),
    [39999, far] = [apply(t_far, f, [X]) || X <- [{a}, b]],
    Src = """"
-module(__MOD__).
-export([funs/1, seqs/2, counts/1, bins/2, kept/1, rounds/1]).

catching(F) -> try F() catch C:R when is_atom(R) -> {C, R}; C:R -> {C, element(1, R)} end.

funs(X) ->
    F = fun(A) when A > X -> {big, A - X}; (A) -> {small, X - A} end,
    G = fun(A, {B, _}) -> A + B + X end,
    Up = fun Loop(0, Acc) -> Acc; Loop(N, Acc) -> Loop(N - 1, [N * X | Acc]) end,
    {F(1), F(100), G(1, {2, x}), Up(3, []), (fun(Y) -> Z = Y * X, Z + 1 end)(4), (fun() -> X end)(), is_function(F, 1), [F(Y) || Y <- [1, X, 9]],
     catching(fun() -> G(1, no) end), catching(fun() -> (fun(a) -> 1 end)(X) end), lists:map(F, [X])}.

seqs(A, B) ->
    {[I * 2 || I <- lists:seq(A, B)], [{I, J} || I <- lists:seq(A, B), I rem 2 =:= 0, J <- lists:seq(I, B)], length([I || I <- lists:seq(A, B), I > 2]),
     #{I => J || I <- lists:seq(A, B) && J <- lists:seq(A, B)}, << <<I>> || I <- lists:seq(A, B)>>,
     catching(fun() -> [I || I <- lists:seq(B + 2, A)] end), catching(fun() -> [I || I <- lists:seq(A, x)] end), [I || 3 = I <- lists:seq(A, B)]}.

counts(L) ->
    {length([X || X <- L, X > 1]), [X || X <- L, X > 1] =:= [], [] =/= [X || X <- L, X > 9], length([Y || X <- L, Y <- [X, X]]), lists:sum([X * 2 || X <- L]),
     catching(fun() -> length([X + 1 || X <- [a | L]]) end), catching(fun() -> [1 div X || X <- [0 | L]] =:= [] end), catching(fun() -> length([X || X <- L ++ b]) end)}.

bins(B, N) ->
    {<< <<(C + N)>> || <<C>> <= B>>, << <<C:3>> || <<C>> <= B>>, << <<C:5, 1:N>> || <<C>> <= B, C > $a>>, << (part(C)) || <<C>> <= B>>, << <<B/binary, C:1>> || <<C:2>> <= B>>,
     catching(fun() -> << (list_to_atom([C])) || <<C>> <= B>> end), << <<X/float>> || X <- [N, 1.5]>>, << <<C/utf8>> || C <- [N + 300, $a]>>}.
part(C) when C rem 2 =:= 0 -> <<C:1>>;
part(C) -> <<C, C:4>>.

%% A map that a called function saw is changed in place, and one that is in some other place is not.
kept(M) ->
    L = [M], V = found(n, M, 0), M1 = M#{n => V + 1}, W = maps:get(n, M1, 0), M2 = M1#{n => W + 1}, T = {M2, x}, M3 = M2#{n => found(n, M2, 0) + 1},
    {L, M, M1, M2, M3, T, turns(5, M3), M3, catching(fun() -> maps:get(n, L, 0) end)}.
found(K, M, D) -> case M of #{K := V} -> V; #{} -> D end.
turns(0, M) -> M;
turns(I, M) -> turns(I - 1, M#{n => maps:get(n, M, 0) + 1, {k, I} => found(<<"a key that is long">>, M, 0), <<"a key that is long">> => I}).

rounds(X) -> {catching(fun() -> abs(X) end), catching(fun() -> round(X) end), catching(fun() -> trunc(X) end), catching(fun() -> ceil(X) end), catching(fun() -> floor(X) end), catching(fun() -> float(X) end),
    if abs(X) > 2 -> big; true -> small end}.
"""",
    diff_test("t_known", Src, [{funs, [5]}, {funs, [0.5]}, {seqs, [1, 5]}, {seqs, [3, 2]}, {seqs, [-2, 1]}, {counts, [[1, 2, 3]]}, {counts, [[]]}, {bins, [<<"abcd">>, 3]}, {bins, [<<>>, 1]},
        {kept, [#{n => 1}]}, {kept, [#{}]}, {kept, [maps:from_list([{I, I} || I <- lists:seq(1, 100)])]}] ++
        [{rounds, [X]} || X <- [1, -3, 0, 2.5, -2.5, 0.49999999999999994, -0.0, 1.0e300, -(1 bsl 59), -(1 bsl 63), 1 bsl 80, a, 9007199254740993.0]]).

%% ===================================================================
%% 17. Dogfooding Real OTP 29 Stdlib Modules!
%% ===================================================================
test_stdlib_dogfood() ->
    StdlibDir = code:lib_dir(stdlib),
    N1 = dogfood_stdlib_mod(StdlibDir, "queue", [
        {new, []},
        {from_list, [[1, 2, 3, 4]]},
        {to_list, [{[4, 3], [1, 2]}]},
        {len, [{[4, 3], [1, 2]}]},
        {reverse, [{[4, 3], [1, 2]}]},
        {in, [5, {[4, 3], [1, 2]}]},
        {out, [{[4, 3], [1, 2]}]},
        {split, [2, {[4, 3], [1, 2]}]}
    ]),
    N2 = dogfood_stdlib_mod(StdlibDir, "orddict", [
        {new, []},
        {from_list, [[{b, 2}, {a, 1}, {c, 3}]]},
        {find, [b, [{a, 1}, {b, 2}, {c, 3}]]},
        {store, [d, 4, [{a, 1}, {b, 2}]]},
        {erase, [a, [{a, 1}, {b, 2}]]},
        {merge, [fun(_, V1, V2) -> V1 + V2 end, [{a, 1}, {b, 2}], [{b, 20}, {c, 30}]]}
    ]),
    N3 = dogfood_stdlib_mod(StdlibDir, "base64", [
        {encode, [<<"Hello, Kylix OTP 29!">>]},
        {decode, [<<"SGVsbG8sIEt5bGl4IE9UUCAyOSE=">>]},
        {encode_to_string, ["Erlang/OTP 29"]},
        {decode_to_string, ["RXJsYW5nL09UUCAyOQ=="]}
    ]),
    N4 = dogfood_stdlib_mod(StdlibDir, "proplists", [
        {get_value, [a, [{a, 1}, b, {c, 3}]]},
        {get_bool, [b, [{a, 1}, b]]},
        {get_keys, [[{a, 1}, b, {a, 2}]]},
        {delete, [a, [{a, 1}, b, {a, 2}]]},
        {compact, [[{a, true}, {b, 2}]]},
        {unfold, [[a, {b, 2}]]}
    ]),
    %% Also verify ALL modules in OTP 29 stdlib compile and pass BEAM loader validation!
    StdlibSrc = filename:join(StdlibDir, "src"),
    Files = lists:sort(filelib:wildcard(filename:join(StdlibSrc, "*.erl"))),
    IncDir = filename:join(StdlibDir, "include"),
    KernelInc = filename:join(code:lib_dir(kernel), "include"),
    Opts = [binary, {i, IncDir}, {i, KernelInc}],
    Validated = lists:foldl(fun(F, Acc) ->
        Base = filename:basename(F, ".erl"),
        {ok, RawBin} = file:read_file(F),
        Src0 = unicode:characters_to_list(RawBin),
        TestModStr = "kyl_s_" ++ Base,
        TestMod = list_to_atom(TestModStr),
        Src1 = lists:flatten(string:replace(Src0, "-module(" ++ Base ++ ").", "-module(" ++ TestModStr ++ ").")),
        {ok, TestMod, BeamBin} = kylix_beam:compile_string(Src1, F, Opts),
        case code:load_binary(TestMod, F, BeamBin) of
            {module, TestMod} ->
                code:purge(TestMod),
                code:delete(TestMod),
                Acc + 1;
            {error, on_load_failure} ->
                %% BEAM only executes on_load AFTER full bytecode validation succeeds (NIF library path differs when renamed)
                Acc + 1;
            {error, R} ->
                erlang:error({stdlib_load_failed, Base, R})
        end
    end, 0, Files),
    N1 + N2 + N3 + N4 + Validated.

dogfood_stdlib_mod(StdlibDir, ModStr, Calls) ->
    Path = filename:join([StdlibDir, "src", ModStr ++ ".erl"]),
    {ok, Bin} = file:read_file(Path),
    Src0 = unicode:characters_to_list(Bin),
    Src1 = string:replace(Src0, "-module(" ++ ModStr ++ ").", "-module(__MOD__)."),
    diff_test("t_stdlib_" ++ ModStr, Src1, Calls).
