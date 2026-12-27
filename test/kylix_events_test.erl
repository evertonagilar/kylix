%% kylix_events, and the streams that a plan of kylix_plan may ask for. Only on Kylix: no other Erlang has them.
-module(kylix_events_test).
-export([run/0]).

run() ->
    Dir = "/tmp/kylix_events." ++ os:getpid(),
    ok = file:make_dir(Dir),
    %% idle/1 before the heavy ones: after them the VM puts its memory in order for a second
    Tests = [fun idle/1, fun files/1, fun moves/1, fun shared/1, fun ends/1, fun many/1, fun overflow/1, fun refused/1,
             fun apart/1, fun end_of_input/1, fun credit/1, fun terminal/1, fun closed/1, fun signals/1],
    Failed = [begin
        {name, Name} = erlang:fun_info(T, name),
        Own = filename:join(Dir, Name),
        ok = file:make_dir(Own),
        try T(Own), [] = left(), [] catch C:W:St -> io:format("~s FAILED ~p~n", [Name, {C, W, St}]), [Name] end
    end || T <- Tests],
    _ = file:del_dir_r(Dir),
    [] =:= lists:append(Failed) andalso io:format("events: ~b tests passed~n", [length(Tests)]),
    halt(length(lists:append(Failed))).

%% The end of a port that was linked is not a message of the test
left() -> receive {'EXIT', P, normal} when is_port(P) -> left(); X -> [X | left()] after 0 -> [] end.
next(Ref) -> receive {file_event, Ref, What, Path} -> {What, filename:basename(Path)} after 2000 -> none end.
quiet(Ref) -> receive {file_event, Ref, What, _} -> What after 60 -> quiet end.
descriptors() -> {ok, L} = file:list_dir("/proc/self/fd"), length(L).

%% --- Files ---

files(D) ->
    {ok, R} = kylix_events:watch(D, [create, close_write, delete]),
    ok = file:write_file(D ++ "/a", "x"),
    [{create, <<"a">>}, {close_write, <<"a">>}] = [next(R), next(R)],
    ok = file:delete(D ++ "/a"),
    {delete, <<"a">>} = next(R),
    %% Not inside the folders, and a name that is not ASCII
    ok = file:make_dir(D ++ "/sub"),
    {create, <<"sub">>} = next(R),
    ok = file:write_file(D ++ "/sub/b", "x"),
    ok = file:write_file(D ++ "/çé", "x"),
    {create, <<"çé"/utf8>>} = next(R),
    {close_write, _} = next(R),
    ok = kylix_events:unwatch(R).

%% How editors and Kubernetes replace a file: another one takes its name.
moves(D) ->
    ok = file:write_file(D ++ "/conf", "1"),
    {ok, R} = kylix_events:watch(D, [moved_from, moved_to]),
    ok = file:write_file(D ++ "/new", "2"),
    ok = file:rename(D ++ "/new", D ++ "/conf"),
    [{moved_from, <<"new">>}, {moved_to, <<"conf">>}] = [next(R), next(R)],
    ok = kylix_events:unwatch(R).

%% The same folder for many: each one gets what it asked for, and who leaves does not take it from the others.
shared(D) ->
    {ok, A} = kylix_events:watch(D, [create]),
    {ok, B} = kylix_events:watch(D, [delete]),
    ok = file:write_file(D ++ "/a", ""),
    {create, _} = next(A),
    quiet = quiet(B),
    ok = file:write_file(D ++ "/b", ""),
    ok = kylix_events:unwatch(A),
    quiet = quiet(A),
    ok = file:delete(D ++ "/a"),
    {delete, <<"a">>} = next(B),
    ok = kylix_events:unwatch(B),
    ok = file:delete(D ++ "/b"),
    quiet = quiet(B),
    %% And again, after nobody watched it
    {ok, C} = kylix_events:watch(D, [create]),
    ok = file:write_file(D ++ "/c", ""),
    {create, <<"c">>} = next(C),
    ok = kylix_events:unwatch(C).

%% The end of who asked, and the end of the file.
ends(D) ->
    Me = self(),
    {P, M} = spawn_monitor(fun() -> {ok, _} = kylix_events:watch(D, [create]), Me ! ready, receive stop -> ok end end),
    receive ready -> ok end,
    1 = watches(),
    P ! stop,
    receive {'DOWN', M, _, _, _} -> ok end,
    until(fun() -> watches() =:= 0 end),
    ok = file:write_file(D ++ "/f", ""),
    {ok, R} = kylix_events:watch(D ++ "/f", [delete_self]),
    ok = file:delete(D ++ "/f"),
    [{delete_self, <<"f">>}, {gone, <<"f">>}] = [next(R), next(R)],
    0 = watches(),
    ok = kylix_events:unwatch(R).

%% The ones that the kernel has, of all the descriptors of this process
watches() ->
    lists:sum([length(re:split(T, "inotify wd")) - 1 || F <- filelib:wildcard("/proc/self/fdinfo/*"), {ok, T} <- [file:read_file(F)]]).

until(F) -> until(F, 100).
until(F, N) when N > 0 -> F() orelse begin timer:sleep(10), until(F, N - 1) end.

many(D) ->
    Before = descriptors(),
    Refs = [begin
        File = D ++ "/" ++ integer_to_list(N),
        ok = file:write_file(File, ""),
        {ok, R} = kylix_events:watch(File, [modify]),
        {R, File}
    end || N <- lists:seq(1, 500)],
    [ok = file:write_file(F, "x", [append]) || {_, F} <- Refs],
    [{modify, _} = next(R) || {R, _} <- Refs],
    Before = descriptors(),
    [ok = kylix_events:unwatch(R) || {R, _} <- Refs],
    0 = watches().

%% What was ignored or blocked does not go on in the program.
signals(_) ->
    Ignore = [kylix_plan:call(rt_sigaction, [2, <<1:64/little, 0:192>>, 0, 8]), kylix_plan:call(rt_sigprocmask, [0, <<2#1000000000:64/little>>, 0, 8])],
    See = fun(Steps) ->
        {0, Out} = kylix_plan:run([fork, Ignore, Steps, kylix_plan:exec(<<"/bin/grep">>, [<<"-E">>, <<"Sig(Ign|Blk)">>, <<"/proc/self/status">>], [])]),
        [binary_to_integer(X, 16) || L <- string:lexemes(Out, "\n"), [_, X] <- [string:lexemes(L, "\t")]]
    end,
    [512, Ignored] = See([]),
    2 = Ignored band 2,
    [0, 0] = See(kylix_plan:default_signals()).

%% More than the kernel keeps: who watches is told that something was lost. The VM waits for a plan, so nobody
%% reads while its steps write to one file and to the other.
overflow(D) ->
    {ok, Text} = file:read_file("/proc/sys/fs/inotify/max_queued_events"),
    Max = binary_to_integer(string:trim(Text)),
    {ok, R} = kylix_events:watch(D, [close_write]),
    [ok = file:write_file(D ++ F, "") || F <- ["/a", "/b"]],
    [{close_write, _} = next(R) || _ <- [1, 2]],
    Files = {list_to_binary(D ++ "/a"), list_to_binary(D ++ "/b")},
    {0, <<>>} = kylix_plan:run([[kylix_plan:named(N, kylix_plan:call(openat, [-100, element(N rem 2 + 1, Files), 1, 0])),
                                 kylix_plan:call(close, [{result, N}])] || N <- lists:seq(1, Max + 100)]),
    {Max, overflow} = count(R, 0),
    ok = kylix_events:unwatch(R).

count(R, N) -> case next(R) of {close_write, _} -> count(R, N + 1); {Other, _} -> {N, Other} end.

%% With nothing to say, the VM does not wake up.
idle(D) ->
    {ok, R} = kylix_events:watch(D, [create]),
    timer:sleep(100),
    Before = turns(),
    timer:sleep(500),
    true = turns() - Before < 30,
    ok = kylix_events:unwatch(R).

turns() ->
    lists:sum([begin
        {ok, T} = file:read_file(F),
        {match, [N]} = re:run(T, "\nvoluntary_ctxt_switches:\\s+(\\d+)", [{capture, all_but_first, list}]),
        list_to_integer(N)
    end || F <- filelib:wildcard("/proc/self/task/*/status")]).

refused(D) ->
    {error, enoent} = kylix_events:watch(D ++ "/nothing", [create]),
    {unknown_event, what} = try kylix_events:watch(D, [what]) catch error:E -> E end,
    ok = kylix_events:unwatch(make_ref()),
    %% The port of a common program has none of this
    P = open_port({spawn, "cat"}, [binary]),
    [badarg = try port_control(P, N, <<0:64>>) catch error:W -> W end || N <- [1, 2, 3, 4, 5]],
    true = port_close(P).

%% --- The streams of a plan ---

sh(Text, Options) -> kylix_plan:open([fork, kylix_plan:exec(<<"/bin/sh">>, [<<"-c">>, Text], [<<"PATH=/usr/bin:/bin">>])], [binary, exit_status | Options]).

all(P) -> all(P, [], []).
all(P, Out, Err) ->
    receive
        {P, {data, D}} -> all(P, [Out, D], Err);
        {P, {stderr, D}} -> all(P, Out, [Err, D]);
        {P, {exit_status, N}} -> {N, iolist_to_binary(Out), iolist_to_binary(Err)}
    after 5000 -> {timeout, Out, Err}
    end.

%% All of both is here before the status, whichever ends first
apart(_) ->
    {3, <<"out\n">>, <<"err\n">>} = all(sh(<<"echo out; echo err > /dev/stderr; exit 3">>, [stderr])),
    {0, <<>>, <<"late\n">>} = all(sh(<<"exec >&-; sleep 0.1; echo late >&2">>, [stderr])),
    {0, Out, Err} = all(sh(<<"head -c 300000 /dev/zero; head -c 200000 /dev/zero >&2">>, [stderr])),
    {300000, 200000} = {byte_size(Out), byte_size(Err)}.

end_of_input(_) ->
    P = sh(<<"wc -c; echo after">>, []),
    true = port_command(P, binary:copy(<<"x">>, 1000000)),
    ok = kylix_plan:end_of_input(P),
    {0, <<"1000000\nafter\n">>, <<>>} = all(P),
    Q = sh(<<"cat; echo end >&2">>, [stderr]),
    ok = kylix_plan:end_of_input(Q),
    {0, <<>>, <<"end\n">>} = all(Q).

%% A program that says a lot waits for who reads, and no memory grows.
credit(_) ->
    P = sh(<<"head -c 50000000 /dev/zero">>, [{active, 0}]),
    timer:sleep(100),
    [] = left(),
    ok = kylix_plan:more(P, 2),
    [D1, D2] = [receive {P, {data, D}} -> D end || _ <- [1, 2]],
    timer:sleep(50),
    [] = left(),
    {0, 50000000} = one_by_one(P, byte_size(D1) + byte_size(D2)),
    %% One that ended while its last words wait to be read
    Q = sh(<<"echo a">>, [{active, 9}]),
    timer:sleep(100),
    [ok, ok, ok] = [kylix_plan:more(Q, 1), kylix_plan:window(Q, 1, 1), kylix_plan:end_of_input(Q)],
    {0, <<"a\n">>, <<>>} = all(Q),
    badarg = try kylix_plan:more(erlang:open_port({spawn, "cat"}, []), 1) catch error:E -> E end.

one_by_one(P, N) ->
    ok = kylix_plan:more(P, 1),
    receive {P, {data, D}} -> one_by_one(P, N + byte_size(D)); {P, {exit_status, S}} -> {S, N} after 5000 -> {timeout, N} end.

terminal(_) ->
    %% TIOCSCTTY: the program is the first of its session, and this is its terminal
    P = kylix_plan:open([fork, kylix_plan:call(setsid, []), kylix_plan:call(ioctl, [0, 16#540E, 0]),
                         kylix_plan:exec(<<"/bin/sh">>, [<<"-c">>, <<"read x; stty size; test -t 0 && test -t 1 && test -t 2 && echo \"tty $x\"; exec sleep 9">>], [<<"PATH=/usr/bin:/bin">>])],
                        [binary, exit_status, {pty, <<"/dev/ptmx">>}]),
    ok = kylix_plan:window(P, 40, 100),
    true = port_command(P, "hi\n"),
    <<"hi\r\n40 100\r\ntty hi\r\n">> = said(P, 21),
    %% Ctrl+C
    true = port_command(P, [3]),
    {130, <<"^C">>, <<>>} = all(P),
    {plan, _, _} = try kylix_plan:open([kylix_plan:call(chdir, [<<"/nothing">>])], [{pty, <<"/dev/ptmx">>}]) catch error:E -> E end,
    badarg = try kylix_plan:open([], [{pty, <<"/nothing">>}]) catch error:_ -> badarg end.

said(P, Size) -> said(P, Size, <<>>).
said(_, Size, Out) when byte_size(Out) >= Size -> Out;
said(P, Size, Out) -> receive {P, {data, D}} -> said(P, Size, <<Out/binary, D/binary>>) after 3000 -> Out end.

%% Nothing stays open.
closed(_) ->
    _ = [all(sh(<<"echo a >&2">>, O)) || O <- [[stderr], [{pty, <<"/dev/ptmx">>}]]],
    Before = descriptors(),
    _ = [all(sh(<<"echo a >&2">>, O)) || _ <- lists:seq(1, 30), O <- [[stderr], [{pty, <<"/dev/ptmx">>}], [{active, 9}, stderr]]],
    P = sh(<<"cat">>, [stderr]),
    true = port_close(P),
    until(fun() -> descriptors() =:= Before end).
