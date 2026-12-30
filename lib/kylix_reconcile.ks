%% Reconciliation: takes each thing of a set to the state that it should have.
%%
%% A module says which things an event concerns (event/2) and what to do with one of them
%% (reconcile/2). This one decides when: events of the same key that arrive together are one
%% turn, a key never has two turns at the same time, and a key that fails waits longer each
%% time. An event says only that something may have changed. reconcile/2 has to read the
%% present state, so losing the content of an event, or getting it twice, does no harm.
%%
%%     init(Args) -> {ok, Ctx}            runs in the server: here one asks for the events
%%     keys(Ctx) -> [Key]                 everything there is: at the start and at each resync
%%     event(Message, Ctx) -> [Key]       the keys that a message concerns
%%     reconcile(Key, Ctx) -> ok          done
%%                          | {again, Ms} done, but look again after this time
%%                          | {error, Why} the same as failing
-module(kylix_reconcile).
-behaviour(gen_server).

-export([start_link/3, start_link/4, add/2, resync/1, settle/1, settle/2, info/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-export_type([key/0, server/0, options/0]).

-type key() :: binary() | atom() | integer() | tuple() | charlist() | map() | reference() | pid().
-type ctx() :: map() | tuple() | atom() | pid() | reference() | list() | binary() | integer().
-type reason() :: atom() | binary() | tuple() | map() | list() | integer().
-type message() :: tuple() | atom() | binary() | map() | list() | integer() | reference() | pid().
-type server() :: gen_server:server_ref().
-type options() :: #{
    workers => pos_integer(),        %% keys that may have a turn at the same time (4)
    delay => non_neg_integer(),      %% ms that an event waits for others (10)
    min_backoff => pos_integer(),    %% ms after the first failure, that doubles (100)
    max_backoff => pos_integer(),    %% and the most that it waits (30000)
    resync => timeout(),             %% ms between two readings of keys/1 (infinity)
    on_error => (key, Why: reason, Failures: pos_integer) -> ok | atom | binary | integer | tuple | map | list
}.

-callback init(Args :: ctx()) -> {ok, Ctx :: ctx()} | {stop, Why :: reason()}.
-callback keys(Ctx :: ctx()) -> [key()].
-callback event(Message :: message(), Ctx :: ctx()) -> [key()].
-callback reconcile(key(), Ctx :: ctx()) -> ok | {again, non_neg_integer()} | {error, reason()}.

-record state {
    module: module,
    ctx: ctx,
    options: map,
    queue: queue:queue(key()) = queue:new(),
    queued: #{key() => true} = #{},
    running: #{reference() => key()} = #{},
    busy: #{key() => Dirty :: boolean()} = #{},
    failures: #{key() => pos_integer()} = #{},
    timers: #{key() => reference()} = #{},
    wake: reference | undefined,
    waiting: [gen_server:from()] = [],
    turns: non_neg_integer = 0
}.

%% --- What the others call ---

-spec start_link(module(), Args, options()) -> gen_server:start_ret() when Args :: term().
start_link(Module, Args, Options) ->
    gen_server:start_link(?MODULE, {Module, Args, Options}, []).

-spec start_link(gen_server:server_name(), module(), Args, options()) -> gen_server:start_ret() when Args :: term().
start_link(Name, Module, Args, Options) ->
    gen_server:start_link(Name, ?MODULE, {Module, Args, Options}, []).

%% Give the key a turn.
-spec add(server(), key()) -> ok.
add(Server, Key) -> gen_server:cast(Server, {add, Key}).

%% Give a turn to every key.
-spec resync(server()) -> ok.
resync(Server) -> gen_server:cast(Server, resync).

%% Wait until there is nothing to do now. What waits for a time (again or a failure) does not count.
-spec settle(server()) -> ok.
settle(Server) -> settle(Server, 5000).

-spec settle(server(), timeout()) -> ok.
settle(Server, Timeout) -> gen_server:call(Server, settle, Timeout).

-spec info(server()) -> #{queued | running | failing | sleeping | turns => non_neg_integer()}.
info(Server) -> gen_server:call(Server, info).

%% --- The server ---

-spec init({module(), ctx(), options()}) -> {ok, #state{}} | {stop, reason()}.
init({Module, Args, Options0}) ->
    Options = maps:merge(#{workers => 4, delay => 10, min_backoff => 100, max_backoff => 30000,
                           resync => infinity, on_error => fun log/3}, Options0),
    case Module:init(Args) of
        {ok, Ctx} -> {ok, all(next_resync(#state{module = Module, ctx = Ctx, options = Options}))};
        {stop, Why} -> {stop, Why}
    end.

-spec handle_call(settle | info, gen_server:from(), #state{}) ->
    {noreply, #state{}} | {reply, #{queued | running | failing | sleeping | turns => non_neg_integer()}, #state{}}.
handle_call(settle, From, #state{waiting = Waiting} = S) ->
    {noreply, settled(run(S#state{waiting = [From | Waiting]}))};
handle_call(info, _From, S) ->
    {reply, #{queued => map_size(S#state.queued), running => map_size(S#state.running),
              failing => map_size(S#state.failures), sleeping => map_size(S#state.timers),
              turns => S#state.turns}, S}.

-spec handle_cast({add, key()} | resync, #state{}) -> {noreply, #state{}}.
handle_cast({add, Key}, S) -> {noreply, soon(enqueue(Key, S))};
handle_cast(resync, S) -> {noreply, all(S)}.

-spec handle_info(message(), #state{}) -> {noreply, #state{}}.
handle_info({'$kylix_reconcile', run}, S) ->
    {noreply, settled(run(S#state{wake = undefined}))};
handle_info({'$kylix_reconcile', resync}, S) ->
    {noreply, all(next_resync(S))};
handle_info({'$kylix_reconcile', Ref, Key}, #state{timers = Timers} = S) ->
    case Timers of
        #{Key := Ref} -> {noreply, soon(enqueue(Key, S))};
        #{} -> {noreply, S}
    end;
handle_info({'DOWN', Mon, process, _, Why} = Message, #state{running = Running} = S) ->
    case maps:take(Mon, Running) of
        {Key, Running1} -> {noreply, settled(run(ended(Key, Why, S#state{running = Running1})))};
        error -> {noreply, event(Message, S)}
    end;
handle_info(Message, S) -> {noreply, event(Message, S)}.

-spec event(message(), #state{}) -> #state{}.
event(Message, #state{module = Module, ctx = Ctx} = S) ->
    case Module:event(Message, Ctx) of
        [] -> S;
        Keys -> soon(lists:foldl(fun enqueue/2, S, Keys))
    end.

-spec next_resync(#state{}) -> #state{}.
next_resync(#state{options = #{resync := infinity}} = S) -> S;
next_resync(#state{options = #{resync := Every}} = S) ->
    _ = erlang:send_after(Every, self(), {'$kylix_reconcile', resync}),
    S.

-spec all(#state{}) -> #state{}.
all(#state{module = Module, ctx = Ctx} = S) ->
    soon(lists:foldl(fun enqueue/2, S, Module:keys(Ctx))).

%% --- The queue ---

%% A key that has a turn now gets another one after it, because what it read may be old.
-spec enqueue(key(), #state{}) -> #state{}.
enqueue(Key, #state{queued = Queued, busy = Busy} = S0) ->
    S = no_timer(Key, S0),
    case {Busy, Queued} of
        {#{Key := _}, _} -> S#state{busy = Busy#{Key := true}};
        {_, #{Key := _}} -> S;
        _ -> S#state{queued = Queued#{Key => true}, queue = queue:in(Key, S#state.queue)}
    end.

%% Events come in groups: the turns start a little later, once for all of them.
-spec soon(#state{}) -> #state{}.
soon(#state{wake = undefined, queued = Queued, options = #{delay := Delay}} = S) when map_size(Queued) > 0 ->
    S#state{wake = erlang:send_after(Delay, self(), {'$kylix_reconcile', run})};
soon(S) -> S.

-spec run(#state{}) -> #state{}.
run(#state{running = Running, options = #{workers := Most}} = S) when map_size(Running) >= Most -> S;
run(#state{module = Module, ctx = Ctx, queue = Queue} = S) ->
    case queue:out(Queue) of
        {empty, _} -> S;
        {{value, Key}, Queue1} ->
            {_, Mon} = spawn_monitor(fun() -> exit({'$kylix_reconcile', turn(Module, Key, Ctx)}) end),
            run(S#state{queue = Queue1, queued = maps:remove(Key, S#state.queued), turns = S#state.turns + 1,
                        running = (S#state.running)#{Mon => Key}, busy = (S#state.busy)#{Key => false}})
    end.

-spec turn(module(), key(), ctx()) -> ok | {again, non_neg_integer()} | {error, reason()}.
turn(Module, Key, Ctx) ->
    try Module:reconcile(Key, Ctx) of
        ok -> ok;
        {again, Ms} when is_integer(Ms), Ms >= 0 -> {again, Ms};
        {error, Why} -> {error, Why};
        Other -> {error, {bad_return_value, Other}}
    catch
        Class:Why:Stack -> {error, {Class, Why, Stack}}
    end.

-spec ended(key(), reason(), #state{}) -> #state{}.
ended(Key, Why, #state{busy = Busy, failures = Failures} = S0) ->
    {Dirty, Busy1} = maps:take(Key, Busy),
    S1 = S0#state{busy = Busy1},
    Good = S1#state{failures = maps:remove(Key, Failures)},
    case Why of
        {'$kylix_reconcile', {error, Reason}} -> failed(Key, Reason, S1);
        {'$kylix_reconcile', _} when Dirty -> enqueue(Key, Good);
        {'$kylix_reconcile', ok} -> Good;
        {'$kylix_reconcile', {again, Ms}} -> timer(Key, Ms, Good);
        _ -> failed(Key, Why, S1)
    end.

%% The next turn is already sure, so an event that came during this one does not bring it forward:
%% it may be the work of the turn itself, that would then fail again and again without a pause.
-spec failed(key(), reason(), #state{}) -> #state{}.
failed(Key, Why, #state{failures = Failures, options = #{min_backoff := Min, max_backoff := Max, on_error := Tell}} = S) ->
    N = maps:get(Key, Failures, 0) + 1,
    _ = try Tell(Key, Why, N) catch _:_ -> ok end,
    timer(Key, min(Max, Min bsl min(N - 1, 20)), S#state{failures = Failures#{Key => N}}).

-spec timer(key(), non_neg_integer(), #state{}) -> #state{}.
timer(Key, Ms, #state{timers = Timers} = S) ->
    Ref = make_ref(),
    _ = erlang:send_after(Ms, self(), {'$kylix_reconcile', Ref, Key}),
    S#state{timers = Timers#{Key => Ref}}.

%% The message of the timer still comes, and is ignored by its reference.
-spec no_timer(key(), #state{}) -> #state{}.
no_timer(Key, #state{timers = Timers} = S) -> S#state{timers = maps:remove(Key, Timers)}.

-spec settled(#state{}) -> #state{}.
settled(#state{waiting = [_ | _] = Waiting, queued = Queued, running = Running} = S)
  when map_size(Queued) === 0, map_size(Running) === 0 ->
    _ = [gen_server:reply(From, ok) || From <- Waiting],
    S#state{waiting = []};
settled(S) -> S.

-spec log(key(), reason(), pos_integer()) -> ok.
log(Key, Why, N) ->
    logger:warning("~tp not reconciled (~b): ~tp", [Key, N, Why]).
