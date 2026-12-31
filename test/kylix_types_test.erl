%%%-------------------------------------------------------------------
%%% The errors that the compiler finds: types and slow constructions (kylix_mid), the warnings
%%% of the official compiler and Dialyzer. Runs on the Kylix VM.
%%%
%%% main([Other]): Other is the erl of the official Erlang; the warnings
%%% and the output of Dialyzer have to be the same as there.
%%%-------------------------------------------------------------------
-module(kylix_types_test).
-export([main/1]).

main([Other]) ->
    ok = filelib:ensure_dir("types/x"),
    Wrong = lists:append([check(C) || C <- cases()]) ++ options() ++ kspc() ++ remote_specs() ++ zero_arity_specs() ++ known_methods() ++ strict_contracts() ++ sources() ++ official(Other) ++ dialyzer(Other),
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
    {"f(L) -> hd([1, ok || _ <- L]) + 1.", []},
    {"f(L) -> hd([no, ok || _ <- L]) + 1.", [{1, 9, "the operator '+' expects number() on the left, but it is 'no' | 'ok'"}]},
    %% Results
    {"-spec f(atom(), {ok, binary()} | error) -> binary().\nf(_, {ok, B}) -> B;\nf(X, error) -> X.",
        [{3, 16, "f/2 returns atom() here, but its specification says binary()"}]},
    {"-spec f(integer() | error) -> integer().\nf(X) when is_integer(X) -> X;\nf(error) -> error(badarg).", []},
    {"-type port() :: 1..65535.\n-spec f(port()) -> timeout().\nf(X) -> X.", []},
    {"-type port() :: 1..65535.\n-type timeout() :: 1..9.\n-spec g(port()) -> ok.\ng(_) -> ok.\n-spec f() -> timeout().\nf() -> g(0), 10.",
        [{6, 10, "argument 1 of g/1 is 0, and that is not port(), 1..65535"}, {6, 14, "what f/0 returns here is 10, and that is not timeout(), 1..9"}]},
    %% Constants in a large range, that the algebra takes for a larger one
    {"-spec g(1..65535) -> ok.\ng(_) -> ok.\nf(X) -> g(70000), g(65535), g(X), g(80 + 1).", [{3, 11, "argument 1 of g/1 is 70000, and that is not 1..65535"}]},
    {"-spec g({ok, 1..1000}, [1..1000]) -> ok.\ng(_, _) -> ok.\nf() -> g({ok, 1000}, [1]), g({ok, 1001}, []), g({ok, 1}, [0, 1]), g({ok, 1}, [2000]).",
        [{3, 30, "2 of argument 1 of g/2 is 1001, and that is not 1..1000"}, {3, 78, "\"an element\" of argument 2 of g/2 is 2000"}]},
    {"-spec g(#{port := 1..1000, a => b}) -> ok.\ng(_) -> ok.\nf(M) -> g(#{port => 1001}), g(#{port => 5}), g(M#{port := 0}).", [{3, 11, "port of argument 1 of g/1 is 1001"}, {3, 49, "port of argument 1 of g/1 is 0"}]},
    {"-spec g(X) -> X when X :: 1..1000 | none.\ng(X) -> X.\nf(B) -> g(none), g(case B of 1 -> 5; _ -> 5000 end), g(5000).", [{3, 56, "argument 1 of g/1 is 5000, and that is not 1..1000 | none"}]},
    {"-record(r, {a = 5000 :: 1..1000, b :: 1..1000}).\nf() -> #r{b = 1001}.", [{1, 17, "field a of the record r is 5000"}, {2, 15, "field b of the record r is 1001"}]},
    %% A key of its own has its own type, and not the one of the other keys
    {"-spec g(#{args := #{atom() => binary()}, atom() => pid()}) -> binary().\ng(#{args := #{who := W}}) -> W.\nf(M) -> g(M).", []},
    {"-spec f(#{n := integer(), atom() => binary()}) -> binary().\nf(#{n := N}) -> N.", [{2, 17, "f/1 returns integer() here, but its specification says binary()"}]},
    %% The predicate of a type of a .ks
    {"-kylix_type([{even, [], \"integer()\", \"Value rem 2 =:= 0\", \"Value rem 2 === 0\"}]).\n-type even() :: integer().\n-spec g(even()) -> even().\ng(X) -> X.\n-spec f(integer()) -> even().\nf(X) -> g(2), g(X), g(3), g(X), 5.",
        [{6, 23, "argument 1 of g/1 is 3, and that is not even() where Value rem 2 === 0"}, {6, 33, "what f/1 returns here is 5, and that is not even()"}]},
    {"-kylix_type([{even, [], \"integer()\", \"io:put_chars(Value)\", \"\"}]).\n-type even() :: integer().\n-spec g(even()) -> even().\ng(X) -> X.\nf() -> g(1).", []},
    %% A text written in the program, by its size and by what is pure. A function of the program is not run
    {"-kylix_type([{name, [], \"binary()\", \"byte_size(Value) < 4\", \"byte_size(Value) < 4\"}]).\n-type name() :: binary().\n-record(r, {n :: name() | undefined}).\n-spec g(name(), ok) -> ok.\ng(_, X) -> X.\nf(B) -> g(<<\"ana\">>, ok), g(B, ok), g(<<\"maria\"/utf8>>, ok), {#r{n = <<\"bia\">>}, #r{n = <<\"joana\">>}}.",
        [{6, 39, "argument 1 of g/2 is "}, {6, 89, "field n of the record r is "}]},
    {"-kylix_type([{url, [], \"binary()\", \"re:run(Value, \\\"^[a-z]+:\\\", [{capture, none}]) =:= match\", \"is_url(Value)\"}]).\n-type url() :: binary().\n-spec g(url()) -> ok.\ng(_) -> ok.\nf() -> g(<<\"a:b\">>), g(<<\"ab\">>).",
        [{5, 24, "argument 1 of g/1 is "}]},
    {"-kylix_type([{url, [], \"binary()\", \"m:is_url(Value)\", \"\"}, {own, [], \"binary()\", \"no(Value)\", \"\"}]).\n-type url() :: binary().\n-type own() :: binary().\n-spec g(url(), own()) -> ok.\ng(_, _) -> ok.\nno(_) -> false.\nf() -> g(<<\"a:b\">>, <<\"x\">>), no(1).", []},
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
    %% A type of many shapes that contain it, as a syntax tree: 40 to the 6th power of them, if all were opened
    {["-type e() :: leaf", [io_lib:format(" | {s~w, e(), e(), [e()]}", [N]) || N <- lists:seq(1, 40)], ".\n-spec f(e()) -> integer().\nf({s1, A, _, L}) -> length(L) + A."],
        [{3, 33, "the operator '+' expects number() on the right"}]},
    {"f(X) -> Y = if is_atom(X) -> atom_to_list(X); is_binary(X) -> binary_to_list(X); true -> X end, length(Y).", []},
    {"f(X) -> try {ok, list_to_integer(X)} catch _:_ -> error after erase(x) end.", []},
    {"f(X) -> receive {a, Y} -> X ! Y; stop -> exit(X) after 10 -> f(X) end.", []},
    {"-dialyzer({nowarn_function, f/0}).\nf() -> length({a, b}).", []},
    %% Slow constructions: what copies the accumulator
    {"f(L) -> g(L, []).\ng([H | T], Acc) -> g(T, Acc ++ [H]);\ng([], Acc) -> Acc.", [{2, 29, "this '++' copies all of Acc in each turn of the loop: use [X | Acc]"}]},
    %% The same in a .ks, where L.fold([], F) is '.fold'(L, [], F)
    {"f(L) -> '.fold'(L, [], fun(X, Acc) -> '.append'(Acc, [X]) end).\n'.fold'(L, A, F) -> lists:foldl(F, A, L).\n'.append'(A, B) -> A ++ B.", [{1, 39, "this '++' copies all of Acc"}]},
    {"f(L, M) -> '.map'(L, fun(X) -> {X, '.last'(M), '.size'(M)} end).\n'.map'(L, F) -> lists:map(F, L).\n'.last'(L) -> lists:last(L).\n'.size'(L) -> length(L).", [{1, 36, "lists:last/1 goes through all of M"}]},
    {"f([H | T], Acc) -> New = case H of a -> Acc; _ -> lists:append(Acc, [H]) end, f(T, New);\nf([], Acc) -> Acc.", [{1, 51, "this '++' copies all of Acc"}]},
    {"f(S, Acc) -> case g(S) of {ok, D} -> f(S, Acc ++ D); eof -> Acc end.\ng(S) -> get(S).", [{1, 47, "this '++' copies all of Acc"}]},
    {"f([H | T]) -> f(T) ++ [H];\nf([]) -> [].", [{1, 20, "this '++' copies all of the result of f/1"}]},
    {"f(L) -> lists:foldl(fun(X, {N, Acc}) -> {N + 1, Acc ++ [X]} end, {0, []}, L).", [{1, 53, "this '++' copies all of Acc"}]},
    {"f(L) -> (fun G([H | T], A) -> G(T, A ++ [H]); G([], A) -> A end)(L, []).", [{1, 38, "this '++' copies all of A "}]},
    {"f([H | T], Acc) -> f(T, <<H/binary, Acc/binary>>);\nf([], Acc) -> Acc.", [{1, 25, "this binary copies all of Acc"}]},
    %% What goes through a list again
    {"f([_ | T] = L, N) when length(L) > N -> f(T, N);\nf(L, _) -> L.", [{1, 24, "length/1 goes through all of L"}]},
    {"f(L) when length(L) < 3 -> L;\nf([_ | T]) -> f(T).", [{1, 11, "length/1 goes through all of L"}]},
    {"f(L) -> [X / length(L) || X <- L].", [{1, 14, "length/1 goes through all of L"}]},
    {"f(L) -> [lists:nth(I, L) || I <- lists:seq(1, 9)].", [{1, 10, "lists:nth/2 goes through L from the start"}]},
    {"f(L, M) -> lists:map(fun(X) -> X + lists:last(M) end, L).", [{1, 36, "lists:last/1 goes through all of M"}]},
    %% The same things where they do not repeat
    {"f([H | T], Acc) -> f(T, H ++ Acc);\nf([], Acc) -> Acc ++ [z].", []},
    {"f([H | T], Acc) -> f(T, <<Acc/binary, H/binary>>);\nf([], Acc) -> Acc.", []},
    {"f(0, Acc) -> Acc;\nf(N, Acc) -> f(N div 256, <<(N rem 256), Acc/binary>>).", []},
    {"f({L, X, R}) -> f(L) ++ [X] ++ f(R);\nf(nil) -> [].", []},
    {"f([_ | _] = L, X) when length(L) > 9 -> X;\nf(L, X) -> [length(L), X].", []},
    {"f(L, undefined) -> f(L, length(L));\nf([_ | T], N) -> f(T, N - 1);\nf([], N) -> N.", []},
    {"f([_ | T], -1, Acc) -> N = length(Acc), f(T, N, Acc);\nf([H | T], N, Acc) -> f(T, N, [H | Acc]);\nf([], N, _) -> N.", []},
    {"f(P, D, N) when is_list(N) -> f(P, D ++ N, false);\nf(P, D, false) -> P ! D.", []},
    {"f(L) -> lists:foldl(fun(X, Acc) -> Acc ++ [X, L] end, [], [a, b]).", []},
    {"f(L) -> [length(X) || X <- L] ++ [N || X <- L, N <- [length(X)]].", []},
    {"f(L) -> [X || X <- lists:seq(1, length(L))].", []},
    {"f(L) -> receive X -> [length(L)], f([X | L]) end.", []},
    {"f(X) -> X = X, f(X).", []}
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

%% The compiler itself: every function has a specification, and does what it says.
sources() ->
    [_, _ | _] = Files = filelib:wildcard("../erl/*.erl"),
    lists:append([case compile:file(F, [binary, return, type_errors, nowarn_core, warn_missing_spec_all]) of
        {ok, _, _, Ws} -> [{F, W} || {_, L} <- Ws, {_, erl_lint, D} = W <- L, not made(D)];
        Error -> [{F, Error}]
    end || F <- Files]).

%% The functions that the translator of .ks adds, as '.map'/2 and '~in'/2.
made({missing_spec, {F, _}}) -> lists:member(hd(atom_to_list(F)), ".~");
made(_) -> false.

warnings(Text, Opts) ->
    {ok, _, _, Ws} = compile(Text, [return_warnings | Opts]),
    lists:sort(lists:append([W || {_, W} <- Ws])).

compile(Text, Opts) ->
    ok = file:write_file("types/c.erl", ["-module(c).\n-compile([export_all, nowarn_export_all]).\n", Text]),
    compile:file("types/c.erl", [binary, return_errors | Opts]).

options() ->
    Bad = "f() -> length({a, b}).\n",
    Slow = "f([H | T]) -> f(T) ++ [H];\nf([]) -> [].\n",
    %% One clause is an assertion, and a clause for some errors takes the errors.
    Missing = "-spec f(start | stop | {send, binary()}) -> ok.\nf(start) -> ok;\nf({send, _}) -> ok.\n"
        "g(F) -> case file:read_file(F) of {ok, B} -> B; {error, enoent} -> none end.\n"
        "-spec h(integer() | none) -> a | b.\nh(N) when is_integer(N), N > 0 -> a;\nh(N) when is_integer(N) -> b.\n"
        "-spec i(ok | {error, a | b} | {warning, term()}) -> ok.\ni(X) -> case X of ok -> ok; {error, a} -> ok end.\n"
        "-spec j(ok | {error, a}) -> ok.\nj(X) -> case X of ok -> ok end.\n",
    Checks = [
        {default, length(warnings(Bad, [])) > 0},
        {nowarn_types, [] =:= [W || {_, kylix_mid, _} = W <- warnings(Bad, [nowarn_types])]},
        {nowarn_types_in_the_module, [] =:= [W || {_, kylix_mid, _} = W <- warnings(["-compile(nowarn_types).\n", Bad], [])]},
        {nowarn_performance, [] =:= warnings(Slow, [nowarn_performance])},
        {nowarn_performance_in_the_module, [] =:= warnings(["-compile(nowarn_performance).\n", Slow], [])},
        {nowarn_types_keeps_performance, 1 =:= length(warnings(Slow, [nowarn_types]))},
        {performance_without_dialyzer, 1 =:= length(without_dialyzer(fun() -> warnings(Slow, [type_debug]) end))},
        {performance_is_no_error, ok =:= element(1, compile(Slow, [type_errors, warnings_as_errors, return_warnings]))},
        {missing_clauses_are_not_told, [] =:= warnings(Missing, [])},
        {missing_clauses, [{4, "no clause for 'stop'"}, {8, "no clause for 'none'"}, {11, "no clause for {'warning',_}"}]
            =:= [{L, lists:flatten(M:format_error(D))} || {{L, _}, M, D} <- warnings(Missing, [warn_missing_clauses])]},
        {missing_clauses_are_no_error, ok =:= element(1, compile(Missing, [warn_missing_clauses, type_errors, return_warnings]))},
        {type_errors, error =:= element(1, compile(Bad, [type_errors, return_warnings]))},
        {type_errors_without_errors, ok =:= element(1, compile("f() -> 1.\n", [type_errors, return_warnings]))},
        %% A build that fails with warnings does not start to fail because of the types.
        {warnings_as_errors, ok =:= element(1, compile(Bad, [warnings_as_errors, nowarn_core, return_warnings]))},
        {official_as_errors, error =:= element(1, compile("f() -> {a, b}, ok.\n", [warnings_as_errors, return_warnings]))}
    ],
    [{option, Name} || {Name, false} <- Checks].

kspc() ->
    Source = "-module(kspc).\n-export([f/1, identity/1]).\n-export_type([value/0]).\n"
        "-type value() :: integer().\n-type private() :: atom().\n"
        "-spec f(value()) -> value().\n-spec hidden() -> atom().\n"
        "-spec identity(T) -> T when T :: term().\nidentity(X) -> X.\n"
        "-record(meta, {id}).\nf(X) -> X.\nhidden() -> ok.\n",
    ok = file:write_file("types/kspc.ks", Source),
    {ok, Forms} = epp:parse_file("types/kspc.ks", []),
    {ok, Beam} = kylix_beam:erl_module(Forms, [], [], []),
    {ok, {kspc, [{"KSpc", Data}]}} = beam_lib:chunks(Beam, ["KSpc"]),
    Kept = binary_to_term(Data),
    [{attribute, 0, kylix_interface, {true, Hash}}] = [F || {attribute, _, kylix_interface, _} = F <- Kept],
    Checks = [
        {interface_hash, is_binary(Hash) andalso byte_size(Hash) =:= 16},
        {exported_spec, lists:any(fun({attribute, _, spec, {{f, 1}, _}}) -> true; (_) -> false end, Kept)},
        {generic_spec_saved, lists:any(fun({attribute, _, spec, {{identity, 1}, _}}) -> true; (_) -> false end, Kept)},
        {private_spec_omitted, not lists:any(fun({attribute, _, spec, {{hidden, 0}, _}}) -> true; (_) -> false end, Kept)},
        {types_saved, lists:any(fun({attribute, _, type, {value, _, _}}) -> true; (_) -> false end, Kept)},
        {record_saved, lists:any(fun({attribute, _, record, {meta, _}}) -> true; (_) -> false end, Kept)}
    ],
    [{kspc, Name} || {Name, false} <- Checks].

remote_specs() ->
    Local = "-module(local_contract).\n-export([value/0]).\n-spec value() -> string().\nvalue() -> <<\"ok\">>.\n",
    {ok, LocalCode} = kylix_ks:string(Local, "types/local_contract.ks"),
    HasLocalSpec = string:find(unicode:characters_to_list(LocalCode), "unicode:unicode_binary()") =/= nomatch,
    Source = "-module(remote_contract).\n-export([value/0, identity/1, reverse_list/1]).\n-spec value() -> atom().\nvalue() -> ok.\n"
        "-spec identity(T) -> T when T :: term().\nidentity(X) -> X.\n"
        "-spec reverse_list([T]) -> [T] when T :: term().\nreverse_list(Xs) -> lists:reverse(Xs).\n",
    ok = file:write_file("types/remote_contract.erl", Source),
    {ok, remote_contract, Beam} = compile:file("types/remote_contract.erl", [binary]),
    ok = file:write_file("types/remote_contract.beam", Beam),
    {module, remote_contract} = code:load_binary(remote_contract, "types/remote_contract.beam", Beam),
    ok = file:delete("types/remote_contract.erl"),
    Found = warnings("f() -> remote_contract:value() + 1.", []),
    HasRemoteSpec = lists:any(fun({_, kylix_mid, W}) ->
        string:find(lists:flatten(kylix_mid:format_error(W)), "atom()") =/= nomatch;
        (_) -> false
    end, Found),
    Caller = "-module(remote_caller).\n-export([f/0, g/0, h/0, m/0, tm/1]).\n"
        "-spec f() -> [integer()].\n"
        "f() -> remote_contract:identity([1, 2]).map(fun erlang:abs/1).\n"
        "-spec g() -> [integer()].\n"
        "g() -> remote_contract:reverse_list([1, 2]).map(fun erlang:abs/1).\n"
        "-spec h() -> [integer()].\n"
        "h() -> X = remote_contract:identity([1, 2]), X.map(fun erlang:abs/1).\n"
        "-spec m() -> [integer()].\n"
        "m() -> M = #{itens => [1, 2]}, M.itens.map(fun erlang:abs/1).\n"
        "-spec tm(map()) -> map().\n"
        "tm(S) -> try maybe A = S?.a ?? #{}, B = #{x => 1}, #{A, B} end catch _:_ -> #{} end.\n",
    {ok, CallerCode} = kylix_ks:string(Caller, "types/remote_caller.ks"),
    CallerText = unicode:characters_to_list(CallerCode),
    HasGenericSpec = string:find(CallerText, "f() -> lists:map(") =/= nomatch,
    HasNestedGenericSpec = string:find(CallerText, "g() -> lists:map(") =/= nomatch,
    HasVarGenericSpec = string:find(CallerText, "X = remote_contract:identity([1, 2]), lists:map(") =/= nomatch,
    HasMapFieldMethod = string:find(CallerText, "M = #{itens => [1, 2]}, lists:map(") =/= nomatch,
    HasTryMaybeMapMerge = string:find(CallerText, "maps:merge(A,") =/= nomatch,
    [{local_spec_translation, unicode:characters_to_list(LocalCode)} || not HasLocalSpec]
        ++ [{remote_contract_spec, Found} || not HasRemoteSpec]
        ++ [{remote_generic_spec, CallerText} || not HasGenericSpec]
        ++ [{remote_nested_generic_spec, CallerText} || not HasNestedGenericSpec]
        ++ [{remote_var_generic_spec, CallerText} || not HasVarGenericSpec]
        ++ [{map_field_method, CallerText} || not HasMapFieldMethod]
        ++ [{try_maybe_map_merge, CallerText} || not HasTryMaybeMapMerge].

zero_arity_specs() ->
    Source = "-module(zero_arity_contract).\n-export([f/0]).\n-spec zero() -> integer().\nzero() -> 1.\n-spec f() -> integer().\nf() -> zero().\n",
    {ok, Code} = kylix_ks:string(Source, "types/zero_arity_contract.ks"),
    HasCall = string:find(unicode:characters_to_list(Code), "f() -> zero()") =/= nomatch,
    [{zero_arity_spec, unicode:characters_to_list(Code)} || not HasCall].

known_methods() ->
    Source = "-module(method_known).\n-export([f/0, g/0, h/1]).\n-spec f() -> [integer()].\nf() -> [1, 2].map(fun erlang:abs/1).\n-spec g() -> [[integer()]].\ng() -> [1, 2].chunk(1).\n-spec h([T]) -> T when T :: term().\nh(V) -> V.first().\n",
    {ok, Code} = kylix_ks:string(Source, "types/method_known.ks"),
    Text = unicode:characters_to_list(Code),
    HasDirectCall = string:find(Text, "f() -> lists:map(") =/= nomatch,
    HasTemplateHelper = string:find(Text, "'~chunk'(") =/= nomatch,
    ok = file:write_file("types/method_known.erl", Code),
    Compiles = case compile:file("types/method_known.erl", [binary]) of
        {ok, method_known, Beam} ->
            {module, method_known} = code:load_binary(method_known, "types/method_known.erl", Beam),
            apply(method_known, h, [[1, 2]]) =:= 1;
        _ -> false
    end,
    [{known_list_method, Text} || not HasDirectCall]
        ++ [{method_template_helper, Text} || not HasTemplateHelper]
        ++ [{method_template_scope, Text} || not Compiles].

strict_contracts() ->
    %% Mandatory typing in .ks without flags (#165):
    %% Direct any()/term() rejected in -spec, -type, -opaque, -record
    BadSpec = kylix_ks:string("-module(s1).\n-export([f/1]).\n-spec f(any()) -> integer().\nf(_) -> 1.\n", "types/s1.ks"),
    BadType = kylix_ks:string("-module(s2).\n-type t() :: term().\n", "types/s2.ks"),
    BadRecord = kylix_ks:string("-module(s3).\n-record(r, {x :: any()}).\n", "types/s3.ks"),
    %% Polymorphic when T :: term() allowed (with -spec on all named functions)
    GoodPoly = kylix_ks:string("-module(s4).\n-export([id/1]).\n-spec id(T) -> T when T :: term().\nid(X) -> X.\n", "types/s4.ks"),
    %% Public AND private functions without -spec rejected
    MissingExport = kylix_ks:string("-module(s5).\n-export([pub/1]).\npub(X) -> priv(X).\n-spec priv(integer()) -> integer().\npriv(X) -> X.\n", "types/s5.ks"),
    MissingPriv = kylix_ks:string("-module(s6).\n-export([pub/1]).\n-spec pub(integer()) -> integer().\npub(X) -> priv(X).\npriv(X) -> X.\n", "types/s6.ks"),
    %% Both public and private with -spec accepted
    GoodBoth = kylix_ks:string("-module(s7).\n-export([pub/1]).\n-spec pub(integer()) -> integer().\npub(X) -> priv(X).\n-spec priv(integer()) -> integer().\npriv(X) -> X.\n", "types/s7.ks"),
    %% Old -strict_types directive and strict_types option rejected
    OldDir = kylix_ks:string("-module(s8).\n-strict_types(on).\n", "types/s8.ks"),
    OldOpt = kylix_ks:string("-module(s9).\n", "types/s9.ks", #{strict_types => true}),
    %% .erl files remain unaffected
    ErlOk = kylix_ks:string("-module(s10).\n-export([f/1]).\n-spec f(any()) -> term().\nf(X) -> X.\n", "types/s10.erl"),
    Checks = [
        {bad_spec, case BadSpec of {error, {3, 9, _}} -> true; _ -> false end},
        {bad_type, case BadType of {error, {2, 14, _}} -> true; _ -> false end},
        {bad_record, case BadRecord of {error, {2, 18, _}} -> true; _ -> false end},
        {good_poly, case GoodPoly of {ok, B} -> string:find(unicode:characters_to_list(B), "-compile(type_errors).") =/= nomatch; _ -> false end},
        {missing_export, case MissingExport of {error, {3, 1, _}} -> true; _ -> false end},
        {missing_priv, case MissingPriv of {error, {5, 1, _}} -> true; _ -> false end},
        {good_both, element(1, GoodBoth) =:= ok},
        {old_directive_rejected, element(1, OldDir) =:= error},
        {old_option_rejected, element(1, OldOpt) =:= error},
        {erl_unaffected, element(1, ErlOk) =:= ok}
    ],
    [{strict_contracts, Name} || {Name, false} <- Checks].

%% An Erlang without the application that has the algebra of types.
without_dialyzer(F) ->
    Path = code:get_path(),
    [code:del_path(P) || P <- Path, string:find(P, "dialyzer") =/= nomatch],
    [begin code:purge(M), code:delete(M), code:purge(M) end || M <- [erl_types, erl_bif_types]],
    {error, _} = code:ensure_loaded(erl_types),
    try F() after code:set_path(Path) end.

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
