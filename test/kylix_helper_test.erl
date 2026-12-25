%% Module helpers: replacing and adding functions of a module that is already compiled.
%% run() tests the helpers loaded in a running system; it starts others with KYLIX_HELPERS.
-module(kylix_helper_test).
-export([run/0]).
-compile(nowarn_deprecated_catch).

-define(FOO, "-module(foo). -compile(no_inline). -vsn(\"7\"). -export([calc/1, twice/1, funs/0, wait/1, loop/1, up/1, new/0, crash/1, secret/1]).
    calc(X) -> X + 1.
    twice(X) -> calc(calc(X)).
    funs() -> [fun calc/1, fun foo:calc/1, fun(X) -> calc(X) end].
    wait(From) -> receive {From, stop} -> From ! {self(), stopped}; {From, X} when X > 100 -> From ! {self(), calc(X)}, wait(From) end.
    loop(0) -> done; loop(N) -> loop(N - 1).
    up([H | T]) -> [H * 2 | up(T)]; up([]) -> [].
    new() -> spawn_link(foo, wait, [self()]).
    hidden(X) -> {hidden, X}.
    secret(X) -> hidden(X).
    crash(X) -> [calc(X)].").

run() ->
    Dir = filename:absname("helper_test"),
    _ = file:del_dir_r(Dir),
    ok = file:make_dir(Dir),
    true = code:add_patha(Dir),
    put(dir, Dir),
    Tests = [explicit, replace, add, inherited, processes, stack, conflicts, versions, reload, native, no_native, start, attributes],
    Failed = [T || T <- Tests, not try test(T), io:format("  ok ~p~n", [T]), true
                                   catch C:R:St -> io:format("  FAILED ~p: ~p~n", [T, {C, R, St}]), false end],
    ok = file:del_dir_r(Dir),
    io:format("helpers: ~p of ~p passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(length(Failed)).

%% Compile without loading, and load.
make(Src) -> make(get(dir), Src).
make(Dir, Text) ->
    Src = lists:flatten(Text),
    {match, [Name]} = re:run(Src, "-module\\((\\w+)\\)", [{capture, [1], list}]),
    File = filename:join(get(dir), Name ++ ".erl"),
    ok = file:write_file(File, Src),
    case compile:file(File, [{outdir, Dir}, return_errors]) of {ok, M} -> M; Error -> Error end.
%% A helper is also put in use.
load(Src) ->
    M = make(Src),
    code:purge(M),
    case {code:load_file(M), string:find(Src, "-helper(")} of
        {{error, E}, _} -> E;
        {_, nomatch} -> ok;
        _ -> case kylix_helper:load(M) of ok -> ok; {error, E} -> E end
    end.
unload(Ms) -> [begin code:purge(M), code:delete(M), code:purge(M), file:delete(filename:join(get(dir), atom_to_list(M) ++ ".beam")) end || M <- Ms], ok.
status() -> [{F, A, S} || {{_, F, A}, _, S} <- kylix_helper:list()].

test(explicit) ->
    %% Loading does nothing; load/1 does, and unload/1 undoes it.
    ok = load(?FOO),
    H = "-module(foo_helper). -helper(foo). -replace([calc/1]). -export([calc/1, dobro/1]). calc(X) -> {~p, inherited(X)}. dobro(X) -> X * 2.",
    make(io_lib:format(H, [1])),
    {module, foo_helper} = code:load_file(foo_helper),
    {[], 2, false} = {status(), foo:calc(1), erlang:function_exported(foo, dobro, 1)},
    code:purge(foo_helper), code:delete(foo_helper), code:purge(foo_helper),
    ok = kylix_helper:load(foo_helper),
    ok = kylix_helper:load(foo_helper),
    {{1, 2}, 2, [{calc, 1, replaced}, {dobro, 1, added}]} = {foo:calc(1), foo:dobro(1), status()},
    %% In use, it can be loaded again.
    make(io_lib:format(H, [2])), code:purge(foo_helper),
    {module, foo_helper} = code:load_file(foo_helper),
    {2, 2} = foo:calc(1),
    ok = kylix_helper:unload(foo_helper),
    {[], 2, {module, foo_helper}} = {status(), foo:calc(1), code:ensure_loaded(foo_helper)},
    {error, not_in_use} = kylix_helper:unload(foo_helper),
    {error, not_a_helper} = kylix_helper:load(foo),
    {error, nofile} = kylix_helper:load(no_such_module),
    {'EXIT', {badarg, _}} = catch kylix_helper:unload("x"),
    %% All or nothing.
    {{foo, none, 0}, no_such_function} = load("-module(foo_helper). -helper(foo). -replace([calc/1, none/0]). -export([calc/1, none/0]). calc(X) -> X. none() -> 1."),
    {[], 2} = {status(), foo:calc(1)},
    unload([foo_helper, foo]);
test(replace) ->
    ok = load(?FOO),
    {2, 3} = {foo:calc(1), foo:twice(1)},
    Funs = foo:funs(),
    ok = load("-module(foo_helper). -helper(foo). -replace([calc/1, hidden/1]). -export([calc/1, hidden/1]). calc(X) -> X * 10. hidden(X) -> {seen, X}."),
    [{calc, 1, replaced}, {hidden, 1, replaced}] = status(),
    M = list_to_atom("foo"),
    [10, 10, 10, 10] = [foo:calc(1), M:calc(1), apply(foo, calc, [1]), erlang:apply(foo, calc, [id(1)])],
    100 = foo:twice(1),
    %% Funs made before it too.
    [[10, 10, 10] = [F(1) || F <- Fs] || Fs <- [Funs, foo:funs()]],
    [10, 20] = lists:map(fun foo:calc/1, [1, 2]),
    %% A function that is not exported is replaced inside its module only.
    {seen, 1} = foo:secret(1),
    false = erlang:function_exported(foo, hidden, 1),
    {'EXIT', {undef, _}} = catch foo:hidden(1),
    false = lists:any(fun({F, _}) -> F =:= 'inherited calc' end, foo:module_info(exports)),
    {done, [2, 4, 6]} = {foo:loop(100000), foo:up([1, 2, 3])},
    %% Without the helper, the original.
    unload([foo_helper]),
    {[], 2, 3, {hidden, 1}} = {status(), foo:calc(1), foo:twice(1), foo:secret(1)},
    [2, 2, 2] = [F(1) || F <- Funs],
    unload([foo]);
test(add) ->
    %% Before the module it is for.
    ok = load("-module(foo_helper). -helper(foo). -export([dobro/1]). dobro(X) -> foo:calc(X) * 2."),
    make(?FOO),
    [{dobro, 1, waiting}] = status(),
    4 = foo:dobro(1),
    [{dobro, 1, added}] = status(),
    {4, 4, true, true} = {apply(foo, dobro, [1]), (fun foo:dobro/1)(1), erlang:function_exported(foo, dobro, 1), lists:member({dobro, 1}, foo:module_info(exports))},
    unload([foo_helper]),
    {'EXIT', {undef, _}} = catch foo:dobro(id(1)),
    unload([foo]);
test(inherited) ->
    ok = load(?FOO),
    ok = load("-module(foo_helper). -helper(foo). -replace([calc/1, loop/1, up/1]). -export([calc/1, loop/1, up/1]).
        calc(X) when X < 0 -> 0;
        calc(X) -> F = fun(Y) -> inherited(Y) end, {inherited(X), F(X)}.
        loop(N) -> case N rem 2 of 0 -> inherited(N); _ -> put(odd, N), inherited(N) end.
        up(L) -> [mark | inherited(L)]."),
    {0, {6, 6}} = {foo:calc(-5), foo:calc(5)},
    %% The original calls itself through the helper.
    {done, 1} = {foo:loop(1001), erase(odd)},
    [mark, 2, mark, 4, mark] = foo:up([1, 2]),
    {error, _, _} = make("-module(bad_helper). -helper(foo). -replace([calc/1]). -export([calc/1]). calc(X) -> inherited(X, 1)."),
    unload([foo_helper, foo]);
test(processes) ->
    ok = load(?FOO),
    P = foo:new(),
    Ask = fun(X) -> P ! {self(), 1}, P ! {self(), X}, receive {P, R} -> R after 1000 -> timeout end end,
    201 = Ask(200),
    %% A process in the middle of a receive goes on, and calls the new function.
    ok = load("-module(foo_helper). -helper(foo). -replace([calc/1, wait/1]). -export([calc/1, wait/1]).
        calc(X) -> {new, X}.
        wait(From) -> put(helped, true), inherited(From)."),
    {new, 200} = Ask(200),
    {new, 300} = Ask(300),
    {dictionary, D} = process_info(P, dictionary),
    true = proplists:get_value(helped, D),
    unload([foo_helper]),
    [301, 401] = [Ask(300), Ask(400)],
    stopped = Ask(stop),
    unload([foo]);
test(stack) ->
    ok = load(?FOO),
    ok = load("-module(foo_helper). -helper(foo). -replace([calc/1]). -export([calc/1]). calc(X) -> [inherited(X)]."),
    {badarith, [{foo, calc, 1, _}, {foo_helper, calc, 1, _}, {foo, crash, 1, _} | _]} =
        try foo:crash(id(a)) catch error:R:St -> {R, [T || T <- St, element(1, T) =/= erlang]} end,
    unload([foo_helper, foo]);
test(conflicts) ->
    ok = load(?FOO),
    H = "-module(~s). -helper(foo). ~s -export([calc/1]). calc(X) -> {~s, X}.",
    Helper = fun(Name, Replace) -> load(lists:flatten(io_lib:format(H, [Name, Replace, Name]))) end,
    {{foo, calc, 1}, not_in_replace} = Helper("one", ""),
    {{foo, none, 0}, not_exported} = Helper("one", "-replace([none/0])."),
    ok = Helper("one", "-replace([calc/1])."),
    {{foo, calc, 1}, in_another_helper} = Helper("two", "-replace([calc/1])."),
    {one, 1} = foo:calc(1),
    {{foo, none, 0}, no_such_function} = load("-module(two). -helper(foo). -replace([none/0]). -export([none/0]). none() -> 1."),
    %% The compiler put a copy of it in secret/1.
    ok = load("-module(bar). -export([secret/1]). hidden(X) -> {hidden, X}. secret(X) -> hidden(X)."),
    {{bar, hidden, 1}, is_inlined} = load("-module(two). -helper(bar). -replace([hidden/1]). -export([hidden/1]). hidden(_) -> 1."),
    {{foo, hidden, 1}, not_in_replace} = load("-module(two). -helper(foo). -export([hidden/1]). hidden(_) -> 1."),
    [{{erlang, F, A}, is_an_instruction} = load(lists:flatten(io_lib:format(
        "-module(two). -helper(erlang). -compile({no_auto_import, [~p/~p]}). -replace([~p/~p]). -export([~p/~p]). ~p(~s) -> 1.", [F, A, F, A, F, A, F, V])))
     || {F, A, V} <- [{length, 1, "_"}, {'+', 2, "_, _"}, {apply, 3, "_, _, _"}, {is_atom, 1, "_"}]],
    [{calc, 1, replaced}] = status(),
    unload([one, two, foo]);
test(versions) ->
    ok = load(?FOO),
    H = "-module(foo_helper). -helper({foo, ~s}). -replace([calc/1]). -export([calc/1]). calc(X) -> {new, X}.",
    ok = load(lists:flatten(io_lib:format(H, ["\"7\""]))),
    {[{calc, 1, replaced}], {new, 1}} = {status(), foo:calc(1)},
    {{foo, calc, 1}, other_version} = load(lists:flatten(io_lib:format(H, ["\"8\""]))),
    {{new, 1}, true} = {foo:calc(1), kylix_helper:unload(foo_helper) =:= ok},
    %% Before the module it is for.
    unload([foo]),
    ok = load(lists:flatten(io_lib:format(H, ["\"8\""]))),
    ok = load(?FOO),
    {[{calc, 1, {ignored, other_version}}], 2} = {status(), foo:calc(1)},
    ok = load(re:replace(?FOO, "\"7\"", "\"8\"", [{return, list}])),
    {[{calc, 1, replaced}], {new, 1}} = {status(), foo:calc(1)},
    unload([foo_helper, foo]);
test(reload) ->
    ok = load(?FOO),
    ok = load("-module(foo_helper). -helper(foo). -replace([calc/1]). -export([calc/1]). calc(X) -> {one, X}."),
    %% A new version of the module gets it again, and may not have the function any more.
    ok = load(re:replace(?FOO, "X \\+ 1", "X + 2", [{return, list}])),
    {one, 1} = foo:calc(1),
    [begin ok = load("-module(foo_helper). -helper(foo). -replace([calc/1]). -export([calc/1]). calc(X) -> {" ++ integer_to_list(N) ++ ", inherited(X)}."),
           {N, 3} = foo:calc(1) end || N <- lists:seq(1, 20)],
    ok = load("-module(foo). -export([other/0]). other() -> 1."),
    {[{calc, 1, {ignored, no_such_function}}], 1} = {status(), foo:other()},
    {'EXIT', {undef, _}} = catch foo:calc(id(1)),
    ok = load(?FOO),
    {20, 2} = foo:calc(1),
    unload([foo_helper, foo]);
test(native) ->
    %% BIFs and NIFs, that the VM does in Rust.
    ok = load("-module(e_helper). -helper(erlang). -replace([system_time/0, phash2/1, adler32/1, exit/2]). -export([system_time/0, phash2/1, adler32/1, exit/2]).
        system_time() -> {fixed, is_integer(inherited())}. phash2(X) -> {mine, inherited(X)}. adler32(B) -> {mine, inherited(B)}.
        exit(P, R) -> {would_exit, P, R}."),
    ok = load("-module(l_helper). -helper(lists). -replace([reverse/2, member/2]). -export([reverse/2, member/2]).
        reverse(A, B) -> put(reversed, true), inherited(A, B). member(A, B) -> inherited(A, B)."),
    ok = load("-module(t_helper). -helper(ets). -replace([lookup/2]). -export([lookup/2]). lookup(T, K) -> {mine, inherited(T, K)}."),
    ok = load("-module(m_helper). -helper(math). -replace([pi/0, sqrt/1]). -export([pi/0, sqrt/1]). pi() -> 3. sqrt(X) when X < 0 -> nan; sqrt(X) -> inherited(X)."),
    {fixed, true} = erlang:system_time(),
    [{mine, H}, {mine, H}, {mine, H}] = [erlang:phash2(a), apply(erlang, phash2, [a]), (fun erlang:phash2/1)(a)],
    true = is_integer(H),
    {mine, 38600999} = erlang:adler32("abc"),
    {would_exit, _, kill} = exit(self(), kill),
    {[3, 2, 1], true} = {lists:reverse([1, 2, 3]), erase(reversed)},
    {true, false} = {lists:member(1, [1]), lists:member(2, [1])},
    T = ets:new(t, []), ets:insert(T, {a, 1}),
    {mine, [{a, 1}]} = ets:lookup(T, a),
    {'EXIT', {badarg, _}} = catch ets:lookup(id(none), a),
    {3, nan, 3.0} = {math:pi(), math:sqrt(-1), math:sqrt(9)},
    unload([e_helper, l_helper, t_helper, m_helper]),
    [{a, 1}] = ets:lookup(T, a),
    H = erlang:phash2(a),
    ok;
test(no_native) ->
    %% What they are for: one function needs something this VM does not have.
    ok = load("-module(foo). -export([open/1, size/1]). -nifs([open_nif/1]).
        open(F) -> H = open_nif(F), {ok, H}. size(F) -> {ok, H} = open(F), byte_size(H).
        open_nif(_) -> erlang:nif_error(not_loaded)."),
    {'EXIT', {not_loaded, _}} = catch foo:size("x"),
    ok = load("-module(foo_helper). -helper(foo). -replace([open_nif/1]). -export([open_nif/1]). open_nif(F) -> list_to_binary(F)."),
    3 = foo:size("abc"),
    unload([foo_helper, foo]);
test(start) ->
    %% From the start, for modules of OTP that the system itself uses.
    Dir = filename:join(get(dir), "helpers"),
    ok = file:make_dir(Dir),
    s_helper = make(Dir, "-module(s_helper). -helper(string). -replace([trim/1]). -export([trim/1, shout/1]). trim(S) -> {trimmed, inherited(S)}. shout(S) -> string:uppercase(S) ++ \"!\"."),
    i_helper = make(Dir, "-module(i_helper). -helper(init). -replace([get_plain_arguments/0]). -export([get_plain_arguments/0]). get_plain_arguments() -> [\"mine\" | inherited()]."),
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Run = fun(Path, Code) -> os:cmd("KYLIX_HELPERS='" ++ Path ++ "' '" ++ Erl ++ "' -noinput -eval 'io:format(\"~p\", [" ++ Code ++ "]), halt().' -extra x 2>&1") end,
    "{{trimmed,\"a\"},\"A!\",[\"mine\",\"x\"]}" = Run(Dir, "{string:trim(\" a \"), string:shout(\"a\"), init:get_plain_arguments()}"),
    "[{{init,get_plain_arguments,0},i_helper,replaced},\n {{string,shout,1},s_helper,added},\n {{string,trim,1},s_helper,replaced}]" = Run(Dir, "kylix_helper:list()"),
    "{trimmed,\"a\"}" = Run(filename:join(Dir, "s_helper.beam") ++ ":", "string:trim(\" a \")"),
    "KYLIX_HELPERS: " ++ _ = Run("/none.beam", "1"),
    s_helper = make(Dir, "-module(s_helper). -helper(init). -export([get_plain_arguments/0]). get_plain_arguments() -> []."),
    match = re:run(Run(Dir, "1"), "init:get_plain_arguments/0: in_another_helper", [{capture, none}]),
    ok;
test(attributes) ->
    %% All that a module says besides its functions, by the way of erlc.
    ok = load("-module(foo). -vsn(\"1.2\"). -author(me). -behaviour(supervisor). -list([a, b]). -on_load(start/0). -callback cb(integer()) -> ok. -callback opt() -> ok.
        -optional_callbacks([opt/0]). -export([init/1, state/0, rec/0]). -export_record([pt]). -record #pt{x = 1, y}.
        start() -> persistent_term:put(foo_loaded, yes), ok. state() -> persistent_term:get(foo_loaded, no).
        init(X) -> X. rec() -> R = #pt{y = 2}, {R#pt.x, R#pt.y}."),
    [{author, [me]}, {behaviour, [supervisor]}, {list, [a, b]}, {vsn, "1.2"}] = lists:sort(foo:module_info(attributes)),
    {yes, {1, 2}, [{cb, 1}, {opt, 0}], [{opt, 0}]} = {foo:state(), foo:rec(), foo:behaviour_info(callbacks), foo:behaviour_info(optional_callbacks)},
    unload([foo]).

id(X) -> X.
