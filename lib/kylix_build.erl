%%%-------------------------------------------------------------------
%%% kylix build: a program and everything that it needs in one executable.
%%%
%%% It is the virtual machine, without its symbols, with the files after
%%% it: see the module bundle in vm/kylix_vm.rs. Whole applications go in,
%%% those of the modules that the program calls and the ones they depend
%%% on, so that no module is missing when the program runs.
%%%-------------------------------------------------------------------
-module(kylix_build).
-export([main/0, build/1]).

-define(MAGIC, "KYLIXBN1").
%% What a module needs to run. Attr is read by programs, as the routes of kylix_flash.
-define(CHUNKS, ["AtU8", "Code", "StrT", "ImpT", "ExpT", "FunT", "LitT", "Line", "Attr", "CInf"]).

usage() ->
    "usage: kylix build [options] program.erl [other.erl | other.beam]...\n"
    "       kylix build [options] --start application\n"
    "  -o File        the executable (default: the name of the program)\n"
    "  -pa Folder     modules to include; with a .app file, also the priv folder of the application\n"
    "  -I Folder      include files\n"
    "  --app Name     another application to include, called only by a name made at run time\n"
    "  --start Name   start this application, instead of calling main/1 of the first module\n"
    "  --config File  the sys.config of the program\n"
    "  --target Size  memory for the program, as 8MB. KYLIX_TARGET changes it when it runs\n".

%% The command. The errors are for people: no stack.
main() ->
    Result = try
        case init:get_plain_arguments() of
            ["build" | Args] when Args =/= [] -> build(options(Args, #{files => [], paths => [], apps => [], include => []}));
            _ -> {error, usage()}
        end
    catch throw:Text -> {error, Text} end,
    case Result of
        {ok, #{file := File, size := Size, apps := Apps, unknown := Unknown}} ->
            Unknown =:= [] orelse io:format(standard_error, "Warning: modules called and not found: ~ts~n", [names(Unknown)]),
            io:format("~ts: ~.1f MB, with ~ts~n", [File, Size / 1.0e6, names(Apps)]),
            halt(0);
        {error, Text} -> io:format(standard_error, "~ts~n", [string:trim(Text)]), halt(1)
    end.

names(L) -> lists:join(" ", [atom_to_list(A) || A <- L]).

options(["-o", F | T], O) -> options(T, O#{out => F});
options(["-pa", D | T], O = #{paths := Ds}) -> options(T, O#{paths := Ds ++ [D]});
options(["-I", D | T], O = #{include := Ds}) -> options(T, O#{include := Ds ++ [D]});
options(["--app", A | T], O = #{apps := As}) -> options(T, O#{apps := As ++ [list_to_atom(A)]});
options(["--start", A | T], O = #{apps := As}) -> options(T, O#{apps := As ++ [list_to_atom(A)], start => A});
options(["--config", F | T], O) -> options(T, O#{config => F});
options(["--target", S | T], O) -> options(T, O#{target => bytes(S)});
options(["-" ++ _ = Bad | _], _) -> fail("~ts: not an option, or its value is missing\n~ts", [Bad, usage()]);
options([F | T], O = #{files := Fs}) -> options(T, O#{files := Fs ++ [F]});
options([], O) -> O.

bytes(S) ->
    case string:to_integer(S) of
        {N, Unit} when is_integer(N), N > 0 ->
            case Unit of "KB" -> N bsl 10; "MB" -> N bsl 20; "GB" -> N bsl 30; _ -> fail("~ts: a size is as 512KB, 8MB or 1GB", [S]) end;
        _ -> fail("~ts: a size is as 512KB, 8MB or 1GB", [S])
    end.

fail(Format, Args) -> throw(lists:flatten(io_lib:format(Format, Args))).

read(File) ->
    case file:read_file(File) of {ok, B} -> B; {error, E} -> fail("~ts: ~ts", [File, file:format_error(E)]) end.

%% -------------------------------------------------------------------
%% What Goes In
%% -------------------------------------------------------------------

build(O = #{files := Files, paths := Paths, apps := Named, include := Include}) ->
    [filelib:is_dir(D) orelse fail("~ts: not a folder", [D]) || D <- Paths],
    Files =:= [] andalso not is_map_key(start, O) andalso fail("nothing to start: give a module with main/1, or --start", []),
    [case code:add_pathz(filename:absname(D)) of true -> ok; _ -> fail("~ts: not a folder of modules", [D]) end || D <- Paths],
    Own = [module(F, Include) || F <- Files],
    Main = case {O, Own} of
        {#{start := App}, _} -> ["-s", "kylix_boot", "start", App];
        {_, [{M, Beam} | _]} ->
            {ok, {M, [{exports, Exports}]}} = beam_lib:chunks(Beam, [exports]),
            lists:member({main, 1}, Exports) orelse fail("~ts does not export main/1", [M]),
            []
    end,
    {Folders, Loose} = lists:partition(fun(D) -> filelib:wildcard("*.app", D) =/= [] end, Paths),
    Given = [list_to_atom(filename:basename(A, ".app")) || D <- Folders, A <- filelib:wildcard("*.app", D)],
    Modules = Own ++ [module(filename:join(D, F), []) || D <- Loose, F <- filelib:wildcard("*.beam", D)],
    Called = lists:usort([I || B <- [B || {_, B} <- Modules] ++ [read(filename:join(D, F)) || D <- Folders, F <- filelib:wildcard("*.beam", D)], I <- imports(B)]),
    Places = [{M, code:which(M)} || M <- Called, not lists:keymember(M, 1, Modules)],
    Apps = applications([kernel, stdlib] ++ Given ++ Named ++ lists:usort([A || {_, P} <- Places, {ok, A} <- [application_of(P)]]), []),
    Out = maps:get(out, O, case Own of [{M1, _} | _] -> atom_to_list(M1); [] -> maps:get(start, O) end),
    {Config, ConfigFlags} = case O of
        #{config := C} -> {[{"sys.config", config(C)}], ["-config", "/@kylix/sys"]};
        _ -> {[], []}
    end,
    Start = case Main of [] -> ["-s", "kylix_boot", "main"]; _ -> Main end,
    %% The name of the module is the first argument of kylix_boot:main/0. Those of the program follow.
    First = case {Main, Own} of {[], [{M2, _} | _]} -> [atom_to_list(M2)]; _ -> [] end,
    Args = ["-noshell", "-boot", "no_dot_erlang"] ++ ConfigFlags ++ Start ++ ["-extra"] ++ First,
    Content = [{"args", lists:join("\n", Args)}, {"bin/no_dot_erlang.boot", read(code:root_dir() ++ "/bin/no_dot_erlang.boot")}] ++ Config
        ++ [{"lib/program/ebin/" ++ atom_to_list(M) ++ ".beam", strip(B)} || {M, B} <- Modules]
        ++ lists:append([application_files(A) || A <- Apps]),
    Size = write(Out, Content, maps:get(target, O, 0)),
    {ok, #{file => Out, size => Size, apps => Apps, unknown => [M || {M, non_existing} <- Places]}}.

%% A module, compiled here if it is source. An error of types does not become an executable.
module(File, Include) ->
    Beam = case filename:extension(File) of
        ".erl" ->
            case compile:file(File, [binary, report, type_errors | [{i, D} || D <- Include]]) of
                {ok, _, B} -> B;
                _ -> fail("~ts was not compiled", [File])
            end;
        _ -> read(File)
    end,
    case beam_lib:info(Beam) of
        [{binary, _} | _] = Info -> {proplists:get_value(module, Info), Beam};
        _ -> fail("~ts is not a module", [File])
    end.

imports(Beam) ->
    {ok, {_, [{imports, Is}]}} = beam_lib:chunks(Beam, [imports]),
    lists:usort([M || {M, _, _} <- Is]).

%% The application of a module of an installation: .../lib/name-version/ebin/module.beam.
application_of(Path) when is_list(Path) ->
    case filelib:wildcard(filename:join(filename:dirname(Path), "*.app")) of
        [App] -> {ok, list_to_atom(filename:basename(App, ".app"))};
        _ -> none
    end;
application_of(_) -> none.

%% With those that they depend on, in the order found.
applications([], Seen) -> lists:reverse(Seen);
applications([erts | T], Seen) -> applications(T, Seen);
applications([A | T], Seen) ->
    case lists:member(A, Seen) of
        true -> applications(T, Seen);
        false ->
            {ok, [{application, _, Props}]} = file:consult(app_file(A)),
            Optional = proplists:get_value(optional_applications, Props, []),
            Needs = proplists:get_value(applications, Props, []) ++ proplists:get_value(included_applications, Props, []),
            applications(T ++ [N || N <- Needs, not lists:member(N, Optional) orelse code:where_is_file(atom_to_list(N) ++ ".app") =/= non_existing], [A | Seen])
    end.

app_file(A) ->
    case code:where_is_file(atom_to_list(A) ++ ".app") of
        non_existing -> fail("application ~ts not found: give its folder with -pa", [A]);
        File -> File
    end.

application_files(A) ->
    File = app_file(A),
    Ebin = filename:dirname(File),
    Dir = filename:dirname(filename:absname(Ebin)),
    Name = "lib/" ++ filename:basename(Dir),
    %% The programs of os_mon are the virtual machine.
    Priv = [F || A =/= os_mon, F <- filelib:wildcard("priv/**", Dir), filelib:is_regular(filename:join(Dir, F))],
    [{Name ++ "/ebin/" ++ filename:basename(File), read(File)}]
        ++ [{Name ++ "/ebin/" ++ F, strip(read(filename:join(Ebin, F)))} || F <- filelib:wildcard("*.beam", Ebin)]
        ++ [{Name ++ "/" ++ F, read(filename:join(Dir, F))} || F <- Priv].

config(File) ->
    case file:consult(File) of
        {ok, [L]} when is_list(L) -> read(File);
        {ok, _} -> fail("~ts: a sys.config is one list", [File]);
        {error, E} -> fail("~ts: ~ts", [File, file:format_error(E)])
    end.

strip(Beam) ->
    {ok, _, Chunks} = beam_lib:all_chunks(Beam),
    {ok, New} = beam_lib:build_module([C || {Id, _} = C <- Chunks, lists:member(Id, ?CHUNKS)]),
    New.

%% -------------------------------------------------------------------
%% The Executable
%% -------------------------------------------------------------------

write(Out, Files, Target) ->
    Vm = executable(read(filename:join([code:root_dir(), "erts-" ++ erlang:system_info(version), "bin", "beam.smp"]))),
    {Data, {Index, End}} = lists:mapfoldl(fun({Name, Content}, {Index, At}) ->
        Raw = unicode_binary(Content),
        Z = zlib:compress(Raw),
        N = list_to_binary(Name),
        {Z, {[Index, <<(byte_size(N)):16/little, N/binary, At:64/little, (byte_size(Z)):32/little, (byte_size(Raw)):32/little>>], At + byte_size(Z)}}
    end, {[], byte_size(Vm)}, Files),
    I = zlib:compress(iolist_to_binary(Index)),
    New = Out ++ ".new",
    %% The old one may be running: it is not changed, but replaced.
    maybe
        ok ?= file:write_file(New, [Vm, Data, I, <<End:64/little, (byte_size(I)):64/little, Target:64/little, ?MAGIC>>]),
        ok ?= file:change_mode(New, 8#755),
        ok ?= file:rename(New, Out),
        End + byte_size(I) + 32
    else
        {error, E} -> fail("~ts: ~ts", [Out, file:format_error(E)])
    end.

unicode_binary(B) when is_binary(B) -> B;
unicode_binary(Text) -> unicode:characters_to_binary(Text).

%% An ELF file without what is not loaded: the symbols and the table of sections.
executable(<<127, "ELF", 2, 1, _/binary>> = Elf) ->
    <<_:32/binary, Headers:64/little, _:64, _:32, _:16, Size:16/little, Count:16/little, _/binary>> = Elf,
    End = lists:max([begin
        <<_:64, Offset:64/little, _:128, Length:64/little, _/binary>> = binary:part(Elf, Headers + I * Size, Size),
        Offset + Length
    end || I <- lists:seq(0, Count - 1)]),
    <<Before:40/binary, _:64, Middle:12/binary, _:32, Rest/binary>> = binary:part(Elf, 0, End),
    <<Before/binary, 0:64, Middle/binary, 0:32, Rest/binary>>.
