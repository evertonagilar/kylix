-module(kylix_vm_test).
-export([main/1, run/0, ring_node/2]).

-record(person, {name = "anon", age = 0}).
-record #pt{x = 0, y = 0}.

main(_) ->
    run().

run() ->
    Tests = [
        {arith_bigint, fun test_arith_bigint/0},
        {tco_100k, fun test_tco/0},
        {guards_patterns, fun test_guards_patterns/0},
        {try_catch_unwind, fun test_try_catch/0},
        {processes_ring, fun test_processes/0},
        {funs_closures, fun test_funs/0},
        {maps, fun test_maps/0},
        {binaries_utf, fun test_binaries/0},
        {records_trad, fun test_records/0},
        {native_records_eep79, fun test_native_records/0},
        {comprehensions_otp29, fun test_comprehensions/0},
        {maybe_expr, fun test_maybe/0},
        {ets_pdict_etf_md5, fun test_ets_etf_md5/0}
    ],
    lists:foreach(
        fun({Name, F}) ->
            ok = F(),
            io:format("  [PASS] vm:~p~n", [Name])
        end,
        Tests
    ),
    io:format("All ~p Kylix VM runtime suites PASSED!~n", [length(Tests)]),
    ok.

test_arith_bigint() ->
    42 = 6 * 7,
    -3 = -10 div 3,
    -1 = -10 rem 3,
    Big1 = 1 bsl 200,
    Big2 = Big1 + 123456789012345678901234567890,
    123456789012345678901234567890 = Big2 - Big1,
    Big3 = (1 bsl 100) * (1 bsl 100),
    true = (Big3 =:= Big1),
    true = (Big2 > Big1),
    true = (1 == 1.0),
    false = (1 =:= 1.0),
    ok.

test_tco() ->
    5000050000 = sum_tail(100000, 0),
    ok.

sum_tail(0, Acc) -> Acc;
sum_tail(N, Acc) -> sum_tail(N - 1, Acc + N).

test_guards_patterns() ->
    in_range = check_range(50),
    out_range = check_range(200),
    {ok, 1, [2, 3]} = match_struct({tag, 1, [2, 3]}),
    ok.

check_range(X) when is_integer(X, 1, 100) -> in_range;
check_range(_) -> out_range.

match_struct({tag, A, [B | C]}) when A < B -> {ok, A, [B | C]}.

test_try_catch() ->
    {caught_error, boom} =
        try
            deep_throw(5)
        catch
            error:boom -> {caught_error, boom}
        end,
    {caught_throw, 99} =
        try
            try
                throw(99)
            catch
                error:_ -> wrong
            end
        catch
            throw:V -> {caught_throw, V}
        end,
    put(after_ran, false),
    done =
        try
            done
        after
            put(after_ran, true)
        end,
    true = get(after_ran),
    {'EXIT', {badarith, _}} = (catch (1 div 0)),
    ok.

deep_throw(0) -> error(boom);
deep_throw(N) -> 1 + deep_throw(N - 1).

test_processes() ->
    Self = self(),
    Last = lists:foldl(
        fun(I, Next) ->
            spawn(?MODULE, ring_node, [I, Next])
        end,
        Self,
        lists:seq(1, 10)
    ),
    Last ! {token, 0},
    Res =
        receive
            {token, Sum} -> Sum
        after 2000 -> timeout
        end,
    55 = Res,
    %% Test register / whereis + immediate timeout
    register(vm_test_self, Self),
    Self = whereis(vm_test_self),
    vm_test_self ! hello_reg,
    hello_reg =
        receive
            hello_reg -> hello_reg
        after 0 -> miss
        end,
    timed_out =
        receive
            never_arrives -> wrong
        after 0 -> timed_out
        end,
    ok.

ring_node(I, Next) ->
    receive
        {token, Acc} ->
            Next ! {token, Acc + I}
    end.

test_funs() ->
    Mul = fun(K) -> fun(X) -> K * X end end,
    35 = (Mul(5))(7),
    Fact = fun F(0) -> 1; F(N) -> N * F(N - 1) end,
    120 = Fact(5),
    [2, 4, 6] = lists:map(fun(X) -> X * 2 end, [1, 2, 3]),
    [2, 4] = lists:filter(fun(X) -> X rem 2 =:= 0 end, [1, 2, 3, 4, 5]),
    15 = lists:foldl(fun(X, Acc) -> X + Acc end, 0, [1, 2, 3, 4, 5]),
    [{1, a}, {2, b}, {3, c}] = lists:keysort(1, [{3, c}, {1, a}, {2, b}]),
    ok.

test_maps() ->
    M0 = #{a => 1, b => 2},
    M1 = M0#{b := 20, c => 30},
    #{a := 1, b := 20, c := 30} = M1,
    3 = map_size(M1),
    M2 = maps:filter(fun(_K, V) -> V >= 20 end, M1),
    #{b := 20, c := 30} = M2,
    2 = map_size(M2),
    ok.

test_binaries() ->
    B = <<3:2, 5:3, 7:3, -42:16/signed-little, "ok">>,
    <<3:2, 5:3, 7:3, -42:16/signed-little, Rest/binary>> = B,
    <<"ok">> = Rest,
    U8 = <<"Olá 🚀"/utf8>>,
    "Olá 🚀" = unicode:characters_to_list(U8),
    U16 = <<16#00E9/utf16-big, 16#1F680/utf16-big>>,
    <<16#00E9/utf16-big, 16#1F680/utf16-big>> = U16,
    ok.

test_records() ->
    P0 = #person{name = "Ada", age = 36},
    P1 = P0#person{age = 37},
    "Ada" = P1#person.name,
    37 = P1#person.age,
    ok.

test_native_records() ->
    P0 = #pt{x = 10},
    true = is_record(P0, pt),
    10 = P0#pt.x,
    0 = P0#pt.y,
    P1 = P0#pt{y = 25},
    #pt{x = X, y = Y} = P1,
    35 = X + Y,
    ok.

test_comprehensions() ->
    %% Strict generator + zip && + multi-valued (EEP-78) + map + binary
    [{1, 10}, {2, 20}, {3, 30}] = [{A, B} || A <:- [1, 2, 3] && B <:- [10, 20, 30]],
    [2, 3, 4, 5] = [Y, Y + 1 || X <- [1, 2], Y = X * 2],
    M = #{K => V * 2 || K := V <:- #{1 => 1, 2 => 2, 3 => 3}},
    #{1 := 2, 2 := 4, 3 := 6} = M,
    <<2, 4, 6>> = << <<(X * 2):8>> || <<X:8>> <= <<1, 2, 3>> >>,
    ok.

test_maybe() ->
    {ok, 15} = maybe_add({ok, 10}, {ok, 5}),
    {error, bad} = maybe_add({ok, 10}, {error, bad}),
    ok.

maybe_add(A, B) ->
    maybe
        {ok, X} ?= A,
        {ok, Y} ?= B,
        {ok, X + Y}
    else
        {error, Reason} -> {error, Reason}
    end.

test_ets_etf_md5() ->
    T = ets:new(vm_test_tab, [set, named_table]),
    true = ets:insert(T, {k1, 100}),
    true = ets:insert(vm_test_tab, {k2, 200}),
    [{k1, 100}] = ets:lookup(T, k1),
    true = ets:delete(T, k1),
    [] = ets:lookup(T, k1),
    Term = {kylix, 1, [<<"abc">>, #{x => 42, y => -999999999999999999999}], 3.5},
    Bin = term_to_binary(Term, [{minor_version, 2}, deterministic]),
    Term = binary_to_term(Bin),
    %% MD5("") = d41d8cd98f00b204e9800998ecf8427e
    <<16#d4, 16#1d, 16#8c, 16#d9, 16#8f, 16#00, 16#b2, 16#04,
      16#e9, 16#80, 16#09, 16#98, 16#ec, 16#f8, 16#42, 16#7e>> = erlang:md5(<<>>),
    ok.
