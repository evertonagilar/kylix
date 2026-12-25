%%%-------------------------------------------------------------------
%%% The errors that the compiler finds: types (kylix_mid), the warnings
%%% of the official compiler and Dialyzer. Runs on the Kylix VM.
%%%
%%% main([Other]): Other is the erl of the official Erlang; the warnings
%%% and the output of Dialyzer have to be the same as there.
%%%-------------------------------------------------------------------
-module(kylix_types_test).
-export([main/1]).

main([Other]) ->
    ok = filelib:ensure_dir("types/x"),
    Wrong = lists:append([check(C) || C <- cases()]) ++ options() ++ official(Other) ++ dialyzer(Other),
    [io:format("FAIL ~tp~n", [W]) || W <- Wrong],
    Wrong =:= [] andalso io:format("types: all equal, ~w cases~n", [length(cases())]),
    halt(min(1, length(Wrong))).

%% -------------------------------------------------------------------
%% Each Case: What Is Declared, the Function and the Warnings
%% -------------------------------------------------------------------

%% {Source, [{Line, Column, Text}]}. The function f of any arity is exported.
cases() -> [
    %% Arguments, of the specification and of the BIFs
    {"f() -> length({a, b}).", [{1, 15, "argument 1 of length/1 expects [any()], but it is {'a','b'}"}]},
    {"f() -> maps:get(a, [{a, 1}]).", [{1, 20, "argument 2 of maps:get/2 expects map()"}]},
    {"f() -> lists:map(foo, [1, 2]).", [{1, 18, "argument 1 of lists:map/2 expects fun("}]},
    {"-spec g(integer()) -> ok.\ng(_) -> ok.\nf() -> g(<<\"1\">>).", [{3, 10, "argument 1 of g/1 expects integer(), but it is"}]},
    {"f(X) when is_atom(X) -> atom_to_list(X) ++ integer_to_list(X).", [{1, 60, "argument 1 of integer_to_list/1 expects integer(), but it is atom()"}]},
    %% Functions that do not exist
    {"f(X) -> lists:zip4(X, X, X, X).", [{1, 14, "function lists:zip4/4 does not exist"}]},
    {"f() -> fun lists:nothing/1.", [{1, 8, "function lists:nothing/1 does not exist"}]},
    {"f(X) -> no_such_module:f(X).", []},
    {"f() -> case erlang:function_exported(os, old, 0) of true -> os:old(); false -> os:env() end.", []},
    %% Operators
    {"f(X) when is_binary(X) -> X ++ \"b\".", [{1, 27, "the operator '++' expects [any()] on the left, but it is binary()"}]},
    {"f(X) when is_list(X) -> 1 + X.", [{1, 29, "the operator '+' expects number() on the right"}]},
    {"f(X) -> Y = g(X), Y + 1.\ng(_) -> nothing.", [{1, 19, "the operator '+' expects number() on the left, but it is 'nothing'"}]},
    %% Results
    {"-spec f(atom(), {ok, binary()} | error) -> binary().\nf(_, {ok, B}) -> B;\nf(X, error) -> X.",
        [{3, 16, "f/2 returns atom() here, but its specification says binary()"}]},
    {"-spec f(integer() | error) -> integer().\nf(X) when is_integer(X) -> X;\nf(error) -> error(badarg).", []},
    %% Patterns
    {"f(X) -> case string:split(X, \",\") of {A, B} -> {A, B}; [_] -> none end.", [{1, 38, "this pattern never matches: the value is ["}]},
    {"f() -> ok = file:read_file(\"x\").", [{1, 8, "this pattern never matches: the value is {'error',"}]},
    {"-spec f(binary()) -> a | b.\nf(X) -> case X of [] -> a; _ -> b end.", [{2, 19, "this pattern never matches: the value is binary()"}]},
    {"f(X) -> case get(X) of undefined -> 1; N -> N + 1 end.", []},
    %% Records
    {"-record(user, {id :: pos_integer(), name :: binary()}).\nf(X) -> #user{id = X, name = \"Ana\"}.",
        [{2, 30, "field name of the record user is binary(), but here it gets"}]},
    {"-record(user, {id :: pos_integer()}).\nf(X) -> U = #user{id = X}, U + 1.", [{2, 28, "the operator '+' expects number() on the left"}]},
    {"-record(r, {id :: integer(), pid :: pid()}).\nf(X) -> R = #r{id = X}, R#r{pid = self()}.", []},
    {"-record(r, {a, b}).\nf() -> record_info(fields, r).", []},
    %% Binaries, funs, comprehensions
    {"f(X) -> <<\"abc\", (atom_to_list(X))/binary>>.", [{1, 19, "this part of the binary expects bitstring(), but it is string()"}]},
    {"f() -> [X || X <- {1, 2}].", [{1, 19, "the generator of a list expects maybe_improper_list(), but it is {1,2}"}]},
    {"f(F) when is_function(F, 2) -> F(1).", [{1, 32, "this call expects fun((_) -> any()), but it is fun((_,_) -> any())"}]},
    {"-spec f(fun((A) -> B), [A]) -> [B].\nf(F, L) -> [F(X) || X <- L].", []},
    %% What is not known is no error
    {"-type tree(T) :: leaf | {node, T, tree(T), tree(T)}.\n-spec f(tree(integer())) -> integer().\nf(leaf) -> 0;\nf({node, V, L, R}) -> V + f(L) + f(R).", []},
    {"f(X) -> Y = if is_atom(X) -> atom_to_list(X); is_binary(X) -> binary_to_list(X); true -> X end, length(Y).", []},
    {"f(X) -> try {ok, list_to_integer(X)} catch _:_ -> error after erase(x) end.", []},
    {"f(X) -> receive {a, Y} -> X ! Y; stop -> exit(X) after 10 -> f(X) end.", []},
    {"-dialyzer({nowarn_function, f/0}).\nf() -> length({a, b}).", []}
].

check({Source, Expected}) ->
    %% The first line of the case is line 1.
    Text = ["-file(\"case.erl\", 0).\n", Source, "\n"],
    Found = [{L, C, lists:flatten(M:format_error(W))} || {{L, C}, M, W} <- warnings(Text, [nowarn_core, type_debug]), M =:= kylix_mid],
    case length(Found) =:= length(Expected) andalso
        lists:all(fun({{L, C, T}, {L1, C1, T1}}) -> L =:= L1 andalso C =:= C1 andalso lists:prefix(T1, T) end, lists:zip(Found, Expected)) of
        true -> [];
        false -> [{Source, expected, Expected, found, Found}]
    end.

warnings(Text, Opts) ->
    {ok, _, _, Ws} = compile(Text, [return_warnings | Opts]),
    lists:sort(lists:append([W || {_, W} <- Ws])).

compile(Text, Opts) ->
    ok = file:write_file("types/c.erl", ["-module(c).\n-compile([export_all, nowarn_export_all]).\n", Text]),
    compile:file("types/c.erl", [binary, return_errors | Opts]).

options() ->
    Bad = "f() -> length({a, b}).\n",
    Checks = [
        {default, length(warnings(Bad, [])) > 0},
        {nowarn_types, [] =:= [W || {_, kylix_mid, _} = W <- warnings(Bad, [nowarn_types])]},
        {nowarn_types_in_the_module, [] =:= [W || {_, kylix_mid, _} = W <- warnings(["-compile(nowarn_types).\n", Bad], [])]},
        {type_errors, error =:= element(1, compile(Bad, [type_errors, return_warnings]))},
        {type_errors_without_errors, ok =:= element(1, compile("f() -> 1.\n", [type_errors, return_warnings]))},
        %% A build that fails with warnings does not start to fail because of the types.
        {warnings_as_errors, ok =:= element(1, compile(Bad, [warnings_as_errors, nowarn_core, return_warnings]))},
        {official_as_errors, error =:= element(1, compile("f() -> {a, b}, ok.\n", [warnings_as_errors, return_warnings]))}
    ],
    [{option, Name} || {Name, false} <- Checks].

%% -------------------------------------------------------------------
%% The Same Output as the Official Programs
%% -------------------------------------------------------------------

%% One error in each file: those of a phase hide those of the next.
official(Other) ->
    Sources = [
        "f(X) -> Y.", "f(X) -> g(X).", "f(X) -> X", "f(X) -> #r{a = X}.", "-spec g(integer()) -> atom().\nf(X) -> X.",
        "-spec f(nothing()) -> ok.\nf(_) -> ok.", "-spec f(integer(), atom()) -> atom().\nf(X) -> X.",
        "f(X) -> case X of 1 -> Z = 1; _ -> ok end, Z.", "f(X) -> Y = X, 1.", "g() -> 1.\nf() -> 2.", "f() -> 1;\nf(X) -> X.",
        "f() -> {a, b}, ok.", "f(X) -> X;\nf(1) -> 2.", "f() -> 1 + a.", "f(X) -> case X of _ -> a; 2 -> b end.",
        "f(X) -> length(X), ok.", "f(X) when 1 =:= 2 -> X;\nf(_) -> ok.", "f(<<300:8>>) -> a;\nf(_) -> b.", "f() -> #{a => 1, a => 2}.",
        "f(X) -> {ok, 1} = {ok, 2, X}.", "f() -> io:format(\"~p ~p\", [1]).", "f() -> erlang:now().", "f(X) -> catch X."
    ],
    Files = [begin
        Name = "o" ++ integer_to_list(N),
        ok = file:write_file("types/" ++ Name ++ ".erl", ["-module(", Name, ").\n-export([f/0, f/1]).\n-compile(nowarn_types).\n", S, "\n"]),
        Name ++ ".erl"
    end || {N, S} <- lists:enumerate(Sources)],
    Command = fun(Erlc) -> os:cmd("cd types && for f in " ++ lists:join(" ", Files) ++ "; do " ++ Erlc ++ " $f; echo \"$f $?\"; done 2>&1") end,
    same(erlc, Command(program(own(), "erlc")), Command(program(Other, "erlc"))).

%% The two analyse the files that the official compiler made: they keep the source, which Dialyzer needs.
dialyzer(Other) ->
    ok = file:write_file("types/d.erl",
        "-module(d).\n-export([a/0, b/1, c/0, d/1, e/0]).\n-spec sum(integer(), integer()) -> integer().\nsum(A, B) -> A + B.\n"
        "a() -> sum(10, <<\"20\">>).\n-spec b(integer() | error) -> integer().\nb(X) when is_integer(X) -> X * 2;\nb(error) -> ok.\n"
        "c() -> length({a, b}).\nd(X) -> case is_atom(X) of true -> X + 1; false -> ok end.\ne() -> lists:map(foo, [1, 2]).\n"),
    Ebin = string:trim(os:cmd(Other ++ " -noinput -eval 'io:put_chars(code:lib_dir()), halt().'")),
    Files = [F || M <- ["erts-*/ebin/erlang", "stdlib-*/ebin/lists", "stdlib-*/ebin/maps"], F <- filelib:wildcard(Ebin ++ "/" ++ M ++ ".beam")],
    3 = length(Files),
    Command = fun(Erl, Plt) ->
        D = program(Erl, "dialyzer"),
        Text = os:cmd(["cd types && export HOME=$PWD KYLIX_TARGET=128MB; ", D, " --build_plt --output_plt ", Plt, " ", lists:join(" ", Files), " 2>&1; ",
            D, " --no_check_plt --plt ", Plt, " d.erl 2>&1; ", program(Erl, "typer"), " --plt ", Plt, " d.erl 2>&1"]),
        [L || L <- string:split(Text, "\n", all), string:find(L, "done in") =:= nomatch, string:find(L, Plt) =:= nomatch]
    end,
    Official = Command(Other, "other.plt"),
    [no_errors_found || not lists:any(fun(L) -> string:find(L, "The call d:sum") =/= nomatch end, Official)]
        ++ same(dialyzer, Command(own(), "kylix.plt"), Official).

same(_, Same, Same) -> [];
same(What, Kylix, Official) -> [{What, kylix, Kylix, official, Official}].

own() -> filename:join([code:root_dir(), "bin", "erl"]).

program(Erl, Name) -> filename:join(filename:dirname(Erl), Name).
