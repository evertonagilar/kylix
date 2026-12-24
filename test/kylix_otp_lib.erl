%% Run this driver on the official VM with the Stage 2 compiler. Never put
%% the rebuilt kernel on the reference VM code path.
-module(kylix_otp_lib).
-export([runtime/0, build/0, verify/0]).

runtime() ->
    "29" = erlang:system_info(otp_release),
    Apps = [stdlib, kernel, sasl, mnesia, inets, ssl, crypto],
    Modules = lists:append([build_app(A) || A <- Apps]),
    ok = file:write_file("exports.etf", term_to_binary(Modules)),
    %% Applications that programs depend on. The module cases do not cover them.
    ok = asn1_headers(),
    [build_app(A) || A <- [asn1, public_key, os_mon, xmerl, syntax_tools, compiler, odbc]],
    %% The Erlang code of ERTS; the VM implements its C functions.
    [{ok,M} = kylix_beam:compile_file(filename:join([code:lib_dir(erts), "src", atom_to_list(M) ++ ".erl"]),
        [{outdir,"otp"}] ++ [{i,code:lib_dir(kernel) ++ D} || D <- ["/include","/src"]]) || M <- [erlang, erts_internal, atomics, counters, persistent_term, prim_inet, erl_prim_loader, prim_file, prim_buffer, zlib]],
    {ok,kylix_boot} = kylix_beam:compile_file("../src/kylix_boot.erl", [{outdir,"otp"}]),
    Boot = [begin
        {ok,[App]} = file:consult("otp/lib/" ++ A ++ "/ebin/" ++ A ++ ".app"),
        App
    end || A <- ["kernel","stdlib"]],
    ok = file:write_file("otp/boot.etf", term_to_binary(Boot)).

%% The distribution has the modules generated from ASN.1 but not their headers.
asn1_headers() ->
    Dir = code:lib_dir(public_key) ++ "/asn1",
    ok = filelib:ensure_dir("asn1/x"),
    lists:foreach(fun(F) ->
        ok = asn1ct:compile(F, [ber,der,noobj,asn1config,{i,Dir},{i,"asn1"},{outdir,"asn1"}])
    end, filelib:wildcard(Dir ++ "/*.asn1")).

build() ->
    {ok,Binary} = file:read_file("exports.etf"),
    All = binary_to_term(Binary),
    Files = lists:sort(filelib:wildcard("cases/*/*.terms")),
    Expected = lists:sort([case_file(M,F) || {M,F,_} <- All]),
    case Files =:= Expected of
        true -> ok;
        false -> error({module_files,Expected--Files,Files--Expected})
    end,
    %% zstd cannot load: the VM has no version of its C library.
    Modules = lists:keydelete(zstd, 1, All),
    ok = file:write_file("exports.etf", term_to_binary(Modules)),
    Groups = [load_cases(M,F,E) || {M,F,E} <- Modules],
    Cases = lists:append([Cs || {Cs,_} <- Groups]),
    Isolated = lists:append([Cs || {_,Cs} <- Groups]),
    ok = file:make_dir("vectors"),
    ok = file:write_file("isolated.etf", term_to_binary(Isolated)),
    lists:foreach(fun({N,Call}) ->
        ok = file:write_file("vectors/" ++ integer_to_list(N), term_to_binary(Call))
    end, lists:enumerate(Isolated)),
    ok = file:write_file("calls.etf", term_to_binary(Cases)),
    io:format("Built ~p modules, ~p exports and ~p differential cases~n",
              [length(Modules), lists:sum([length(E) || {_,_,E} <- Modules]), length(Cases)]).

build_app(App) ->
    Dir = code:lib_dir(App),
    Dest = "otp/lib/" ++ atom_to_list(App),
    Ebin = Dest ++ "/ebin",
    ok = filelib:ensure_dir(Ebin ++ "/x"),
    Src = filelib:wildcard(Dir ++ "/src/**/*.erl"),
    [_|_] = Src,
    %% Never silently drop a module when the distribution layout changes.
    Names = lists:sort([filename:basename(F,".erl") || F <- Src]),
    Names = lists:sort([filename:basename(F,".beam") || F <- filelib:wildcard(Dir ++ "/ebin/*.beam")]),
    lists:foreach(fun(F) ->
        To = Dest ++ "/" ++ string:slice(F, length(Dir)+1),
        ok = filelib:ensure_dir(To),
        {ok,_} = file:copy(F, To)
    end, filelib:wildcard(Dir ++ "/include/*.hrl") ++ filelib:wildcard(Dir ++ "/ebin/*.app")),
    %% Read the OTP application descriptor with the reference parser. The VM
    %% can then check dependencies before running an OTP start callback.
    AppFile = Ebin ++ "/" ++ atom_to_list(App) ++ ".app",
    {ok,[{application,App,Props}]} = file:consult(AppFile),
    Dependencies = proplists:get_value(applications,Props,[]) --
                   proplists:get_value(optional_applications,Props,[]),
    ok = file:write_file(AppFile ++ ".deps", [[atom_to_list(A),"\n"] || A <- Dependencies]),
    Vsn = proplists:get_value(vsn, Props, "0"),
    ExtraDefs = case App of
        ssl -> [{d, 'VSN', Vsn}];
        compiler -> [{d, 'COMPILER_VSN', Vsn}];
        crypto -> [{d, 'CRYPTO_VSN', Vsn}];
        %% merl_transform cannot transform itself.
        syntax_tools -> [{d, 'MERL_NO_TRANSFORM', true}];
        _ -> []
    end,
    Opts = [binary | ExtraDefs ++ [{i,D} || D <- [Dir ++ "/include", Dir ++ "/src", Dir ++ "/src/http_lib",
            Dir ++ "/src/inets_app", "asn1", code:lib_dir(stdlib) ++ "/include", code:lib_dir(kernel) ++ "/include"]]],
    [begin
        {ok,M,Bin} = kylix_beam:compile_file(F, Opts),
        Original = Dir ++ "/ebin/" ++ atom_to_list(M) ++ ".beam",
        {ok,{M,[{exports,Expected}]}} = beam_lib:chunks(Original,[exports]),
        {ok,{M,[{exports,Actual},{compile_info,Info}]}} = beam_lib:chunks(Bin,[exports,compile_info]),
        "kylix-1.0.0" = proplists:get_value(version,Info),
        case Expected =:= Actual of
            true -> ok;
            false -> error({exports,M,{missing,Expected--Actual},{extra,Actual--Expected}})
        end,
        ok = file:write_file(Ebin ++ "/" ++ atom_to_list(M) ++ ".beam", Bin),
        {M,App,Expected}
    end || F <- Src].

case_file(M,App) ->
    "cases/" ++ atom_to_list(App) ++ "/" ++ atom_to_list(M) ++ ".terms".

load_cases(M,App,Exports) ->
    File = case_file(M,App),
    Terms = case file:consult(File) of
        {ok,Ts} -> Ts;
        {error,Reason} -> error({File,Reason})
    end,
    Batch = [{M,F,A} || {F,A} <- Terms, is_atom(F),is_list(A)],
    Isolated = [{M,F,A} || {isolated,F,A} <- Terms, is_atom(F),is_list(A)],
    true = length(Terms) =:= length(Batch) + length(Isolated),
    Keys = lists:usort([{F,length(A)} || {_,F,A} <- Batch ++ Isolated]),
    case Keys =:= Exports of
        true -> {Batch,Isolated};
        false -> error({File,missing,Exports--Keys,extra,Keys--Exports})
    end.

verify() ->
    Modules = read("exports.etf"),
    Calls = read("calls.etf"),
    {VmExports,VmResults} = read("actual.etf"),
    true = length(Calls) =:= length(VmResults),
    true = length(Modules) =:= map_size(VmExports),
    Results = lists:foldl(fun({{M,F,A}=Call,Val},Acc) ->
        Key = {M,F,length(A)},
        Expected = kylix_otp_probe:outcome(M,F,A),
        case Expected =:= Val of
            true -> Acc#{Key => maps:get(Key,Acc,pass)};
            false ->
                io:format("DIFF ~P expected ~P got ~P~n",[Call,8,Expected,8,Val,8]),
                Acc#{Key => fail}
        end
    end, #{}, lists:zip(Calls,VmResults)),
    Rows = [begin
        %% Repeat the same negative calls on OTP after module_info loaded M.
        Actual = lists:sort(maps:get(M,VmExports)),
        Actual = lists:sort(kylix_otp_probe:check_exports(M,E)),
        case Actual =:= E of true -> ok; false -> error({vm_exports,M,E--Actual,Actual--E}) end,
        [io_lib:format("~s\t~s\t~B\tpass\tpass\t~s~n",[M,F,A,maps:get({M,F,A},Results,pending)]) || {F,A} <- E]
    end || {M,_,E} <- Modules],
    ok = file:write_file("coverage.tsv",["module\tfunction\tarity\texports\tbadarity\tbehavior\n",Rows]),
    Failed = length([fail || fail <- maps:values(Results)]),
    io:format("~p modules, ~p exports verified, ~p behavioral cases across ~p functions, ~p failures~n",
              [length(Modules),length(lists:append(Rows)),length(Calls),map_size(Results),Failed]),
    ok = file:write_file("failures", integer_to_list(Failed)).

read(Name) ->
    {ok,Bin} = file:read_file(Name),
    binary_to_term(Bin).
