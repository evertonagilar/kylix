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
    %% Some include files of other applications by the paths of the source tree.
    [ok = file:make_symlink(filename:basename(code:lib_dir(A)), code:lib_dir() ++ "/" ++ atom_to_list(A)) || A <- [kernel, stdlib, compiler]],
    [build_app(A) || A <- [asn1, public_key, os_mon, xmerl, syntax_tools, compiler, odbc, parsetools, tools,
                           runtime_tools, eunit, tftp, reltool, edoc, ssh, dialyzer]],
    build_erts(),
    build_tree().

%% The Erlang code of ERTS, which the VM carries inside; it implements the C functions.
build_erts() ->
    Dir = "otp/lib/" ++ filename:basename(code:lib_dir(erts)) ++ "/ebin",
    ok = filelib:ensure_dir(Dir ++ "/x"),
    Opts = [{outdir,Dir}] ++ [{i,code:lib_dir(kernel) ++ D} || D <- ["/include","/src"]],
    [begin
        {ok,M} = kylix_beam:compile_file(erts_source(M), Opts),
        Beam = Dir ++ "/" ++ atom_to_list(M) ++ ".beam",
        {ok,Bin} = file:read_file(Beam),
        filename:extension(erts_source(M)) =:= ".S" orelse (ok = file:write_file(Beam, with_specs(erts_source(M), Bin, Opts)))
     end || M <- erlang:pre_loaded()],
    [{ok,M} = kylix_beam:compile_file("erl/" ++ atom_to_list(M) ++ ".erl", Opts) || M <- [kylix_boot,kylix_helper]],
    {ok,_} = file:copy(code:lib_dir(erts) ++ "/ebin/erts.app", Dir ++ "/erts.app").

erts_source(M) ->
    Base = filename:join([code:lib_dir(erts), "src", atom_to_list(M)]),
    hd([F || E <- [".S",".erl"], F <- [Base ++ E], filelib:is_regular(F)]).

%% The rest of an installation: boot files, version files and Kylix as the compiler.
build_tree() ->
    Root = code:root_dir(),
    Compiler = "otp/lib/" ++ filename:basename(code:lib_dir(compiler)) ++ "/ebin/",
    Copies = [{F, "otp" ++ string:slice(F, length(Root))} || F <- filelib:wildcard(Root ++ "/bin/*.boot")
                  ++ filelib:wildcard(Root ++ "/releases/29/*"), not filelib:is_dir(F)]
        ++ [{F, Compiler ++ filename:basename(F)} || F <- filelib:wildcard("stage2/*.beam")],
    lists:foreach(fun({From,To}) -> ok = filelib:ensure_dir(To), {ok,_} = file:copy(From, To) end, Copies),
    %% A release only takes the modules that the descriptor lists.
    {ok,[{application,compiler,Props}]} = file:consult(Compiler ++ "compiler.app"),
    Kylix = [list_to_atom(filename:basename(F, ".beam")) || F <- filelib:wildcard("stage2/*.beam")],
    {value,{modules,Modules},Rest} = lists:keytake(modules, 1, Props),
    ok = file:write_file(Compiler ++ "compiler.app",
                         io_lib:format("~p.~n", [{application,compiler,[{modules,Modules ++ Kylix} | Rest]}])),
    Versions = [[filename:basename(D),"\n"] || D <- filelib:wildcard("otp/lib/*")],
    ok = file:write_file("otp/releases/29/installed_application_versions", Versions).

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
    Dest = "otp/lib/" ++ filename:basename(Dir),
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
    AppVsn = [{parse_transform, sys_pre_attributes}, {attribute, insert, app_vsn, atom_to_list(App) ++ "-" ++ Vsn}],
    ExtraDefs = case App of
        _ when App =:= ssl; App =:= dialyzer -> [{d, 'VSN', Vsn}];
        _ when App =:= inets; App =:= odbc; App =:= reltool; App =:= public_key -> AppVsn;
        compiler -> [{d, 'COMPILER_VSN', Vsn}];
        crypto -> [{d, 'CRYPTO_VSN', Vsn}];
        %% merl_transform cannot transform itself.
        syntax_tools -> [{d, 'MERL_NO_TRANSFORM', true}];
        _ -> []
    end,
    Opts = [binary | ExtraDefs ++ [{i,D} || D <- [Dir ++ "/include", Dir ++ "/src", Dir ++ "/src/http_lib",
            Dir ++ "/src/inets_app", "asn1" | filelib:wildcard(code:lib_dir() ++ "/*/include")]]],
    [begin
        {ok,M,Bin} = kylix_beam:compile_file(patch(F), Opts),
        Original = Dir ++ "/ebin/" ++ atom_to_list(M) ++ ".beam",
        {ok,{M,[{exports,Expected}]}} = beam_lib:chunks(Original,[exports]),
        {ok,{M,[{exports,Actual},{compile_info,Info}]}} = beam_lib:chunks(Bin,[exports,compile_info]),
        "kylix-1.0.5" = proplists:get_value(version,Info),
        case Expected =:= Actual of
            true -> ok;
            false -> error({exports,M,{missing,Expected--Actual},{extra,Actual--Expected}})
        end,
        ok = file:write_file(Ebin ++ "/" ++ atom_to_list(M) ++ ".beam", with_specs(F, Bin, Opts)),
        {M,App,Expected}
    end || F <- Src].

%% The types that a module declares go in a chunk of its own, for the compiler to check the calls (kylix_mid).
with_specs(F, Bin, Opts) ->
    {ok,Forms} = epp:parse_file(F, [{includes,[D || {i,D} <- Opts]}, {macros,[{K,V} || {d,K,V} <- Opts]}]),
    {ok,{M,[{exports,Exports}]}} = beam_lib:chunks(Bin, [exports]),
    Keep = [erl_parse:map_anno(fun(_) -> 0 end, A) || {attribute,_,Kind,Value}=A <- Forms, keep(Kind, Value, M, Exports)],
    {ok,M,Chunks} = beam_lib:all_chunks(Bin),
    {ok,New} = beam_lib:build_module([{"KSpc",term_to_binary(Keep, [compressed,deterministic])} | Chunks]),
    New.

keep(export_type, _, _, _) -> true;
keep(spec, {{F,A},_}, _, Exports) -> lists:member({F,A}, Exports);
keep(spec, {{M,F,A},_}, M, Exports) -> lists:member({F,A}, Exports);
keep(Kind, _, _, _) -> lists:member(Kind, [type,opaque,nominal,record,kylix_type]).

%% OTP's compile module with Kylix in the place of the passes that generate code. It goes on
%% using the original ones to list their results, as in erlc -S.
patch(F) ->
    case filename:basename(F) of
        "compile.erl" ->
            {ok,Source} = file:read_file(F),
            Patched = lists:foldl(fun({Old,New}, Text) ->
                [Before,After] = string:split(Text, Old, all),
                [Before,New,After]
            end, Source, [
                {<<"         ?pass(expand_records),\n">>,
                 <<"         {iff,kylix,[?pass(kylix) | binary_passes()]},\n         {iff,kylix,done},\n         ?pass(expand_records),\n">>},
                {<<"    foldr(fun expand_opt/2, [], Opts1).\n">>,
                 <<"    Opts2 = foldr(fun expand_opt/2, [], Opts1),\n"
                   "    Listings = ['E','S',dexp,to_exp,dcore,to_core0,to_core,to_asm],\n"
                   "    [kylix || not lists:any(fun(O) -> member(O, Listings) end, Opts2)] ++ Opts2.\n">>},
                {<<"effects_code_generation(Option) ->\n    case Option of\n">>,
                 <<"effects_code_generation(Option) ->\n    case Option of\n\tkylix -> false;\n">>},
                {<<"    Ws =/= [] andalso member(warnings_as_errors, Opts).">>, <<"    kylix_beam:werror(Ws, Opts).">>},
                {<<"erl_lint:module(Code, St#compile.ifile">>, <<"erl_lint:module(kylix_front:lint_forms(Code), St#compile.ifile">>},
                {<<"\nbeam_strip_types(Beam0, ">>,
                 <<"\nkylix(Code, #compile{ifile=File,extra_chunks=ExtraChunks,options=CompilerOpts}=St0) ->\n"
                   "    {attribute,_,module,Module} = lists:keyfind(module, 3, Code),\n"
                   "    St = St0#compile{module=Module,warnings=St0#compile.warnings ++ kylix_beam:warnings(Code, CompilerOpts)},\n"
                   "    maybe\n"
                   "        {ok,DebugInfo,Opts0} ?= debug_info(St),\n"
                   "        CompileInfo = compile_info(File, CompilerOpts, [O || O <- Opts0, effects_code_generation(O)]),\n"
                   "        {ok,Beam} ?= kylix_beam:erl_module(Code, [{<<\"Dbgi\">>,DebugInfo} | ExtraChunks], CompileInfo, CompilerOpts),\n"
                   "        {ok,Beam,St#compile{abstract_code=[]}}\n"
                   "    else\n"
                   "        {error,[_|_]=Es} -> {error,St#compile{errors=St#compile.errors ++ [{File,Es}]}};\n"
                   "        {error,Reason} -> {error,St#compile{errors=St#compile.errors ++ [{File,[{none,kylix_beam,Reason}]}]}}\n"
                   "    end.\n\nbeam_strip_types(Beam0, ">>}]),
            ok = file:write_file("compile.erl", Patched),
            "compile.erl";
        _ -> F
    end.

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
