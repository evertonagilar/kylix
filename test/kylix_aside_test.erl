%% What is slow stops only the process that asked for it. Runs on any Erlang: make test-aside.
-module(kylix_aside_test).
-export([run/0]).

run() ->
    Dir = "/tmp/kylix_aside_" ++ os:getpid(),
    ok = file:make_dir(Dir),
    ok = file:set_cwd(Dir),
    Tests = [{"others run while one waits for a pipe", fun pipe/0},
             {"others run while a key is made", fun key/0},
             {"others run while the disk writes", fun sync/0},
             {"others run during a long hash", fun hash/0},
             {"a message does not end the wait", fun message/0},
             {"one that waits may be killed", fun killed/0},
             {"its answer may be an error", fun errors/0},
             {"a file read by parts, by many", fun many/0},
             {"a pipe read by parts", fun parts/0},
             {"the same bytes, small and big", fun same/0},
             {"twenty pipes at the same time", fun twenty/0},
             {"others run while a binary is copied, split and searched", fun binaries/0},
             {"others run while a table is filled, read and emptied", fun tables/0},
             {"a table that another one uses in the middle", fun table_shared/0},
             {"others run while terms become bytes and back", fun terms/0},
             {"others run during a long search with re", fun regex/0},
             {"others run while zlib works", fun compressed/0},
             {"many long functions at the same time", fun together/0},
             {"a long function of one that is killed", fun killed_long/0},
             {"a long function is the last thing", fun last/0},
             {"a long function that fails", fun long_errors/0},
             {"very deep terms", fun deep/0}],
    Bad = [Name || {Name, F} <- Tests, not one(Name, F)],
    _ = file:set_cwd("/"),
    ok = file:del_dir_r(Dir),
    io:format("aside: ~p of ~p passed~n", [length(Tests) - length(Bad), length(Tests)]),
    halt(length(Bad)).

one(Name, F) ->
    {_, M} = spawn_monitor(F),
    receive
        {'DOWN', M, _, _, normal} -> io:format("  ok ~s~n", [Name]), true;
        {'DOWN', M, _, _, Why} -> io:format("  FAILED ~s: ~p~n", [Name, Why]), false
    after 30000 -> io:format("  FAILED ~s: too long~n", [Name]), false
    end.

%% How long the longest pause of another process was, in ms, while F runs.
pause(F) ->
    Me = self(),
    P = spawn_link(fun() -> tick(Me, erlang:monotonic_time(microsecond), 0) end),
    timer:sleep(20),
    R = F(),
    P ! stop,
    {R, receive {longest, N} -> N div 1000 end}.

tick(Me, Last, Longest) ->
    receive stop -> Me ! {longest, max(Longest, erlang:monotonic_time(microsecond) - Last)}
    after 1 ->
        Now = erlang:monotonic_time(microsecond),
        tick(Me, Now, max(Longest, Now - Last))
    end.

fifo(Name) -> [] = os:cmd("mkfifo " ++ Name), Name.
open(Name) -> {ok, F} = file:open(Name, [read, raw, binary]), F.
later(Ms, F) -> spawn_link(fun() -> timer:sleep(Ms), F() end).
%% With a shell, the writing is not of this VM.
write_later(S, What, Name) -> spawn_link(fun() -> os:cmd("sleep " ++ S ++ "; printf " ++ What ++ " > " ++ Name) end).

%% The library gives 20 KB at a time to the native code: many of these in a turn are long.
hash() ->
    {ok, _} = application:ensure_all_started(crypto),
    B = binary:copy(<<1>>, 50000000),
    {<<_:32/binary>>, Ms} = pause(fun() -> crypto:hash(sha256, B) end),
    true = Ms < 60,
    {_, Ms2} = pause(fun() -> [B = iolist_to_binary(B) || _ <- lists:seq(1, 100)] end),
    true = Ms2 < 100.

pipe() ->
    write_later("0.4", "hello", fifo("a")),
    {{ok, <<"hello">>}, Ms} = pause(fun() -> F = open("a"), R = file:read(F, 100), ok = file:close(F), R end),
    true = Ms < 100,
    write_later("0.4", "whole", "a"),
    {{ok, <<"whole">>}, Ms2} = pause(fun() -> file:read_file("a") end),
    true = Ms2 < 100.

key() ->
    {{_, Private}, Ms} = pause(fun() -> crypto:generate_key(rsa, {3072, 65537}) end),
    true = length(Private) >= 3,
    true = Ms < 100,
    {Hash, Ms2} = pause(fun() -> crypto:pbkdf2_hmac(sha256, <<"password">>, <<"salt">>, 3000000, 20) end),
    20 = byte_size(Hash),
    true = Ms2 < 100,
    <<16#120fb6cffcf8b32c43e7225256c4f837a86548c9:160>> = crypto:pbkdf2_hmac(sha256, <<"password">>, <<"salt">>, 1, 20).

sync() ->
    {ok, F} = file:open("s", [write, raw, binary]),
    {_, Ms} = pause(fun() -> [begin ok = file:write(F, <<I:32>>), ok = file:datasync(F), ok = file:sync(F) end || I <- lists:seq(1, 50)] end),
    true = Ms < 100,
    ok = file:close(F),
    {ok, All} = file:read_file("s"),
    All = <<<<I:32>> || I <- lists:seq(1, 50)>>.

message() ->
    Name = fifo("m"),
    Me = self(),
    [later(T, fun() -> Me ! T end) || T <- [50, 100, 150]],
    write_later("0.3", "x", Name),
    F = open(Name),
    {messages, [50, 100, 150]} = process_info(self(), messages),
    {ok, <<"x">>} = file:read(F, 1),
    %% In the order they came, also with a choice.
    receive 100 -> ok end,
    receive X -> 50 = X end.

killed() ->
    Name = fifo("k"),
    Ps = [spawn_monitor(fun() -> open(Name), exit(opened) end) || _ <- [1, 2, 3]],
    timer:sleep(100),
    [exit(P, kill) || {P, _} <- Ps],
    [receive {'DOWN', M, _, _, killed} -> ok after 1000 -> exit(alive) end || {_, M} <- Ps],
    %% The threads that wait end here.
    [] = os:cmd("printf x > k"),
    Big = binary:copy(<<"0123456789">>, 3000000),
    P = spawn(fun() -> file:write_file("big", Big) end),
    timer:sleep(1),
    exit(P, kill),
    {_, M} = spawn_monitor(fun() -> crypto:generate_key(rsa, {4096, 65537}) end),
    timer:sleep(10),
    demonitor(M, [flush]),
    ok.

errors() ->
    {error, enoent} = file:open("none/none", [read, raw]),
    {error, enoent} = file:read_file("none"),
    {error, eisdir} = file:read_file("."),
    {ok, W} = file:open("w", [write, raw]),
    {error, ebadf} = file:read(W, 10),
    ok = file:close(W),
    {error, einval} = file:sync(W),
    ok = try crypto:generate_key(rsa, {4096, 4}) of _ -> made catch error:{error, _, _} -> ok end,
    {ok, F} = file:open("/dev/full", [write, raw]),
    {error, enospc} = file:write(F, <<"x">>),
    {error, enospc} = file:write(F, binary:copy(<<"x">>, 3000000)),
    ok = file:close(F).

many() ->
    Data = rand:bytes(3000000),
    ok = file:write_file("d", Data),
    F = open("d"),
    <<Data:3000000/binary>> = iolist_to_binary(blocks(F, 70001)),
    eof = file:read(F, 10),
    Me = self(),
    [spawn_link(fun() -> G = open("d"), Me ! {done, iolist_to_binary(blocks(G, 1000 * I))} end) || I <- lists:seq(1, 20)],
    [receive {done, Data} -> ok end || _ <- lists:seq(1, 20)],
    {ok, [<<_:100/binary>>, eof]} = file:pread(F, [{100, 100}, {3000000, 1}]),
    Tail = binary:part(Data, 2999990, 10),
    {ok, Tail} = file:pread(F, 2999990, 100),
    {ok, <<>>} = file:read(F, 0).

blocks(F, N) -> case file:read(F, N) of {ok, B} -> [B | blocks(F, N)]; eof -> [] end.

%% What was read before the wait is not lost.
parts() ->
    Name = fifo("p"),
    spawn_link(fun() -> os:cmd("(printf abc; sleep 0.2; printf def; sleep 0.2; printf ghi) > p") end),
    F = open(Name),
    timer:sleep(100),
    <<"abcdefghi">> = iolist_to_binary(blocks(F, 9)).

same() ->
    [begin
         B = binary:copy(<<"some text ">>, N),
         ok = file:write_file("f", B),
         {ok, B} = file:read_file("f"),
         {ok, F} = file:open("f", [read, write, raw, binary]),
         ok = file:pwrite(F, 5, B),
         {ok, B} = file:pread(F, 5, byte_size(B)),
         ok = file:close(F),
         H = crypto:hash(sha256, B),
         H = crypto:hash_final(lists:foldl(fun(P, S) -> crypto:hash_update(S, P) end, crypto:hash_init(sha256), [B]))
     end || N <- [1, 1000, 104857, 104858, 1000000]],
    {ok, <<_, _/binary>>} = file:read_file("/proc/self/status").

twenty() ->
    Me = self(),
    Names = [fifo("t" ++ integer_to_list(I)) || I <- lists:seq(1, 20)],
    [spawn_link(fun() -> {ok, B} = file:read_file(N), Me ! {N, B} end) || N <- Names],
    timer:sleep(50),
    [spawn_link(fun() -> os:cmd("printf " ++ N ++ " > " ++ N) end) || N <- Names],
    [receive {N, B} -> B = list_to_binary(N) end || N <- Names].

%% What only calculates goes on in the next turns. Each function has a pause much shorter than its time.
short(F) ->
    {{T, R}, Ms} = pause(fun() -> timer:tc(F, millisecond) end),
    %% With little memory, a part of it is to bring pages.
    Most = case os:getenv("KYLIX_TARGET") of "8MB" -> 400; _ -> 250 end,
    {true, _, _} = {Ms < Most orelse Ms * 3 < T, Ms, T},
    R.

%% With little memory, what is small is long too.
big(N) -> case os:getenv("KYLIX_TARGET") of "8MB" -> N div 20; _ -> N end.

text() -> binary:copy(<<"a line of text with words, 123\n">>, big(700000)).

binaries() ->
    T = text(),
    Big = short(fun() -> binary:copy(<<"0123456789abcdef">>, big(6000000)) end),
    <<"0123456789abcdef0123456789abcdef", _/binary>> = Big,
    Size = 16 * big(6000000),
    Size = byte_size(Big),
    <<"def">> = binary:part(Big, Size, -3),
    Words = short(fun() -> binary:split(T, <<" ">>, [global]) end),
    Count = 6 * big(700000) + 1,
    Count = length(Words),
    [<<"a">>, <<"line">>, <<"of">>, <<"text">>, <<"with">>, <<"words,">>, <<"123\na">>, <<"line">> | _] = Words,
    <<"123\n">> = lists:last(Words),
    Found = short(fun() -> binary:matches(T, [<<"text">>, <<"words">>]) end),
    true = length(Found) =:= 2 * big(700000),
    [{10, 4}, {20, 5}, {41, 4} | _] = Found,
    nomatch = short(fun() -> binary:match(T, <<"none">>) end),
    [T] = short(fun() -> binary:split(T, <<"none">>, [global, trim_all]) end),
    T = short(fun() -> iolist_to_binary([[W, $\s] || W <- lists:droplast(Words)] ++ [<<"123\n">>]) end),
    ok.

tables() ->
    N = big(300000),
    Rows = [{I, I * 2} || I <- lists:seq(1, N)],
    [begin
         T = ets:new(t, [Kind]),
         true = short(fun() -> ets:insert(T, Rows) end),
         N = ets:info(T, size),
         false = short(fun() -> ets:insert_new(T, [{N + I, 0} || I <- lists:seq(1, 2000)] ++ [{1, 1}]) end),
         N = ets:info(T, size),
         Rows = lists:sort(short(fun() -> ets:tab2list(T) end)),
         1000 = short(fun() -> ets:select_count(T, [{{'$1', '_'}, [{'=<', '$1', 1000}], [true]}]) end),
         1000 = short(fun() -> ets:select_delete(T, [{{'$1', '_'}, [{'=<', '$1', 1000}], [true]}]) end),
         true = short(fun() -> ets:match_delete(T, {'_', '_'}) end),
         0 = ets:info(T, size),
         badarg = try ets:insert(T, Rows ++ [none]) catch error:E -> E end,
         0 = ets:info(T, size),
         true = ets:delete(T)
     end || Kind <- [set, ordered_set]],
    ok.

%% What one does to a table is one thing for the others: all of it or nothing.
table_shared() ->
    Me = self(),
    N = big(200000),
    T = ets:new(shared, [public, named_table]),
    Rows = [{I, I} || I <- lists:seq(1, N)],
    P = spawn_link(fun() -> ets:insert(T, Rows), Me ! inserted, receive go -> ok end, L = ets:tab2list(T), Me ! {list, length(L)} end),
    Sizes = sizes(T, []),
    [] = [S || S <- Sizes, S =/= 0, S =/= N],
    receive inserted -> ok end,
    P ! go,
    timer:sleep(1),
    true = ets:insert(T, {N + 1, new}),
    receive {list, M} -> true = M =:= N orelse M =:= N + 1 end,
    [{7, 7}] = ets:lookup(T, 7),
    %% Its owner ends in the middle, and another one deletes it.
    Owner = spawn(fun() -> ets:new(theirs, [public, named_table]), Me ! ready, receive stop -> ok end end),
    receive ready -> ok end,
    {_, R} = spawn_monitor(fun() -> ets:insert(theirs, Rows), exit(done) end),
    timer:sleep(2),
    Owner ! stop,
    receive {'DOWN', R, _, _, Why} -> true = Why =:= done orelse element(1, Why) =:= badarg end,
    undefined = wait_gone(theirs, 100),
    {_, R2} = spawn_monitor(fun() -> ets:tab2list(T), exit(done) end),
    timer:sleep(2),
    true = ets:delete(T),
    receive {'DOWN', R2, _, _, Why2} -> true = Why2 =:= done orelse element(1, Why2) =:= badarg end,
    undefined = ets:info(T, size).

wait_gone(T, 0) -> ets:info(T, size);
wait_gone(T, N) -> case ets:info(T, size) of undefined -> undefined; _ -> timer:sleep(10), wait_gone(T, N - 1) end.

sizes(T, All) ->
    receive inserted -> self() ! inserted, [ets:info(T, size) | All]
    after 1 -> sizes(T, [ets:info(T, size) | All])
    end.

terms() ->
    L = [{I, integer_to_binary(I), [a, 1.5]} || I <- lists:seq(1, big(300000))],
    B = short(fun() -> term_to_binary(L) end),
    L = short(fun() -> binary_to_term(B) end),
    Z = short(fun() -> term_to_binary(L, [compressed]) end),
    true = byte_size(Z) < byte_size(B),
    L = short(fun() -> binary_to_term(Z, [safe]) end),
    M = maps:from_list([{I, [I]} || I <- lists:seq(1, big(200000))]),
    M = short(fun() -> binary_to_term(term_to_binary(M)) end),
    ok.

regex() ->
    T = text(),
    nomatch = short(fun() -> re:run(T, "xyz[0-9]") end),
    nomatch = short(fun() -> re:run(T, "(\\w+ )zz") end),
    {match, [{0, _}]} = short(fun() -> re:run(T, "(?s).*3", [{capture, first}]) end),
    {match, All} = re:run(binary:part(T, 0, 3100), "\\d+", [global, {capture, first, list}]),
    100 = length(All),
    %% Short, and with very many ways to match.
    nomatch = short(fun() -> re:run("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "(a+)+$b") end).

compressed() ->
    T = text(),
    Z = short(fun() -> zlib:compress(T) end),
    T = short(fun() -> zlib:uncompress(Z) end),
    T = short(fun() -> zlib:gunzip(zlib:gzip([T])) end),
    ok.

together() ->
    Me = self(),
    One = fun(I) ->
        L = lists:seq(I, I + big(100000)),
        L = binary_to_term(term_to_binary(L)),
        T = ets:new(t, []),
        true = ets:insert(T, [{X, I} || X <- L]),
        true = big(100000) + 1 =:= length(ets:match_object(T, {'_', I})),
        B = binary:copy(<<"x y">>, 100000),
        100001 = length(binary:split(B, <<" ">>, [global])),
        nomatch = re:run(B, "z"),
        %% At any point of the turn.
        [begin X = work(N * 7, []), true = is_binary(iolist_to_binary([B, B, B])), true = is_list(X) end || N <- lists:seq(1, 40)],
        Me ! {done, I}
    end,
    [spawn_link(fun() -> One(I) end) || I <- lists:seq(1, 30)],
    [receive {done, I} -> ok end || I <- lists:seq(1, 30)],
    ok.

killed_long() ->
    T = text(),
    L = lists:seq(1, big(1000000)),
    Works = [fun() -> binary:split(T, <<" ">>, [global]) end, fun() -> term_to_binary(L) end, fun() -> re:run(T, "(\\w+ )zz") end,
             fun() -> ets:insert(ets:new(k, []), [{I} || I <- L]) end, fun() -> zlib:compress(T) end],
    [begin
         {P, M} = spawn_monitor(F),
         timer:sleep(Ms),
         exit(P, kill),
         receive {'DOWN', M, _, _, Why} -> true = Why =:= killed orelse Why =:= normal orelse Why =:= noproc end
     end || F <- Works, Ms <- [0, 2, 5, 10]],
    ok.

%% A process that has nothing after it, and one that only gives its value to who called.
last() ->
    T = text(),
    Count = 6 * big(700000) + 1,
    {_, M} = spawn_monitor(binary, split, [T, <<" ">>, [global]]),
    receive {'DOWN', M, _, _, normal} -> ok end,
    {_, M2} = spawn_monitor(erlang, binary_to_term, [<<131, 108, 100000:32, (binary:copy(<<97, 1>>, 100000))/binary, 255>>]),
    receive {'DOWN', M2, _, _, {badarg, [{erlang, binary_to_term, [_], _} | _]}} -> ok end,
    Count = length(tail(T)),
    Count = length(apply(binary, split, [T, <<" ">>, [global]])),
    F = fun binary:split/3,
    Count = length(F(T, <<" ">>, [global])),
    ok.

tail(T) -> binary:split(T, <<" ">>, [global]).

long_errors() ->
    Bad = <<131, 108, 0, 16, 0, 0, (binary:copy(<<97, 1>>, 1 bsl 20))/binary, 255>>,
    {badarg, [{erlang, binary_to_term, [Bad], _}, {?MODULE, decode, 1, _} | _]} = try decode(Bad) catch error:E:S -> {E, S} end,
    Long = [<<"abc">> || _ <- lists:seq(1, big(500000))] ++ [atom],
    {badarg, erlang} = try list_to_binary(Long) catch error:E2:S2 -> {E2, element(1, hd(S2))} end,
    badarg = try iolist_size(Long) catch error:E3 -> E3 end,
    ok.

decode(B) -> {ok, binary_to_term(B)}.

deep() ->
    Deep = nest(big(500000), []),
    B = term_to_binary(Deep),
    true = same_deep(Deep, binary_to_term(B)),
    Io = lists:foldl(fun(_, A) -> [A, $x] end, [], lists:seq(1, 300000)),
    300000 = byte_size(iolist_to_binary(Io)),
    ok.

nest(0, T) -> T;
nest(N, T) -> nest(N - 1, {N, T}).
same_deep({N, A}, {N, B}) -> same_deep(A, B);
same_deep(A, B) -> A =:= B.

work(0, L) -> L;
work(N, L) -> work(N - 1, [N | L]).
