%% The provider memory of -kv: the entries are of this program, and end with it.
%%
%% Who reads goes straight to the table. What changes it goes through one process, one change at a time. If that process ends, what
%% it had is lost, and the store answers unavailable: an empty one would say that nothing was ever there.
-module(kylix_kv_memory).
-behaviour(kylix_kv_provider).
-behaviour(gen_server).
-export([options/0, open/1, close/1, capabilities/0, read/2, change/3, scan/3, watch/1, unwatch/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).

-type key() :: kylix_kv_provider:key().
-type entry() :: kylix_kv_provider:entry().
-type reason() :: kylix_kv_provider:reason().
-type memory() :: #{pid := pid(), table := ets:table()}.
-type state() :: #{table := ets:table(), max := pos_integer(), last := non_neg_integer(), watchers := #{reference() => pid()}}.
-type event() :: {put, key(), binary()} | {delete, key()}.

-define(MAX, 100000).
-define(SWEEP_MS, 10000).
-define(CALL_MS, 5000).
%% A process that does not take its messages does not fill the memory.
-define(MAX_WAITING, 10000).

-spec options() -> [atom()].
options() -> [max_entries].

-spec capabilities() -> kylix_kv_provider:capabilities().
capabilities() -> #{durable => false, shared => false, replicated => false, watch => true}.

-spec open(kylix_kv_provider:options()) -> {ok, memory()} | {error, string()}.
open(Options) ->
    {ok, Pid} = gen_server:start(?MODULE, maps:get(max_entries, Options, ?MAX), []),
    {ok, #{pid => Pid, table => gen_server:call(Pid, table)}}.

-spec close(memory()) -> ok.
close(#{pid := Pid}) -> try gen_server:stop(Pid) catch exit:_ -> ok end.

-spec read(memory(), key()) -> {ok, entry()} | {error, reason()}.
read(#{table := Table}, Key) ->
    try ets:lookup(Table, Key) of
        [{_, Entry}] -> case kylix_kv_provider:live(Entry, now_ms()) of none -> {error, not_found}; Live -> {ok, Live} end;
        [] -> {error, not_found}
    catch error:badarg -> {error, unavailable}
    end.

-spec change(memory(), key(), kylix_kv_provider:change()) -> {ok, kylix_kv_provider:version()} | {error, reason()}.
change(#{pid := Pid}, Key, Change) -> asked(Pid, {change, Key, Change}).

-spec scan(memory(), key() | none, pos_integer()) -> {ok, [{key(), entry()}], key() | none} | {error, reason()}.
scan(#{table := Table}, After, Limit) ->
    try page(Table, After === none ? ets:first(Table) : ets:next(Table, After), Limit, now_ms(), [])
    catch error:badarg -> {error, unavailable}
    end.

-spec page(ets:table(), key() | '$end_of_table', non_neg_integer(), integer(), [{key(), entry()}]) -> {ok, [{key(), entry()}], key() | none}.
page(_, '$end_of_table', _, _, Acc) -> {ok, lists:reverse(Acc), none};
page(_, _, 0, _, [{Last, _} | _] = Acc) -> {ok, lists:reverse(Acc), Last};
page(Table, Key, Left, Now, Acc) ->
    Next = ets:next(Table, Key),
    case [Live || {_, Entry} <- ets:lookup(Table, Key), Live <- [kylix_kv_provider:live(Entry, Now)], Live =/= none] of
        [Live] -> page(Table, Next, Left - 1, Now, [{Key, Live} | Acc]);
        [] -> page(Table, Next, Left, Now, Acc)
    end.

-spec watch(memory()) -> {ok, reference()} | {error, reason()}.
watch(#{pid := Pid}) -> asked(Pid, {watch, self()}).

-spec unwatch(memory(), reference()) -> ok.
unwatch(#{pid := Pid}, Watch) ->
    _ = asked(Pid, {unwatch, Watch}),
    ok.

-spec asked(pid(), {change, key(), kylix_kv_provider:change()} | {watch, pid()} | {unwatch, reference()}) -> {ok, Answer} | {error, reason()}
    when Answer :: non_neg_integer() | reference().
asked(Pid, Request) ->
    try gen_server:call(Pid, Request, ?CALL_MS)
    catch
        exit:{timeout, _} -> {error, timeout};
        exit:_ -> {error, unavailable}
    end.

%% It does not go back when somebody sets the clock.
-spec now_ms() -> integer().
now_ms() -> erlang:monotonic_time(millisecond).

%% ------------------------------------------------------------------
%% The process
%% ------------------------------------------------------------------

-spec init(pos_integer()) -> {ok, state()}.
init(Max) ->
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, #{table => ets:new(?MODULE, [ordered_set, protected, {read_concurrency, true}]), max => Max, last => 0, watchers => #{}}}.

-spec handle_call(table | tuple(), gen_server:from(), state()) -> {reply, ets:table() | {ok, non_neg_integer() | reference()} | {error, reason()}, state()}.
handle_call(table, _, S) -> {reply, S.table, S};
handle_call({watch, Pid}, _, S) ->
    Watch = monitor(process, Pid),
    {reply, {ok, Watch}, S#{watchers := S.watchers#{Watch => Pid}}};
handle_call({unwatch, Watch}, _, S) ->
    _ = demonitor(Watch, [flush]),
    {reply, {ok, 0}, S#{watchers := maps:remove(Watch, S.watchers)}};
handle_call({change, Key, Change}, _, #{table := Table, last := Last, max := Max} = S) ->
    Found = case ets:lookup(Table, Key) of [{_, Entry}] -> Entry; [] -> none end,
    case kylix_kv_provider:decide(Found, Change, now_ms(), Last + 1) of
        {write, #{value := Value} = New} ->
            Fits = Found =/= none orelse ets:info(Table, size) < Max orelse swept(S) < Max,
            case Fits of
                true ->
                    ets:insert(Table, {Key, New}),
                    {reply, {ok, Last + 1}, told({put, Key, Value}, S#{last := Last + 1})};
                false -> {reply, {error, full}, S}
            end;
        delete ->
            ets:delete(Table, Key),
            {reply, {ok, 0}, told({delete, Key}, S)};
        nothing -> {reply, {ok, 0}, S};
        {error, Why} -> {reply, {error, Why}, S}
    end.

-spec handle_cast(Msg, state()) -> {noreply, state()} when Msg :: atom().
handle_cast(_, S) -> {noreply, S}.

-spec handle_info(sweep | {'DOWN', reference(), process, pid(), Why}, state()) -> {noreply, state()} when Why :: atom() | tuple().
handle_info(sweep, S) ->
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    Ended = expired(S),
    [ets:delete(S.table, Key) || Key <- Ended],
    {noreply, lists:foldl((Key, S1) -> told({delete, Key}, S1), S, Ended)};
handle_info({'DOWN', Watch, process, _, _}, S) -> {noreply, S#{watchers := maps:remove(Watch, S.watchers)}};
handle_info(_, S) -> {noreply, S}.

-spec expired(state()) -> [key()].
expired(#{table := Table}) ->
    ets:select(Table, [{{'$1', #{expires => '$2'}}, [{is_integer, '$2'}, {'=<', '$2', now_ms()}], ['$1']}]).

%% How many there are without the ones that expired.
-spec swept(state()) -> non_neg_integer().
swept(S) ->
    [ets:delete(S.table, Key) || Key <- expired(S)],
    ets:info(S.table, size).

-spec told(event(), state()) -> state().
told(_, #{watchers := Watchers} = S) when map_size(Watchers) === 0 -> S;
told(Event, #{watchers := Watchers} = S) ->
    S#{watchers := #{Watch => Pid || Watch := Pid <- Watchers, sent(Event, Watch, Pid)}}.

-spec sent(event(), reference(), pid()) -> boolean().
sent(Event, Watch, Pid) ->
    case process_info(Pid, message_queue_len) of
        {_, N} when N < ?MAX_WAITING -> Pid ! {kylix_kv, Watch, Event}, true;
        {_, _} -> _ = demonitor(Watch, [flush]), Pid ! {kylix_kv, Watch, overflow}, false;
        undefined -> false
    end.
