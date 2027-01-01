%% A stream handler of Cowboy, for what its HTTP/2 does not do. docs/HTTP2.md has the measures.
%%
%% 1. The conversations of a connection do not stop each other. The connection has a window, that all its streams spend, and
%% Cowboy gives it back by one count of what was asked for. What comes for one stream is taken from that count, so it also
%% erases what the others asked for. With the window spent by a stream that nobody reads, who waits for data in another one
%% waited for ever (or for the period of read_body). So, when data come and another stream waits, that one asks again, for
%% enough. The one that nobody reads still stops at its own window.
%%
%% 2. The end of a body is not lost. If the window ends exactly with the last byte, the empty frame that tells the end stays
%% in the queue of cowlib for ever. So a byte is held for a moment when the size is one at which a window may end, and the
%% end goes with it.
%%
%% 3. Who chose a window gets it. Cowboy gives back the one of a stream only when nothing is left of it, so who sends stops and waits
%% for a turn of the network each time. With initial_stream_window_size and stream_window_margin_size in the options, it is given back
%% as it is read, each time that a margin is missing. Nothing is given back for what nobody reads.
-module(kylix_flow).
-behaviour(cowboy_stream).
-export([init/3, data/4, info/3, terminate/3, early_error/5]).

%% The window of the connection is at least this after each time, and it is done again after less than it: a frame has 16 KB.
-define(ROOM, 131072).
-define(AFTER, 65536).
%% How long a byte is held, in milliseconds
-define(HELD, 20).

%% In the dictionary of the process of the connection: the streams that wait, and the bytes that came since the last time.
%% And, for each answer in parts, how much was sent and the byte that is held.
-spec init(pos_integer(), map(), map()) -> {[tuple()], Next} when Next :: term().
init(Id, Req, Options) ->
    case Req of #{version := 'HTTP/2'} -> ok; _ -> put({?MODULE, Id}, whole) end,
    case Options of #{initial_stream_window_size := All, stream_window_margin_size := Margin} when All > Margin -> put({?MODULE, room}, All - Margin); _ -> ok end,
    {Commands, Next} = cowboy_stream:init(Id, Req, Options),
    {sent(Id, Commands), Next}.

-spec data(pos_integer(), fin | nofin, binary(), Next0) -> {[tuple()], Next} when Next0 :: term(), Next :: term().
data(Id, IsFin, Data, Next0) ->
    {Waits, Came0} = state(),
    Others = maps:remove(Id, Waits), Came = Came0 + byte_size(Data),
    case Came >= ?AFTER andalso maps:next(maps:iterator(Others)) of
        {Other, _, _} -> self() ! {{self(), Other}, ?MODULE}, put(?MODULE, {Others, 0});
        _ -> put(?MODULE, {Others, Came})
    end,
    {Commands, Next} = cowboy_stream:data(Id, IsFin, Data, Next0),
    {sent(Id, Commands), Next}.

-spec info(pos_integer(), Info, Next0) -> {[tuple()], Next} when Info :: term(), Next0 :: term(), Next :: term().
info(_, ?MODULE, Next) -> {[{flow, ?ROOM}, {flow, -?ROOM}], Next};
info(Id, {?MODULE, Total}, Next) ->
    case get({?MODULE, Id}) of
        {Total, Held, _} -> put({?MODULE, Id}, {Total, "", none}), {[{data, nofin, Held}], Next};
        _ -> {[], Next}
    end;
info(Id, Info, Next0) ->
    Given = case Info of
        {read_body, _, _, _, _} ->
            {Waits, Came} = state(), put(?MODULE, {Waits#{Id => true}, Came}),
            case {get({?MODULE, room}), get({?MODULE, Id})} of {Room, Kind} when is_integer(Room), Kind =/= whole -> [{flow, Room}, {flow, -Room}]; _ -> [] end;
        _ -> []
    end,
    {Commands, Next} = cowboy_stream:info(Id, Info, Next0),
    {Given ++ sent(Id, Commands), Next}.

-spec terminate(pos_integer(), Reason, Next) -> Res when Reason :: term(), Next :: term(), Res :: term().
terminate(Id, Why, Next) ->
    {Waits, Came} = state(),
    put(?MODULE, {maps:remove(Id, Waits), Came}),
    case erase({?MODULE, Id}) of {_, _, Timer} -> stopped(Timer); _ -> ok end,
    cowboy_stream:terminate(Id, Why, Next).

-spec early_error(pos_integer(), Reason, map(), tuple(), map()) -> tuple() when Reason :: term().
early_error(Id, Why, Partial, Resp, Options) -> cowboy_stream:early_error(Id, Why, Partial, Resp, Options).

-spec state() -> {#{pos_integer() => true}, non_neg_integer()}.
state() -> case get(?MODULE) of undefined -> {#{}, 0}; S -> S end.

-spec sent(pos_integer(), [tuple()]) -> [tuple()].
sent(_, []) -> [];
sent(Id, Commands) -> case get({?MODULE, Id}) of whole -> Commands; _ -> lists:flatmap(C -> part(Id, C), Commands) end.

-spec part(pos_integer(), tuple()) -> [tuple()].
part(Id, {headers, _, _} = C) -> put({?MODULE, Id}, {0, "", none}), [C];
part(Id, C) ->
    case get({?MODULE, Id}) of
        undefined -> [C];
        {Total, Held, Timer} ->
            case C of
                {data, nofin, Data} when Data === ""; Data === [] -> [];
                {data, nofin, Data} -> stopped(Timer), more(Id, Total, Held, iolist_to_binary(Data));
                {data, fin, Data} -> stopped(Timer), [{data, fin, [Held, Data]}];
                {_, _} when element(1, C) === trailers, Held !== "" -> stopped(Timer), [{data, nofin, Held}, C];
                {sendfile, _, _, _, _} when Held !== "" -> stopped(Timer), put({?MODULE, Id}, {Total, "", none}), [{data, nofin, Held}, C];
                _ -> [C]
            end
    end.

-spec stopped(none | reference()) -> ok.
stopped(none) -> ok;
stopped(Timer) -> _ = erlang:cancel_timer(Timer), ok.

-spec more(pos_integer(), non_neg_integer(), binary(), binary()) -> [tuple()].
more(_, _, "", "") -> [];
more(Id, Total, Held, "") -> put({?MODULE, Id}, {Total, "", none}), [{data, nofin, Held}];
more(Id, Total0, Held, Data) ->
    Total = Total0 + byte_size(Data),
    %% The windows that programs choose are multiples of 1024, or of the 65535 of the protocol.
    case Total rem 1024 === 0 orelse Total rem 65535 === 0 of
        true ->
            Size = byte_size(Data) - 1,
            <<First:Size/binary, Last/binary>> = Data,
            put({?MODULE, Id}, {Total, Last, erlang:send_after(?HELD, self(), {{self(), Id}, {?MODULE, Total}})}),
            [{data, nofin, [Held, First]}];
        false -> put({?MODULE, Id}, {Total, "", none}), [{data, nofin, [Held, Data]}]
    end.
