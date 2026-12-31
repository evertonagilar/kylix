%% Sessions of browsers, in the memory of this program (#202): who has the token has the session, and only the SHA-256 of the token
%% is here. What is in a session, as the tokens of a server of identity, never goes to the browser.
%%
%%     {ok, Sessions} = kylix_session:start_link(#{idle_timeout => 3600, absolute_timeout => 43200}),
%%     {ok, #{token := Token}} = kylix_session:create(Sessions, Value),
%%     {ok, Value, _} = kylix_session:find(Sessions, Token).
%%
%% They end with the program, and each program has its own: with more than one behind an address, each browser has to go always to
%% the same one. The sessions of the local accounts are not here: kylix_local_auth has them in its database.
-module(kylix_session).
-behaviour(gen_server).
-export([start_link/1, stop/1, create/2, find/2, renew/4, drop/2, new_token/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([sessions/0, options/0, seen/0]).

%% In seconds: since the last use, and since the beginning. max: how many there may be.
-type options() :: #{idle_timeout := pos_integer(), absolute_timeout := pos_integer(), max => pos_integer()}.
-type sessions() :: #{pid := pid(), table := ets:table(), options := options()}.
%% The version changes with the value.
-type seen() :: #{version := reference(), expires_at := integer()}.
-type value() :: map().
-type waiting() :: #{worker := reference(), callers := [gen_server:from()]}.
-type state() :: #{table := ets:table(), options := options(), renewing := #{Hash :: binary() => waiting()}}.

-define(MAX, 100000).
-define(SWEEP_MS, 60000).

-spec start_link(options()) -> {ok, sessions()} | {error, atom()}.
start_link(Options) ->
    case gen_server:start_link(?MODULE, Options, []) of
        {ok, Pid} -> {ok, #{pid => Pid, table => gen_server:call(Pid, table), options => Options}};
        {error, Why} -> {error, Why}
    end.

-spec stop(sessions()) -> ok.
stop(#{pid := Pid}) -> gen_server:stop(Pid).

-spec create(sessions(), value()) -> {ok, #{token := binary(), expires_at := integer()}} | {error, full}.
create(#{pid := Pid, options := Options}, Value) ->
    Token = new_token(),
    Expires = erlang:system_time(second) + Options.absolute_timeout,
    case gen_server:call(Pid, {create, hash(Token), Value}) of
        ok -> {ok, #{token => Token, expires_at => Expires}};
        {error, full} -> {error, full}
    end.

%% The value, and that it was used now.
-spec find(sessions(), Token :: binary()) -> {ok, value(), seen()} | {error, expired | not_found}.
find(#{table := Table, options := Options}, Token) ->
    Hash = hash(Token),
    Now = erlang:monotonic_time(second),
    case ets:lookup(Table, Hash) of
        [{_, Until, Seen, Version, Value}] when Until > Now, Now - Seen < map_get(idle_timeout, Options) ->
            Now > Seen andalso ets:update_element(Table, Hash, {3, Now}),
            {ok, Value, #{version => Version, expires_at => erlang:system_time(second) + Until - Now}};
        [_] -> {error, expired};
        [] -> {error, not_found}
    end.

%% Change gives the new value, and it runs once however many ask for it at the same time: all of them have its answer. Who saw an
%% older version gets the one of now. ended: the session is not good any more. unavailable: it stays as it is.
-spec renew(sessions(), Token :: binary(), seen(), fun((value()) -> {ok, value()} | {error, ended | unavailable})) ->
    {ok, value()} | {error, not_found | unavailable}.
renew(#{pid := Pid}, Token, #{version := Version}, Change) ->
    try gen_server:call(Pid, {renew, hash(Token), Version, Change}, 60000)
    catch exit:_ -> {error, unavailable}
    end.

%% Ends it, and gives what was in it.
-spec drop(sessions(), Token :: binary()) -> {ok, value()} | none.
drop(#{pid := Pid}, Token) -> gen_server:call(Pid, {drop, hash(Token)}).

-spec new_token() -> binary().
new_token() -> kylix_jwt:encode64(crypto:strong_rand_bytes(32)).

-spec hash(binary()) -> binary().
hash(Token) -> crypto:hash(sha256, Token).

%% ------------------------------------------------------------------
%% The process
%% ------------------------------------------------------------------

-spec init(options()) -> {ok, state()}.
init(Options) ->
    Table = ets:new(?MODULE, [public, {read_concurrency, true}]),
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, #{table => Table, options => Options, renewing => #{}}}.

-spec handle_call(table | tuple(), gen_server:from(), state()) -> {reply, ets:table() | ok | {ok, value()} | none | {error, atom()}, state()} | {noreply, state()}.
handle_call(table, _, S) -> {reply, S.table, S};
handle_call({create, Hash, Value}, _, #{table := Table, options := Options} = S) ->
    Max = maps:get(max, Options, ?MAX),
    ets:info(Table, size) < Max orelse sweep(S),
    case ets:info(Table, size) < Max of
        true ->
            Now = erlang:monotonic_time(second),
            ets:insert(Table, {Hash, Now + Options.absolute_timeout, Now, make_ref(), Value}),
            {reply, ok, S};
        false -> {reply, {error, full}, S}
    end;
handle_call({drop, Hash}, _, #{table := Table} = S) ->
    case ets:take(Table, Hash) of
        [{_, _, _, _, Value}] -> {reply, {ok, Value}, S};
        [] -> {reply, none, S}
    end;
handle_call({renew, Hash, Version, Change}, From, #{table := Table, renewing := Renewing} = S) ->
    case {ets:lookup(Table, Hash), Renewing} of
        {[], _} -> {reply, {error, not_found}, S};
        {_, #{Hash := #{callers := Callers} = Waiting}} -> {noreply, S#{renewing := Renewing#{Hash := Waiting#{callers := [From | Callers]}}}};
        {[{_, _, _, Version, Value}], _} ->
            {_, Worker} = spawn_monitor(fun() -> exit({renewed, Change(Value)}) end),
            {noreply, S#{renewing := Renewing#{Hash => #{worker => Worker, callers => [From]}}}};
        {[{_, _, _, _, Value}], _} -> {reply, {ok, Value}, S}
    end.

-spec handle_cast(Msg, state()) -> {noreply, state()} when Msg :: atom().
handle_cast(_, S) -> {noreply, S}.

-spec handle_info(sweep | {'DOWN', reference(), process, pid(), Why}, state()) -> {noreply, state()} when Why :: atom() | tuple().
handle_info(sweep, S) ->
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    sweep(S),
    {noreply, S};
handle_info({'DOWN', Worker, process, _, Why}, #{renewing := Renewing} = S) ->
    case [{H, Cs} || H := #{worker := W, callers := Cs} <- Renewing, W === Worker] of
        [{Hash, Callers}] ->
            Answer = renewed(Hash, Why, S),
            [gen_server:reply(C, Answer) || C <- Callers],
            {noreply, S#{renewing := maps:remove(Hash, Renewing)}};
        [] -> {noreply, S}
    end;
handle_info(_, S) -> {noreply, S}.

%% One that was dropped in the meantime does not come back.
-spec renewed(binary(), Why, state()) -> {ok, value()} | {error, not_found | unavailable} when Why :: atom() | tuple().
renewed(Hash, {renewed, {ok, Value}}, #{table := Table}) -> ets:update_element(Table, Hash, [{4, make_ref()}, {5, Value}]) ? {ok, Value} : {error, not_found};
renewed(Hash, {renewed, {error, ended}}, #{table := Table}) ->
    ets:delete(Table, Hash),
    {error, not_found};
renewed(_, {renewed, {error, unavailable}}, _) -> {error, unavailable};
renewed(_, Why, _) ->
    logger:error("kylix_session: ~0tp", [is_tuple(Why) andalso tuple_size(Why) === 2 ? element(1, Why) : crashed]),
    {error, unavailable}.

-spec sweep(state()) -> non_neg_integer().
sweep(#{table := Table, options := Options}) ->
    Now = erlang:monotonic_time(second),
    ets:select_delete(Table, [{{'_', '$1', '$2', '_', '_'}, [{'orelse', {'=<', '$1', Now}, {'=<', '$2', Now - Options.idle_timeout}}], [true]}]).
