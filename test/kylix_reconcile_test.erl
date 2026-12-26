%% The reconciliation of lib/. Runs on Kylix and on the official Erlang.
-module(kylix_reconcile_test).
-behaviour(kylix_reconcile).
-export([run/0]).
-export([init/1, keys/1, event/2, reconcile/2]).

-define(R, kylix_reconcile).

%% The world of the tests: a table, and a function for the turn of a key.
init(#{stop := Why}) -> {stop, Why};
init(Ctx) -> {ok, Ctx}.
keys(#{keys := Keys}) -> Keys();
keys(_) -> [].
event({changed, Key}, _) -> [Key];
event({changed_all, Keys}, _) -> Keys;
event(_, _) -> [].
reconcile(Key, #{turn := Turn}) -> Turn(Key).

run() ->
    Tests = [fun joins/0, fun one_at_a_time/0, fun again_when_changed/0, fun workers/0, fun backoff/0,
             fun failing_alone/0, fun event_ends_the_wait/0, fun self_event/0, fun again/0, fun again_replaced/0,
             fun crashes/0, fun start_and_resync/0, fun settle/0, fun idle/0, fun stop/0, fun converges/0],
    process_flag(trap_exit, true),
    lists:foreach(fun(T) ->
        {name, Name} = erlang:fun_info(T, name),
        try T() catch C:W:St -> io:format("~s FAILED ~p~n", [Name, {C, W, St}]), halt(1) end,
        receive {'EXIT', _, Bad} when Bad =/= normal, Bad =/= shutdown -> io:format("~s left ~p~n", [Name, Bad]), halt(1)
        after 0 -> ok end
    end, Tests),
    io:format("reconcile: ~b tests passed~n", [length(Tests)]),
    halt(0).

with(Ctx, Options, F) ->
    {ok, P} = ?R:start_link(?MODULE, Ctx, maps:merge(#{delay => 5, on_error => fun(_, _, _) -> ok end}, Options)),
    try F(P) after gen_server:stop(P) end.

told() -> receive {told, X} -> [X | told()] after 0 -> [] end.
tell() -> Me = self(), fun(X) -> Me ! {told, X}, ok end.
now_ms() -> erlang:monotonic_time(millisecond).

%% Many events of a key before the turn are one turn.
joins() ->
    with(#{turn => tell()}, #{delay => 30}, fun(P) ->
        _ = [P ! {changed, K} || _ <- lists:seq(1, 100), K <- [a, b]],
        ok = ?R:settle(P),
        [a, b] = told(),
        #{turns := 2, queued := 0, running := 0} = ?R:info(P)
    end).

%% The same key never has two turns together, whatever arrives.
one_at_a_time() ->
    T = ets:new(t, [public]),
    ets:insert(T, [{inside, 0}, {most, 0}]),
    Turn = fun(_) ->
        N = ets:update_counter(T, inside, 1),
        N > 1 andalso ets:insert(T, {most, N}),
        timer:sleep(5),
        ets:update_counter(T, inside, -1),
        ok
    end,
    with(#{turn => Turn}, #{workers => 8, delay => 0}, fun(P) ->
        _ = [begin P ! {changed, k}, timer:sleep(1) end || _ <- lists:seq(1, 50)],
        ok = ?R:settle(P),
        [{most, 0}] = ets:lookup(T, most)
    end).

%% A change during the turn gives exactly one more, that sees it.
again_when_changed() ->
    T = ets:new(t, [public]),
    ets:insert(T, {v, 1}),
    Tell = tell(),
    Turn = fun(_) -> [{v, V}] = ets:lookup(T, v), Tell(V), timer:sleep(40), ok end,
    with(#{turn => Turn}, #{delay => 0}, fun(P) ->
        P ! {changed, k}, timer:sleep(15),
        ets:insert(T, {v, 2}),
        _ = [P ! {changed, k} || _ <- lists:seq(1, 10)],
        ok = ?R:settle(P),
        [1, 2] = told()
    end).

%% Different keys run together, up to the limit.
workers() ->
    T = ets:new(t, [public]),
    ets:insert(T, [{inside, 0}, {most, 0}]),
    Turn = fun(_) ->
        N = ets:update_counter(T, inside, 1),
        ets:select_replace(T, [{{most, '$1'}, [{'<', '$1', N}], [{{most, N}}]}]),
        timer:sleep(20),
        ets:update_counter(T, inside, -1),
        ok
    end,
    with(#{turn => Turn}, #{workers => 3}, fun(P) ->
        P ! {changed_all, lists:seq(1, 12)},
        ok = ?R:settle(P),
        [{most, 3}] = ets:lookup(T, most),
        #{turns := 12} = ?R:info(P)
    end).

%% 40, 80, 80: it doubles up to the most, and starts again after a success.
backoff() ->
    T = ets:new(t, [public]),
    ets:insert(T, {n, 0}),
    Me = self(),
    Turn = fun(_) ->
        N = ets:update_counter(T, n, 1),
        Me ! {told, {N, now_ms()}},
        case N of 4 -> ok; _ -> {error, not_yet} end
    end,
    Tell = fun(k, not_yet, N) -> Me ! {failure, N} end,
    with(#{turn => Turn}, #{min_backoff => 40, max_backoff => 80, on_error => Tell}, fun(P) ->
        P ! {changed, k},
        timer:sleep(400),
        [{1, A}, {2, B}, {3, C}, {4, D}] = told(),
        true = B - A >= 39, true = C - B >= 79, true = D - C >= 79,
        #{failing := 0, sleeping := 0} = ?R:info(P),
        P ! {changed, k},
        timer:sleep(20),
        #{failing := 1, sleeping := 1} = ?R:info(P),
        [1, 2, 3, 1] = [receive {failure, N} -> N after 0 -> none end || _ <- [1, 2, 3, 4]]
    end),
    _ = told().

%% One that always fails does not hold the others.
failing_alone() ->
    Tell = tell(),
    Turn = fun(bad) -> error(always); (K) -> Tell(K) end,
    with(#{turn => Turn}, #{workers => 1}, fun(P) ->
        P ! {changed_all, [bad, a, bad, b]},
        ok = ?R:settle(P),
        [a, b] = told()
    end).

%% Someone corrected it: no need to wait for the end of the backoff.
event_ends_the_wait() ->
    T = ets:new(t, [public]),
    Turn = fun(_) -> case ets:member(T, fixed) of true -> ok; false -> {error, broken} end end,
    with(#{turn => Turn}, #{min_backoff => 60000, max_backoff => 60000}, fun(P) ->
        P ! {changed, k},
        ok = ?R:settle(P),
        #{failing := 1} = ?R:info(P),
        ets:insert(T, {fixed, true}),
        P ! {changed, k},
        ok = ?R:settle(P),
        #{failing := 0, sleeping := 0} = ?R:info(P)
    end).

%% A turn that changes its own key and then fails still waits.
self_event() ->
    Name = reconcile_self,
    Turn = fun(K) -> Name ! {changed, K}, {error, after_writing} end,
    {ok, P} = ?R:start_link({local, Name}, ?MODULE, #{turn => Turn},
                            #{delay => 0, min_backoff => 50, max_backoff => 50, on_error => fun(_, _, _) -> ok end}),
    P ! {changed, k},
    timer:sleep(220),
    #{turns := N} = ?R:info(P),
    true = N >= 2 andalso N =< 5,
    gen_server:stop(P).

again() ->
    Tell = tell(),
    with(#{turn => fun(K) -> Tell(K), {again, 30} end}, #{}, fun(P) ->
        ?R:add(P, k),
        timer:sleep(200),
        N = length(told()),
        true = N >= 3 andalso N =< 7
    end),
    _ = told().

%% An event before the time takes the place of the old timer, and does not add one.
again_replaced() ->
    Tell = tell(),
    with(#{turn => fun(K) -> Tell(K), {again, 60} end}, #{delay => 0}, fun(P) ->
        _ = [begin ?R:add(P, k), ok = ?R:settle(P) end || _ <- lists:seq(1, 5)],
        #{sleeping := 1} = ?R:info(P),
        5 = length(told()),
        timer:sleep(90),
        1 = length(told())
    end),
    _ = told().

%% Every way to end badly is a failure of the key, and not of the server.
crashes() ->
    Me = self(),
    Turn = fun(error) -> error(e); (throw) -> throw(t); (exit) -> exit(x); (killed) -> exit(self(), kill), receive never -> ok end;
              (normal) -> exit(normal); (value) -> what end,
    with(#{turn => Turn}, #{min_backoff => 60000, max_backoff => 60000, on_error => fun(K, W, 1) -> Me ! {told, {K, W}}, error(x) end}, fun(P) ->
        P ! {changed_all, [error, throw, exit, killed, normal, value]},
        ok = ?R:settle(P),
        [{error, {error, e, [_ | _]}}, {exit, {exit, x, _}}, {killed, killed}, {normal, {exit, normal, _}},
         {throw, {throw, t, _}}, {value, {bad_return_value, what}}] = lists:sort(told()),
        #{failing := 6} = ?R:info(P)
    end).

start_and_resync() ->
    Tell = tell(),
    T = ets:new(t, [public]),
    ets:insert(T, [{a}, {b}]),
    Keys = fun() -> lists:sort([K || {K} <- ets:tab2list(T)]) end,
    with(#{turn => Tell, keys => Keys}, #{}, fun(P) ->
        ok = ?R:settle(P),
        [a, b] = told(),
        ets:insert(T, {c}),
        ok = ?R:resync(P),
        ok = ?R:settle(P),
        [a, b, c] = lists:sort(told())
    end),
    with(#{turn => Tell, keys => Keys}, #{resync => 50}, fun(P) ->
        ok = ?R:resync(P), ok = ?R:resync(P),
        timer:sleep(180),
        #{turns := N} = ?R:info(P),
        true = N >= 6 andalso N =< 15
    end),
    _ = told().

%% It waits for what the turns cause, too.
settle() ->
    Tell = tell(),
    Name = reconcile_chain,
    Turn = fun(0) -> Tell(0); (N) -> timer:sleep(5), Tell(N), Name ! {changed, N - 1}, ok end,
    {ok, P} = ?R:start_link({local, Name}, ?MODULE, #{turn => Turn}, #{}),
    P ! {changed, 5},
    ok = ?R:settle(Name),
    [5, 4, 3, 2, 1, 0] = told(),
    ok = ?R:settle(Name, 10),
    gen_server:stop(P).

%% With nothing to do there is no timer and no work.
idle() ->
    with(#{turn => tell()}, #{}, fun(P) ->
        P ! {changed, k}, P ! nothing_of_mine, P ! {'DOWN', make_ref(), process, self(), x},
        ok = ?R:settle(P),
        [k] = told(),
        {reductions, R} = process_info(P, reductions),
        timer:sleep(100),
        {reductions, R1} = process_info(P, reductions),
        true = R1 - R < 100
    end).

stop() -> {error, no_reason} = ?R:start_link(?MODULE, #{stop => no_reason}, #{}), receive {'EXIT', _, no_reason} -> ok after 0 -> ok end.

%% A thousand keys, random changes and failures: at the end the copy is equal to what was wanted.
converges() ->
    Want = ets:new(want, [public]), Have = ets:new(have, [public]),
    Turn = fun(K) ->
        rand:uniform(10) =:= 1 andalso error(unlucky),
        case ets:lookup(Want, K) of
            [{K, V}] -> ets:insert(Have, {K, V});
            [] -> ets:delete(Have, K)
        end,
        ok
    end,
    with(#{turn => Turn}, #{min_backoff => 1, max_backoff => 10, delay => 1}, fun(P) ->
        _ = [begin
            K = rand:uniform(1000),
            case rand:uniform(4) of 1 -> ets:delete(Want, K); _ -> ets:insert(Want, {K, I}) end,
            P ! {changed, K}
        end || I <- lists:seq(1, 20000)],
        done(P, 200),
        Same = lists:sort(ets:tab2list(Want)),
        Same = lists:sort(ets:tab2list(Have))
    end).

done(P, N) when N > 0 ->
    ok = ?R:settle(P, 30000),
    case ?R:info(P) of
        #{failing := 0, queued := 0, running := 0} -> ok;
        _ -> timer:sleep(5), done(P, N - 1)
    end.
