%%%-------------------------------------------------------------------
%%% Kylix Rigorous Differential BIF Test Suite (`kylix_vm` vs `erl`)
%%% Runs the EXACT same BIF test groups on official `erl` (oracle)
%%% and inside `./build/kylix_vm`, serializing every result via ETF
%%% and asserting strict =:= equality on both values AND exceptions.
%%%-------------------------------------------------------------------
-module(kylix_bif_test).
-export([run/0, main/1, run_all_groups/0]).
-record(rec, {a, b}).

run() ->
    io:format("~n=== Kylix Differential BIF Verification (`kylix_vm` vs `erl`) ===~n~n"),
    OutDir = "build/bif_test",
    ok = filelib:ensure_dir(OutDir ++ "/x"),
    {ok, ?MODULE} = kylix_beam:compile_file("test/kylix_bif_test.erl", [{outdir, OutDir}]),
    Oracle = run_all_groups(),

    VmOut = filename:absname(filename:join(OutDir, "vm_bifs.etf")),
    VmBin = filename:absname("build/kylix_vm"),
    OutAbs = filename:absname(OutDir),
    Cmd = lists:flatten(io_lib:format(
        "timeout 20 \"~s\" -pa \"~s\" -main kylix_bif_test \"~s\" 2>&1; echo \"EXIT=$?\"",
        [VmBin, OutAbs, VmOut])),
    Log = os:cmd(Cmd),
    case string:find(Log, "EXIT=0") of
        nomatch ->
            io:format("  [FAIL] kylix_vm crashed:~n~s~n", [Log]),
            halt(1);
        _ -> ok
    end,
    {ok, Bin} = file:read_file(VmOut),
    VmRes = binary_to_term(Bin),

    {Pass, Fail} = compare_groups(Oracle, VmRes, 0, 0),
    io:format("~n=== Differential BIF Suite: ~p passed, ~p failed ===~n", [Pass, Fail]),
    case Fail of
        0 -> halt(0);
        _ -> halt(1)
    end.

main([OutFile]) ->
    Res = run_all_groups(),
    ok = file:write_file(OutFile, term_to_binary(Res, [{minor_version, 2}, deterministic])),
    ok.

compare_groups([], [], P, F) -> {P, F};
compare_groups([{Name, OList} | TO], [{Name, VList} | TV], P, F) ->
    Mismatches = diff_items(1, OList, VList, []),
    case Mismatches of
        [] ->
            io:format("  [PASS] bif:~-18s (~p/~p exact =:=)~n",
                      [atom_to_list(Name), length(OList), length(OList)]),
            compare_groups(TO, TV, P + length(OList), F);
        _ ->
            io:format("  [FAIL] bif:~-18s (~p/~p mismatched)~n",
                      [atom_to_list(Name), length(Mismatches), length(OList)]),
            lists:foreach(fun({Idx, O, V}) ->
                io:format("         #~p: erl=~p  kylix_vm=~p~n", [Idx, O, V])
            end, lists:sublist(Mismatches, 6)),
            compare_groups(TO, TV, P + length(OList) - length(Mismatches), F + length(Mismatches))
    end.

diff_items(_, [], [], Acc) -> lists:reverse(Acc);
diff_items(I, [A | TA], [B | TB], Acc) ->
    case A =:= B of
        true -> diff_items(I + 1, TA, TB, Acc);
        false -> diff_items(I + 1, TA, TB, [{I, A, B} | Acc])
    end.

safe(F) ->
    try {ok, F()}
    catch C:R -> {exc, C, R}
    end.

run_all_groups() ->
    [
        {erlang_arith, grp_erlang_arith()},
        {erlang_types, grp_erlang_types()},
        {erlang_struct, grp_erlang_struct()},
        {erlang_conv, grp_erlang_conv()},
        {lists, grp_lists()},
        {lists_order, grp_lists_order()},
        {comprehensions, grp_comprehensions()},
        {bits_in_parts, grp_bits_in_parts()},
        {maps, grp_maps()},
        {sets, grp_sets()},
        {binary, grp_binary()},
        {binary_parts, grp_binary_parts()},
        {binary_building, grp_binary_building()},
        {process_state, grp_process_state()},
        {big_rows, grp_big_rows()},
        {unicode, grp_unicode()},
        {string, grp_string()},
        {proplists, grp_proplists()},
        {filename, grp_filename()},
        {io_lib, grp_io_lib()},
        {math, grp_math()},
        {ets, grp_ets()},
        {ets_ranges, grp_ets_ranges()},
        {ets_numbers, grp_ets_numbers()},
        {calendar, grp_calendar()},
        {base64_crypto, grp_base64_crypto()},
        {re, grp_re()},
        {data_structs, grp_data_structs()},
        {web_inet_misc, grp_web_inet_misc()},
        {c_bif_edge_cases, grp_c_bif_edge_cases()},
        {c_bif_otp_suite_edges, grp_c_bif_otp_suite_edges()}
    ].

%% What the process linked to a port gets when another one sends it an exit signal.
port_exit(Reason) ->
    Old = process_flag(trap_exit, true),
    {ok, P} = gen_tcp:listen(0, []),
    {_, M} = spawn_monitor(fun() -> true = exit(P, Reason) end),
    receive {'DOWN', M, _, _, X} -> ok end,
    R = receive {'EXIT', P, Y} -> Y after 200 -> none end,
    catch gen_tcp:close(P),
    receive {'EXIT', P, _} -> ok after 50 -> ok end,
    process_flag(trap_exit, Old),
    {X, R}.

grp_erlang_arith() ->
    [
        %% One that is made in the VM exists before its module is loaded.
        safe(fun() -> [erlang:function_exported(M, F, A) || {M, F, A} <- [{erl_ddll, info, 2}, {re, run, 3}, {re, no, 3}, {erl_tracer, trace, 5}, {prim_zip, open, 1}, {erlang, abs, 1}, {erlang, no, 1}, {no_module, f, 1}]] end),
        safe(fun() -> port_exit(normal) end), safe(fun() -> port_exit(kill) end), safe(fun() -> port_exit(other) end),
        safe(fun() -> [unicode:bin_is_7bit(X) || X <- ["abc", <<"abc">>, <<200>>, <<1:3>>, a]] end),
        safe(fun() -> erlang:localtime_to_universaltime({{2018,2,30},{12,0,0}}) end),
        safe(fun() -> erlang:localtime_to_universaltime(erlang:universaltime_to_localtime({{2018,7,10},{12,0,0}})) end),
        safe(fun() -> +42 end),
        safe(fun() -> -42 end),
        safe(fun() -> bnot 0 end),
        safe(fun() -> bnot (-1) end),
        safe(fun() -> not true end),
        safe(fun() -> not false end),
        safe(fun() -> 10 + 32 end),
        safe(fun() -> 10 - 32 end),
        safe(fun() -> 6 * 7 end),
        safe(fun() -> 10 / 4 end),
        safe(fun() -> -10 div 3 end),
        safe(fun() -> -10 rem 3 end),
        safe(fun() -> 1 div 0 end),
        safe(fun() -> 1 / 0 end),
        safe(fun() -> (1 bsl 100) + (1 bsl 100) end),
        safe(fun() -> (1 bsl 100) bsr 50 end),
        safe(fun() -> 16#F0 band 16#3C end),
        safe(fun() -> 16#F0 bor 16#0F end),
        safe(fun() -> 16#FF bxor 16#0F end),
        safe(fun() -> abs(-99) end),
        safe(fun() -> abs(-3.5) end),
        safe(fun() -> float(7) end),
        safe(fun() -> round(3.6) end),
        safe(fun() -> round(-3.6) end),
        safe(fun() -> trunc(-3.9) end),
        safe(fun() -> ceil(3.1) end),
        safe(fun() -> ceil(-3.1) end),
        safe(fun() -> floor(3.9) end),
        safe(fun() -> floor(-3.1) end),
        safe(fun() -> min(1, 1.0) end),
        safe(fun() -> max(2, 1.5) end),
        safe(fun() -> (1 == 1.0) end),
        safe(fun() -> (1 =:= 1.0) end),
        safe(fun() -> (1 < atom) end),
        safe(fun() -> [1, 2] ++ [3, 4] end),
        safe(fun() -> [1, 2, 3, 2, 1] -- [2, 1] end)
    ].

grp_erlang_types() ->
    [
        safe(fun() -> is_atom(ok) end),
        safe(fun() -> is_boolean(true) end),
        safe(fun() -> is_boolean(ok) end),
        safe(fun() -> is_integer(42) end),
        safe(fun() -> is_integer(1 bsl 100) end),
        safe(fun() -> is_float(1.5) end),
        safe(fun() -> is_number(1.5) end),
        safe(fun() -> is_list([]) end),
        safe(fun() -> is_list([1 | 2]) end),
        safe(fun() -> is_tuple({a, b}) end),
        safe(fun() -> is_map(#{a => 1}) end),
        safe(fun() -> is_binary(<<1, 2>>) end),
        safe(fun() -> is_binary(<<1:3>>) end),
        safe(fun() -> is_bitstring(<<1:3>>) end),
        safe(fun() -> is_pid(self()) end),
        safe(fun() -> is_reference(make_ref()) end),
        safe(fun() -> is_port(self()) end),
        safe(fun() -> is_function(fun(X) -> X end) end),
        safe(fun() -> is_function(fun(X) -> X end, 1) end),
        safe(fun() -> is_function(fun(X) -> X end, 2) end),
        safe(fun() -> is_record({rec, 1, 2}, rec) end),
        safe(fun() -> is_record({rec, 1, 2}, rec, 3) end),
        safe(fun() -> is_record({rec, 1, 2}, rec, 4) end)
    ].

grp_erlang_struct() ->
    [
        safe(fun() -> hd([10, 20]) end),
        safe(fun() -> tl([10, 20]) end),
        safe(fun() -> hd([]) end),
        safe(fun() -> length([a, b, c]) end),
        safe(fun() -> tuple_size({a, b, c}) end),
        safe(fun() -> element(2, {a, b, c}) end),
        safe(fun() -> element(5, {a, b, c}) end),
        safe(fun() -> setelement(2, {a, b, c}, z) end),
        safe(fun() -> tuple_to_list({1, 2, 3}) end),
        safe(fun() -> list_to_tuple([1, 2, 3]) end),
        safe(fun() -> erlang:append_element({1, 2}, 3) end),
        safe(fun() -> erlang:delete_element(2, {1, 2, 3}) end),
        safe(fun() -> map_size(#{a => 1, b => 2}) end),
        safe(fun() -> is_map_key(a, #{a => 1}) end),
        safe(fun() -> is_map_key(z, #{a => 1}) end),
        safe(fun() -> byte_size(<<1, 2, 3>>) end),
        safe(fun() -> bit_size(<<1:5>>) end),
        safe(fun() -> iolist_size([<<"ab">>, [99, <<"de">>]]) end),
        safe(fun() -> iolist_to_binary([<<"ab">>, [99, <<"de">>]]) end),
        safe(fun() -> begin put(bif_k1, v1), put(bif_k2, v1), R = {get(bif_k1), lists:sort(get_keys(v1)), erase(bif_k1), get(bif_k1)}, erase(bif_k2), R end end),
        safe(fun() -> erlang:md5(<<"hello">>) end),
        safe(fun() -> binary_to_term(term_to_binary({a, [1, 2], #{k => <<"v">>}}, [{minor_version, 2}, deterministic])) end)
    ].

grp_erlang_conv() ->
    [
        safe(fun() -> integer_to_list(255) end),
        safe(fun() -> integer_to_list(255, 16) end),
        safe(fun() -> integer_to_list(-255, 16) end),
        safe(fun() -> integer_to_binary(255) end),
        safe(fun() -> integer_to_binary(255, 16) end),
        safe(fun() -> list_to_integer("12345") end),
        safe(fun() -> list_to_integer("-ff", 16) end),
        safe(fun() -> list_to_integer("bad") end),
        safe(fun() -> binary_to_integer(<<"-42">>) end),
        safe(fun() -> atom_to_list(hello) end),
        safe(fun() -> atom_to_binary(hello, utf8) end),
        safe(fun() -> list_to_atom("kylix_test_atom") end),
        safe(fun() -> list_to_existing_atom("ok") end),
        safe(fun() -> binary_to_atom(<<"hello">>, utf8) end),
        safe(fun() -> binary_to_existing_atom(<<"ok">>, utf8) end),
        safe(fun() -> list_to_binary([1, 2, 3]) end),
        safe(fun() -> binary_to_list(<<1, 2, 3>>) end)
    ].

%% Lists of any kind of value: which of the equal ones is kept, their order, and what is not a list.
%% Parts that do not end in a byte: every size in some places, both orders and signs. And maps whose keys are written there.
grp_bits_in_parts() ->
    V = [0, 1, -1, 5, 16#1234567890abcdef, -16#1234567890abcdef, 1 bsl 63, (1 bsl 70) + 12345, -(1 bsl 70)], P = [0, 1, 3, 7, 8, 9],
    Numbers = [begin <<_:A, X1:N/big, X2:N/little, _/bits>> = Q = <<5:A, X:N, X:N/little, X:N/signed, 3:2>>, {Q, X1, X2} end || X <- V, A <- P, N <- lists:seq(0, 80)],
    B = << <<I>> || I <- lists:seq(1, 40) >>,
    Parts = [begin <<_:O, Bi:L/bits, _/bits>> = B, <<2:A, Bi/bits, Bi/bits, "xyz", (byte_size(Bi)):5>> end || O <- P, L <- lists:seq(0, 200, 3), A <- P],
    Kinds = [<<1:A, "hello world, hi", X/float, 16#1F600/utf8, 65/utf16, X:32/float-little, 7:1>> || A <- P, X <- [1.5, -2.25]],
    Lists = [safe(fun() -> list_to_bitstring([<<5:A>>, <<1, 2, 3, 4, 5, 6, 7, 8, 9:C>>, 200, [<<3:D>>, "abc" | <<1:A>>], <<>>, 7]) end) || A <- P, C <- P, D <- P],
    [One, T] = lists:nth(1, [[1, {x}]]),
    [erlang:md5(term_to_binary(L)) || L <- [Numbers, Parts, Kinds, Lists]] ++ [safe(fun() -> list_to_bitstring(L) end) || L <- [[256], [a], []]]
        ++ [#{b => One, a => T, c => T}, #{z => One, 1 => One, {x} => One, "s" => T, 2.0 => One, 2 => T, <<"k">> => 1}, #{a => One, z => T, b => #{q => T, p => One}}, #{1 => One, 1.0 => T}].

%% More than one value in each turn, and P <- [E], that gives a name to a value and makes no list.
grp_comprehensions() ->
    L = lists:nth(1, [[1, {a, 2}, {b, 3}, x]]), Y = length(L),
    [[1, 2 || _ <- L], [X, Y || X <- L, _ <- [X]], #{X => 1, {X, z} => 2 || X <- L}, [V || X <- L, V <- [{X, Y}]], [{A, B} || {A, B} <- [{Y, 1}]],
     [{A, B, Y} || X <- L, {A, B} <- [X]], << <<V>> || X <- L, {_, V} <- [X]>>, #{V => K || X <- L, {K, V} <- [X]}, [Z || X <- L, Z <- [X], is_tuple(Z)],
     [{X, V, W} || X <- L, V <- [X], W <- [V, X]], [X || _ <- [L], X <- L], [Q || X <- L, Q <- [begin T = X, T end]], [V || {X, V} <- [{Y, 2}], X =:= 1],
     safe(fun() -> [A || X <- L, {A, _} <:- [X]] end), safe(fun() -> [X || X <- L, V <- [atom_to_list(X)], V =/= []] end)].

grp_lists_order() ->
    _ = rand:seed(exsss, {1, 2, 3}),
    Cases = [[order_value(rand:uniform(9)) || _ <- lists:seq(1, rand:uniform(30) - 1)] || _ <- lists:seq(1, 200)],
    [safe(fun() -> lists:F(L) end) || F <- [sort, usort, flatten], L <- [improper([b, a]) | Cases]]
        ++ [safe(fun() -> lists:F(At, [{K, I} || {I, K} <- lists:enumerate(L)]) end)
            || F <- [keysort, ukeysort], At <- [0, 1, 2, 3], L <- Cases]
        ++ [safe(fun() -> lists:sort([{K, I} || {I, K} <- lists:enumerate(L)]) end) || L <- Cases]
        ++ [safe(fun() -> lists:keyfind(K, 1, [{E} || E <- L]) end) || L <- Cases, K <- [1, 1.0, a, {1, 1}]]
        ++ [safe(fun() -> turned(N, Kind) end) || N <- [0, 1, 2, 3, 4, 5, 8, 9, 30, 31, 32, 33, 62, 247, 248, 249, 256, 1000], Kind <- [text, any, both, none]]
        ++ [safe(fun() -> length(lists:usort(lists:seq(20000, 1, -1))) end),
            safe(fun() -> lists:keysort(1, [{1}, b]) end),
            safe(fun() -> lists:flatten([1 | improper([[2]])]) end)].

%% Lists that only the function has, those that others have too, and those with parts of others: turned, joined and
%% searched, and that the ones they came from are still the same.
turned(N, Kind) ->
    New = fun() -> [turned_value(Kind, I, N) || I <- lists:seq(1, N)] end,
    [A, B, C] = [New(), New(), New()],
    D = [first | A], E = lists:reverse(B, C), F = lists:nthtail(N div 3, C), G = B ++ F, H = [I + 1 || I <- C, is_integer(I)],
    [lists:reverse(New()), lists:reverse(New(), [x]), lists:reverse(New(), D), lists:reverse(D), lists:reverse(A, A), lists:reverse(E),
        lists:reverse(F, G), lists:reverse(G, F), New() ++ New(), A ++ [N], A ++ F, F ++ A ++ tail, G ++ H, lists:reverse(lists:reverse(H)),
        lists:reverse(lists:reverse(New()) ++ F), [lists:member(X, L) || X <- [N, 1, 1.5, {7}, an_atom, first, 300, -1], L <- [A, D, E, F, G]],
        list_to_tuple(E), tuple_to_list(list_to_tuple(G)), A, B, C, D, E, F, G, H].

turned_value(text, I, _) -> I rem 256;
turned_value(any, I, _) when I rem 7 =:= 0 -> {I};
turned_value(any, I, _) when I rem 7 =:= 1 -> I * 1.5;
turned_value(both, I, N) when I > N div 2 -> {I};
turned_value(none, _, _) -> an_atom;
turned_value(_, I, _) -> I.

improper(L) -> lists:foldl(fun(X, Rest) -> [X | Rest] end, binary_to_atom(<<"end">>), L).

order_value(1) -> rand:uniform(5) * 1.0;
order_value(2) -> lists:nth(rand:uniform(4), [a, b, ab, c]);
order_value(3) -> <<(rand:uniform(3))>>;
order_value(4) -> {rand:uniform(3), 1.0};
order_value(5) -> {1, 1};
order_value(6) -> 1 bsl 70 + rand:uniform(2);
order_value(7) -> [rand:uniform(2), [[], a]];
order_value(8) -> [];
order_value(9) -> rand:uniform(5).

grp_lists() ->
    [
        safe(fun() -> lists:reverse([1, 2, 3]) end),
        safe(fun() -> lists:reverse([1, 2], [3, 4]) end),
        safe(fun() -> lists:append([[1, 2], [3], [4, 5]]) end),
        safe(fun() -> lists:flatten([1, [2, [3, []]], 4]) end),
        safe(fun() -> lists:concat([abc, 123, "def"]) end),
        safe(fun() -> lists:join(sep, [a, b, c]) end),
        safe(fun() -> lists:sum([1, 2, 3, 4]) end),
        safe(fun() -> lists:duplicate(3, x) end),
        safe(fun() -> lists:delete(2, [1, 2, 3, 2]) end),
        safe(fun() -> lists:member(2, [1, 2, 3]) end),
        safe(fun() -> lists:nth(2, [a, b, c]) end),
        safe(fun() -> lists:last([a, b, c]) end),
        safe(fun() -> lists:prefix([1, 2], [1, 2, 3]) end),
        safe(fun() -> lists:prefix([1, 3], [1, 2, 3]) end),
        safe(fun() -> lists:seq(1, 5) end),
        safe(fun() -> lists:seq(1, 10, 3) end),
        safe(fun() -> lists:sort([3, 1, 2, 1]) end),
        safe(fun() -> lists:usort([3, 1, 2, 1]) end),
        safe(fun() -> lists:keyfind(b, 1, [{a, 1}, {b, 2}]) end),
        safe(fun() -> lists:keymember(z, 1, [{a, 1}, {b, 2}]) end),
        safe(fun() -> lists:keydelete(a, 1, [{a, 1}, {b, 2}]) end),
        safe(fun() -> lists:keyreplace(b, 1, [{a, 1}, {b, 2}], {b, 99}) end),
        safe(fun() -> lists:keystore(c, 1, [{a, 1}], {c, 3}) end),
        safe(fun() -> lists:keytake(a, 1, [{a, 1}, {b, 2}]) end),
        safe(fun() -> lists:keysort(2, [{a, 3}, {b, 1}, {c, 2}]) end),
        safe(fun() -> lists:map(fun(X) -> X + 1 end, [1, 2, 3]) end),
        safe(fun() -> lists:filter(fun(X) -> X > 1 end, [1, 2, 3]) end),
        safe(fun() -> lists:filtermap(fun(X) when X > 1 -> {true, X * 10}; (_) -> false end, [1, 2, 3]) end),
        safe(fun() -> lists:foldl(fun(X, A) -> [X | A] end, [], [1, 2, 3]) end),
        safe(fun() -> lists:foldr(fun(X, A) -> [X | A] end, [], [1, 2, 3]) end),
        safe(fun() -> lists:mapfoldl(fun(X, A) -> {X * 2, A + X} end, 0, [1, 2, 3]) end),
        safe(fun() -> lists:all(fun(X) -> X > 0 end, [1, 2, 3]) end),
        safe(fun() -> lists:any(fun(X) -> X > 2 end, [1, 2, 3]) end),
        safe(fun() -> lists:dropwhile(fun(X) -> X < 3 end, [1, 2, 3, 1, 4]) end)
    ].

grp_maps() ->
    M = #{a => 1, b => 2, c => 3},
    [
        safe(fun() -> maps:new() end),
        safe(fun() -> maps:size(M) end),
        safe(fun() -> maps:get(b, M) end),
        safe(fun() -> maps:get(z, M) end),
        safe(fun() -> maps:get(z, M, def) end),
        safe(fun() -> maps:find(a, M) end),
        safe(fun() -> maps:find(z, M) end),
        safe(fun() -> maps:put(d, 4, M) end),
        safe(fun() -> maps:remove(b, M) end),
        safe(fun() -> maps:is_key(c, M) end),
        safe(fun() -> lists:sort(maps:keys(M)) end),
        safe(fun() -> lists:sort(maps:values(M)) end),
        safe(fun() -> lists:sort(maps:to_list(M)) end),
        safe(fun() -> maps:from_list([{x, 1}, {y, 2}]) end),
        safe(fun() -> maps:merge(#{a => 1, b => 2}, #{b => 20, c => 30}) end),
        safe(fun() -> maps:take(b, M) end),
        safe(fun() -> maps:take(z, M) end),
        safe(fun() -> maps:with([a, c, z], M) end),
        safe(fun() -> maps:without([b, z], M) end),
        safe(fun() -> maps:filter(fun(_, V) -> V >= 2 end, M) end),
        safe(fun() -> maps:map(fun(_, V) -> V * 10 end, M) end),
        safe(fun() -> maps:fold(fun(_, V, Acc) -> V + Acc end, 0, M) end),
        safe(fun() -> maps:get(a, not_a_map) end)
    ].

grp_sets() ->
    S1 = sets:from_list([1, 2, 3]),
    S2 = sets:from_list([2, 3, 4]),
    [
        safe(fun() -> sets:size(sets:new()) end),
        safe(fun() -> sets:size(S1) end),
        safe(fun() -> sets:is_element(2, S1) end),
        safe(fun() -> sets:is_element(9, S1) end),
        safe(fun() -> lists:sort(sets:to_list(sets:add_element(9, S1))) end),
        safe(fun() -> lists:sort(sets:to_list(sets:del_element(2, S1))) end),
        safe(fun() -> lists:sort(sets:to_list(sets:union(S1, S2))) end),
        safe(fun() -> lists:sort(sets:to_list(sets:intersection(S1, S2))) end),
        safe(fun() -> lists:sort(sets:to_list(sets:subtract(S1, S2))) end)
    ].

%% Every form of the functions that give a part of a binary, also of one that starts in the middle of a byte.
grp_binary_parts() ->
    S = <<"aXbXXcdX", 0, 255, "z">>,
    <<_:3, W:(byte_size(S))/binary, _/bitstring>> = <<1:3, S/binary, 0:5>>,
    X = <<"X">>,
    Calls = [{at, [0]}, {at, [3]}, {at, [99]}, {at, [-1]}, {at, [a]}, {first, []}, {last, []},
        {part, [0, 2]}, {part, [3, -2]}, {part, [99, 1]}, {part, [{1, 2}]}, {part, [a, 1]}, {part, [1 bsl 70, 1]}, {copy, []}, {copy, [2]},
        {split, [X]}, {split, [X, [global]]}, {split, [X, [global, trim]]}, {split, [X, [global, trim_all]]}, {split, [[X, <<"Xb">>], [global]]},
        {split, [X, [{scope, {2, 5}}, global]]}, {split, [<<"q">>]}, {match, [<<"XX">>]}, {match, [<<"q">>]}, {matches, [X]},
        {matches, [X, [{scope, {3, 3}}]]}, {matches, [[<<"XX">>, <<"cd">>]]}],
    [safe(fun() -> apply(binary, F, [B | A]) end) || B <- [S, W, <<>>, <<1:3>>, foo], {F, A} <- Calls]
        ++ [safe(fun() -> binary:referenced_byte_size(binary:copy(binary:part(binary:copy(<<"a">>, 1000), 0, 100))) end)].

%% Adding to the end of a binary does not change those that had it before, and constants are what they say.
grp_binary_building() ->
    A = lists:foldl(fun(N, B) -> <<B/binary, N>> end, <<>>, lists:seq(1, 100)),
    <<_, Tail/binary>> = A,
    B = <<A/binary, 1>>, C = <<A/binary, 2>>, D = <<B/binary, 3:4>>,
    Id = fun(X) -> X end,
    Many = [binary:list_to_bin([N]) || N <- lists:seq($a, $z)],
    Text = <<"0123-ABC=x\0y">>,
    [A, B, C, D, <<D/bitstring, 5>>, <<D/bitstring, 5:4, 6>>, <<B/binary, A/binary, B/binary>>, <<Tail/binary, 7>>, Tail,
     safe(fun() -> <<B/binary, 9, (Id(a))>> end), B, <<A/binary, (Id(-2)):16, (Id(300)), (Id(1 bsl 70)):80, (Id(5)):32/little, (Id(1.5))/float, (Id(1.5)):32/float-little, 8364/utf8, 8364/utf16, 8364/utf32-little>>,
     safe(fun() -> <<A/binary, (Id(55296))/utf8>> end), safe(fun() -> <<A/binary, (Id(D))/binary>> end), <<(Id(A)):3/binary, 1>>, A,
     #{<<"k">> => {<<"v">>, [<<"w">>]}, 2 => <<1, 2, 300>>, <<"k">> => <<"last">>}, [N || {N, X} <- [{1, <<"a">>}, {2, <<"b">>}, {3, a}], X =:= <<"b">>],
     case Id(<<"abc">>) of <<"abd">> -> 1; <<"abc">> -> 2; _ -> 3 end, << <<X>> || <<X>> <= A, X > 90 >>]
    ++ [safe(fun() -> binary:F(Text, P) end) || P <- [Many, [<<"-">>, <<"=">>], [<<"-A">>, <<"-">>, <<"x">>], [<<0>>], [<<"q">>, <<"0">>]], F <- [match, matches, split]]
    ++ [safe(fun() -> binary:F(Text, binary:compile_pattern(P)) end) || P <- [Many, [<<"-A">>, <<"-">>, <<"x">>], <<"=">>], F <- [match, matches, split]].

%% Rows with parts that are kept as terms (big, or functions), in all the places of a row.
grp_big_rows() ->
    A = binary:copy(<<"a">>, 300), B = binary:copy(<<"b">>, 400), N = 1 bsl 90, F = fun() -> A end,
    Rows = [{1, [A, B]}, {2, [B, 1.5, N, A | B]}, {3, {A, [B, [A, 2, [B]], A]}}, {4, #{A => [B, N], k => [N, A]}}, {5, [[A], [B], [N]], A},
        {6, [F, A, F]}, {7, lists:duplicate(20, N) ++ [N + 1]}, {8, <<A/binary, 1:3>>, [<<B/binary, 1:1>>, A]}],
    [begin
        T = ets:new(t, [Type]), [ets:insert(T, R) || R <- Rows],
        Read = [ets:lookup(T, I) =:= [R] || {I, R} <- lists:zip(lists:seq(1, 8), Rows)],
        ets:insert(T, {1, [B, A, B]}),
        {Read, [erlang:md5(term_to_binary(X)) || X <- [ets:lookup(T, 1), ets:lookup(T, 1), ets:lookup(T, 5)]], ets:lookup_element(T, 3, 2) =:= {A, [B, [A, 2, [B]], A]},
         length(ets:match_object(T, {'_', [A, '_', A]})), length(ets:select(T, [{{'$1', [B | '_']}, [], ['$_']}])), lists:sort(ets:tab2list(T)) =:= lists:sort(lists:keyreplace(1, 1, Rows, {1, [B, A, B]}))}
    end || Type <- [set, ordered_set]].

%% The dictionary with few and many keys, and processes whose places are used again.
grp_process_state() ->
    Dict = fun(N) ->
        {P, M} = spawn_monitor(fun() ->
            New = [put({k, I rem 7, I}, I) || I <- lists:seq(1, N)], Old = [put({k, I rem 7, I}, -I) || I <- lists:seq(1, N, 3)],
            put(1, int), put(1.0, float),
            Erased = [erase({k, I rem 7, I}) || I <- lists:seq(1, N, 2)],
            exit({New, Old, Erased, get({k, 2, 2}), get(1), get(1.0), get(none), erase(none), lists:sort(get()), lists:sort([{is_float(K), K} || K <- get_keys()]), get_keys(int), lists:sort(erase()), get()})
        end),
        receive {'DOWN', M, process, P, R} -> R end
    end,
    Before = erlang:system_info(process_count),
    Wait = fun() -> receive {From, X} -> From ! {self(), X, get(x)}; stop -> ok end end,
    Round = fun(N) ->
        Ps = [spawn(fun() -> put(x, I), Wait() end) || I <- lists:seq(1, N)],
        {Some, Rest} = lists:partition(fun(P) -> erlang:phash2(P) rem 3 =:= 0 end, Ps),
        Ms = [monitor(process, P) || P <- Some], [P ! stop || P <- Some], [receive {'DOWN', M, _, _, W} -> W end || M <- Ms],
        New = [spawn(fun() -> put(x, I), Wait() end) || I <- lists:seq(1, N)],
        Sum = lists:sum([begin P ! {self(), 1}, receive {P, 1, X} -> X end end || P <- New]),
        Alive = [is_process_alive(P) || P <- Some, is_process_alive(P)], [P ! stop || P <- Rest],
        {Sum, Alive}
    end,
    Flags = [process_flag(min_heap_size, 500), process_flag(min_heap_size, 233) =:= 0],
    Alias = alias(), Alias ! hello, Got = receive hello -> yes after 0 -> no end,
    Unalias = [unalias(Alias), unalias(Alias)], Alias ! again, None = receive again -> yes after 0 -> no end,
    Rounds = [Round(N) || N <- [10, 3000, 100]],
    [Dict(N) || N <- [0, 5, 32, 33, 200]] ++ Rounds ++ [tl(Flags), Got, Unalias, None, wait_count(Before + 50, 100)].

wait_count(_, 0) -> many;
wait_count(Max, N) -> case erlang:system_info(process_count) < Max of true -> few; false -> timer:sleep(20), wait_count(Max, N - 1) end.

grp_binary() ->
    [
        safe(fun() -> binary:encode_unsigned(258) end),
        safe(fun() -> binary:copy(<<"ab">>, 3) end),
        safe(fun() -> binary:at(<<"hello">>, 1) end),
        safe(fun() -> binary:first(<<"hello">>) end),
        safe(fun() -> binary:last(<<"hello">>) end),
        safe(fun() -> binary:part(<<"abcdef">>, 2, 3) end),
        safe(fun() -> binary:part(<<"abcdef">>, 4, -2) end),
        safe(fun() -> binary:match(<<"hello world">>, <<"wor">>) end),
        safe(fun() -> binary:match(<<"hello world">>, <<"zzz">>) end),
        safe(fun() -> binary:split(<<"a,b,c">>, <<",">>) end),
        safe(fun() -> binary:split(<<"a,b,c,">>, <<",">>, [global, trim]) end),
        safe(fun() -> binary:split(<<"a,,b,">>, <<",">>, [global, trim_all]) end),
        safe(fun() -> binary:replace(<<"foo bar foo">>, <<"foo">>, <<"baz">>) end),
        safe(fun() -> binary:replace(<<"foo bar foo">>, <<"foo">>, <<"baz">>, [global]) end)
    ].

grp_unicode() ->
    [
        safe(fun() -> unicode:characters_to_list(<<"Olá"/utf8>>) end),
        safe(fun() -> unicode:characters_to_binary("Olá") end),
        safe(fun() -> unicode:characters_to_binary("AB", unicode, {utf16, big}) end),
        safe(fun() -> unicode:characters_to_binary("AB", unicode, {utf16, little}) end),
        safe(fun() -> unicode:characters_to_binary("A", unicode, {utf32, big}) end)
    ].

grp_string() ->
    [
        safe(fun() -> string:len("hello") end),
        safe(fun() -> string:substr("abcdef", 2, 3) end),
        safe(fun() -> string:sub_string("abcdef", 2, 4) end),
        safe(fun() -> string:slice("abcdef", 2, 3) end),
        safe(fun() -> string:slice(<<"abcdef">>, 2, 3) end),
        safe(fun() -> string:to_lower("HeLLo") end),
        safe(fun() -> string:lowercase(<<"HeLLo">>) end),
        safe(fun() -> string:to_upper("HeLLo") end),
        safe(fun() -> string:trim("  hi  ") end),
        safe(fun() -> string:trim(<<"--hi--">>, both, "-") end),
        safe(fun() -> string:trim("  hi  ", leading) end),
        safe(fun() -> string:trim("  hi  ", trailing) end),
        safe(fun() -> string:chr("abcabc", $b) end),
        safe(fun() -> string:str("hello world", "world") end),
        safe(fun() -> string:tokens("a:b::c", ":") end),
        safe(fun() -> string:join(["a", "b", "c"], "-") end),
        safe(fun() -> string:split("a,b,c", ",", all) end),
        safe(fun() -> string:split(<<"a,b,c">>, <<",">>, all) end),
        safe(fun() -> string:replace("a-b-c", "-", "_", all) end),
        safe(fun() -> string:find("hello world", "wor") end),
        safe(fun() -> string:find("hello", "zzz") end)
    ].

grp_proplists() ->
    L = [flag, {a, 1}, {b, 2}, {a, 9}],
    [
        safe(fun() -> proplists:get_value(a, L) end),
        safe(fun() -> proplists:get_value(flag, L) end),
        safe(fun() -> proplists:get_value(missing, L) end),
        safe(fun() -> proplists:get_value(missing, L, def) end),
        safe(fun() -> proplists:is_defined(flag, L) end),
        safe(fun() -> proplists:is_defined(missing, L) end),
        safe(fun() -> proplists:lookup(a, L) end),
        safe(fun() -> proplists:delete(a, L) end)
    ].

grp_filename() ->
    [
        safe(fun() -> filename:dirname("/a/b/c.erl") end),
        safe(fun() -> filename:basename("/a/b/c.erl") end),
        safe(fun() -> filename:join(["/a", "b", "c.erl"]) end),
        safe(fun() -> filename:join("/a/b", "c.erl") end),
        safe(fun() -> filename:split("/a/b/c.erl") end),
        safe(fun() -> filename:split("a/b/c.erl") end),
        safe(fun() -> filename:extension("/a/b/c.erl") end),
        safe(fun() -> filename:extension("/a/b/noext") end),
        safe(fun() -> filename:rootname("/a/b/c.erl") end)
    ].

grp_io_lib() ->
    [
        safe(fun() -> lists:flatten(io_lib:format("~p", [<<"Okatsu">>])) end),
        safe(fun() -> lists:flatten(io_lib:format("~p", [<<0, 1, 2>>])) end),
        safe(fun() -> lists:flatten(io_lib:format("~s=~p", ["x", 42])) end),
        safe(fun() -> lists:flatten(io_lib:format("~~", [])) end),
        safe(fun() -> io_lib:printable_list("hello") end)
    ].

grp_math() ->
    [
        safe(fun() -> math:pow(2, 10) end),
        safe(fun() -> math:sqrt(16) end),
        safe(fun() -> math:log2(8) end),
        safe(fun() -> math:log10(1000) end)
    ].

grp_ets() ->
    T = ets:new(bif_ets_t, [set]),
    [
        safe(fun() -> ets:insert(T, [{a, 10}, {b, 20}]) end),
        safe(fun() -> ets:insert_new(T, {a, 99}) end),
        safe(fun() -> ets:insert_new(T, {c, 30}) end),
        safe(fun() -> ets:lookup(T, a) end),
        safe(fun() -> ets:lookup_element(T, b, 2) end),
        safe(fun() -> ets:update_counter(T, a, {2, 5}) end),
        safe(fun() -> ets:update_counter(T, z, {2, 1}, {z, 100}) end),
        safe(fun() -> ets:info(T, size) end),
        safe(fun() -> lists:sort(ets:select(T, [{{'$1', '$2'}, [{'>', '$2', 20}], ['$1']}])) end),
        safe(fun() -> ets:take(T, c) end),
        safe(fun() -> ets:delete(T, b) end),
        safe(fun() -> ets:delete_all_objects(T) end),
        safe(fun() -> ets:info(T, size) end),
        safe(fun() -> ets:delete(T) end)
    ].

%% Numbers that are the same key, or not, and rows written again with other sizes.
grp_ets_numbers() ->
    Keys = [0, 1, 1.0, 1.5, 1.25, 2, -1, -1.0, -0.5, 0.0, -0.0, 16383, 16384, 16384.0, (1 bsl 30) - 1, 1 bsl 30, (1 bsl 30) + 0.0,
            1 bsl 62, 1 bsl 70, -(1 bsl 70), {1}, {1.0}, [1], a],
    [begin
        T = ets:new(t, [Type]),
        [ets:insert(T, {K, N}) || {N, K} <- lists:enumerate(Keys)],
        First = [ets:lookup(T, K) || K <- Keys],
        [ets:insert(T, {K, lists:duplicate(N, x), N}) || {N, K} <- lists:enumerate(Keys)],
        Second = [ets:lookup(T, K) || K <- Keys],
        [ets:insert(T, {K, N * 1000}) || _ <- [1, 2, 3], {N, K} <- lists:enumerate(Keys)],
        Memory = ets:info(T, memory) > 0,
        Third = [{ets:lookup(T, K), ets:member(T, K)} || K <- Keys ++ [3, 1.75, {2}]],
        {Type, First, Second, Third, ets:info(T, size), Memory, lists:sort(ets:tab2list(T)),
         safe(fun() -> ets:lookup(none, 1) end), ets:delete(T), safe(fun() -> ets:lookup(T, 1) end) =/= []}
     end || Type <- [set, ordered_set, bag]].

%% Patterns that know only how the key starts, as those of the indexes of Mnesia: the same rows in the same order,
%% from both sides and in parts, without going through all the table.
grp_ets_ranges() ->
    Vs = [0, 1, 1.0, -5, 2.5, -(1 bsl 70), 1 bsl 70, 1 bsl 40, a, abcdefghijkl, {}, {a}, {1, b}, #{}, #{a => 1}, [], "ab", "abc", [a | b], [300], [-1.5],
        <<>>, <<"ab">>, <<"abcdefghij">>, <<"abcdefghijk">>, <<1:3>>],
    Keys = Vs ++ [{X, Y} || X <- Vs, Y <- Vs] ++ [[X | Y] || X <- Vs, Y <- Vs] ++ [{{X, Y}, z} || X <- Vs, Y <- [1, a, "ab"]],
    Rows = lists:enumerate(Keys),
    Heads = lists:append([[{'$1', {X, '_'}}, {'$1', [X | '_']}, {'$1', {{X, '_'}, '_'}}, {'$1', {'_', X}}, {'$1', ['_' | X]}, {'$1', {X, {'_', b}}}, {'$1', [X, $b | '_']}] || X <- Vs]),
    [begin
        T = ets:new(t, [Type, {keypos, 2}]),
        ets:insert(T, Rows),
        Order = case Type of ordered_set -> fun(L) -> L end; _ -> fun lists:sort/1 end,
        Parts = fun Go('$end_of_table', _) -> []; Go({L, C}, F) -> L ++ Go(F(C), F) end,
        [begin
            Spec = [{H, [], ['$1']}],
            {H, Order(ets:select(T, Spec)), Order(ets:select_reverse(T, Spec)), Order(Parts(ets:select(T, Spec, 3), fun ets:select/1)),
                Order(Parts(ets:select_reverse(T, Spec, 3), fun ets:select_reverse/1)), ets:select_count(T, [{H, [], [true]}]), Order(ets:match(T, H))}
        end || H <- Heads]
    end || Type <- [set, ordered_set, bag]]
    ++ [begin
        Big = ets:new(t, [ordered_set]),
        ets:insert(Big, [{{<<"user", (integer_to_binary(I))/binary>>, I}} || I <- lists:seq(1, 20000)]),
        Time = fun(N, Head) -> element(1, timer:tc(fun() -> [ets:select(Big, [{Head, [], ['$1']}]) || _ <- lists:seq(1, N)] end)) end,
        {ets:select(Big, [{{{<<"user777">>, '$1'}}, [], ['$1']}]), Time(200, {{<<"user777">>, '$1'}}) < Time(20, {{'$1', nothing}})}
    end].

grp_calendar() ->
    DT = {{2026, 12, 22}, {18, 30, 0}},
    [
        safe(fun() -> calendar:datetime_to_gregorian_seconds(DT) end),
        safe(fun() -> calendar:gregorian_seconds_to_datetime(calendar:datetime_to_gregorian_seconds(DT)) end),
        safe(fun() -> calendar:seconds_to_daystime(90061) end),
        safe(fun() -> calendar:day_of_the_week({2026, 12, 22}) end),
        safe(fun() -> calendar:now_to_datetime({1700, 0, 0}) end)
    ].

grp_base64_crypto() ->
    [
        safe(fun() -> base64:encode(<<"hello world">>) end),
        safe(fun() -> base64:decode(<<"aGVsbG8gd29ybGQ=">>) end),
        safe(fun() -> base64:decode_to_string(<<"aGVsbG8=">>) end),
        safe(fun() -> crypto:hash(md5, <<"abc">>) end),
        safe(fun() -> crypto:hash(sha, <<"abc">>) end),
        safe(fun() -> crypto:hash(sha256, <<"abc">>) end)
    ].

grp_re() ->
    [
        safe(fun() -> case re:run(<<"abc123">>, "^[a-z]+[0-9]{1,4}$") of {match, _} -> matched; X -> X end end),
        safe(fun() -> re:run(<<"123abc">>, "^[a-z]+$") end),
        safe(fun() -> re:replace("a {{ www_path }}/x", "{{.?www_path.?}}", "/tmp", [global, {return, list}]) end),
        safe(fun() -> re:replace(<<"a-b-c">>, "-", "_", [global, {return, binary}]) end),
        safe(fun() -> re:split("a,b,c", ",", [{return, list}]) end)
    ].

grp_data_structs() ->
    Q0 = queue:new(),
    Q1 = queue:in(1, queue:in(2, Q0)),
    G0 = gb_trees:empty(),
    G1 = gb_trees:insert(a, 10, gb_trees:enter(b, 20, G0)),
    O0 = orddict:new(),
    O1 = orddict:store(b, 2, orddict:store(a, 1, O0)),
    [
        safe(fun() -> queue:len(Q1) end),
        safe(fun() -> queue:peek_r(Q1) end),
        safe(fun() -> {V, Q2} = queue:out(Q1), {V, queue:len(Q2)} end),
        safe(fun() -> gb_trees:lookup(a, G1) end),
        safe(fun() -> gb_trees:lookup(z, G1) end),
        safe(fun() -> gb_trees:get(b, G1) end),
        safe(fun() -> lists:sort(gb_trees:values(gb_trees:delete_any(a, G1))) end),
        safe(fun() -> orddict:find(a, O1) end),
        safe(fun() -> orddict:find(z, O1) end),
        safe(fun() -> orddict:append(k, 2, orddict:append(k, 1, orddict:new())) end)
    ].

grp_web_inet_misc() ->
    [
        safe(fun() -> inet:parse_address("127.0.0.1") end),
        safe(fun() -> inet:parse_address("not_an_ip") end),
        safe(fun() -> inet:ntoa({127, 0, 0, 1}) end),
        safe(fun() -> inet_parse:address("10.0.0.1") end),
        safe(fun() -> httpd_util:day(1) end),
        safe(fun() -> httpd_util:month(12) end),
        safe(fun() -> httpd_util:reason_phrase(404) end),
        safe(fun() -> uri_string:dissect_query(<<"a=1&b=2&flag">>) end),
        safe(fun() -> json:decode(<<"{\"a\":1,\"b\":[true,null,\"hi\"]}">>) end),
        safe(fun() -> timer:seconds(5) end),
        safe(fun() -> timer:now_diff({1, 2, 500}, {1, 1, 200}) end),
        safe(fun() ->
            Pkt = <<48,42, 2,1,1, 96,37, 2,1,3, 4,22,"uid=admin,dc=unb,dc=br", 128,8,"password">>,
            {Tlv, <<>>} = asn1rt_nif:decode_ber_tlv(Pkt),
            %% eldap has its packets as lists
            {Tlv, <<>>} = asn1rt_nif:decode_ber_tlv(binary_to_list(Pkt)),
            {'EXIT', {badarg, _}} = (catch asn1rt_nif:decode_ber_tlv(48)),
            {Tlv, iolist_to_binary(asn1rt_nif:encode_ber_tlv(Tlv)) =:= Pkt}
        end)
    ].

ets_collect_keys(_T, '$end_of_table', Acc) -> lists:reverse(Acc);
ets_collect_keys(T, K, Acc) -> ets_collect_keys(T, ets:next(T, K), [K | Acc]).

grp_c_bif_edge_cases() ->
    %% 1. ETS bag with non-adjacent duplicate keys (Mnesia commit regression)
    Bag = ets:new(kylix_bag_edge, [bag, public]),
    true = ets:insert(Bag, {nodes, a}),
    true = ets:insert(Bag, {{locks, schema}, write}),
    true = ets:insert(Bag, {nodes, b}),
    BagKeys = lists:sort(ets_collect_keys(Bag, ets:first(Bag), [])),
    true = ets:delete(Bag),
    %% 2. ETS update_counter with keypos > 1 (Mnesia mnesia_decision regression)
    Kp2 = ets:new(kylix_kp2_edge, [set, public, {keypos, 2}]),
    true = ets:insert(Kp2, {trans_tid, serial, 0}),
    C1 = ets:update_counter(Kp2, serial, 1),
    C2 = ets:update_counter(Kp2, serial, 5),
    true = ets:delete(Kp2),
    %% 3. ETS delete/1 ownership check on protected table
    Self = self(),
    Owner = spawn(fun() ->
        Prot = ets:new(kylix_prot_edge, [set, protected]),
        Self ! {prot_tab, Prot},
        receive stop -> ok end
    end),
    ProtTab = receive {prot_tab, PT} -> PT end,
    DelNonOwner = safe(fun() -> ets:delete(ProtTab) end),
    Owner ! stop,
    %% 4. cancel_timer/2 with {async, true}, {info, false} (OTP 29 supervisor regression)
    TRef1 = erlang:start_timer(5000, self(), t1),
    CT1 = erlang:cancel_timer(TRef1, [{async, true}, {info, false}]),
    TRef2 = erlang:start_timer(5000, self(), t2),
    CT2 = erlang:cancel_timer(TRef2, [{info, false}]),
    %% 5. monitor/3 with custom {tag, Tag} (gen_server:multi_call regression)
    MRef = erlang:monitor(process, nonexistent_kylix_proc_xyz, [{tag, custom_down}]),
    MonMsg = receive {custom_down, MRef, process, _, noproc} -> got_custom_down after 200 -> timeout end,
    %% 6. undef stacktrace top-frame (logger_server regression)
    UndefFrame = try apply(nonexistent_kylix_mod_xyz, foo, [1, 2])
                 catch
                     error:undef:S ->
                         case S of
                             [{nonexistent_kylix_mod_xyz, foo, [1, 2], _} | _] -> matched;
                             _ -> mismatch
                         end;
                     C:R -> {other, C, R}
                 end,
    %% 7. zlib inflate on real RFC 1950 stream ("hello kylix") + Adler-32 & EOS checks
    ZBin = <<120,156,203,72,205,201,201,87,200,174,204,201,172,0,0,25,243,4,102>>,
    ZBad = <<120,156,203,72,205,201,201,87,200,174,204,201,172,0,0,26,155,4,107>>,
    [
        {ok, BagKeys},
        {ok, {C1, C2}},
        {ok, {$\^?, $\^A, $\^Z}},
        DelNonOwner,
        {ok, {CT1, CT2}},
        {ok, MonMsg},
        {ok, UndefFrame},
        safe(fun() -> re:run(<<"GET:/login/index.html">>, <<"/login/">>, [{capture, all_names, binary}]) end),
        safe(fun() -> re:run(<<"GET:/other">>, <<"/login/">>, [{capture, all_names, binary}]) end),
        safe(fun() -> re:run(<<"abc 123 def 456">>, "[0-9]+", [global, {capture, all, binary}]) end),
        safe(fun() -> re:run(<<"Whenever">>, "\\v", [global]) end),
        safe(fun() -> uri_string:dissect_query(<<"redirect_uri=http%3A%2F%2Flocalhost%3A5000%2Fcallback&name=Kylix+VM">>) end),
        safe(fun() -> uri_string:percent_decode(<<"http%3A%2F%2Flocalhost%3A2301%2Flogin">>) end),
        safe(fun() -> erlang:monitor_node(undefined, true) end),
        safe(fun() -> erlang:system_info(machine) end),
        %% The head of a match specification may be any term, not only a tuple.
        [safe(fun() -> ets:match_spec_run([one, 1, "x", {}, {a, b}, #{a => 1}], ets:match_spec_compile([{Head, [], ['$_']}])) end)
            || Head <- [one, 1, "x", '_', '$1', '$_', #{}, #{a => '$1'}, <<"a">>, {a, '_'}, ['$1' | '_'], 1.5]],
        [safe(fun() -> erlang:system_info(I) end) || I <- [kernel_poll, compat_rel, async_dist, dist_buf_busy_limit, dist_ctrl, dynamic_trace, eager_check_io,
            end_time, fullsweep_after, garbage_collection, heap_type, max_heap_size, message_queue_data, min_heap_size, min_bin_vheap_size, port_parallelism,
            time_correction, time_offset, time_warp_mode, tolerant_timeofday, {wordsize, internal}, {wordsize, external}, {wordsize, other}, allocator_sizes, no_such_item]],
        proplists:get_value(max_fds, lists:flatten(erlang:system_info(check_io))),
        [is_integer(erlang:system_info(I)) || I <- [atom_count, ets_count, logical_processors_online]],
        safe(fun() -> {arity, 2} = erlang:fun_info(fun lists:append/2, arity),
                      {type, external} = erlang:fun_info(fun lists:append/2, type),
                      {name, append} = erlang:fun_info(fun lists:append/2, name),
                      ok end),
        safe(fun() -> zlib:uncompress(ZBin) end),
        safe(fun() -> zlib:uncompress(ZBad) end),
        safe(fun() ->
            Z = zlib:open(),
            ok = zlib:inflateInit(Z, 15, reset),
            Out = iolist_to_binary(zlib:inflate(Z, ZBin)),
            ok = zlib:inflateEnd(Z),
            ok = zlib:close(Z),
            Out
        end),
        safe(fun() ->
            Z = zlib:open(),
            try zlib:inflateInit(Z, 15, bad_mode)
            after zlib:close(Z) end
        end),
        safe(fun() ->
            B = prim_buffer:new(),
            ok = prim_buffer:write(B, [<<"hello ">>, <<"world">>]),
            Sz = prim_buffer:size(B),
            H = prim_buffer:read(B, 5),
            ok = prim_buffer:skip(B, 1),
            W = prim_buffer:read(B, 5),
            {Sz, H, W, prim_buffer:size(B)}
        end)
    ].

grp_c_bif_otp_suite_edges() ->
    %% ETS ordered_set, bag vs duplicate_bag, insert_new atomicity, update_element, lookup_element/4
    Ord = ets:new(kylix_ord_edge, [ordered_set, public]),
    true = ets:insert(Ord, [{3, c}, {1, a}, {2, b}]),
    OrdWalk = {ets:first(Ord), ets:next(Ord, 1), ets:prev(Ord, 3), ets:last(Ord)},
    OrdNumEq = {ets:lookup(Ord, 1.0), ets:insert_new(Ord, [{4, d}, {2, dup}]), ets:lookup(Ord, 4)},
    OrdUpd = {ets:update_element(Ord, 2, [{2, bb}]), ets:lookup_element(Ord, 2, 2), ets:lookup_element(Ord, 99, 2, fallback)},
    true = ets:delete(Ord),

    BagT = ets:new(kylix_bag_dedup, [bag, public]),
    true = ets:insert(BagT, [{k, 1}, {k, 1}, {k, 2}]),
    BagRes = lists:sort(ets:lookup(BagT, k)),
    true = ets:delete(BagT),

    DupT = ets:new(kylix_dupbag_edge, [duplicate_bag, public]),
    true = ets:insert(DupT, [{k, 1}, {k, 1}, {k, 2}]),
    DupRes = lists:sort(ets:lookup(DupT, k)),
    true = ets:delete(DupT),

    BigPos = 1 bsl 130,
    BigNeg = -(1 bsl 100),
    [
        %% binary C-BIF edge cases
        safe(fun() -> binary:match(<<"abcdef">>, <<"cd">>, [{scope, {1, 4}}]) end),
        safe(fun() -> binary:match(<<"abcdef">>, <<"cd">>, [{scope, {0, 3}}]) end),
        safe(fun() -> binary:match(<<"abcdef">>, <<"cd">>, [{scope, {10, 1}}]) end),
        safe(fun() -> binary:matches(<<"ababa">>, <<"aba">>) end),
        safe(fun() -> binary:matches(<<"abcdef">>, [<<"cd">>, <<"bc">>]) end),
        safe(fun() -> binary:split(<<",a,,b,">>, <<",">>, [global, trim]) end),
        safe(fun() -> binary:split(<<",a,,b,">>, <<",">>, [global, trim_all]) end),
        safe(fun() -> binary:longest_common_prefix([<<"erlang">>, <<"erl">>, <<"erts">>]) end),
        safe(fun() -> binary:longest_common_suffix([<<"testing">>, <<"running">>, <<"sing">>]) end),
        safe(fun() -> binary:part(<<"abcdef">>, 2, 3) end),
        safe(fun() -> binary:part(<<"abcdef">>, 5, -2) end),
        safe(fun() -> binary:part(<<"abcdef">>, 5, 5) end),
        safe(fun() -> binary:copy(<<"ab">>, 0) end),
        safe(fun() -> binary:copy(<<"ab">>, 3) end),
        safe(fun() -> {binary:encode_unsigned(0), binary:encode_unsigned(256, big), binary:encode_unsigned(256, little)} end),
        safe(fun() -> {binary:decode_unsigned(<<>>), binary:decode_unsigned(<<1, 0>>, big), binary:decode_unsigned(<<1, 0>>, little)} end),
        safe(fun() -> {binary:encode_hex(<<16#DE, 16#AD, 16#BE, 16#EF>>), binary:encode_hex(<<16#DE, 16#AD>>, lowercase)} end),
        safe(fun() -> binary:decode_hex(<<"deadBEEF">>) end),
        safe(fun() -> [erlang:is_builtin(M, F, A) || {M, F, A} <- [{erlang, hash, 2}, {erlang, nothing, 0}, {erlang, self, 0}, {erlang, now, 1},
                                                                     {persistent_term, get, 1}, {lists, reverse, 2}, {lists, map, 2}, {nothing, a, 0}]] end),
        %% unicode C-BIF edge cases
        safe(fun() -> unicode:characters_to_binary(["olá ", <<"🚀"/utf8>>, 16#1F680]) end),
        safe(fun() -> unicode:characters_to_list(<<"olá 🚀"/utf8>>) end),
        safe(fun() -> unicode:characters_to_binary(<<16#FF, 16#FE>>, utf8) end),
        safe(fun() -> unicode:characters_to_binary(<<16#C3>>, utf8) end),
        safe(fun() -> unicode:characters_to_binary(<<"café"/utf8>>, utf8, latin1) end),
        safe(fun() -> unicode:characters_to_binary(<<233>>, latin1, utf8) end),
        %% ETS C-BIF edge cases
        {ok, OrdWalk},
        {ok, OrdNumEq},
        {ok, OrdUpd},
        {ok, BagRes},
        {ok, DupRes},
        %% ETF + BigInt + improper list + bitstring + compressed roundtrip
        safe(fun() -> binary_to_term(term_to_binary({BigPos, BigNeg, [1 | 2], <<5:3>>, #{<<"k">> => -0.5}})) end),
        safe(fun() -> binary_to_term(term_to_binary(lists:duplicate(50, <<"kylix_beam">>), [compressed])) end),
        %% integer base conversions + iolist edge cases
        safe(fun() -> {integer_to_list(255, 16), integer_to_list(-255, 16), integer_to_list(35, 36)} end),
        safe(fun() -> {list_to_integer("ff", 16), list_to_integer("-FF", 16), list_to_integer("Z", 36)} end),
        safe(fun() -> list_to_integer("10", 37) end),
        safe(fun() -> {iolist_size([<<"a">>, [$b, []] | <<"cd">>]), iolist_to_binary([<<"a">>, [$b, []] | <<"cd">>])} end),
        safe(fun() -> iolist_to_binary([bad_atom]) end),
        %% re PCRE C-BIF edge cases
        safe(fun() -> re:run(<<"Hello World">>, "hello", [caseless, {capture, first, binary}]) end),
        safe(fun() -> re:run(<<"a\nb">>, "a.b", [dotall, {capture, first, list}]) end),
        safe(fun() -> re:run(<<"a\nb">>, "a.b", [{capture, first, list}]) end),
        safe(fun() -> re:run(<<"cat dog">>, "cat|bird", [{capture, first, binary}]) end),
        safe(fun() -> re:split(<<"a,b,c,">>, ",", [trim, {return, binary}]) end),
        %% error_logger BIF
        safe(fun() -> error_logger:warning_map() end)
    ].
