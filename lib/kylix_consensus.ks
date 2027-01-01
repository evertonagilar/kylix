%% The order of the changes of a group of members, and who is in the group: the algorithm Raft, without a process, a clock or a
%% network. handle/2 gets what happened and gives what has to be done, so that a test tries thousands of orders of the messages, with
%% members that end and networks that divide (#254). kylix_cluster does the rest. docs/CLUSTER.md says why it is so.
%%
%% Nothing is written to a disk. So a member that ends does not come back: who starts again has another id, and votes as another one.
%% That is what keeps the promise of Raft that nobody votes twice in a term nor forgets what it said that it has.
%%
%%   - A change is committed when a majority of the voters has it. Only then it is applied and answered.
%%   - What was committed is in the log of every leader that comes after, in the same place.
%%   - The voters change one at a time, and only after the leader committed something in its own term: any majority of before and any
%%     of after have somebody in common.
%%   - A read waits until a majority says that this one is still the leader, and then for the changes that were committed when it came.
-module(kylix_consensus).
-export([new/1, handle/2, status/1, config/1, committed_config/1, position/1, voters/1]).
-export_type([state/0, id/0, member/0, config/0, command/0, message/0, event/0, effect/0, status/0, ref/0, base/0, options/0]).

-type id() :: binary().
-enum member_role { voter, learner }.
%% name: the one that stays when the program starts again. address: how the others get to it.
-type member() :: #{role := member_role(), name := binary(), address := binary()}.
%% floor: the smallest majority, whatever the number of voters is.
-type config() :: #{members := #{id() => member()}, floor := pos_integer()}.
-type command() :: noop | {config, config()} | {data, binary()}.
-type entry() :: {Term :: non_neg_integer(), command()}.
-type index() :: non_neg_integer().
-type ref() :: reference() | integer() | {id(), integer()}.
%% What is before the log
-type base() :: #{index := index(), term := non_neg_integer(), config := config()}.

-type message() ::
    {prevote, Term :: pos_integer(), Last :: index(), LastTerm :: non_neg_integer()}
    | {prevoted, Term :: non_neg_integer(), boolean()}
    | {vote, Term :: pos_integer(), Last :: index(), LastTerm :: non_neg_integer(), Transfer :: boolean()}
    | {voted, Term :: non_neg_integer(), boolean()}
    | {append, Term :: non_neg_integer(), Before :: index(), BeforeTerm :: non_neg_integer(), [entry()], Commit :: index(), Round :: non_neg_integer()}
    | {appended, Term :: non_neg_integer(), boolean(), Match :: index(), Round :: non_neg_integer()}
    | {restore, Term :: non_neg_integer(), base(), Data :: binary()}
    | {campaign, Term :: non_neg_integer()}
    | {gone, Term :: non_neg_integer()}.

-type event() ::
    {tick, Now :: integer()}
    | {message, From :: id(), message()}
    | {propose, ref(), binary()}
    | {read, ref()}
    | {join, id(), member()}
    | {allow, id()}
    | {remove, id()}
    %% The snapshot did not get there.
    | {uncopied, id()}
    %% To one of these, or to any other voter
    | {resign, [id()]}
    | resign
    | start.

%% accepted: it is in the log, and nobody knows yet if it stays. snapshot: the state as it is now goes to this one, that is too far
%% behind for the log. promote: this learner has everything, and becomes a voter when the event allow comes.
%% gone: this member is not of the group any more.
-type effect() ::
    {send, id(), message()}
    | {apply, index(), command()}
    | {accepted, ref()}
    | {refused, ref()}
    | {readable, ref(), index()}
    | {unreadable, ref()}
    | {snapshot, id(), base()}
    | {restore, base(), Data :: binary()}
    | {leader, id() | none}
    | {promote, id()}
    | gone.

-enum role { follower, prevoting, candidate, leader }.
%% told: until where it was said that everything is committed. flight: the last index of what was sent and has no answer yet, and when. copy: when a snapshot went. asked: when promote was said.
-type peer() :: #{next := index(), match := index(), heard := integer(), round := non_neg_integer(), told := index(), flight := none | {index(), integer()},
    copy := none | integer(), asked := none | integer()}.
-type state() :: #{
    id := id(), now := integer(), rand := rand:state(),
    term := non_neg_integer(), vote := none | id(), role := role(), leader := none | id(),
    log := #{index() => entry()}, last := index(), commit := index(), base := base(), bytes := non_neg_integer(),
    %% The ones of the log, the newest first. What is there is valid, committed or not.
    configs := [{index(), config()}],
    heard := integer(), deadline := integer(), votes := #{id() => true},
    peers := #{id() => peer()}, beat := integer(),
    %% Reads: the ones that wait for the answers of a round, and the ones that came later and need the next.
    round := non_neg_integer(), open := none | {index(), [ref()]}, waiting := [ref()],
    %% Who takes the place of this leader, until when that is waited for, and if it was called. In the meantime the log does not grow:
    %% nobody votes for one that has less.
    handing := none | {id(), Until :: integer(), Called :: boolean()},
    keep := pos_integer(),
    out := [effect()]
}.
%% keep: how many of the log stay, for who is a little late.
-type options() :: #{id := id(), base := base(), now := integer(), seed := integer(), keep => pos_integer()}.
-type status() :: #{role := role(), leader := none | id(), term := non_neg_integer(), commit := index(), last := index(), first := index(), log_bytes := non_neg_integer(), quorum := pos_integer()}.

-define(BEAT_MS, 250).
-define(ELECTION_MS, 1500).
%% Without an answer, what was sent goes again.
-define(FLIGHT_MS, 1000).
-define(COPY_MS, 30000).
-define(DEAD_MS, 30000).
-define(MAX_VOTERS, 7).
-define(BATCH, 500).
-define(BATCH_BYTES, 1048576).
-define(KEEP, 5000).
-define(KEEP_BYTES, 8388608).

-spec new(options()) -> state().
new(#{id := Id, base := Base, now := Now, seed := Seed} = Options) ->
    wait_again(#{id => Id, now => Now, rand => rand:seed_s(exsss, Seed), term => Base.term, vote => none, role => follower, leader => none,
        log => #{}, last => Base.index, commit => Base.index, base => Base, bytes => 0, configs => [], heard => Now - ?ELECTION_MS, deadline => Now, votes => #{},
        peers => #{}, beat => Now, round => 0, open => none, waiting => [], handing => none, keep => maps:get(keep, Options, ?KEEP), out => []}).

%% The effects are in the order in which they have to be done.
-spec handle(event(), state()) -> {[effect()], state()}.
handle(Event, S) ->
    #{out := Out} = S1 = handled(Event, S),
    {lists:reverse(Out), S1#{out := []}}.

-spec status(state()) -> status().
status(#{role := Role, leader := Leader, term := Term, commit := Commit, last := Last, base := Base, bytes := Bytes} = S) ->
    #{role => Role, leader => Leader, term => Term, commit => Commit, last => Last, first => Base.index + 1, log_bytes => Bytes, quorum => quorum(config(S))}.

%% The newest one, that is valid from when it is in the log.
-spec config(state()) -> config().
config(#{configs := [{_, C} | _]}) -> C;
config(#{base := Base}) -> Base.config.

-spec committed_config(state()) -> config().
committed_config(#{configs := Cs, commit := Commit, base := Base}) ->
    case [C || {I, C} <- Cs, I =< Commit] of [C | _] -> C; [] -> Base.config end.

%% Where a snapshot of now is.
-spec position(state()) -> base().
position(#{commit := Commit} = S) -> #{index => Commit, term => term_at(Commit, S), config => committed_config(S)}.

-spec voters(config()) -> [id()].
voters(#{members := Members}) -> [Id || Id := #{role := voter} <- Members].

-spec quorum(config()) -> pos_integer().
quorum(#{floor := Floor} = C) -> max(Floor, length(voters(C)) div 2 + 1).

%% ------------------------------------------------------------------
%% What happens
%% ------------------------------------------------------------------

-spec handled(event(), state()) -> state().
handled({tick, Now}, S) -> ticked(S#{now := max(Now, S.now)});
handled({message, From, Message}, S) -> received(Message, From, S);
handled({propose, Ref, Data}, #{role := leader} = S) ->
    is_handing(S) ? effect({refused, Ref}, S) : appended({data, Data}, effect({accepted, Ref}, S));
handled({propose, Ref, _}, S) -> effect({refused, Ref}, S);
handled({read, Ref}, #{role := leader, waiting := Waiting} = S) -> next_round(S#{waiting := [Ref | Waiting]});
handled({read, Ref}, S) -> effect({unreadable, Ref}, S);
handled({join, Id, Member}, S) ->
    #{members := Members} = C = config(S),
    case can_change(S) andalso not is_map_key(Id, Members) of
        true -> changed(C#{members := Members#{Id => Member#{role := learner}}}, S);
        false -> S
    end;
handled({allow, Id}, S) ->
    #{members := Members} = C = config(S),
    case can_change(S) andalso Members of
        #{Id := #{role := learner} = Member} ->
            length(voters(C)) < ?MAX_VOTERS ? changed(C#{members := Members#{Id := Member#{role := voter}}}, S) : S;
        _ -> S
    end;
handled({remove, Id}, S) ->
    case can_change(S) andalso is_map_key(Id, config(S).members) of
        true when Id =:= S.id -> resigned(voters(config(S)), S);
        true -> works_without(Id, S) ? without(Id, S) : S;
        false -> S
    end;
handled({uncopied, Id}, #{peers := Peers, now := Now} = S) ->
    case Peers of
        #{Id := #{copy := Sent} = P} when Sent =/= none -> S#{peers := Peers#{Id := P#{copy := min(Sent, Now - ?COPY_MS + ?FLIGHT_MS)}}};
        _ -> S
    end;
handled(resign, S) -> handled({resign, voters(config(S))}, S);
handled({resign, Among}, #{role := leader} = S) -> resigned(Among, S);
handled({resign, _}, S) -> S;
%% The first one of a group has nobody to wait for.
handled(start, #{id := Id} = S) -> voters(config(S)) =:= [Id] ? prevote(S) : S.

%% One at a time, and not before this leader knows what is committed.
-spec can_change(state()) -> boolean().
can_change(#{role := leader, term := Term, commit := Commit, configs := Cs} = S) ->
    not is_handing(S) andalso term_at(Commit, S) =:= Term andalso (Cs =:= [] orelse element(1, hd(Cs)) =< Commit);
can_change(_) -> false.

-spec changed(config(), state()) -> state().
changed(C, S) -> appended({config, C}, S).

%% Not when the ones that stay are not enough, as when another one just ended: the group would stop, and with this one it works.
-spec works_without(id(), state()) -> boolean().
works_without(Id, S) ->
    #{members := Members} = C = config(S),
    length(active(S) -- [Id]) >= quorum(C#{members := maps:remove(Id, Members)}).

-spec without(id(), state()) -> state().
without(Id, S) ->
    C = config(S),
    changed(C#{members := maps:remove(Id, C.members)}, S).

%% Who has the most takes its place, when it has everything.
-spec resigned([id()], state()) -> state().
resigned(Among, #{id := Id, peers := Peers, now := Now} = S) ->
    Ready = lists:sort([{P.match, V} || V <- voters(config(S)), V =/= Id, lists:member(V, Among), #{V := P} <- [Peers], Now - P.heard < ?ELECTION_MS]),
    case is_handing(S) orelse Ready =:= [] of
        true -> S;
        false -> hands(S#{handing := {element(2, lists:last(Ready)), Now + ?ELECTION_MS, false}})
    end.

-spec is_handing(state()) -> boolean().
is_handing(#{handing := {_, Until, _}, now := Now}) -> Now < Until;
is_handing(_) -> false.

%% It answers with a vote of a later term.
-spec hands(state()) -> state().
hands(#{role := leader, handing := {To, Until, false}, peers := Peers, last := Last, term := Term, now := Now} = S) when Now < Until ->
    case Peers of
        #{To := #{match := Last}} -> send(To, {campaign, Term}, S#{handing := {To, Until, true}});
        _ -> S
    end;
hands(S) -> S.

%% ------------------------------------------------------------------
%% Time
%% ------------------------------------------------------------------

-spec ticked(state()) -> state().
ticked(#{role := leader, now := Now, beat := Beat} = S) ->
    case has_majority(S) of
        true ->
            S1 = cleaned(S),
            Now - Beat >= ?BEAT_MS ? lists:foldl(fun asked_again/2, beaten(S1), maps:keys(S1.peers)) : S1;
        false -> alone(S)
    end;
ticked(#{now := Now, deadline := Deadline, id := Id} = S) when Now >= Deadline ->
    S1 = led_by(none, wait_again(S)),
    %% Who does not vote waits for somebody to call it.
    lists:member(Id, voters(config(S1))) ? prevote(S1) : S1#{role := follower};
ticked(S) -> S.

%% Each time another one, so that two of them do not go on together.
-spec wait_again(state()) -> state().
wait_again(#{now := Now, rand := Rand} = S) ->
    {More, Rand1} = rand:uniform_s(?ELECTION_MS, Rand),
    S#{deadline := Now + ?ELECTION_MS + More, rand := Rand1}.

-spec active(state()) -> [id()].
active(#{id := Id, peers := Peers, now := Now} = S) ->
    [V || V <- voters(config(S)), V =:= Id orelse heard_of(V, Peers, Now)].

-spec heard_of(id(), #{id() => peer()}, integer()) -> boolean().
heard_of(Id, Peers, Now) -> case Peers of #{Id := #{heard := Heard}} -> Now - Heard < 2 * ?ELECTION_MS; _ -> false end.

-spec has_majority(state()) -> boolean().
has_majority(S) -> length(active(S)) >= quorum(config(S)).

%% A leader without a majority leaves. But of an even number, a half with the leader is a majority of one voter less: the one that
%% does not answer goes out of the group. Alone, that one cannot make a majority of before, so there are never two.
-spec alone(state()) -> state().
alone(#{peers := Peers} = S) ->
    C = config(S),
    Active = active(S),
    Smaller = max(C.floor, (length(voters(C)) - 1) div 2 + 1),
    case can_change(S) andalso length(Active) >= Smaller of
        true ->
            [{_, Id} | _] = lists:sort([{(maps:get(V, Peers)).heard, V} || V <- voters(C) -- Active]),
            without(Id, S);
        false ->
            case undone(S) of
                none -> follows(S.term, none, S);
                Before -> changed(Before, S)
            end
    end.

%% A voter that ended as it came in, before the group with it was committed: the group is as it was. A majority of the voters with it
%% and one of the voters without it have somebody in common, so this is as safe as one change at a time.
-spec undone(state()) -> config() | none.
undone(#{configs := [{Index, New} | _], commit := Commit, term := Term} = S) when Index > Commit ->
    #{members := Members} = Before = committed_config(S),
    Active = active(S),
    case {term_at(Commit, S), voters(New) -- voters(Before), voters(Before) -- voters(New)} of
        {Term, [Id], []} ->
            Enough = length([V || V <- voters(Before), lists:member(V, Active)]) >= quorum(Before),
            Enough andalso not lists:member(Id, Active) ? Before#{members := maps:remove(Id, Members)} : none;
        _ -> none
    end;
undone(_) -> none.

%% The ones that nobody heard for a long time
-spec cleaned(state()) -> state().
cleaned(#{peers := Peers, now := Now} = S) ->
    case [Id || Id := #{heard := Heard} <- Peers, Now - Heard >= ?DEAD_MS] of
        [Id | _] -> can_change(S) andalso is_map_key(Id, config(S).members) andalso works_without(Id, S) ? without(Id, S) : S;
        [] -> S
    end.

%% ------------------------------------------------------------------
%% Elections
%% ------------------------------------------------------------------

%% First it asks if it would win: who was away from the others does not make the term grow, that would take the leader away.
-spec prevote(state()) -> state().
prevote(#{id := Id, term := Term} = S) ->
    elected(to_voters({prevote, Term + 1, S.last, term_at(S.last, S)}, S#{role := prevoting, votes := #{Id => true}})).

-spec campaign(Transfer :: boolean(), state()) -> state().
campaign(Transfer, #{id := Id, term := Term} = S) ->
    S1 = wait_again(S#{role := candidate, term := Term + 1, vote := Id, votes := #{Id => true}}),
    elected(to_voters({vote, Term + 1, S.last, term_at(S.last, S), Transfer}, led_by(none, S1))).

-spec elected(state()) -> state().
elected(#{votes := Votes, role := Role} = S) ->
    C = config(S),
    case length([V || V <- voters(C), is_map_key(V, Votes)]) >= quorum(C) of
        true when Role =:= prevoting -> campaign(false, S);
        true -> leads(S);
        false -> S
    end.

-spec leads(state()) -> state().
leads(#{id := Id, now := Now} = S) ->
    S1 = led_by(Id, S#{role := leader, peers := #{}, votes := #{}, open := none, waiting := [], handing := none, beat := Now}),
    appended(noop, S1).

%% Follows the leader of this term, if it is known.
-spec follows(non_neg_integer(), id() | none, state()) -> state().
follows(Term, Leader, #{term := Own, open := Open, waiting := Waiting} = S) ->
    Reads = Waiting ++ (case Open of {_, Refs} -> Refs; none -> [] end),
    S1 = lists:foldl(fun(Ref, Acc) -> effect({unreadable, Ref}, Acc) end, S, Reads),
    S2 = S1#{term := Term, vote := Term > Own ? none : S.vote, role := follower, peers := #{}, votes := #{}, open := none, waiting := [], handing := none},
    led_by(Leader, S2).

-spec led_by(id() | none, state()) -> state().
led_by(Leader, #{leader := Leader} = S) -> S;
led_by(Leader, S) -> effect({leader, Leader}, S#{leader := Leader}).

%% There is a leader, and it was here a moment ago.
-spec is_led(state()) -> boolean().
is_led(#{role := leader}) -> true;
is_led(#{leader := Leader, heard := Heard, now := Now}) -> Leader =/= none andalso Now - Heard < ?ELECTION_MS.

-spec has_as_much(index(), non_neg_integer(), state()) -> boolean().
has_as_much(Last, LastTerm, #{last := Own} = S) -> {LastTerm, Last} >= {term_at(Own, S), Own}.

%% ------------------------------------------------------------------
%% Messages
%% ------------------------------------------------------------------

-spec received(message(), id(), state()) -> state().
received({prevote, Term, Last, LastTerm}, From, #{term := Own} = S) ->
    case S.role =:= leader andalso is_stranger(From, S) of
        true -> send(From, {gone, Own}, S);
        false ->
            Yes = Term > Own andalso not is_led(S) andalso has_as_much(Last, LastTerm, S),
            send(From, {prevoted, Yes ? Term : Own, Yes}, S)
    end;
received({prevoted, Term, true}, From, #{role := prevoting, term := Own, votes := Votes} = S) when Term =:= Own + 1 -> elected(S#{votes := Votes#{From => true}});
received({prevoted, Term, false}, _, #{term := Own} = S) when Term > Own -> follows(Term, none, S);
received({prevoted, _, _}, _, S) -> S;

received({vote, Term, Last, LastTerm, Transfer}, From, #{term := Own} = S) ->
    case Term < Own orelse (not Transfer andalso is_led(S)) of
        true -> send(From, {voted, Own, false}, S);
        false ->
            #{vote := Vote} = S1 = Term > Own ? follows(Term, none, S) : S,
            case (Vote =:= none orelse Vote =:= From) andalso has_as_much(Last, LastTerm, S1) of
                true -> send(From, {voted, Term, true}, wait_again(S1#{vote := From}));
                false -> send(From, {voted, Term, false}, S1)
            end
    end;
received({voted, Term, true}, From, #{role := candidate, term := Term, votes := Votes} = S) -> elected(S#{votes := Votes#{From => true}});
received({voted, Term, _}, _, #{term := Own} = S) when Term > Own -> follows(Term, none, S);
received({voted, _, _}, _, S) -> S;

received({append, Term, _, _, _, _, _}, From, #{term := Own} = S) when Term < Own -> send(From, {appended, Own, false, 0, 0}, S);
received({append, Term, Before, BeforeTerm, Entries, Commit, Round}, From, S) ->
    S1 = heard_leader(Term, From, S),
    #{commit := Has} = S1,
    %% What was committed here is the same in every leader.
    case Before =< Has orelse (Before =< S1.last andalso term_at(Before, S1) =:= BeforeTerm) of
        true ->
            S2 = stored(Before + 1, Entries, S1),
            End = Before + length(Entries),
            S3 = commits(min(Commit, End), S2),
            send(From, {appended, Term, true, max(End, Has), Round}, S3);
        false -> send(From, {appended, Term, false, Has, Round}, S1)
    end;
received({appended, Term, _, _, _}, _, #{term := Own} = S) when Term > Own -> follows(Term, none, S);
received({appended, Term, Yes, Match, Round}, From, #{role := leader, term := Term, peers := Peers, now := Now} = S) ->
    case Peers of
        #{From := P} ->
            Heard = P#{heard := Now, round := max(Round, P.round)},
            P1 = Yes ? advanced(Match, Heard) : Heard#{next := max(Heard.match, Match) + 1, flight := none},
            hands(told_now(From, confirmed(asked_again(From, majority_has(more(From, S#{peers := Peers#{From := P1}}))))));
        _ -> S
    end;
received({appended, _, _, _, _}, _, S) -> S;

received({restore, Term, _, _}, From, #{term := Own} = S) when Term < Own -> send(From, {appended, Own, false, 0, 0}, S);
received({restore, Term, #{index := Index, term := IndexTerm} = Base, Data}, From, S) ->
    #{commit := Commit, last := Last} = S1 = heard_leader(Term, From, S),
    S2 = if
        Index =< Commit -> S1;
        %% It has them: what comes after stays too, because this one said that it had it.
        Index =< Last -> term_at(Index, S1) =:= IndexTerm ? commits(Index, S1) : restored(Base, Data, S1);
        true -> restored(Base, Data, S1)
    end,
    send(From, {appended, Term, true, S2.commit, 0}, S2);

received({campaign, Term}, _, #{term := Term, id := Id, role := follower} = S) -> lists:member(Id, voters(config(S))) ? campaign(true, S) : S;
received({campaign, _}, _, S) -> S;
received({gone, Term}, _, #{term := Own, role := Role} = S) when Term >= Own, Role =/= leader -> effect(gone, S);
received({gone, _}, _, S) -> S.

-spec is_stranger(id(), state()) -> boolean().
is_stranger(Id, S) -> not is_map_key(Id, config(S).members) andalso not is_map_key(Id, committed_config(S).members).

-spec heard_leader(non_neg_integer(), id(), state()) -> state().
heard_leader(Term, From, #{now := Now} = S) ->
    S1 = Term > S.term orelse S.role =/= follower ? follows(Term, From, S) : led_by(From, S),
    wait_again(S1#{heard := Now}).

-spec restored(base(), binary(), state()) -> state().
restored(#{index := Index} = Base, Data, S) ->
    effect({restore, Base, Data}, S#{log := #{}, bytes := 0, last := Index, commit := Index, base := Base, configs := []}).

%% ------------------------------------------------------------------
%% The log
%% ------------------------------------------------------------------

-spec term_at(index(), state()) -> non_neg_integer().
term_at(Index, #{log := Log, base := #{index := First, term := FirstTerm}}) ->
    case Log of
        #{Index := {Term, _}} -> Term;
        _ when Index =:= First -> FirstTerm;
        _ -> 0
    end.

-spec size_of(command()) -> pos_integer().
size_of({data, Data}) -> byte_size(Data) + 64;
size_of(_) -> 256.

-spec added(entry(), state()) -> state().
added({_, Command} = Entry, #{log := Log, last := Last, bytes := Bytes, configs := Cs} = S) ->
    S#{log := Log#{Last + 1 => Entry}, last := Last + 1, bytes := Bytes + size_of(Command),
        configs := case Command of {config, C} -> [{Last + 1, C} | Cs]; _ -> Cs end}.

%% Of a leader. What this one has and the leader does not was never committed.
-spec stored(index(), [entry()], state()) -> state().
stored(_, [], S) -> S;
stored(Index, [{Term, _} = Entry | T], #{commit := Commit, last := Last} = S) ->
    if
        Index =< Commit -> stored(Index + 1, T, S);
        Index > Last -> stored(Index + 1, T, added(Entry, S));
        true -> stored(Index + 1, T, term_at(Index, S) =:= Term ? S : added(Entry, cut(Index, S)))
    end.

-spec cut(index(), state()) -> state().
cut(Index, #{log := Log, last := Last, bytes := Bytes, configs := Cs} = S) ->
    Out = lists:seq(Index, Last),
    Less = lists:sum([size_of(element(2, maps:get(I, Log))) || I <- Out]),
    S#{log := maps:without(Out, Log), last := Index - 1, bytes := Bytes - Less, configs := [E || {I, _} = E <- Cs, I < Index]}.

-spec commits(index(), state()) -> state().
commits(Index, #{commit := Commit} = S) when Index =< Commit -> S;
commits(Index, #{commit := Commit, log := Log} = S) ->
    S1 = lists:foldl(fun(I, Acc) -> effect({apply, I, element(2, maps:get(I, Log))}, Acc) end, S, lists:seq(Commit + 1, Index)),
    shorter(S1#{commit := Index}).

%% The oldest go away, when there are twice as many as what stays.
-spec shorter(state()) -> state().
shorter(#{commit := Commit, base := #{index := First}, bytes := Bytes, log := Log, keep := Keep} = S) when Commit - First > 2 * Keep; Bytes > 2 * ?KEEP_BYTES ->
    Until = kept_from(Commit, max(First, Commit - Keep), 0, Log),
    Base = #{index => Until, term => term_at(Until, S), config => case [C || {I, C} <- S.configs, I =< Until] of [C | _] -> C; [] -> S.base.config end},
    Out = lists:seq(First + 1, Until),
    Less = lists:sum([size_of(element(2, maps:get(I, Log))) || I <- Out]),
    S#{base := Base, log := maps:without(Out, Log), bytes := Bytes - Less, configs := [E || {I, _} = E <- S.configs, I > Until]};
shorter(S) -> S.

-spec kept_from(index(), index(), non_neg_integer(), #{index() => entry()}) -> index().
kept_from(Index, Least, _, _) when Index =< Least -> Least;
kept_from(Index, Least, Bytes, Log) ->
    More = Bytes + size_of(element(2, maps:get(Index, Log))),
    More > ?KEEP_BYTES ? Index : kept_from(Index - 1, Least, More, Log).

%% ------------------------------------------------------------------
%% The leader
%% ------------------------------------------------------------------

-spec appended(command(), state()) -> state().
appended(Command, #{term := Term} = S) ->
    S1 = with_peers(added({Term, Command}, S)),
    majority_has(lists:foldl(fun more/2, S1, maps:keys(S1.peers))).

%% The ones of the newest config, and only them
-spec with_peers(state()) -> state().
with_peers(#{id := Id, peers := Peers, now := Now, last := Last} = S) ->
    New = #{next => Last, match => 0, heard => Now, round => 0, told => 0, flight => none, copy => none, asked => none},
    S#{peers := #{M => maps:get(M, Peers, New) || M := _ <- config(S).members, M =/= Id}}.

-spec advanced(index(), peer()) -> peer().
advanced(Match, #{match := Before, next := Next, flight := Flight, copy := Copy} = P) ->
    P#{match := max(Match, Before), next := max(Match + 1, Next),
        flight := case Flight of {Last, _} when Match < Last -> Flight; _ -> none end,
        copy := Match > Before ? none : Copy}.

%% What this one does not have, if there is something, and it is not on its way
-spec more(id(), state()) -> state().
more(Id, #{peers := Peers, last := Last, now := Now, base := Base} = S) ->
    case Peers of
        #{Id := #{flight := {_, Sent}}} when Now - Sent < ?FLIGHT_MS -> S;
        #{Id := #{next := Next}} when Next > Last -> S;
        #{Id := #{next := Next, copy := Copy} = P} when Next =< Base.index ->
            case Copy =:= none orelse Now - Copy > ?COPY_MS of
                true -> effect({snapshot, Id, position(S)}, S#{peers := Peers#{Id := P#{copy := Now}}});
                false -> S
            end;
        #{Id := #{next := Next} = P} ->
            Entries = batch(Next, S),
            append(Id, Next - 1, Entries, S#{peers := Peers#{Id := P#{flight := {Next + length(Entries) - 1, Now}}}});
        _ -> S
    end.

-spec batch(index(), state()) -> [entry()].
batch(Next, #{log := Log, last := Last}) -> batch(Next, min(Last, Next + ?BATCH - 1), 0, Log).

-spec batch(index(), index(), non_neg_integer(), #{index() => entry()}) -> [entry()].
batch(Index, Until, Bytes, _) when Index > Until; Bytes > ?BATCH_BYTES -> [];
batch(Index, Until, Bytes, Log) ->
    #{Index := {_, Command} = Entry} = Log,
    [Entry | batch(Index + 1, Until, Bytes + size_of(Command), Log)].

-spec append(id(), index(), [entry()], state()) -> state().
append(Id, Before, Entries, #{term := Term, commit := Commit, round := Round, peers := Peers} = S) ->
    #{Id := #{told := Told} = P} = Peers,
    Told1 = max(Told, min(Commit, Before + length(Entries))),
    send(Id, {append, Term, Before, term_at(Before, S), Entries, Commit, Round}, S#{peers := Peers#{Id := P#{told := Told1}}}).

%% Its answer came after the change was committed with the answers of others.
-spec told_now(id(), state()) -> state().
told_now(Id, #{role := leader, peers := Peers, commit := Commit} = S) ->
    case Peers of #{Id := #{match := Match, told := Told}} when min(Commit, Match) > Told -> append(Id, Match, [], S); _ -> S end;
told_now(_, S) -> S.

%% Says who the leader is, what is committed, and that this round is being asked. What everybody has is a place that serves always.
-spec beaten(state()) -> state().
beaten(#{peers := Peers, now := Now, base := Base} = S) ->
    maps:fold(fun(Id, #{match := Match}, Acc) -> append(Id, Match >= Base.index ? Match : 0, [], more(Id, Acc)) end, S#{beat := Now}, Peers).

-spec majority_has(state()) -> state().
majority_has(#{id := Id, last := Last, peers := Peers, term := Term, commit := Commit} = S) ->
    C = config(S),
    Has = lists:sort(fun erlang:'>='/2, [V =:= Id ? Last : (maps:get(V, Peers)).match || V <- voters(C)]),
    Quorum = quorum(C),
    case length(Has) >= Quorum andalso lists:nth(Quorum, Has) of
        %% One of a term before is committed only by one of this term that comes after it.
        Index when is_integer(Index), Index > Commit ->
            case term_at(Index, S) =:= Term of
                true ->
                    S1 = commits(Index, S),
                    %% The others get to know it now, and not with the next beat: their reads wait for it.
                    next_round(left(beaten(S1)));
                false -> S
            end;
        _ -> S
    end.

%% A leader that is not in the group any more, after that was committed
-spec left(state()) -> state().
left(#{id := Id} = S) -> is_map_key(Id, committed_config(S).members) ? S : effect(gone, follows(S.term, none, S)).

%% ------------------------------------------------------------------
%% Reads, and who becomes a voter
%% ------------------------------------------------------------------

-spec next_round(state()) -> state().
next_round(#{role := leader, open := none, waiting := [_ | _] = Refs, round := Round, commit := Commit, term := Term} = S) ->
    case term_at(Commit, S) =:= Term of
        true -> confirmed(beaten(S#{open := {Commit, Refs}, waiting := [], round := Round + 1}));
        %% It does not know yet what is committed.
        false -> S
    end;
next_round(S) -> S.

-spec confirmed(state()) -> state().
confirmed(#{role := leader, id := Id, open := {Index, Refs}, round := Round, peers := Peers} = S) ->
    C = config(S),
    case length([V || V <- voters(C), V =:= Id orelse (maps:get(V, Peers)).round >= Round]) >= quorum(C) of
        true -> next_round(lists:foldl(fun(Ref, Acc) -> effect({readable, Ref, Index}, Acc) end, S#{open := none}, lists:reverse(Refs)));
        false -> S
    end;
confirmed(S) -> S.

-spec asked_again(id(), state()) -> state().
asked_again(Id, #{role := leader, peers := Peers, commit := Commit, now := Now} = S) ->
    C = config(S),
    case {Peers, C.members} of
        {#{Id := #{match := Match, asked := Asked, heard := Heard} = P}, #{Id := #{role := learner}}}
          when Match >= Commit, Commit > 0, Now - Heard < ?ELECTION_MS, Asked =:= none orelse Now - Asked >= ?FLIGHT_MS ->
            case can_change(S) andalso length(voters(C)) < ?MAX_VOTERS of
                true -> effect({promote, Id}, S#{peers := Peers#{Id := P#{asked := Now}}});
                false -> S
            end;
        _ -> S
    end;
asked_again(_, S) -> S.

%% ------------------------------------------------------------------

-spec to_voters(message(), state()) -> state().
to_voters(Message, #{id := Id} = S) -> lists:foldl(fun(V, Acc) -> send(V, Message, Acc) end, S, voters(config(S)) -- [Id]).

-spec send(id(), message(), state()) -> state().
send(To, Message, S) -> effect({send, To, Message}, S).

-spec effect(effect(), state()) -> state().
effect(Effect, #{out := Out} = S) -> S#{out := [Effect | Out]}.
