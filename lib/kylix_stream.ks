%% Streams: data that comes little by little, through steps, to who takes it at its own pace.
%%
%%     {ok, N} = kylix_stream:fold([{file, ~"/var/log/syslog"}, lines, {filter, IsError}], fun(_, N) -> N + 1 end, 0)
%%
%% A stream is a list: where the data comes from, and what is done to it. Nothing is read before someone asks, so a
%% file larger than the memory passes in pieces, and a slow reader makes the other side of a connection wait.
%%
%% Each stream is one process, with all its steps. Who starts it asks for a number of items, and gets
%%   {stream, Ref, Items}                     never more than what was asked for
%%   {'DOWN', Ref, process, _, normal | Why}  the end, once, always the last
%% docs/STREAM.md has the rest.
-module(kylix_stream).

-export([start/1, ask/2, stop/1, next/1, fold/3, fold/4, each/2, each/3, to_list/1, share/1, unshare/1]).
-export_type([stream/0, pipeline/0, source/0, step/0, answer/0, item/0]).

%% A line longer than this is an error, and not a memory that grows
-define(LONGEST, 1 bsl 20).
-define(PIECE, 1 bsl 16).
%% How many items a stream inside another has on their way
-define(AHEAD, 64).
%% And fold and each, without the option ahead
-define(WINDOW, 200).

-type reason() :: atom() | tuple().
-type sval() :: atom() | number() | bitstring() | pid() | reference() | port() | fun() | [sval()] | tuple() | #{sval() => sval()}.
-type item() :: sval().
-type stream() :: {pid(), reference()}.
-type pipeline() :: [source() | step(), ...].
-type source() ::
    {file, file:name_all()}                 %% its bytes, in pieces
    | {follow, file:name_all()}             %% the same, and what is written to it from then on. Only on Kylix
    | {list, [item()]}
    | {unfold, (State: sval) -> {item, State: sval} | done, State :: sval()}
    | {every, Ms :: pos_integer()}          %% 1, 2, 3... Those that nobody asked for in time are not made
    | {tcp, gen_tcp:socket()}               %% passive, binary, and of who calls start/1. The stream closes it
    | {tcp, inet:hostname() | inet:ip_address(), inet:port_number()}
    | {program, file:name_all(), [unicode:chardata()]}   %% what it writes. Another code than 0 is an error
    | {inbox, () -> term, (Message: term) -> {ok, item} | ignore | done}
    | {merge, [pipeline()]}
    | {retry, Times :: non_neg_integer(), Ms :: pos_integer(), pipeline()}
    | {shared, pid()}                       %% of share/1
    | {module(), Args :: sval()}.
-type step() ::
    {map, (item) -> item}
    | {filter, (item) -> boolean}
    | {expand, (item) -> [item]}
    | {scan, (item, Acc: sval) -> Acc: sval, Acc :: sval()}
    | {take, non_neg_integer()} | {drop, non_neg_integer()}
    %% Records of any format: from the bytes that came, those that are whole, and the bytes that are left for later.
    %% The last item is {rest, Bytes} if some are left at the end
    | {split, (binary) -> {[item], Rest: binary}}
    | lines | {lines, Longest :: pos_integer()}
    | {buffer, pos_integer()} | {buffer, pos_integer(), Ms :: pos_integer()}
    | {debounce, Ms :: pos_integer()}       %% only the last one, when no other comes for this time
    | {throttle, Ms :: pos_integer()}       %% one, and none of the others for this time
    | {timeout, Ms :: pos_integer()}        %% fails if who asked waits more than this
    %% How many may wait when the source does not wait (inbox), and what is done with more. Without it, 1000 and fail.
    %% In the place of the lost ones comes {lost, HowMany}
    | {queue, pos_integer(), fail | drop_old | drop_new}.

%% wait: a message will come. hot: messages come even with nobody asking.
-type answer() :: {items, [item()], State :: sval()} | {wait, State :: sval()} | done | {error, Why :: reason()}.
-callback open(Args :: sval()) -> {ok | hot, State :: sval()} | {error, Why :: reason()}.
-callback pull(State :: sval()) -> answer().
-callback message(Message :: sval(), State :: sval()) -> answer() | ignore.
-callback close(State :: sval()) -> sval().

-record s {
    owner: reference,
    ref: reference,
    to: pid,
    module: module,
    source: term,
    hot: boolean,
    phase: ready | waiting | {ended, Why :: reason()} = ready,
    steps: [{pos_integer(), atom(), sval(), sval()}],
    asked: non_neg_integer = 0,
    queue: queue:queue(item()) = queue:new(),
    room: pos_integer = 1000,
    policy: fail | drop_old | drop_new = fail,
    lost: non_neg_integer = 0,
    timeout: timeout = infinity,
    guard: none | pid = none,
    since: integer = 0
}.

%% --- Who uses a stream ---

%% It ends when who started it ends.
-spec start(pipeline()) -> stream().
start([Source | Steps]) ->
    Me = self(),
    {Pid, Ref} = Stream = spawn_monitor(fun() -> init(Source, Steps, Me) end),
    %% A socket is of a process, and only its owner may give it away
    Given = case Source of {tcp, Socket} -> gen_tcp:controlling_process(Socket, Pid); _ -> ok end,
    Pid ! {go, Ref, Given},
    Stream.

-spec ask(stream(), pos_integer()) -> ok.
ask({Pid, Ref}, N) when is_integer(N), N > 0 -> Pid ! {ask, Ref, N}, ok.

%% After it nothing comes any more, and what was open is closed.
-spec stop(stream()) -> ok.
stop({Pid, Ref}) ->
    %% Another monitor: the end may have been told already
    End = monitor(process, Pid),
    Pid ! {stop, Ref},
    receive {'DOWN', End, _, _, _} -> ok
    after 5000 -> exit(Pid, kill), receive {'DOWN', End, _, _, _} -> ok end
    end,
    _ = demonitor(Ref, [flush]),
    (fun Clean() -> receive {stream, Ref, _} -> Clean() after 0 -> ok end end)().

%% One item, for who has nothing else to wait for. Not together with ask/2, and not after the end.
-spec next(stream()) -> {ok, item()} | done | {error, Why :: reason()}.
next({_, Ref} = Stream) ->
    ask(Stream, 1),
    receive
        {stream, Ref, [Item]} -> {ok, Item};
        {'DOWN', Ref, _, _, Why} -> result(Why, done)
    end.

%% All of it, in this process: what the function raises is raised here, after the stream is closed.
-spec fold(pipeline(), fun((item(), Acc) -> Acc), Acc) -> {ok, Acc} | {error, Why :: reason()} when Acc :: term().
fold(Pipeline, F, Acc) -> fold(Pipeline, F, Acc, #{}).

%% ahead: how many items may be on their way while F works. The memory has at most these: less when each one is large.
-spec fold(pipeline(), fun((item(), Acc) -> Acc), Acc, #{ahead => pos_integer()}) -> {ok, Acc} | {error, Why :: reason()} when Acc :: term().
fold(Pipeline, F, Acc, Options) ->
    Window = Options?.ahead ?? ?WINDOW,
    Stream = start(Pipeline),
    ask(Stream, Window),
    try folded(Stream, F, Acc, Window, Window)
    catch C:Why:At -> stop(Stream), erlang:raise(C, Why, At)
    end.

-spec folded(stream(), fun((item(), Acc) -> Acc), Acc, non_neg_integer(), pos_integer()) -> {ok, Acc} | {error, reason()} when Acc :: term().
folded({_, Ref} = Stream, F, Acc, Coming, Window) ->
    receive
        {stream, Ref, Items} ->
            Left = Coming - length(Items),
            Acc1 = lists:foldl(F, Acc, Items),
            Low = Left =< Window div 2,
            Low andalso ask(Stream, Window - Left),
            folded(Stream, F, Acc1, Low ? Window : Left, Window);
        {'DOWN', Ref, _, _, Why} -> result(Why, {ok, Acc})
    end.

-spec each(pipeline(), fun((item()) -> R)) -> ok | {error, Why :: reason()} when R :: term().
each(Pipeline, F) -> each(Pipeline, F, #{}).

-spec each(pipeline(), fun((item()) -> R), #{ahead => pos_integer()}) -> ok | {error, Why :: reason()} when R :: term().
each(Pipeline, F, Options) ->
    case fold(Pipeline, fun(X, _) -> F(X), ok end, ok, Options) of {ok, ok} -> ok; Error -> Error end.

-spec to_list(pipeline()) -> {ok, [item()]} | {error, Why :: reason()}.
to_list(Pipeline) ->
    case fold(Pipeline, fun(X, Xs) -> [X | Xs] end, []) of {ok, Xs} -> {ok, lists:reverse(Xs)}; Error -> Error end.

-spec result(normal | reason(), R) -> R | {error, reason()} when R :: term().
result(normal, Done) -> Done;
result(Why, _) -> {error, Why}.

%% --- The process of a stream ---

-spec init(source(), [step()], pid()) -> no_return().
init(Source, Steps, Owner) ->
    receive
        {go, _, {error, Why}} -> exit(Why);
        {go, Ref, ok} ->
        {Module, Args} = module(Source),
        S0 = settings(Steps, #s{owner = monitor(process, Owner), ref = Ref, to = Owner, module = Module, source = none, hot = false, since = now_ms(), steps = []}),
        case open(Module, Args) of
            {error, Why} -> exit(Why);
            {Kind, State} -> loop(S0#s{source = State, hot = Kind === hot, guard = guard(Module, Args, S0#s.timeout)})
        end
    end.

-spec settings([step()], #s{}) -> #s{}.
settings(Steps, S) ->
    {S1, _} = lists:foldl(fun
        ({timeout, Ms}, {A, I}) -> {A#s{timeout = Ms}, I};
        ({queue, Room, Policy}, {A, I}) -> {A#s{room = Room, policy = Policy}, I};
        (Step, {A, I}) -> {Name, Arg, State} = first(Step), {A#s{steps = [{I, Name, Arg, State} | A#s.steps]}, I + 1}
    end, {S, 1}, Steps),
    S1#s{steps = lists:reverse(S1#s.steps)}.

%% First what is ready goes out, then the messages that came, and only then more is read.
-spec loop(#s{}) -> no_return().
loop(S0) ->
    S = deliver(S0),
    case S of
        #s{phase = {ended, Why}, queue = Q, lost = 0} ->
            case queue:is_empty(Q) of true -> exit(Why); false -> loop(wait(S, infinity)) end;
        #s{phase = {ended, _}} -> loop(wait(S, infinity));
        #s{asked = 0} -> loop(wait(S, infinity));
        #s{phase = ready} -> loop(wait(S, 0));
        _ -> loop(wait(S, S#s.timeout === infinity ? infinity : max(0, S#s.since + S#s.timeout - now_ms())))
    end.

%% While nobody asks, what a cold source sent stays in the mailbox. There the VM sees that this process is late,
%% and makes a program wait.
-spec wait(#s{}, timeout()) -> #s{}.
wait(#s{Phase, Hot} = S, Ms) when Phase === waiting andalso S.asked !== 0; Hot andalso (Phase === ready orelse Phase === waiting) ->
    receive M -> message(M, S) after Ms -> no_message(S) end;
wait(#s{ref = Ref, owner = Owner} = S, Ms) ->
    receive
        {ask, Ref, _} = M -> message(M, S);
        {stop, Ref} = M -> message(M, S);
        {'DOWN', Owner, _, _, _} = M -> message(M, S);
        {timeout, _, {step, _}} = M -> message(M, S)
    after Ms -> no_message(S)
    end.

-spec no_message(#s{}) -> #s{}.
no_message(#s{phase = ready, module = Module, source = State, guard = none} = S) -> answered(guarded(fun() -> pull(Module, State) end), S);
no_message(#s{phase = ready, module = Module, source = State, guard = Guard} = S) ->
    Guard ! {pull, S#s.since + S#s.timeout},
    Answer = guarded(fun() -> pull(Module, State) end),
    Guard ! pulled,
    answered(Answer, S);
no_message(S) -> ended(timeout, S).

%% A source that is a function may wait inside it, as who reads the body of a request does. Then nobody here looks at the clock: with
%% {timeout, Ms}, another process does, and ends this one, that cannot close anything then: what is linked to it ends too.
-spec guard(module(), sval(), timeout()) -> none | pid().
guard(_, _, infinity) -> none;
guard(Module, Source, _) when Module =/= ?MODULE; element(1, Source) === unfold ->
    Stream = self(),
    spawn(fun() -> guards(Stream, monitor(process, Stream)) end);
guard(_, _, _) -> none.

-spec guards(pid(), reference()) -> true | ok.
guards(Stream, Ref) ->
    receive
        {pull, Until} ->
            receive
                pulled -> guards(Stream, Ref);
                {'DOWN', Ref, _, _, _} -> ok
            after max(0, Until - now_ms()) -> exit(Stream, timeout)
            end;
        {'DOWN', Ref, _, _, _} -> ok
    end.

-spec message(sval(), #s{}) -> #s{}.
message({ask, Ref, N}, #s{ref = Ref, asked = Asked} = S) -> S#s{asked = Asked + N, since = Asked === 0 ? now_ms() : S#s.since};
message({stop, Ref}, #s{ref = Ref} = S) -> _ = close(S), exit(normal);
message({'DOWN', Owner, _, _, _}, #s{owner = Owner} = S) -> _ = close(S), exit(normal);
message({timeout, Timer, {step, I}}, #s{steps = Steps} = S) ->
    {Before, [{I, Name, Arg, State} | After]} = lists:splitwith(fun({J, _, _, _}) -> J !== I end, Steps),
    {Items, State1} = tick(Name, Timer, State),
    through(Items, false, [{I, Name, Arg, State1} | Before], After, S);
message(M, #s{module = Module, source = State} = S) ->
    case guarded(fun() -> received(Module, M, State) end) of
        ignore -> S;
        Answer -> answered(Answer, S)
    end.

-spec answered(answer(), #s{}) -> #s{}.
answered({items, Items, State}, S) -> through(Items, false, [], S#s.steps, S#s{source = State, phase = ready});
answered({wait, State}, S) -> S#s{source = State, phase = waiting};
answered(done, S) -> through([], true, [], S#s.steps, S#s{phase = ready});
answered({error, Why}, S) -> ended(Why, S).

-spec ended(reason(), #s{}) -> #s{}.
ended(Why, S) -> _ = close(S), S#s{phase = {ended, Why}, module = ?MODULE, source = none}.

%% What a function of who uses it raises is the end of the stream, with the same reason that a process would have.
-spec guarded(fun(() -> R)) -> R | {error, reason()} when R :: term().
guarded(F) -> try F() catch throw:Why:At -> {error, {{nocatch, Why}, At}}; error:Why:At -> {error, {Why, At}}; exit:Why -> {error, Why} end.

%% Items, and maybe the end, through the steps that are left. Before has the others, from the last to the first.
-spec through([item()], boolean(), [{pos_integer(), atom(), sval(), sval()}], [{pos_integer(), atom(), sval(), sval()}], #s{}) -> #s{}.
through(Items, End, Before, Steps, S) ->
    case guarded(fun() -> run(Items, End, Steps, Before) end) of
        {error, Why} -> ended(Why, S);
        {Out, Last, Steps1} ->
            S1 = queued(Out, S#s{steps = Steps1}),
            Last andalso not is_tuple(S1#s.phase) ? ended(normal, S1) : S1
    end.

-spec run([item()], boolean(), [{pos_integer(), atom(), sval(), sval()}], [{pos_integer(), atom(), sval(), sval()}]) -> {[item()], boolean(), [{pos_integer(), atom(), sval(), sval()}]}.
run([], false, Steps, Before) -> {[], false, lists:reverse(Before, Steps)};
run(Items, End, [], Before) -> {Items, End, lists:reverse(Before)};
run(Items, End, [{I, Name, Arg, State} | Steps], Before) ->
    {Items1, State1, End1} = step(Name, Arg, State, Items, End, I),
    run(Items1, End1, Steps, [{I, Name, Arg, State1} | Before]).

-spec queued([item()], #s{}) -> #s{}.
queued([], S) -> S;
queued(Items, #s{queue = Q, hot = false} = S) -> S#s{queue = queue:join(Q, queue:from_list(Items))};
queued(Items, S) -> lists:foldl(fun keep/2, S, Items).

-spec keep(item(), #s{}) -> #s{}.
keep(Item, #s{queue = Q, room = Room, policy = Policy, lost = Lost} = S) ->
    case S#s.asked === 0 andalso queue:len(Q) >= Room of
        false -> S#s{queue = queue:in(Item, Q)};
        true when Policy === fail -> is_tuple(S#s.phase) ? S : ended({overflow, Room}, S);
        true when Policy === drop_new -> S#s{lost = Lost + 1};
        true -> S#s{queue = queue:in(Item, queue:drop(Q)), lost = Lost + 1}
    end.

%% --- To who asked ---

-spec deliver(#s{}) -> #s{}.
deliver(#s{asked = 0} = S) -> S;
%% The old ones that were lost came before all that is here, and the new ones after it
deliver(#s{lost = Lost, policy = drop_old} = S) when Lost > 0 -> deliver(S#s{queue = queue:in_r({lost, Lost}, S#s.queue), lost = 0});
deliver(#s{lost = Lost} = S) when Lost > 0 -> deliver(S#s{queue = queue:in({lost, Lost}, S#s.queue), lost = 0});
deliver(#s{queue = Q, asked = Asked, to = To, ref = Ref} = S) ->
    case queue:len(Q) of
        0 -> S;
        N ->
            {Now, Later} = N > Asked ? queue:split(Asked, Q) : {Q, queue:new()},
            To ! {stream, Ref, queue:to_list(Now)},
            S#s{queue = Later, asked = max(0, Asked - N), since = now_ms()}
    end.

-spec now_ms() -> integer().
now_ms() -> erlang:monotonic_time(millisecond).

%% --- Steps: what they keep, what they do with some items (and the end), and with their timer ---

-spec first(step()) -> {atom(), sval(), sval()}.
first({map, F}) -> {map, F, none};
first({filter, F}) -> {filter, F, none};
first({expand, F}) -> {expand, F, none};
first({scan, F, Acc}) -> {scan, F, Acc};
first({take, N}) -> {take, none, N};
first({drop, N}) -> {drop, none, N};
first({split, F}) -> {split, F, ""};
first(lines) -> {lines, ?LONGEST, []};
first({lines, Longest}) -> {lines, Longest, []};
first({buffer, N}) -> {buffer, {N, infinity}, {[], 0, none}};
first({buffer, N, Ms}) -> {buffer, {N, Ms}, {[], 0, none}};
first({debounce, Ms}) -> {debounce, Ms, none};
first({throttle, Ms}) -> {throttle, Ms, none};
first(Other) -> exit({unknown_step, Other}).

-spec step(atom(), sval(), sval(), [item()], boolean(), pos_integer()) -> {[item()], sval(), boolean()}.
step(map, F, none, Items, End, _) -> {[F(X) || X <- Items], none, End};
step(filter, F, none, Items, End, _) -> {[X || X <- Items, F(X)], none, End};
step(expand, F, none, Items, End, _) -> {lists:append([F(X) || X <- Items]), none, End};
step(scan, F, Acc, Items, End, _) ->
    {Out, Acc1} = lists:mapfoldl(fun(X, A) -> A1 = F(X, A), {A1, A1} end, Acc, Items),
    {Out, Acc1, End};
step(take, _, N, Items, End, _) ->
    Out = lists:sublist(Items, N),
    Left = N - length(Out),
    {Out, Left, End orelse Left === 0};
step(drop, _, 0, Items, End, _) -> {Items, 0, End};
step(drop, _, N, Items, End, _) ->
    Size = length(Items),
    {lists:nthtail(min(N, Size), Items), max(0, N - Size), End};
step(split, F, Rest, Items, End, _) ->
    {Out, Rest1} = F(iolist_to_binary([Rest | Items])),
    End andalso Rest1 !== "" ? {Out ++ [{rest, Rest1}], "", End} : {Out, Rest1, End};
step(lines, Longest, Part, Items, End, _) ->
    {Out, Part1} = lists:foldl(fun(Data, {Acc, P}) -> lines(Data, P, Longest, Acc) end, {[], Part}, Items),
    Last = End andalso Part1 !== [] ? [iolist_to_binary(Part1)] : [],
    {lists:append(lists:reverse([Last | Out])), End ? [] : Part1, End};
step(buffer, {N, Ms}, State, Items, End, I) ->
    {Out, {Rest, Size, Timer}} = lists:foldl(fun(X, {Acc, Now}) -> buffered(X, Now, N, Ms, I, Acc) end, {[], State}, Items),
    case End andalso Size > 0 of
        true -> _ = cancelled(Timer), {lists:reverse([lists:reverse(Rest) | Out]), {[], 0, none}, End};
        false -> {lists:reverse(Out), {Rest, Size, Timer}, End}
    end;
step(debounce, _, none, [], End, _) -> {[], none, End};
step(debounce, Ms, State, Items, End, I) ->
    _ = case State of {_, Old} -> cancelled(Old); none -> ok end,
    Last = case Items of [] -> element(1, State); _ -> lists:last(Items) end,
    End ? {[Last], none, End} : {[], {Last, erlang:start_timer(Ms, self(), {step, I})}, End};
step(throttle, Ms, Until, [X | _], End, _) ->
    Now = now_ms(),
    is_integer(Until) andalso Now < Until ? {[], Until, End} : {[X], Now + Ms, End};
step(throttle, _, Until, [], End, _) -> {[], Until, End}.

%% One that was already sent does not have the timer that the step has now.
-spec tick(atom(), reference(), sval()) -> {[item()], sval()}.
tick(buffer, Timer, {Rest, _, Timer}) -> {[lists:reverse(Rest)], {[], 0, none}};
tick(debounce, Timer, {Last, Timer}) -> {[Last], none};
tick(_, _, State) -> {[], State}.

-spec cancelled(none | reference()) -> ok | non_neg_integer() | false.
cancelled(none) -> ok;
cancelled(Timer) -> erlang:cancel_timer(Timer).

-spec buffered(item(), {[item()], non_neg_integer(), none | reference()}, pos_integer(), timeout(), pos_integer(), [[item()]]) -> {[[item()]], {[item()], non_neg_integer(), none | reference()}}.
buffered(X, {Rest, Size, Timer}, N, _, _, Acc) when Size + 1 === N -> _ = cancelled(Timer), {[lists:reverse([X | Rest]) | Acc], {[], 0, none}};
buffered(X, {[], 0, none}, _, Ms, I, Acc) when is_integer(Ms) -> {Acc, {[X], 1, erlang:start_timer(Ms, self(), {step, I})}};
buffered(X, {Rest, Size, Timer}, _, _, _, Acc) -> {Acc, {[X | Rest], Size + 1, Timer}}.

%% Part has the pieces of a line that did not end: joined once, and not at each piece.
-spec lines(binary(), iodata(), pos_integer(), [[binary()]]) -> {[[binary()]], iodata()}.
lines(Data, Part, Longest, Acc) ->
    case binary:split(Data, "\n", [global]) of
        [""] -> {Acc, Part};
        [Piece] -> {Acc, short([Part, Piece], Longest)};
        [First | Rest] ->
            {Whole, [Last]} = lists:split(length(Rest) - 1, Rest),
            _ = [short(L, Longest) || L <- Whole],
            %% A copy, or this end would keep the whole piece of the file
            {[[iolist_to_binary(short([Part, First], Longest)) | Whole] | Acc], Last === "" ? [] : [short(binary:copy(Last), Longest)]}
    end.

-spec short(iodata(), pos_integer()) -> iodata().
short(Line, Longest) -> iolist_size(Line) =< Longest ? Line : exit({long_line, Longest}).

%% --- Where the data comes from ---

-spec module(source()) -> {module(), sval()}.
module({tcp, Host, Port}) -> {kylix_stream, {connect, Host, Port}};
module({Name, _} = Source) when Name in [file, follow, list, every, tcp, merge, shared] -> {kylix_stream, Source};
module({Module, Args}) when is_atom(Module) -> {Module, Args};
module(Source) when element(1, Source) in [unfold, program, inbox, retry] -> {kylix_stream, Source};
module(Source) -> exit({unknown_source, Source}).

-spec open(module(), sval()) -> {ok | hot, sval()} | {error, reason()}.
open(kylix_stream, Source) -> open(Source);
open(Module, Args) -> guarded(fun() -> Module:open(Args) end).
-spec received(module(), sval(), sval()) -> answer() | ignore.
received(kylix_stream, M, State) -> received(M, State);
received(Module, M, State) -> Module:message(M, State).
-spec pull(module(), sval()) -> answer().
pull(kylix_stream, State) -> pull(State);
pull(Module, State) -> Module:pull(State).
-spec close(#s{} | sval()) -> sval().
close(#s{module = kylix_stream, source = State}) -> close(State);
close(#s{module = Module, source = State}) -> guarded(fun() -> Module:close(State) end);

close({file, F}) -> file:close(F);
close({follow, F, Watch, _}) -> kylix_events:unwatch(Watch), file:close(F);
close({tcp, Socket}) -> gen_tcp:close(Socket);
close({program, Port}) -> try port_close(Port) catch error:_ -> ok end;
close({merge, Kids}) -> [stop({Pid, Ref}) || Ref := {Pid, _} <- Kids];
close({retry, Kid, _, _, _}) -> _ = Kid !== none andalso stop(Kid);
close({shared, Pid, Ref, _}) -> Pid ! {leave, Ref};
close(_) -> ok.

-spec open(sval()) -> {ok | hot, sval()} | {error, reason()}.
open({file, Path}) ->
    maybe {ok, F} ?= file:open(Path, [read, raw, binary]), {ok, {file, F}} end;
open({follow, Path}) ->
    maybe
        {ok, F} ?= file:open(Path, [read, raw, binary]),
        {ok, Watch} ?= kylix_events:watch(Path, [modify, attrib, move_self]),
        {ok, {follow, F, Watch, Path}}
    end;
open({connect, Host, Port}) ->
    maybe {ok, Socket} ?= gen_tcp:connect(Host, Port, [binary, {active, false}]), {ok, {tcp, Socket}} end;
open({program, Path, Args}) ->
    try open_port({spawn_executable, Path}, [{args, Args}, binary, stream, exit_status, use_stdio, hide]) of
        Port -> {ok, {program, Port}}
    catch error:Why -> {error, Why}
    end;
open({every, Ms}) -> {ok, {every, Ms, now_ms() + Ms, 1}};
open({inbox, Begin, Read}) -> _ = Begin(), {hot, {inbox, Read}};
open({merge, Pipelines}) -> {ok, {merge, #{Ref => {Pid, 0} || {Pid, Ref} <- [start(P) || P <- Pipelines]}}};
open({retry, Times, Ms, Pipeline}) -> {ok, {retry, start(Pipeline), 0, {Times, Ms, Pipeline}, {Times, Ms}}};
open({shared, Pid}) ->
    Ref = monitor(process, Pid),
    Pid ! {join, self(), Ref},
    {ok, {shared, Pid, Ref, 0}};
%% list, unfold and tcp have nothing to open
open(Source) -> {ok, Source}.

-spec pull(sval()) -> answer().
pull({file, F} = S) ->
    case file:read(F, ?PIECE) of {ok, Data} -> {items, [Data], S}; eof -> done; Error -> Error end;
pull({follow, F, _, Path} = S) ->
    case file:read(F, ?PIECE) of
        {ok, Data} -> {items, [Data], S};
        eof -> Path === gone ? done : {wait, S};
        Error -> Error
    end;
pull({list, []}) -> done;
pull({list, Items}) ->
    {Now, Later} = length_over(Items, ?AHEAD) ? lists:split(?AHEAD, Items) : {Items, []},
    {items, Now, {list, Later}};
pull({unfold, F, State}) ->
    case F(State) of {Item, State1} -> {items, [Item], {unfold, F, State1}}; done -> done end;
pull({tcp, Socket} = S) ->
    case inet:setopts(Socket, [{active, once}]) of ok -> {wait, S}; Error -> Error end;
pull({every, _, At, _} = S) -> _ = erlang:send_after(At, self(), every, [{abs, true}]), {wait, S};
pull({merge, Kids}) when map_size(Kids) === 0 -> done;
pull({merge, Kids}) ->
    {wait, {merge, #{Ref => {Pid, Left === 0 ? more({Pid, Ref}) : Left} || Ref := {Pid, Left} <- Kids}}};
pull({retry, Kid, 0, Plan, Left}) when Kid !== none -> {wait, {retry, Kid, more(Kid), Plan, Left}};
%% Less than 0: those that were on their way when it came were not asked for by it
pull({shared, Pid, Ref, Left}) when Left =< 0 -> Pid ! {ask, Ref, ?AHEAD}, {wait, {shared, Pid, Ref, Left + ?AHEAD}};
pull(S) -> {wait, S}.

-spec length_over([item()], non_neg_integer()) -> boolean().
length_over([], _) -> false;
length_over(_, 0) -> true;
length_over([_ | T], N) -> length_over(T, N - 1).

-spec more(stream()) -> pos_integer().
more(Stream) -> ask(Stream, ?AHEAD), ?AHEAD.

-spec received(sval(), sval()) -> answer() | ignore.
received({tcp, Socket, Data}, {tcp, Socket} = S) -> {items, [Data], S};
received({tcp_closed, Socket}, {tcp, Socket}) -> done;
received({tcp_error, Socket, Why}, {tcp, Socket}) -> {error, Why};
received({Port, {data, Data}}, {program, Port} = S) -> {items, [Data], S};
received({Port, {exit_status, 0}}, {program, Port}) -> done;
received({Port, {exit_status, Code}}, {program, Port}) -> {error, {exit_status, Code}};
received(every, {every, Ms, At, N}) ->
    %% Late ones are not made up for
    {items, [N], {every, Ms, max(At + Ms, now_ms()), N + 1}};
%% Without its name nobody writes to it any more. While it is open here the kernel only says that something changed.
received({file_event, Watch, What, _}, {follow, F, Watch, Path}) ->
    Gone = What === gone orelse Path === gone orelse What !== modify andalso not filelib:is_file(Path),
    {items, [], {follow, F, Watch, Gone ? gone : Path}};
received(M, {inbox, Read} = S) ->
    case Read(M) of {ok, Item} -> {items, [Item], S}; ignore -> ignore; done -> done end;
received({stream, Ref, Items}, {merge, Kids}) when is_map_key(Ref, Kids) ->
    #{Ref := {Pid, Left}} = Kids,
    {items, Items, {merge, Kids#{Ref := {Pid, Left - length(Items)}}}};
received({'DOWN', Ref, _, _, Why}, {merge, Kids}) when is_map_key(Ref, Kids) ->
    case Why of normal -> {items, [], {merge, maps:remove(Ref, Kids)}}; _ -> {error, Why} end;
%% An item says that it works again, and the next failure is the first one
received({stream, Ref, Items}, {retry, {_, Ref} = Kid, Coming, {Times, Ms, _} = Plan, _}) -> {items, Items, {retry, Kid, Coming - length(Items), Plan, {Times, Ms}}};
received({'DOWN', Ref, _, _, normal}, {retry, {_, Ref}, _, _, _}) -> done;
received({'DOWN', Ref, _, _, Why}, {retry, {_, Ref}, _, _, {0, _}}) -> {error, Why};
received({'DOWN', Ref, _, _, _}, {retry, {_, Ref}, _, Plan, {Left, Ms}}) ->
    _ = erlang:send_after(Ms, self(), again),
    {wait, {retry, none, 0, Plan, {Left - 1, Ms * 2}}};
received(again, {retry, none, 0, {_, _, Pipeline} = Plan, Left}) -> {items, [], {retry, start(Pipeline), 0, Plan, Left}};
received({shared, Ref, Items}, {shared, Pid, Ref, Left}) -> {items, Items, {shared, Pid, Ref, Left - length(Items)}};
received({'DOWN', Ref, _, _, Why}, {shared, _, Ref, _}) -> result(Why, done);
received(_, _) -> ignore.

%% --- One stream for many ---

%% Each {shared, Pid} gets the items from when it came. The slowest one sets the pace of all, and with nobody it stops.
%% It ends with who started it.
-spec share(pipeline()) -> pid().
share(Pipeline) ->
    Me = self(),
    spawn(fun() -> shared(start(Pipeline), monitor(process, Me), 0, #{}) end).

-spec unshare(pid()) -> ok.
unshare(Pid) ->
    Ref = monitor(process, Pid),
    Pid ! unshare,
    receive {'DOWN', Ref, _, _, _} -> ok end.

%% Coming: the items asked for that did not come. Readers: how many each one still wants.
-spec shared(stream(), reference(), non_neg_integer(), #{reference() => {pid(), integer()}}) -> ok.
shared({_, Ref} = Stream, Owner, Coming, Readers) ->
    Wanted = lists:min([?AHEAD | maps:values(maps:map(fun(_, {_, N}) -> N end, Readers))]),
    Coming1 = case Coming === 0 andalso Wanted > 0 andalso map_size(Readers) > 0 of true -> ask(Stream, Wanted), Wanted; false -> Coming end,
    receive
        {join, Pid, Reader} ->
            _ = monitor(process, Pid),
            shared(Stream, Owner, Coming1, Readers#{Reader => {Pid, Coming1}});
        {ask, Reader, N} when is_map_key(Reader, Readers) ->
            #{Reader := {Pid, Old}} = Readers,
            shared(Stream, Owner, Coming1, Readers#{Reader := {Pid, Old + N}});
        {leave, Reader} -> shared(Stream, Owner, Coming1, maps:remove(Reader, Readers));
        {stream, Ref, Items} ->
            N = length(Items),
            Left = maps:map(fun(Reader, {Pid, Old}) -> Pid ! {shared, Reader, Items}, {Pid, Old - N} end, Readers),
            shared(Stream, Owner, Coming1 - N, Left);
        {'DOWN', Ref, _, _, Why} -> exit(Why);
        {'DOWN', Owner, _, _, _} -> stop(Stream);
        {'DOWN', _, _, Pid, _} -> shared(Stream, Owner, Coming1, maps:filter(fun(_, {P, _}) -> P !== Pid end, Readers));
        unshare -> stop(Stream)
    end.
