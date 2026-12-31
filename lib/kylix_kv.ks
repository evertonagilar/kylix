%% Keys and values with types, wherever they are kept (#253). A module declares the store, and any module of the application uses it
%% by its name:
%%
%%     -kv(products, string, product).
%%
%%     ok = kylix_kv:put(products, "P-123", #{name => "Teclado", price => 149.90, stock => 12}),
%%     {ok, Product} = kylix_kv:get(products, "P-123"),
%%     [from P in products where P.stock === 0 select P.name].
%%
%% Where the entries are is of the configuration, by the name of the store, in a field kv := kylix_kv:config() of a -configfile. An
%% application without this field has all of its stores in memory.
%%
%% The errors are few, and are not taken one for another: not_found says that the provider answered and there is no such key, or
%% that it expired. unavailable, that nothing was changed. timeout, that nobody knows whether it was.
-module(kylix_kv).
-export([get/2, get_versioned/2, exists/2, put/3, put/4, compare_and_set/4, compare_and_set/5, update/3, increment/2, increment/3, delete/2, delete/3]).
-export([scan/1, scan/2, entries/1, rows/1, watch/1, unwatch/2, change_of/2, capabilities/1]).
%% For kylix_config
-export([open/3, close/1]).
%% For kylix_session, that has a store of its own, out of the reach of the application
-export([connected/1]).
%% For the compiler
-export([store/4]).
-export_type([store/2, version/0, kv_error/0, put_options/0, scan_options/0, page/2, change/2, config/0, store_config/0, opened/0]).

%% Made by the compiler, of a -kv.
-type store(K, V) :: #{
    '__type__' := kylix_kv_store,
    module := module(),
    name := atom(),
    is_key := fun((dynamic()) -> boolean()),
    is_value := fun((dynamic()) -> boolean()),
    %% Only for the types: they are not there.
    '__key__' := K,
    '__value__' := V
}.
%% Only to be given back to compare_and_set/4 and delete/3.
-type version() :: kylix_kv_provider:version().
-type kv_error() :: kylix_kv_provider:reason().
%% ttl: in seconds from now, or none. Without it an entry that is there keeps its end, and a new one gets the ttl of the store.
-type put_options() :: #{ttl => pos_integer() | none, if_absent => boolean()}.
%% limit: up to 1000, and 100 when it is not given. cursor: the one of the page before.
-type scan_options() :: #{limit => pos_integer(), cursor => cursor()}.
-type cursor() :: kylix_kv_provider:key().
-type page(K, V) :: #{entries := [{K, V}], next := cursor() | none}.
-type change(K, V) :: {put, K, V} | {delete, K} | overflow | closed.

%% The section kv: of the configuration. A provider says which of the others it takes.
-type store_config() :: #{
    provider := string(),
    ttl => kylix_duration:duration(),
    max_rows => pos_integer(),
    namespace => string(),
    max_entries => pos_integer(),
    url => string(),
    username => string(),
    password => string(),
    timeout => kylix_duration:duration()
}.
-type config() :: #{string() => store_config()}.

-type opened() :: #{provider := module(), state := kylix_kv_provider:state(), ttl := none | pos_integer(), max_rows := pos_integer()}.
-type place() :: {module(), Name :: atom()}.

-define(MAX_KEY, 1024).
-define(MAX_VALUE, 1048576).
-define(MAX_PAGE, 1000).
-define(MAX_ROWS, 10000).
%% How long update/3 tries, against the others that change the same key.
-define(UPDATE_MS, 5000).
%% The first byte of what is stored: how the rest was written.
-define(FORMAT, 1).

-spec store(module(), atom(), fun((dynamic()) -> boolean()), fun((dynamic()) -> boolean())) -> dynamic().
store(Module, Name, IsKey, IsValue) -> #{'__type__' => kylix_kv_store, module => Module, name => Name, is_key => IsKey, is_value => IsValue}.

%% ------------------------------------------------------------------
%% One entry
%% ------------------------------------------------------------------

-spec get(store(K, V), K) -> {ok, V} | {error, kv_error()}.
get(Store, Key) ->
    case get_versioned(Store, Key) of
        {ok, Value, _} -> {ok, Value};
        {error, Why} -> {error, Why}
    end.

-spec get_versioned(store(K, V), K) -> {ok, V, version()} | {error, kv_error()}.
get_versioned(Store, Key) ->
    #{provider := Provider, state := State} = opened(Store),
    maybe
        {ok, Raw} ?= raw_key(Store, Key),
        {ok, Entry} ?= Provider:read(State, Raw),
        {ok, Value} ?= value_of(Store, Entry.value),
        {ok, Value, Entry.version}
    end.

-spec exists(store(K, V), K) -> {ok, boolean()} | {error, kv_error()} when V :: dynamic().
exists(Store, Key) ->
    case get_versioned(Store, Key) of
        {ok, _, _} -> {ok, true};
        {error, invalid_value} -> {ok, true};
        {error, not_found} -> {ok, false};
        {error, Why} -> {error, Why}
    end.

-spec put(store(K, V), K, V) -> ok | {error, kv_error()}.
put(Store, Key, Value) -> put(Store, Key, Value, #{}).

%% With if_absent => true, a key that is there is the error conflict.
-spec put(store(K, V), K, V, put_options()) -> ok | {error, kv_error()}.
put(Store, Key, Value, Options) -> written(Store, Key, Value, maps:get(if_absent, Options, false) ? absent : any, Options).

%% Only if nobody changed it since this version was read.
-spec compare_and_set(store(K, V), K, version(), V) -> ok | {error, kv_error()}.
compare_and_set(Store, Key, Version, Value) -> compare_and_set(Store, Key, Version, Value, #{}).

-spec compare_and_set(store(K, V), K, version(), V, #{ttl => pos_integer() | none}) -> ok | {error, kv_error()}.
compare_and_set(Store, Key, Version, Value, Options) -> written(Store, Key, Value, {version, Version}, Options).

%% The new value is of the one that is there. Change may run more than once, when others change the same key: it only calculates.
-spec update(store(K, V), K, fun((V) -> V)) -> {ok, V} | {error, kv_error()}.
update(Store, Key, Change) -> updated(Store, Key, fun({ok, Value}) -> {ok, Change(Value)}; (none) -> {error, not_found} end, deadline()).

%% A key that is not there begins with 0. Not for a store whose value is not a number.
-spec increment(store(K, integer()), K) -> {ok, integer()} | {error, kv_error()}.
increment(Store, Key) -> increment(Store, Key, 1).

-spec increment(store(K, integer()), K, integer()) -> {ok, integer()} | {error, kv_error()}.
increment(Store, Key, By) -> updated(Store, Key, fun({ok, N}) -> {ok, N + By}; (none) -> {ok, By} end, deadline()).

%% One that is not there is deleted too.
-spec delete(store(K, V), K) -> ok | {error, kv_error()} when V :: dynamic().
delete(Store, Key) -> removed(Store, Key, any).

-spec delete(store(K, V), K, version()) -> ok | {error, kv_error()} when V :: dynamic().
delete(Store, Key, Version) -> removed(Store, Key, {version, Version}).

-spec removed(store(K, V), K, kylix_kv_provider:condition()) -> ok | {error, kv_error()} when V :: dynamic().
removed(Store, Key, Condition) ->
    #{provider := Provider, state := State} = opened(Store),
    maybe
        {ok, Raw} ?= raw_key(Store, Key),
        {ok, _} ?= Provider:change(State, Raw, {delete, Condition}),
        ok
    end.

-spec written(store(K, V), K, V, kylix_kv_provider:condition(), put_options()) -> ok | {error, kv_error()}.
written(Store, Key, Value, Condition, Options) ->
    #{provider := Provider, state := State, ttl := Default} = opened(Store),
    maybe
        {ok, Raw} ?= raw_key(Store, Key),
        {ok, Bytes} ?= raw_value(Store, Value),
        {ok, _} ?= Provider:change(State, Raw, {put, Bytes, Condition, lifetime(Options, Default)}),
        ok
    end.

-spec lifetime(put_options(), none | pos_integer()) -> kylix_kv_provider:lifetime().
lifetime(#{ttl := none}, _) -> {set, none};
lifetime(#{ttl := Seconds}, _) when is_integer(Seconds), Seconds > 0 -> {set, Seconds * 1000};
lifetime(#{ttl := Wrong}, _) -> error({badarg, {ttl, Wrong}});
lifetime(_, none) -> {keep, none};
lifetime(_, Default) -> {keep, Default * 1000}.

-spec deadline() -> integer().
deadline() -> erlang:monotonic_time(millisecond) + ?UPDATE_MS.

-spec updated(store(K, V), K, fun(({ok, V} | none) -> {ok, V} | {error, kv_error()}), Until :: integer()) -> {ok, V} | {error, kv_error()}.
updated(Store, Key, Change, Until) ->
    {Found, Condition} = case get_versioned(Store, Key) of
        {ok, Value, Version} -> {{ok, Value}, {version, Version}};
        {error, not_found} -> {none, absent};
        {error, Why} -> {{error, Why}, any}
    end,
    maybe
        {ok, New} ?= (case Found of {error, _} -> Found; _ -> Change(Found) end),
        case written(Store, Key, New, Condition, #{}) of
            ok -> {ok, New};
            {error, Lost} when Lost === conflict; Lost === not_found ->
                case erlang:monotonic_time(millisecond) < Until of
                    %% Not all of them at the same time again
                    true -> timer:sleep(rand:uniform(3) - 1), updated(Store, Key, Change, Until);
                    false -> {error, conflict}
                end;
            {error, Failed} -> {error, Failed}
        end
    end.

%% ------------------------------------------------------------------
%% All of them
%% ------------------------------------------------------------------

-spec scan(store(K, V)) -> {ok, page(K, V)} | {error, kv_error()}.
scan(Store) -> scan(Store, #{}).

%% A page, in the order of the provider. What others write in the meantime may be in it or not. It may have fewer entries than the
%% limit: it is the last one when next is none.
-spec scan(store(K, V), scan_options()) -> {ok, page(K, V)} | {error, kv_error()}.
scan(Store, Options) ->
    #{provider := Provider, state := State} = opened(Store),
    Limit = maps:get(limit, Options, 100),
    is_integer(Limit) andalso Limit > 0 andalso Limit =< ?MAX_PAGE orelse error({badarg, {limit, Limit}}),
    maybe
        {ok, Found, Next} ?= Provider:scan(State, maps:get(cursor, Options, none), Limit),
        {ok, Entries} ?= decoded(Store, Found, []),
        {ok, #{entries => Entries, next => Next}}
    end.

%% All of the entries, up to the max-rows of the store: from {K, V} in kylix_kv:entries(products). More than that is an error, and
%% not a part of them.
-spec entries(store(K, V)) -> [{K, V}].
entries(Store) ->
    #{max_rows := Max} = opened(Store),
    collected(Store, none, Max, []).

%% What from P in products reads
-spec rows(store(K, V)) -> [V] when K :: dynamic().
rows(Store) -> [V || {_, V} <- entries(Store)].

-spec collected(store(K, V), cursor() | none, Left :: integer(), [[{K, V}]]) -> [{K, V}].
collected(#{name := Name} = Store, Cursor, Left, Acc) ->
    %% One more than what may come, to know that there is more.
    Limit = min(Left + 1, ?MAX_PAGE),
    case scan(Store, Cursor === none ? #{limit => Limit} : #{limit => Limit, cursor => Cursor}) of
        {ok, #{entries := Entries}} when length(Entries) > Left -> error({query_error, {too_many_rows, Name}});
        {ok, #{entries := Entries, next := none}} -> lists:append(lists:reverse([Entries | Acc]));
        {ok, #{entries := Entries, next := Next}} -> collected(Store, Next, Left - length(Entries), [Entries | Acc]);
        {error, Why} -> error({query_error, {Why, Name}})
    end.

%% This process gets a message for each change from now on, that change_of/2 reads. Not all of the providers can: see capabilities/1.
-spec watch(store(K, V)) -> {ok, reference()} | {error, kv_error()} when K :: dynamic(), V :: dynamic().
watch(Store) ->
    #{provider := Provider, state := State} = opened(Store),
    (Provider:capabilities()).watch ? Provider:watch(State) : {error, unsupported}.

-spec unwatch(store(K, V), reference()) -> ok when K :: dynamic(), V :: dynamic().
unwatch(Store, Watch) ->
    #{provider := Provider, state := State} = opened(Store),
    (Provider:capabilities()).watch ? Provider:unwatch(State, Watch) : ok.

%% overflow: this process did not take its messages, and gets no more of them; it reads the store again. none: the message is not
%% of a store.
-spec change_of(store(K, V), Message :: dynamic()) -> change(K, V) | none.
change_of(Store, {kylix_kv, _, {put, Raw, Bytes}}) ->
    case decoded(Store, [{Raw, #{value => Bytes, version => 0, expires => none}}], []) of
        {ok, [{Key, Value}]} -> {put, Key, Value};
        {error, _} -> none
    end;
change_of(Store, {kylix_kv, _, {delete, Raw}}) -> case key_of(Store, Raw) of {ok, Key} -> {delete, Key}; {error, _} -> none end;
change_of(_, {kylix_kv, _, What}) when What === overflow; What === closed -> What;
change_of(_, _) -> none.

-spec capabilities(store(K, V)) -> kylix_kv_provider:capabilities() when K :: dynamic(), V :: dynamic().
capabilities(Store) -> (opened(Store).provider):capabilities().

%% ------------------------------------------------------------------
%% The bytes. A text is itself after an s, so that it can be read in the database; the others are terms.
%% ------------------------------------------------------------------

-spec raw_key(store(K, V), K) -> {ok, binary()} | {error, kv_error()} when V :: dynamic().
raw_key(#{is_key := Is}, Key) ->
    case Is(Key) of
        true ->
            Raw = is_binary(Key) ? <<"s", Key/binary>> : <<"t", (term_to_binary(Key, [deterministic]))/binary>>,
            byte_size(Raw) =< ?MAX_KEY ? {ok, Raw} : {error, too_large};
        false -> {error, invalid_key}
    end.

-spec key_of(store(K, V), binary()) -> {ok, K} | {error, kv_error()} when V :: dynamic().
key_of(#{is_key := Is}, Raw) ->
    case Raw of
        <<"s", Text/binary>> -> Is(Text) ? {ok, Text} : {error, invalid_key};
        <<"t", Bytes/binary>> -> term(Bytes, Is, invalid_key);
        _ -> {error, invalid_key}
    end.

-spec raw_value(store(K, V), V) -> {ok, binary()} | {error, kv_error()} when K :: dynamic().
raw_value(#{is_value := Is}, Value) ->
    case Is(Value) of
        true ->
            Bytes = term_to_binary(Value),
            byte_size(Bytes) =< ?MAX_VALUE ? {ok, <<?FORMAT, Bytes/binary>>} : {error, too_large};
        false -> {error, invalid_value}
    end.

%% What was written with a type that changed since then, or by somebody else, is not a value of the store.
-spec value_of(store(K, V), binary()) -> {ok, V} | {error, kv_error()} when K :: dynamic().
value_of(#{is_value := Is}, <<?FORMAT, Bytes/binary>>) -> term(Bytes, Is, invalid_value);
value_of(_, _) -> {error, invalid_value}.

%% safe: it makes no atom and no function that is not in the program.
-spec term(binary(), fun((dynamic()) -> boolean()), kv_error()) -> {ok, dynamic()} | {error, kv_error()}.
term(Bytes, Is, Wrong) ->
    try binary_to_term(Bytes, [safe]) of
        Term -> Is(Term) ? {ok, Term} : {error, Wrong}
    catch error:badarg -> {error, Wrong}
    end.

-spec decoded(store(K, V), [{binary(), kylix_kv_provider:entry()}], [{K, V}]) -> {ok, [{K, V}]} | {error, kv_error()}.
decoded(_, [], Acc) -> {ok, lists:reverse(Acc)};
decoded(Store, [{Raw, #{value := Bytes}} | T], Acc) ->
    maybe
        {ok, Key} ?= key_of(Store, Raw),
        {ok, Value} ?= value_of(Store, Bytes),
        decoded(Store, T, [{Key, Value} | Acc])
    end.

%% ------------------------------------------------------------------
%% When the application begins and ends
%% ------------------------------------------------------------------

%% All of the stores of an application, or none: Why says what is wrong and in which one.
-spec open(App :: module(), [place()], config() | none) -> ok | {error, Why :: string()}.
open(App, Places, Config) ->
    Names = [atom_to_binary(N) || {_, N} <- Places],
    maybe
        [] ?= Config === none ? [] : lists:sort([K || K <- maps:keys(Config), K not in Names]),
        opening(App, Places, Config, [])
    else
        [Unknown | _] -> {error, ~f"kv.{{Unknown}}: the application has no such store"};
        {error, Why} -> {error, Why}
    end.

-spec opening(module(), [place()], config() | none, [place()]) -> ok | {error, string()}.
opening(App, [], _, Done) -> persistent_term:put({?MODULE, App}, Done);
opening(App, [{Module, Name} = Place | T], Config, Done) ->
    %% Another main/1 of the application called this one: the store is of who opened it.
    case is_open(Place) ? already : start(App, Name, Config) of
        already -> opening(App, T, Config, Done);
        {ok, Opened} ->
            persistent_term:put({?MODULE, Module, Name}, Opened),
            opening(App, T, Config, [Place | Done]);
        {error, Why} ->
            [closed(P) || P <- Done],
            {error, ~f"kv.{{Name}}: {{Why}}"}
    end.

-spec start(module(), atom(), config() | none) -> {ok, opened()} | {error, string()}.
start(App, Name, none) -> started(App, Name, #{provider => "memory"});
start(App, Name, Config) ->
    case maps:find(atom_to_binary(Name), Config) of
        {ok, Of} -> started(App, Name, Of);
        error -> {error, "it is not in the configuration, that says which provider it has"}
    end.

-spec started(module(), atom(), store_config()) -> {ok, opened()} | {error, string()}.
started(App, Name, Config) -> connected(maps:merge(#{namespace => ~f"{{App}}/{{Name}}"}, Config)).

-spec connected(store_config()) -> {ok, opened()} | {error, string()}.
connected(#{provider := Given, namespace := Namespace} = Config) ->
    maybe
        {ok, Provider} ?= provider(Given),
        Options = maps:without([provider, ttl, max_rows, namespace], Config),
        [] ?= lists:sort(maps:keys(Options)) -- Provider:options(),
        {ok, State} ?= Provider:open(Options#{namespace => Namespace}),
        {ok, #{provider => Provider, state => State, ttl => maps:get(ttl, Config, none), max_rows => maps:get(max_rows, Config, ?MAX_ROWS)}}
    else
        [Option | _] -> {error, ~f"the provider {{Given}} has no {{Option}}"};
        {error, Why} -> {error, Why}
    end.

%% The name of one of Kylix, or of a module of the program with -behaviour(kylix_kv_provider).
-spec provider(string()) -> {ok, module()} | {error, string()}.
provider("memory") -> {ok, kylix_kv_memory};
provider("sqlite") -> {ok, kylix_kv_sqlite};
provider("redis") -> {ok, kylix_kv_redis};
provider("distributed") -> {ok, kylix_kv_distributed};
provider(Name) ->
    Unknown = {error, ~f"there is no provider {{Name}}: memory, sqlite, redis, distributed, or a module with -behaviour(kylix_kv_provider)"},
    %% The name is of the configuration, and there are few of them.
    case re:run(Name, "^[a-z][a-z0-9_]{0,63}$", [{capture, none}]) of
        match ->
            Module = binary_to_atom(Name),
            case code:ensure_loaded(Module) of
                {module, _} -> kylix_kv_provider in lists:append([L || {behaviour, L} <- Module:module_info(attributes)]) ? {ok, Module} : Unknown;
                {error, _} -> Unknown
            end;
        nomatch -> Unknown
    end.

-spec is_open(place()) -> boolean().
is_open({Module, Name}) -> persistent_term:get({?MODULE, Module, Name}, none) =/= none.

-spec close(App :: module()) -> ok.
close(App) ->
    [closed(P) || P <- persistent_term:get({?MODULE, App}, [])],
    _ = persistent_term:erase({?MODULE, App}),
    ok.

-spec closed(place()) -> ok.
closed({Module, Name}) ->
    case persistent_term:get({?MODULE, Module, Name}, none) of
        none -> ok;
        #{provider := Provider, state := State} ->
            _ = persistent_term:erase({?MODULE, Module, Name}),
            Provider:close(State)
    end.

-spec opened(store(K, V)) -> opened() when K :: dynamic(), V :: dynamic().
opened(#{module := Module, name := Name}) ->
    case persistent_term:get({?MODULE, Module, Name}, none) of
        %% main/1, or start/2 of the application, opens it.
        none -> error({no_store, {Module, Name}});
        Opened -> Opened
    end.
