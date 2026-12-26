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
             {"twenty pipes at the same time", fun twenty/0}],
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
