%% How a program that starts finds its group (#254): a process of kylix_cluster, that asks the others and tells it. It ends when this
%% program is a member.
%%
%% What it does not do is to begin a second group where there is one. A program that starts and hears nobody does not know if it is the
%% first or if it is away from the others, and something has to say it:
%%
%%   static      the list. A group begins when a majority of the list, all of them new, promises to be of it, and never works with less
%%               than that. Two groups would need the same member, and a promise is of only one.
%%   kubernetes  a ConfigMap, that the API server lets only one write. It has the voters. While one of them may be running, nobody
%%               begins another group: not even when the others do not answer.
-module(kylix_cluster_join).
-export([run/5, is_out/5]).

-type settings() :: kylix_cluster:settings().
-type me() :: #{owner := pid(), settings := settings(), identity := kylix_cluster_link:identity(), id := kylix_consensus:id(), member := kylix_consensus:member()}.
-type heard() :: {fresh, Address :: binary(), Id :: binary()} | {member, kylix_cluster:group(), Leader :: binary() | none, IsKnown :: boolean()}.

-define(ASK_MS, 1500).
-define(AGAIN_MS, 300).

-spec run(pid(), settings(), kylix_cluster_link:identity(), kylix_consensus:id(), kylix_consensus:member()) -> ok.
run(Owner, Settings, Identity, Id, Member) -> looks(#{owner => Owner, settings => Settings, identity => Identity, id => Id, member => Member}, <<>>, 1).

%% Why it waits goes to the log when it is the same for some seconds, once.
-spec looks(me(), binary(), pos_integer()) -> ok.
looks(#{settings := #{kind := Kind}} = Me, Before, Times) ->
    case Kind =:= static ? in_list(Me) : in_registry(Me) of
        ok -> ok;
        {wait, Why} ->
            Same = Why =:= Before ? Times + 1 : 1,
            Same =:= 6 andalso Why =/= <<>> andalso logger:notice("kylix_cluster: ~ts", [Why]),
            timer:sleep(?AGAIN_MS),
            looks(Me, Why, Same)
    end.

%% The others, all at the same time
-spec heard_of([binary()], kylix_cluster_link:identity(), kylix_consensus:id()) -> [heard()].
heard_of(Addresses, Identity, Id) ->
    [H || {Address, Answer} <- asked(Addresses, Identity, {who, Id}), H <- [case Answer of
        {fresh, Other} when is_binary(Other) -> {fresh, Address, Other};
        {member, Group, Leader, IsKnown} -> {member, Group, Leader, IsKnown};
        _ -> none
    end], H =/= none].

-spec asked([binary()], kylix_cluster_link:identity(), tuple()) -> [{Address :: binary(), dynamic()}].
asked(Addresses, Identity, Question) ->
    Workers = [spawn_monitor(fun() -> exit({answer, Address, kylix_cluster_link:ask(Address, Identity, Question, ?ASK_MS)}) end) || Address <- Addresses],
    [{Address, Answer} || {_, Ref} <- Workers, {Address, {ok, Answer}} <- [receive {'DOWN', Ref, process, _, {answer, A, Got}} -> {A, Got}; {'DOWN', Ref, process, _, _} -> {<<>>, none} end]].

%% The group is there: asks its leader to come in, until it is in.
-spec comes_in([heard()], me()) -> ok | {wait, binary()} | none.
comes_in(Heard, #{owner := Owner, identity := Identity, id := Id, member := Member}) ->
    case {[{G, L} || {member, G, L, _} <- Heard, L =/= none], [G || {member, G, _, _} <- Heard]} of
        {[{Group, Leader} | _], _} ->
            case gen_server:call(Owner, {enter, Group}, infinity) of
                true -> ok;
                false ->
                    case kylix_cluster_link:ask(Leader, Identity, {join, Id, Member}, ?ASK_MS) of
                        {ok, {no, not_a_member}} -> {wait, "the group does not take this member: its name or its address is not in the list of the others"};
                        _ -> {wait, <<>>}
                    end
            end;
        {[], [_ | _]} -> {wait, "the group is there and nobody leads it: a majority of its members does not answer"};
        {[], []} -> none
    end.

%% ------------------------------------------------------------------
%% The list
%% ------------------------------------------------------------------

-spec in_list(me()) -> ok | {wait, binary()}.
in_list(#{settings := #{members := Members, member := Name}, identity := Identity, id := Id} = Me) ->
    Others = maps:values(maps:remove(Name, Members)),
    Heard = heard_of(Others, Identity, Id),
    case comes_in(Heard, Me) of
        none ->
            Floor = map_size(Members) div 2 + 1,
            Fresh = [{N, A, I} || {fresh, A, I} <- Heard, N := Address <- Members, Address =:= A],
            case length(Fresh) + 1 >= Floor of
                false -> {wait, "a majority of the list has to be there for the group to begin"};
                %% Only one of them does it, if they all hear each other.
                true -> lists:all(fun({N, _, _}) -> Name < N end, Fresh) ? founded(Fresh, Floor, Me) : {wait, <<>>}
            end;
        Other -> Other
    end.

-spec founded([{binary(), binary(), binary()}], pos_integer(), me()) -> ok | {wait, binary()}.
founded(Fresh, Floor, #{owner := Owner, identity := Identity, id := Id, member := #{address := Mine} = Member}) ->
    Group = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
    case gen_server:call(Owner, {asked, {promise, Group}}, infinity) of
        {yes, Id} ->
            Promised = [{I, #{role => voter, name => N, address => A}} || {A, {yes, I}} <- asked([A || {_, A, _} <- Fresh], Identity, {promise, Group}), {N, B, _} <- Fresh, B =:= A],
            case length(Promised) + 1 >= Floor of
                true ->
                    Members = maps:from_list([{Id, Member#{role := voter}} | Promised]),
                    Begin = {found, Group, #{index => erlang:system_time(microsecond), term => 0, config => #{members => Members, floor => Floor}}},
                    _ = asked([A || {_, #{address := A}} <- Promised, A =/= Mine], Identity, Begin),
                    case gen_server:call(Owner, {asked, Begin}, infinity) of
                        {yes, _} -> logger:notice("kylix_cluster: a new group, of ~b members", [map_size(Members)]), ok;
                        {no, _} -> {wait, <<>>}
                    end;
                false -> timer:sleep(rand:uniform(500)), {wait, <<>>}
            end;
        _ -> {wait, <<>>}
    end.

%% ------------------------------------------------------------------
%% Kubernetes
%% ------------------------------------------------------------------

-spec in_registry(me()) -> ok | {wait, binary()}.
in_registry(#{settings := #{name := Name, account := Account}, identity := Identity, id := Id, member := Member, owner := Owner} = Me) ->
    case kylix_cluster_kubernetes:look(Account, Name) of
        {ok, #{voters := Voters} = Record} ->
            Heard = heard_of(maps:values(Voters), Identity, Id),
            case comes_in(Heard, Me) of
                none ->
                    case kylix_cluster_kubernetes:have_ended(Account, [Id | [I || {fresh, _, I} <- Heard]], maps:keys(Voters)) of
                        true ->
                            Group = binary:encode_hex(crypto:strong_rand_bytes(16), lowercase),
                            case kylix_cluster_kubernetes:replace(Account, Name, Record, #{group => Group, term => 0, voters => #{Id => Member.address}}) of
                                ok ->
                                    Voters =:= #{} orelse logger:warning("kylix_cluster: all of the members of the group ended, and what they had is lost"),
                                    logger:notice("kylix_cluster: a new group"),
                                    ok = gen_server:call(Owner, {begins, Group}, infinity);
                                {error, conflict} -> {wait, <<>>};
                                {error, Why} -> {wait, unicode:characters_to_binary(io_lib:format("the registry of the group: ~0tp", [Why]))}
                            end;
                        false -> timer:sleep(700), {wait, "the members of the group do not answer, and may be running"};
                        {error, Why} -> timer:sleep(700), {wait, unicode:characters_to_binary(io_lib:format("the pods of the group: ~0tp", [Why]))}
                    end;
                Other -> Other
            end;
        {error, Why} -> timer:sleep(700), {wait, unicode:characters_to_binary(io_lib:format("the registry of the group: ~0tp", [Why]))}
    end.

%% ------------------------------------------------------------------
%% A member without a leader for a long time
%% ------------------------------------------------------------------

%% The group works without this one, or there is another one that works. IsNew: nothing was ever committed here, so that it never was a group.
-spec is_out(settings(), kylix_cluster_link:identity(), kylix_consensus:id(), kylix_cluster:group(), IsNew :: boolean()) -> boolean().
is_out(#{kind := static, members := Members, member := Name}, Identity, Id, Group, IsNew) ->
    IsNew orelse works_without(heard_of(maps:values(maps:remove(Name, Members)), Identity, Id), Group);
is_out(#{kind := kubernetes, name := Name, account := Account}, Identity, Id, Group, _) ->
    case kylix_cluster_kubernetes:look(Account, Name) of
        {ok, #{group := Group, voters := Voters}} -> works_without(heard_of(maps:values(maps:remove(Id, Voters)), Identity, Id), Group);
        {ok, #{group := _}} -> true;
        {error, _} -> false
    end.

-spec works_without([heard()], kylix_cluster:group()) -> boolean().
works_without(Heard, Group) -> [1 || {member, G, Leader, IsKnown} <- Heard, Leader =/= none, G =/= Group orelse not IsKnown] =/= [].
