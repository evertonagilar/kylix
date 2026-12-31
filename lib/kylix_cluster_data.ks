%% The entries that each member of a group has (#254), and how a committed change makes them others. The same changes in the same order
%% make the same entries in all of the members: nothing here asks the time, nor anything else, of this program.
%%
%% The time is the one that the leader wrote in the change. What expired is not there for who reads, and leaves the memory with a
%% change of its own.
-module(kylix_cluster_data).
-export([new/1, delete/1, apply/3, read/4, page/5, change/6, sweep/1, needs_sweep/1, clock/1, copy/1, restore/2, sizes/1, table/1]).
-export_type([data/0, request_id/0, done/0, event/0]).

-type key() :: kylix_kv_provider:key().
-type entry() :: kylix_kv_provider:entry().
-type version() :: kylix_kv_provider:version().
-type result() :: {ok, version()} | {error, kylix_kv_provider:reason()}.
%% The member that asked, and a number that it does not use again.
-type request_id() :: {Member :: binary(), pos_integer()}.
%% Until: when the answer of a request is not kept any more, and the request, if it comes then, is refused.
-type done() :: #{request_id() => {Until :: integer(), result()}}.
%% {Space, Key}, value, version, end. The space is of a store.
-opaque data() :: #{table := ets:table(), clock := integer(), done := done(), counts := #{binary() => pos_integer()}, bytes := non_neg_integer()}.
-type event() :: {Space :: binary(), {put, key(), binary()} | {delete, key()}}.
-type command() ::
    {change, request_id(), Until :: integer(), Stamp :: integer(), Limits :: {MaxEntries :: pos_integer(), MaxBytes :: pos_integer()}, Space :: binary(), key(), kylix_kv_provider:change()}
    | {sweep, Stamp :: integer()}.

-define(FORMAT, 1).
%% Of a row besides its key and value
-define(ROW, 100).

-spec new(Clock :: integer()) -> data().
new(Clock) -> #{table => ets:new(?MODULE, [ordered_set, protected, {read_concurrency, true}]), clock => Clock, done => #{}, counts => #{}, bytes => 0}.

-spec delete(data()) -> ok.
delete(#{table := Table}) -> ets:delete(Table), ok.

-spec table(data()) -> ets:table().
table(#{table := Table}) -> Table.

%% Of the last change. It does not go back.
-spec clock(data()) -> integer().
clock(#{clock := Clock}) -> Clock.

-spec sizes(data()) -> #{entries := non_neg_integer(), bytes := non_neg_integer(), done := non_neg_integer()}.
sizes(#{table := Table, bytes := Bytes, done := Done}) -> #{entries => ets:info(Table, size), bytes => Bytes, done => map_size(Done)}.

%% ------------------------------------------------------------------
%% Reading, by any process. Clock: the time of the group, now.
%% ------------------------------------------------------------------

-spec read(ets:table(), Space :: binary(), key(), Clock :: integer()) -> {ok, entry()} | {error, not_found}.
read(Table, Space, Key, Clock) ->
    case ets:lookup(Table, {Space, Key}) of
        [{_, Value, Version, Ends}] when Ends =:= none; Ends > Clock -> {ok, #{value => Value, version => Version, expires => Ends}};
        _ -> {error, not_found}
    end.

-spec page(ets:table(), Space :: binary(), After :: key() | none, Limit :: pos_integer(), Clock :: integer()) -> {ok, [{key(), entry()}], key() | none}.
page(Table, Space, After, Limit, Clock) ->
    paged(Table, Space, ets:next(Table, After =:= none ? {Space, <<>>} : {Space, After}), Limit, Clock, []).

-spec paged(ets:table(), binary(), {binary(), key()} | '$end_of_table', non_neg_integer(), integer(), [{key(), entry()}]) -> {ok, [{key(), entry()}], key() | none}.
paged(Table, Space, {Space, Key} = At, Left, Clock, Acc) ->
    case Left of
        0 -> [{Last, _} | _] = Acc, {ok, lists:reverse(Acc), Last};
        _ ->
            Next = ets:next(Table, At),
            case read(Table, Space, Key, Clock) of
                {ok, Entry} -> paged(Table, Space, Next, Left - 1, Clock, [{Key, Entry} | Acc]);
                {error, not_found} -> paged(Table, Space, Next, Left, Clock, Acc)
            end
    end;
paged(_, _, _, _, _, Acc) -> {ok, lists:reverse(Acc), none}.

%% ------------------------------------------------------------------
%% The changes
%% ------------------------------------------------------------------

-spec change(request_id(), Until :: integer(), Stamp :: integer(), {pos_integer(), pos_integer()}, {Space :: binary(), key()}, kylix_kv_provider:change()) -> binary().
change(Id, Until, Stamp, Limits, {Space, Key}, Change) -> term_to_binary({change, Id, Until, Stamp, Limits, Space, Key, Change}).

-spec sweep(Stamp :: integer()) -> binary().
sweep(Stamp) -> term_to_binary({sweep, Stamp}).

%% Index: where the change is in the order of the group, that is the version of what it writes. The same request may come twice, when who
%% asked did not get the answer: the second one has the answer of the first, and changes nothing.
-spec apply(Index :: pos_integer(), binary(), data()) -> {none | {request_id(), result()}, [event()], data()}.
apply(Index, Bytes, #{clock := Before, done := Done} = D) ->
    %% Of this group, that made it.
    Command = binary_to_term(Bytes) as command(),
    case Command of
        {sweep, Stamp} ->
            Now = max(Before, Stamp),
            {Events, D1} = swept(Now, D),
            {none, Events, D1#{clock := Now, done := #{Id => Of || Id := {Until, _} = Of <- Done, Until >= Now}}};
        {change, Id, Until, Stamp, Limits, Space, Key, Change} ->
            Now = max(Before, Stamp),
            case Done of
                _ when Until < Now -> {{Id, {error, timeout}}, [], D#{clock := Now}};
                #{Id := {_, Result}} -> {{Id, Result}, [], D#{clock := Now}};
                _ ->
                    {Result, Events, D1} = changed(Index, Now, Limits, {Space, Key}, Change, D),
                    {{Id, Result}, Events, D1#{clock := Now, done := Done#{Id => {Until, Result}}}}
            end
    end.

-spec changed(pos_integer(), integer(), {pos_integer(), pos_integer()}, {binary(), key()}, kylix_kv_provider:change(), data()) -> {result(), [event()], data()}.
changed(Index, Now, Limits, {Space, Key} = At, Change, #{table := Table} = D) ->
    Found = case ets:lookup(Table, At) of
        [{_, Old, Version, Ends}] -> #{value => Old, version => Version, expires => Ends};
        [] -> none
    end,
    case kylix_kv_provider:decide(Found, Change, Now, Index) of
        {write, #{value := Value, expires := New}} ->
            %% What expired leaves only when its place is needed.
            {Events, D1} = fits(At, Value, Found, Limits, D) ? {[], D} : swept(Now, D),
            There = ets:member(Table, At) ? Found : none,
            case fits(At, Value, There, Limits, D1) of
                true ->
                    %% The new one takes the place of the old one at once: somebody may be reading.
                    ets:insert(Table, {At, Value, Index, New}),
                    {More, Less} = case There of none -> {1, 0}; #{value := Old1} -> {0, size_of(At, Old1)} end,
                    {{ok, Index}, Events ++ [{Space, {put, Key, Value}}], counted(Space, More, size_of(At, Value) - Less, D1)};
                false -> {{error, full}, Events, D1}
            end;
        delete -> {{ok, 0}, [{Space, {delete, Key}}], without(At, D)};
        nothing -> {{ok, 0}, [], D};
        {error, Why} -> {{error, Why}, [], D}
    end.

-spec size_of({binary(), key()}, binary()) -> pos_integer().
size_of({Space, Key}, Value) -> byte_size(Space) + byte_size(Key) + byte_size(Value) + ?ROW.

-spec fits({binary(), key()}, binary(), entry() | none, {pos_integer(), pos_integer()}, data()) -> boolean().
fits({Space, _} = At, Value, Found, {MaxEntries, MaxBytes}, #{counts := Counts, bytes := Bytes}) ->
    {N, Less} = case Found of none -> {1, 0}; #{value := Old} -> {0, size_of(At, Old)} end,
    maps:get(Space, Counts, 0) + N =< MaxEntries andalso Bytes - Less + size_of(At, Value) =< MaxBytes.

-spec without({binary(), key()}, data()) -> data().
without({Space, _} = At, #{table := Table} = D) ->
    case ets:take(Table, At) of
        [{_, Old, _, _}] -> counted(Space, -1, -size_of(At, Old), D);
        [] -> D
    end.

-spec counted(binary(), integer(), integer(), data()) -> data().
counted(Space, N, More, #{counts := Counts, bytes := Bytes} = D) ->
    New = maps:get(Space, Counts, 0) + N,
    D#{counts := New =:= 0 ? maps:remove(Space, Counts) : Counts#{Space => New}, bytes := Bytes + More}.

-spec swept(integer(), data()) -> {[event()], data()}.
swept(Now, #{table := Table} = D) ->
    lists:foldl(fun({Space, Key} = At, {Events, Acc}) -> {[{Space, {delete, Key}} | Events], without(At, Acc)} end, {[], D}, ended(Table, Now, infinity)).

-spec ended(ets:table(), integer(), infinity | pos_integer()) -> [{binary(), key()}].
ended(Table, Now, Limit) ->
    Spec = [{{'$1', '_', '_', '$2'}, [{is_integer, '$2'}, {'=<', '$2', Now}], ['$1']}],
    case Limit of
        infinity -> ets:select(Table, Spec);
        _ -> case ets:select(Table, Spec, Limit) of {Found, _} -> Found; '$end_of_table' -> [] end
    end.

%% Whether there is something to take away
-spec needs_sweep(data()) -> fun((Now :: integer()) -> boolean()).
needs_sweep(#{table := Table, done := Done}) ->
    fun(Now) -> lists:any(fun({Until, _}) -> Until < Now end, maps:values(Done)) orelse ended(Table, Now, 1) =/= [] end.

%% ------------------------------------------------------------------
%% A copy, for who comes later
%% ------------------------------------------------------------------

-spec copy(data()) -> binary().
copy(#{table := Table, clock := Clock, done := Done}) -> term_to_binary({?FORMAT, Clock, Done, ets:tab2list(Table)}).

%% In a new table: who is reading the one before does not see a half of each.
-spec restore(binary(), data()) -> data().
restore(Bytes, Before) ->
    {?FORMAT, Clock, Done, Rows} = binary_to_term(Bytes),
    #{table := Table} = D = new(Clock),
    ets:insert(Table, Rows),
    delete(Before),
    lists:foldl(fun({{Space, _} = At, Value, _, _}, Acc) -> counted(Space, 1, size_of(At, Value), Acc) end, D#{done := Done}, Rows).
