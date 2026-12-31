%% What keeps the entries of a store of -kv (#253): kylix_kv calls it, and a program never does. Keys and values are bytes here.
%%
%% What a change does is decided by decide/4, and is the same everywhere. The provider reads the entry, asks, and writes what was
%% answered with nobody in the middle: in its process, in a transaction, or with the entry watched.
-module(kylix_kv_provider).
-export([decide/4, live/2]).
-export_type([state/0, key/0, version/0, entry/0, change/0, condition/0, lifetime/0, reason/0, capabilities/0, options/0]).

%% Of the provider that made it.
-type state() :: dynamic().
-type key() :: binary().
%% Only grows, also when the key is deleted and comes back: an old version is never the one of a newer entry.
-type version() :: non_neg_integer().
%% expires: when, in the milliseconds of the clock of the provider.
-type entry() :: #{value := binary(), version := version(), expires := none | integer()}.
-type condition() :: any | absent | {version, version()}.
%% In milliseconds. keep: what the entry has stays, and a new one gets this.
-type lifetime() :: {keep | set, none | pos_integer()}.
-type change() :: {put, binary(), condition(), lifetime()} | {delete, condition()}.

%% not_found: also what expired. unavailable: nothing was changed. timeout: nobody knows whether it was.
-enum reason { not_found, conflict, unavailable, timeout, full, too_large, invalid_key, invalid_value, unsupported }.

%% durable: survives the end of the program. shared: other programs see it. replicated: by Kylix, in each member.
-type capabilities() :: #{durable := boolean(), shared := boolean(), replicated := boolean(), watch := boolean()}.

%% The ones of the configuration that the provider said it knows, and namespace, that is of the store in this application.
-type options() :: #{namespace := binary(), atom() => string() | integer()}.

%% The names of its options in the configuration.
-callback options() -> [atom()].
%% Why goes to who starts the program: it cannot have a password.
-callback open(options()) -> {ok, state()} | {error, Why :: string()}.
-callback close(state()) -> ok.
-callback capabilities() -> capabilities().
-callback read(state(), key()) -> {ok, entry()} | {error, reason()}.
%% The version of what was written, or 0 when something was deleted.
-callback change(state(), key(), change()) -> {ok, version()} | {error, reason()}.
%% The next ones after this key, in an order that does not change, and the key to go on from. What is written in the meantime
%% may be seen or not, and nothing that stays there is missed or comes twice. There may be fewer than Limit, and none at all, and
%% still be more after it: only the key says that.
-callback scan(state(), After :: key() | none, Limit :: pos_integer()) -> {ok, [{key(), entry()}], key() | none} | {error, reason()}.
%% This process gets {kylix_kv, Watch, {put, key(), Value :: binary()} | {delete, key()} | overflow | closed}.
-callback watch(state()) -> {ok, reference()} | {error, reason()}.
-callback unwatch(state(), reference()) -> ok.
-optional_callbacks([watch/1, unwatch/2]).

%% Next: the version that a new entry gets.
-spec decide(entry() | none, change(), Now :: integer(), Next :: version()) -> {write, entry()} | delete | nothing | {error, reason()}.
decide(Found, Change, Now, Next) ->
    Entry = live(Found, Now),
    case {Change, Entry} of
        {{put, _, absent, _}, #{}} -> {error, conflict};
        {{_, {version, _}}, none} -> {error, not_found};
        {{put, _, {version, _}, _}, none} -> {error, not_found};
        {{put, _, {version, V}, _}, #{version := Other}} when V =/= Other -> {error, conflict};
        {{delete, {version, V}}, #{version := Other}} when V =/= Other -> {error, conflict};
        {{delete, _}, none} -> nothing;
        {{delete, _}, _} -> delete;
        {{put, Value, _, Lifetime}, _} -> {write, #{value => Value, version => Next, expires => expires(Lifetime, Entry, Now)}}
    end.

-spec expires(lifetime(), entry() | none, integer()) -> none | integer().
expires({keep, _}, #{expires := Expires}, _) -> Expires;
expires({_, none}, _, _) -> none;
expires({_, Ms}, _, Now) -> Now + Ms.

%% An entry that expired is not there.
-spec live(entry() | none, Now :: integer()) -> entry() | none.
live(#{expires := Expires}, Now) when is_integer(Expires), Expires =< Now -> none;
live(Found, _) -> Found.
