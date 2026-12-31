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

%% The options of the command.
-type options() :: #{files := [file()], paths := [file()], apps := [atom()], include := [file()], out => file(), start => string(),
    update => true, config => file(), target => Bytes :: pos_integer(), checks => kylix_ks:checks()}.
-type file() :: file:filename_all().
%% Name, address, and tag, branch or commit (with optional subdir for monorepos)
-type dependency() :: {atom(), charlist(), charlist()} | {atom(), charlist(), charlist(), charlist()}.
%% What a -depends has, not checked yet: it should be a dependency().
-type given() :: atom() | number() | bitstring() | [given()] | tuple() | map().
%% Who asked for it. A lower level decides: 1 is the program, 2 the other sources given, and 3 the libraries.
-type declared() :: {Level :: 1..3, file(), given()}.
-type chosen() :: #{atom() => {Level :: 1..3, file(), Url :: charlist(), Ref :: charlist(), Subdir :: charlist(), Commit :: charlist() | local}}.
%% The commit of each dependency, of kylix.lock.
-type lock() :: update | #{dependency() => Commit :: charlist()}.
%% Where the source of a dependency is, and where its modules go.
-type to_install() :: {atom(), Ref :: charlist(), Source :: file(), Out :: file()}.

%% What a module needs to run. Attr is read by programs, as the routes of kylix_flash.
-define(CHUNKS, ["AtU8", "Code", "StrT", "ImpT", "ExpT", "FunT", "LitT", "Line", "Attr", "CInf"]).

-spec usage() -> string().
usage() ->
    "usage: kylix build [options] [folder | program.erl | program.ks | other.beam]...\n"
    "       kylix build [options] --start application\n"
    "       kylix new <name> [--template=cli|web] [--dir <path>]  create a project in the standard layout\n"
    "       kylix erl [-o folder] [--checks Mode] file.ks...    the Erlang of these files (default: build/erl)\n"
    "       kylix grammar check file.kg           whether a grammar is well written\n"
    "       kylix grammar test file.kg text [rule]    what it reads from a text, without its actions\n"
    "       kylix vfs create out.kvfs source...   pack folders/files into a .kvfs virtual filesystem\n"
    "       kylix vfs info file.kvfs              show summary of a .kvfs image\n"
    "       kylix vfs list file.kvfs [dir]        list files in a .kvfs image\n"
    "       kylix vfs read file.kvfs path         print a file from a .kvfs image\n"
    "       kylix vfs mount file.kvfs mountpoint  mount a .kvfs image read-only in Linux (FUSE)\n"
    "       kylix semantic inspect|impact|explain <mod:fun/arity> [root] [--format=json]\n"
    "       kylix semantic impact policy:<mod>:<name> [root]   the routes that a -policy protects\n"
    "       kylix semantic check [root] [--format=json]        what the compiler says, without a build\n"
    "       kylix semantic diff <before> [after]               contracts, types and routes that changed\n"
    "       kylix semantic query <source> [field=value]...     rows of functions, routes, calls, policies...\n"
    "       kylix semantic mcp [root]             start local read-only MCP server over stdio\n"
    "  -o File        the executable (default: the name of the program)\n"
    "  -pa Folder     modules to include; with a .app file, also the priv folder of the application\n"
    "  -I Folder      include files\n"
    "  --app Name     another application to include, called only by a name made at run time\n"
    "  --start Name   start this application, instead of calling main/1 of the first module\n"
    "  --config File  the sys.config of the program\n"
    "  --update       look again for what the names in -depends are, instead of what is in kylix.lock\n"
    "  --target Size  memory for the program, as 8MB. KYLIX_TARGET changes it when it runs\n"
    "  --checks Mode  what the .ks check while they run, of the types with where in a -spec: on, the arguments (the\n"
    "                 default); full, the results too; off, nothing. X is T and X as T are not changed\n".

%% The command. The errors are for people: no stack.
-spec main() -> no_return().
main() ->
    case (try command([unicode:characters_to_binary(A) || A <- init:get_plain_arguments()]) catch throw:Why -> {error, Why} end) of
        {semantic, Code, Out} ->
            %% 3: the check was made and found errors, which are its answer.
            Out === <<>> orelse io:put_chars(Code === 0 orelse Code === 3 ? standard_io : standard_error, Out),
            halt(Code);
        {made, Files} -> [io:format("~ts~n", [F]) || F <- Files], halt(0);
        {ok, #{file := File, size := Size, apps := Apps, unknown := Unknown}} ->
            Unknown === [] orelse io:format(standard_error, "Warning: modules called and not found: ~ts~n", [names(Unknown)]),
            io:format("~ts: ~.1f MB, with ~ts~n", [File, Size / 1.0e6, names(Apps)]),
            halt(0);
        {error, Text} -> io:format(standard_error, "~ts~n", [string:trim(Text)]), halt(1)
    end.

-spec command([string()]) -> {semantic, non_neg_integer(), binary()} | {made, [iodata()]} | {ok, map()} | {error, iodata()}.
command(["semantic", "mcp"]) ->
    ok = kylix_semantic_mcp:serve("."),
    {semantic, 0, <<>>};
command(["semantic", "mcp", Root]) ->
    ok = kylix_semantic_mcp:serve(Root),
    {semantic, 0, <<>>};
command(["semantic" | Args]) ->
    {Code, Out} = kylix_semantic_cli:run(Args),
    {semantic, Code, Out};
command(["erl" | Args]) when Args !== [] -> translate(Args, "build/erl", on);
command(["grammar", "check", File]) ->
    case kylix_grammar:check(read(File)) of ok -> {made, [~f"{{File}}: ok"]}; {error, Errors} -> {error, wrong(File, Errors)} end;
command(["grammar", "test", File, Text | Rule]) when length(Rule) =< 1 ->
    case kylix_grammar:try_it(read(File), Rule === [] ? first : binary_to_atom(hd(Rule)), Text) of
        {ok, Value} -> {made, [~f"{{Value:p}}"]};
        {error, Errors} when is_list(Errors) -> {error, wrong(File, Errors)};
        {error, Error} -> {error, kylix_grammar:format("text", Error)}
    end;
command(["vfs", "create", Out | Sources]) when Sources !== [] ->
    case kylix_vfs:create(Out, Sources) of
        {ok, Size} -> {made, [~f"{{Out}}: {{Size}} bytes"]};
        {error, Reason} -> {error, ~f"{{Out}}: {{Reason:p}}"}
    end;
command(["vfs", "info", File]) ->
    case kylix_vfs:info(File) of
        {ok, #{files := F, dirs := D, size := S, block_size := BS}} ->
            {made, [~f"{{File}}: {{S}} bytes, {{F}} files, {{D}} dirs, block_size={{BS}}"]};
        {error, Reason} -> {error, ~f"{{File}}: {{Reason:p}}"}
    end;
command(["vfs", "list", File | Dir]) when length(Dir) =< 1 ->
    Target = case Dir of [] -> ""; [D] -> D end,
    case kylix_vfs:list(File, Target) of
        {ok, Names} -> {made, Names};
        {error, Reason} -> {error, ~f"{{File}}: {{Reason:p}}"}
    end;
command(["vfs", "read", File, Path]) ->
    case kylix_vfs:read(File, Path) of
        {ok, Bin} -> io:put_chars(Bin), halt(0);
        {error, Reason} -> {error, ~f"{{File}}: {{Reason:p}}"}
    end;
command(["vfs", "mount", File, MountPoint]) ->
    case kylix_vfs:mount(File, MountPoint) of
        ok -> {made, []};
        {error, Reason} -> {error, Reason}
    end;
command(["new" | Args]) -> kylix_new:run(Args);
command(["build" | Args]) -> build(options(Args, #{files => [], paths => [], apps => [], include => []}));
command(_) -> {error, usage()}.

-spec wrong(file(), [{pos_integer(), iodata()}]) -> iodata().
wrong(File, Errors) -> [~f"{{File}}:{{L}}: {{Why}}\n" || {L, Why} <- Errors].

-spec names([atom()]) -> iolist().
names(L) -> lists:join(" ", L.map(A -> atom_to_list(A))).

-spec options([string()], options()) -> options().
options(["-o", F | T], O) -> options(T, O#{out => F});
options(["-pa", D | T], O = #{paths := Ds}) -> options(T, O#{paths := Ds ++ [D]});
options(["-I", D | T], O = #{include := Ds}) -> options(T, O#{include := Ds ++ [D]});
options(["--app", A | T], O = #{apps := As}) -> options(T, O#{apps := As ++ [binary_to_atom(A)]});
options(["--start", A | T], O = #{apps := As}) -> options(T, O#{apps := As ++ [binary_to_atom(A)], start => A});
options(["--update" | T], O) -> options(T, O#{update => true});
options(["--config", F | T], O) -> options(T, O#{config => F});
options(["--target", S | T], O) -> options(T, O#{target => bytes(S)});
options(["--checks", C | T], O) -> options(T, O#{checks => checks(C)});
options(["--strict-types" | _], _) -> fail("--strict-types was removed; typing is now mandatory in all .ks modules without flags");
options([<<"-", _/binary>> = Bad | _], _) -> fail(~f"{{Bad}}: not an option, or its value is missing\n{{usage()}}");
options([F | T], O = #{files := Fs}) -> options(T, O#{files := Fs ++ [F]});
options([], O) -> O.

-spec checks(string()) -> kylix_ks:checks().
checks("full") -> full;
checks("on") -> on;
checks("off") -> off;
checks(C) -> fail(~f"--checks {{C}}: it is full, on or off").

-spec bytes(string()) -> pos_integer().
bytes(S) ->
    case string:to_integer(S) of
        {N, Unit} when is_integer(N), N > 0 ->
            case Unit of "KB" -> N bsl 10; "MB" -> N bsl 20; "GB" -> N bsl 30; _ -> fail(~f"{{S}}: a size is as 512KB, 8MB or 1GB") end;
        _ -> fail(~f"{{S}}: a size is as 512KB, 8MB or 1GB")
    end.

-spec fail(iodata()) -> no_return().
fail(Text) -> throw(unicode:characters_to_list(Text)).

-spec read(file()) -> binary().
read(File) ->
    case file:read_file(File) of {ok, B} -> B; {error, E} -> fail(~f"{{File}}: {{file:format_error(E)}}") end.

%% -------------------------------------------------------------------
%% What Goes In
%% -------------------------------------------------------------------

-spec build(options()) -> {ok, #{file := file(), size := non_neg_integer(), apps := [atom()], unknown := [module()]}}.
build(O = #{files := Files0, paths := Paths0, apps := Named, include := Include0}) ->
    {Auto, Root} = case {Files0, start in O} of
        {[], false} -> {true, ~s"."};
        {[One], false} ->
            Dir = unicode:characters_to_list(One),
            case filelib:is_dir(Dir) of true -> {true, Dir}; false -> {false, ~s"."} end;
        _ -> {false, ~s"."}
    end,
    IsStd = Auto andalso is_standard_layout(Root),
    IsStd andalso check_layout_conflicts(Root),
    Files = case Auto of
        true -> discover_sources(Root);
        false -> [unicode:characters_to_list(F) || F <- Files0]
    end,
    Paths = [unicode:characters_to_list(D) || D <- Paths0] ++ (Auto ? erl_libs_paths() : []),
    ProjIncludes = case {Auto, IsStd} of
        {true, true} -> [from D in [filename:join(Root, ~s"include"), filename:join([Root, ~s"src", ~s"main", ~s"kylix"])] where filelib:is_dir(D) select D];
        {true, false} -> [from D in [filename:join(Root, ~s"include"), filename:join(Root, ~s"src")] where filelib:is_dir(D) select D];
        _ -> []
    end,
    Include = [unicode:characters_to_list(D) || D <- Include0] ++ ProjIncludes,
    [filelib:is_dir(D) orelse fail(~f"{{D}}: not a folder") || D <- Paths],
    Files === [] andalso start not in O andalso fail("nothing to start: give a folder, a module with main/1, or --start"),
    Files.foreach(F -> conflict(F)),
    [case code:add_pathz(unicode:characters_to_list(filename:absname(D))) of true -> ok; _ -> fail(~f"{{D}}: not a folder of modules") end || D <- Paths],
    LockFile = filename:join(case Auto of true -> Root; false -> case Files of [F1 | _] -> filename:dirname(F1); [] -> "." end end, "kylix.lock"),
    Lock = case O of #{update := true} -> update; _ -> read_lock(LockFile) end,
    %% The program may need the include files of what it depends on, so those come before it is compiled.
    Deps0 = depend([{L, F, D} || {L, F} <- lists:zip([1 || _ <- lists:sublist(Files, 1)] ++ [2 || _ <- lists:nthtail(min(1, length(Files)), Files)], Files),
        D <- declared(F, Include)], #{}, Lock),
    %% Add include folders of installed dependencies so -include_lib works across deps.
    DepIncludes = dep_include_paths(),
    Own0 = [module(F, Include ++ DepIncludes, maps:get(checks, O, on)) || F <- (Auto ? compile_order(Files) : Files)],
    ProjApp = Auto ? project_app(Root) : none,
    DefaultOut = case ProjApp of {ok, AppName, _} -> atom_to_list(AppName); none -> none end,
    Own = Auto ? put_main_first(Own0, maps:get(out, O, DefaultOut)) : Own0,
    Main = case {O, Own} of
        {#{start := App}, _} -> ["-s", "kylix_boot", "start", App];
        {_, [{M, Beam} | _]} ->
            {ok, {M, [{exports, Exports}]}} = beam_lib:chunks(Beam, [exports]),
            {main, 1} in Exports orelse fail(~f"{{M}} does not export main/1"),
            []
    end,
    {Folders, Loose} = lists:partition(D -> filelib:wildcard(~s"*.app", D) !== [], Paths),
    Given = [from D in Folders, A in filelib:wildcard(~s"*.app", D) select list_to_atom(filename:basename(A, ~s".app"))],
    Written = Own ++ [module(filename:join(D, F), [], on) || D <- Loose, F <- filelib:wildcard(~s"*.beam", D)],
    ExplicitTemplates = [templates(M, resolve_dir(Root, Dir)) || {M, Beam} <- Written, {templates, Dir} <- attributes(Beam)],
    StdTemplatesDir = filename:join([Root, ~s"src", ~s"main", ~s"resources", ~s"templates"]),
    StdTemplates = case IsStd andalso ExplicitTemplates === [] andalso filelib:is_dir(StdTemplatesDir) of
        true ->
            case kylix_template:compile(kylix_project_templates, kylix_template:files(StdTemplatesDir)) of
                {ok, kylix_project_templates, TBeam} -> [{kylix_project_templates, TBeam}];
                {error, #{file := TFile} = TErr} -> fail(kylix_template:format(TErr#{file := unicode:characters_to_binary(filename:join(StdTemplatesDir, TFile))}))
            end;
        false -> []
    end,
    Modules = Written ++ ExplicitTemplates ++ StdTemplates,
    Called = lists:usort([I || B <- [B || {_, B} <- Modules] ++ [read(filename:join(D, F)) || D <- Folders, F <- filelib:wildcard(~s"*.beam", D)], I <- imports(B)]),
    %% Then what the libraries that it calls depend on.
    InFolders = [{case O of #{start := A} -> list_to_atom(unicode:characters_to_list(A)) in [list_to_atom(filename:basename(X, ~s".app")) || X <- filelib:wildcard(~s"*.app", D)]; _ -> false end,
        filename:join(D, F)} || D <- Folders, F <- filelib:wildcard(~s"*.beam", D)],
    Deps1 = depend([{2, F, D} || D0 <- Loose, F <- filelib:wildcard(~s"*.beam", D0), D <- attribute(read(filename:join(D0, F)))]
        ++ [{Started ? 1 : 3, F, D} || {Started, F} <- InFolders, D <- attribute(read(F))], Deps0, Lock),
    Deps = depend(libraries(Called, []), Deps1, Lock),
    write_lock(LockFile, Deps),
    ProjAppName = case ProjApp of {ok, AN, _} -> AN; none -> none end,
    ProjExtraApps = case ProjApp of {ok, _, Keys} -> proplists:get_value(applications, Keys, []); none -> [] end,
    Places = [{M, code:which(M)} || M <- Called, not lists:keymember(M, 1, Modules)],
    %% kylix.app does not have among its applications what only some of its modules call, as crypto and inets: these are the ones
    %% that this program reaches. The compiler has its own rule.
    Reached = through_kylix(Called ++ store_providers(Modules, filename:join([Root, ~s"src", ~s"main", ~s"resources"])), []),
    ByKylix = lists:usort([A || M <- Reached, {ok, A} <- [application_of(code:which(M))], A not in [kylix, compiler, parsetools]]),
    Apps0 = applications([kernel, stdlib] ++ ProjExtraApps ++ Given ++ Named ++ maps:keys(Deps) ++ lists:usort([A || {_, P} <- Places, {ok, A} <- [application_of(P)]]) ++ ByKylix, uses_compiler(Modules, Folders), []),
    Apps = [A || A <- Apps0, A !== ProjAppName],
    BaseOutName = case ProjApp of {ok, AN2, _} -> atom_to_list(AN2); none -> case Own of [{M1, _} | _] -> atom_to_list(M1); [] -> maps:get(start, O) end end,
    DefaultOutPath = IsStd ? filename:join([Root, ~s"build", BaseOutName]) : BaseOutName,
    Out = maps:get(out, O, DefaultOutPath),
    {Config, ConfigFlags} = case O of
        #{config := C} -> {[{"sys.config", config(C)}], ["-config", "/@kylix/sys"]};
        _ -> {[], []}
    end,
    Start = case Main of [] -> ["-s", "kylix_boot", "main"]; _ -> Main end,
    %% The name of the module is the first argument of kylix_boot:main/0. Those of the program follow.
    First = case {Main, Own} of {[], [{M2, _} | _]} -> [atom_to_list(M2)]; _ -> [] end,
    Args = ["-noshell", "-boot", "no_dot_erlang"] ++ ConfigFlags ++ Start ++ ["-extra"] ++ First,
    StdResourcesDir = filename:join([Root, ~s"src", ~s"main", ~s"resources"]),
    HasStdResources = IsStd andalso filelib:is_dir(StdResourcesDir),
    {ProgDir, ProgAppFile} = case ProjApp of
        {ok, PName, PKeys} ->
            PModList = lists:sort([M || {M, _} <- Modules]),
            PAppTerm = {application, PName, lists:keystore(modules, 1, PKeys, {modules, PModList})},
            PAppBin = unicode_binary(io_lib:format("~tp.~n", [PAppTerm])),
            {atom_to_list(PName), [{~f"lib/{{PName}}/ebin/{{PName}}.app", PAppBin}]};
        none when HasStdResources, Own !== [] ->
            [{FirstMod, _} | _] = Own,
            PModList = lists:sort([M || {M, _} <- Modules]),
            PAppTerm = {application, FirstMod, [{description, "Kylix application"}, {vsn, "0.1.0"}, {modules, PModList}, {registered, []}, {applications, [kernel, stdlib]}]},
            PAppBin = unicode_binary(io_lib:format("~tp.~n", [PAppTerm])),
            {atom_to_list(FirstMod), [{~f"lib/{{FirstMod}}/ebin/{{FirstMod}}.app", PAppBin}]};
        none ->
            {"program", []}
    end,
    StdPrivFiles = HasStdResources ? standard_priv_files(StdResourcesDir, ProgDir) : [],
    [filelib:is_regular(filename:join(StdResourcesDir, R)) andalso HasStdResources
        orelse fail(IsStd ? ~f"{{M}}: there is no {{R}} in src/main/resources, that its -configfile({{N}}) reads"
            : ~f"{{M}}: -configfile({{N}}) reads {{R}}, of src/main/resources: run kylix build in the folder of the project, without the names of the files") || {M, Beam} <- Own, {kylix_configfile, Rs} <- attributes(Beam), {N, R} <- Rs],
    DbManifest = db_driver_manifest(Reached, Files, ProgDir),
    Content = [{"args", lists:join("\n", Args)}, {"bin/no_dot_erlang.boot", read(filename:join([code:root_dir(), "bin", "no_dot_erlang.boot"]))}] ++ Config
        ++ ProgAppFile
        ++ [{~f"lib/{{ProgDir}}/ebin/{{M}}.beam", strip(B)} || {M, B} <- Modules]
        ++ StdPrivFiles
        ++ DbManifest
        ++ [File || {M, Beam} <- Written, {static, Dir} <- attributes(Beam), File <- static(M, resolve_dir(Root, Dir))]
        ++ (IsStd ? standard_static_assets(Root) : embedded_assets(Root))
        ++ lists:append([application_files(A) || A <- Apps]),
    Size = write(Out, Content, maps:get(target, O, 0)),
    ReportApps = case ProjAppName of none -> Apps; _ -> [ProjAppName | Apps] end,
    {ok, #{file => Out, size => Size, apps => ReportApps, unknown => [M || {M, non_existing} <- Places]}}.

%% Standard project layout detector (#183): recognized automatically by src/main/kylix.
-spec is_standard_layout(file()) -> boolean().
is_standard_layout(Root) ->
    filelib:is_dir(filename:join([Root, ~s"src", ~s"main", ~s"kylix"])).

-spec check_layout_conflicts(file()) -> ok.
check_layout_conflicts(Root) ->
    LegacySrc = filelib:wildcard(~s"src/*.ks", Root) ++ filelib:wildcard(~s"src/*.erl", Root),
    case LegacySrc of
        [] -> ok;
        [First | _] ->
            fail(~f"layout conflict: found {{First}} alongside src/main/kylix/. Move production sources into src/main/kylix/ or remove src/main/kylix/ to use the legacy layout")
    end.

%% Project auto-discovery when `kylix build` or `kylix build <dir>` is invoked.
-spec discover_sources(file()) -> [charlist()].
discover_sources(Root) ->
    Prefix = fun(Pattern) ->
        case Root of
            ~s"." -> filelib:wildcard(Pattern);
            _ -> [filename:join(Root, F) || F <- filelib:wildcard(Pattern, Root)]
        end
    end,
    case is_standard_layout(Root) of
        true ->
            %% Production sources ONLY: never src/test/** or src/main/frontend/**
            Ks = lists:usort(Prefix(~s"src/main/kylix/*.ks") ++ Prefix(~s"src/main/kylix/**/*.ks")),
            KsBases = sets:from_list([filename:rootname(F) || F <- Ks]),
            Erl = [F || F <- lists:usort(Prefix(~s"src/main/kylix/*.erl") ++ Prefix(~s"src/main/kylix/**/*.erl")),
                not sets:is_element(filename:rootname(F), KsBases), not kylix_ks:is_made(F)],
            Ks ++ Erl;
        false ->
            Ks = lists:usort(Prefix(~s"src/*.ks") ++ Prefix(~s"src/**/*.ks") ++ Prefix(~s"frontend/controllers/*.ks")),
            KsBases = sets:from_list([filename:rootname(F) || F <- Ks]),
            Erl = [F || F <- lists:usort(Prefix(~s"src/*.erl") ++ Prefix(~s"src/**/*.erl")),
                not sets:is_element(filename:rootname(F), KsBases), not kylix_ks:is_made(F)],
            Ks ++ Erl
    end.

%% The providers of Kylix that the stores of -kv have (#253), and the sessions (#255), for what they need. They are in the section
%% kv and in security.session of a file of -configfile; one that comes from the environment may be any of them.
-spec store_providers([{module(), binary()}], file()) -> [module()].
store_providers(Modules, ResDir) ->
    case [1 || {_, Beam} <- Modules, {kylix_configfile, _} <- attributes(Beam)] of
        [] -> [];
        _ ->
            Files = [filename:join(ResDir, R) || {_, Beam} <- Modules, {kylix_configfile, Rs} <- attributes(Beam), {_, R} <- Rs],
            %% JSON is YAML too.
            Given = [G || F <- Files, {ok, Text} <- [file:read_file(F)], {ok, #{} = G} <- [kylix_yaml:decode(Text)]],
            Sections = lists:append([maps:values(Kv) || #{"kv" := #{} = Kv} <- Given]) ++ [Session || #{"security" := #{"session" := Session}} <- Given],
            Names = [Name || #{"provider" := Name} <- Sections, is_binary(Name)],
            [M || {Name, M} <- [{"sqlite", kylix_kv_sqlite}, {"redis", kylix_kv_redis}, {"distributed", kylix_kv_distributed}], lists:any(N -> N === Name orelse binary:match(N, "${") !== nomatch, Names)]
    end.

%% Compile-time DB driver manifest (#166 Stage A): emitted only when the application gets to kylix_db, by itself or through a
%% library of Kylix. The local accounts have their SQLite, whatever the database of the application is.
-spec db_driver_manifest([module()], [charlist()], file()) -> [{file(), binary()}].
db_driver_manifest(Reached, Files, ProgDir) ->
    case lists:member(kylix_db, Reached) of
        false -> [];
        true ->
            Manifest = case kylix_native_deps:analyze_project(Files, #{}) of
                {ok, Findings} ->
                    case kylix_native_deps:resolve(Findings, #{}) of
                        {ok, #{drivers := Named}} when Named !== [] ->
                            Drivers = lists:usort([sqlite || kylix_local_store in Reached orelse kylix_kv_sqlite in Reached] ++ Named),
                            ManifestBin = unicode_binary(io_lib:format("~tp.~n", [#{drivers => Drivers}])),
                            [{~f"lib/{{ProgDir}}/priv/kylix_db_drivers.term", ManifestBin}];
                        _ -> []
                    end;
                _ -> []
            end,
            Helper = case kylix_db_port:helper_path() of
                {ok, ExePath} ->
                    [{~f"lib/kylix-1.0.5/priv/bin/kylix-db-helper", read(ExePath)}];
                error -> []
            end,
            Manifest ++ Helper
    end.

%% Pack src/main/resources/** into lib/<ProgDir>/priv/** (preserving placeholders in application.yaml).
-spec standard_priv_files(file(), file()) -> [{file(), binary()}].
standard_priv_files(ResDir, ProgDir) ->
    Files = safe_walk_files(ResDir),
    [{filename:join([~s"lib", ProgDir, ~s"priv", unicode:characters_to_list(Rel)]), Data}
        || {Rel, Data} <- lists:sort(maps:to_list(Files))].

%% Pack src/main/resources/static/** merged with optional build/generated-resources/static/** into static/**.
-spec standard_static_assets(file()) -> [{file(), binary()}].
standard_static_assets(Root) ->
    HandDir = filename:join([Root, ~s"src", ~s"main", ~s"resources", ~s"static"]),
    GenDir = filename:join([Root, ~s"build", ~s"generated-resources", ~s"static"]),
    HandFiles = filelib:is_dir(HandDir) ? safe_walk_files(HandDir) : #{},
    GenFiles = filelib:is_dir(GenDir) ? safe_walk_files(GenDir) : #{},
    Merged = maps:fold(fun(K, V, Acc) ->
        case maps:find(K, Acc) of
            {ok, Existing} when Existing =/= V ->
                fail(~f"static asset collision on {{K}}: both src/main/resources/static and build/generated-resources/static define different contents");
            _ -> Acc#{K => V}
        end
    end, HandFiles, GenFiles),
    case map_size(Merged) =:= 0 of
        true -> [];
        false ->
            [{filename:join([~s"static", unicode:characters_to_list(Name)]), Data}
                || {Name, Data} <- lists:sort(maps:to_list(maps:merge(compressed(Merged), Merged)))]
    end.

%% Safe recursive file collector that rejects symlink escapes outside RootDir.
-spec safe_walk_files(file()) -> #{binary() => binary()}.
safe_walk_files(RootDir) ->
    AbsRoot = filename:absname(unicode:characters_to_list(RootDir)),
    All = filelib:wildcard(~s"**", AbsRoot),
    lists:foldl(fun(Rel, Acc) ->
        Full = filename:join(AbsRoot, Rel),
        case file:read_link_info(Full) of
            {ok, Info} when element(3, Info) === symlink ->
                fail(~f"{{Full}}: symlinks are not allowed inside packaged resources");
            {ok, Info} when element(3, Info) === regular ->
                Acc#{unicode:characters_to_binary(Rel) => read(Full)};
            _ -> Acc
        end
    end, #{}, lists:sort(All)).

-spec resolve_dir(file(), file()) -> file().
resolve_dir(~s".", Dir) -> Dir;
resolve_dir(Root, Dir) ->
    D = unicode:characters_to_list(Dir),
    case filename:pathtype(D) of
        absolute -> Dir;
        _ ->
            Cand = filename:join(Root, D),
            case filelib:is_dir(Cand) of true -> Cand; false -> Dir end
    end.

-spec project_app(file()) -> {ok, atom(), [{atom(), given()}]} | none.
project_app(Root) ->
    Cands = case is_standard_layout(Root) of
        true ->
            filelib:wildcard(filename:join([Root, ~s"src", ~s"main", ~s"kylix", ~s"*.app.src"]))
                ++ filelib:wildcard(filename:join([Root, ~s"src", ~s"main", ~s"kylix", ~s"*.app.src.script"]));
        false ->
            filelib:wildcard(filename:join([Root, ~s"src", ~s"*.app.src"]))
                ++ filelib:wildcard(filename:join([Root, ~s"src", ~s"*.app.src.script"]))
                ++ filelib:wildcard(filename:join([Root, ~s"ebin", ~s"*.app"]))
    end,
    case Cands of
        [File | _] ->
            case read_app_term(File) of
                {ok, {application, Name, Keys}} -> {ok, Name, Keys};
                _ -> none
            end;
        [] -> none
    end.

-spec read_app_term(file()) -> {ok, {application, atom(), [{atom(), given()}]}} | error.
read_app_term(File) ->
    case lists:suffix(~s".script", unicode:characters_to_list(File)) of
        true ->
            case file:script(File, [{'SCRIPT', unicode:characters_to_list(File)}, {'CONFIG', []}]) of
                {ok, [{application, _, _} = App]} -> {ok, App};
                {ok, {application, _, _} = App} -> {ok, App};
                _ -> error
            end;
        false ->
            case file:consult(File) of
                {ok, [{application, _, _} = App]} -> {ok, App};
                _ -> error
            end
    end.

-spec dep_include_paths() -> [charlist()].
dep_include_paths() ->
    lists:usort([Inc || P <- code:get_path(), is_list(P), filename:basename(P) === ~s"ebin",
        Inc <- [filename:join(filename:dirname(P), ~s"include"), filename:dirname(filename:dirname(P))],
        filelib:is_dir(Inc)]).

-spec erl_libs_paths() -> [charlist()].
erl_libs_paths() ->
    case os:getenv(~s"ERL_LIBS") of
        false -> [];
        Value ->
            Dirs = string:lexemes(Value, ~s":"),
            lists:usort([D || Base <- Dirs, D <- filelib:wildcard(filename:join([Base, ~s"*", ~s"ebin"])), filelib:is_dir(D)])
    end.

-spec put_main_first([{module(), binary()}], none | file()) -> [{module(), binary()}].
put_main_first(Mods, OutOpt) ->
    Preferred = case OutOpt of
        none -> none;
        OutPath -> binary_to_atom(unicode:characters_to_binary(filename:basename(OutPath)))
    end,
    ExportsOf = fun({_, Beam}) ->
        case beam_lib:chunks(Beam, [exports]) of
            {ok, {_, [{exports, Exports}]}} -> Exports;
            _ -> []
        end
    end,
    HasMain = fun(Entry) -> {main, 1} in ExportsOf(Entry) end,
    case lists:partition(HasMain, Mods) of
        {[], Rest} -> Rest;
        {Mains, Rest} ->
            Score = fun({M, _} = E) ->
                Ex = ExportsOf(E),
                {M === Preferred ? 0 : 1, {start, 2} in Ex ? 0 : 1, M}
            end,
            Sorted = lists:sort(fun(A, B) -> Score(A) =< Score(B) end, Mains),
            Sorted ++ Rest
    end.

%% Automatically embeds local static/ and templates/ folders into the binary's /@kylix virtual filesystem.
-spec embedded_assets(file()) -> [{file(), binary()}].
embedded_assets(Root) ->
    StaticDir = filename:join(Root, ~s"static"),
    TemplatesDir = filename:join(Root, ~s"templates"),
    Static = case filelib:is_dir(StaticDir) of
        true ->
            Files = kylix_template:files(StaticDir),
            [{filename:join([~s"static", unicode:characters_to_list(Name)]), Data} || {Name, Data} <- lists:sort(maps:to_list(maps:merge(compressed(Files), Files)))];
        false -> []
    end,
    Templates = case filelib:is_dir(TemplatesDir) of
        true ->
            TFiles = kylix_template:files(TemplatesDir),
            [{filename:join([~s"templates", unicode:characters_to_list(Name)]), Data} || {Name, Data} <- lists:sort(maps:to_list(TFiles))];
        false -> []
    end,
    Static ++ Templates.

%% What kylix_flash uses in the place of -templates("folder") and -static("folder") of a module. The folders are
%% looked for from where the command runs, as those of -pa.
-spec templates(module(), file()) -> {module(), Beam :: binary()}.
templates(M, Dir) ->
    Name = list_to_atom(unicode:characters_to_list([atom_to_list(M), "_templates"])),
    case kylix_template:compile(Name, folder(M, Dir)) of
        {ok, Name, Beam} -> {Name, Beam};
        {error, #{file := File} = E} -> fail(kylix_template:format(E#{file := unicode:characters_to_binary(filename:join(Dir, File))}))
    end.

-spec static(module(), file()) -> [{file(), binary()}].
static(M, Dir) ->
    Files = folder(M, Dir),
    [{filename:join(["lib", "program", "static", atom_to_list(M), unicode:characters_to_list(Name)]), Data} || {Name, Data} <- lists:sort(maps:to_list(maps:merge(compressed(Files), Files)))].

%% x.css.gz for x.css, that Flash gives to who accepts it, when it is a text and gets smaller.
-spec compressed(kylix_template:files()) -> kylix_template:files().
compressed(Files) ->
    #{<<Name/binary, ".gz">> => Gz || Name := Data <- Files, byte_size(Data) >= 1024,
        string:lowercase(filename:extension(Name)) in [".html", ".css", ".js", ".txt", ".json", ".svg", ".xml", ".csv", ".md"],
        Gz <- [zlib:gzip(Data)], byte_size(Gz) < byte_size(Data)}.

-spec folder(module(), file()) -> kylix_template:files().
folder(M, Dir) ->
    filelib:is_dir(Dir) orelse fail(~f"{{M}}: there is no folder {{Dir}}, from here"),
    kylix_template:files(Dir).

%% A module, compiled here if it is source. An error of types does not become an executable.
-spec module(file(), [file()], kylix_ks:checks()) -> {module(), Beam :: binary()}.
module(File, Include, Checks) ->
    Ext = unicode:characters_to_binary(filename:extension(File)),
    Beam = case Ext of
        Source when Source in [".erl", ".ks"] ->
            %% In a .ks the lines are the ones of the file, but not the columns.
            Options = [binary, report, type_errors | [{error_location, line} || Source === ".ks"]],
            case with_erlang(File, Checks, (F, Is) -> compile:file(unicode:characters_to_list(F), Options ++ [{i, unicode:characters_to_list(D)} || D <- Is ++ Include])) of
                {ok, _, B} -> B;
                _ -> fail(~f"{{File}} was not compiled")
            end;
        _ -> read(File)
    end,
    case beam_lib:info(Beam) of
        [{binary, _} | _] = Info -> {proplists:get_value(module, Info), Beam};
        _ -> fail(~f"{{File}} is not a module")
    end.

%% A .ks becomes Erlang in a temporary file. F has it, and where the include files of the source are.
-spec with_erlang(file(), kylix_ks:checks(), (file, Include: [file]) -> Result) -> Result.
with_erlang(File, Checks, F) ->
    case unicode:characters_to_binary(filename:extension(File)) of
        ".ks" ->
            Dir = filename:join(variable("TMPDIR") ?? "/tmp", ~f"kylix-{{os:getpid()}}"),
            To = filename:join(Dir, ~f"{{filename:basename(File, \".ks\")}}.erl"),
            defer file:del_dir_r(Dir),
            ok = filelib:ensure_dir(To),
            ok = file:write_file(To, erlang_of(File, Checks)),
            F(To, [filename:dirname(File)]);
        _ -> F(File, [])
    end.

-spec erlang_of(file(), kylix_ks:checks()) -> binary().
erlang_of(File, Checks) ->
    case kylix_ks:file(File, #{checks => Checks}) of
        {ok, Text} -> Text;
        {error, {L, C, Why}} -> fail(~f"{{File}}:{{L}}:{{C}}: {{Why}}")
    end.

%% name.ks and name.erl would be the same module.
-spec conflict(file()) -> false | no_return().
conflict(File) ->
    Other = ~f"{{filename:rootname(File)}}.erl",
    unicode:characters_to_binary(filename:extension(File)) === ".ks" andalso filelib:is_regular(Other) andalso not kylix_ks:is_made(Other.to_charlist()) andalso
        fail(~f"{{File}} and {{Other}} are the same module: keep one of them").

%% The command kylix erl.
-spec translate([string()], file(), kylix_ks:checks()) -> {made, [file()]}.
translate(["-o", Dir | Files], _, Checks) when Files !== [] -> translate(Files, Dir, Checks);
translate(["--checks", C | Files], Dir, _) when Files !== [] -> translate(Files, Dir, checks(C));
translate(["--strict-types" | _], _, _) -> fail("--strict-types was removed; typing is now mandatory in all .ks modules without flags");
translate(Files, Dir, Checks) ->
    [unicode:characters_to_binary(filename:extension(F)) === ".ks" orelse fail(~f"{{F}}: not a .ks\n{{usage()}}") || F <- Files],
    Files.foreach(F -> conflict(F)),
    Made = [{filename:join(Dir, ~f"{{filename:basename(F, \".ks\")}}.erl"), erlang_of(F, Checks)} || F <- Files],
    {made, [begin
        filelib:is_regular(To) andalso not kylix_ks:is_made(To) andalso fail(~f"{{To}} was not made by kylix erl: it stays as it is"),
        maybe
            ok ?= filelib:ensure_dir(To),
            ok ?= file:write_file(To, Text)
        else {error, E} -> fail(~f"{{To}}: {{file:format_error(E)}}") end,
        To
    end || {To, Text} <- Made]}.

-spec imports(binary()) -> [module()].
imports(Beam) ->
    {ok, {_, [{imports, Is}]}} = beam_lib:chunks(Beam, [imports]),
    lists:usort([M || {M, _, _} <- Is]).

%% The application of a module of an installation: .../lib/name-version/ebin/module.beam.
-spec application_of(file() | atom()) -> {ok, atom()} | none.
application_of(Path) when is_list(Path) ->
    case filelib:wildcard(unicode:characters_to_list(filename:join(filename:dirname(Path), ~s"*.app"))) of
        [App] -> {ok, list_to_atom(filename:basename(App, ~s".app"))};
        _ -> none
    end;
application_of(_) -> none.

%% With those that they depend on, in the order found.
-spec applications([atom()], Compiler :: boolean(), [atom()]) -> [atom()].
applications([], _, Seen) -> Seen.reverse();
applications([erts | T], Compiler, Seen) -> applications(T, Compiler, Seen);
applications([A | T], Compiler, Seen) ->
    case A in Seen of
        true -> applications(T, Compiler, Seen);
        false ->
            {ok, [{application, _, Props}]} = file:consult(app_file(A)),
            Optional = proplists:get_value(optional_applications, Props, []),
            Needs = proplists:get_value(applications, Props, []) ++ proplists:get_value(included_applications, Props, []),
            applications(T ++ [N || N <- Needs, A === kylix andalso N === compiler ? Compiler : N not in Optional orelse code:where_is_file(unicode:characters_to_list([atom_to_list(N), ".app"])) !== non_existing], Compiler, [A | Seen])
    end.

%% The libraries of Kylix call the compiler only for these: a grammar or templates that become a module while the program
%% runs. A site has its templates ready, if its module declares them; the option templates may be another folder.
-spec uses_compiler([{module(), binary()}], [file()]) -> boolean().
uses_compiler(Modules, Folders) ->
    lists:any(fun(Beam) ->
        {ok, {_, [{imports, Is}, {atoms, Atoms}]}} = beam_lib:chunks(Beam, [imports, atoms]),
        lists:any(({M, F, _}) -> M in [compile, kylix_build] orelse M in [kylix_grammar, kylix_template] andalso F in [load, compile], Is)
            orelse lists:keymember(kylix_flash, 1, Is) andalso lists:keymember(templates, 2, Atoms)
    end, [B || {_, B} <- Modules] ++ [read(filename:join(D, F)) || D <- Folders, F <- filelib:wildcard(binary_to_list("*.beam"), unicode:characters_to_list(D))]).

-spec app_file(atom()) -> file().
app_file(A) ->
    case code:where_is_file(unicode:characters_to_list([atom_to_list(A), ".app"])) of
        non_existing -> fail(~f"application {{A}} not found: give its folder with -pa, or declare it with -depends");
        File -> File
    end.

-spec application_files(atom()) -> [{file(), binary()}].
application_files(A) ->
    File = app_file(A),
    Ebin = filename:dirname(File),
    Dir = filename:dirname(filename:absname(Ebin)),
    Name = ~f"lib/{{filename:basename(Dir)}}",
    %% The programs of os_mon are the virtual machine; kylix-db-helper is only bundled when kylix_db is called.
    Priv = [F || A !== os_mon, F <- filelib:wildcard(binary_to_list("priv/**"), unicode:characters_to_list(Dir)),
        filelib:is_regular(filename:join(Dir, F)),
        not (A === kylix andalso filename:basename(F) === ~s"kylix-db-helper")],
    [{~f"{{Name}}/ebin/{{filename:basename(File)}}", read(File)}]
        ++ [{~f"{{Name}}/ebin/{{F}}", strip(read(filename:join(Ebin, F)))} || F <- filelib:wildcard(binary_to_list("*.beam"), unicode:characters_to_list(Ebin))]
        ++ [{~f"{{Name}}/{{F}}", read(filename:join(Dir, F))} || F <- Priv].

-spec config(file()) -> binary().
config(File) ->
    case file:consult(File) of
        {ok, [L]} when is_list(L) -> read(File);
        {ok, _} -> fail(~f"{{File}}: a sys.config is one list");
        {error, E} -> fail(~f"{{File}}: {{file:format_error(E)}}")
    end.

-spec strip(binary()) -> binary().
strip(Beam) ->
    {ok, _, Chunks} = beam_lib:all_chunks(Beam),
    {ok, New} = beam_lib:build_module([C || {Id, _} = C <- Chunks, unicode:characters_to_binary(Id) in ?CHUNKS]),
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
-spec depend([declared()], chosen(), lock()) -> chosen().
depend([], Chosen, _) -> Chosen;
depend(Declared, Chosen, Lock) ->
    {New, All} = choose(lists:sort(({A, _, _}, {B, _, _}) -> A =< B, Declared), Chosen, Lock, []),
    install(New.reverse()),
    All.

-spec choose([declared()], chosen(), lock(), [to_install()]) -> {[to_install()], chosen()}.
choose([], Chosen, _, New) -> {New, Chosen};
choose([{Level, File, D0} | T], Chosen, Lock, New) ->
    D = norm_dep(D0),
    is_dependency(D) orelse fail(~f"{{File}}: -depends has {{D0:p}}, and not {name, \"https://address\", \"tag, branch or commit\"}"),
    {Name, Url, Ref, Subdir} = D,
    case Chosen of
        #{Name := {_, _, _, _, _, local}} -> choose(T, Chosen, Lock, New);
        #{Name := {_, _, Url, Ref, Subdir, _}} -> choose(T, Chosen, Lock, New);
        #{Name := {Level1, File1, Url1, Ref1, _, _}} when Level1 < Level ->
            io:format(standard_error, "Warning: ~ts ~ts (~ts) is used, but ~ts asks for ~ts~n", [Name, version(Url1, Url, Ref1), File1, File, version(Url, Url1, Ref)]),
            choose(T, Chosen, Lock, New);
        #{Name := {_, File1, Url1, Ref1, _, _}} ->
            Choice = io_lib:format("{~tw, \"~ts\", \"~ts\"}", [Name, Url1, Ref1]),
            fail(~f"two versions of {{Name}}: {{version(Url1, Url, Ref1)}} in {{File1}}, and {{version(Url, Url1, Ref)}} in {{File}}\nChoose one in the program: -depends([{{Choice}}]).");
        _ ->
            case code:where_is_file(unicode:characters_to_list([atom_to_list(Name), ".app"])) of
                non_existing ->
                    {Commit, RepoDir} = source(Name, Url, Ref, Subdir, Lock),
                    Source = case Subdir of [] -> RepoDir; _ -> filename:join(RepoDir, Subdir) end,
                    Out = filename:join([filename:dirname(RepoDir), ~f"otp{{erlang:system_info(otp_release)}}", atom_to_list(Name)]),
                    %% What it declares itself.
                    More = [{3, F, D1} || F <- filelib:wildcard(unicode:characters_to_list(filename:join(Source, "src/**/*.{erl,ks}"))), D1 <- declared(F, [])],
                    choose(T ++ More, Chosen#{Name => {Level, File, Url, Ref, Subdir, Commit}}, Lock, [{Name, Ref, Source, Out} | New]);
                _ -> choose(T, Chosen#{Name => {Level, File, Url, Ref, Subdir, local}}, Lock, New)
            end
    end.

-spec norm_dep(given()) -> given().
norm_dep({Name, Url, Ref}) -> {Name, Url, Ref, ~s""};
norm_dep({Name, Url, Ref, Subdir}) -> {Name, Url, Ref, Subdir};
norm_dep(Other) -> Other.

%% The address too, when it is not the same.
-spec version(Url :: charlist(), Other :: charlist(), Ref :: charlist()) -> iolist().
version(Url, Url, Ref) -> Ref;
version(Url, _, Ref) -> [Ref, " of ", Url].

%% The name goes into a path, and the others into the arguments of git.
-spec is_dependency(given()) -> boolean().
is_dependency({Name, Url, Ref, Subdir}) ->
    is_atom(Name) andalso io_lib:char_list(Url) andalso io_lib:char_list(Ref) andalso io_lib:char_list(Subdir) andalso
        re:run(atom_to_list(Name), "^[a-z][a-zA-Z0-9_]*$", [{capture, none}]) === match andalso
        re:run(Url, "^(https://|ssh://|file://|git@|/)[^\\s]+$", [{capture, none}]) === match andalso
        re:run(Ref, "^[a-zA-Z0-9_][^\\s:]*$", [{capture, none}]) === match andalso
        (Subdir === [] orelse re:run(Subdir, "^[a-zA-Z0-9_.-]+(/[a-zA-Z0-9_.-]+)*$", [{capture, none}]) === match andalso string:find(Subdir, "..") === nomatch);
is_dependency(_) -> false.

%% The attribute in a source, that may not compile yet, or in a module.
-spec declared(file(), [file()]) -> [given()].
declared(File, Include) ->
    case unicode:characters_to_binary(filename:extension(File)) of
        Source when Source in [".erl", ".ks"] ->
            Text = read(File),
            case binary:match(Text, "-depends") of
                nomatch -> [];
                _ ->
                    {ok, Forms} = with_erlang(File, on, (F, Is) -> epp:parse_file(unicode:characters_to_list(F), [{includes, [unicode:characters_to_list(D) || D <- Is ++ Include]}])),
                    lists:append([list(D) || {attribute, _, depends, D} <- Forms])
            end;
        _ -> attribute(read(File))
    end.

-spec attribute(binary()) -> [given()].
attribute(Beam) -> lists:append([list(D) || {depends, D} <- attributes(Beam)]).

-spec attributes(binary()) -> [{atom(), given()}].
attributes(Beam) -> case beam_lib:chunks(Beam, [attributes]) of {ok, {_, [{attributes, As}]}} -> As; _ -> [] end.

-spec list(T | [T]) -> [T].
list(D) when is_list(D) -> D;
list(D) -> [D].

%% The modules that are called, directly or not. Those of OTP depend on nothing.
-spec libraries([module()], Seen :: [module()]) -> [declared()].
libraries([], _) -> [];
libraries([M | T], Seen) ->
    Path = code:which(M),
    case is_list(Path) andalso Path !== [] andalso M not in Seen andalso ours(Path) of
        true -> Beam = read(Path), [{3, atom_to_list(M), D} || D <- attribute(Beam)] ++ libraries(imports(Beam) ++ T, [M | Seen]);
        false -> libraries(T, Seen)
    end.

%% The modules that these reach by the libraries of Kylix.
-spec through_kylix([module()], Seen :: [module()]) -> [module()].
through_kylix([], Seen) -> Seen;
through_kylix([M | T], Seen) ->
    Path = code:which(M),
    case M in Seen of
        true -> through_kylix(T, Seen);
        false when is_list(Path) andalso Path !== [] -> through_kylix((lists:prefix(code:lib_dir(kylix), Path) ? imports(read(Path)) : []) ++ T, [M | Seen]);
        false -> through_kylix(T, Seen)
    end.

-spec ours(file()) -> boolean().
ours(Path) -> not lists:prefix(code:lib_dir(), Path) orelse lists:prefix(code:lib_dir(kylix), Path).

%% -------------------------------------------------------------------
%% The Sources: KYLIX_DEPS or ~/.cache/kylix/deps, name-commit/source
%% -------------------------------------------------------------------

-spec source(atom(), charlist(), charlist(), charlist(), lock()) -> {Commit :: charlist(), Source :: file()}.
source(Name, Url, Ref, Subdir, Lock) ->
    Names = filename:join([cache(), ~s"names", binary_to_list(binary:encode_hex(erlang:md5([Url, 0, Ref])))]),
    Known = case Lock of
        #{{Name, Url, Ref, Subdir} := C} -> C;
        #{{Name, Url, Ref} := C} -> C;
        update -> none;
        _ -> case file:read_file(Names) of {ok, B} -> binary_to_list(B); _ -> none end
    end,
    RepoSlug = case Subdir of [] -> atom_to_list(Name); _ -> binary_to_list(binary:encode_hex(erlang:md5(Url))) end,
    Dir = fun(C) -> filename:join([cache(), unicode:characters_to_list([RepoSlug, "-", lists:sublist(C, 12)]), ~s"source"]) end,
    case Known !== none andalso filelib:is_dir(Dir(Known)) of
        true -> {Known, Dir(Known)};
        false ->
            io:format("Downloading ~ts ~ts~n", [Name, Ref]),
            New = filename:join(cache(), ~f"new-{{os:getpid()}}"),
            _ = file:del_dir_r(New),
            ok = filelib:ensure_path(New),
            defer file:del_dir_r(New),
            git(New, ["init", "-q"], Name),
            git(New, ["fetch", "-q", "--depth", "1", "--", Url, Known === none ? Ref : Known], Name),
            git(New, ["-c", "advice.detachedHead=false", "checkout", "-q", "FETCH_HEAD"], Name),
            Commit = string:trim(git(New, ["rev-parse", "HEAD"], Name)),
            To = Dir(Commit),
            filelib:is_dir(To) orelse begin
                ok = file:del_dir_r(filename:join(New, ".git")),
                ok = filelib:ensure_dir(To),
                ok = file:rename(New, To)
            end,
            ok = filelib:ensure_dir(Names),
            ok = file:write_file(Names, Commit),
            {Commit, To}
    end.

%% A variable of the environment. An empty one is as one that is not there.
-spec variable(unicode:chardata()) -> undefined | charlist().
variable(Name) -> case os:getenv(unicode:characters_to_list(Name)) of Empty when Empty in [false, []] -> undefined; Value -> Value end.

-spec cache() -> file().
cache() ->
    case {variable("KYLIX_DEPS"), variable("XDG_CACHE_HOME"), variable("HOME")} of
        {D, _, _} when is_list(D) -> filename:absname(D);
        {_, D, _} when is_list(D) -> filename:join(D, ~s"kylix/deps");
        {_, _, D} when is_list(D) -> filename:join(D, ~s".cache/kylix/deps");
        _ -> fail("no folder for what is downloaded: give one in KYLIX_DEPS")
    end.

-spec git(file(), [unicode:chardata()], atom()) -> charlist().
git(Dir, Args, Name) ->
    Git = case os:find_executable(~s"git") of false -> fail(~f"git is needed to download {{Name}}: install it, or give the folder of the application with -pa"); G -> G end,
    Port = open_port({spawn_executable, Git}, [{args, ["-C", Dir | Args]}, {env, [{~s"GIT_TERMINAL_PROMPT", ~s"0"}, {~s"LC_ALL", ~s"C"}, {~s"GIT_DIR", false}, {~s"GIT_WORK_TREE", false}]},
        exit_status, stderr_to_stdout, binary]),
    output(Port, Name).

-spec output(port(), atom(), iodata()) -> charlist().
output(Port, Name, Acc ?= []) ->
    receive
        {Port, {data, D}} -> output(Port, Name, [Acc, D]);
        {Port, {exit_status, 0}} -> unicode:characters_to_list(iolist_to_binary(Acc));
        {Port, {exit_status, _}} -> fail(~f"{{Name}} was not downloaded:\n{{iolist_to_binary(Acc)}}")
    end.

-spec read_lock(file()) -> lock().
read_lock(File) ->
    case file:consult(File) of
        {ok, Ts} -> maps:from_list([case T of
            {N, U, R, S, C} -> {{N, U, R, S}, commit(C, File)};
            {N, U, R, C} -> {{N, U, R, ~s""}, commit(C, File)}
        end || T <- Ts]);
        {error, enoent} -> #{};
        {error, E} -> fail(~f"{{File}}: {{file:format_error(E)}}")
    end.

%% Git would take another thing for an option of its own, that may run a program.
-spec commit(given(), file()) -> charlist().
commit(C, File) ->
    try true = lists:all(fun(X) -> X in $0..$9 orelse X in $a..$f end, C) andalso length(C) in [40, 64], C
    catch error:_ -> fail(~f"{{File}}: {{C:p}} is not a commit")
    end.

-spec write_lock(file(), chosen()) -> ok.
write_lock(File, Deps) ->
    New = unicode_binary(["%% The commit of each dependency, written by kylix build. Keep it with the program; --update makes another.\n",
        [io_lib:format("~tp.~n", [case S of [] -> {N, U, R, C}; _ -> {N, U, R, S, C} end]) || {N, {_, _, U, R, S, C}} <- lists:sort(maps:to_list(Deps)), C !== local]]),
    Some = Deps.values().any(({_, _, _, _, _, C}) -> C !== local),
    case Some andalso file:read_file(File) !== {ok, New} andalso file:write_file(File, New) of
        {error, E} -> fail(~f"{{File}}: {{file:format_error(E)}}");
        _ -> ok
    end.

%% -------------------------------------------------------------------
%% Compiling Them, without rebar3 nor make
%% -------------------------------------------------------------------

%% The include files of all of them are in place before the first module is compiled.
-spec install([to_install()]) -> ok.
install(Apps) ->
    Resources = #{Name => resource(Name, Ref, Source) || {Name, Ref, Source, _} <- Apps},
    [begin
        case is_standard_layout(Source) of
            true ->
                [copy(Source, Out, F) || Mask <- [~s"include/**/*.hrl", ~s"src/main/kylix/**/*.hrl"], F <- filelib:wildcard(Mask, Source), not ready(Name, Out)],
                ResSrc = filename:join([Source, ~s"src", ~s"main", ~s"resources"]),
                case not ready(Name, Out) andalso filelib:is_dir(ResSrc) of
                    true ->
                        [copy_to(ResSrc, filename:join(Out, ~s"priv"), F) || F <- filelib:wildcard(~s"**", ResSrc)];
                    false -> ok
                end;
            false ->
                [copy(Source, Out, F) || Mask <- [~s"include/**/*.hrl", ~s"src/**/*.hrl", ~s"priv/**"], F <- filelib:wildcard(Mask, Source), not ready(Name, Out)]
        end,
        ok = filelib:ensure_path(filename:join(Out, "ebin")),
        true = code:add_pathz(unicode:characters_to_list(filename:join(Out, "ebin")))
    end || {Name, _, Source, Out} <- Apps],
    Needs = #{Name => proplists:get_value(applications, Keys, []) || Name := {_, _, Keys} <- Resources},
    [compile_app(App, Resources[element(1, App)]) || Name <- sorted([N || {N, _, _, _} <- Apps], Needs), App <- [lists:keyfind(Name, 1, Apps)]],
    ok.

-spec ready(atom(), file()) -> boolean().
ready(Name, Out) -> filelib:is_regular(filename:join([Out, "ebin", ~f"{{Name}}.app"])).

-spec copy(file(), file(), file()) -> ok.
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

-spec copy_to(file(), file(), file()) -> ok.
copy_to(FromRoot, ToRoot, F) ->
    From = filename:join(FromRoot, F),
    case filelib:is_regular(From) of
        true ->
            Dest = filename:join(ToRoot, F),
            ok = filelib:ensure_dir(Dest),
            {ok, _} = file:copy(From, Dest),
            ok;
        false -> ok
    end.

-spec not_compiled(atom(), charlist()) -> no_return().
not_compiled(Name, Ref) -> fail(~f"{{Name}} {{Ref}} was not compiled: build it with its own tools, and give its folder with -pa").

-spec compile_app(to_install(), {application, atom(), [{atom(), given()}]}) -> ok.
compile_app({Name, Ref, Source, Out}, {application, _, Keys}) ->
    case ready(Name, Out) of
        true -> ok;
        false ->
            io:format("Compiling ~ts ~ts~n", [Name, Ref]),
            filelib:is_dir(filename:join(Source, "c_src")) andalso fail(~f"{{Name}} has a part in C: build it with its own tools, and give its folder with -pa"),
            Ebin = unicode:characters_to_list(filename:join(Out, "ebin")),
            SrcSub = is_standard_layout(Source) ? ~s"src/main/kylix" : ~s"src",
            Generated = [begin
                To = unicode:characters_to_list(filename:join([Out, "src", ~f"{{filename:basename(F, filename:extension(F))}}.erl"])),
                ok = filelib:ensure_dir(To),
                Result = case unicode:characters_to_binary(filename:extension(F)) of ".yrl" -> yecc:file(F, [{parserfile, To}, report_errors]); ".xrl" -> leex:file(F, [{scannerfile, To}, report_errors]) end,
                is_tuple(Result) andalso element(1, Result) === ok orelse not_compiled(Name, Ref),
                To
            end || F <- filelib:wildcard(unicode:characters_to_list(filename:join([Source, SrcSub, "**/*.{yrl,xrl}"])))]
                ++ [begin
                    To = unicode:characters_to_list(filename:join([Out, "src", ~f"{{filename:basename(F, ~s\".ks\")}}.erl"])),
                    ok = filelib:ensure_dir(To),
                    ok = file:write_file(To, erlang_of(F, on)),
                    To
                end || F <- filelib:wildcard(unicode:characters_to_list(filename:join([Source, SrcSub, "**/*.ks"])))],
            Written = [F || F <- filelib:wildcard(unicode:characters_to_list(filename:join([Source, SrcSub, "**/*.erl"]))), filename:basename(F) not in [filename:basename(G) || G <- Generated]],
            Options = [{outdir, Ebin}, report_errors, debug_info | compile_options(Source)]
                ++ [{i, unicode:characters_to_list(D)} || D <- [filename:join(Source, "include"), filename:join(Source, SrcSub), Source, filename:dirname(Source), filename:dirname(Out)] ++ dep_include_paths()],
            Modules = [case compile:file(unicode:characters_to_list(F), Options) of {ok, M} -> M; _ -> not_compiled(Name, Ref) end || F <- compile_order(Generated ++ Written)],
            %% The last one, so that an application with it is complete.
            App = {application, Name, lists:keystore(modules, 1, Keys, {modules, lists:sort(Modules)})},
            File = filename:join(Ebin, ~f"{{Name}}.app"),
            ok = file:write_file(~f"{{File}}.new", io_lib:format("~tp.~n", [App]), [{encoding, utf8}]),
            ok = file:rename(~f"{{File}}.new", File)
    end.

%% Of the options of the project, those that change the code.
-spec compile_options(file()) -> [compile:option()].
compile_options(Dir) ->
    Own = case file:consult(filename:join(Dir, "rebar.config")) of {ok, C} -> lists:flatten([proplists:get_value(erl_opts, C, [])]); _ -> [] end,
    Makefile = case file:read_file(filename:join(Dir, "Makefile")) of {ok, M} -> M; _ -> <<>> end,
    Defines = case re:run(Makefile, "^ERLC_OPTS.*\\s-D([A-Z_]+)=(\\w+)", [multiline, global, {capture, all_but_first, list}]) of
        {match, Ds} -> [{d, list_to_atom(K), term(V)} || [K, V] <- Ds];
        nomatch -> []
    end,
    Release = unicode:characters_to_list([erlang:system_info(otp_release), "-", erlang:system_info(system_architecture), "-64-unix"]),
    Is = fun(Regex) -> re:run(Release, Regex, [{capture, none}]) === match end,
    lists:append([case O of
        {platform_define, R, D} -> [{d, D} || Is(R)];
        {platform_define, R, D, V} -> [{d, D, V} || Is(R)];
        {i, D} -> [{i, unicode:characters_to_list(filename:absname(D, Dir))}];
        {parse_transform, _} -> [O];
        _ when element(1, O) === d; O === export_all -> [O];
        _ -> []
    end || O <- Own]) ++ Defines.

%% A behaviour and a parse transform are compiled before the modules that use them.
-spec compile_order([file()]) -> [file()].
compile_order(Files) ->
    Names = #{filename:basename(filename:rootname(F)) => F || F <- Files},
    [Names[N] || N <- sorted(lists:sort(maps:keys(Names)), #{N => uses(F) || N := F <- Names})].

-spec uses(file()) -> [charlist()].
uses(File) ->
    case re:run(read(File), "^-\\s*(?:behaviou?r\\s*\\(\\s*|compile\\s*\\(\\s*\\[?\\s*\\{\\s*parse_transform\\s*,\\s*)'?(\\w+)", [multiline, global, {capture, all_but_first, list}]) of
        {match, Ns} -> lists:append(Ns);
        nomatch -> []
    end.

%% First what each one needs.
-spec sorted([Name], #{Name => [Name]}) -> [Name].
sorted(Names, Needs) ->
    {Order, _} = Names.fold({[], #{}}, (N, Acc) -> visit(N, Needs, Acc)),
    Order.reverse().

-spec visit(Name, #{Name => [Name]}, {[Name], #{Name => true}}) -> {[Name], #{Name => true}}.
visit(N, Needs, {Order, Seen}) when is_map_key(N, Needs), not is_map_key(N, Seen) ->
    {Order1, Seen1} = lists:foldl((M, Acc) -> visit(M, Needs, Acc), {Order, Seen#{N => true}}, Needs[N]),
    {[N | Order1], Seen1};
visit(_, _, Acc) -> Acc.

%% The .app of the project, or what rebar3 (src/*.app.src) and erlang.mk (Makefile) make it from.
-spec resource(atom(), charlist(), file()) -> {application, atom(), [{atom(), given()}]}.
resource(Name, Ref, Dir) ->
    App = atom_to_list(Name),
    Vsn = fun([C | _] = V) when C in $0..$9 -> V; (_) -> string:trim(Ref, leading, ~s"v") end,
    case [T || F <- [~f"ebin/{{App}}.app", ~f"src/main/kylix/{{App}}.app.src", ~f"src/main/kylix/{{App}}.app.src.script", ~f"src/{{App}}.app.src", ~f"src/{{App}}.app.src.script"], {ok, T} <- [read_app_term(filename:join(Dir, F))]] of
        [{application, _, Keys} | _] -> {application, Name, lists:keystore(vsn, 1, Keys, {vsn, Vsn(proplists:get_value(vsn, Keys))})};
        [] ->
            Text = case file:read_file(filename:join(Dir, "Makefile")) of
                {ok, B} -> re:replace(B, "\\\\\n", " ", [global, {return, list}]);
                _ -> fail(~f"{{Name}} {{Ref}} has no .app, .app.src nor Makefile: the name is not the one of its application?")
            end,
            Value = fun(Key) -> case re:run(Text, ["^", Key, "\\s*[:?+]?=[ \\t]*(.*)$"], [multiline, {capture, all_but_first, list}]) of
                {match, [V]} -> string:trim(hd(string:split(V, "#"))); nomatch -> [] end end,
            Atoms = fun(Key) -> [list_to_atom(W) || W <- string:lexemes(Value(Key), ~s" \t"), hd(W) !== $$] end,
            Env = case re:run(Text, "define PROJECT_ENV\n(.*?)\nendef", [dotall, {capture, all_but_first, list}]) of {match, [E]} -> term(E); nomatch -> [] end,
            Mod = case {Value("PROJECT_MOD"), filelib:is_regular(filename:join([Dir, "src", ~f"{{App}}_app.erl"]))} of
                {[], true} -> [{mod, {list_to_atom(unicode:characters_to_list([App, "_app"])), []}}];
                {[], false} -> [];
                {M, _} -> [{mod, {list_to_atom(M), []}}]
            end,
            {application, Name, [{description, Value("PROJECT_DESCRIPTION")}, {vsn, Vsn(Value("PROJECT_VERSION"))}, {registered, Atoms("PROJECT_REGISTERED")},
                {applications, [kernel, stdlib] ++ ((Atoms("LOCAL_DEPS") ++ Atoms("DEPS")) -- [kernel, stdlib])}, {env, Env} | Mod]}
    end.

-spec term(charlist()) -> given().
term(Text) ->
    {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list([Text, "."])),
    {ok, Term} = erl_parse:parse_term(Tokens),
    Term.

%% -------------------------------------------------------------------
%% The Executable
%% -------------------------------------------------------------------

-spec write(file(), [{unicode:chardata(), iodata()}], Target :: non_neg_integer()) -> Size :: non_neg_integer().
write(Out, Files, Target) ->
    ok = filelib:ensure_dir(unicode:characters_to_list(Out)),
    Vm = executable(read(filename:join([code:root_dir(), ~f"erts-{{erlang:system_info(version)}}", "bin", "beam.smp"]))),
    KvfsFile = ~f"{{Out}}.kvfs",
    defer file:delete(KvfsFile),
    Sources = [{Name, {data, Content}} || {Name, Content} <- Files],
    case kylix_vfs:create(KvfsFile, Sources, #{target => Target}) of
        {ok, _} ->
            case kylix_vfs:embed(Out, Vm, KvfsFile, Target) of
                {ok, Size} -> Size;
                {error, E} -> fail(~f"{{Out}}: {{file:format_error(E)}}")
            end;
        {error, E} -> fail(~f"{{KvfsFile}}: {{E:p}}")
    end.

-spec unicode_binary(unicode:chardata()) -> binary().
unicode_binary(B) when is_binary(B) -> B;
unicode_binary(Text) -> unicode:characters_to_binary(Text).

%% An ELF file without what is not loaded: the symbols and the table of sections.
-spec executable(binary()) -> binary().
executable(<<127, "ELF", 2, 1, _/binary>> = Elf) ->
    <<_:32/binary, Headers:64/little, _:64, _:32, _:16, Size:16/little, Count:16/little, _/binary>> = Elf,
    End = lists:max([begin
        <<_:64, Offset:64/little, _:128, Length:64/little, _/binary>> = binary:part(Elf, Headers + I * Size, Size),
        Offset + Length
    end || I <- lists:seq(0, Count - 1)]),
    <<Before:40/binary, _:64, Middle:12/binary, _:32, Rest/binary>> = binary:part(Elf, 0, End),
    <<Before/binary, 0:64, Middle/binary, 0:32, Rest/binary>>.
