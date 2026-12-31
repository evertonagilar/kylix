%% The provider redis of -kv: a server that somebody else takes care of, and that all of the programs with its address share.
%%
%% A change watches the key, reads it, decides and writes in a transaction, that the server refuses if anybody changed the key in
%% the meantime: then it is all done again. The clock is the one of the server. The keys are also in an index in order, for the
%% pages of scan/3, and in one by the time when they expire, so that the ones that ended leave the first.
%%
%% Whether an answered change survives the end of the server, or goes to a replica that takes its place, is of how it was installed,
%% and not of Kylix. It needs Redis 6.2 or newer with maxmemory-policy noeviction, and not a cluster, that divides the keys.
-module(kylix_kv_redis).
-behaviour(kylix_kv_provider).
-behaviour(gen_server).
-export([options/0, open/1, close/1, capabilities/0, read/2, change/3, scan/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).

-type key() :: kylix_kv_provider:key().
-type entry() :: kylix_kv_provider:entry().
-type reason() :: kylix_kv_provider:reason().
-type conn() :: kylix_redis:conn().
-type state() :: #{options := kylix_kv_provider:options(), prefix := binary(), wait := pos_integer(), conn := conn() | none}.
-type request() :: {read, key()} | {change, key(), kylix_kv_provider:change()} | {scan, key() | none, pos_integer()}.
-type answer() :: {ok, entry()} | {ok, kylix_kv_provider:version()} | {ok, [{key(), entry()}], key() | none} | {error, reason()}.

-define(WAIT_S, 5).
%% Against others that change the same key at the same time
-define(ATTEMPTS, 50).
-define(SWEEP_MS, 30000).
-define(SWEEP_KEYS, 1000).

-spec options() -> [atom()].
options() -> [url, username, password, timeout].

-spec capabilities() -> kylix_kv_provider:capabilities().
capabilities() -> #{durable => false, shared => true, replicated => false, watch => false}.

-spec open(kylix_kv_provider:options()) -> {ok, #{pid := pid(), wait := pos_integer()}} | {error, string()}.
open(#{url := Url} = Options) when is_binary(Url) ->
    Wait = maps:get(timeout, Options, ?WAIT_S) * 1000,
    Prefix = iolist_to_binary(["kylix:{", Options.namespace, "}:"]),
    {ok, Pid} = gen_server:start(?MODULE, #{options => Options, prefix => Prefix, wait => Wait, conn => none}, []),
    case gen_server:call(Pid, open, infinity) of
        ok -> {ok, #{pid => Pid, wait => Wait}};
        {error, Why} -> gen_server:stop(Pid), {error, Why}
    end;
open(_) -> {error, "url: it is needed, as redis://127.0.0.1:6379/0"}.

-spec close(#{pid := pid(), wait := pos_integer()}) -> ok.
close(#{pid := Pid}) -> try gen_server:stop(Pid) catch exit:_ -> ok end.

-spec read(#{pid := pid(), wait := pos_integer()}, key()) -> {ok, entry()} | {error, reason()}.
read(State, Key) -> asked(State, {read, Key}).

-spec change(#{pid := pid(), wait := pos_integer()}, key(), kylix_kv_provider:change()) -> {ok, kylix_kv_provider:version()} | {error, reason()}.
change(State, Key, Change) -> asked(State, {change, Key, Change}).

-spec scan(#{pid := pid(), wait := pos_integer()}, key() | none, pos_integer()) -> {ok, [{key(), entry()}], key() | none} | {error, reason()}.
scan(State, After, Limit) -> asked(State, {scan, After, Limit}).

-spec asked(#{pid := pid(), wait := pos_integer()}, request()) -> dynamic().
asked(#{pid := Pid, wait := Wait}, Request) ->
    %% The process answers by itself before that, unless there is a queue.
    try gen_server:call(Pid, Request, Wait * 4)
    catch
        exit:{noproc, _} -> {error, unavailable};
        exit:_ -> {error, timeout}
    end.

%% ------------------------------------------------------------------
%% The process
%% ------------------------------------------------------------------

-spec init(state()) -> {ok, state()}.
init(S) ->
    process_flag(trap_exit, true),
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    {ok, S}.

-spec handle_call(open | request(), gen_server:from(), state()) -> {reply, ok | answer() | {error, string()}, state()}.
handle_call(open, _, S) ->
    case connected(S) of
        {ok, S1} -> {reply, ok, S1};
        {error, Why} -> {reply, {error, Why}, S}
    end;
handle_call(Request, _, S) ->
    {Answer, S1} = done(Request, S),
    {reply, Answer, S1}.

-spec handle_cast(Msg, state()) -> {noreply, state()} when Msg :: atom().
handle_cast(_, S) -> {noreply, S}.

-spec handle_info(Msg, state()) -> {noreply, state()} | {stop, Why, state()} when Msg :: tuple() | sweep, Why :: atom() | tuple().
handle_info(sweep, S) ->
    _ = erlang:send_after(?SWEEP_MS, self(), sweep),
    {noreply, S.conn === none ? S : swept(S)};
handle_info({'EXIT', _, Why}, S) -> {stop, Why, S};
handle_info(_, S) -> {noreply, S}.

-spec terminate(Why, state()) -> ok when Why :: atom() | tuple().
terminate(_, #{conn := none}) -> ok;
terminate(_, #{conn := Conn}) -> kylix_redis:close(Conn).

-spec connected(state()) -> {ok, state()} | {error, string()}.
connected(#{options := Options, wait := Wait} = S) ->
    case kylix_redis:connect(Options.url, (maps:with([username, password], Options))#{timeout => Wait}) of
        {ok, Conn} -> {ok, S#{conn := Conn}};
        {error, Why} -> {error, Why}
    end.

%% ------------------------------------------------------------------
%% The keys of the server: e:Key is an entry, i the index, x the index by the end, v the last version.
%% ------------------------------------------------------------------

-spec done(request(), state()) -> {answer(), state()}.
done({read, Key}, S) ->
    case first([["GET", named(S, Key)]], S) of
        {ok, [Found], S1} -> {case entry(Found) of none -> {error, not_found}; Entry -> {ok, Entry} end, S1};
        {error, Why, S1} -> {{error, Why}, S1}
    end;
done({scan, After, Limit}, S) ->
    From = After === none ? "-" : ["(", After],
    case first([["ZRANGEBYLEX", [S.prefix, "i"], From, "+", "LIMIT", "0", integer_to_binary(Limit)]], S) of
        {ok, [[]], S1} -> {{ok, [], none}, S1};
        {ok, [Keys], S1} ->
            case first([["MGET" | [named(S, K) || K <- Keys]]], S1) of
                {ok, [Values], S2} ->
                    Entries = [{K, E} || {K, V} <- lists:zip(Keys, Values), E <- [entry(V)], E =/= none],
                    {{ok, Entries, length(Keys) < Limit ? none : lists:last(Keys)}, S2};
                {error, Why, S2} -> {{error, Why}, S2}
            end;
        {error, Why, S1} -> {{error, Why}, S1}
    end;
done({change, Key, Change}, S) -> changed(Key, Change, ?ATTEMPTS, S).

-spec changed(key(), kylix_kv_provider:change(), non_neg_integer(), state()) -> {answer(), state()}.
changed(_, _, 0, S) -> {{error, unavailable}, S};
changed(Key, Change, Left, S) ->
    %% The version is asked for after the key is watched: whoever writes later has a greater one.
    case first([["WATCH", named(S, Key)], ["TIME"], ["GET", named(S, Key)], ["INCR", [S.prefix, "v"]]], S) of
        {ok, [_, [Seconds, Micros], Found, Next], S1} ->
            case kylix_kv_provider:decide(entry(Found), Change, in_ms(Seconds, Micros), Next) of
                {write, Entry} -> committed(Key, Change, Left, {ok, Next}, writes(S, Key, Entry), S1);
                delete -> committed(Key, Change, Left, {ok, 0}, [["DEL", named(S, Key)] | forgets(S, Key)], S1);
                nothing -> left({ok, 0}, S1);
                {error, Why} -> left({error, Why}, S1)
            end;
        {error, Why, S1} -> {{error, Why}, S1}
    end.

-spec writes(state(), key(), entry()) -> [[iodata()]].
writes(S, Key, #{value := Value, version := Version, expires := Expires}) ->
    Name = named(S, Key),
    Index = ["ZADD", [S.prefix, "i"], "0", Key],
    case Expires of
        none -> [["SET", Name, <<Version:64, 0:64, Value/binary>>], Index, ["ZREM", [S.prefix, "x"], Key]];
        _ ->
            End = integer_to_binary(Expires),
            [["SET", Name, <<Version:64, Expires:64, Value/binary>>, "PXAT", End], Index, ["ZADD", [S.prefix, "x"], End, Key]]
    end.

-spec forgets(state(), key()) -> [[iodata()]].
forgets(S, Key) -> [["ZREM", [S.prefix, "i"], Key], ["ZREM", [S.prefix, "x"], Key]].

%% The key is not watched any more.
-spec left(answer(), state()) -> {answer(), state()}.
left(Answer, S) ->
    case asks([["UNWATCH"]], S) of
        {ok, _, S1} -> {Answer, S1};
        {error, _, S1} -> {Answer, S1}
    end.

-spec committed(key(), kylix_kv_provider:change(), pos_integer(), answer(), [[iodata()]], state()) -> {answer(), state()}.
committed(Key, Change, Left, Answer, Writes, S) ->
    case asks([["MULTI"]] ++ Writes ++ [["EXEC"]], S) of
        {ok, Replies, S1} ->
            case {[Code || {failed, Code} <- Replies], lists:last(Replies)} of
                {[], null} -> changed(Key, Change, Left - 1, S1);
                {[], _} -> {Answer, S1};
                %% Refused before EXEC: nothing of it was done.
                {[Code | _], _} -> {{error, refused(Code)}, S1}
            end;
        %% It was sent, and the answer did not come.
        {error, _, S1} -> {{error, timeout}, S1}
    end.

-spec refused(binary()) -> reason().
refused("OOM") -> full;
refused(_) -> unavailable.

%% What may be asked again: with a connection that the server had closed, once more with another one.
-spec first([[iodata()]], state()) -> {ok, [kylix_redis:reply()], state()} | {error, reason(), state()}.
first(Commands, S) ->
    Asked = case asks(Commands, S) of
        {error, Lost, #{conn := none} = S1} when Lost === closed; Lost === unsent; Lost === none ->
            case connected(S1) of
                {ok, S2} -> asks(Commands, S2);
                {error, _} -> {error, closed, S1}
            end;
        Other -> Other
    end,
    case Asked of
        {ok, Replies, Ready} ->
            case [Code || {failed, Code} <- Replies] of
                [] -> {ok, Replies, Ready};
                [Code | _] ->
                    {_, Ready1} = left({error, unavailable}, Ready),
                    {error, refused(Code), Ready1}
            end;
        {error, _, Failed} -> {error, unavailable, Failed}
    end.

-spec asks([[iodata()]], state()) -> {ok, [kylix_redis:reply()], state()} | {error, unsent | timeout | closed | protocol | none, state()}.
asks(_, #{conn := none} = S) -> {error, none, S};
asks(Commands, #{conn := Conn} = S) ->
    case kylix_redis:ask(Conn, Commands) of
        {ok, Replies, Conn1} -> {ok, Replies, S#{conn := Conn1}};
        {error, Why} -> {error, Why, S#{conn := none}}
    end.

%% The server deletes what expired, but not from the indexes.
-spec swept(state()) -> state().
swept(S) ->
    maybe
        {ok, [[Seconds, Micros]], S1} ?= first([["TIME"]], S),
        {ok, [Keys], S2} ?= first([["ZRANGEBYSCORE", [S.prefix, "x"], "-inf", integer_to_binary(in_ms(Seconds, Micros)), "LIMIT", "0", integer_to_binary(?SWEEP_KEYS)]], S1),
        lists:foldl((Key, Acc) -> forgotten(Key, Acc), S2, Keys)
    else
        {error, _, Failed} -> Failed
    end.

%% Unless somebody writes it again now.
-spec forgotten(key(), state()) -> state().
forgotten(Key, S) ->
    case first([["WATCH", named(S, Key)], ["EXISTS", named(S, Key)]], S) of
        {ok, [_, 0], S1} -> element(3, asks([["MULTI"]] ++ forgets(S, Key) ++ [["EXEC"]], S1));
        {ok, _, S1} -> element(2, left({ok, 0}, S1));
        {error, _, S1} -> S1
    end.

-spec in_ms(binary(), binary()) -> integer().
in_ms(Seconds, Micros) -> binary_to_integer(Seconds) * 1000 + binary_to_integer(Micros) div 1000.

-spec named(state(), key()) -> iodata().
named(#{prefix := Prefix}, Key) -> [Prefix, "e:", Key].

%% What is there and is not ours is a value that nobody can read, and not a key that is not there.
-spec entry(kylix_redis:reply()) -> entry() | none.
entry(<<Version:64, Expires:64, Value/binary>>) -> #{value => Value, version => Version, expires => Expires === 0 ? none : Expires};
entry(null) -> none;
entry(_) -> #{value => <<>>, version => 0, expires => none}.
