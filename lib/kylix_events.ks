%% What the kernel says about files, as messages: no process has to look again and again.
%%
%%     {ok, Ref} = kylix_events:watch(~"/etc/app", [close_write, moved_to]),
%%     receive {file_event, Ref, close_write, ~"/etc/app/app.conf"} -> reload() end.
%%
%% An event is a sign to look at the file, and not a history: the kernel joins equal ones, and may lose some
%% (overflow). Only this folder is watched, and not the ones inside it. docs/EVENTOS.md has the rest.
%%
%% The VM gives one descriptor (inotify), that a single process has. It knows who wants what.
-module(kylix_events).
-behaviour(gen_server).

-export([watch/2, unwatch/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([kind/0]).

-type kind() :: modify | attrib | close_write | moved_from | moved_to | create | delete | delete_self | move_self.

-record sub { ref: reference, pid: pid, mask: non_neg_integer, path: binary }.
-record state { port: port, watches: #{integer() => [#sub{}]} = #{} }.

%% The process that calls gets {file_event, Ref, What, Path}, until unwatch/1 or its end. What is one of Kinds, or:
%%   overflow  the kernel lost events, of this or of another one: look at everything
%%   gone      the file does not exist any more, or its disk is out. It is the last one
-spec watch(file:name_all(), [kind(), ...]) -> {ok, reference()} | {error, file:posix()}.
watch(Path, [_ | _] = Kinds) ->
    Mask = lists:foldl(fun(K, M) -> M bor bit(K) end, 0, Kinds),
    gen_server:call(server(), {watch, self(), Mask, unicode:characters_to_binary(Path)}, infinity).

%% After it no event comes, not even one that was on its way.
-spec unwatch(reference()) -> ok.
unwatch(Ref) ->
    ok = gen_server:call(server(), {unwatch, Ref}, infinity),
    (fun Clean() -> receive {file_event, Ref, _, _} -> Clean() after 0 -> ok end end)().

%% It starts with the first one that needs it, and is not a child of who calls.
-spec server() -> pid().
server() ->
    case gen_server:start({local, ?MODULE}, ?MODULE, [], []) of
        {ok, Pid} -> Pid;
        {error, {already_started, Pid}} -> Pid
    end.

-spec bits() -> [{kind(), pos_integer()}].
bits() ->
    [{modify, 2}, {attrib, 4}, {close_write, 8}, {moved_from, 16#40}, {moved_to, 16#80}, {create, 16#100}, {delete, 16#200},
     {delete_self, 16#400}, {move_self, 16#800}].

-spec bit(kind()) -> pos_integer().
bit(Kind) ->
    case lists:keyfind(Kind, 1, bits()) of
        {_, Bit} -> Bit;
        false -> error({unknown_event, Kind})
    end.

%% --- The process ---

%% The official type of open_port/2 does not have {events, _}, that is only of Kylix.
-spec init([]) -> {ok, #state{}}.
init([]) -> {ok, #state{port = apply(erlang, open_port, [{events, inotify}, [binary]])}}.

-spec handle_call({watch, pid(), non_neg_integer(), binary()} | {unwatch, reference()}, gen_server:from(), #state{}) ->
    {reply, {ok, reference()} | {error, atom()} | ok, #state{}}.
handle_call({watch, Pid, Mask, Path}, _, #state{port = Port, watches = All} = S) ->
    %% The same file has only one watch, that has to keep what the others asked for: IN_MASK_ADD
    try erlang:port_control(Port, 4, [<<(Mask bor 16#20000000):32>>, Path]) of
        <<Number:32>> ->
            Sub = #sub{ref = erlang:monitor(process, Pid), pid = Pid, mask = Mask, path = Path},
            {reply, {ok, Sub#sub.ref}, S#state{watches = All#{Number => [Sub | maps:get(Number, All, [])]}}}
    catch error:Why -> {reply, {error, Why}, S}
    end;
handle_call({unwatch, Ref}, _, S) -> {reply, ok, without(Ref, S)}.

-spec handle_cast(Msg, #state{}) -> {noreply, #state{}} when Msg :: term().
handle_cast(_, S) -> {noreply, S}.

-spec handle_info({port(), {data, binary()}} | {'DOWN', reference(), process, pid(), Reason}, #state{}) ->
    {noreply, #state{}} when Reason :: term().
handle_info({Port, {data, Data}}, #state{port = Port} = S) -> {noreply, events(Data, S)};
handle_info({'DOWN', Ref, process, _, _}, S) -> {noreply, without(Ref, S)}.

-spec without(reference(), #state{}) -> #state{}.
without(Ref, #state{port = Port, watches = All} = S) ->
    _ = erlang:demonitor(Ref, [flush]),
    case [{N, Subs} || N := Subs <- All, lists:keymember(Ref, #sub.ref, Subs)] of
        [] -> S;
        [{Number, Subs}] ->
            case lists:keydelete(Ref, #sub.ref, Subs) of
                %% The file may have gone away in the meantime
                [] -> _ = try erlang:port_control(Port, 5, <<Number:32>>) catch error:_ -> ok end, S#state{watches = maps:remove(Number, All)};
                Left -> S#state{watches = All#{Number := Left}}
            end
    end.

%% struct inotify_event: the watch, the mask, a number that joins the two sides of a move, and the name, with zeros
-spec events(binary(), #state{}) -> #state{}.
events(<<Number:32/native-signed, Mask:32/native, _Cookie:32, Size:32/native, Field:Size/binary, Rest/binary>>, #state{watches = All} = S) ->
    [Name | _] = binary:split(Field, <<0>>),
    events(Rest, event(Number, Mask, Name, All, S));
events(<<>>, S) -> S.

-spec event(integer(), non_neg_integer(), binary(), #{integer() => [#sub{}]}, #state{}) -> #state{}.
event(_, Mask, _, All, S) when Mask band 16#4000 !== 0 ->
    _ = [say(Sub, overflow, "") || _ := Subs <- All, Sub <- Subs],
    S;
event(Number, Mask, _, All, S) when Mask band 16#8000 !== 0 ->
    Subs = maps:get(Number, All, []),
    _ = [begin say(Sub, gone, ""), erlang:demonitor(Sub#sub.ref, [flush]) end || Sub <- Subs],
    S#state{watches = maps:remove(Number, All)};
event(Number, Mask, Name, All, S) ->
    _ = [say(Sub, Kind, Name) || Sub <- All[Number] ?? [], {Kind, Bit} <- bits(), Bit band Mask band Sub#sub.mask !== 0],
    S.

-spec say(#sub{}, kind() | overflow | gone, binary()) -> {file_event, reference(), kind() | overflow | gone, binary()}.
say(#sub{ref = Ref, pid = Pid, path = Path}, Kind, Name) ->
    Pid ! {file_event, Ref, Kind, Name === "" ? Path : filename:join(Path, Name)}.
