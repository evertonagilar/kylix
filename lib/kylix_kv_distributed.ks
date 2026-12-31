%% The provider distributed of -kv: all of the entries are in the memory of each program of the application, and go away only with all of
%% them (#254). kylix_cluster takes care of the group; without one, this is a program alone.
%%
%% A read sees every change that was answered before it, whatever the program that made it. When that cannot be known, the answer is
%% unavailable.
-module(kylix_kv_distributed).
-behaviour(kylix_kv_provider).
-export([options/0, open/1, close/1, capabilities/0, read/2, change/3, scan/3, watch/1, unwatch/2]).

-type key() :: kylix_kv_provider:key().
-type entry() :: kylix_kv_provider:entry().
-type reason() :: kylix_kv_provider:reason().
-type state() :: #{space := binary(), max := pos_integer()}.

-define(MAX, 100000).

-spec options() -> [atom()].
options() -> [max_entries].

-spec capabilities() -> kylix_kv_provider:capabilities().
capabilities() ->
    Shared = kylix_cluster:is_shared(),
    #{durable => false, shared => Shared, replicated => Shared, watch => true}.

-spec open(kylix_kv_provider:options()) -> {ok, state()} | {error, string()}.
open(#{namespace := Space} = Options) ->
    case kylix_cluster:attach() of
        ok -> {ok, #{space => Space, max => maps:get(max_entries, Options, ?MAX)}};
        {error, Why} -> {error, Why}
    end.

-spec close(state()) -> ok.
close(_) -> kylix_cluster:detach().

-spec read(state(), key()) -> {ok, entry()} | {error, reason()}.
read(#{space := Space}, Key) -> reading(fun(Table, Clock) -> kylix_cluster_data:read(Table, Space, Key, Clock) end).

-spec scan(state(), key() | none, pos_integer()) -> {ok, [{key(), entry()}], key() | none} | {error, reason()}.
scan(#{space := Space}, After, Limit) -> reading(fun(Table, Clock) -> kylix_cluster_data:page(Table, Space, After, Limit, Clock) end).

-spec reading(fun((ets:table(), integer()) -> Answer)) -> Answer | {error, reason()}.
reading(Read) ->
    case kylix_cluster:read() of
        {ok, Table, Clock} ->
            %% This member may have left the group in this moment, or got a new table.
            try Read(Table, Clock) catch error:badarg -> {error, unavailable} end;
        {error, Why} -> {error, Why}
    end.

-spec change(state(), key(), kylix_kv_provider:change()) -> {ok, kylix_kv_provider:version()} | {error, reason()}.
change(#{space := Space, max := Max}, Key, Change) -> kylix_cluster:change(Space, Max, Key, Change).

-spec watch(state()) -> {ok, reference()} | {error, reason()}.
watch(#{space := Space}) -> kylix_cluster:watch(Space).

-spec unwatch(state(), reference()) -> ok.
unwatch(_, Watch) -> kylix_cluster:unwatch(Watch).
