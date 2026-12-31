%% The static check of a project: what the compiler says about its modules, without leaving anything in the project and
%% without executing its code. `kylix semantic check` and the MCP server use it, through kylix_semantic.
%%
%% The modules are compiled in memory, by the same functions of `kylix build`. There are no .beam yet, so the compiler
%% receives what each module says of itself, and the calls between the modules are checked too.
-module(kylix_check).
-export([modules/2]).
-export_type([found/0]).

%% The columns of an error of types are not of the .ks: it is of a line. The others have the exact place.
-type found() :: {File :: string(), exact | line, kylix_diag:error_fact(), kylix_diag:extra()}.
-type module_source() :: #{file := string(), path := string(), include := string()}.
-type prepared() :: {ok, module_source(), module() | none, kylix_mid:module_facts()} | {error, [found()]}.

-define(AT_ONCE, 4).

%% The files are relative to Root. The answer is complete when all of the modules were checked until the end.
-spec modules(string(), [string()]) -> {[found()], complete | partial}.
modules(Root, Files) ->
    Dir = filename:join(temporary() ?? "/tmp", ~f"kylix-check-{{os:getpid()}}-{{erlang:unique_integer([positive])}}"),
    Keeper = kept(Dir),
    ok = filelib:ensure_path(Dir),
    try
        Prepared = each(Files.enumerate(), ({N, File}) -> prepared(Root, File, filename:join(Dir, integer_to_binary(N)))),
        Known = #{M => Facts || {ok, _, M, Facts} <- Prepared, M !== none},
        Headers = lists:usort([unicode:characters_to_binary(filename:dirname(H)) || H <- filelib:wildcard(unicode:characters_to_list(filename:join(Root, "{include,src}/**/*.hrl")))]),
        Found = lists:append([E || {error, E} <- Prepared]) ++
            lists:append(each([Source || {ok, Source, _, _} <- Prepared], Source -> compiled(Source, Headers, Known))),
        Partial = [1 || {_, _, #{code := "KYLIX-INCLUDE"}, _} <- Found] !== [] orelse [1 || {error, _} <- Prepared] !== [],
        {Found, Partial ? partial : complete}
    after
        file:del_dir_r(Dir),
        Keeper ! done
    end.

%% Who asked may stop this process in the middle, as the MCP server does: the folder goes away too.
-spec kept(string()) -> pid().
kept(Dir) ->
    Me = self(),
    spawn(fun() ->
        Ref = monitor(process, Me),
        receive done -> ok; {'DOWN', Ref, process, _, _} -> file:del_dir_r(Dir), ok end
    end).

-spec temporary() -> string() | undefined.
temporary() -> case os:getenv(~s"TMPDIR") of false -> undefined; Dir -> unicode:characters_to_binary(Dir) end.

%% The same work for each one, some at a time and each in its process: the translator keeps things in the one where it runs.
-spec each([T], fun((T) -> R)) -> [R] when T :: term(), R :: term().
each([], _) -> [];
each(Items, F) ->
    {Now, Later} = lists:split(min(?AT_ONCE, length(Items)), Items),
    Me = self(),
    Running = [spawn_link(fun() -> Me ! {self(), F(I)} end) || I <- Now],
    [receive {Pid, R} -> R end || Pid <- Running] ++ each(Later, F).

-spec prepared(string(), string(), string()) -> prepared().
prepared(Root, File, Dir) ->
    Path = filename:join(Root, File),
    Source = #{file => File, path => Path, include => unicode:characters_to_binary(filename:dirname(Path))},
    case filename:extension(File) of
        ".ks" ->
            maybe
                {ok, Text} ?= file:read_file(Path),
                {ok, Erlang} ?= kylix_ks:translate(Text, Path, #{}),
                To = filename:join(Dir, ~f"{{filename:basename(File, \".ks\")}}.erl"),
                ok = filelib:ensure_dir(To),
                ok = file:write_file(To, Erlang),
                facts(Source#{path := To})
            else
                {error, #{code := _} = E} -> {error, [{File, exact, E, #{certainty => proven}}]};
                {error, Why} -> {error, [{File, exact, #{code => "KYLIX-FILE", line => 1, column => 1, message => file:format_error(Why)}, #{}}]}
            end;
        _ -> facts(Source)
    end.

-spec facts(module_source()) -> prepared().
facts(Source) ->
    case epp:parse_file(unicode:characters_to_list(Source.path), [{includes, [unicode:characters_to_list(Source.include)]}]) of
        {ok, Forms} ->
            Module = case [M || {attribute, _, module, M} <- Forms] of [M | _] when is_atom(M) -> M; _ -> none end,
            {ok, Source, Module, kylix_mid:module_facts([F || F <- Forms, element(1, F) =:= attribute orelse element(1, F) =:= function])};
        {error, _} -> {ok, Source, none, kylix_mid:module_facts([])}
    end.

%% The behaviour is of a module of the project, that has no .beam yet.
-spec is_known({erl_anno:location() | none, module(), atom() | tuple() | unicode:chardata()}, #{module() => kylix_mid:module_facts()}) -> boolean().
is_known({_, erl_lint, {undefined_behaviour, B}}, Known) -> is_map_key(B, Known);
is_known(_, _) -> false.

%% Without the option type_errors the .erl has the types as warnings, as in erlc.
-spec compiled(module_source(), [string()], #{module() => kylix_mid:module_facts()}) -> [found()].
compiled(#{file := File, path := Path, include := Include}, Headers, Known) ->
    Ks = filename:extension(File) === ".ks",
    Options = [binary, return, nowarn_unused_record, {known_modules, Known} | [type_errors || Ks]] ++ [{i, unicode:characters_to_list(D)} || D <- [Include | Headers]],
    {Errors, Warnings} = case compile:file(unicode:characters_to_list(Path), Options) of
        {error, Es, Ws} -> {Es, Ws};
        {ok, _, _, Ws} -> {[], Ws};
        {ok, _, _} -> {[], []}
    end,
    Found = [{error, D} || {_, Ds} <- Errors, D <- Ds] ++ [{warning, D} || {_, Ds} <- Warnings, D <- Ds, not is_known(D, Known)],
    Made = [{File, Ks ? line : exact, Fact, Extra} || {Level, D} <- Found, {Fact, Extra} <- [kylix_diag:from_compiler(D, Level)]],
    %% Without an include file the names that it has are not defined, and those errors say nothing.
    case [F || {_, _, #{code := "KYLIX-INCLUDE"}, _} = F <- Made] of [] -> Made; Missing -> Missing end.
