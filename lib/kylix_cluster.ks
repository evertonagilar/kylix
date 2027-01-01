%% The group of the programs of one application that have the same entries: the stores of -kv and the sessions with the provider
%% distributed (#254). Each program is a member, with all of the entries in its memory. kylix_consensus decides the order of the
%% changes, kylix_cluster_data makes them, kylix_cluster_link talks to the others, and kylix_cluster_join finds them.
%%
%% The application says nothing about it. Who installs it does, in the environment (docs/CLUSTER.md):
%%
%%     KYLIX_CLUSTER=kubernetes KYLIX_CLUSTER_NAME=shop KYLIX_CLUSTER_SECRET_FILE=/run/secrets/cluster ...
%%
%% Without KYLIX_CLUSTER the program is a group of one: everything works, and ends with it.
%%
%% unavailable is the answer when a majority cannot be asked, in reads too: a member that is away from the others does not know if a
%% session was ended, and does not say that it is good.
-module(kylix_cluster).
-behaviour(application).
-behaviour(gen_server).
-export([attach/0, detach/0, read/0, change/4, watch/1, unwatch/1, is_shared/0]).
%% For who takes care of the program
-export([status/0, is_ready/0, settings/1]).
-export([start/2, prep_stop/1, stop/1, start_link/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2]).
-export_type([settings/0, status/0, group/0]).

-type id() :: kylix_consensus:id().
-type key() :: kylix_kv_provider:key().
-type reason() :: kylix_kv_provider:reason().
-type group() :: binary().
%% alone: only this program. static: a list with all of them, that does not change. kubernetes: the pods of a workload.
-type settings() ::
    #{kind := alone}
    | #{kind := static, name := binary(), member := binary(), listen := binary() | any, port := inet:port_number(), secrets := secrets(), members := #{binary() => kylix_cluster_link:address()}}
    | #{kind := kubernetes, name := binary(), member := binary(), listen := binary() | any, port := inet:port_number(), secrets := secrets(), uid := binary(), address := kylix_cluster_link:address(), account := binary()}.
-type secrets() :: {file, binary()} | {text, [binary(), ...]}.

%% redundancy: how many may end now, and everything stays and works.
-type status() :: #{
    kind := alone | static | kubernetes, state := seeking | joining | learner | voter, is_leader := boolean(), member := id(), group := group() | none,
    leader := id() | none, members := #{id() => voter | learner}, redundancy := non_neg_integer(),
    term := non_neg_integer(), applied := non_neg_integer(), last := non_neg_integer(), log_bytes := non_neg_integer(),
    entries := non_neg_integer(), entry_bytes := non_neg_integer(), counters := counters()
}.
%% Since the program started. commit_us: the time of the changes that were asked here, all of them together.
-type counters() :: #{counter() => non_neg_integer()}.
-enum counter { sent_bytes, sent_frames, lost_frames, received_bytes, received_frames, commits, commit_us, commit_max_us, conflicts, unavailable, timeouts, reads, elections, copies_sent, copies_received, joins }.

-type from() :: gen_server:from().
-type wait() :: {from(), Deadline :: integer()}.
-type request() :: #{from := from(), space := binary(), max := pos_integer(), key := key(), change := kylix_kv_provider:change(), until := integer(), deadline := integer(), at := integer(), sent := none | integer()}.
-type watcher() :: #{pid := pid(), space := binary()}.
-type state() :: #{
    settings := settings(), identity := none | kylix_cluster_link:identity(), secrets := [binary()], listener := none | kylix_cluster_link:listener(),
    id := id(), address := kylix_cluster_link:address(), group := none | group(), promise := none | {group(), Until :: integer()},
    core := none | kylix_consensus:state(), data := kylix_cluster_data:data(), applied := non_neg_integer(), is_member := boolean(),
    %% The time of the group is the one of here and this.
    offset := none | integer(),
    links := #{id() => #{pid := pid(), used := integer()}}, addresses := #{id() => kylix_cluster_link:address()},
    leader := none | id(), without_leader := none | integer(),
    seq := pos_integer(), pending := #{kylix_cluster_data:request_id() => request()},
    %% Reads: the ones that wait to be asked, the ones that were asked, and the ones that wait for a change to get here.
    asking := [wait()], asked := none | {pos_integer(), Sent :: integer(), [wait()]}, behind := [{Index :: non_neg_integer(), Clock :: integer(), [wait()]}],
    watchers := #{reference() => watcher()}, users := non_neg_integer(),
    joiner := none | pid(), checked := integer(), swept := integer(), renewed := integer(),
    %% What the registry of Kubernetes has, and who writes it now
    recorded := none | #{id() => kylix_cluster_link:address()}, recorder := none | {pid(), #{id() => kylix_cluster_link:address()}, Allow :: none | id()}, wants := [id()],
    leaving := none | {from() | none, Deadline :: integer(), Said :: integer()},
    %% The others that said that they are leaving, and when
    going := #{id() => integer()},
    counters := counters()
}.

-define(PORT, 7946).
-define(TICK_MS, 50).
-define(CALL_MS, 5000).
%% An election takes less. After that, who asks has the answer at once.
-define(GRACE_MS, 4000).
-define(AGAIN_MS, 500).
-define(LEAVE_MS, 8000).
-define(TOGETHER_MS, 1000).
-define(PROMISE_MS, 10000).
-define(LOST_MS, 15000).
-define(SWEEP_MS, 10000).
-define(SECRET_MS, 10000).
-define(IDLE_MS, 60000).
-define(MAX_BYTES, 134217728).
-define(MAX_PENDING, 10000).
%% A process that does not take its messages does not fill the memory.
-define(MAX_WAITING, 10000).

%% ------------------------------------------------------------------
%% For the providers
%% ------------------------------------------------------------------

%% The first one that needs the group starts it, and the last one that leaves takes this member out of it.
-spec attach() -> ok | {error, Why :: string()}.
attach() ->
    case settings(environment()) of
        {ok, _} ->
            _ = application:load({application, ?MODULE, [{description, ~s"The group of kylix_cluster"}, {vsn, ~s"1"}, {modules, [?MODULE]}, {registered, [?MODULE]},
                {applications, [kernel, stdlib]}, {mod, {?MODULE, []}}]}),
            case application:start(?MODULE) of
                ok -> gen_server:call(?MODULE, attach);
                {error, {already_started, _}} -> gen_server:call(?MODULE, attach);
                {error, {{listen, Why}, _}} -> {error, ~f"KYLIX_CLUSTER: the port cannot be used: {{inet:format_error(Why)}}"};
                {error, Why} -> {error, unicode:characters_to_binary(io_lib:format("KYLIX_CLUSTER: ~0tp", [Why]))}
            end;
        {error, Why} -> {error, Why}
    end.

-spec detach() -> ok.
detach() ->
    try gen_server:call(?MODULE, detach) of
        0 -> _ = application:stop(?MODULE), ok;
        _ -> ok
    catch exit:_ -> ok
    end.

%% The table with everything that was committed when this was called, and the time of the group, that says what expired.
-spec read() -> {ok, ets:table(), Clock :: integer()} | {error, reason()}.
read() ->
    try gen_server:call(?MODULE, read, ?CALL_MS + 2000)
    catch exit:_ -> {error, unavailable}
    end.

-spec change(Space :: binary(), Max :: pos_integer(), key(), kylix_kv_provider:change()) -> {ok, kylix_kv_provider:version()} | {error, reason()}.
change(Space, Max, Key, Change) ->
    try gen_server:call(?MODULE, {change, Space, Max, Key, Change}, ?CALL_MS + 2000)
    catch
        exit:{noproc, _} -> {error, unavailable};
        exit:_ -> {error, timeout}
    end.

-spec watch(Space :: binary()) -> {ok, reference()} | {error, reason()}.
watch(Space) -> try gen_server:call(?MODULE, {watch, self(), Space}) catch exit:_ -> {error, unavailable} end.

-spec unwatch(reference()) -> ok.
unwatch(Watch) -> try gen_server:call(?MODULE, {unwatch, Watch}) catch exit:_ -> ok end.

%% Whether there are other members, or there may be.
-spec is_shared() -> boolean().
is_shared() -> os:getenv(~s"KYLIX_CLUSTER", ~s"") =/= ~s"".

%% ------------------------------------------------------------------
%% For who takes care of the program
%% ------------------------------------------------------------------

%% none: no store and no session of this program has the provider distributed.
-spec status() -> status() | none.
status() -> try gen_server:call(?MODULE, status) catch exit:_ -> none end.

%% This member can answer now, with what is committed: for the readinessProbe of the pod. Without the provider there is nothing to wait for.
-spec is_ready() -> boolean().
is_ready() ->
    case whereis(?MODULE) of
        undefined -> true;
        _ -> case read() of {ok, _, _} -> true; {error, _} -> false end
    end.

-spec environment() -> #{string() => string()}.
environment() ->
    maps:from_list([{unicode:characters_to_binary(K), unicode:characters_to_binary(V)} || L <- os:getenv(), [K, V] <- [string:split(L, ~s"=")], lists:prefix(~s"KYLIX_CLUSTER", K)]).

%% What the environment says. A name that is not known is an error, and not something that nobody sees.
-spec settings(#{string() => string()}) -> {ok, settings()} | {error, Why :: string()}.
settings(Env0) ->
    Env = #{K => V || K := V <- Env0, V =/= ""},
    Known = ["KYLIX_CLUSTER" | [<<"KYLIX_CLUSTER_", N/binary>> || N <- ["NAME", "MEMBER", "LISTEN", "PORT", "SECRET", "SECRET_FILE", "MEMBERS", "UID", "ADDRESS", "ACCOUNT"]]],
    maybe
        [] ?= lists:sort(maps:keys(Env)) -- Known,
        case maps:get("KYLIX_CLUSTER", Env, none) of
            none when map_size(Env) =:= 0 -> {ok, #{kind => alone}};
            none -> {error, "KYLIX_CLUSTER: it is needed, static or kubernetes, with the other KYLIX_CLUSTER_..."};
            "static" -> static(Env);
            "kubernetes" -> kubernetes(Env);
            Other -> {error, ~f"KYLIX_CLUSTER: it is static or kubernetes, and not {{Other}}"}
        end
    else
        [Unknown | _] -> {error, ~f"{{Unknown}}: there is no such setting"}
    end.

-spec static(#{string() => string()}) -> {ok, settings()} | {error, string()}.
static(Env) ->
    maybe
        ok ?= none_of(["UID", "ADDRESS", "ACCOUNT"], Env, "static"),
        {ok, Common} ?= common(Env),
        {ok, Text} ?= needed("MEMBERS", Env),
        {ok, Members} ?= members(Text),
        #{member := Member} = Common,
        #{Member := Address} ?= Members,
        [_, PortText] = string:split(Address, ":", trailing),
        Port = binary_to_integer(PortText),
        {ok, (maps:merge(#{port => Port}, Common))#{kind => static, members => Members}}
    else
        {error, Why} -> {error, Why};
        #{} -> {error, "KYLIX_CLUSTER_MEMBER: it is not one of KYLIX_CLUSTER_MEMBERS"}
    end.

-spec kubernetes(#{string() => string()}) -> {ok, settings()} | {error, string()}.
kubernetes(Env) ->
    maybe
        ok ?= none_of(["MEMBERS"], Env, "kubernetes"),
        {ok, Common} ?= common(Env),
        {ok, Uid} ?= needed("UID", Env),
        {ok, Ip} ?= needed("ADDRESS", Env),
        true ?= (case inet:parse_strict_address(binary_to_list(Ip)) of {ok, _} -> true; _ -> {error, "KYLIX_CLUSTER_ADDRESS: it is the address of the pod, status.podIP"} end),
        #{port := Port} = Full = maps:merge(#{port => ?PORT}, Common),
        Account = maps:get("KYLIX_CLUSTER_ACCOUNT", Env, "/var/run/secrets/kubernetes.io/serviceaccount"),
        Host = binary:match(Ip, ":") =:= nomatch ? Ip : <<"[", Ip/binary, "]">>,
        {ok, Full#{kind => kubernetes, uid => Uid, address => <<Host/binary, ":", (integer_to_binary(Port))/binary>>, account => Account}}
    end.

-spec common(#{string() => string()}) -> {ok, map()} | {error, string()}.
common(Env) ->
    maybe
        {ok, Name} ?= needed("NAME", Env),
        {ok, Member} ?= needed("MEMBER", Env),
        true ?= is_name(Name) orelse {error, "KYLIX_CLUSTER_NAME: small letters, digits and -, up to 63"},
        true ?= is_name(Member) orelse {error, "KYLIX_CLUSTER_MEMBER: small letters, digits, . and -, up to 253"},
        {ok, Secrets} ?= secrets(Env),
        {ok, _} ?= read_secrets(Secrets),
        {ok, Port} ?= port_of(Env),
        {ok, Listen} ?= listen_of(Env),
        {ok, maps:merge(#{name => Name, member => Member, secrets => Secrets, listen => Listen}, Port)}
    end.

-spec needed(string(), #{string() => string()}) -> {ok, string()} | {error, string()}.
needed(Name, Env) -> case Env of #{<<"KYLIX_CLUSTER_", Name/binary>> := V} -> {ok, V}; _ -> {error, ~f"KYLIX_CLUSTER_{{Name}}: it is needed"} end.

-spec none_of([string()], #{string() => string()}, string()) -> ok | {error, string()}.
none_of(Names, Env, Kind) ->
    case [N || N <- Names, is_map_key(<<"KYLIX_CLUSTER_", N/binary>>, Env)] of [] -> ok; [N | _] -> {error, ~f"KYLIX_CLUSTER_{{N}}: it is not for {{Kind}}"} end.

-spec is_name(string()) -> boolean().
is_name(Text) -> re:run(Text, "^[a-z0-9]([a-z0-9.-]{0,251}[a-z0-9])?$", [{capture, none}, dollar_endonly]) =:= match.

-spec port_of(#{string() => string()}) -> {ok, #{port => inet:port_number()}} | {error, string()}.
port_of(#{"KYLIX_CLUSTER_PORT" := Text}) ->
    try binary_to_integer(Text) of
        Port when Port > 0, Port < 65536 -> {ok, #{port => Port}};
        _ -> {error, "KYLIX_CLUSTER_PORT: from 1 to 65535"}
    catch error:badarg -> {error, "KYLIX_CLUSTER_PORT: from 1 to 65535"}
    end;
port_of(_) -> {ok, #{}}.

-spec listen_of(#{string() => string()}) -> {ok, binary() | any} | {error, string()}.
listen_of(#{"KYLIX_CLUSTER_LISTEN" := Ip}) ->
    case inet:parse_strict_address(binary_to_list(Ip)) of {ok, _} -> {ok, Ip}; {error, _} -> {error, "KYLIX_CLUSTER_LISTEN: it is an IP address of this computer"} end;
listen_of(_) -> {ok, any}.

-spec secrets(#{string() => string()}) -> {ok, secrets()} | {error, string()}.
secrets(#{"KYLIX_CLUSTER_SECRET" := _, "KYLIX_CLUSTER_SECRET_FILE" := _}) -> {error, "KYLIX_CLUSTER_SECRET: with KYLIX_CLUSTER_SECRET_FILE, only one of them"};
secrets(#{"KYLIX_CLUSTER_SECRET" := Text}) -> {ok, {text, [Text]}};
secrets(#{"KYLIX_CLUSTER_SECRET_FILE" := File}) -> {ok, {file, File}};
secrets(_) -> {error, "KYLIX_CLUSTER_SECRET_FILE: it is needed, or KYLIX_CLUSTER_SECRET"}.

%% One in each line. The first is the one of this member. A second one is still taken from the others, while the secret changes.
-spec read_secrets(secrets()) -> {ok, [binary(), ...]} | {error, string()}.
read_secrets({text, Secrets}) -> long_enough(Secrets);
read_secrets({file, File}) ->
    case file:read_file(File) of
        {ok, Text} -> long_enough([One || L <- string:split(Text, "\n", all), One <- [string:trim(L)], One =/= ""]);
        {error, Why} -> {error, ~f"KYLIX_CLUSTER_SECRET_FILE: {{file:format_error(Why)}}"}
    end.

-spec long_enough([binary()]) -> {ok, [binary(), ...]} | {error, string()}.
long_enough([_ | _] = Secrets) -> lists:all(fun(One) -> byte_size(One) >= 32 end, Secrets) ? {ok, Secrets} : {error, "KYLIX_CLUSTER_SECRET: it is random, with 32 characters or more"};
long_enough([]) -> {error, "KYLIX_CLUSTER_SECRET_FILE: it is empty"}.

%% a=10.0.0.1:7946,b=10.0.0.2:7946
-spec members(string()) -> {ok, #{binary() => kylix_cluster_link:address()}} | {error, string()}.
members(Text) ->
    Parts = [string:split(string:trim(P), "=") || P <- string:split(Text, ",", all)],
    Good = [{N, A} || [N, A] <- Parts, is_name(N), re:run(A, "^(\\[[0-9a-fA-F:.]+\\]|[^:\\[\\]]+):[0-9]{1,5}$", [{capture, none}, dollar_endonly]) =:= match],
    case length(Good) =:= length(Parts) andalso maps:from_list(Good) of
        #{} = Members when map_size(Members) =:= length(Parts), map_size(Members) =< 15 -> {ok, Members};
        _ -> {error, "KYLIX_CLUSTER_MEMBERS: it is a list as a=10.0.0.1:7946,b=10.0.0.2:7946, with up to 15 names that are not the same"}
    end.

%% ------------------------------------------------------------------
%% The application of OTP: so the member leaves the group when the program ends
%% ------------------------------------------------------------------

-spec start(application:start_type(), []) -> {ok, pid()} | {error, Why} when Why :: tuple() | atom().
start(_, []) ->
    {ok, Settings} = settings(environment()),
    start_link(Settings).

-spec prep_stop(State) -> State when State :: dynamic().
prep_stop(State) ->
    _ = try gen_server:call(?MODULE, leave, ?LEAVE_MS + 2000) catch exit:_ -> ok end,
    State.

-spec stop(State) -> ok when State :: dynamic().
stop(_) -> ok.

-spec start_link(settings()) -> {ok, pid()} | {error, Why} when Why :: tuple() | atom().
start_link(Settings) -> gen_server:start_link({local, ?MODULE}, ?MODULE, Settings, []).

%% ------------------------------------------------------------------
%% The process
%% ------------------------------------------------------------------

-spec init(settings()) -> {ok, state()} | {stop, {listen, inet:posix()}}.
init(#{kind := Kind} = Settings) ->
    process_flag(trap_exit, true),
    process_flag(message_queue_data, off_heap),
    Now = now_ms(),
    S = #{settings => Settings, identity => none, secrets => [], listener => none, id => new_id(Settings), address => address(Settings), group => none, promise => none,
        core => none, data => kylix_cluster_data:new(0), applied => 0, is_member => false, offset => none, links => #{}, addresses => #{}, leader => none, without_leader => Now,
        seq => 1, pending => #{}, asking => [], asked => none, behind => [], watchers => #{}, users => 0, joiner => none, checked => Now, swept => Now, renewed => Now,
        recorded => none, recorder => none, wants => [], leaving => none, going => #{}, counters => #{}},
    _ = erlang:send_after(?TICK_MS, self(), tick),
    case Kind of
        alone -> {ok, begins(new_group(), first_base(S), S)};
        _ ->
            {ok, _} = application:ensure_all_started([ssl | (maps:get(kind, Settings) =:= kubernetes ? [inets] : [])]),
            #{secrets := From, listen := Where, port := Port} = Settings,
            {ok, Secrets} = read_secrets(From),
            case kylix_cluster_link:listen(Where, Port, self()) of
                {ok, Listener} -> {ok, seeks(S#{listener := Listener, secrets := Secrets, identity := kylix_cluster_link:identity(Secrets, scope(Settings))})};
                {error, Why} -> {stop, {listen, Why}}
            end
    end.

%% Two groups with the same secret do not talk when any of these is not the same.
-spec scope(settings()) -> binary().
scope(#{kind := static, name := Name}) -> <<"static/", Name/binary>>;
scope(#{kind := kubernetes, name := Name, account := Account}) -> <<"kubernetes/", (kylix_cluster_kubernetes:namespace(Account))/binary, "/", Name/binary>>.

-spec address(settings()) -> kylix_cluster_link:address().
address(#{kind := alone}) -> <<>>;
address(#{kind := static, member := Member, members := Members}) -> maps:get(Member, Members);
address(#{address := Address}) -> Address.

%% Each time that a member starts it is another one: it does not have what the one before had.
-spec new_id(settings()) -> id().
new_id(Settings) ->
    New = binary:encode_hex(crypto:strong_rand_bytes(8), lowercase),
    case Settings of
        #{kind := alone} -> New;
        #{kind := static, member := Member} -> <<Member/binary, "/", New/binary>>;
        #{kind := kubernetes, member := Member, uid := Uid} -> <<Member/binary, "/", Uid/binary, "/", New/binary>>
    end.

-spec new_group() -> group().
new_group() -> binary:encode_hex(crypto:strong_rand_bytes(16), lowercase).

%% The versions begin in the time, so that the ones of a group are not the ones of another that ended.
-spec first_base(state()) -> kylix_consensus:base().
first_base(#{id := Id} = S) ->
    #{index => erlang:system_time(microsecond), term => 0, config => #{members => #{Id => (myself(S))#{role := voter}}, floor => 1}}.

-spec myself(state()) -> kylix_consensus:member().
myself(#{settings := Settings, address := Address}) -> #{role => learner, name => maps:get(member, Settings, <<>>), address => Address}.

%% This member is one of the first ones of a group.
-spec begins(group(), kylix_consensus:base(), state()) -> state().
begins(Group, Base, #{id := Id} = S) ->
    S1 = enters(Group, Base, S#{offset := erlang:system_time(millisecond) - now_ms()}),
    event(start, S1#{is_member := is_map_key(Id, Base.config.members)}).

-spec enters(group(), kylix_consensus:base(), state()) -> state().
enters(Group, #{index := Index, config := #{members := Members}} = Base, #{id := Id, data := Data} = S) ->
    ok = kylix_cluster_data:delete(Data),
    Core = kylix_consensus:new(#{id => Id, base => Base, now => now_ms(), seed => rand:uniform(1 bsl 50)}),
    S#{core := Core, group := Group, promise := none, data := kylix_cluster_data:new(0), applied := Index, is_member := false,
        addresses := #{M => A || M := #{address := A} <- Members}}.

%% Out of the group, with nothing: this program is another member from now on.
-spec again(state()) -> state().
again(#{settings := Settings, data := Data, links := Links, watchers := Watchers} = S) ->
    logger:warning("kylix_cluster: this member is not of the group any more, and looks for it again"),
    ok = kylix_cluster_data:delete(Data),
    [hung_up(Pid) || #{pid := Pid} <- maps:values(Links)],
    [Pid ! {kylix_kv, Watch, overflow} || Watch := #{pid := Pid} <- Watchers],
    seeks(led_by(none, S#{id := new_id(Settings), core := none, group := none, promise := none, data := kylix_cluster_data:new(0), applied := 0, is_member := false, links := #{},
        addresses := #{}, watchers := #{}, recorded := none, recorder := none, wants := [], behind := []})).

-spec seeks(state()) -> state().
seeks(#{settings := Settings, identity := Identity, id := Id, joiner := Joiner} = S) ->
    Joiner =:= none orelse begin unlink(Joiner), exit(Joiner, kill) end,
    Member = myself(S),
    Owner = self(),
    S#{joiner := spawn_link(fun() -> kylix_cluster_join:run(Owner, Settings, Identity, Id, Member) end), checked := now_ms()}.

-spec now_ms() -> integer().
now_ms() -> erlang:monotonic_time(millisecond).

%% The time of the group: of who began it, and then of the leaders, that say it to the others all the time. The clock of the computer of
%% this program does not matter.
-spec clock(state()) -> integer().
clock(#{offset := none, data := Data}) -> kylix_cluster_data:clock(Data);
clock(#{offset := Offset, data := Data}) -> max(kylix_cluster_data:clock(Data), now_ms() + Offset).

%% ------------------------------------------------------------------
%% Calls
%% ------------------------------------------------------------------

-spec handle_call(Request, from(), state()) -> {reply, Answer, state()} | {noreply, state()} when Request :: atom() | tuple(), Answer :: dynamic().
handle_call(read, From, #{asking := Asking} = S) ->
    case answers(S) of
        true -> {noreply, asks(S#{asking := [{From, now_ms() + ?CALL_MS} | Asking]})};
        false -> {reply, {error, unavailable}, counted(unavailable, 1, S)}
    end;
handle_call({change, Space, Max, Key, Change}, From, #{seq := Seq, pending := Pending, id := Id} = S) ->
    case answers(S) andalso map_size(Pending) < ?MAX_PENDING of
        true ->
            Now = now_ms(),
            Request = #{from => From, space => Space, max => Max, key => Key, change => Change, until => clock(S) + ?CALL_MS + 1000, deadline => Now + ?CALL_MS,
                at => erlang:monotonic_time(microsecond), sent => none},
            {noreply, sends({Id, Seq}, S#{seq := Seq + 1, pending := Pending#{{Id, Seq} => Request}})};
        false -> {reply, {error, unavailable}, counted(unavailable, 1, S)}
    end;
handle_call(attach, _, #{users := N} = S) -> {reply, ok, S#{users := N + 1}};
handle_call(detach, _, #{users := N} = S) -> {reply, N - 1, S#{users := N - 1}};
handle_call({watch, Pid, Space}, _, #{watchers := Watchers} = S) ->
    Watch = monitor(process, Pid),
    {reply, {ok, Watch}, S#{watchers := Watchers#{Watch => #{pid => Pid, space => Space}}}};
handle_call({unwatch, Watch}, _, #{watchers := Watchers} = S) ->
    _ = demonitor(Watch, [flush]),
    {reply, ok, S#{watchers := maps:remove(Watch, Watchers)}};
handle_call(status, _, S) -> {reply, state_of(S), S};
handle_call(identity, _, #{identity := Identity} = S) -> {reply, Identity, S};
handle_call({asked, Question}, _, S) -> {Answer, S1} = answered(Question, S), {reply, Answer, S1};
%% Of kylix_cluster_join
handle_call({enter, Group}, _, #{group := Group, is_member := Member} = S) -> {reply, Member, S};
handle_call({enter, Group}, _, S) ->
    {reply, false, enters(Group, #{index => 0, term => 0, config => #{members => #{}, floor => 1}}, S)};
handle_call({begins, Group}, _, #{core := none} = S) -> {reply, ok, begins(Group, first_base(S), S)};
handle_call({begins, _}, _, S) -> {reply, no, S};
handle_call(leave, From, S) -> leaves(S#{leaving := {From, now_ms() + ?LEAVE_MS, 0}}).

-spec handle_cast(Msg, state()) -> {noreply, state()} when Msg :: atom().
handle_cast(_, S) -> {noreply, S}.

%% Whether to wait for a leader. There is none for a while in each election.
-spec answers(state()) -> boolean().
answers(#{without_leader := Since}) -> Since =:= none orelse now_ms() - Since < ?GRACE_MS.

-spec state_of(state()) -> status().
state_of(#{settings := #{kind := Kind}, id := Id, group := Group, leader := Leader, applied := Applied, data := Data, counters := Counters, core := Core, is_member := Member}) ->
    #{entries := Entries, bytes := Bytes} = kylix_cluster_data:sizes(Data),
    Common = #{kind => Kind, member => Id, group => Group, leader => Leader, applied => Applied, entries => Entries, entry_bytes => Bytes, counters => Counters},
    case Core of
        none -> Common#{state => seeking, is_leader => false, members => #{}, redundancy => 0, term => 0, last => 0, log_bytes => 0};
        _ ->
            #{role := Role, term := Term, last := Last, log_bytes := LogBytes, quorum := Quorum} = kylix_consensus:status(Core),
            #{members := Members} = Config = kylix_consensus:committed_config(Core),
            Common#{state => case Members of #{Id := #{role := R}} when Member -> R; _ -> joining end, is_leader => Role =:= leader, members => #{M => R || M := #{role := R} <- Members},
                redundancy => max(0, length(kylix_consensus:voters(Config)) - Quorum), term => Term, last => Last, log_bytes => LogBytes}
    end.

%% ------------------------------------------------------------------
%% The others ask, before they are of the group
%% ------------------------------------------------------------------

-spec answered(tuple(), state()) -> {tuple(), state()}.
answered({who, _}, #{core := none, id := Id} = S) -> {{fresh, Id}, S};
answered({who, Asker}, #{core := Core, group := Group, leader := Leader, addresses := Addresses, id := Id, address := Address} = S) ->
    Where = case Leader of none -> none; Id -> Address; _ -> maps:get(Leader, Addresses, none) end,
    {{member, Group, Where, is_map_key(Asker, kylix_consensus:config(Core).members)}, S};
%% To be one of the first ones of a group. Only of one of them, until the time ends: so two groups do not have a majority of the list.
answered({promise, Group}, #{core := none, promise := Promise, id := Id} = S) ->
    Now = now_ms(),
    case Promise of
        {Other, Until} when Other =/= Group, Until > Now -> {{no, promised}, S};
        _ -> {{yes, Id}, S#{promise := {Group, Now + ?PROMISE_MS}}}
    end;
answered({promise, _}, S) -> {{no, member}, S};
answered({found, Group, Base}, #{core := none, promise := {Group, Until}, id := Id} = S) ->
    case now_ms() < Until andalso is_map_key(Id, (Base as kylix_consensus:base()).config.members) of
        true -> {{yes, Id}, begins(Group, Base, S)};
        false -> {{no, late}, S}
    end;
answered({found, _, _}, S) -> {{no, late}, S};
answered({join, Id, Member}, #{core := Core, leader := Leader, id := Leader, group := Group} = S) when Core =/= none ->
    #{members := Members} = kylix_consensus:config(Core),
    #{name := Name, address := Address} = Checked = Member as kylix_consensus:member(),
    %% The one that had this name before ended: it is the same place, in the list or in the workload.
    Before = [M || M := #{name := N} <- Members, N =:= Name, M =/= Id],
    case is_allowed(Name, Address, S) of
        false -> {{no, not_a_member}, S};
        true when is_map_key(Id, Members) -> {{joining, Group}, S};
        true when Before =/= [] -> {{joining, Group}, event({remove, hd(Before)}, S)};
        true -> {{joining, Group}, counted(joins, 1, event({join, Id, Checked}, S#{addresses := (S.addresses)#{Id => Address}}))}
    end;
answered({join, _, _}, S) -> {{no, not_the_leader}, S};
answered(_, S) -> {{no, unknown}, S}.

-spec is_allowed(binary(), kylix_cluster_link:address(), state()) -> boolean().
is_allowed(Name, Address, #{settings := #{kind := static, members := Members}}) -> maps:get(Name, Members, none) =:= Address;
is_allowed(_, _, _) -> true.

%% ------------------------------------------------------------------
%% Messages
%% ------------------------------------------------------------------

-spec handle_info(Message, state()) -> {noreply, state()} | {stop, Why, state()} when Message :: tuple() | tick, Why :: dynamic().
handle_info(tick, S) ->
    _ = erlang:send_after(?TICK_MS, self(), tick),
    {noreply, ticked(S)};
handle_info({said, Bytes}, S) ->
    S1 = counted(received_frames, 1, counted(received_bytes, byte_size(Bytes), S)),
    {noreply, try binary_to_term(Bytes, [safe]) of Frame -> said(Frame, S1) catch error:badarg -> S1 end};
handle_info({recorded, Pid, Result}, #{recorder := {Pid, Voters, Allow}} = S) ->
    S1 = S#{recorder := none},
    {noreply, case Result of
        ok ->
            S2 = S1#{recorded := Voters},
            Allow =:= none ? S2 : event({allow, Allow}, S2);
        {error, Why} -> logger:warning("kylix_cluster: the registry of the group: ~0tp", [Why]), S1
    end};
handle_info({uncopied, Id}, S) -> {noreply, event({uncopied, Id}, S)};
handle_info({again, Group}, #{group := Group} = S) -> {noreply, again(S)};
handle_info({'DOWN', Watch, process, _, _}, #{watchers := Watchers} = S) -> {noreply, S#{watchers := maps:remove(Watch, Watchers)}};
handle_info({'EXIT', Pid, _}, #{joiner := Pid} = S) -> {noreply, S#{joiner := none}};
handle_info({'EXIT', Pid, Why}, #{recorder := {Pid, _, _}} = S) when Why =/= normal -> {noreply, S#{recorder := none}};
handle_info({'EXIT', Pid, _}, #{links := Links} = S) -> {noreply, S#{links := #{Id => L || Id := #{pid := P} = L <- Links, P =/= Pid}}};
handle_info(_, S) -> {noreply, S}.

-spec terminate(Why, state()) -> ok when Why :: dynamic().
terminate(_, #{watchers := Watchers, listener := Listener}) ->
    [Pid ! {kylix_kv, Watch, closed} || Watch := #{pid := Pid} <- Watchers],
    Listener =:= none ? ok : kylix_cluster_link:close(Listener).

%% Of a member of this group. Clock: the time of the group, when who sent it is the leader.
-spec said(dynamic(), state()) -> state().
said({Group, Id, From, Address, Clock, Message}, #{group := Group, id := Id, core := Core} = S) when Core =/= none, is_binary(From), is_binary(Address) ->
    heard(Message, From, in_time(Clock, S#{addresses := (S.addresses)#{From => Address}}));
said(_, S) -> S.

-spec in_time(none | integer(), state()) -> state().
in_time(Clock, #{offset := Offset} = S) when is_integer(Clock) ->
    New = Clock - now_ms(),
    Offset =:= none orelse New > Offset ? S#{offset := New} : S;
in_time(_, S) -> S.

-spec heard(dynamic(), id(), state()) -> state().
heard({raft, Message}, From, S) ->
    is_tuple(Message) andalso element(1, Message) =:= restore ? event({message, From, Message}, counted(copies_received, 1, S)) : event({message, From, Message}, S);
%% For the leader. When it is not, who asked says it again to the one that is.
heard({change, Id, Until, Limits, At, Change}, _, #{leader := Leader, id := Leader} = S) -> proposes(Id, Until, Limits, At, Change, S);
heard({read, N}, From, #{leader := Leader, id := Leader} = S) -> event({read, {From, N}}, S);
%% All of them know who is leaving: any of them may have to lead.
heard({leave, Id}, From, #{going := Going} = S) -> leaves(Id, From, S#{going := Going#{Id => now_ms()}});
heard({readable, N, Index, Clock}, _, S) -> readable(N, Index, Clock, S);
heard({left, Id}, _, #{id := Id} = S) -> has_left(S);
heard(_, _, S) -> S.

%% ------------------------------------------------------------------
%% What the consensus says
%% ------------------------------------------------------------------

-spec event(kylix_consensus:event(), state()) -> state().
event(_, #{core := none} = S) -> S;
event(Event, #{core := Core} = S) ->
    {Effects, Core1} = kylix_consensus:handle(Event, Core),
    lists:foldl(fun effect/2, S#{core := Core1}, Effects).

-spec effect(kylix_consensus:effect(), state()) -> state().
%% The others of the list are of a group that this member left.
effect(_, #{core := none} = S) -> S;
effect({send, To, Message}, S) -> say(To, {raft, Message}, S);
effect({apply, Index, {data, Bytes}}, #{data := Data} = S) ->
    {Answer, Events, Data1} = kylix_cluster_data:apply(Index, Bytes, Data),
    S1 = lists:foldl(fun told/2, S#{data := Data1, applied := Index}, Events),
    up_to_date(Answer =:= none ? S1 : given(Answer, S1));
effect({apply, Index, {config, #{members := Members}}}, #{id := Id, is_member := Member, addresses := Addresses} = S) ->
    New = #{M => A || M := #{address := A} <- Members},
    S1 = without(Members, up_to_date(S#{applied := Index, addresses := maps:merge(Addresses, New)})),
    case is_map_key(Id, Members) of
        true when not Member -> logger:notice("kylix_cluster: this member, ~ts, is of the group", [Id]), S1#{is_member := true};
        true -> S1;
        false -> Member ? out(S1) : S1
    end;
effect({apply, Index, noop}, S) -> up_to_date(S#{applied := Index});
effect({readable, {Id, N}, Index}, #{id := Id} = S) -> readable(N, Index, clock(S), S);
effect({readable, {Id, N}, Index}, S) -> say(Id, {readable, N, Index, clock(S)}, S);
effect({snapshot, To, Base}, #{core := Core, data := Data, identity := Identity} = S) ->
    case S.addresses of
        #{To := Address} ->
            Frame = frame(To, {raft, {restore, kylix_consensus:status(Core).term, Base, kylix_cluster_data:copy(Data)}}, S),
            Owner = self(),
            _ = spawn(fun() -> kylix_cluster_link:copy(Address, Identity, iolist_to_binary(Frame), 30000) =:= ok orelse (Owner ! {uncopied, To}) end),
            counted(copies_sent, 1, counted(sent_bytes, iolist_size(Frame), S));
        _ -> S
    end;
effect({restore, #{index := Index, config := #{members := Members}}, Bytes}, #{data := Data, id := Id, watchers := Watchers, is_member := Member} = S) ->
    %% Nobody knows what changed in the meantime.
    [Pid ! {kylix_kv, Watch, overflow} || Watch := #{pid := Pid} <- Watchers],
    [_ = demonitor(Watch, [flush]) || Watch := _ <- Watchers],
    up_to_date(S#{data := kylix_cluster_data:restore(Bytes, Data), applied := Index, watchers := #{}, is_member := Member orelse is_map_key(Id, Members),
        addresses := maps:merge(S.addresses, #{M => A || M := #{address := A} <- Members})});
effect({leader, Leader}, #{id := Id} = S) ->
    Leader =:= Id andalso logger:info("kylix_cluster: ~ts leads the group", [Id]),
    led_by(Leader, Leader =:= Id ? counted(elections, 1, S#{recorded := none}) : S);
effect({promote, Id}, #{settings := #{kind := kubernetes}, wants := Wants} = S) -> recorded(S#{wants := lists:usort([Id | Wants])});
effect({promote, Id}, S) -> event({allow, Id}, S);
effect(gone, S) -> out(S);
%% Who asked says it again.
effect(_, S) -> S.

%% The leader says it to the ones that left: nothing else of the group gets to them, and it may be about to leave too.
-spec without(#{id() => kylix_consensus:member()}, state()) -> state().
without(Members, #{leader := Id, id := Id, going := Going} = S) ->
    lists:foldl(fun(Gone, Acc) -> say(Gone, {left, Gone}, Acc) end, S#{going := maps:with(maps:keys(Members), Going)}, maps:keys(Going) -- maps:keys(Members));
without(_, S) -> S.

%% The group does not have this member any more.
-spec out(state()) -> state().
out(#{leaving := none} = S) -> again(S);
out(S) -> has_left(S).

-spec led_by(id() | none, state()) -> state().
led_by(none, #{without_leader := Since} = S) -> S#{leader := none, without_leader := Since =:= none ? now_ms() : Since};
led_by(Leader, #{pending := Pending, asked := Asked, asking := Asking} = S) ->
    %% What was asked of another one may be lost.
    S1 = S#{leader := Leader, without_leader := none, asked := none, asking := case Asked of {_, _, Waits} -> Waits ++ Asking; none -> Asking end},
    asks(lists:foldl(fun sends/2, S1, lists:sort(maps:keys(Pending)))).

%% ------------------------------------------------------------------
%% Changes
%% ------------------------------------------------------------------

%% To the leader, once more each time that there may have been another one. It is the same request for all of them.
-spec sends(kylix_cluster_data:request_id(), state()) -> state().
sends(_, #{leader := none} = S) -> S;
sends(Id, #{leader := Leader, id := Me, pending := Pending} = S) ->
    case Pending of
        #{Id := #{space := Space, max := Max, key := Key, change := Change, until := Until} = R} ->
            S1 = S#{pending := Pending#{Id := R#{sent := now_ms()}}},
            Limits = {Max, ?MAX_BYTES},
            Leader =:= Me ? proposes(Id, Until, Limits, {Space, Key}, Change, S1) : say(Leader, {change, Id, Until, Limits, {Space, Key}, Change}, S1);
        _ -> S
    end.

-spec proposes(kylix_cluster_data:request_id(), integer(), {pos_integer(), pos_integer()}, {binary(), key()}, kylix_kv_provider:change(), state()) -> state().
proposes(Id, Until, Limits, At, Change, #{core := Core} = S) ->
    #{last := Last, commit := Commit} = kylix_consensus:status(Core),
    %% With too many that are not committed, no more of them. Who asked says it again.
    Last - Commit > ?MAX_PENDING ? S : event({propose, 0, kylix_cluster_data:change(Id, Until, clock(S), Limits, At, Change)}, S).

%% The change was made here too: who asked for it sees it.
-spec given({kylix_cluster_data:request_id(), dynamic()}, state()) -> state().
given({Id, Result}, #{pending := Pending} = S) ->
    case Pending of
        #{Id := #{from := From, at := At}} ->
            gen_server:reply(From, Result),
            Us = erlang:monotonic_time(microsecond) - At,
            #{counters := C} = S1 = counted(commits, 1, counted(commit_us, Us, S#{pending := maps:remove(Id, Pending)})),
            S2 = S1#{counters := C#{commit_max_us => max(Us, maps:get(commit_max_us, C, 0))}},
            Result =:= {error, conflict} ? counted(conflicts, 1, S2) : S2;
        _ -> S
    end.

-spec told(kylix_cluster_data:event(), state()) -> state().
told(_, #{watchers := Watchers} = S) when map_size(Watchers) =:= 0 -> S;
told({Space, Event}, #{watchers := Watchers} = S) ->
    S#{watchers := #{Watch => W || Watch := #{pid := Pid, space := Of} = W <- Watchers, Of =/= Space orelse sent(Event, Watch, Pid)}}.

-spec sent({put, key(), binary()} | {delete, key()}, reference(), pid()) -> boolean().
sent(Event, Watch, Pid) ->
    case process_info(Pid, message_queue_len) of
        {_, N} when N < ?MAX_WAITING -> Pid ! {kylix_kv, Watch, Event}, true;
        {_, _} -> _ = demonitor(Watch, [flush]), Pid ! {kylix_kv, Watch, overflow}, false;
        undefined -> false
    end.

%% ------------------------------------------------------------------
%% Reads
%% ------------------------------------------------------------------

%% One question for all of the ones that wait. The ones that come later wait for the next: what this one says may be of before them.
-spec asks(state()) -> state().
asks(#{asked := none, asking := [_ | _] = Waits, leader := Leader, seq := Seq, id := Id} = S) when Leader =/= none ->
    S1 = S#{seq := Seq + 1, asked := {Seq, now_ms(), Waits}, asking := []},
    Leader =:= Id ? event({read, {Id, Seq}}, S1) : say(Leader, {read, Seq}, S1);
asks(S) -> S.

-spec readable(pos_integer(), non_neg_integer(), integer(), state()) -> state().
readable(N, Index, Clock, #{asked := {N, _, Waits}, behind := Behind} = S) -> asks(up_to_date(S#{asked := none, behind := [{Index, Clock, Waits} | Behind]}));
readable(_, _, _, S) -> S.

%% The answers that waited for a change that is here now
-spec up_to_date(state()) -> state().
up_to_date(#{behind := []} = S) -> S;
up_to_date(#{behind := Behind, applied := Applied, data := Data} = S) ->
    {Now, Later} = lists:partition(fun({Index, _, _}) -> Index =< Applied end, Behind),
    Answers = [gen_server:reply(From, {ok, kylix_cluster_data:table(Data), Clock}) || {_, Clock, Waits} <- Now, {From, _} <- Waits],
    counted(reads, length(Answers), S#{behind := Later}).

%% ------------------------------------------------------------------
%% Time
%% ------------------------------------------------------------------

-spec ticked(state()) -> state().
ticked(S) ->
    Now = now_ms(),
    lists:foldl(fun(F, Acc) -> F(Now, Acc) end, event({tick, Now}, S), [fun late/2, fun once_more/2, fun sweeps/2, fun records/2, fun lost/2, fun idle/2, fun secret/2, fun leaving/2]).

%% The time of who waits ended.
-spec late(integer(), state()) -> state().
late(Now, #{pending := Pending, asking := Asking, asked := Asked, behind := Behind} = S) ->
    Alive = answers(S),
    IsOver = fun({_, Deadline}) -> Now >= Deadline orelse not Alive end,
    {Over1, Asking1} = lists:partition(IsOver, Asking),
    {Over2, Asked1} = case Asked of none -> {[], none}; {N, At, Waits} -> {O, W} = lists:partition(IsOver, Waits), {O, W =:= [] ? none : {N, At, W}} end,
    {Over3, Behind1} = lists:foldl(fun({I, C, Waits}, {Os, Bs}) -> {Ended, Go} = lists:partition(IsOver, Waits), {Ended ++ Os, Go =:= [] ? Bs : [{I, C, Go} | Bs]} end, {[], []}, Behind),
    Over = Over1 ++ Over2 ++ Over3,
    [gen_server:reply(From, {error, unavailable}) || {From, _} <- Over],
    %% What was sent may be done by a leader that nobody hears yet.
    Never = [Id || Id := #{sent := none, deadline := Deadline} <- Pending, Now >= Deadline orelse not Alive],
    Unknown = [Id || Id := #{sent := Sent, deadline := Deadline} <- Pending, Sent =/= none, Now >= Deadline],
    [gen_server:reply((maps:get(Id, Pending)).from, {error, unavailable}) || Id <- Never],
    [gen_server:reply((maps:get(Id, Pending)).from, {error, timeout}) || Id <- Unknown],
    S1 = S#{pending := maps:without(Never ++ Unknown, Pending), asking := Asking1, asked := Asked1, behind := Behind1},
    counted(timeouts, length(Unknown), counted(unavailable, length(Over) + length(Never), S1)).

-spec once_more(integer(), state()) -> state().
once_more(Now, #{pending := Pending, asked := Asked, asking := Asking} = S) ->
    Old = lists:sort([Id || Id := #{sent := Sent} <- Pending, Sent =:= none orelse Now - Sent >= ?AGAIN_MS]),
    S1 = lists:foldl(fun sends/2, S, Old),
    case Asked of
        {_, At, Waits} when Now - At >= ?AGAIN_MS -> asks(S1#{asked := none, asking := Waits ++ Asking});
        _ -> asks(S1)
    end.

%% What expired leaves the memory of all of them at the same place of the order.
-spec sweeps(integer(), state()) -> state().
sweeps(Now, #{leader := Id, id := Id, swept := Before, data := Data} = S) when Now - Before >= ?SWEEP_MS ->
    Clock = clock(S),
    Needs = kylix_cluster_data:needs_sweep(Data),
    S1 = S#{swept := Now},
    Needs(Clock) ? event({propose, 0, kylix_cluster_data:sweep(Clock)}, S1) : S1;
sweeps(_, S) -> S.

%% The registry has all of the voters, before they vote, and also the ones that may still vote.
-spec records(integer(), state()) -> state().
records(_, #{settings := #{kind := kubernetes}, leader := Id, id := Id, recorder := none, recorded := Recorded, core := Core} = S) when Core =/= none ->
    voters_now(S) =:= Recorded andalso S.wants =:= [] ? S : recorded(S);
records(_, S) -> S.

-spec voters_now(state()) -> #{id() => kylix_cluster_link:address()}.
voters_now(#{core := Core}) ->
    maps:from_list([{Id, Address} || C <- [kylix_consensus:committed_config(Core), kylix_consensus:config(Core)], Id := #{role := voter, address := Address} <- C.members]).

-spec recorded(state()) -> state().
recorded(#{recorder := none, settings := #{name := Name, account := Account}, group := Group, core := Core, wants := Wants, addresses := Addresses, checked := Checked} = S) ->
    %% One at a time, and not all the time when it fails.
    Now = now_ms(),
    case Now - Checked < 200 of
        true -> S;
        false ->
            {Allow, Rest} = case Wants of [Id | T] -> {Id, T}; [] -> {none, []} end,
            Voters = case Addresses of #{Allow := Address} when Allow =/= none -> (voters_now(S))#{Allow => Address}; _ -> voters_now(S) end,
            #{term := Term} = kylix_consensus:status(Core),
            Owner = self(),
            Pid = spawn_link(fun() -> Owner ! {recorded, self(), kylix_cluster_kubernetes:record(Account, Name, #{group => Group, term => Term, voters => Voters})} end),
            S#{recorder := {Pid, Voters, Allow}, wants := Rest, checked := Now}
    end;
recorded(S) -> S.

%% Nobody leads for a long time: the group may have gone on without this member, or it may be another one.
-spec lost(integer(), state()) -> state().
lost(Now, #{without_leader := Since, core := Core, is_member := true, joiner := none, checked := Checked, settings := #{kind := Kind} = Settings, identity := Identity, id := Id, group := Group} = S)
  when Since =/= none, Now - Since >= ?LOST_MS, Now - Checked >= ?LOST_MS div 3, Kind =/= alone ->
    logger:warning("kylix_cluster: nobody leads the group for ~b seconds", [(Now - Since) div 1000]),
    Owner = self(),
    %% Of who began the group, and nothing after it
    IsNew = kylix_consensus:position(Core).term =:= 0,
    S#{checked := Now, joiner := spawn_link(fun() -> kylix_cluster_join:is_out(Settings, Identity, Id, Group, IsNew) andalso (Owner ! {again, Group}) end)};
lost(_, S) -> S.

-spec idle(integer(), state()) -> state().
idle(Now, #{links := Links, core := Core} = S) ->
    case [Id || Id := #{used := Used} <- Links, Now - Used > ?IDLE_MS] of
        [] -> S;
        Old ->
            [hung_up((maps:get(Id, Links)).pid) || Id <- Old],
            Members = Core =:= none ? #{} : kylix_consensus:config(Core).members,
            S#{links := maps:without(Old, Links), addresses := maps:with(maps:keys(Members), S.addresses)}
    end.

%% The file of the secret may change while the program runs. All of the connections are made again, so that one with a secret that is not
%% good any more ends.
-spec secret(integer(), state()) -> state().
secret(Now, #{renewed := Before, settings := #{secrets := {file, _} = From} = Settings, secrets := Old, links := Links} = S) when Now - Before >= ?SECRET_MS ->
    S1 = S#{renewed := Now},
    case read_secrets(From) of
        {ok, Old} -> S1;
        {ok, New} ->
            logger:notice("kylix_cluster: the secret of the group changed"),
            [hung_up(Pid) || #{pid := Pid} <- maps:values(Links)],
            #{listen := Where, port := Port} = Settings,
            #{listener := Listener} = S,
            ok = kylix_cluster_link:close(Listener),
            {ok, Again} = kylix_cluster_link:listen(Where, Port, self()),
            S1#{secrets := New, identity := kylix_cluster_link:identity(New, scope(Settings)), links := #{}, listener := Again};
        {error, Why} -> logger:error("kylix_cluster: ~ts", [Why]), S1
    end;
secret(_, S) -> S.

%% ------------------------------------------------------------------
%% Leaving
%% ------------------------------------------------------------------

%% Another one leaves, and this member leads.
-spec leaves(id(), id(), state()) -> state().
leaves(Id, From, #{leader := Leader, id := Leader, core := Core} = S) ->
    #{members := Members, floor := Floor} = Config = kylix_consensus:config(Core),
    IsThere = is_map_key(Id, Members) orelse is_map_key(Id, kylix_consensus:committed_config(Core).members),
    %% A list does not become smaller than its majority: there is nothing to wait for.
    case IsThere andalso length(kylix_consensus:voters(Config)) > Floor of
        true -> event({remove, Id}, S);
        false -> say(From, {left, Id}, S)
    end;
leaves(_, _, S) -> S.

-spec leaves(state()) -> {reply, ok, state()} | {noreply, state()}.
leaves(#{core := none} = S) -> {reply, ok, S#{leaving := none}};
leaves(#{is_member := false} = S) -> {reply, ok, S#{leaving := none}};
leaves(#{settings := #{kind := alone}} = S) -> {reply, ok, S#{leaving := none}};
leaves(S) -> {noreply, S}.

-spec leaving(integer(), state()) -> state().
leaving(_, #{leaving := none} = S) -> S;
leaving(_, #{leaving := {none, _, _}} = S) -> S;
%% Without a leader for longer than an election, the others are not there either.
leaving(Now, #{leaving := {_, _, _}, without_leader := Since, core := Core, id := Id, going := Going} = S)
  when is_integer(Since), Now - Since >= ?TOGETHER_MS, Now - Since < ?GRACE_MS, Core =/= none ->
    %% All of them leave, and the one that led is gone: nobody will say it.
    maps:keys(kylix_consensus:config(Core).members) -- [Id | maps:keys(Going)] =:= [] ? has_left(S) : S;
leaving(Now, #{leaving := {From, Deadline, _}, without_leader := Since} = S) when Now >= Deadline; is_integer(Since), Now - Since >= ?GRACE_MS ->
    logger:warning("kylix_cluster: this member ends and the group did not answer"),
    gen_server:reply(From, ok),
    S#{leaving := {none, Deadline, Now}};
leaving(Now, #{leaving := {From, Deadline, Said}, leader := Leader, id := Id, core := Core} = S) when Now - Said >= 300, Leader =/= none, Core =/= none ->
    #{members := Members} = Config = kylix_consensus:config(Core),
    Voters = kylix_consensus:voters(Config),
    S1 = lists:foldl(fun(To, Acc) -> say(To, {leave, Id}, Acc) end, S#{leaving := {From, Deadline, Now}}, lists:usort([Leader | Voters]) -- [Id]),
    case Voters of
        _ when Leader =/= Id -> S1;
        %% Nobody else has the entries: the group ends with this member.
        [Id] when map_size(Members) =:= 1 -> dissolved(S1);
        %% A learner is about to vote.
        [Id] -> S1;
        _ ->
            %% When all of them leave at the same time, the one that leads is the last.
            Stay = [V || V <- Voters, V =/= Id, Now - maps:get(V, S.going, 0) > 1000 orelse not is_map_key(V, S.going)],
            if
                Stay =/= [] -> event({resign, Stay}, S1);
                length(Voters) =< Config.floor -> dissolved(S1);
                true -> S1
            end
    end;
leaving(_, S) -> S.

%% The group ends with this member. The others that leave may not know yet that they are out: they wait for the word of this one.
-spec dissolved(state()) -> state().
dissolved(#{settings := Settings, going := Going, group := Group, core := Core} = S) ->
    S1 = lists:foldl(fun(Id, Acc) -> say(Id, {left, Id}, Acc) end, S, maps:keys(Going)),
    case Settings of
        #{kind := kubernetes, name := Name, account := Account} ->
            case kylix_cluster_kubernetes:record(Account, Name, #{group => Group, term => kylix_consensus:status(Core).term, voters => #{}}) of
                ok -> ok;
                {error, Why} -> logger:warning("kylix_cluster: the registry of the group: ~0tp", [Why])
            end;
        _ -> ok
    end,
    has_left(S1).

-spec has_left(state()) -> state().
has_left(#{leaving := {From, Deadline, _}} = S) when From =/= none ->
    logger:notice("kylix_cluster: this member left the group"),
    gen_server:reply(From, ok),
    led_by(none, S#{leaving := {none, Deadline, now_ms()}, core := none, group := none, is_member := false, without_leader := now_ms() - ?GRACE_MS});
has_left(S) -> S.

%% ------------------------------------------------------------------
%% Saying
%% ------------------------------------------------------------------

-spec say(id(), Message, state()) -> state() when Message :: tuple().
say(To, Message, S) ->
    case called(To, S) of
        #{links := #{To := #{pid := Pid}}} = S1 ->
            Frame = frame(To, Message, S1),
            kylix_cluster_link:say(Pid, Frame) ? counted(sent_frames, 1, counted(sent_bytes, iolist_size(Frame), S1)) : counted(lost_frames, 1, S1);
        S1 -> S1
    end.

%% To: the one that had this address before may have ended, and what is for it is not for the one of now.
-spec frame(To :: id(), tuple(), state()) -> iodata().
frame(To, Message, #{group := Group, id := Id, address := Address, leader := Leader} = S) ->
    term_to_binary({Group, To, Id, Address, Leader =:= Id ? clock(S) : none, Message}).

-spec called(id(), state()) -> state().
called(To, #{links := Links, addresses := Addresses, identity := Identity} = S) ->
    case Links of
        #{To := L} -> S#{links := Links#{To := L#{used := now_ms()}}};
        _ ->
            case Addresses of
                #{To := Address} -> S#{links := Links#{To => #{pid => kylix_cluster_link:dial(Address, Identity, self()), used => now_ms()}}};
                _ -> S
            end
    end.

-spec hung_up(pid()) -> true.
hung_up(Pid) -> unlink(Pid), exit(Pid, kill).

-spec counted(counter(), integer(), state()) -> state().
counted(_, 0, S) -> S;
counted(What, N, #{counters := Counters} = S) -> S#{counters := Counters#{What => maps:get(What, Counters, 0) + N}}.
