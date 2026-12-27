%% A stream handler of Cowboy, for the conversations of one HTTP/2 connection not to stop each other.
%%
%% The connection has a window, that all its streams spend, and Cowboy gives it back by one count of what was asked for. What
%% comes for one stream is taken from that count, so it also erases what the others asked for. With the window spent by a
%% stream that nobody reads, who waits for data in another one waited for ever (or for the period of read_body).
%%
%% So, when data come and another stream waits, that one asks again, for enough. It only makes room in the connection and
%% in the stream that waits: the one that nobody reads still stops at its own window.
-module(kylix_flow).
-behaviour(cowboy_stream).
-export([init/3, data/4, info/3, terminate/3, early_error/5]).

%% The window of the connection is at least this after each time, and it is done again after less than it: a frame has 16 KB.
-define(ROOM, 131072).
-define(AFTER, 65536).

%% In the dictionary of the process of the connection: the streams that wait, and the bytes that came since the last time.
init(Id, Req, Options) -> cowboy_stream:init(Id, Req, Options).

data(Id, IsFin, Data, Next) ->
    {Waits, Came0} = state(),
    Others = maps:remove(Id, Waits), Came = Came0 + byte_size(Data),
    case Came >= ?AFTER andalso maps:next(maps:iterator(Others)) of
        {Other, _, _} -> self() ! {{self(), Other}, ?MODULE}, put(?MODULE, {Others, 0});
        _ -> put(?MODULE, {Others, Came})
    end,
    cowboy_stream:data(Id, IsFin, Data, Next).

info(_, ?MODULE, Next) -> {[{flow, ?ROOM}, {flow, -?ROOM}], Next};
info(Id, Info, Next) ->
    case Info of
        {read_body, _, _, _, _} -> {Waits, Came} = state(), put(?MODULE, {Waits#{Id => true}, Came});
        _ -> ok
    end,
    cowboy_stream:info(Id, Info, Next).

terminate(Id, Why, Next) ->
    {Waits, Came} = state(),
    put(?MODULE, {maps:remove(Id, Waits), Came}),
    cowboy_stream:terminate(Id, Why, Next).
early_error(Id, Why, Partial, Resp, Options) -> cowboy_stream:early_error(Id, Why, Partial, Resp, Options).

state() -> case get(?MODULE) of undefined -> {#{}, 0}; S -> S end.
