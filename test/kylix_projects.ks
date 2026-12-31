%% make test-projects [PROJECT="kaptain klink"]
%%
%% Each project is built, in a copy, with the Kylix of now, and what its README.md says is compared with the project: the links,
%% the targets of make, the commands and the options of its programs. What a README shows as an example runs too, when the line
%% before the block asks for it, in a comment that GitHub does not show:
%%
%%     <!-- test: Olá, Ana! -->        the block runs in an empty folder, or in the copy of the project, ends well, and writes this
-module(kylix_projects).
-export([run/1]).

%% A README presents. What is longer than this belongs in docs/.
-define(LINES, 170).
-define(NEEDED, ["Início rápido", "Documentação"]).
%% What builds, of what each Makefile has
-define(BUILDS, ["all", "bin", "compile-tests"]).

-type project() :: #{name := charlist(), dir := file:filename(), copy := file:filename(), root := file:filename(), readme := binary(), targets := [binary()]}.

-spec run([charlist()]) -> no_return().
run([Root | Asked]) ->
    Work = filename:absname(~s"projects"), _ = file:del_dir_r(Work),
    All = [~s"kylix" | [filename:basename(filename:dirname(F)) || F <- lists:sort(filelib:wildcard(Root ++ ~s"/test/projects/*/README.md")), is_ours(F)]],
    Names = Asked =:= [] ? All : Asked,
    Me = self(),
    %% The builds wait more than they work: all go at the same time.
    Ps = [{N, spawn(fun() -> Me ! {self(), try checks(project(N, Root, Work)) catch C:R:St -> [io_lib:format("~0tp", [{C, R, St}])] end} end)} || N <- Names],
    Found = [{N, Problems} || {N, P} <- Ps, Problems <- [receive {P, X} -> X end]],
    [io:format("~ts ~ts~n~ts", [Problems =:= [] ? "ok    " : "FAILED", N, [["         ", P, $\n] || P <- Problems]]) || {N, Problems} <- Found],
    Bad = length([N || {N, [_ | _]} <- Found]),
    io:format("projects: ~w of ~w as their README.md says~n", [length(Found) - Bad, length(Found)]),
    halt(min(1, Bad)).

%% Those that are not ours stay as they are.
-spec is_ours(file:filename()) -> boolean().
is_ours(File) -> filename:basename(filename:dirname(File)) not in [~s"unb-servicos", ~s"ems-bus", ~s"k3s-replica"] andalso filelib:is_regular(filename:dirname(File) ++ ~s"/Makefile").

-spec project(charlist(), file:filename(), file:filename()) -> project().
project(Name, Root, Work) ->
    Dir = Name =:= ~s"kylix" ? Root : filename:join([Root, ~s"test/projects", Name]),
    Copy = filename:join(Work, Name),
    ok = filelib:ensure_path(Copy),
    Name =:= ~s"kylix" orelse copy(Dir, Copy),
    {ok, Readme} = file:read_file(Dir ++ ~s"/README.md"),
    #{name => Name, dir => Dir, copy => Copy, root => Root, readme => Readme, targets => targets(Dir)}.

%% Without what was made there, nor the data of who uses it
-spec copy(file:filename(), file:filename()) -> ok.
copy(From, To) ->
    ok = filelib:ensure_path(To),
    {ok, Names} = file:list_dir(From),
    [case file:read_link_info(F) of
        {ok, I} when element(3, I) =:= directory -> copy(F, filename:join(To, N));
        {ok, I} when element(3, I) =:= symlink ->
            %% Preserve command aliases such as kgrep -> kutils, never links outside the copy.
            case file:read_link(F) of
                {ok, Target} ->
                    case filename:split(Target) of
                        [Target] when Target =/= ~s"..", Target =/= ~s".", Target =/= ~s"/" ->
                            ok = file:make_symlink(Target, filename:join(To, N));
                        _ -> ok
                    end;
                _ -> ok
            end;
        {ok, I} when element(3, I) =:= regular, element(2, I) < 5_000_000 -> {ok, _} = file:copy(F, filename:join(To, N)), ok = file:change_mode(filename:join(To, N), element(8, I) band 8#777);
        _ -> ok
    end || N <- Names, N not in [~s"build", ~s"_build", ~s"node_modules"], hd(N) =/= $., F <- [filename:join(From, N)]],
    ok.

-spec checks(project()) -> [iodata()].
checks(#{name := Name} = P) ->
    Shape = shape(P) ++ helped(P) ++ links(P) ++ made(P) ++ commands(P),
    case Name =:= ~s"kylix" ? [] : builds(P) of
        [] -> Shape ++ examples(P);
        Broken -> Shape ++ Broken
    end.

%% ---- The builds

-spec builds(project()) -> [iodata()].
builds(#{targets := Targets} = P) ->
    case [T || T <- ?BUILDS, T in Targets] of
        [] -> ["the Makefile has no target all, that compiles the project"];
        Ts -> lists:append([ran(sh(P, ["make -s KYLIX=", P.root, " ", T], 240000), ["make ", T]) || T <- Ts])
    end.

-spec ran({non_neg_integer() | timeout, binary()}, iodata()) -> [iodata()].
ran({0, _}, _) -> [];
ran({Status, Text}, What) -> [[What, ": ", io_lib:format("~0tp", [Status]), "\n", [["           ", L, $\n] || L <- last(8, lines(Text))]]].

%% Each command in a shell of its own, in the copy. PATH has the Kylix that is being tested. timeout ends the shell and all that it started.
-spec sh(project(), iodata(), pos_integer()) -> {non_neg_integer() | timeout, binary()}.
sh(P, Command, Timeout) ->
    Port = open_port({spawn_executable, ~s"/usr/bin/timeout"}, [{args, [integer_to_list(Timeout div 1000), ~s"/bin/bash", ~s"-ec", unicode:characters_to_binary(Command)]}, {cd, P.copy}, {env, [{~s"PATH", P.root ++ ~s"/build/otp/bin:" ++ os:getenv(~s"PATH")}, {~s"MAKEFLAGS", false}, {~s"KYLIX", P.root}]},
        binary, exit_status, stderr_to_stdout, use_stdio]),
    hears(Port, "").
-spec hears(port(), binary()) -> {non_neg_integer() | timeout, binary()}.
hears(Port, Text) ->
    receive
        {Port, {data, D}} -> hears(Port, <<Text/binary, D/binary>>);
        {Port, {exit_status, S}} -> {S =:= 124 ? timeout : S, Text}
    end.

%% ---- What the README.md says

-spec shape(project()) -> [iodata()].
%% The README.md of the language itself is its showcase, with an order of its own.
shape(#{name := ~s"kylix", readme := Text}) -> ["there is no part called Documentação" || "Documentação" not in titles(Text)];
shape(#{readme := Text}) ->
    Titles = titles(Text), Count = length(lines(Text)),
    ["it does not start with # and the name" || binary:first(Text) =/= $#]
        ++ [["there is no part called ", N] || N <- ?NEEDED, N not in Titles]
        ++ [io_lib:format("it has ~w lines: more than ~w is for docs/", [Count, ?LINES]) || Count > ?LINES].

-spec titles(binary()) -> [binary()].
titles(Text) -> [string:trim(string:trim(L, leading, ~s"#")) || <<$#, _/binary>> = L <- lines(prose(Text))].

%% make help is what who arrives asks first: each target says there what it does.
-spec helped(project()) -> [iodata()].
helped(#{targets := Targets, dir := Dir}) ->
    {ok, Text} = file:read_file(Dir ++ ~s"/Makefile"),
    Said = [T || [T] <- all(Text, "(?m)^([a-z][a-z0-9-]*):.*## ")],
    ["there is no make help" || "help" not in Targets] ++ [["make help does not say what is ", T] || T <- Targets, re:run(T, "^[a-z][a-z0-9-]*$") =/= nomatch, T not in Said, T =/= "kylix"].

%% The links to files and to titles, of the README.md and of docs/. Those to our repositories are looked for here.
-spec links(project()) -> [iodata()].
links(#{dir := Dir} = P) ->
    lists:append([begin
        {ok, Text} = file:read_file(F),
        [[string:prefix(F, Dir ++ ~s"/"), ": there is no ", To] || [To] <- all(prose(Text), "\\]\\(([^)\\s]+)[^)]*\\)"), not is_there(To, F, P)]
            ++ [[string:prefix(F, Dir ++ ~s"/"), ": an image without a text: ", To] || [To] <- all(prose(Text), "!\\[\\]\\(([^)\\s]+)\\)")]
    end || F <- [Dir ++ ~s"/README.md" | lists:sort(filelib:wildcard(Dir ++ ~s"/docs/*.md"))]]).

-spec is_there(binary(), file:filename(), project()) -> boolean().
is_there(<<"#", Title/binary>>, File, _) -> {ok, Text} = file:read_file(File), Title in anchors(Text);
is_there(<<"https://github.com/evertonagilar/", Rest/binary>>, _, #{root := Root}) ->
    case binary:split(Rest, "/", [global]) of
        [Name, Kind, _Branch | Path] when Kind =:= "blob"; Kind =:= "tree" ->
            Dir = Name =:= "kylix" ? Root : filename:join([Root, "test/projects", Name]),
            not filelib:is_dir(Dir) orelse is_file(filename:join([Dir | Path]));
        _ -> true
    end;
is_there(<<"http", _/binary>>, _, _) -> true;
is_there(<<"mailto:", _/binary>>, _, _) -> true;
is_there(To, File, _) -> is_file(filename:join(filename:dirname(File), To)).

-spec is_file(binary() | charlist()) -> boolean().
is_file(Path) ->
    case binary:split(unicode:characters_to_binary(Path), "#") of
        [F] -> filelib:is_file(F);
        [F, Title] -> case file:read_file(F) of {ok, Text} -> Title in anchors(Text); _ -> false end
    end.

%% As GitHub names them
-spec anchors(binary()) -> [binary()].
anchors(Text) -> [re:replace(re:replace(string:lowercase(T), "[^\\p{L}\\p{N} _-]", "", [global, unicode, {return, binary}]), " ", "-", [global, {return, binary}]) || T <- titles(Text)].

%% `make x`, in a block or in the middle of a text. In the repository of Kylix or in the one of the project.
-spec made(project()) -> [iodata()].
made(#{readme := Text, targets := Targets, root := Root}) ->
    Known = Targets ++ targets(Root),
    [["make ", T, ": there is no such target"] || T <- lists:usort([T || Code <- code(Text), [_, T] <- all(Code, "(^|[\\s`;&])make(?: -C \\S+)? ([a-z][a-z0-9-]*)(?![=\\w])")]), T not in Known].

-spec targets(file:filename()) -> [binary()].
targets(Dir) ->
    {ok, Text} = file:read_file(Dir ++ ~s"/Makefile"),
    lists:usort([T || [Ts] <- all(Text, "(?m)^([a-zA-Z0-9_. -]+):(?!=)"), T <- binary:split(Ts, " ", [global, trim_all]), binary:first(T) =/= $.]).

%% The words and the options that the program of the project gets have to be in its source.
-spec commands(project()) -> [iodata()].
commands(#{name := Name, dir := Dir} = P) ->
    Sources = iolist_to_binary([element(2, file:read_file(F)) || Mask <- Name =:= ~s"kylix" ? [~s"/lib/kylix_{build,ks,grammar,semantic_cli}.ks"] : [~s"/src/*.ks", ~s"/src/main/kylix/**/*.ks"], F <- filelib:wildcard(Dir ++ Mask)]),
    Programs = [unicode:characters_to_binary(Name)] ++ [filename:basename(F, ".ks") || F <- [unicode:characters_to_binary(X) || X <- filelib:wildcard(Dir ++ ~s"/src/*.ks")]],
    Lines = [words(L) || Block <- blocks(P.readme), Block.language in ["sh", "bash"], L <- lines(re:replace(Block.text, "\\\\\\n", " ", [global, {return, binary}]))],
    [[P1, ": it has no ", W] || [P1 | Args] <- lists:usort(Lines), P1 in Programs, W <- own(Args), binary:match(Sources, [<<"\"", (string:trim(W, leading, ~s"-"))/binary, "\"">>, <<"\"", W/binary>>]) =:= nomatch].

%% The name of the program without its folder, and what follows until a comment or another program
-spec words(binary()) -> [binary()].
words(Line) ->
    case [W || W <- binary:split(re:replace(Line, "((^|\\s)#|[|;>&]).*", "", [{return, binary}]), " ", [global, trim_all]), not lists:member(W, ["$", "sudo", "time"]), re:run(W, "^[A-Z_]+=") =:= nomatch] of
        [P | Args] -> [filename:basename(P) | Args];
        [] -> []
    end.
-spec own([binary()]) -> [binary()].
own([W | Args]) -> [W || re:run(W, "^[a-z][a-z-]+$") =/= nomatch] ++ [O || O <- Args, re:run(O, "^--[a-z]") =/= nomatch];
own([]) -> [].

%% ---- The examples that run

-spec examples(project()) -> [iodata()].
examples(#{readme := Text} = P) ->
    lists:append([case sh(P, B.text, 60000) of
        {0, Got} -> [["the example at the line ", integer_to_binary(B.line), " did not write ", W, "\n           but ", Got] || W <- [B.wants], binary:match(Got, W) =:= nomatch];
        Bad -> ran(Bad, ["the example at the line ", integer_to_binary(B.line)])
    end || B <- blocks(Text), B.wants =/= none]).

%% ---- Markdown

%% The blocks of code. wants: what the comment before it asks for
-spec blocks(binary()) -> [#{language := binary(), text := binary(), line := pos_integer(), wants := none | binary()}].
blocks(Text) -> blocks(lines(Text), 1, none).
-spec blocks([binary()], pos_integer(), none | binary()) -> [#{language := binary(), text := binary(), line := pos_integer(), wants := none | binary()}].
blocks([<<"```", Language/binary>> | Ls], N, Wants) ->
    {Inside, After} = lists:splitwith(fun(L) -> string:prefix(L, "```") =:= nomatch end, Ls),
    [#{language => string:trim(Language), text => iolist_to_binary(lists:join($\n, Inside)), line => N, wants => Wants} | blocks(case After of [_ | T] -> T; [] -> [] end, N + length(Inside) + 2, none)];
blocks([L | Ls], N, _) ->
    blocks(Ls, N + 1, case re:run(L, "^<!-- test:(.*)-->$", [{capture, [1], binary}]) of {match, [W]} -> string:trim(W); nomatch -> none end);
blocks([], _, _) -> [].

%% Without the blocks, and all that is code
-spec prose(binary()) -> binary().
prose(Text) -> re:replace(Text, "(?ms)^```.*?^```", "", [global, {return, binary}]).
-spec code(binary()) -> [binary()].
code(Text) -> [B.text || B <- blocks(Text)] ++ [C || [C] <- all(prose(Text), "`([^`\\n]+)`")].

-spec all(binary(), charlist()) -> [[binary()]].
all(Text, Expression) -> case re:run(Text, Expression, [global, unicode, {capture, all_but_first, binary}]) of {match, Ms} -> Ms; nomatch -> [] end.
-spec lines(binary()) -> [binary()].
lines(Text) -> binary:split(Text, "\n", [global]).
-spec last(non_neg_integer(), [T]) -> [T] when T :: term().
last(N, L) -> lists:nthtail(max(0, length(L) - N), L).
