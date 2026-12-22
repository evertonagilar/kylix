-module(kylix_vm_test).
-export([main/1, run/0, ring_node/2,
         init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2,
         sup_init/1, worker_start/1]).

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
        {ets_pdict_etf_md5, fun test_ets_etf_md5/0},
        {links_monitors_timers, fun test_links_monitors_timers/0},
        {gen_server_otp, fun test_gen_server_otp/0},
        {supervisor_otp, fun test_supervisor_otp/0},
        {mnesia_matchspec, fun test_mnesia_matchspec/0},
        {gen_tcp_loopback, fun test_gen_tcp_loopback/0},
        {regex_crypto_base64, fun test_regex_crypto_base64/0},
        {format_term_json, fun test_format_term_json/0}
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
