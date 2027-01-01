%% kylix_consensus with the messages in any order: some are lost, some come twice, the network divides, members end and others come,
%% and the clock of each one runs as it wants. Each world is of one seed, that says all of it, so that a failure happens again.
%%
%% What has to be true in all of them, at any moment:
%%   - in each place of the order, everybody applied the same;
%%   - there is one leader in a term;
%%   - a read sees what anybody had applied when it was asked;
%%   - a snapshot is what was applied until its place.
%% When the network is good again and there is a majority, everybody gets to the same place, and the group works.
-module(kylix_consensus_test).
-export([run/0, run/1, world/2]).

-type id() :: kylix_consensus:id().
-type node_state() :: #{core := kylix_consensus:state(), applied := non_neg_integer(), sum := binary(), clock := integer(), member := boolean()}.
%% wild: any member may end, also when there is no majority left.
-type world() :: #{
    seed := integer(), kind := calm | wild, nodes := #{id() => node_state()}, net := [{id(), id(), kylix_consensus:message()}], cut := #{id() => 0 | 1},
    %% Its clock stands still, as in a program that the system does not let run.
    still := none | id(),
    next := pos_integer(), history := #{non_neg_integer() => {kylix_consensus:command(), binary()}}, most := non_neg_integer(),
    leaders := #{non_neg_integer() => id()}, reads := #{integer() => non_neg_integer()}, count := #{atom() => non_neg_integer()}
}.

-define(FIRST, 1000).

-spec run() -> ok.
run() -> run(500).

-spec run(pos_integer()) -> ok.
run(Worlds) ->
    ok = older_term(),
    ok = handing_over(),
    Started = erlang:monotonic_time(millisecond),
    Self = self(),
    Each = erlang:system_info(schedulers_online),
    Pids = [spawn_monitor(fun() -> Self ! {counted, self(), lists:foldl(fun(Seed, Acc) -> summed(world(Seed, Seed rem 3 === 0 ? wild : calm), Acc) end, #{}, lists:seq(N, Worlds, Each))} end) || N <- lists:seq(1, Each)],
    Count = lists:foldl(fun({Pid, Ref}, Acc) ->
        receive
            {counted, Pid, C} -> demonitor(Ref, [flush]), summed(C, Acc);
            {'DOWN', Ref, process, _, Why} -> io:format("~tp~n", [Why]), halt(1)
        end
    end, #{}, Pids),
    %% A world where nothing happens finds nothing.
    [true = maps:get(K, Count, 0) > Least || {K, Least} <- [{applied, 1000}, {leaders, 100}, {reads, 100}, {snapshots, 10}, {crashes, 100}, {joined, 100}, {alive, 100}]],
    io:format("consensus: ~b worlds in ~b ms: ~0tp~nconsensus: all of them passed~n", [Worlds, erlang:monotonic_time(millisecond) - Started, Count]).

%% Something of a term before, that a majority has, may still be replaced: it is committed only by one of the term of this leader. It
%% is too rare for the worlds.
-spec older_term() -> ok.
older_term() ->
    Base = #{index => ?FIRST, term => 0, config => #{members => #{Id => member(Id, voter) || Id <- ["m1", "m2", "m3"]}, floor => 1}},
    S = kylix_consensus:new(#{id => "m1", base => Base, now => 0, seed => 1}),
    Steps = [{message, "m2", {append, 1, ?FIRST, 0, [{1, {data, "old"}}], ?FIRST, 0}}, {tick, 10000}, {message, "m3", {prevoted, 2, true}},
        {message, "m3", {voted, 2, true}}, {message, "m3", {appended, 2, true, ?FIRST + 1, 0}}],
    S1 = lists:foldl(fun(E, Acc) -> {Effects, Next} = kylix_consensus:handle(E, Acc), [] = [I || {apply, I, _} <- Effects], Next end, S, Steps),
    #{role := leader, commit := ?FIRST, last := ?FIRST + 2} = kylix_consensus:status(S1),
    {Effects, _} = kylix_consensus:handle({message, "m3", {appended, 2, true, ?FIRST + 2, 0}}, S1),
    [{?FIRST + 1, {data, "old"}}, {?FIRST + 2, noop}] = [{I, C} || {apply, I, C} <- Effects],
    ok.

%% The next leader is called only when it has everything, and until then nothing else enters. If it does not come, this one goes on.
-spec handing_over() -> ok.
handing_over() ->
    Base = #{index => ?FIRST, term => 0, config => #{members => #{Id => member(Id, voter) || Id <- ["m1", "m2", "m3"]}, floor => 1}},
    After = fun(Events, From) -> lists:foldl(fun(E, {_, Acc}) -> kylix_consensus:handle(E, Acc) end, {[], From}, Events) end,
    {_, S} = After([{tick, 10000}, {message, "m2", {prevoted, 1, true}}, {message, "m2", {voted, 1, true}}, {message, "m2", {appended, 1, true, ?FIRST + 1, 1}},
        {propose, 1, "x"}], kylix_consensus:new(#{id => "m1", base => Base, now => 0, seed => 1})),
    #{role := leader, last := ?FIRST + 2, commit := ?FIRST + 1} = kylix_consensus:status(S),
    {[], S1} = After([resign], S),
    {[{refused, 2}], S2} = After([{propose, 2, "y"}], S1),
    {Effects, S3} = After([{message, "m2", {appended, 1, true, ?FIRST + 2, 1}}], S2),
    ["m2"] = [To || {send, To, {campaign, 1}} <- Effects],
    {Again, S4} = After([{message, "m2", {appended, 1, true, ?FIRST + 2, 1}}], S3),
    [] = [To || {send, To, {campaign, _}} <- Again],
    {[{refused, 3}], _} = After([{propose, 3, "y"}], S4),
    {[{accepted, 4} | _], _} = After([{tick, 11500}, {propose, 4, "y"}], S4),
    ok.

-spec summed(#{atom() => integer()}, #{atom() => integer()}) -> #{atom() => integer()}.
summed(A, B) -> maps:merge_with(fun(_, X, Y) -> X + Y end, A, B).

-spec world(integer(), calm | wild) -> #{atom() => non_neg_integer()}.
world(Seed, Kind) ->
    _ = rand:seed(exsss, Seed),
    Ids = [name(N) || N <- lists:seq(1, 2 * rand:uniform(3) - 1)],
    Base = #{index => ?FIRST, term => 0, config => #{members => #{Id => member(Id, voter) || Id <- Ids}, floor => 1}},
    W = #{seed => Seed, kind => Kind, nodes => #{Id => started(Id, Base, true) || Id <- Ids}, net => [], cut => #{}, still => none, next => length(Ids) + 1,
        history => #{?FIRST => {noop, <<>>}}, most => ?FIRST, leaders => #{}, reads => #{}, count => #{}},
    try
        W1 = lists:foldl(fun(_, Acc) -> step(rand:uniform(1000), Acc) end, W, lists:seq(1, 4000)),
        healed(W1)
    catch C:Why:Stack -> error({seed, Seed, Kind, C, Why, Stack})
    end.

-spec name(pos_integer()) -> id().
name(N) -> <<"m", (integer_to_binary(N))/binary>>.

-spec member(id(), voter | learner) -> kylix_consensus:member().
member(Id, Role) -> #{role => Role, name => Id, address => Id}.

-spec started(id(), kylix_consensus:base(), boolean()) -> node_state().
started(Id, Base, Member) ->
    Clock = rand:uniform(1000000),
    #{core => kylix_consensus:new(#{id => Id, base => Base, now => Clock, seed => rand:uniform(1000000), keep => 10}), applied => Base.index, sum => <<>>, clock => Clock, member => Member}.

%% ------------------------------------------------------------------
%% What happens
%% ------------------------------------------------------------------

-spec step(1..1000, world()) -> world().
step(R, W) when R =< 560 -> delivered(W);
step(R, W) when R =< 830 -> ticked(rand:uniform(120), W);
step(R, W) when R =< 890 -> to_any({propose, 0, <<"c", (integer_to_binary(rand:uniform(1000000)))/binary>>}, W);
%% In half of the worlds a read is rare: it is the first after a long time that has to ask again who leads.
step(R, #{seed := Seed} = W) when R =< 975, Seed rem 2 === 0, R > 895 -> delivered(W);
step(R, W) when R =< 975 ->
    Ref = map_size(W.reads) + 1,
    to_any({read, Ref}, W#{reads := (W.reads)#{Ref => W.most}});
step(R, W) when R =< 980 -> joined(W);
step(R, W) when R =< 984 -> crashed(W);
step(R, W) when R =< 987 -> left(any(maps:keys(W.nodes)), W);
step(R, W) when R =< 990 -> to_any(resign, W);
%% The network divides, or is one again.
step(R, W) when R =< 993 -> W#{cut := #{Id => rand:uniform(2) - 1 || Id := _ <- W.nodes}, still := any([none | maps:keys(W.nodes)])};
step(R, W) when R =< 996 -> W#{cut := #{}, still := none};
%% One of them stops for a while: its clock goes on.
step(_, #{nodes := Nodes} = W) ->
    Id = any(maps:keys(Nodes)),
    done(Id, {tick, (maps:get(Id, Nodes)).clock + 4000}, W).

%% One asks to leave. In a calm world, not in the few seconds when nobody knows yet that another one ended.
-spec left(id(), world()) -> world().
left(Id, #{nodes := Nodes, kind := Kind} = W) ->
    AllThere = lists:all(fun(#{core := C}) -> [V || V <- kylix_consensus:voters(kylix_consensus:config(C)), not is_map_key(V, Nodes)] === [] end, maps:values(Nodes)),
    Kind === wild orelse AllThere ? to_any({remove, Id}, W) : W.

-spec any([T, ...]) -> T.
any(List) -> lists:nth(rand:uniform(length(List)), List).

%% Mostly to who leads: the others only refuse.
-spec to_any(kylix_consensus:event(), world()) -> world().
to_any(Event, #{nodes := Nodes} = W) ->
    Leaders = [Id || Id := #{core := C} <- Nodes, (kylix_consensus:status(C)).role === leader],
    Id = any(Leaders === [] orelse rand:uniform(10) === 1 ? maps:keys(Nodes) : Leaders),
    done(Id, Event, W).

-spec ticked(pos_integer(), world()) -> world().
ticked(Ms, #{nodes := Nodes, still := Still} = W) ->
    lists:foldl(fun(Id, #{nodes := Now} = Acc) -> done(Id, {tick, (maps:get(Id, Now)).clock + rand:uniform(2 * Ms)}, Acc) end, W, maps:keys(Nodes) -- [Still]).

-spec delivered(world()) -> world().
delivered(#{net := []} = W) -> W;
delivered(#{net := Net, cut := Cut} = W) ->
    %% Not in order, but the old ones do not stay forever.
    N = rand:uniform(min(8, length(Net))),
    {Before, [{From, To, Message} = Sent | After]} = lists:split(N - 1, Net),
    W1 = W#{net := rand:uniform(100) =< 3 ? Before ++ After ++ [Sent] : Before ++ After},
    case rand:uniform(100) =< 3 orelse maps:get(From, Cut, 0) =/= maps:get(To, Cut, 0) of
        true -> W1;
        false -> done(To, {message, From, Message}, W1)
    end.

%% A program that starts, and asks to come in.
-spec joined(world()) -> world().
joined(#{nodes := Nodes, next := Next} = W) when map_size(Nodes) < 7 ->
    Id = name(Next),
    Base = #{index => 0, term => 0, config => #{members => #{}, floor => 1}},
    asked_in(Id, W#{nodes := Nodes#{Id => started(Id, Base, false)}, next := Next + 1});
joined(#{nodes := Nodes} = W) ->
    case [Id || Id := #{member := false} <- Nodes] of [] -> W; Out -> asked_in(any(Out), W) end.

-spec asked_in(id(), world()) -> world().
asked_in(Id, W) -> to_any({join, Id, member(Id, voter)}, W).

%% Ends as with kill -9. What it had to say is lost, and its messages may be on their way. In a calm world a majority stays, and nobody
%% ends while the voters change: with one less, the change that goes on may need the one that ended.
-spec crashed(world()) -> world().
crashed(#{nodes := Nodes, kind := Kind} = W) ->
    Id = any(maps:keys(Nodes)),
    Left = maps:remove(Id, Nodes),
    Allowed = map_size(Left) > 0 andalso (Kind === wild orelse not is_changing(W) andalso lists:all(fun(#{core := C}) -> has_majority(kylix_consensus:config(C), Left) end, maps:values(Nodes))),
    Allowed ? counted(crashes, W#{nodes := Left}) : W.

-spec is_changing(world()) -> boolean().
is_changing(#{nodes := Nodes, net := Net}) ->
    [1 || {_, _, {append, _, _, _, Entries, _, _}} <- Net, {_, {config, _}} <- Entries] =/= []
        orelse [1 || #{core := C} <- maps:values(Nodes), kylix_consensus:config(C) =/= kylix_consensus:committed_config(C)] =/= [].

-spec has_majority(kylix_consensus:config(), #{id() => node_state()}) -> boolean().
has_majority(#{members := Members} = C, Nodes) ->
    Voters = kylix_consensus:voters(C),
    Members === #{} orelse 2 * length([V || V <- Voters, is_map_key(V, Nodes)]) > length(Voters).

%% ------------------------------------------------------------------
%% One member
%% ------------------------------------------------------------------

-spec done(id(), kylix_consensus:event(), world()) -> world().
done(Id, Event, #{nodes := Nodes} = W) ->
    case Nodes of
        #{Id := #{core := Core, clock := Clock} = N} ->
            {Effects, Core1} = kylix_consensus:handle(Event, Core),
            N1 = N#{core := Core1, clock := case Event of {tick, Now} -> Now; _ -> Clock end},
            lists:foldl(fun(E, Acc) -> effect(E, Id, Acc) end, W#{nodes := Nodes#{Id := N1}}, Effects);
        _ -> W
    end.

-spec effect(kylix_consensus:effect(), id(), world()) -> world().
effect({send, To, Message}, Id, #{net := Net} = W) -> W#{net := Net ++ [{Id, To, Message}]};
effect({apply, Index, Command}, Id, #{nodes := Nodes, history := History, most := Most} = W) ->
    #{Id := #{applied := Applied, sum := Sum} = N} = Nodes,
    Index = Applied + 1,
    New = crypto:hash(sha256, [Sum, term_to_binary(Command)]),
    History1 = case History of
        #{Index := {Command, New}} -> History;
        #{Index := Other} -> error({not_the_same, Index, Id, Command, Other});
        _ -> History#{Index => {Command, New}}
    end,
    Member = case Command of {config, #{members := #{Id := _}}} -> true; _ -> N.member end,
    counted(applied, W#{nodes := Nodes#{Id := N#{applied := Index, sum := New, member := Member}}, history := History1, most := max(Most, Index)});
effect({snapshot, To, #{index := Index} = Base}, Id, #{nodes := Nodes} = W) ->
    #{Id := #{applied := Index, sum := Sum, core := Core}} = Nodes,
    counted(snapshots, effect({send, To, {restore, (kylix_consensus:status(Core)).term, Base, Sum}}, Id, W));
effect({restore, #{index := Index}, Data}, Id, #{nodes := Nodes, history := History} = W) ->
    #{Index := {_, Data}} = History,
    #{Id := #{applied := Applied} = N} = Nodes,
    true = Index > Applied,
    W#{nodes := Nodes#{Id := N#{applied := Index, sum := Data}}};
effect({leader, Id}, Id, #{nodes := Nodes, leaders := Leaders} = W) ->
    #{Id := #{core := Core}} = Nodes,
    #{term := Term} = kylix_consensus:status(Core),
    case Leaders of
        #{Term := Id} -> W;
        #{Term := Other} -> error({two_leaders, Term, Id, Other});
        _ -> counted(leaders, W#{leaders := Leaders#{Term => Id}})
    end;
effect({readable, Ref, Index}, _, #{reads := Reads} = W) ->
    #{Ref := Least} = Reads,
    Index >= Least orelse error({old_read, Index, Least}),
    counted(reads, W);
%% In a calm world, not one that ended in the moment before.
effect({promote, Learner}, Id, #{nodes := Nodes, kind := Kind} = W) ->
    Allowed = rand:uniform(4) > 1 andalso (Kind === wild orelse is_map_key(Learner, Nodes)),
    Allowed ? counted(joined, done(Id, {allow, Learner}, W)) : W;
%% It starts again, as another one.
effect(gone, Id, #{nodes := Nodes} = W) -> map_size(Nodes) > 1 ? W#{nodes := maps:remove(Id, Nodes)} : W;
effect(_, _, W) -> W.

-spec counted(atom(), world()) -> world().
counted(What, #{count := Count} = W) -> W#{count := Count#{What => maps:get(What, Count, 0) + 1}}.

%% ------------------------------------------------------------------
%% The end
%% ------------------------------------------------------------------

%% Everything arrives, and nobody ends. It takes a minute: a snapshot that was lost goes again after 30 seconds, and who ended is out after 30.
-spec healed(world()) -> #{atom() => non_neg_integer()}.
healed(W) ->
    #{nodes := Nodes, count := Count} = W1 = quiet(1300, W#{cut := #{}, still := none}),
    Working = [Id || Id := #{core := C} <- Nodes, (kylix_consensus:status(C)).role === leader, kylix_consensus:committed_config(C) === kylix_consensus:config(C)],
    case W.kind of
        calm -> Working =/= [] orelse error({no_leader, #{Id => {(kylix_consensus:status(C)).select([role, term, commit, last]), kylix_consensus:voters(kylix_consensus:config(C)), kylix_consensus:voters(kylix_consensus:committed_config(C))} || Id := #{core := C} <- Nodes}});
        wild -> ok
    end,
    case Working of
        [] -> Count;
        [Leader] ->
            %% It works, and everybody in the group gets it.
            #{nodes := Last} = quiet(40, done(Leader, {propose, 0, "the last"}, W1)),
            #{Leader := #{core := C, applied := Applied, sum := Sum}} = Last,
            #{members := Members} = kylix_consensus:config(C),
            true = Applied > (maps:get(Leader, Nodes)).applied,
            [#{Id := #{applied := Applied, sum := Sum}} = Last || Id := _ <- Members],
            counted(alive, W1).count
    end.

-spec quiet(non_neg_integer(), world()) -> world().
quiet(0, W) -> W;
quiet(N, W) -> quiet(N - 1, ticked(50, drained(W))).

-spec drained(world()) -> world().
drained(#{net := []} = W) -> W;
drained(#{net := [{From, To, Message} | T]} = W) -> drained(done(To, {message, From, Message}, W#{net := T})).
