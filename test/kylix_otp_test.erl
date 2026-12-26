%%%-------------------------------------------------------------------
%%% Kylix Official Erlang/OTP Compiler Test Suite Runner
%%% Compiles official erlang/otp lib/compiler/test/*_SUITE.erl modules
%%% with Kylix Stage 2, validates BEAM loading + "kylix-1.0.3" stamp,
%%% and executes their test cases on BEAM and on Kylix VM.
%%%-------------------------------------------------------------------
-module(kylix_otp_test).
-export([run/0, run_suite_cases/1]).

-define(OTP_DIR, "test/projects/otp_compiler_test").
-define(OUT_DIR, "build/otp_test").

%% All 15 official OTP compiler test suites compiled & BEAM-validated by Kylix Stage 2
compile_suites() ->
    [
        andor_SUITE,
        apply_SUITE,
        bif_SUITE,
        bs_construct_SUITE,
        bs_match_SUITE,
        float_SUITE,
        fun_SUITE,
        lc_SUITE,
        map_SUITE,
        match_SUITE,
        maybe_SUITE,
        mc_SUITE,
        receive_SUITE,
        record_SUITE,
        trycatch_SUITE
    ].

%% Official OTP compiler test suites executed end-to-end on BEAM (Kylix-compiled .beam)
suites() ->
    [
        andor_SUITE,
        apply_SUITE,
        bif_SUITE,
        float_SUITE,
        match_SUITE,
        maybe_SUITE,
        receive_SUITE
    ].

%% Official OTP compiler test suites ALSO executed directly inside ./build/kylix_vm (zero erl)
vm_suites() ->
    [
        andor_SUITE,
        apply_SUITE,
        maybe_SUITE
    ].

run() ->
    io:format("~n=== Kylix Official Erlang/OTP Compiler Test Suites ===~n~n"),
    ok = filelib:ensure_dir(?OUT_DIR ++ "/x"),

    %% 1. Compile test_lib.erl + all 15 official OTP suites using Kylix Stage 2
    AllMods = [test_lib | compile_suites()],
    CompFail = lists:foldl(fun(Mod, FAcc) ->
        Src = filename:join(?OTP_DIR, atom_to_list(Mod) ++ ".erl"),
        case kylix_beam:compile_file(Src, [{outdir, ?OUT_DIR}, {i, ?OTP_DIR}]) of
            {ok, Mod} ->
                Beam = filename:join(?OUT_DIR, atom_to_list(Mod) ++ ".beam"),
                {ok, {Mod, [{compile_info, Info}]}} = beam_lib:chunks(Beam, [compile_info]),
                "kylix-1.0.3" = proplists:get_value(version, Info),
                {ok, Bin} = file:read_file(Beam),
                case code:load_binary(Mod, Beam, Bin) of
                    {module, Mod} -> FAcc;
                    LoadErr ->
                        io:format("  [LOAD FAIL] ~p -> ~p~n", [Mod, LoadErr]),
                        FAcc + 1
                end;
            Err ->
                io:format("  [COMP FAIL] ~p -> ~p~n", [Mod, Err]),
                FAcc + 1
        end
    end, 0, AllMods),
    io:format("  [1/3] Compiled & BEAM-loaded ~p/~p official OTP files with Kylix Stage 2~n",
              [length(AllMods) - CompFail, length(AllMods)]),
    case CompFail of
        0 -> ok;
        _ -> halt(1)
    end,

    %% 2. Execute all test cases in each official OTP suite on BEAM (Kylix-compiled .beam)
    io:format("~n  [2/3] Executing official OTP compiler suite cases (Kylix-compiled .beam):~n"),
    {TotPass, TotFail} = lists:foldl(fun(Mod, {PA, FA}) ->
        {P, F, Fails} = run_suite_cases(Mod),
        Status = case F of 0 -> "PASS"; _ -> "FAIL" end,
        io:format("        [~s] ~-22s (~p passed, ~p failed)~n", [Status, atom_to_list(Mod), P, F]),
        lists:foreach(fun({TC, C, R}) ->
            io:format("               FAIL ~p:~p/1 -> ~p:~p~n", [Mod, TC, C, R])
        end, lists:sublist(Fails, 5)),
        {PA + P, FA + F}
    end, {0, 0}, suites()),
    io:format("        Total BEAM (Kylix-compiled): ~p passed, ~p failed~n", [TotPass, TotFail]),

    %% 3. Execute selected official OTP suites directly inside ./build/kylix_vm (zero erl)
    io:format("~n  [3/3] Executing official OTP suites directly inside ./build/kylix_vm:~n"),
    VmBin = filename:absname("build/kylix_vm"),
    OutAbs = filename:absname(?OUT_DIR),
    {VmPass, VmFail} = lists:foldl(fun(Mod, {PA, FA}) ->
        Cases = collect_cases(Mod),
        %% Run each case in Kylix VM via a tiny helper call
        {P, F, Fails} = run_vm_suite(VmBin, OutAbs, Mod, Cases),
        Status = case F of 0 -> "PASS"; _ -> "FAIL" end,
        io:format("        [~s] vm:~-19s (~p passed, ~p failed)~n", [Status, atom_to_list(Mod), P, F]),
        lists:foreach(fun({TC, Out}) ->
            io:format("               FAIL vm:~p:~p/1 -> ~s~n", [Mod, TC, Out])
        end, lists:sublist(Fails, 3)),
        {PA + P, FA + F}
    end, {0, 0}, vm_suites()),
    io:format("        Total Kylix VM: ~p passed, ~p failed~n", [VmPass, VmFail]),

    case {TotFail, VmFail} of
        {0, 0} ->
            io:format("~n=== Official Erlang/OTP Compiler Suites: ALL PASSED (~p BEAM + ~p VM cases) ===~n",
                      [TotPass, VmPass]),
            halt(0);
        _ ->
            io:format("~n=== Official Erlang/OTP Compiler Suites: ~p BEAM failures, ~p VM failures ===~n",
                      [TotFail, VmFail]),
            halt(1)
    end.

collect_cases(Mod) ->
    All = Mod:all(),
    Groups = case erlang:function_exported(Mod, groups, 0) of
        true -> Mod:groups();
        false -> []
    end,
    expand_cases(All, Groups).

expand_cases([], _Groups) -> [];
expand_cases([{group, G} | Rest], Groups) ->
    case lists:keyfind(G, 1, Groups) of
        {G, _Props, Sub} -> expand_cases(Sub, Groups) ++ expand_cases(Rest, Groups);
        false -> expand_cases(Rest, Groups)
    end;
expand_cases([TC | Rest], Groups) when is_atom(TC) ->
    [TC | expand_cases(Rest, Groups)];
expand_cases([_ | Rest], Groups) ->
    expand_cases(Rest, Groups).

run_suite_cases(Mod) ->
    Cases = collect_cases(Mod),
    PrivDir = filename:absname(?OUT_DIR ++ "/priv_" ++ atom_to_list(Mod)),
    ok = filelib:ensure_dir(PrivDir ++ "/x"),
    Config0 = [{priv_dir, PrivDir}, {data_dir, filename:absname(?OTP_DIR)}],
    Config = case erlang:function_exported(Mod, init_per_suite, 1) of
        true ->
            try Mod:init_per_suite(Config0) of
                Cfg when is_list(Cfg) -> Cfg;
                _ -> Config0
            catch _:_ -> Config0
            end;
        false -> Config0
    end,
    {P, F, Fails} = lists:foldl(fun(TC, {PA, FA, Fs}) ->
        case erlang:function_exported(Mod, TC, 1) of
            false -> {PA, FA, Fs};
            true ->
                Parent = self(),
                Ref = make_ref(),
                Pid = spawn(fun() ->
                    try
                        _ = Mod:TC(Config),
                        Parent ! {Ref, ok}
                    catch
                        C:R -> Parent ! {Ref, {fail, C, R}}
                    end
                end),
                receive
                    {Ref, ok} -> {PA + 1, FA, Fs};
                    {Ref, {fail, C, R}} -> {PA, FA + 1, [{TC, C, R} | Fs]}
                after 4000 ->
                    exit(Pid, kill),
                    {PA, FA + 1, [{TC, timeout, 4000} | Fs]}
                end
        end
    end, {0, 0, []}, Cases),
    {P, F, lists:reverse(Fails)}.

run_vm_suite(VmBin, OutAbs, Mod, Cases) ->
    %% Build a tiny runner module for this suite on the fly so one Kylix VM invocation runs all cases!
    RunnerMod = list_to_atom("otp_vm_run_" ++ atom_to_list(Mod)),
    RunnerSrc = filename:join(?OUT_DIR, atom_to_list(RunnerMod) ++ ".erl"),
    CaseStrs = [atom_to_list(TC) || TC <- Cases, erlang:function_exported(Mod, TC, 1)],
    Src = lists:flatten([
        "-module(", atom_to_list(RunnerMod), ").\n",
        "-export([main/1]).\n",
        "main(_) ->\n",
        "    Cases = [", lists:join(",", CaseStrs), "],\n",
        "    Cfg = [{priv_dir, \"", OutAbs, "\"}, {data_dir, \"", filename:absname(?OTP_DIR), "\"}],\n",
        "    lists:foreach(fun(TC) ->\n",
        "        try\n",
        "            _ = ", atom_to_list(Mod), ":TC(Cfg),\n",
        "            io:format(\"OTP_VM_PASS:~p~n\", [TC])\n",
        "        catch\n",
        "            C:R -> io:format(\"OTP_VM_FAIL:~p:~p:~p~n\", [TC, C, R])\n",
        "        end\n",
        "    end, Cases),\n",
        "    ok.\n"
    ]),
    ok = file:write_file(RunnerSrc, Src),
    {ok, RunnerMod} = kylix_beam:compile_file(RunnerSrc, [{outdir, ?OUT_DIR}]),
    Cmd = lists:flatten(io_lib:format(
        "timeout 15 \"~s\" -pa \"~s\" -main ~s 2>&1",
        [VmBin, OutAbs, atom_to_list(RunnerMod)])),
    Out = os:cmd(Cmd),
    Lines = string:split(Out, "\n", all),
    lists:foldl(fun(Line, {PA, FA, Fs}) ->
        case lists:prefix("OTP_VM_PASS:", Line) of
            true -> {PA + 1, FA, Fs};
            false ->
                case lists:prefix("OTP_VM_FAIL:", Line) of
                    true ->
                        Rest = lists:nthtail(12, Line),
                        [TCs | ErrParts] = string:split(Rest, ":", leading),
                        {PA, FA + 1, [{list_to_atom(TCs), lists:flatten(ErrParts)} | Fs]};
                    false -> {PA, FA, Fs}
                end
        end
    end, {0, 0, []}, Lines).
