%%%-------------------------------------------------------------------
%%% kylix build: a program and everything that it needs in one executable.
%%%
%%% It is the virtual machine, without its symbols, with the files after
%%% it: see the module bundle in vm/kylix_vm.rs. Whole applications go in,
%%% those of the modules that the program calls and the ones they depend
%%% on, so that no module is missing when the program runs. What the modules
%%% declare in -depends is downloaded and compiled first: docs/DEPENDENCIAS.md.
%%%-------------------------------------------------------------------
-module(kylix_build).
-export([main/0, build/1]).

-define(MAGIC, "KYLIXBN1").
%% What a module needs to run. Attr is read by programs, as the routes of kylix_flash.
-define(CHUNKS, ["AtU8", "Code", "StrT", "ImpT", "ExpT", "FunT", "LitT", "Line", "Attr", "CInf"]).

usage() ->
    "usage: kylix build [options] program.erl [other.erl | other.ks | other.beam]...\n"
    "       kylix build [options] --start application\n"
    "       kylix erl [-o folder] file.ks...      the Erlang of these files (default: build/erl)\n"
    "       kylix grammar check file.kg           whether a grammar is well written\n"
    "       kylix grammar test file.kg text [rule]    what it reads from a text, without its actions\n"
    "  -o File        the executable (default: the name of the program)\n"
    "  -pa Folder     modules to include; with a .app file, also the priv folder of the application\n"
    "  -I Folder      include files\n"
    "  --app Name     another application to include, called only by a name made at run time\n"
    "  --start Name   start this application, instead of calling main/1 of the first module\n"
    "  --config File  the sys.config of the program\n"
    "  --update       look again for what the names in -depends are, instead of what is in kylix.lock\n"
    "  --target Size  memory for the program, as 8MB. KYLIX_TARGET changes it when it runs\n".

%% The command. The errors are for people: no stack.
main() ->
    Result = try
        case init:get_plain_arguments() of
            ["erl" | Args] when Args =/= [] -> translate(Args, "build/erl");
            ["grammar", "check", File] ->
                case kylix_grammar:check(read(File)) of ok -> {made, [File ++ ": ok"]}; {error, Es} -> {error, wrong(File, Es)} end;
            ["grammar", "test", File, Text | Rule] when length(Rule) =< 1 ->
                case kylix_grammar:try_it(read(File), case Rule of [] -> first; [R] -> list_to_atom(R) end, Text) of
                    {ok, Value} -> {made, [io_lib:format("~tp", [Value])]};
                    {error, Es} when is_list(Es) -> {error, wrong(File, Es)};
                    {error, E} -> {error, kylix_grammar:format("text", E)}
                end;
            ["build" | Args] when Args =/= [] -> build(options(Args, #{files => [], paths => [], apps => [], include => []}));
            _ -> {error, usage()}
        end
    catch throw:Why -> {error, Why} end,
    case Result of
        {made, Files} -> [io:format("~ts~n", [F]) || F <- Files], halt(0);
        {ok, #{file := File, size := Size, apps := Apps, unknown := Unknown}} ->
            Unknown =:= [] orelse io:format(standard_error, "Warning: modules called and not found: ~ts~n", [names(Unknown)]),
            io:format("~ts: ~.1f MB, with ~ts~n", [File, Size / 1.0e6, names(Apps)]),
            halt(0);
        {error, Text} -> io:format(standard_error, "~ts~n", [string:trim(Text)]), halt(1)
    end.

wrong(File, Errors) -> [io_lib:format("~ts:~w: ~ts~n", [File, L, Why]) || {L, Why} <- Errors].

names(L) -> lists:join(" ", [atom_to_list(A) || A <- L]).

options(["-o", F | T], O) -> options(T, O#{out => F});
options(["-pa", D | T], O = #{paths := Ds}) -> options(T, O#{paths := Ds ++ [D]});
options(["-I", D | T], O = #{include := Ds}) -> options(T, O#{include := Ds ++ [D]});
options(["--app", A | T], O = #{apps := As}) -> options(T, O#{apps := As ++ [list_to_atom(A)]});
options(["--start", A | T], O = #{apps := As}) -> options(T, O#{apps := As ++ [list_to_atom(A)], start => A});
options(["--update" | T], O) -> options(T, O#{update => true});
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
    [conflict(F) || F <- Files],
    [case code:add_pathz(filename:absname(D)) of true -> ok; _ -> fail("~ts: not a folder of modules", [D]) end || D <- Paths],
    LockFile = filename:join(case Files of [F1 | _] -> filename:dirname(F1); [] -> "." end, "kylix.lock"),
    Lock = case O of #{update := true} -> update; _ -> read_lock(LockFile) end,
    %% The program may need the include files of what it depends on, so those come before it is compiled.
    Deps0 = depend([{L, F, D} || {L, F} <- lists:zip([1 || _ <- lists:sublist(Files, 1)] ++ [2 || _ <- lists:nthtail(min(1, length(Files)), Files)], Files),
        D <- declared(F, Include)], #{}, Lock),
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
    %% Then what the libraries that it calls depend on.
    InFolders = [{case O of #{start := A} -> lists:member(list_to_atom(A), [list_to_atom(filename:basename(X, ".app")) || X <- filelib:wildcard("*.app", D)]); _ -> false end,
        filename:join(D, F)} || D <- Folders, F <- filelib:wildcard("*.beam", D)],
    Deps1 = depend([{2, F, D} || D0 <- Loose, F <- filelib:wildcard("*.beam", D0), D <- attribute(read(filename:join(D0, F)))]
        ++ [{case Started of true -> 1; false -> 3 end, F, D} || {Started, F} <- InFolders, D <- attribute(read(F))], Deps0, Lock),
    Deps = depend(libraries(Called, []), Deps1, Lock),
    write_lock(LockFile, Deps),
    Places = [{M, code:which(M)} || M <- Called, not lists:keymember(M, 1, Modules)],
    Apps = applications([kernel, stdlib] ++ Given ++ Named ++ maps:keys(Deps) ++ lists:usort([A || {_, P} <- Places, {ok, A} <- [application_of(P)]]), []),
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
        Source when Source =:= ".erl"; Source =:= ".ks" ->
            %% In a .ks the lines are the ones of the file, but not the columns.
            Options = [binary, report, type_errors | [{error_location, line} || Source =:= ".ks"]],
            case with_erlang(File, fun(F, Is) -> compile:file(F, Options ++ [{i, D} || D <- Is ++ Include]) end) of
                {ok, _, B} -> B;
                _ -> fail("~ts was not compiled", [File])
            end;
        _ -> read(File)
    end,
    case beam_lib:info(Beam) of
        [{binary, _} | _] = Info -> {proplists:get_value(module, Info), Beam};
        _ -> fail("~ts is not a module", [File])
    end.

%% A .ks becomes Erlang in a temporary file. F has it, and where the include files of the source are.
with_erlang(File, F) ->
    case filename:extension(File) of
        ".ks" ->
            Dir = filename:join(case os:getenv("TMPDIR") of T when is_list(T), T =/= "" -> T; _ -> "/tmp" end, "kylix-" ++ os:getpid()),
            To = filename:join(Dir, filename:basename(File, ".ks") ++ ".erl"),
            try
                ok = filelib:ensure_dir(To),
                ok = file:write_file(To, erlang_of(File)),
                F(To, [filename:dirname(File)])
            after file:del_dir_r(Dir) end;
        _ -> F(File, [])
    end.

erlang_of(File) ->
    case kylix_ks:file(File) of
        {ok, Text} -> Text;
        {error, {L, C, Why}} -> fail("~ts:~w:~w: ~ts", [File, L, C, Why])
    end.

%% name.ks and name.erl would be the same module.
conflict(File) ->
    Other = filename:rootname(File) ++ ".erl",
    filename:extension(File) =:= ".ks" andalso filelib:is_regular(Other) andalso not kylix_ks:is_made(Other) andalso
        fail("~ts and ~ts are the same module: keep one of them", [File, Other]).

%% The command kylix erl.
translate(["-o", Dir | Files], _) when Files =/= [] -> translate(Files, Dir);
translate(Files, Dir) ->
    [filename:extension(F) =:= ".ks" orelse fail("~ts: not a .ks\n~ts", [F, usage()]) || F <- Files],
    [conflict(F) || F <- Files],
    Made = [{filename:join(Dir, filename:basename(F, ".ks") ++ ".erl"), erlang_of(F)} || F <- Files],
    {made, [begin
        filelib:is_regular(To) andalso not kylix_ks:is_made(To) andalso fail("~ts was not made by kylix erl: it stays as it is", [To]),
        maybe
            ok ?= filelib:ensure_dir(To),
            ok ?= file:write_file(To, Text)
        else {error, E} -> fail("~ts: ~ts", [To, file:format_error(E)]) end,
        To
    end || {To, Text} <- Made]}.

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
        non_existing -> fail("application ~ts not found: give its folder with -pa, or declare it with -depends", [A]);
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
%% Dependencies: -depends([{Name, Url, Ref}])
%%
%% One version of each application, the one declared: never the newest. The
%% program decides, and then the libraries, that have to agree. An application
%% that is already in the path (-pa, ERL_LIBS) is used as it is.
%%
%% The names are only looked for once. kylix.lock, next to the program, keeps
%% the commit of each one, and the same commit is the same content.
%% -------------------------------------------------------------------

%% Declared: [{Level, File, {Name, Url, Ref}}]; a lower level decides. Chosen: Name => {Level, File, Url, Ref, Commit | local}.
depend([], Chosen, _) -> Chosen;
depend(Declared, Chosen, Lock) ->
    {New, All} = choose(lists:sort(fun({A, _, _}, {B, _, _}) -> A =< B end, Declared), Chosen, Lock, []),
    install(lists:reverse(New)),
    All.

choose([], Chosen, _, New) -> {New, Chosen};
choose([{Level, File, {Name, Url, Ref} = D} | T], Chosen, Lock, New) ->
    is_dependency(D) orelse fail("~ts: -depends has ~tp, and not {name, \"https://address\", \"tag, branch or commit\"}", [File, D]),
    case Chosen of
        #{Name := {_, _, _, _, local}} -> choose(T, Chosen, Lock, New);
        #{Name := {_, _, Url, Ref, _}} -> choose(T, Chosen, Lock, New);
        #{Name := {Level1, File1, Url1, Ref1, _}} when Level1 < Level ->
            io:format(standard_error, "Warning: ~ts ~ts (~ts) is used, but ~ts asks for ~ts~n", [Name, version(Url1, Url, Ref1), File1, File, version(Url, Url1, Ref)]),
            choose(T, Chosen, Lock, New);
        #{Name := {_, File1, Url1, Ref1, _}} ->
            fail("two versions of ~ts: ~ts in ~ts, and ~ts in ~ts\nChoose one in the program: -depends([{~tw, \"~ts\", \"~ts\"}]).",
                [Name, version(Url1, Url, Ref1), File1, version(Url, Url1, Ref), File, Name, Url1, Ref1]);
        _ ->
            case code:where_is_file(atom_to_list(Name) ++ ".app") of
                non_existing ->
                    {Commit, Source} = source(Name, Url, Ref, Lock),
                    Out = filename:join([filename:dirname(Source), "otp" ++ erlang:system_info(otp_release), atom_to_list(Name)]),
                    %% What it declares itself.
                    More = [{3, F, D1} || F <- filelib:wildcard(filename:join(Source, "src/**/*.{erl,ks}")), D1 <- declared(F, [])],
                    choose(T ++ More, Chosen#{Name => {Level, File, Url, Ref, Commit}}, Lock, [{Name, Ref, Source, Out} | New]);
                _ -> choose(T, Chosen#{Name => {Level, File, Url, Ref, local}}, Lock, New)
            end
    end;
choose([{_, File, D} | _], _, _, _) -> fail("~ts: -depends has ~tp, and not {name, \"https://address\", \"tag, branch or commit\"}", [File, D]).

%% The address too, when it is not the same.
version(Url, Url, Ref) -> Ref;
version(Url, _, Ref) -> [Ref, " of ", Url].

%% The name goes into a path, and the others into the arguments of git.
is_dependency({Name, Url, Ref}) ->
    is_atom(Name) andalso io_lib:char_list(Url) andalso io_lib:char_list(Ref) andalso
        re:run(atom_to_list(Name), "^[a-z][a-zA-Z0-9_]*$", [{capture, none}]) =:= match andalso
        re:run(Url, "^(https://|ssh://|file://|git@|/)[^\\s]+$", [{capture, none}]) =:= match andalso
        re:run(Ref, "^[a-zA-Z0-9_][^\\s:]*$", [{capture, none}]) =:= match.

%% The attribute in a source, that may not compile yet, or in a module.
declared(File, Include) ->
    case filename:extension(File) of
        Source when Source =:= ".erl"; Source =:= ".ks" ->
            Text = read(File),
            case binary:match(Text, <<"-depends">>) of
                nomatch -> [];
                _ ->
                    {ok, Forms} = with_erlang(File, fun(F, Is) -> epp:parse_file(F, [{includes, Is ++ Include}]) end),
                    lists:append([list(D) || {attribute, _, depends, D} <- Forms])
            end;
        _ -> attribute(read(File))
    end.

attribute(Beam) ->
    case beam_lib:chunks(Beam, [attributes]) of
        {ok, {_, [{attributes, As}]}} -> lists:append([list(D) || {depends, D} <- As]);
        _ -> []
    end.

list(D) when is_list(D) -> D;
list(D) -> [D].

%% The modules that are called, directly or not. Those of OTP depend on nothing.
libraries([], _) -> [];
libraries([M | T], Seen) ->
    Path = code:which(M),
    case is_list(Path) andalso Path =/= [] andalso not lists:member(M, Seen) andalso ours(Path) of
        true -> Beam = read(Path), [{3, atom_to_list(M), D} || D <- attribute(Beam)] ++ libraries(imports(Beam) ++ T, [M | Seen]);
        false -> libraries(T, Seen)
    end.

ours(Path) -> not lists:prefix(code:lib_dir(), Path) orelse lists:prefix(code:lib_dir(kylix), Path).

%% -------------------------------------------------------------------
%% The Sources: KYLIX_DEPS or ~/.cache/kylix/deps, name-commit/source
%% -------------------------------------------------------------------

source(Name, Url, Ref, Lock) ->
    Names = filename:join([cache(), "names", binary_to_list(binary:encode_hex(erlang:md5([Url, 0, Ref])))]),
    Known = case Lock of
        #{{Name, Url, Ref} := C} -> C;
        update -> none;
        _ -> case file:read_file(Names) of {ok, B} -> binary_to_list(B); _ -> none end
    end,
    Dir = fun(C) -> filename:join([cache(), lists:concat([Name, "-", lists:sublist(C, 12)]), "source"]) end,
    case Known =/= none andalso filelib:is_dir(Dir(Known)) of
        true -> {Known, Dir(Known)};
        false ->
            io:format("Downloading ~ts ~ts~n", [Name, Ref]),
            New = filename:join(cache(), "new-" ++ os:getpid()),
            _ = file:del_dir_r(New),
            ok = filelib:ensure_path(New),
            try
                git(New, ["init", "-q"], Name),
                git(New, ["fetch", "-q", "--depth", "1", Url, case Known of none -> Ref; _ -> Known end], Name),
                git(New, ["-c", "advice.detachedHead=false", "checkout", "-q", "FETCH_HEAD"], Name),
                Commit = string:trim(git(New, ["rev-parse", "HEAD"], Name)),
                To = Dir(Commit),
                case filelib:is_dir(To) of
                    true -> ok;
                    false ->
                        ok = file:del_dir_r(filename:join(New, ".git")),
                        ok = filelib:ensure_dir(To),
                        ok = file:rename(New, To)
                end,
                ok = filelib:ensure_dir(Names),
                ok = file:write_file(Names, Commit),
                {Commit, To}
            after file:del_dir_r(New) end
    end.

cache() ->
    Of = fun(V) -> case os:getenv(V) of "" -> false; D -> D end end,
    case {Of("KYLIX_DEPS"), Of("XDG_CACHE_HOME"), Of("HOME")} of
        {D, _, _} when is_list(D) -> filename:absname(D);
        {_, D, _} when is_list(D) -> filename:join(D, "kylix/deps");
        {_, _, D} when is_list(D) -> filename:join(D, ".cache/kylix/deps");
        _ -> fail("no folder for what is downloaded: give one in KYLIX_DEPS", [])
    end.

git(Dir, Args, Name) ->
    Git = case os:find_executable("git") of false -> fail("git is needed to download ~ts: install it, or give the folder of the application with -pa", [Name]); G -> G end,
    Port = open_port({spawn_executable, Git}, [{args, ["-C", Dir | Args]}, {env, [{"GIT_TERMINAL_PROMPT", "0"}, {"LC_ALL", "C"}, {"GIT_DIR", false}, {"GIT_WORK_TREE", false}]},
        exit_status, stderr_to_stdout, binary]),
    output(Port, [], Name).

output(Port, Acc, Name) ->
    receive
        {Port, {data, D}} -> output(Port, [Acc, D], Name);
        {Port, {exit_status, 0}} -> unicode:characters_to_list(iolist_to_binary(Acc));
        {Port, {exit_status, _}} -> fail("~ts was not downloaded:\n~ts", [Name, iolist_to_binary(Acc)])
    end.

read_lock(File) ->
    case file:consult(File) of
        {ok, Ts} -> #{{N, U, R} => C || {N, U, R, C} <- Ts};
        {error, enoent} -> #{};
        {error, E} -> fail("~ts: ~ts", [File, file:format_error(E)])
    end.

write_lock(File, Deps) ->
    New = unicode_binary(["%% The commit of each dependency, written by kylix build. Keep it with the program; --update makes another.\n",
        [io_lib:format("~tp.~n", [{N, U, R, C}]) || {N, {_, _, U, R, C}} <- lists:sort(maps:to_list(Deps)), C =/= local]]),
    Some = lists:any(fun({_, _, _, _, C}) -> C =/= local end, maps:values(Deps)),
    case Some andalso file:read_file(File) =/= {ok, New} andalso file:write_file(File, New) of
        {error, E} -> fail("~ts: ~ts", [File, file:format_error(E)]);
        _ -> ok
    end.

%% -------------------------------------------------------------------
%% Compiling Them, without rebar3 nor make
%% -------------------------------------------------------------------

%% The include files of all of them are in place before the first module is compiled.
install(Apps) ->
    Resources = #{Name => resource(Name, Ref, Source) || {Name, Ref, Source, _} <- Apps},
    [begin
        [copy(Source, Out, F) || Mask <- ["include/**/*.hrl", "src/**/*.hrl", "priv/**"], F <- filelib:wildcard(Mask, Source), not ready(Name, Out)],
        ok = filelib:ensure_path(filename:join(Out, "ebin")),
        true = code:add_pathz(filename:join(Out, "ebin"))
    end || {Name, _, Source, Out} <- Apps],
    Needs = #{Name => proplists:get_value(applications, Keys, []) || Name := {_, _, Keys} <- Resources},
    [compile_app(App, map_get(element(1, App), Resources)) || Name <- sorted([N || {N, _, _, _} <- Apps], Needs), App <- [lists:keyfind(Name, 1, Apps)]],
    ok.

ready(Name, Out) -> filelib:is_regular(filename:join([Out, "ebin", atom_to_list(Name) ++ ".app"])).

copy(Dir, To, F) ->
    From = filename:join(Dir, F),
    case filelib:is_regular(From) of
        true ->
            ok = filelib:ensure_dir(filename:join(To, F)),
            {ok, _} = file:copy(From, filename:join(To, F)),
            {ok, Info} = file:read_file_info(From),
            ok = file:change_mode(filename:join(To, F), element(8, Info) band 8#777);
        false -> ok
    end.

compile_app({Name, Ref, Source, Out}, {application, _, Keys}) ->
    case ready(Name, Out) of
        true -> ok;
        false ->
            io:format("Compiling ~ts ~ts~n", [Name, Ref]),
            filelib:is_dir(filename:join(Source, "c_src")) andalso fail("~ts has a part in C: build it with its own tools, and give its folder with -pa", [Name]),
            Bad = fun() -> fail("~ts ~ts was not compiled: build it with its own tools, and give its folder with -pa", [Name, Ref]) end,
            Ebin = filename:join(Out, "ebin"),
            Generated = [begin
                To = filename:join([Out, "src", filename:basename(F, filename:extension(F)) ++ ".erl"]),
                ok = filelib:ensure_dir(To),
                Result = case filename:extension(F) of ".yrl" -> yecc:file(F, [{parserfile, To}, report_errors]); ".xrl" -> leex:file(F, [{scannerfile, To}, report_errors]) end,
                is_tuple(Result) andalso element(1, Result) =:= ok orelse Bad(),
                To
            end || F <- filelib:wildcard(filename:join(Source, "src/**/*.{yrl,xrl}"))]
                ++ [begin
                    To = filename:join([Out, "src", filename:basename(F, ".ks") ++ ".erl"]),
                    ok = filelib:ensure_dir(To),
                    ok = file:write_file(To, erlang_of(F)),
                    To
                end || F <- filelib:wildcard(filename:join(Source, "src/**/*.ks"))],
            Written = [F || F <- filelib:wildcard(filename:join(Source, "src/**/*.erl")), not lists:member(filename:basename(F), [filename:basename(G) || G <- Generated])],
            Options = [{outdir, Ebin}, report_errors, debug_info | compile_options(Source)] ++ [{i, D} || D <- [filename:join(Source, "include"), filename:join(Source, "src"), Source]],
            Modules = [case compile:file(F, Options) of {ok, M} -> M; _ -> Bad() end || F <- compile_order(Generated ++ Written)],
            %% The last one, so that an application with it is complete.
            App = {application, Name, lists:keystore(modules, 1, Keys, {modules, lists:sort(Modules)})},
            File = filename:join(Ebin, atom_to_list(Name) ++ ".app"),
            ok = file:write_file(File ++ ".new", io_lib:format("~tp.~n", [App]), [{encoding, utf8}]),
            ok = file:rename(File ++ ".new", File)
    end.

%% Of the options of the project, those that change the code.
compile_options(Dir) ->
    Own = case file:consult(filename:join(Dir, "rebar.config")) of {ok, C} -> lists:flatten([proplists:get_value(erl_opts, C, [])]); _ -> [] end,
    Makefile = case file:read_file(filename:join(Dir, "Makefile")) of {ok, M} -> M; _ -> <<>> end,
    Defines = case re:run(Makefile, "^ERLC_OPTS.*\\s-D([A-Z_]+)=(\\w+)", [multiline, global, {capture, all_but_first, list}]) of
        {match, Ds} -> [{d, list_to_atom(K), term(V)} || [K, V] <- Ds];
        nomatch -> []
    end,
    Release = erlang:system_info(otp_release) ++ "-" ++ erlang:system_info(system_architecture) ++ "-64-unix",
    Is = fun(Regex) -> re:run(Release, Regex, [{capture, none}]) =:= match end,
    lists:append([case O of
        {platform_define, R, D} -> [{d, D} || Is(R)];
        {platform_define, R, D, V} -> [{d, D, V} || Is(R)];
        {i, D} -> [{i, filename:absname(D, Dir)}];
        {parse_transform, _} -> [O];
        _ when element(1, O) =:= d; O =:= export_all -> [O];
        _ -> []
    end || O <- Own]) ++ Defines.

%% A behaviour and a parse transform are compiled before the modules that use them.
compile_order(Files) ->
    Names = #{filename:basename(F, ".erl") => F || F <- Files},
    [map_get(N, Names) || N <- sorted(lists:sort(maps:keys(Names)), #{N => uses(F) || N := F <- Names})].

uses(File) ->
    case re:run(read(File), "^-\\s*(?:behaviou?r\\s*\\(\\s*|compile\\s*\\(\\s*\\[?\\s*\\{\\s*parse_transform\\s*,\\s*)'?(\\w+)", [multiline, global, {capture, all_but_first, list}]) of
        {match, Ns} -> lists:append(Ns);
        nomatch -> []
    end.

%% First what each one needs.
sorted(Names, Needs) ->
    {Order, _} = lists:foldl(fun(N, Acc) -> visit(N, Needs, Acc) end, {[], #{}}, Names),
    lists:reverse(Order).

visit(N, Needs, {Order, Seen}) when is_map_key(N, Needs), not is_map_key(N, Seen) ->
    {Order1, Seen1} = lists:foldl(fun(M, Acc) -> visit(M, Needs, Acc) end, {Order, Seen#{N => true}}, map_get(N, Needs)),
    {[N | Order1], Seen1};
visit(_, _, Acc) -> Acc.

%% The .app of the project, or what rebar3 (src/*.app.src) and erlang.mk (Makefile) make it from.
resource(Name, Ref, Dir) ->
    App = atom_to_list(Name),
    Vsn = fun([C | _] = V) when C >= $0, C =< $9 -> V; (_) -> string:trim(Ref, leading, "v") end,
    case [T || F <- ["ebin/" ++ App ++ ".app", "src/" ++ App ++ ".app.src"], {ok, [T]} <- [file:consult(filename:join(Dir, F))]] of
        [{application, _, Keys} | _] -> {application, Name, lists:keystore(vsn, 1, Keys, {vsn, Vsn(proplists:get_value(vsn, Keys))})};
        [] ->
            Text = case file:read_file(filename:join(Dir, "Makefile")) of
                {ok, B} -> re:replace(B, "\\\\\n", " ", [global, {return, list}]);
                _ -> fail("~ts ~ts has no .app, .app.src nor Makefile: the name is not the one of its application?", [Name, Ref])
            end,
            Value = fun(Key) -> case re:run(Text, ["^", Key, "\\s*[:?+]?=[ \\t]*(.*)$"], [multiline, {capture, all_but_first, list}]) of
                {match, [V]} -> string:trim(hd(string:split(V, "#"))); nomatch -> "" end end,
            Atoms = fun(Key) -> [list_to_atom(W) || W <- string:lexemes(Value(Key), " \t"), hd(W) =/= $$] end,
            Env = case re:run(Text, "define PROJECT_ENV\n(.*?)\nendef", [dotall, {capture, all_but_first, list}]) of {match, [E]} -> term(E); nomatch -> [] end,
            Mod = case {Value("PROJECT_MOD"), filelib:is_regular(filename:join([Dir, "src", App ++ "_app.erl"]))} of
                {"", true} -> [{mod, {list_to_atom(App ++ "_app"), []}}];
                {"", false} -> [];
                {M, _} -> [{mod, {list_to_atom(M), []}}]
            end,
            {application, Name, [{description, Value("PROJECT_DESCRIPTION")}, {vsn, Vsn(Value("PROJECT_VERSION"))}, {registered, Atoms("PROJECT_REGISTERED")},
                {applications, [kernel, stdlib] ++ ((Atoms("LOCAL_DEPS") ++ Atoms("DEPS")) -- [kernel, stdlib])}, {env, Env} | Mod]}
    end.

term(Text) ->
    {ok, Tokens, _} = erl_scan:string(Text ++ "."),
    {ok, Term} = erl_parse:parse_term(Tokens),
    Term.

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
