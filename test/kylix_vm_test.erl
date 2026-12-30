-module(kylix_vm_test).
-export([main/1, run/0, pools_child/0, file_child/0, target_child/0, programs_child/0, machine_code_child/0, descriptor_child/0, quiet_child/0, undefined_function/3, ring_node/2, twice_of/1,
         init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2,
         sup_init/1, worker_start/1]).

-record(person, {name = "anon", age = 0}).
-record #pt{x = 0, y = 0}.

%% With names, only those cases; with "except" before them, all the others.
main(["except" | Names]) -> run(fun(Name) -> not lists:member(Name, Names) end);
main([]) -> run();
main(Names) -> run(fun(Name) -> lists:member(Name, Names) end).

run() -> run(fun(_) -> true end).

run(Wanted) ->
    All = [
        {arith_bigint, fun test_arith_bigint/0},
        {tco_100k, fun test_tco/0},
        {guards_patterns, fun test_guards_patterns/0},
        {try_catch_unwind, fun test_try_catch/0},
        {processes_ring, fun test_processes/0},
        {funs_closures, fun test_funs/0},
        {maps, fun test_maps/0},
        {erts_debug_map_size, fun test_erts_debug_map_size/0},
        {binaries_utf, fun test_binaries/0},
        {records_trad, fun test_records/0},
        {fields_in_place, fun test_fields_in_place/0},
        {native_records_eep79, fun test_native_records/0},
        {comprehensions_otp29, fun test_comprehensions/0},
        {maybe_expr, fun test_maybe/0},
        {ets_pdict_etf_md5, fun test_ets_etf_md5/0},
        {ets_memory, fun test_ets_memory/0},
        {memory, fun test_memory/0},
        {links_monitors_timers, fun test_links_monitors_timers/0},
        {gen_server_otp, fun test_gen_server_otp/0},
        {supervisor_otp, fun test_supervisor_otp/0},
        {mnesia_matchspec, fun test_mnesia_matchspec/0},
        {gen_tcp_loopback, fun test_gen_tcp_loopback/0},
        {gen_tcp_half_closed, fun test_gen_tcp_half_closed/0},
        {regex_crypto_base64, fun test_regex_crypto_base64/0},
        {format_term_json, fun test_format_term_json/0},
        {map_update_aliasing, fun test_map_update_aliasing/0},
        {memory_reclaimed, fun test_memory_reclaimed/0},
        {reuse_aliasing, fun test_reuse_aliasing/0},
        {raise_class, fun test_raise_class/0},
        {huge_terms, fun test_huge_terms/0},
        {memory_limit, fun test_memory_limit/0},
        {pools, fun test_pools/0},
        {atoms, fun test_atoms/0},
        {detached, fun test_detached/0},
        {target, fun test_target/0},
        {binary_parts, fun test_binary_parts/0},
        {table_rows, fun test_table_rows/0},
        {list_pieces, fun test_list_pieces/0},
        {counted_frames, fun test_counted_frames/0},
        {registers, fun test_registers/0},
        {official_registers, fun test_official_registers/0},
        {comprehension_scope, fun test_comprehension_scope/0},
        {shadowed_names, fun test_shadowed_names/0},
        {closed_socket, fun test_closed_socket/0},
        {plan, fun test_plan/0},
        {quiet_program, fun test_quiet_program/0},
        {ignore_break, fun test_ignore_break/0},
        {processors, fun test_processors/0},
        {descriptors, fun test_descriptors/0},
        {error_handler, fun test_error_handler/0},
        {old_code, fun test_old_code/0},
        {raw_files, fun test_raw_files/0},
        {binary_growth, fun test_binary_growth/0},
        {fun_targets, fun test_fun_targets/0},
        {machine_code, fun test_machine_code/0},
        {bits_and_calls, fun test_bits_and_calls/0},
        {packets, fun test_packets/0},
        {constants, fun test_constants/0},
        {waiting, fun test_waiting/0},
        {encodings, fun test_encodings/0},
        {alike, fun test_alike/0},
        {numbers, fun test_numbers/0},
        {segments, fun test_segments/0},
        {links, fun test_links/0},
        {erts, fun test_erts/0},
        {large_maps, fun test_large_maps/0},
        {named_funs, fun test_named_funs/0}
    ],
    Tests = [Test || {Name, _} = Test <- All, Wanted(atom_to_list(Name))],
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

%% What is in a record with one owner changes in place too. With a copy each time, it would be 6 GB.
test_fields_in_place() ->
    Size = 100000,
    P = #person{name = erlang:make_tuple(Size, 0), age = maps:from_list([{I, I} || I <- lists:seq(1, 1000)])},
    {Time, #person{name = T, age = M}} = timer:tc(fun() -> in_place(P, 4000) end),
    {0, 4000} = {element(1, T), element(2, T)},
    #{1 := 4000, 2 := 2} = M,
    true = Time < 400000,
    %% And in a map, with the key in a register.
    {Time1, M1} = timer:tc(fun() -> in_place(#{x => 1, y => erlang:make_tuple(Size, 0)}, y, 4000) end),
    1 = element(2, map_get(y, M1)),
    true = Time1 < 400000,
    ok.

in_place(M, _, 0) -> M;
in_place(M, K, N) when N rem 2 =:= 0 -> in_place(maps:put(K, setelement(2, maps:get(K, M), N), M), K, N - 1);
in_place(M, K, N) -> in_place(maps:update_with(K, fun(T) -> setelement(2, T, N) end, M), K, N - 1).

in_place(P, 0) -> P;
in_place(#person{age = M} = P, N) ->
    P1 = P#person{age = M#{1 := map_get(1, M) - map_get(1, M) + 4001 - N}},
    in_place(P1#person{name = setelement(2, P1#person.name, 4001 - N)}, N - 1).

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

%% The code of the official compiler, with registers that Kylix does not use: see test/official/kylix_off.erl.
test_official_registers() ->
    {module, kylix_off} = code:load_abs("test/official/kylix_off"),
    Many = lists:seq(1, 300),
    Reversed = list_to_tuple([N + 1 || N <- lists:reverse(Many)]),
    %% Many times, so that it is machine code too.
    [begin
        {-3.5, 2.0, -2.0, -8862.0} = kylix_off:floats(2),
        {-1.0, -0.5, 0.5, -6807.0} = kylix_off:floats(-0.5),
        {-3.0, 1180591620717411303424.0, -1180591620717411303424.0, _} = kylix_off:floats(1 bsl 70),
        [{'EXIT', {badarith, [{kylix_off, floats, 1, []} | _]}} = (catch kylix_off:floats(X)) || X <- [0, -0.0, 1.0e308, 1 bsl 2000]],
        {'EXIT', {function_clause, [{kylix_off, floats, [a], []} | _]}} = (catch kylix_off:floats(a)),
        Reversed = kylix_off:many(list_to_tuple(Many))
     end || _ <- lists:seq(1, 200)],
    ok.

%% Bits from any place, texts, tables, ranges, equality and calls whose fun changes: the same answers as by other
%% means, and many times, so that it is machine code.
%% Who waits for an answer does not look at the messages that were there before the question.
test_waiting() ->
    Server = spawn_link(fun Loop() -> receive {'$gen_call', {_, Tag} = From, Question} -> [self() ! Tag || Question =:= never], gen:reply(From, Question), Loop() end end),
    N = 100000,
    [self() ! {waiting, I} || I <- lists:seq(1, N)],
    {T, _} = timer:tc(fun() -> [{ok, I} = gen:call(Server, '$gen_call', I) || I <- lists:seq(1, 1000)] end),
    true = T < 1000000,
    %% Messages from before the reference go away while it waits, and others come before the answer.
    Ref = make_ref(),
    [receive {waiting, I} -> ok end || I <- lists:seq(1, N, 1000)],
    self() ! other, self() ! {Ref, first}, self() ! {second, [Ref]},
    second = receive {X, [Ref]} -> X end,
    first = receive {Ref, Y} -> Y after 0 -> none end,
    none = receive {Ref, Z} -> Z after 0 -> none end,
    none = receive {Ref, Z1} -> Z1 after 10 -> none end,
    %% One that is not the last, and something that is not a reference.
    Old = make_ref(), self() ! {Old, old}, _ = make_ref(),
    old = receive {Old, V} -> V end,
    Name = other, Name = receive Name -> Name end,
    {waiting, 2} = receive {waiting, _} = M -> M end,
    Dead = spawn(fun() -> ok end), timer:sleep(10),
    Monitor = monitor(process, Dead), noproc = receive {'DOWN', Monitor, _, _, Why} -> Why end,
    Again = monitor(process, Dead), true = demonitor(Again, [flush]), none = receive {'DOWN', Again, _, _, _} -> down after 0 -> none end,
    Alias = alias(), Server ! {'$gen_call', {self(), [alias | Alias]}, hello}, hello = receive {[alias | Alias], H} -> H end,
    unalias(Alias), unlink(Server), exit(Server, kill),
    Left = N - 101, {message_queue_len, Left} = process_info(self(), message_queue_len),
    (fun Flush() -> receive _ -> Flush() after 0 -> ok end end)(),
    ok.

test_encodings() ->
    "AB" = unicode:characters_to_list(<<0, 65, 0, 66>>, utf16),
    [16#10437] = unicode:characters_to_list(<<1, 216, 55, 220>>, {utf16, little}),
    {incomplete, <<"a">>, <<0>>} = unicode:characters_to_binary([<<0, $a>>, <<0>>], utf16),
    [badarg = try unicode:characters_to_list(T, E) catch error:R -> R end || {T, E} <- [{"a", nothing}, {[a], utf8}, {<<1:3>>, latin1}, {[$a | b], unicode}]],
    [{error, <<"a">>, [C, $b]} = unicode:characters_to_binary([$a, C, $b]) || C <- [16#D800, -1, (1 bsl 32) + $A, 1 bsl 70]],
    {error, <<>>, [256]} = unicode:characters_to_binary([256], latin1),
    <<"é"/utf8>> = unicode:characters_to_binary([<<195>>, [<<169>>]]),
    {error, <<>>, [<<195>>, [$b, $c]]} = unicode:characters_to_binary([<<195>>, $b, $c]),
    {error, [$a], [[<<255>>, "c"], $b]} = unicode:characters_to_list([[$a, <<255>>, "c"], $b]),
    {error, <<"a">>, [[1024], $b]} = unicode:characters_to_binary([$a, 1024, $b], unicode, latin1),
    badarg = try os:getenv([(1 bsl 32) + $H, $O, $M, $E]) catch error:R1 -> R1 end,
    ok.

%% Functions are equal by their values, and what is near the beginning of a list is found with no look at the rest.
test_alike() ->
    F = fun(X) -> fun() -> X end end,
    [Long, Same] = [<<0, (binary:copy(<<"x">>, 100))/binary>>, binary:copy(<<"x">>, 100)], <<_, Part/binary>> = Long,
    1 = maps:get(F(Part), #{F(Same) => 1}),
    {true, false, true, false} = {F(1) == F(1.0), F(1) =:= F(1.0), F(2) < F(10), F(10) < F(2)},
    true = fun lists:map/2 > F(1), true = fun lists:foldl/3 < fun lists:map/2, true = fun lists:map/2 < fun maps:map/2,
    List = [{I, I} || I <- lists:seq(1, 200000)],
    {T, _} = timer:tc(fun() -> [begin true = lists:keymember(2, 1, List), {value, {3, 3}} = lists:keysearch(3, 1, List), {1, 1} = lists:keyfind(1, 2, List) end || _ <- lists:seq(1, 1000)] end),
    true = T < 1000000,
    {a, 1} = lists:keyfind(a, 1, [{a, 1} | b]), badarg = try lists:keymember(c, 1, [{a, 1} | b]) catch error:E -> E end,
    Map = #{a => 1}, Map = maps:remove(b, Map), error = maps:take(b, Map), {1, #{}} = maps:take(a, Map), {badmap, x} = try maps:remove(a, x) catch error:E1 -> E1 end,
    ok.

%% Large integers: the algebra, a limit as in ERTS, and a sum of all the results, which the official Erlang gives too.
test_numbers() ->
    Number = fun(Bits, S0) -> {N, S1} = rand:uniform_s(Bits, S0), {X, S2} = rand:uniform_s(1 bsl N, S1), {if X rem 2 =:= 0 -> -X; X rem 3 =:= 0 -> (X bsr 40) bsl 40; true -> X end, S2} end,
    {Sum, _} = lists:foldl(fun(_, {H, S0}) ->
        {A, S1} = Number(700, S0), {B0, S2} = Number(400, S1), {K, S3} = rand:uniform_s(500, S2), B = B0 + 1,
        true = B =:= 0 orelse (A div B) * B + A rem B =:= A,
        A = list_to_integer(integer_to_list(A, K rem 35 + 2), K rem 35 + 2), A = binary_to_term(term_to_binary(A)), A = (A band B) + (A band bnot B),
        <<_:3, X:K, _/bits>> = <<1:3, A:K, 7:5>>, <<Y:K/signed, _/bits>> = <<A:K, 7:5>>, <<Z:K/little-signed, _/bits>> = <<A:K/little, 7:5>>, Y = Z,
        {erlang:phash2([H, A + B, A * B, A bor B, A bxor B, A bsr K, B bsl K, X, Y, integer_to_binary(A), A < B, case B of 0 -> 0; _ -> {A div B, A rem B} end]), S3}
    end, {0, rand:seed_s(exsss, {1, 2, 3})}, lists:seq(1, 3000)),
    37726216 = Sum,
    Most = (1 bsl 4194239) - 1 + (1 bsl 4194239), Huge = 1 bsl 70,
    [system_limit = try F() catch error:E -> E end || F <- [fun() -> Most + 1 end, fun() -> Most * 2 end, fun() -> Most * Most end, fun() -> 1 bsl 4194240 end,
        fun() -> 1 bsl Huge end, fun() -> -1 bsr -Huge end, fun() -> list_to_integer(lists:duplicate(1300000, $9)) end]],
    {0, 0, 5, -1, 0} = {0 bsl Huge, 5 bsr Huge, 5 bsl (Huge - Huge), -5 bsr Huge, 5 bsl -Huge},
    ok.

%% A text with a size or a type is a segment for each character.
test_segments() ->
    <<0, 97, 0, 98>> = <<"ab":16>>, <<0, 97, 0, 98>> = <<"ab":8/unit:2>>, <<97, 0, 98, 0>> = <<"ab":16/little>>, <<18>> = <<"ab":4>>, <<97.0/float, 98.0/float>> = <<"ab"/float>>, <<"a", 16#ac>> = <<"a€">>,
    <<97, 0, 98, 0>> = <<"ab"/utf16-native>>, <<97, 0, 0, 0>> = <<"a"/utf32-native>>,
    F = fun(<<"ab"/utf16-native, R/bits>>) -> {2, R}; (<<"ab"/utf32-native>>) -> 3; (_) -> 0 end,
    [{2, <<1:1>>}, 3, 0] = [F(X) || X <- [<<97, 0, 98, 0, 1:1>>, <<97:32/little, 98:32/little>>, <<>>]],
    Size = fun(N) -> put(sizes, get(sizes) + 1), N end, put(sizes, 0),
    <<97:12, 98:12, 1>> = <<"ab":(Size(12)), 1>>, 1 = get(sizes), <<1>> = <<1, "":(Size(9))>>, true = erase(sizes) > 1,
    G = fun(X) when X =:= <<"ab":16/little>> -> little; (X) when X =:= <<"ab":8/unit:2>> -> big; (X) when X =:= <<"ab"/utf32-native>> -> utf32; (_) -> none end,
    [little, big, utf32, none] = [G(X) || X <- [<<97, 0, 98, 0>>, <<0, 97, 0, 98>>, <<97:32/little, 98:32/little>>, <<"ab">>]],
    ok.

%% Only the `kill` of exit/2 can not be trapped, and read with no size is not the end.
test_links() ->
    {ok, Trap} = {ok, process_flag(trap_exit, true)},
    A = spawn_link(fun() -> exit(kill) end), kill = receive {'EXIT', A, R} -> R after 5000 -> none end,
    {B, M} = spawn_monitor(fun() -> spawn_link(fun() -> exit(kill) end), receive after infinity -> ok end end), kill = receive {'DOWN', M, _, B, R1} -> R1 after 5000 -> none end,
    C = spawn_link(fun() -> process_flag(trap_exit, true), receive after infinity -> ok end end), exit(C, kill), killed = receive {'EXIT', C, R2} -> R2 after 5000 -> none end,
    process_flag(trap_exit, Trap),
    {ok, File} = file:open(code:which(?MODULE), [read, raw, binary]), {ok, <<>>} = file:read(File, 0), eof = file:pread(File, 0, 0), ok = file:close(File),
    einval = try open_port({fd, 1 bsl 32, 1}, []) catch error:E -> E end,
    ok.

%% Timers with an absolute time and with the answer in a message, names of atoms, priorities, the environment, numbers
%% of 64 bits with no sign, floats over 2^127, and a file sent whole.
test_erts() ->
    Now = erlang:monotonic_time(millisecond), erlang:send_after(Now + 20, self(), hi, [{abs, true}]),
    receive hi -> true = erlang:monotonic_time(millisecond) - Now < 5000 end,
    Set = fun() -> erlang:send_after(60000, self(), no) end, Bad = fun(F) -> try F() catch error:E -> E end end,
    T = Set(), ok = erlang:read_timer(T, [{async, true}]), receive {read_timer, T, Left} -> true = Left > 50000 end,
    ok = erlang:cancel_timer(T, [{info, false}]), false = erlang:read_timer(T),
    [badarg = Bad(F) || F <- [fun() -> erlang:send_after(1, self(), x, [foo]) end, fun() -> erlang:send_after(1, 17, x) end,
        fun() -> erlang:send_after(16#7fffffffffffffff, self(), x) end, fun() -> binary_to_existing_atom(<<255, 254>>, utf8) end, fun() -> binary_to_existing_atom(<<"ok">>, foo) end,
        fun() -> list_to_existing_atom(lists:duplicate(256, $a)) end, fun() -> os:putenv("A\0B", "1") end, fun() -> os:putenv("AB", "1\0") end, fun() -> os:unsetenv("A\0") end,
        fun() -> process_flag(priority, foo) end]],
    system_limit = Bad(fun() -> list_to_atom(lists:duplicate(256, $a)) end), system_limit = Bad(fun() -> binary:copy(<<"abcd">>, 1 bsl 62) end),
    Long = 1 bsl 40, timeout_value = Bad(fun() -> receive nothing -> ok after Long -> ok end end),
    Name = list_to_atom([233, 234]), Name = binary_to_existing_atom(<<233, 234>>, latin1),
    true = os:putenv("KYLIX_A", "1"), "1" = os:getenv("KYLIX_A"), "1\n" = os:cmd("echo $KYLIX_A"), os:unsetenv("KYLIX_A"), false = os:getenv("KYLIX_A"),
    Me = self(), Work = fun Work(0) -> ok; Work(N) -> Work(N - 1) end,
    Ps = [spawn_opt(fun() -> receive go -> Work(50000), Me ! {done, P} end end, [{priority, P}]) || P <- [low, normal, high, max]],
    normal = process_flag(priority, max), [P ! go || P <- Ps], max = process_flag(priority, normal),
    [max, high, normal, low] = [receive {done, P} -> P end || _ <- Ps],
    {_, R1} = process_info(self(), reductions), Work(50000), {_, R2} = process_info(self(), reductions), true = R2 - R1 >= 50000,
    %% Exact at any point of a turn.
    [begin Work(N), {_, R3} = process_info(self(), reductions), Work(1000), {_, R4} = process_info(self(), reductions), true = R4 - R3 >= 1000 andalso R4 - R3 < 1100 end || N <- lists:seq(1, 6000, 377)],
    A = atomics:new(1, [{signed, false}]), ok = atomics:put(A, 1, 1 bsl 64 - 1), 1 = atomics:add_get(A, 1, 2), 18446744073709551615 = atomics:sub_get(A, 1, 2),
    badarg = Bad(fun() -> atomics:put(A, 1, -1) end), badarg = Bad(fun() -> counters:new(1, [{signed, false}]) end),
    X = 1.0e50, 100000000000000007629769841091887003294964970946560 = trunc(X), -100000000000000007629769841091887003294964970946560 = round(-X), 3 = ceil(X / 0.4e50), 2 = floor(X / 0.4e50),
    {match, [<<195, 137>>]} = re:run(<<195, 137>>, <<"(*UCP)(*UTF)", 195, 169>>, [caseless, {capture, first, binary}]),
    {ok, Listen} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]), {ok, Port} = inet:port(Listen),
    {ok, Out} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary]), {ok, In} = gen_tcp:accept(Listen),
    {ok, File} = file:read_file(code:which(?MODULE)), Size = byte_size(File), {ok, Size} = file:sendfile(code:which(?MODULE), Out), {ok, File} = gen_tcp:recv(In, Size),
    [gen_tcp:close(Socket) || Socket <- [Out, In, Listen]],
    %% A socket in another network. Only root may go to one; that works is seen in test/projects/kcni.
    {error, enoent} = gen_tcp:listen(0, [{netns, "/none"}]), {error, enoent} = gen_udp:open(0, [{netns, <<"/none">>}]),
    {error, enoent} = gen_tcp:connect({127, 0, 0, 1}, Port, [{netns, "/none"}]), {error, NoNet} = gen_tcp:listen(0, [{netns, "/etc/passwd"}]), true = lists:member(NoNet, [einval, eperm]), ok.

%% Large maps against ordered lists, with the versions of before kept.
test_large_maps() ->
    Key = fun(N) when N rem 3 =:= 0 -> N; (N) when N rem 3 =:= 1 -> <<N:32>>; (N) -> {N rem 7, N} end,
    Check = fun(M, L) -> L = lists:sort(maps:to_list(M)), true = map_size(M) =:= length(L), true = M =:= maps:from_list(L), [V = maps:get(K, M) || {K, V} <- L] end,
    Walk = fun Walk(I) -> case maps:next(I) of none -> []; {K, V, J} -> [{K, V} | Walk(J)] end end,
    Change = fun(I, {M, L, Old, S0}) ->
        {N, S1} = rand:uniform_s(1000, S0), {Add, S2} = rand:uniform_s(100, S1), K = Key(N),
        {M1, L1} = case Add < 55 of true -> {M#{K => I}, orddict:store(K, I, L)}; false -> {maps:remove(K, M), orddict:erase(K, L)} end,
        case I rem 197 of
            0 -> Check(M1, L1), [Check(A, B) || {A, B} <- Old], L1 = lists:sort(Walk(maps:iterator(M1))), {M1, L1, lists:sublist([{M1, L1} | Old], 3), S2};
            _ -> {M1, L1, Old, S2}
        end
    end,
    lists:foldl(Change, {#{}, [], [], rand:seed_s(exsss, 7)}, lists:seq(1, 4000)),
    [begin
        A = lists:seq(1, N), L = [{X, X} || X <- A], M = maps:from_list(L), Put = fun(K, Z) -> Z#{K => K} end, Half = N div 2,
        Check(M, L), Check(lists:foldl(Put, #{}, A), L), Check(lists:foldl(Put, #{}, lists:reverse(A)), L),
        Check(lists:foldl(fun maps:remove/2, M, lists:seq(1, Half)), lists:nthtail(Half, L)), Check(lists:foldl(fun maps:remove/2, M, lists:seq(N, Half + 1, -1)), lists:sublist(L, Half))
    end || N <- [33, 288, 289, 4913]], ok.

%% A fun with a name calls itself with no new fun, and has a value if it is used in any other way. And a receive with
%% no clauses looks at no message.
test_named_funs() ->
    X = length([a, b]), F = fun L(0, A) -> A * X; L(N, A) -> L(N - 1, A + X) end, 400000 = F(100000, 0),
    G = fun L(0) -> L; L(N) -> L(N - 1) end, G = G(3),
    H = fun L([H | T], N) -> [fun() -> L(T, N + 1) end | H]; L([], N) -> N end, [H1 | 1] = H([1, 2], 5), [H2 | 2] = H1(), 7 = H2(),
    I = fun L(L, 0) -> L; L(M, N) -> L(M + 1, N - 1) end, 5 = I(2, 3), {badarity, _} = try G(1, 2) catch error:E -> E end,
    J = fun L(N) -> [case M of 0 -> z; _ -> L(M - 1) end || M <- [N]] end, [[[z]]] = J(2),
    3 = min(id(3), max(id(2), 4)), 2 = ceil(id(1.5)), 1 = floor(id(1.5)),
    self() ! last, ok = receive after 0 -> ok end, ok = receive after 1 -> ok end, last = receive M -> M end, ok.

%% The rest of what was read is a part of the same binary: a copy for each packet takes a time that grows with its square.
test_packets() ->
    N = 20000,
    B = binary:copy(<<"a line of a file\n">>, N),
    {T, N} = timer:tc(fun() -> count_lines(B, 0) end),
    true = T < 2000000,
    {ok, <<"ab">>, <<"cd">>} = erlang:decode_packet(1, <<2, "abcd">>, []),
    <<_:3, Odd:5/binary, _/bits>> = <<0:3, 1, "xyzt", 0:5>>,
    {ok, <<"x">>, <<"yzt">>} = erlang:decode_packet(1, Odd, []),
    %% The size written before compressed data is all that it may have.
    Z = iolist_to_binary(zlib:compress([97, binary:copy(<<1>>, 5)])),
    1 = binary_to_term(<<131, 80, 2:32, (iolist_to_binary(zlib:compress(<<97, 1>>)))/binary>>),
    [{badarg, S} = {try binary_to_term(<<131, 80, S:32, Z/binary>>) catch error:E -> E end, S} || S <- [0, 2, 5, 7, 1000]],
    Table = ets:new(t, []),
    true = ets:insert(Table, [{I, I rem 3} || I <- lists:seq(1, 100)]),
    33 = ets:select_count(Table, [{{'_', 0}, [], [true]}, {{'_', 1}, [], [false]}]),
    true = ets:delete(Table),
    ok.

count_lines(B, N) -> case erlang:decode_packet(line, B, []) of {ok, _, R} -> count_lines(R, N + 1); {more, _} -> N end.

-record(constant, {a = -1, b = [60 * 1000], c = 1 bsl 70}).

%% What the compiler does has the result of what the VM does.
test_constants() ->
    [Id, Zero] = [fun(X) -> X end || _ <- [1, 2]],
    [true = X =:= Y || {X, Y} <- [{-1, -Id(1)}, {60 * 1000, Id(60) * 1000}, {-7 div 2, Id(-7) div 2}, {-7 rem 2, Id(-7) rem 2}, {bnot 5, bnot Id(5)},
        {1 bsl 64, Id(1) bsl 64}, {-1 bsr 3, Id(-1) bsr 3}, {5 bxor -3, Id(5) bxor -3}, {-0.0, -Id(0.0)}, {+3, Id(3)}, {1 bsl 130, Id(1) bsl 130}, {1 bsl -1, Id(1) bsl -1}]],
    badarith = try 1 div 0 catch error:E1 -> E1 end,
    badarith = try 1 rem (1 - 1) catch error:E2 -> E2 end,
    badarith = try -a catch error:E3 -> E3 end,
    #constant{a = -1, b = [60000], c = 1180591620717411303424} = R = #constant{},
    {constant, 2, [60000], _} = R#constant{a = 2},
    -1 = (#constant{})#constant.a,
    small = if 2 * 3 > 5, 1 bsl 3 =:= 8 -> small; true -> big end,
    other = case Zero(1) of X when X =:= 1 div 0 -> wrong; X when X > -1 + 3 -> wrong; _ -> other end,
    ok.

test_bits_and_calls() ->
    Bytes = << <<(X * 37 band 255)>> || <<X>> <= list_to_binary(lists:seq(0, 199)) >>,
    Number = binary:decode_unsigned(Bytes),
    %% The bits From to From + N, by arithmetic.
    Bits = fun(From, N) -> (Number bsr (1600 - From - N)) band ((1 bsl N) - 1) end,
    [begin
        <<_:Skip, Rest/bits>> = Bytes,
        Parts = [Bits(Skip, 3), Bits(Skip + 3, 13), Bits(Skip + 16, 1), Bits(Skip + 17, 31), Bits(Skip + 48, 56), Bits(Skip + 104, 63),
            Bits(Skip + 167, 8)],
        Parts = bc_read(Rest),
        [] = bc_read(<<Rest:174/bits>>),
        Sum = lists:sum([Bits(At, 6) || At <- lists:seq(Skip, 1600 - 6, 6)]),
        Sum = bc_six(Rest, 0)
     end || Skip <- lists:seq(0, 17), _ <- lists:seq(1, 30)],
    [begin
        A = -N, B = N * 1234567, C = N bsl 60,
        <<Whole:200>> = bc_write(A, B, C),
        Whole = lists:foldl(fun({V, Size}, Acc) -> Acc bsl Size bor (V band ((1 bsl Size) - 1)) end, 0,
            [{A, 7}, {B, 63}, {C, 63}, {A, 1}, {B, 40}, {A, 26}]),
        <<"abc", Whole:200>> = bc_append(<<"abc">>, A, B, C),
        {'EXIT', {badarg, _}} = (catch bc_append(<<"abc">>, A, x, C))
     end || N <- lists:seq(1, 300)],
    Text = lists:flatten(lists:duplicate(50, "a é € 𝄞 z")),
    [Text = bc_text(unicode:characters_to_binary(Text), []) || _ <- lists:seq(1, 20)],
    {bad, <<255, "x">>} = bc_text(<<"ab", 255, "x">>, []),
    [begin
        $c = bc_table(3), "list" = bc_table(5),
        [{'EXIT', {badarg, _}} = (catch bc_table(I)) || I <- [0, 6, -1, x, 1.0, 1 bsl 70]]
     end || _ <- lists:seq(1, 300)],
    Values = [-1, 0, 5, 255, 256, 16#10FFFF, 16#110000, 1 bsl 80, -1 bsl 80, 5.0, a, [], "x", {}],
    Kinds = [out, byte, byte, byte, char, char, out, out, out, out, out, out, out, out],
    [Kinds = [bc_range(V) || V <- Values] || _ <- lists:seq(1, 300)],
    Terms = [a, b, [], {}, "x", <<>>, #{}, 0, 1.0, 1 bsl 80, self(), {a}, make_ref()],
    [[begin R = I =:= J, R = bc_same(X, Y), R = not bc_other(X, Y) end || {I, X} <- lists:enumerate(Terms), {J, Y} <- lists:enumerate(Terms)]
        || _ <- lists:seq(1, 30)],
    Funs = [fun(X) -> X end, fun bc_range/1, fun(X) -> {X, Text} end, fun erlang:abs/1]
        ++ [bc_with(list_to_tuple(lists:seq(1, N))) || N <- [1, 5, 9]],
    [[5, byte, {5, Text}, 5, 6, 20, 50] = [bc_call(F, 5) || F <- Funs] || _ <- lists:seq(1, 300)],
    {'EXIT', {{badarity, _}, _}} = (catch bc_call(fun bc_same/2, 5)),
    {'EXIT', {{badfun, 7}, _}} = (catch bc_call(7, 5)),
    [begin
        M = bc_pick(#{a => N, 7 => seven, "k" => list, b => [N]}),
        {N, seven, list, none} = M
     end || N <- lists:seq(1, 300)],
    ok.

bc_read(<<A:3, B:13, C:1, D:31, E:56, F:63, G:8, _/bits>>) -> [A, B, C, D, E, F, G];
bc_read(_) -> [].
bc_six(<<A:6, R/bits>>, Sum) -> bc_six(R, Sum + A);
bc_six(_, Sum) -> Sum.
bc_write(A, B, C) -> <<A:7, B:63, C:63, A:1, B:40, A:26>>.
bc_append(Bin, A, B, C) -> <<Bin/binary, A:7, B:63, C:63, A:1, B:40, A:26>>.
bc_text(<<C/utf8, R/binary>>, L) -> bc_text(R, [C | L]);
bc_text(<<>>, L) -> lists:reverse(L);
bc_text(R, _) -> {bad, R}.
bc_table(I) -> element(I, {$a, $b, $c, {d}, "list"}).
bc_range(X) when is_integer(X, 0, 255) -> byte;
bc_range(X) when erlang:is_integer(X, 0, 16#10FFFF) -> char;
bc_range(_) -> out.
bc_same(X, Y) -> if X =:= Y -> true; true -> false end.
bc_other(X, Y) -> X =/= Y.
bc_call(F, X) -> R = F(X), R.
bc_with({A}) -> fun(X) -> X + A end;
bc_with({A, B, C, D, E}) -> fun(X) -> X + A + B + C + D + E end;
bc_with({A, B, C, D, E, F, G, H, I}) -> fun(X) -> X + A + B + C + D + E + F + G + H + I end.
bc_pick(M) -> {bc_key(a, M), bc_key(7, M), bc_key("k", M), bc_key(zz, M)}.
bc_key(K, M) -> case M of #{K := V} -> V; #{} -> none end.

test_comprehension_scope() ->
    {[13, 14], [13], <<13, 14>>, [{13, 13}], #{3 := 13}} = scope([3, 4], unused, 10),
    [3, 3, 3, 3, 4] = lists:sort([A || {F, A} <- ?MODULE:module_info(functions), lists:prefix("-scope/3-", atom_to_list(F))]),
    ok.

scope(L, Unused, N) ->
    R = {[X + N || X <- L], [K + N || K := _ <- #{3 => 4}], << <<(X + N)>> || <<X>> <= <<3, 4>> >>,
         [{X + N, Y + N} || X <- [3] && Y <- [3]], #{X => X + N || X <- lists:droplast(L)}},
    true = Unused =:= unused,
    R.

%% What takes memory is in the number of its kind, and leaves it afterwards.
test_memory() ->
    All = erlang:memory(),
    [total, processes, processes_used, system, atom, atom_used, binary, code, ets] = [K || {K, _} <- All],
    true = lists:all(fun({_, N}) -> is_integer(N) andalso N > 0 end, All),
    [{ets, _}, {total, _}] = erlang:memory([ets, total]),
    [] = erlang:memory([]),
    [{'EXIT', {badarg, _}} = (catch erlang:memory(X)) || X <- [none, [total, none], 1]],
    true = proplists:get_value(total, All) >= proplists:get_value(system, All),
    MB = 1 bsl 20,
    Grows = fun(Kind, Make) ->
        [T0, K0] = [erlang:memory(K) || K <- [total, Kind]],
        Free = Make(),
        [T1, K1] = [erlang:memory(K) || K <- [total, Kind]],
        Free(),
        [T2, K2] = [erlang:memory(K) || K <- [total, Kind]],
        true = T1 - T0 > 3 * MB, true = K1 - K0 > 3 * MB,
        true = T2 - T0 < MB, true = K2 - K0 < MB
    end,
    Grows(binary, fun() -> B = binary:copy(<<"x">>, 4 * MB), fun() -> 4194304 = byte_size(B) end end),
    Grows(ets, fun() -> T = ets:new(t, []), [ets:insert(T, {I, lists:seq(I * 1000, I * 1000 + 300)}) || I <- lists:seq(1, 6000)], fun() -> ets:delete(T) end end),
    Me = self(),
    Holder = fun(N) -> P = spawn(fun() -> L = lists:seq(1000, 1000 + N), Me ! ready, receive stop -> length(L) end end), receive ready -> P end end,
    [Small, Big] = [Holder(N) || N <- [10, 100000]],
    [{memory, M1}, {memory, M2}] = [process_info(P, memory) || P <- [Small, Big]],
    true = M1 > 0 andalso M1 < 20000, true = M2 > 1000000,
    [P ! stop || P <- [Small, Big]],
    %% Each level has the one before it twice: only the start of such a term is counted.
    Twice = fun(F, 0, T) -> F, T; (F, N, T) -> F(F, N - 1, {T, T}) end,
    put(twice, Twice(Twice, 200, {})),
    {memory, M3} = process_info(self(), memory), true = M3 > 1000000,
    erase(twice),
    ok.

%% Programs limit their caches by this size: it follows what goes in and out, and asking does not depend on the rows.
test_ets_memory() ->
    [begin
        T = ets:new(t, [Kind]), Empty = ets:info(T, memory),
        Row = fun(I) -> {I, 1, lists:duplicate(400, I * 1000), <<I:4000>>} end,
        [ets:insert(T, Row(I)) || I <- lists:seq(1, 1000)],
        Full = ets:info(T, memory),
        true = Full - Empty > 100 * 1000 andalso Full - Empty < 1000 * 1000,
        [begin ets:lookup(T, I), ets:lookup(T, I) end || I <- lists:seq(1, 1000)],
        Kind =:= set andalso [ets:update_counter(T, I, {2, 1}) || I <- lists:seq(1, 1000)],
        Full = ets:info(T, memory),
        [ets:delete(T, I) || I <- lists:seq(1, 500)],
        Half = ets:info(T, memory),
        true = abs((Full - Empty) - 2 * (Half - Empty)) < 20000,
        ets:match_delete(T, {'_', '_', '_', '_'}),
        true = ets:info(T, memory) - Empty < 3000,
        ets:delete(T)
    end || Kind <- [set, ordered_set, bag]],
    ok.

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

%% --- 14. Links, Monitors, Trap Exit & Timers ---
test_links_monitors_timers() ->
    OldTrap = process_flag(trap_exit, true),
    P1 = spawn_link(fun() -> exit(boom_link) end),
    ok = receive
        {'EXIT', P1, boom_link} -> ok
    after 1000 -> timeout
    end,
    P2 = spawn(fun() -> exit(normal_mon) end),
    MRef = monitor(process, P2),
    ok = receive
        {'DOWN', MRef, process, P2, _} -> ok
    after 1000 -> timeout
    end,
    %% send_after + cancel_timer
    TRef1 = erlang:send_after(5000, self(), should_cancel),
    Rem = erlang:cancel_timer(TRef1),
    true = is_integer(Rem),
    _TRef2 = erlang:send_after(20, self(), timer_fired),
    ok = receive
        timer_fired -> ok
    after 1000 -> timeout
    end,
    ST = erlang:start_timer(20, self(), st_payload),
    ok = receive
        {timeout, ST, st_payload} -> ok
    after 1000 -> timeout
    end,
    process_flag(trap_exit, OldTrap),
    ok.

%% --- 15. gen_server callbacks & test ---
init({gs_counter, N}) -> {ok, N, 30};
init({sup_mode}) ->
    {ok, {#{strategy => one_for_one, intensity => 5, period => 10}, [
        #{id => w1, start => {?MODULE, worker_start, [10]}, type => worker}
    ]}}.

sup_init(Arg) -> init(Arg).

worker_start(InitVal) ->
    gen_server:start_link(?MODULE, {gs_counter, InitVal}, []).

handle_call(get, _From, N) -> {reply, N, N};
handle_call({add, K}, _From, N) -> {reply, N + K, N + K}.

handle_cast({inc, K}, N) -> {noreply, N + K}.

handle_info(timeout, N) -> {noreply, N + 100};
handle_info(_Msg, N) -> {noreply, N}.

terminate(_Reason, _N) -> ok.

test_gen_server_otp() ->
    {ok, Pid} = gen_server:start_link({local, kylix_vm_test_gs}, ?MODULE, {gs_counter, 5}, []),
    true = is_pid(Pid),
    Pid = whereis(kylix_vm_test_gs),
    5 = gen_server:call(kylix_vm_test_gs, get),
    12 = gen_server:call(kylix_vm_test_gs, {add, 7}),
    ok = gen_server:cast(kylix_vm_test_gs, {inc, 3}),
    15 = gen_server:call(kylix_vm_test_gs, get),
    timer:sleep(50),
    ok = gen_server:stop(kylix_vm_test_gs),
    ok.

%% --- 16. supervisor test ---
test_supervisor_otp() ->
    {ok, SupPid} = supervisor:start_link({local, kylix_vm_test_sup}, ?MODULE, {sup_mode}),
    [{w1, W1Pid, worker, _}] = supervisor:which_children(SupPid),
    true = is_pid(W1Pid),
    10 = gen_server:call(W1Pid, get),
    Counts = supervisor:count_children(SupPid),
    1 = proplists:get_value(active, Counts),
    {ok, W2Pid} = supervisor:start_child(SupPid, #{id => w2, start => {?MODULE, worker_start, [20]}}),
    20 = gen_server:call(W2Pid, get),
    2 = length(supervisor:which_children(SupPid)),
    ok = supervisor:terminate_child(SupPid, w2),
    ok = supervisor:delete_child(SupPid, w2),
    1 = length(supervisor:which_children(SupPid)),
    ok.

%% --- 17. Mnesia & ETS match-specs ---
test_mnesia_matchspec() ->
    ok = mnesia:start(),
    {atomic, ok} = mnesia:create_table(vm_items, [{attributes, [id, tag, val]}, {index, [tag]}]),
    ok = mnesia:dirty_write(vm_items, {vm_items, 1, alpha, 10}),
    ok = mnesia:dirty_write(vm_items, {vm_items, 2, beta, 25}),
    ok = mnesia:dirty_write(vm_items, {vm_items, 3, alpha, 40}),
    [{vm_items, 2, beta, 25}] = mnesia:dirty_read(vm_items, 2),
    2 = length(mnesia:dirty_index_read(vm_items, alpha, tag)),
    {atomic, [40]} = mnesia:transaction(fun() ->
        mnesia:select(vm_items, [{{vm_items, '$1', alpha, '$2'}, [{'>', '$2', 20}], ['$2']}])
    end),
    T = ets:new(vm_cnt_tab, [set]),
    1 = ets:update_counter(T, hits, {2, 1}, {hits, 0}),
    4 = ets:update_counter(T, hits, {2, 3}, {hits, 0}),
    [{hits, 4}] = ets:lookup(T, hits),
    ok.

%% The other side ended what it sends: with exit_on_close false this is said once, whatever becomes of `active` after it, and
%% what goes out still does.
test_gen_tcp_half_closed() ->
    Told = fun Told() -> receive M -> [element(1, M) | Told()] after 40 -> [] end end,
    [begin
        {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}, {exit_on_close, false}]), {ok, Port} = inet:port(L),
        {ok, C} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]), {ok, S} = gen_tcp:accept(L),
        ok = inet:setopts(S, [{active, First}]), ok = gen_tcp:shutdown(C, write),
        Want = {First, Then, [tcp_closed || First =/= false], [tcp_closed || First =:= false], {error, einval}, {error, closed}, ok, {ok, <<"late">>}},
        One = Told(), ok = inet:setopts(S, [{active, Then}]), Two = Told(), Active = gen_tcp:recv(S, 0, 50),
        ok = inet:setopts(S, [{active, false}]),
        Want = {First, Then, One, Two, Active, gen_tcp:recv(S, 0, 50), gen_tcp:send(S, <<"late">>), gen_tcp:recv(C, 0, 1000)},
        [gen_tcp:close(X) || X <- [S, C, L]]
    end || First <- [false, once, true, 3], Then <- [once, true]],
    ok.

%% --- 18. Non-blocking gen_tcp / inet loopback ---
test_gen_tcp_loopback() ->
    {ok, LSock} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(LSock),
    true = Port > 0,
    Self = self(),
    spawn_link(fun() ->
        {ok, CSock} = gen_tcp:accept(LSock, 2000),
        ok = inet:setopts(CSock, [{active, once}]),
        receive
            {tcp, CSock, Data} ->
                ok = gen_tcp:send(CSock, <<"echo:", Data/binary>>),
                gen_tcp:close(CSock),
                Self ! server_done
        after 2000 ->
            Self ! server_timeout
        end
    end),
    {ok, Cli} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}], 2000),
    ok = gen_tcp:send(Cli, <<"kylix">>),
    {ok, <<"echo:kylix">>} = gen_tcp:recv(Cli, 0, 2000),
    ok = gen_tcp:close(Cli),
    ok = gen_tcp:close(LSock),
    server_done = receive M -> M after 2000 -> timeout end,
    ok.

%% --- 19. Regex, Crypto (SHA-1 / SHA-256) & Base64 ---
test_regex_crypto_base64() ->
    {ok, MP} = re:compile("^[_a-zA-Z][_a-zA-Z0-9]{0,29}$"),
    {match, _} = re:run(<<"access_token">>, MP),
    nomatch = re:run(<<"9invalid">>, MP),
    {ok, UrlRe} = re:compile("^((http://)|(/))?([a-z_0-9-]+.)?[a-z_0-9-./]+.[a-z_0-9]{2,4}(.[a-z_0-9]{2,4})?(/.*)?$"),
    {match, _} = re:run("/emsbus/ems_clock", UrlRe),
    <<"a3lsaXg=">> = base64:encode(<<"kylix">>),
    <<"kylix">> = base64:decode(<<"a3lsaXg=">>),
    %% SHA-1("abc") = a9993e364706816aba3e25717850c26c9cd0d89d
    <<16#a9, 16#99, 16#3e, 16#36, 16#47, 16#06, 16#81, 16#6a, 16#ba, 16#3e,
      16#25, 16#71, 16#78, 16#50, 16#c2, 16#6c, 16#9c, 16#d0, 16#d8, 16#9d>> = crypto:hash(sha, <<"abc">>),
    %% SHA-256("abc") = ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad
    <<16#ba, 16#78, 16#16, 16#bf, 16#8f, 16#01, 16#cf, 16#ea,
      16#41, 16#41, 16#40, 16#de, 16#5d, 16#ae, 16#22, 16#23,
      16#b0, 16#03, 16#61, 16#a3, 16#96, 16#17, 16#7a, 16#9c,
      16#b4, 16#10, 16#ff, 16#61, 16#f2, 16#00, 16#15, 16#ad>> = crypto:hash(sha256, <<"abc">>),
    ok.

%% --- 20. Binary string formatting (~p), JSON, persistent_term, atomics, counters ---
test_format_term_json() ->
    "<<\"Okatsu\">>" = lists:flatten(io_lib:format("~p", [<<"Okatsu">>])),
    "<<0,1,2>>" = lists:flatten(io_lib:format("~p", [<<0, 1, 2>>])),
    #{<<"ok">> := true, <<"n">> := 42} = json:decode(<<"{\"ok\":true,\"n\":42}">>),
    ok = persistent_term:put(vm_pt_key, {hello, 123}),
    {hello, 123} = persistent_term:get(vm_pt_key),
    A = atomics:new(2, []),
    5 = atomics:add_get(A, 1, 5),
    ok = atomics:sub(A, 1, 2),
    3 = atomics:add_get(A, 1, 0),
    C = counters:new(2, []),
    ok = counters:add(C, 1, 10),
    10 = counters:get(C, 1),
    ok.

%% --- 21. A map update must not change the variable it reads ---
test_map_update_aliasing() ->
    M = #{a => id(1)},
    M1 = M#{a := 2, b => 3},
    M2 = M#{},
    F = fun(X) -> {X#{a => 9}, X} end,
    {#{a := 9}, M} = F(M),
    {#{a => 1}, #{a => 2, b => 3}, #{a => 1}} = {M, M1, M2},
    {'EXIT', {{badkey, z}, _}} = (catch M#{a := 5, z := 1}),
    {'EXIT', {{badmap, oops}, _}} = (catch (id(oops))#{a => 1}),
    1 = maps:get(a, M),
    ok.

id(X) -> X.

%% --- 22. Dead processes, receive loops, regexes and atomics give memory back ---
test_memory_reclaimed() ->
    Echo = spawn(fun echo/0),
    Jobs = [
        fun() -> churn(50000) end,
        fun() -> ping(Echo, 100000) end,
        fun() -> [_ = re:compile(["a", integer_to_list(N), "(b|c)*d"]) || N <- lists:seq(1, 5000)], ok end,
        fun() -> new_atomics(50000) end
    ],
    [ok = J() || J <- Jobs],
    lists:foreach(fun(J) ->
        Before = rss_kb(),
        ok = J(),
        true = rss_kb() - Before < 4096
    end, Jobs),
    exit(Echo, kill),
    ok.

%% --- 23. BIFs that reuse their arguments leave the values others hold alone ---
test_reuse_aliasing() ->
    L = lists:seq(id(1), 5),
    [5, 4, 3, 2, 1] = lists:reverse(L),
    [3, 2, 1, z] = lists:reverse([1, 2 | T = [id(3)]], [z]),
    {[3], [1, 2, 3, 4, 5]} = {T, L},
    Half = [0 | tl(L)],
    {[5, 4, 3, 2, 0], [2, 3, 4, 5]} = {lists:reverse(Half), tl(L)},
    M = #{k => id(1)},
    {#{k := 2}, #{k := 3, j := 1}, M1} = {maps:put(k, 2, M), maps:merge(M, #{k => 3, j => 1}), maps:remove(k, M)},
    {0, #{k := 1}, 1} = {map_size(M1), M, map_size(M)},
    Tup = {id(a), b},
    {{a, c}, {a, b}} = {setelement(2, Tup, c), Tup},
    {[1, 2, 3, 4, 5, 6], [1, 2, 3, 4, 5]} = {L ++ [6], L},
    %% What fails still gets the arguments it was called with.
    {'EXIT', {badarg, [{lists, reverse, [[1 | 2], []], _} | _]}} = (catch lists:reverse(id([1 | 2]), [])),
    {'EXIT', {{badkey, x}, [{maps, update, [x, 1, M], _} | _]}} = (catch maps:update(x, 1, M)),
    {'EXIT', {badarg, [{erlang, setelement, [3, Tup, c], _} | _]}} = (catch setelement(id(3), Tup, c)),
    ok.

%% --- 24. A try without a clause for it raises the same class again, also in the code of erlc ---
test_raise_class() ->
    File = "build/vm_test/kylix_raise.S",
    ok = file:write_file(File, [io_lib:format("~p.~n", [I]) || I <- [
        {module, kylix_raise}, {exports, [{t, 1}]}, {attributes, []}, {labels, 5},
        {function, t, 1, 2},
        {label, 1}, {func_info, {atom, kylix_raise}, {atom, t}, 1},
        {label, 2}, {allocate, 1, 1}, {'try', {y, 0}, {f, 3}}, {call_fun, 0}, {try_end, {y, 0}}, {deallocate, 1}, return,
        {label, 3}, {try_case, {y, 0}}, {test, is_eq_exact, {f, 4}, [{x, 1}, {atom, foo}]},
        {move, {atom, foo}, {x, 0}}, {deallocate, 1}, return,
        {label, 4}, {bif, raise, {f, 0}, [{x, 2}, {x, 1}], {x, 0}}]]),
    {ok, kylix_raise} = kylix_beam:compile_file(File, [{outdir, "build/vm_test"}]),
    foo = kylix_raise:t(fun() -> throw(foo) end),
    [begin
        F = fun() -> erlang:Class(bar) end,
        {Class, bar, [_ | _] = Trace} = try kylix_raise:t(F) catch C:R:Stack -> {C, R, Stack} end,
        true = lists:keymember(kylix_raise, 1, Trace)
    end || Class <- [throw, exit, error]],
    ok.

%% Terms with a million items or levels: nothing may use the stack of the system without limit.
test_huge_terms() ->
    N = 1000000,
    List = lists:seq(1, N),
    N = length(List),
    true = List =:= lists:seq(1, N),
    List = binary_to_term(term_to_binary(List)),
    [begin
        A = nest(N, F),
        true = A =:= nest(N, F),
        true = erlang:phash2(A) =:= erlang:phash2(nest(N, F)),
        self() ! A,
        receive A -> ok end
    end || F <- [fun(T) -> {T} end, fun(T) -> [T] end, fun(T) -> #{a => T} end]],
    true = is_function(nest(N, fun(T) -> fun() -> T end end)),
    ok.

%% The memory of a peak is used again, and it is never more than that of the pools.
test_memory_limit() ->
    Limit = case {os:getenv("KYLIX_TARGET"), os:getenv("KYLIX_POOLS")} of
        {false, false} -> 8;
        {false, Pools} -> list_to_integer(Pools) * 2;
        {Target, _} -> list_to_integer(string:trim(Target, trailing, "MB"))
    end * 1024 + 25000,
    [begin
        {Pid, Ref} = spawn_monitor(fun() -> L = [{I, integer_to_binary(I)} || I <- lists:seq(1, 1000000)], exit({peak, rss_kb(), length(L)}) end),
        receive {'DOWN', Ref, process, Pid, {peak, Peak, 1000000}} -> true = Peak < Limit end
    end || _ <- [1, 2, 3]],
    true = rss_kb() < Limit,
    ok.

%% Several times more data than memory, in a VM with 8 pools (16 MB): pages are compressed and go to
%% a file, and what comes back is the same. Also what the system reads and writes.
test_pools() ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Out = os:cmd("KYLIX_POOLS_REPORT=1 " ++ Erl ++ " -pools 8 -pa " ++ filename:dirname(code:which(?MODULE)) ++ " -noinput -run kylix_vm_test pools_child 2>&1"),
    {match, [Written]} = re:run(Out, "the same\\n(?s).* (\\d+) written", [{capture, all_but_first, list}]),
    true = list_to_integer(Written) > 0,
    %% Pages that change leave holes in the file, and what is still needed goes to another place in it.
    Small = os:cmd("KYLIX_POOLS_REPORT=1 " ++ Erl ++ " -target 2MB -pa " ++ filename:dirname(code:which(?MODULE)) ++ " -noinput -run kylix_vm_test file_child 2>&1"),
    {match, [Moved]} = re:run(Small, "the same\\n(?s).* (\\d+) moved", [{capture, all_but_first, list}]),
    true = list_to_integer(Moved) > 0,
    ok.

file_child() ->
    T = ets:new(t, []),
    Row = fun(I, V) -> {I, << <<(erlang:phash2({I, V, J})):32>> || J <- lists:seq(1, 200) >>} end,
    [ets:insert(T, Row(I, I rem 3)) || I <- lists:seq(1, 8000)],
    Last = maps:from_list([begin I = erlang:phash2({K, x}, 8000) + 1, ets:insert(T, Row(I, K)), {I, K} end || K <- lists:seq(1, 12000)]),
    true = lists:all(fun(I) -> ets:lookup(T, I) =:= [Row(I, maps:get(I, Last, I rem 3))] end, lists:seq(1, 8000)),
    io:format("the same~n"),
    halt().

%% Many atoms: each name has one, and it is found again after the table grows.
test_atoms() ->
    Names = [iolist_to_binary(["kylix atom ", integer_to_binary(I), lists:duplicate(I rem 230, $x)]) || I <- lists:seq(1, 6000)] ++ [<<(binary:copy(<<"é"/utf8>>, 255))/binary>>, <<>>],
    Atoms = [binary_to_atom(N) || N <- Names],
    Atoms = [binary_to_existing_atom(N) || N <- Names],
    Names = [atom_to_binary(A) || A <- Atoms],
    6002 = length(lists:usort(Atoms)),
    badarg = try binary_to_existing_atom(<<"kylix atom ", "0">>) catch error:E -> E end,
    ok.

%% A program in the background, asked for in the arguments or in ERL_FLAGS.
test_detached() ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    File = "/tmp/kylix_detached_" ++ os:getpid(),
    [begin
        "" = os:cmd(Env ++ Erl ++ Flag ++ " -eval 'lists:sum(lists:seq(1, 100000)), ok = file:write_file(\"" ++ File ++ "\", os:getpid()), halt().'"),
        wait_file(File, 50),
        ok = file:delete(File)
    end || {Env, Flag} <- [{"", " -detached"}, {"ERL_FLAGS=-detached ", ""}, {"", " -pools 8 -detached"}]],
    ok.

%% The number of pools comes from the memory that the VM may have, and it grows only as needed.
test_target() ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Run = fun(Env, Args) ->
        Out = os:cmd("unset KYLIX_TARGET KYLIX_POOLS; " ++ Env ++ " KYLIX_POOLS_REPORT=1 " ++ Erl ++ Args ++ " -pa " ++ filename:dirname(code:which(?MODULE)) ++ " -noinput -run kylix_vm_test target_child 2>&1"),
        {match, [Sum, Used, Now, Most, Times]} = re:run(Out, "sum (\\d+) used (\\d+)(?s).*pools: ([0-9.]+) of ([0-9.]+) MB, after growing (\\d+)", [{capture, all_but_first, list}]),
        "20000100000" = Sum,
        {list_to_integer(Used), list_to_float(Now), list_to_float(Most), list_to_integer(Times)}
    end,
    %% The default, and the same said in other ways. KYLIX_POOLS does not matter if there is a target.
    [begin {Used, Now8, 7.1, N} = Run(Env, Args), true = Used =< 8192, true = N > 0 andalso Now8 > 6.0 end
     || {Env, Args} <- [{"", ""}, {"KYLIX_TARGET=8", ""}, {"KYLIX_TARGET=8192kb KYLIX_POOLS=60", ""}, {"KYLIX_TARGET=1GB", " -target 8MB -pools 60"}]],
    %% With more than it needs, it stops before.
    {_, Now, 255.1, Times} = Run("", " -target 256MB"),
    true = Now < 100 andalso Times > 0,
    {_, 16.0, 16.0, 0} = Run("KYLIX_POOLS=8", ""),
    {_, 0.6, 0.6, 0} = Run("", " -target 1MB"),
    %% Programs started while the pages of their arguments come and go. It could wait for ever.
    ProgramsOut = os:cmd("timeout -s KILL 60 " ++ Erl ++ " -target 1MB -pa " ++ filename:dirname(code:which(?MODULE)) ++ " -noinput -run kylix_vm_test programs_child 2>&1"),
    {match, _} = re:run(ProgramsOut, "programs ok"),
    %% With a tiny 1MB target under paging pressure, the VM emits a one-time thrashing warning (#149).
    {match, _} = re:run(ProgramsOut, "swapping pages.*KYLIX_TARGET"),
    [{match, _} = re:run(os:cmd(Erl ++ " -target " ++ Bad ++ " -noinput -eval 'halt().' 2>&1"), "is a size as") || Bad <- ["x", "0", "8XB", "-8"]],
    ok.

target_child() ->
    Sum = lists:sum(maps:values(maps:from_list([{I, I} || I <- lists:seq(1, 200000)]))),
    %% The memory of the pools and of the rest, in KB.
    Pools = os:cmd("for f in /proc/" ++ os:getpid() ++ "/fd/*; do case $(readlink $f) in *memfd:kylix*) stat -L -c %b $f;; esac; done"),
    {ok, Status} = file:read_file("/proc/self/status"),
    {match, [Rest]} = re:run(Status, "RssAnon:\\s+(\\d+)", [{capture, all_but_first, list}]),
    io:format("sum ~p used ~p~n", [Sum, list_to_integer(string:trim(Pools)) div 2 + list_to_integer(Rest)]),
    halt().

programs_child() ->
    [begin
        N = lists:sum(maps:values(maps:from_list([{I, I + K} || I <- lists:seq(1, 3000)]))),
        [A, B] = [integer_to_list(X) || X <- [N, K]],
        true = A ++ "\n" ++ B ++ "\n" =:= os:cmd("echo " ++ A ++ "; echo " ++ B ++ " >&2")
    end || K <- lists:seq(1, 150)],
    io:format("programs ok~n"),
    halt().

wait_file(File, N) when N > 0 ->
    case file:read_file(File) of {ok, <<_, _/binary>>} -> ok; _ -> timer:sleep(100), wait_file(File, N - 1) end.

pools_child() ->
    %% New memory at each level of a deep recursion: the stack of the VM grows inside the pools too.
    [begin
        Deep = lists:foldl(fun(I, T) -> {erlang:make_tuple(Size, I), T, I} end, [], lists:seq(1, 2500)),
        true = Deep =:= binary_to_term(term_to_binary(Deep))
    end || Size <- [90, 300, 500, 1000, 1500]],
    Data = fun(I) ->
        {[{J, I * J, J * 1.5, integer_to_binary(I * J)} || J <- lists:seq(1, 3000)], maps:from_list([{J * I, [J, a, <<J:64, I:64>>]} || J <- lists:seq(1, 1500)]),
         << <<(erlang:phash2({I, J})):32>> || J <- lists:seq(1, 50000) >>}
    end,
    Loop = fun Loop(I, D) -> receive
        {check, P} -> D = Data(I), P ! {self(), ok}, Loop(I, D);
        {file, P, Name} -> B = element(3, D), ok = file:write_file(Name, [B, <<I:32>>, B]), {ok, <<B:200000/binary, I:32, B/binary>>} = file:read_file(Name), P ! {self(), ok}, Loop(I, D);
        stop -> ok
    end end,
    T = ets:new(t, []),
    Ps = [begin ets:insert(T, {I, Data(-I)}), spawn(fun() -> Loop(I, Data(I)) end) end || I <- lists:seq(1, 25)],
    Ask = fun(P, M) -> P ! M, receive {P, ok} -> ok end end,
    File = "/tmp/kylix_pools_" ++ os:getpid(),
    [begin
        [Ask(P, {check, self()}) || P <- Ps], [Ask(P, {file, self(), File}) || P <- Ps],
        true = lists:all(fun(I) -> ets:lookup(T, I) =:= [{I, Data(-I)}] end, lists:seq(1, 25)),
        "a b\n" = os:cmd("echo a b")
    end || _ <- [1, 2]],
    ok = file:delete(File),
    [P ! stop || P <- Ps], ets:delete(T),
    io:format("the same~n"),
    halt().

%% Parts at any bit of binaries around 64 bytes, where the way to keep them changes.
test_binary_parts() ->
    [begin
        Bytes = [(I * 37 + Size) rem 256 || I <- lists:seq(1, Size)],
        Bin = list_to_binary(Bytes),
        Bits = [B || <<B:1>> <= Bin],
        [begin
            <<_:From, Part:Len/bitstring, _/bitstring>> = Bin,
            Want = lists:sublist(Bits, From + 1, Len),
            Want = [B || <<B:1>> <= Part],
            Copy = << <<B:1>> || B <- Want >>,
            true = Copy =:= Part,
            true = erlang:phash2(Copy) =:= erlang:phash2(Part),
            Part = binary_to_term(term_to_binary(Part)),
            Len = bit_size(Part)
        end || From <- [0, 1, 7, 8, 13], Len <- [0, 1, 8, 9, 511, 512, 513, 520, Size * 8 - From], Len >= 0, From + Len =< Size * 8]
    end || Size <- [0, 1, 2, 63, 64, 65, 66, 130]],
    ok.

%% Random operations on tables of each type and on a list that does the same. Rows are packed as
%% bytes or are terms depending on their use, which the pauses change.
test_table_rows() ->
    %% The same key, but in the middle of the bytes of another binary.
    Text = binary:copy(<<"abcdefghij">>, 30),
    <<_:3, Same:300/binary, _/bitstring>> = <<5:3, Text/binary, 0:5>>,
    Bits = ets:new(bits, [set]),
    ets:insert(Bits, {Text, 1}),
    ets:insert(Bits, {Same, 2}),
    [{Text, 2}] = ets:tab2list(Bits),
    %% The order of keys that begin in the same way, as those of an index.
    Parts = [0, 1, 1.0, 1.5, 252, 253.0, 300, 16383.5, 16384, 1 bsl 30, 1 bsl 70, -1, -0.5, a, ab, [], "a", "ab", [1 | a], [1, 2.5], [1, 300], <<>>, <<"a">>, <<"a", 0>>, {1}, {1, 2}],
    Keys = Parts ++ [{A, B} || A <- Parts, B <- Parts] ++ [[A, B] || A <- Parts, B <- Parts],
    Sorted = ets:new(sorted, [ordered_set]),
    [ets:insert(Sorted, {K}) || K <- Keys],
    Order = [K || {K} <- ets:tab2list(Sorted)],
    true = Order == lists:usort(fun(A, B) -> A =< B end, Keys),
    [true = ets:member(Sorted, K) || K <- Keys],
    Exact = ets:new(exact, [set]),
    [ets:insert(Exact, {K}) || K <- Keys],
    true = lists:sort(ets:tab2list(Exact)) =:= lists:sort([{K} || K <- maps:keys(maps:from_keys(Keys, x))]),
    rand:seed(exsss, {1, 2, 3}),
    Tables = [{Type, Pos, ets:new(rows, [Type, {keypos, Pos}]), []} || Type <- [set, ordered_set, bag, duplicate_bag], Pos <- [1, 3]],
    lists:foldl(fun(N, Ts) ->
        timer:sleep(if N rem 4 =:= 0 -> 1100; true -> 0 end),
        New = [lists:foldl(fun(_, T) -> table_step(T) end, T, lists:seq(1, 250)) || T <- Ts],
        [same_rows(T) || T <- New],
        New
    end, Tables, lists:seq(1, 12)),
    [ets:delete(Tab) || {_, _, Tab, _} <- Tables],
    ok.

%% Random operations on lists and on tuples that do the same. Lists share parts of each other, and the
%% pauses let the VM give their blocks the exact size.
%% A function that calls itself from one place has one frame with a count.
test_counted_frames() ->
    L = lists:seq(1, 100000),
    [2, 3, 4 | _] = Up = deep(L, none, 0),
    100000 = length(Up),
    100001 = lists:last(Up),
    %% It fails with all the frames there, and in the middle, with a catch every 1000.
    {caught, bad_end} = try deep(L ++ bad, none, 0) catch throw:R -> {caught, R} end,
    Mid = deep(L, 50000, 1000),
    true = lists:sublist(Mid, 48999) =:= lists:seq(2, 49000),
    [stopped] = lists:nthtail(length(Mid) - 1, Mid),
    try deep([1, 2, 3 | x], none, 0) catch throw:bad_end:St ->
        [{?MODULE, deep, [x, none, 0], _}, {?MODULE, deep, 3, _}, {?MODULE, test_counted_frames, 0, _} | _] =
            [case T of {M, deep, 3, I} when I =:= [] -> {M, deep, [x, none, 0], I}; _ -> T end || T <- fix_top(St)]
    end,
    %% Two places, two sizes, other values on the stack
    [{1, [a]}, {2, [a]}, {3, [a]}, 0, {5, [a]}] = two([1, 2, 3, 40, 5], [a]),
    %% Others run in the meantime, and a process ends with the frames it has.
    Me = self(),
    Pids = [spawn_monitor(fun() -> Me ! {self(), lists:sum(deep(lists:seq(1, 20000 + N), none, 0))} end) || N <- lists:seq(1, 8)],
    [receive {P, Sum} -> N1 = 20000 + N, Sum = N1 * (N1 + 1) div 2 + N1 end || {N, {P, _}} <- lists:enumerate(Pids)],
    [receive {'DOWN', M, process, _, normal} -> ok end || {_, M} <- Pids],
    ok.

fix_top([{M, deep, 3, _} | T]) -> [{M, deep, [x, none, 0], []} | T];
fix_top(St) -> St.

deep([N | _], N, _) -> throw(stop);
deep([H | T], Stop, Each) when Each > 0, H rem Each =:= 0 ->
    try [H + 1 | deep(T, Stop, Each)] catch throw:stop -> [stopped] end;
deep([H | T], Stop, Each) -> [H + 1 | deep(T, Stop, Each)];
deep([], _, _) -> [];
deep(_, _, _) -> throw(bad_end).

two([H | T], X) when H < 10 -> [{H, X} | two(T, X)];
two([_ | T], X) -> Y = two(T, X), [0 | Y];
two([], _) -> [].

%% Values that change places, that live over calls, and tests done only once
test_registers() ->
    {c, a, b} = rotate(1, a, b, c),
    {b, c, a} = rotate(2, a, b, c),
    {a, b, c} = rotate(300, a, b, c),
    [one, two, three, four, five, other, pair, triple, tagged, other] =
        [kind(X) || X <- [1, 2, 3, 4, 5, 6, {x, 1}, {x, 1, 2}, {t, 1}, <<>>]],
    [zero, a1, a2, a3, a4, none, none] = [name(X) || X <- [0, a, b, c, d, e, "a"]],
    {'EXIT', {function_clause, [{?MODULE, only, [x, 2, [y]], _} | _]}} = catch only(id(x), 2, [y]),
    {ok, 7, [1, 2]} = kept(3, [1, 2]),
    {error, badarith, 3} = kept(x, 3),
    self() ! {skip, 1}, self() ! {take, 2},
    {2, here} = wait(here),
    {skip, 1} = receive M -> M end,
    ok.

rotate(0, A, B, C) -> {A, B, C};
rotate(N, A, B, C) -> rotate(N - 1, C, A, B).

kind(1) -> one;
kind({t, 1}) -> tagged;
kind({_, 1}) -> pair;
kind(2) -> two;
kind({_, _, 2}) -> triple;
kind(3) -> three;
kind(4) -> four;
kind({_, _}) -> pair;
kind(5) -> five;
kind(_) -> other.

name(0) -> zero;
name(a) -> a1;
name(b) -> a2;
name(c) -> a3;
name(d) -> a4;
name(_) -> none.

only(a, N, [_]) when N > 1 -> N.

kept(X, L) ->
    try id(X) + 1 of
        Y -> Z = id(L), {ok, Y + id(3), Z}
    catch
        error:E -> {error, E, L}
    end.

wait(X) -> receive {take, N} when N > 1 -> {N, id(X)} end.

test_list_pieces() ->
    rand:seed(exsss, {4, 5, 6}),
    lists:foldl(fun(N, Pool) ->
        timer:sleep(if N rem 10 =:= 0 -> 1100; true -> 0 end),
        New = lists:foldl(fun(_, P) -> P#{rand:uniform(24) => list_step(P)} end, Pool, lists:seq(1, 100)),
        [ok = same_list(L, T, 1) || _ := {L, T} <- New],
        New
    end, #{I => {[], {}} || I <- lists:seq(1, 24)}, lists:seq(1, 40)),
    list_garbage(400),
    Before = rss_kb(),
    list_garbage(400),
    true = rss_kb() - Before < 8000,
    ok.

%% Lists that share parts, all of them left behind.
list_garbage(0) -> ok;
list_garbage(N) ->
    L = [{I, integer_to_list(I), I / 3, [I | x]} || I <- lists:seq(1, 500)],
    [_, _ | D] = lists:sort(lists:reverse(L ++ [N])),
    E = D ++ L ++ D,
    F = lists:foldl(fun(X, Acc) -> put(shared, Acc), Acc ++ [X | "text"] end, tl(E), lists:sublist(E, 20)),
    put(shared, {hd(F), tl(F), lists:flatten([F, [F]])}),
    list_garbage(N - 1).

list_step(Pool) ->
    {L, T} = maps:get(rand:uniform(24), Pool),
    {M, U} = maps:get(rand:uniform(24), Pool),
    Size = tuple_size(T),
    case rand:uniform(8) of
        N when N =< 2 -> cons_some(rand:uniform(70), rand:uniform(3), L, T);
        3 -> tail_some(rand:uniform(Size + 1) - 1, L, T);
        4 when Size + tuple_size(U) < 600 -> {L ++ M, append_some(U, 1, T)};
        5 -> snoc_some(rand:uniform(40), rand:uniform(3), L, T);
        6 -> {lists:reverse(L), reverse_some(T, Size, {})};
        7 -> E = list_element(3), {tuple_to_list(T) ++ [E], erlang:append_element(T, E)};
        _ -> E = list_element(rand:uniform(3)), {[E], {E}}
    end.

list_element(1) -> rand:uniform(256) - 1;
list_element(2) -> 1000 + rand:uniform(1000);
list_element(3) ->
    N = rand:uniform(1000),
    element(rand:uniform(14), {N, -N, N / 7, N bsl 50, -(N bsl 52), N bsl 70, true, [], [N | tail], "texto", {N, [x]}, <<N:16>>, #{N => a}, fun() -> N end}).

cons_some(0, _, L, T) -> {L, T};
cons_some(N, Kind, L, T) -> E = list_element(if N rem 30 =:= 0 -> 3; true -> Kind end), cons_some(N - 1, Kind, [E | L], erlang:insert_element(1, T, E)).

snoc_some(0, _, L, T) -> {L, T};
snoc_some(N, Kind, L, T) -> E = list_element(Kind), snoc_some(N - 1, Kind, L ++ [E], erlang:append_element(T, E)).

tail_some(0, L, T) -> {L, T};
tail_some(N, [H | L], T) when H =:= element(1, T) -> tail_some(N - 1, L, erlang:delete_element(1, T)).

append_some(U, I, T) when I > tuple_size(U) -> T;
append_some(U, I, T) -> append_some(U, I + 1, erlang:append_element(T, element(I, U))).

reverse_some(_, 0, New) -> New;
reverse_some(T, I, New) -> reverse_some(T, I - 1, erlang:append_element(New, element(I, T))).

same_list([H | L], T, I) when H =:= element(I, T) -> same_list(L, T, I + 1);
same_list([], T, I) when I =:= tuple_size(T) + 1 -> ok.

%% The names in the head of a fun and in the pattern of a generator are new variables.
test_shadowed_names() ->
    [T, K, V, N, A, X] = [1, 2, 3, 4, 5, 6],
    7 = (fun(_, T) -> T end)(0, 7),
    [4, 5] = [lists:foldl(fun(E, T) -> T + E end, T, [1, 2]) || T <- [1, 2]],
    [[1, 5], [2, 5]] = [[T || T <- [T, 5]] || T <- [1, 2]],
    3 = ((fun(T) -> fun(T) -> T end end)(2))(3),
    11 = (fun({T, Y}) when T > 1 -> T + Y + X end)({2, 3}),
    0 = (fun G(T) when T > 0 -> G(T - 1); G(T) -> T end)(3),
    <<1, 2>> = << <<T>> || <<T>> <= <<1, 2>> >>,
    [{5, 6}] = [{K, V} || K := V <- #{5 => 6}],
    [{3, 5}, {4, 6}] = [{A, B} || A <- [3, 4] && B <- [5, 6]],
    [1, 2] = [X || <<X:N>> <= <<16#12>>],
    8 = (fun(#{K := V}) -> V end)(#{2 => 8}),
    {5, 9} = (fun(<<N:N, A:N, _/bits>>) -> {N, A} end)(<<5:4, 9:5, 0:7>>),
    8 = (fun(K, #{K := V}) -> V + K - K end)(1, #{2 => 8}),
    {same, other} = begin F = fun(E) -> case E of T -> same; _ -> other end end, {F(1), F(2)} end,
    [1, 2, 3, 4, 5, 6] = [T, K, V, N, A, X],
    ok.

table_key() ->
    N = rand:uniform(12),
    element(rand:uniform(14), {N, N * 1.0, -N, N * 1000000007, N bsl 70, -(N bsl 70), list_to_atom("k" ++ integer_to_list(N)), <<N>>, <<N:5>>,
        binary:copy(<<N>>, 60 + N), {N, a}, {}, [N, b], #{N => N}}).

table_value() ->
    N = rand:uniform(1000),
    element(rand:uniform(16), {N, -N, N / 7, true, [], "texto", [a, N | tail], lists:seq(N, N + 20), <<"abc">>, <<N:13>>, binary:copy(<<N>>, 50 * (N rem 9)),
        #{a => N, <<"b">> => [N]}, {N, {x, [y]}}, fun() -> N end, self(), lists:duplicate(6000, {N, "grande"})}).

table_row(1, K) -> {K, table_value(), table_value()};
table_row(3, K) -> {table_value(), table_value(), K, table_value()}.

table_equal(ordered_set, A, B) -> A == B;
table_equal(_, A, B) -> A =:= B.

table_step({Type, Pos, Tab, Rows}) ->
    K = table_key(),
    Here = [R || R <- Rows, table_equal(Type, element(Pos, R), K)],
    Rest = Rows -- Here,
    Set = Type =:= set orelse Type =:= ordered_set,
    New = case rand:uniform(12) of
        N when N =< 4 ->
            Row = table_row(Pos, K),
            true = ets:insert(Tab, Row),
            if Set -> [Row | Rest]; Type =:= bag -> case lists:member(Row, Rows) of true -> Rows; false -> Rows ++ [Row] end; true -> Rows ++ [Row] end;
        5 -> ets:delete(Tab, K), Rest;
        6 -> Here = ets:take(Tab, K), Rest;
        7 when Here =/= [] -> ets:delete_object(Tab, hd(Here)), [R || R <- Rows, R =/= hd(Here)];
        8 when Set, Here =/= [] ->
            V = table_value(),
            true = ets:update_element(Tab, K, {2, V}),
            [setelement(2, hd(Here), V) | Rest];
        9 when Here =/= [] ->
            Want = [element(2, R) || R <- Here],
            Want = case ets:lookup_element(Tab, K, 2) of V when Set -> [V]; Vs -> Vs end,
            Rows;
        10 ->
            Pattern = setelement(Pos, erlang:make_tuple(if Pos =:= 1 -> 3; true -> 4 end, '_'), K),
            true = lists:sort(ets:match_object(Tab, Pattern)) =:= lists:sort([R || R <- Rows, element(Pos, R) =:= K]),
            Any = setelement(2, erlang:make_tuple(if Pos =:= 1 -> 3; true -> 4 end, '_'), {'_', {x, '_'}}),
            true = lists:sort(ets:match_object(Tab, Any)) =:= lists:sort([R || R <- Rows, {_, {x, _}} <- [element(2, R)]]),
            Rows;
        _ ->
            Here = ets:lookup(Tab, K),
            Here = ets:lookup(Tab, K),
            true = ets:member(Tab, K) =:= (Here =/= []),
            Rows
    end,
    {Type, Pos, Tab, New}.

same_rows({Type, Pos, Tab, Rows}) ->
    true = ets:info(Tab, size) =:= length(Rows),
    All = ets:tab2list(Tab),
    true = lists:sort(All) =:= lists:sort(Rows),
    Keys = table_keys(Tab, ets:first(Tab)),
    true = Type =/= ordered_set orelse lists:sort(Keys) == [element(Pos, R) || R <- All].

table_keys(_, '$end_of_table') -> [];
table_keys(Tab, K) -> [K | table_keys(Tab, ets:next(Tab, K))].

nest(N, F) -> lists:foldl(fun(_, T) -> F(T) end, x, lists:seq(1, N)).

echo() -> receive {From, ping} -> From ! pong, echo() end.

ping(_, 0) -> ok;
ping(Echo, N) -> Echo ! {self(), ping}, receive pong -> ping(Echo, N - 1) end.

churn(0) -> ok;
churn(N) ->
    {Pid, Ref} = spawn_monitor(fun() -> ok end),
    receive {'DOWN', Ref, process, Pid, normal} -> churn(N - 1) end.

new_atomics(0) -> ok;
new_atomics(N) -> _ = atomics:new(100, []), new_atomics(N - 1).

rss_kb() ->
    {ok, Status} = file:read_file("/proc/self/status"),
    {match, [Kb]} = re:run(Status, "VmRSS:\\s+(\\d+)", [{capture, [1], list}]),
    list_to_integer(Kb).

%% What a socket still answers after the other side closed it (#94).
test_closed_socket() ->
    [begin
        _ = file:delete("build/vm_test/closed.sock"),
        {ok, L} = gen_tcp:listen(0, [{ifaddr, If}, {active, false}]),
        {ok, C} = case If of
            {local, _} -> gen_tcp:connect(If, 0, []);
            _ -> {ok, Port} = inet:port(L), gen_tcp:connect(If, Port, [])
        end,
        {ok, A} = gen_tcp:accept(L),
        {ok, _} = inet:peername(A),
        ok = gen_tcp:close(C),
        {error, closed} = gen_tcp:recv(A, 0, 5000),
        {error, enotconn} = inet:peername(A),
        {error, ebadf} = inet:sockname(A),
        {ok, [{active, false}, {packet, 0}]} = inet:getopts(A, [active, nodelay, recbuf, packet]),
        ok = gen_tcp:close(L)
    end || If <- [{127, 0, 0, 1}, {local, "build/vm_test/closed.sock"}]],
    ok.

%% With +Bi the interrupt of the terminal does nothing (#93).
test_ignore_break() ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    "alive" = os:cmd(Erl ++ " +Bi -noinput -eval '[os:cmd(\"kill -\" ++ S ++ \" \" ++ os:getpid()) || S <- [\"INT\", \"QUIT\", \"TSTP\"]], timer:sleep(100), io:put_chars(\"alive\"), halt().'"),
    ok.

%% The processors that this program may use, as nproc says, and not the schedulers of the VM (#97).
test_processors() ->
    Nproc = list_to_integer(string:trim(os:cmd("nproc"))),
    Nproc = erlang:system_info(logical_processors_available),
    true = erlang:system_info(logical_processors_online) >= Nproc,
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    "1" = os:cmd("taskset -c 0 " ++ Erl ++ " -noinput -eval 'io:write(erlang:system_info(logical_processors_available)), halt().'"),
    ok.

%% open_port({plan, Steps}, ...): the calls to the kernel that a new process makes before it is the program.
%% The numbers are the ones of x86-64.
test_plan() ->
    Strings = fun(L) -> {struct, [{at, B} || B <- L] ++ [<<0:64>>]} end,
    Exec = fun(File, Args) -> {syscall, 59, [File, Strings([File | Args]), Strings([<<"A=1">>, <<"B=x y">>])]} end,
    Sh = fun(Text) -> Exec(<<"/bin/sh">>, [<<"-c">>, Text]) end,
    Open = fun(Steps) -> apply(erlang, open_port, [{plan, Steps}, [binary, exit_status, stderr_to_stdout]]) end,
    Fails = fun(Steps) -> try Open(Steps) catch error:E -> E end end,
    %% Only what is given: no environment, and the port is the program itself or its child
    {3, <<"1 x y\n">>} = program_end(Open([Sh(<<"echo $A $B; exit 3">>)])),
    Forked = Open([fork, Sh(<<"echo $$ $PPID">>)]),
    {os_pid, Pid} = erlang:port_info(Forked, os_pid),
    Both = iolist_to_binary([integer_to_list(Pid), " ", os:getpid(), "\n"]),
    {0, Both} = program_end(Forked),
    {137, <<>>} = program_end(Open([fork, Sh(<<"kill -9 $$">>)])),
    %% A plan without a program, the result of a step, and a step that may fail
    {0, <<"hello\n">>} = program_end(Open([{syscall, 1, [1, <<"hello\n">>, 6]}])),
    {ok, Version} = file:read_file("/proc/version"),
    {0, Version} = program_end(Open([{'try', 80, [<<"/nothing">>]}, {syscall, 257, [-100, <<"/proc/version">>, 0, 0]},
                                     {syscall, 33, [{result, 2}, 0]}, Exec(<<"/bin/cat">>, [])])),
    {plan, 1, enoent} = Fails([{syscall, 80, [<<"/nothing">>]}, Sh(<<>>)]),
    {plan, 3, enoent} = Fails([fork, {'try', 80, [<<"/nothing">>]}, Exec(<<"/nothing">>, [])]),
    [badarg = Fails(Bad) || Bad <- [x, [x], [{syscall, a, []}], [{syscall, 1, [1, 2, 3, 4, 5, 6, 7]}], [{syscall, 1, [{struct, [x]}]}],
                                    [{syscall, 1, ["x"]}], [{syscall, 1, [<<1:1>>]}], [fork | x]]],
    badarg = try apply(erlang, open_port, [{plan, []}, [{env, []}]]) catch error:E -> E end,
    %% The ones that failed leave neither processes nor descriptors
    Descriptors = fun() -> {ok, L} = file:list_dir("/proc/self/fd"), length(L) end,
    Before = Descriptors(),
    _ = [{plan, 2, enoent} = Fails([fork, Exec(<<"/nothing">>, [])]) || _ <- lists:seq(1, 50)],
    Before = Descriptors(),
    {match, [Children]} = re:run(os:cmd("grep -l '^PPid:.*[^0-9]" ++ os:getpid() ++ "$' /proc/[0-9]*/status 2>/dev/null | wc -l"), "\\d+", [{capture, first, list}]),
    true = list_to_integer(Children) =< 1,
    %% The plan takes the place of the VM: the same process, input and output
    Other = fun(Steps) -> Text = lists:flatten(io_lib:format("io:format(\"~~s \", [os:getpid()]), open_port({plan, ~w}, [replace]).", [Steps])),
        open_port({spawn_executable, code:root_dir() ++ "/bin/erl"}, [{args, ["-noinput", "-eval", Text]}, binary, exit_status, stderr_to_stdout]) end,
    Next = Other([Sh(<<"read x; echo $$ $x">>)]), true = port_command(Next, "in\n"),
    {0, Same} = program_end(Next), [Me, Me, <<"in">>] = string:lexemes(Same, " \n"),
    {127, Told} = program_end(Other([{syscall, 80, [<<"/nothing">>]}])), {_, _} = binary:match(Told, <<"step 1: No such file">>),
    ok.

program_end(P) -> program_end(P, []).
program_end(P, Out) ->
    receive
        {P, {data, D}} -> program_end(P, [Out, D]);
        {P, {exit_status, N}} -> {N, iolist_to_binary(Out)}
    after 10000 -> {timeout, Out}
    end.

%% To wait for the end of a program is no work: the VM sleeps. And each program has its own session.
%% Measure sleep wakeups in a fresh VM so swap pages and iou-wrk threads left by memory_limit/pools do not pollute the count (#140).
test_quiet_program() ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Dir = filename:dirname(code:which(?MODULE)),
    "quiet ok\n" = os:cmd(Erl ++ " -pa " ++ Dir ++ " -noinput -run kylix_vm_test quiet_child 2>&1"),
    Session = fun(Pid) -> {ok, B} = file:read_file("/proc/" ++ Pid ++ "/stat"), lists:nth(4, string:lexemes(lists:last(binary:split(B, <<") ">>)), " ")) end,
    Q = open_port({spawn, "sleep 5"}, []),
    {os_pid, Other} = erlang:port_info(Q, os_pid),
    Own = integer_to_binary(Other),
    Own = Session(integer_to_list(Other)),
    true = Own =/= Session("self"),
    true = port_close(Q),
    ok.

quiet_child() ->
    Turns = fun() ->
        maps:from_list([begin
            Tid = filename:basename(filename:dirname(F)),
            {ok, Status} = file:read_file(F),
            {match, [N]} = re:run(Status, "\nvoluntary_ctxt_switches:\\s+(\\d+)", [{capture, all_but_first, list}]),
            Name = case re:run(Status, "^Name:\\s+(\\S+)", [{capture, all_but_first, binary}]) of
                {match, [B]} -> B;
                nomatch -> <<"?">>
            end,
            {Tid, {Name, list_to_integer(N)}}
        end || F <- filelib:wildcard("/proc/self/task/*/status")])
    end,
    P = open_port({spawn, "sh -c 'sleep 1; exit 4'"}, [exit_status, binary]),
    timer:sleep(100),
    Before = Turns(),
    timer:sleep(600),
    After = Turns(),
    Deltas = [{Name, Tid, N - element(2, maps:get(Tid, Before, {Name, N}))} || {Tid, {Name, N}} <- maps:to_list(After)],
    Woke = lists:sum([D || {_, _, D} <- Deltas]),
    case Woke < 30 of
        true -> ok;
        false -> error({quiet_program_woke, Woke, lists:filter(fun({_, _, D}) -> D > 0 end, Deltas)})
    end,
    {4, <<>>} = program_end(P),
    io:put_chars("quiet ok\n"),
    halt().

%% open_port({fd,In,Out}, ...): all that is written gets to a slow reader, also what is in the queue
%% when the VM halts, and the writer waits for it. Input ends with eof, or closes the port.
test_descriptors() ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]) ++ " -pa " ++ filename:dirname(code:which(?MODULE)) ++ " -noinput -run kylix_vm_test descriptor_child",
    %% The child echoes its input, writes 5 MB, and halts with a part in the queue.
    "5000003 waited" = string:trim(os:cmd("printf abc | " ++ Erl ++ " 2>build/vm_test/descriptors | (sleep 0.5; wc -c) | tr -d '\\n '; cat build/vm_test/descriptors")),
    %% Whoever read is gone: the port exits with epipe.
    "epipe" = string:trim(os:cmd("printf abc | " ++ Erl ++ " 2>build/vm_test/descriptors | head -c 10 >/dev/null; cat build/vm_test/descriptors")),
    [{'EXIT', {badarg, _}} = (catch open_port(Bad, [out])) || Bad <- [{fd, 0, 999}, {fd, 0}, {fd, a, 1}]],
    ok.

descriptor_child() ->
    process_flag(trap_exit, true),
    Say = fun(Text) -> E = open_port({fd, 0, 2}, [out]), port_command(E, Text) end,
    In = open_port({fd, 0, 1}, [in, out, binary, eof]),
    (fun Echo() -> receive {In, {data, D}} -> port_command(In, D), Echo(); {In, eof} -> ok end end)(),
    T = erlang:monotonic_time(millisecond),
    Sent = try [port_command(In, binary:copy(<<"x">>, 50000)) || _ <- lists:seq(1, 100)], true catch error:badarg -> false end,
    receive {'EXIT', In, Why} -> Say(atom_to_list(Why))
    after 0 -> true = Sent, Say(case erlang:monotonic_time(millisecond) - T > 100 of true -> " waited"; false -> " did not wait" end) end,
    halt().

%% A process may have a module of its own for the functions that do not exist.
%% The version before the current one: who runs it, its funs, and its memory when it is purged.
test_old_code() ->
    Load = fun(V) -> {ok, M, B} = compile:forms(old_forms(V), []), code:load_binary(M, "kylix_old.beam", B) end,
    Call = fun(F, Args) -> try apply(F, Args) catch error:{badfun, F} -> badfun; error:E -> E end end,
    {module, M} = Load(1),
    {false, true, false} = {erlang:check_old_code(M), code:soft_purge(M), code:purge(M)},
    F = M:f(5), {1, 5, "text"} = F(),
    P = spawn(M, wait, []), erlang:yield(),
    {module, M} = Load(2),
    {true, true, false, {1, 5, "text"}, 2} = {erlang:check_old_code(M), erlang:check_process_code(P, M), erlang:check_process_code(self(), M), F(), element(1, (M:f(5))())},
    async = erlang:check_process_code(P, M, [{async, here}]), receive {check_process_code, here, true} -> ok end,
    {false, true, true} = {code:soft_purge(M), erlang:check_old_code(M), is_process_alive(P)},
    %% The third one ends the process and the funs of the first.
    {module, M} = Load(3),
    {true, false, badfun, 3} = {erlang:check_old_code(M), is_process_alive(P), Call(F, []), element(1, (M:f(5))())},
    {_, Ref} = spawn_monitor(F), receive {'DOWN', Ref, _, _, {{badfun, F}, _}} -> ok end,
    {{type, local}, {env, [5]}, F} = {erlang:fun_info(F, type), erlang:fun_info(F, env), binary_to_term(term_to_binary(F))},
    false = code:purge(M),
    {module, M} = Load(1),
    {{1, 5, "text"}, true} = {F(), M:f(5) =:= F},
    {false, false} = {code:delete(M), code:purge(M)},
    {true, false, true, undef} = {code:delete(M), code:is_loaded(M), erlang:check_old_code(M), Call(fun M:wait/0, [])},
    {1, 5, "text"} = F(),
    false = code:purge(M),
    {undef, false} = {Call(F, []), erlang:check_old_code(M)},
    badarg = try erlang:purge_module(M) catch error:E -> E end,
    %% Many versions take the memory of one.
    Many = list_to_tuple([begin {ok, _, B} = compile:forms(old_forms(V), []), B end || V <- lists:seq(1, 10)]),
    Before = erlang:memory(code),
    [begin {module, M} = code:load_binary(M, "kylix_old.beam", element(I rem 10 + 1, Many)), {_, I, _} = (M:f(I))() end || I <- lists:seq(1, 1000)],
    true = erlang:memory(code) - Before < 100000,
    ok.

old_forms(V) ->
    [{attribute, 1, module, kylix_old}, {attribute, 1, export, [{f, 1}, {wait, 0}]},
     {function, 1, f, 1, [{clause, 1, [{var, 1, 'X'}], [], [{'fun', 1, {clauses, [{clause, 1, [], [], [{tuple, 1, [{integer, 1, V}, {var, 1, 'X'}, {string, 1, "text"}]}]}]}}]}]},
     {function, 1, wait, 0, [{clause, 1, [], [], [{'receive', 1, [{clause, 1, [{atom, 1, stop}], [], [{atom, 1, ok}]}]}, {atom, 1, done}]}]}].

test_error_handler() ->
    Parent = self(),
    spawn_link(fun() ->
        process_flag(error_handler, ?MODULE),
        M = no_such_module_here,
        Parent ! {got, M:f(1, 2)}
    end),
    {no_such_module_here, f, [1, 2]} = receive {got, X} -> X after 5000 -> timeout end,
    {'EXIT', {undef, _}} = (catch no_such_module_here:f(1, 2)),
    ok.

undefined_function(M, F, As) -> {M, F, As}.

%% A raw file closes when nothing has it any more. The official Erlang waits for the end of the process.
test_raw_files() ->
    Me = self(),
    Count = fun() -> {ok, L} = file:list_dir("/proc/self/fd"), length(L) end,
    Open = fun(Modes) -> {ok, F} = file:open("/etc/hostname", [read, raw, binary | Modes]), F end,
    None = Count(),
    %% None of them is closed by the program.
    Read = fun(_) -> F = Open([read_ahead]), {ok, <<_>>} = file:read(F, 1) end,
    lists:foreach(Read, lists:seq(1, 3000)),
    None = Count(),
    %% In a state: the file of before closes when another takes its place.
    Keep = fun Keep(_, 0) -> Count() - None; Keep(#{log := Old}, N) -> {ok, _} = file:read(Old, 1), Keep(#{log => Open([])}, N - 1) end,
    0 = Keep(#{log => Open([])}, 5),
    %% Another process that has it does not keep it open after the one that opened it ends.
    {Owner, Watch} = spawn_monitor(fun() -> Me ! {file, Open([])}, receive stop -> ok end end),
    F = receive {file, F0} -> F0 end,
    1 = Count() - None,
    Owner ! stop,
    receive {'DOWN', Watch, _, _, _} -> ok end,
    timer:sleep(50),
    None = Count(),
    {error, not_on_controlling_process} = try file:read(F, 1) catch error:Why -> {error, Why} end,
    %% Closed only once
    G = Open([]),
    ok = file:close(G),
    {error, einval} = file:close(G),
    None = Count(),
    ok.

%% The last user of a binary makes it longer in its place. Whoever else has it sees no change.
test_binary_growth() ->
    A = binary:copy(<<"0123456789">>, 20),
    B = <<A/binary, "b">>,
    C = <<B/binary, "c">>,
    D = <<B/binary, "d">>,
    {<<"9bc">>, <<"9bd">>, <<"9b">>} = {binary:part(C, 199, 3), binary:part(D, 199, 3), binary:part(B, 199, 2)},
    {201, 202, 202} = {byte_size(B), byte_size(C), byte_size(D)},
    Grown = grow_each(<<A/binary, "x">>, lists:seq(0, 255), []),
    [true = P =:= <<A/binary, "x", (list_to_binary(lists:seq(0, N)))/binary>> || {N, P} <- Grown],
    %% Twice in the same one, as a size, and with bits that are not bytes.
    402 = byte_size(twice(<<A/binary, "y">>)),
    <<201:16>> = binary:part(with_size(<<A/binary, "y">>), 201, 2),
    1611 = bit_size(with_bits(<<A/binary, "y">>)),
    %% When it fails nothing was taken.
    {badarg, 201} = kept_wrong(<<A/binary, "y">>),
    Sent = <<A/binary, "z">>,
    P = self(),
    spawn_link(fun() -> P ! {grown, <<Sent/binary, "1">>} end),
    2 = receive {grown, G} -> byte_size(<<Sent/binary, "23">>) + 1 - byte_size(G) end,
    <<"z23">> = binary:part(<<Sent/binary, "23">>, 200, 3),
    ok.

grow_each(_, [], Out) -> Out;
grow_each(B, [N | Ns], Out) when N rem 16 =:= 0 -> New = <<B/binary, N>>, grow_each(New, Ns, [{N, New} | Out]);
grow_each(B, [N | Ns], Out) -> grow_each(<<B/binary, N>>, Ns, Out).
twice(B) -> <<B/binary, B/binary>>.
with_size(B) -> <<B/binary, (byte_size(B)):16>>.
with_bits(B) -> <<B/binary, 5:3>>.
kept_wrong(B) -> try wrong(B, 1, x) catch error:E -> {E, byte_size(B)} end.
wrong(B, N, X) -> <<B/binary, N, X>>.

%% A call to a fun remembers the last function that it called.
test_fun_targets() ->
    N = 3,
    Fs = [fun(X) -> X + 1 end, fun(X) -> X * N end, fun erlang:abs/1, fun ?MODULE:twice_of/1, fun(X) -> twice_of(X) - N end],
    [[-1, -6, 2, -4, -7], [6, 15, 5, 10, 7], [-1, -6, 2, -4, -7]] = [[call_one(F, V) || F <- Fs] || V <- [-2, 5, -2]],
    {'EXIT', {{badarity, _}, _}} = catch call_one(fun(_, _) -> ok end, 1),
    {'EXIT', {{badfun, 1}, _}} = catch call_one(1, 1),
    %% The funs of a module go on with the version that made them.
    [F1, F2] = [begin load_version(V), kylix_vm_test_version:made() end || V <- [1, 2]],
    [[{1, a}, {2, a}], [{2, b}, {1, b}]] = [[call_one(F, T) || F <- Order] || {T, Order} <- [{a, [F1, F2]}, {b, [F2, F1]}]],
    true = code:soft_purge(kylix_vm_test_version) orelse is_function(F1),
    ok.

%% The same results without machine code, with it, and with it in all that a process does at the end of a turn.
test_machine_code() ->
    Erl = filename:join([code:root_dir(), "bin", "erl"]),
    Run = fun(Jit) -> os:cmd("KYLIX_JIT=" ++ Jit ++ " " ++ Erl ++ " -pa " ++ filename:dirname(code:which(?MODULE)) ++ " -noinput -run kylix_vm_test machine_code_child 2>&1") end,
    [Off, On, All, Log] = [Run(Jit) || Jit <- ["0", "1", "all", "log"]],
    {"done" ++ _, On, All} = {Off, Off, Off},
    match = re:run(Log, "jit: kylix_vm_test:mc_loop/2 \\d+ bytes", [{capture, none}]),
    nomatch = re:run(Off ++ On, "jit:", [{capture, none}]),
    ok.

machine_code_child() ->
    Text = binary:copy(<<"key = value; ">>, 3000),
    %% An integer that grows out of the machine word, floats, atoms, tuples, lists of bytes and of terms, and binaries.
    R = [mc_loop(200000, 0), mc_power(3000, 7), mc_power(3000, 1.0e-3), mc_states(100000, a), mc_scan(Text, 0, []), mc_utf(Text, <<>>),
        mc_swap(50000, {1, two, [3]}), mc_split(lists:seq(1, 60000), [], []), mc_funs(50000, [fun(X) -> X + 1 end, fun erlang:abs/1, fun(X) -> {X} end], 0),
        mc_try(30000, 0), mc_deep(100000), mc_maps(30000, #{}), mc_words(60000, []), mc_frames(20000, {a, b, c, d}), mc_order(40000, [])],
    Me = self(),
    Echo = spawn_link(fun F() -> receive {N, P} -> P ! {N, self()}, F(); stop -> Me ! stopped end end),
    [receive {N, Echo} when N rem 2 =:= 0 -> ok; {N, _} -> ok end || N <- lists:seq(1, 20000), _ <- [Echo ! {N, Me}]],
    Echo ! stop,
    receive stopped -> ok end,
    io:format("done ~w ~w~n", [erlang:phash2(R), [erlang:phash2(X) || X <- R]]),
    halt().

%% Comparisons as values, with the constant on each side.
mc_order(0, A) -> lists:usort(A);
mc_order(N, A) ->
    X = N rem 5, Y = N rem 3,
    mc_order(N - 1, [{X, Y, X > 2, X >= 2, X < 2, X =< 2, 2 > X, 2 >= X, X =:= 2, X =/= 2, X > Y, X >= Y, X < Y, X =< Y} | case N rem 50 of 0 -> lists:usort(A); _ -> A end]).
mc_loop(0, A) -> A;
mc_loop(N, A) -> mc_loop(N - 1, (A bxor N) * 3 band 16#ffffffffffffff).
mc_power(0, A) -> A;
mc_power(N, A) when is_float(A), abs(A) > 1.0e300 -> mc_power(N - 1, 1.5);
mc_power(N, A) -> mc_power(N - 1, A * 3 - 1).
mc_states(0, S) -> S;
mc_states(N, S) -> mc_states(N - 1, case S of a -> b; b when N rem 7 =:= 0 -> a; b -> c; c -> {d, N}; {d, M} when M > N -> [N]; [_] -> a end).
mc_scan(<<" = ", R/binary>>, N, A) -> mc_scan(R, N + 1, [N | A]);
mc_scan(<<X:16, $;, R/bits>>, N, A) when X band 1 =:= 1 -> mc_scan(R, N + X, [X, A]);
mc_scan(<<X:3, Y:5, R/bits>>, N, A) -> mc_scan(R, N + X * Y, A);
mc_scan(<<>>, N, A) -> {N, A}.
mc_utf(<<C/utf8, R/binary>>, A) -> mc_utf(R, <<A/binary, (C + 300)/utf8>>);
mc_utf(<<>>, A) -> {byte_size(A), A}.
mc_swap(0, T) -> T;
mc_swap(N, {A, B, C}) when N rem 3 =:= 0 -> mc_swap(N - 1, {B, C, A});
mc_swap(N, T) -> mc_swap(N - 1, setelement(N rem 3 + 1, T, {N, element(2, T) =:= two})).
mc_split([H | T], A, B) when H rem 5 < 2 -> mc_split(T, [H | A], B);
mc_split([H | T], A, B) -> mc_split(T, A, [H * 1000000007 * 1000000007 | B]);
mc_split([], A, B) -> {lists:reverse(A), lists:sum(B), length(B)}.
mc_funs(0, _, A) -> A;
mc_funs(N, [F | Fs], A) -> R = F(N - 25000), mc_funs(N - 1, Fs ++ [F], case R of {X} -> A - X; X -> A + X end).
mc_try(0, A) -> A;
mc_try(N, A) -> mc_try(N - 1, try mc_fail(N) of X -> A + X catch throw:{t, X} -> A - X; error:badarith -> A + 1; _:{badmatch, X} -> A bxor X end).
mc_fail(N) -> case N rem 4 of 0 -> throw({t, N}); 1 -> 1 / (N - N); 2 -> 0 = N; 3 -> N end.
mc_deep(0) -> 0;
mc_deep(N) -> 1 + mc_deep(N - 1).
mc_maps(0, M) -> lists:sort(maps:to_list(M));
mc_maps(N, M) -> K = N rem 50, mc_maps(N - 1, case M of #{K := {A, B}} -> M#{K := {A + N, [N | tl(B ++ [x])]}}; #{} -> M#{K => {N, [N, y, z]}} end).
mc_words(0, A) -> [length(A) | lists:sublist(A, 50)];
mc_words(N, A) -> mc_words(N - 1, [list_to_atom([$a + N rem 26]), N * 1.5, <<N:16>> | if N rem 1000 =:= 0 -> []; true -> A end]).
mc_frames(0, T) -> T;
mc_frames(N, T) -> X = mc_one(N, T), Y = mc_one(N + 1, X), Z = erlang:max(X, Y), mc_frames(N - 1, setelement(1, Z, [N | X =:= Y])).
mc_one(N, {_, B, C, D}) when N band 1 =:= 0 -> {B, C, D, N};
mc_one(N, T) -> list_to_tuple(lists:reverse(tuple_to_list(T)) -- [N]).

twice_of(X) -> 2 * X.
call_one(F, X) -> R = F(X), true = is_function(F), R.
load_version(V) ->
    Forms = [begin {ok, T, _} = erl_scan:string(S), {ok, F} = erl_parse:parse_form(T), F end || S <-
        ["-module(kylix_vm_test_version).", "-export([made/0]).", "made() -> fun(X) -> {" ++ integer_to_list(V) ++ ", X} end."]],
    {ok, M, Beam} = compile:forms(Forms),
    {module, M} = code:load_binary(M, "made", Beam).

test_erts_debug_map_size() ->
    %% 0 and 32 match OTP 29 flatmap exact word counts; 33, 1000, 100000 work without crashing;
    %% shared map {M, M} counts M once (size({M, M}) == size(M) + 3).
    3 = erts_debug:size(#{}),
    6 = erts_debug:size({#{}, #{}}),
    M32 = maps:from_list([{I, I} || I <- lists:seq(1, 32)]),
    68 = erts_debug:size(M32),
    71 = erts_debug:size({M32, M32}),
    lists:foreach(fun(N) ->
        M = maps:from_list([{I, I} || I <- lists:seq(1, N)]),
        S = erts_debug:size(M),
        true = is_integer(S) andalso S > N * 2,
        Pair = erts_debug:size({M, M}),
        true = Pair =:= S + 3,
        Flat = erts_debug:flat_size(M),
        true = Flat =:= S
    end, [33, 1000, 100000]),
    M33 = maps:from_list([{I, I} || I <- lists:seq(1, 33)]),
    33 = length(erts_internal:map_hashmap_children(M33)),
    ok.
