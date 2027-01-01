%% kylix_stream. Runs on Kylix and on the official Erlang, but for what follows a file, that only Kylix has.
-module(kylix_stream_test).
-behaviour(kylix_stream).
-export([run/0]).
-export([open/1, pull/1, message/2, close/1]).

-spec run() -> no_return().
run() ->
    {module, _} = code:ensure_loaded(kylix_stream),
    Dir = ~f"/tmp/kylix_stream.{{os:getpid()}}",
    ok = file:make_dir(Dir),
    ok = file:set_cwd(Dir),
    Tests = [{"steps", fun steps/0}, {"lines", fun lines/0}, {"only what was asked for", fun demand/0}, {"next", fun next/0}, {"the option ahead", fun ahead/0},
             {"a file larger than the memory", fun large/0}, {"time: buffer, debounce, throttle, every", fun times/0},
             {"timeout", fun timeouts/0}, {"failures", fun failures/0}, {"tcp, and a slow reader", fun tcp/0},
             {"a program, and a slow reader", fun program/0}, {"inbox, and what is lost", fun inbox/0}, {"merge", fun merge/0},
             {"retry", fun retry/0}, {"share", fun share/0}, {"a source of another module", fun own/0},
             {"the end of who started it", fun owner/0}, {"stop", fun stopped/0}, {"follow a file", fun follow/0}],
    Bad = [Name || {Name, F} <- Tests, not one(Name, F)],
    _ = file:set_cwd("/"),
    ok = file:del_dir_r(Dir),
    io:format("stream: ~p of ~p passed~n", [length(Tests) - length(Bad), length(Tests)]),
    halt(length(Bad)).

%% After each one no process, port or message is left.
-spec one(charlist(), fun(() -> ok | boolean() | integer() | {error, tuple()})) -> boolean().
one(Name, F) ->
    {_, M} = spawn_monitor(fun() ->
        Before = {processes(), erlang:ports()},
        ok = F(),
        true = until(fun() -> {processes() -- element(1, Before), erlang:ports() -- element(2, Before)} === {[], []} end),
        {messages, []} = process_info(self(), messages)
    end),
    receive {'DOWN', M, _, _, Why} -> Why === normal orelse begin io:format("  FAILED ~s: ~P~n", [Name, Why, 25]), false end
    after 60000 -> io:format("  FAILED ~s: too long~n", [Name]), false end.

-spec until(fun(() -> boolean())) -> boolean().
until(F) -> until(F, 100).
-spec until(fun(() -> boolean()), non_neg_integer()) -> boolean().
until(F, N) -> F() orelse (N > 0 andalso begin timer:sleep(20), until(F, N - 1) end).

%% While the first item is not done, only the asked ones are made.
-spec ahead() -> ok.
ahead() ->
    Made = counters:new(1, []),
    Source = {unfold, fun(20) -> done; (N) -> counters:add(Made, 1, 1), {N, N + 1} end, 0},
    {ok, {3, 190}} = kylix_stream:fold([Source], fun(N, {none, Sum}) -> timer:sleep(50), {counters:get(Made, 1), Sum + N}; (N, {M, Sum}) -> {M, Sum + N} end, {none, 0}, #{ahead => 3}),
    ok = kylix_stream:each([Source], fun(_) -> ok end, #{ahead => 1}).

-spec all(kylix_stream:pipeline()) -> {ok, [kylix_stream:item()]} | {error, atom() | tuple()}.
all(P) -> kylix_stream:to_list(P).
-spec items(reference()) -> none | [kylix_stream:item()].
items(Ref) -> receive {stream, Ref, L} -> L after 100 -> none end.
-spec ended(reference()) -> none | atom() | tuple().
ended(Ref) -> receive {'DOWN', Ref, _, _, Why} -> Why after 2000 -> none end.
-spec numbers() -> kylix_stream:source().
numbers() -> {unfold, fun(N) -> {N, N + 1} end, 1}.

-spec steps() -> ok.
steps() ->
    L = lists:seq(1, 200),
    {ok, L} = all([{list, L}]),
    {ok, []} = all([{list, []}, lines]),
    {ok, [4, 8, 12]} = all([numbers(), {map, fun(X) -> X * 2 end}, {filter, fun(X) -> X rem 4 === 0 end}, {take, 3}]),
    {ok, [1, a, 2, a]} = all([{list, [1, 2]}, {expand, fun(X) -> [X, a] end}]),
    {ok, [1, 3, 6]} = all([{list, [1, 2, 3]}, {scan, fun(X, A) -> X + A end, 0}]),
    {ok, [198, 199, 200]} = all([{list, L}, {drop, 197}]),
    {ok, []} = all([{list, [1]}, {drop, 5}]),
    {ok, []} = all([numbers(), {take, 0}]),
    {ok, [[1, 2], [3, 4], [5]]} = all([{list, [1, 2, 3, 4, 5]}, {buffer, 2}]),
    %% The end of a take goes through the steps after it
    {ok, [[1, 2], [3]]} = all([numbers(), {take, 3}, {buffer, 2}]),
    {ok, 5050} = kylix_stream:fold([numbers(), {take, 100}], fun(X, A) -> X + A end, 0),
    ok = kylix_stream:each([{list, L}], fun(X) -> true = is_integer(X) end).

-spec lines() -> ok.
lines() ->
    T = fun(Pieces) -> {ok, R} = all([{list, Pieces}, lines]), R end,
    ["a", "", "bcd", "e"] = T(["a\n\nb", "c", "d\ne"]),
    ["a"] = T(["a\n"]),
    [""] = T(["\n"]),
    ["ab", "c"] = T(["a", "", "b\n", "c\n"]),
    [] = T(["", ""]),
    {error, {long_line, 3}} = all([{list, ["abc\nabcd"]}, {lines, 3}]),
    {error, {long_line, 3}} = all([{list, ["ab", "cd"]}, {lines, 3}]),
    %% Records with their size first
    Records = fun Records(<<N, R:N/binary, Rest/binary>>) -> {L, Left} = Records(Rest), {[R | L], Left}; Records(Left) -> {[], Left} end,
    S = fun(Pieces) -> {ok, R} = all([{list, Pieces}, {split, Records}]), R end,
    ["ab", "c"] = S([<<2>>, "a", <<"b", 1, "c">>]),
    ["ab", {rest, <<3, "c">>}] = S([<<2, "ab", 3>>, "c"]),
    ok.

-spec demand() -> ok.
demand() ->
    Me = self(),
    {_, Ref} = S = kylix_stream:start([{unfold, fun(N) -> Me ! {made, N}, {N, N + 1} end, 1}]),
    none = items(Ref),
    ok = kylix_stream:ask(S, 2),
    [1] = items(Ref),
    [2] = items(Ref),
    none = items(Ref),
    %% One piece has 3 lines: the third waits here
    {_, R2} = S2 = kylix_stream:start([{list, ["a\nb\nc\n"]}, lines]),
    kylix_stream:ask(S2, 2),
    ["a", "b"] = items(R2),
    none = items(R2),
    kylix_stream:ask(S2, 5),
    ["c"] = items(R2),
    normal = ended(R2),
    kylix_stream:stop(S),
    2 = made(0),
    ok.
-spec made(non_neg_integer()) -> non_neg_integer().
made(N) -> receive {made, _} -> made(N + 1) after 0 -> N end.

-spec next() -> ok.
next() ->
    S = kylix_stream:start([{list, [a, b]}]),
    {ok, a} = kylix_stream:next(S),
    {ok, b} = kylix_stream:next(S),
    done = kylix_stream:next(S),
    {error, enoent} = kylix_stream:next(kylix_stream:start([{file, "none"}])),
    ok.

-spec large() -> ok | {error, atom()}.
large() ->
    Line = "some text of a line that is not very long\n",
    ok = file:write_file("large", [binary:copy(Line, 50000) || _ <- lists:seq(1, 20)]),
    {ok, 1000000} = kylix_stream:fold([{file, "large"}, lines], fun(L, N) -> 41 = byte_size(L), N + 1 end, 0),
    {ok, [First]} = all([{file, "large"}, lines, {take, 1}]),
    41 = byte_size(First),
    file:delete("large").

-spec times() -> ok.
times() ->
    {ok, [1, 2, 3]} = all([{every, 10}, {take, 3}]),
    {ok, [[1, 2] | _]} = all([{every, 40}, {take, 3}, {buffer, 100, 60}]),
    %% Three together, a pause, and one more
    Say = fun() -> P = self(), spawn(fun() -> [begin P ! {x, X}, timer:sleep(T) end || {X, T} <- [{1, 5}, {2, 5}, {3, 150}, {4, 0}]], P ! the_end end) end,
    In = {inbox, Say, fun({x, X}) -> {ok, X}; (the_end) -> done end},
    {ok, [3, 4]} = all([In, {debounce, 60}]),
    {ok, [1, 4]} = all([In, {throttle, 60}]),
    ok.

-spec timeouts() -> ok.
timeouts() ->
    {error, timeout} = all([{inbox, fun() -> ok end, fun(_) -> ignore end}, {timeout, 50}]),
    {ok, [1, 2]} = all([{every, 30}, {take, 2}, {timeout, 500}]),
    %% A function that waits inside: for ever, and less than the limit each time
    {error, timeout} = all([{unfold, fun(N) -> receive never -> {N, N} end end, 1}, {timeout, 50}]),
    {ok, [1, 2, 3]} = all([{unfold, fun(4) -> done; (N) -> timer:sleep(40), {N, N + 1} end, 1}, {timeout, 100}]),
    %% While nobody asks, time does not count
    {_, R} = S = kylix_stream:start([{every, 10}, {timeout, 50}]),
    timer:sleep(120),
    kylix_stream:ask(S, 1),
    [1] = items(R),
    kylix_stream:stop(S).

-spec failures() -> ok.
failures() ->
    {error, enoent} = all([{file, "none"}]),
    {error, {function_clause, _}} = all([{list, [1, 2]}, {map, fun(2) -> 2 end}]),
    {error, {{nocatch, no}, _}} = all([{unfold, fun(_) -> throw(no) end, 1}]),
    {error, bye} = all([{list, [1]}, {filter, fun(_) -> exit(bye) end}]),
    %% One of the function of fold/3 is of who called, and the stream is closed
    {badmatch, 1} = try kylix_stream:fold([{?MODULE, {1, self()}}], fun(X, _) -> 2 = X end, 0) catch error:E -> E end,
    receive closed -> ok after 0 -> error(open) end,
    {error, {unknown_step, no}} = apply(kylix_stream, to_list, [[{list, [1]}, no]]),
    {error, {unknown_source, 1}} = apply(kylix_stream, to_list, [[1]]),
    %% What came before the failure of the source is not lost
    {_, R} = S = kylix_stream:start([{unfold, fun(3) -> error(three); (N) -> {N, N + 1} end, 1}]),
    kylix_stream:ask(S, 9),
    [[1], [2]] = [items(R), items(R)],
    {three, _} = ended(R),
    ok.

-spec tcp() -> ok.
tcp() ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    Total = 30000000,
    Me = self(),
    Server = fun(Data) -> spawn(fun() -> {ok, C} = gen_tcp:accept(L), R = lists:foldl(fun(D, ok) -> gen_tcp:send(C, D) end, ok, Data), Me ! {sent, R}, gen_tcp:close(C) end) end,
    Server(lists:duplicate(300, binary:copy("0123456789", Total div 3000))),
    {ok, C} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    {Pid, R} = S = kylix_stream:start([{tcp, C}]),
    kylix_stream:ask(S, 1),
    [First] = items(R),
    %% Nobody asks for more: the other side waits, and nothing piles up here
    none = receive {sent, _} -> sent after 300 -> none end,
    {message_queue_len, 0} = process_info(Pid, message_queue_len),
    Total = rest(S, byte_size(First)),
    receive {sent, ok} -> ok end,
    Server(["a\nb\n"]),
    {ok, ["a", "b"]} = all([{tcp, {127, 0, 0, 1}, Port}, lines]),
    receive {sent, ok} -> ok end,
    ok = gen_tcp:close(L),
    {error, econnrefused} = all([{tcp, {127, 0, 0, 1}, Port}]),
    ok.
-spec rest(kylix_stream:stream(), non_neg_integer()) -> non_neg_integer().
rest(S, N) -> case kylix_stream:next(S) of {ok, D} -> rest(S, N + byte_size(D)); done -> N end.

-spec program() -> ok.
program() ->
    Sh = fun(Text) -> {program, "/bin/sh", ["-c", Text]} end,
    {ok, ["a", "b"]} = all([Sh("echo a; echo b"), lines]),
    {error, {exit_status, 3}} = all([Sh("echo a; exit 3")]),
    {error, enoent} = all([{program, "/none", []}]),
    {_, R} = S = kylix_stream:start([Sh("head -c 50000000 /dev/zero")]),
    kylix_stream:ask(S, 1),
    [First] = items(R),
    timer:sleep(300),
    50000000 = rest(S, byte_size(First)),
    %% One that never ends is told that nobody reads
    {ok, ["y", "y"]} = all([Sh("yes"), lines, {take, 2}]),
    ok.

-spec inbox() -> ok.
inbox() ->
    Me = self(),
    In = {inbox, fun() -> Me ! {is, self()} end, fun({x, X}) -> {ok, X}; (_) -> ignore end},
    Lose = fun(Policy) ->
        {_, R} = S = kylix_stream:start([In, {queue, 3, Policy}]),
        Pid = receive {is, P} -> P end,
        Pid ! other,
        [Pid ! {x, N} || N <- lists:seq(1, 10)],
        timer:sleep(50),
        kylix_stream:ask(S, 100),
        Got = items(R),
        {Got, S, R}
    end,
    {[{lost, 7}, 8, 9, 10], S1, _} = Lose(drop_old),
    kylix_stream:stop(S1),
    {[1, 2, 3, {lost, 7}], S2, _} = Lose(drop_new),
    kylix_stream:stop(S2),
    {[1, 2, 3], _, R3} = Lose(fail),
    {overflow, 3} = ended(R3),
    ok.

-spec merge() -> ok.
merge() ->
    {ok, L} = all([{merge, [[{list, lists:seq(1, 300)}], [{list, lists:seq(301, 600)}], [{list, []}]]}]),
    true = lists:sort(L) === lists:seq(1, 600),
    %% Each one keeps its order
    true = [X || X <- L, X =< 300] === lists:seq(1, 300),
    {ok, []} = all([{merge, []}]),
    {ok, [_, _, _]} = all([{merge, [[numbers()], [{every, 5}]]}, {take, 3}]),
    {error, enoent} = all([{merge, [[{every, 1000}], [{file, "none"}]]}]),
    ok.

-spec retry() -> ok.
retry() ->
    N = counters:new(1, []),
    Fails = fun(Times) -> {unfold, fun(I) ->
        case I of
            0 -> counters:add(N, 1, 1), counters:get(N, 1) =< Times ? exit(broken) : {start, 1};
            3 -> done;
            _ -> {I, I + 1}
        end end, 0} end,
    {ok, [start, 1, 2]} = all([{retry, 2, 5, [Fails(2)]}]),
    3 = counters:get(N, 1),
    counters:put(N, 1, 0),
    {error, broken} = all([{retry, 2, 5, [Fails(100)]}]),
    3 = counters:get(N, 1),
    ok.

-spec share() -> ok.
share() ->
    P = kylix_stream:share([{list, lists:seq(1, 1000)}]),
    [_, _] = Both = [kylix_stream:start([{shared, P}]) || _ <- [1, 2]],
    timer:sleep(50),
    [A, B] = Both,
    %% The slow one holds the other, a little ahead
    kylix_stream:ask(A, 1000),
    [] = collect(A, []),
    kylix_stream:ask(B, 1),
    First = collect(A, []),
    true = length(First) >= 1 andalso length(First) < 300,
    kylix_stream:ask(B, 1000),
    AllB = collect(B, []),
    AllA = First ++ collect(A, []),
    AllA = lists:seq(1, 1000),
    AllB = lists:seq(1, 1000),
    %% Who does not ask for more does not know that it ended
    kylix_stream:ask(A, 1),
    [normal = ended(R) || {_, R} <- Both],
    %% One that leaves does not hold the others
    Q = kylix_stream:share([numbers()]),
    C = kylix_stream:start([{shared, Q}]),
    timer:sleep(20),
    {ok, _} = kylix_stream:next(C),
    D = kylix_stream:start([{shared, Q}]),
    kylix_stream:stop(D),
    [{ok, _} = kylix_stream:next(C) || _ <- lists:seq(1, 500)],
    kylix_stream:stop(C),
    kylix_stream:unshare(Q).
-spec collect(kylix_stream:stream(), [kylix_stream:item()]) -> [kylix_stream:item()].
collect({_, R} = S, Acc) -> receive {stream, R, L} -> L ++ collect(S, Acc) after 200 -> Acc end.

%% A source of its own: counts down, and tells when it is closed
-spec own() -> ok.
own() ->
    {ok, [3, 2, 1]} = all([{?MODULE, {3, self()}}]),
    receive closed -> ok end,
    {ok, [3]} = all([{?MODULE, {3, self()}}, {take, 1}]),
    receive closed -> ok end,
    {error, bad} = all([{?MODULE, bad}]),
    ok.
-spec open(bad | {non_neg_integer(), pid()}) -> {ok, {non_neg_integer(), pid()}} | {error, bad}.
open(bad) -> {error, bad};
open(State) -> {ok, State}.
-spec pull({non_neg_integer(), pid()}) -> done | {wait, {non_neg_integer(), pid()}} | {items, [non_neg_integer()], {non_neg_integer(), pid()}}.
pull({0, _}) -> done;
pull({N, _} = S) when N rem 2 === 0 -> self() ! go, {wait, S};
pull({N, To}) -> {items, [N], {N - 1, To}}.
-spec message(atom() | tuple(), {non_neg_integer(), pid()}) -> {items, [non_neg_integer()], {non_neg_integer(), pid()}} | ignore.
message(go, {N, To}) -> {items, [N], {N - 1, To}};
message(_, _) -> ignore.
-spec close({non_neg_integer(), pid()}) -> closed.
close({_, To}) -> To ! closed.

-spec owner() -> ok.
owner() ->
    Me = self(),
    {P, M} = spawn_monitor(fun() ->
        {S, _} = kylix_stream:start([{merge, [[{?MODULE, {1000, Me}}], [{program, "/bin/sleep", ["100"]}]]}]),
        Me ! {is, S},
        receive never -> ok end
    end),
    Stream = receive {is, S} -> S end,
    true = is_process_alive(Stream),
    exit(P, kill),
    receive {'DOWN', M, _, _, _} -> ok end,
    receive closed -> ok after 2000 -> error(open) end,
    true = until(fun() -> not is_process_alive(Stream) end),
    ok.

-spec stopped() -> ok.
stopped() ->
    {_, _} = S = kylix_stream:start([{?MODULE, {1001, self()}}]),
    kylix_stream:ask(S, 1),
    timer:sleep(20),
    ok = kylix_stream:stop(S),
    receive closed -> ok after 0 -> error(open) end,
    ok = kylix_stream:stop(S).

-spec follow() -> ok.
follow() ->
    case events() of
        true ->
            ok = file:write_file("log", "one\n"),
            {_, R} = S = kylix_stream:start([{follow, "log"}, lines]),
            kylix_stream:ask(S, 100),
            ["one"] = items(R),
            none = items(R),
            ok = file:write_file("log", "two\nthr", [append]),
            ["two"] = items(R),
            ok = file:write_file("log", "ee\n", [append]),
            ["three"] = items(R),
            ok = file:delete("log"),
            normal = ended(R),
            stop_events();
        _ -> ok
    end.
-spec events() -> boolean().
events() -> try port_close(apply(erlang, open_port, [{events, inotify}, [binary]])) catch _:_ -> false end.
-spec stop_events() -> ok.
stop_events() -> gen_server:stop(kylix_events).
