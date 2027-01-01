%% The registry of a group whose members are pods (#254): the ConfigMap kylix-cluster-NAME, in the namespace of the pod. The API server
%% lets only one of two writers in, by the resourceVersion, and that is what says who begins the group.
%%
%% It has the voters and the term of the leader that wrote it. A leader of before does not write over what a later one wrote.
%%
%% The account of the pod needs: get, create and update of configmaps, and get of pods.
-module(kylix_cluster_kubernetes).
-export([namespace/1, look/2, replace/4, record/3, have_ended/3]).
-export_type([registry/0]).

-type account() :: binary().
%% version: the one of the ConfigMap, or none when it is not there.
-type registry() :: #{group := binary(), term := non_neg_integer(), voters := #{kylix_consensus:id() => kylix_cluster_link:address()}, version => binary() | none}.
-type why() :: conflict | binary().

-define(MS, 5000).

-spec namespace(account()) -> binary().
namespace(Account) -> case file:read_file(<<Account/binary, "/namespace">>) of {ok, Text} -> string:trim(Text); {error, _} -> "default" end.

%% Without a ConfigMap, a record without voters
-spec look(account(), Name :: binary()) -> {ok, registry()} | {error, why()}.
look(Account, Name) ->
    case asked(get, Account, path(Account, "configmaps", <<"kylix-cluster-", Name/binary>>), none) of
        {ok, 200, #{"metadata"."resourceVersion" := Version} = Map} ->
            Data = Map?."data" ?? #{},
            try #{group => maps:get("group", Data, ""), term => binary_to_integer(maps:get("term", Data, "0")), version => Version,
                    voters => #{Id => Address || Id := Address <- json:decode(maps:get("voters", Data, "{}")), is_binary(Address)}} of
                Record -> {ok, Record}
            catch error:_ -> {error, "the ConfigMap is not of a group"}
            end;
        {ok, 404, _} -> {ok, #{group => "", term => 0, voters => #{}, version => none}};
        Other -> failed(Other)
    end.

%% Only if nobody wrote it since Before was read.
-spec replace(account(), Name :: binary(), Before :: registry(), registry()) -> ok | {error, why()}.
replace(Account, Name, #{version := Version}, #{group := Group, term := Term, voters := Voters}) ->
    Full = <<"kylix-cluster-", Name/binary>>,
    Body = #{"apiVersion" => "v1", "kind" => "ConfigMap",
        "metadata" => maps:merge(#{"name" => Full, "namespace" => namespace(Account), "labels" => #{"app.kubernetes.io/managed-by" => "kylix"}}, Version =:= none ? #{} : #{"resourceVersion" => Version}),
        "data" => #{"group" => Group, "term" => integer_to_binary(Term), "voters" => iolist_to_binary(json:encode(Voters))}},
    case Version =:= none ? asked(post, Account, path(Account, "configmaps", none), Body) : asked(put, Account, path(Account, "configmaps", Full), Body) of
        {ok, Code, _} when Code =:= 200; Code =:= 201 -> ok;
        {ok, 409, _} -> {error, conflict};
        Other -> failed(Other)
    end.

%% By the leader of the group
-spec record(account(), Name :: binary(), registry()) -> ok | {error, why()}.
record(Account, Name, Record) -> record(Account, Name, Record, 3).

-spec record(account(), binary(), registry(), non_neg_integer()) -> ok | {error, why()}.
record(Account, Name, #{group := Group, term := Term, voters := Voters} = Record, Times) ->
    case look(Account, Name) of
        {ok, #{group := Group, term := Term, voters := Voters}} -> ok;
        {ok, #{group := Group, term := Before} = Found} when Before =< Term ->
            case replace(Account, Name, Found, Record) of
                {error, conflict} when Times > 0 -> record(Account, Name, Record, Times - 1);
                Done -> Done
            end;
        {ok, _} -> {error, "it is of a later leader, or of another group"};
        {error, Why} -> {error, Why}
    end.

%% Whether none of these members runs any more. An id is POD/UID/START: Kubernetes does not have two pods with one name at the same time.
%% When a node does not answer, its pods are still there for the API server, and may be running: only who takes them away by force
%% says that they are not.
%%
%% Running: the ones that answered, and this one. A container that started again is in the same pod, and the one before ended.
-spec have_ended(account(), Running :: [kylix_consensus:id()], [kylix_consensus:id()]) -> boolean() | {error, why()}.
have_ended(_, _, []) -> true;
have_ended(Account, Running, [Id | T]) ->
    [Pod, Uid, _] = string:split(Id, "/", all),
    Ended = case [1 || Other <- Running, [P, U, _] <- [string:split(Other, "/", all)], P =:= Pod, U =:= Uid, Other =/= Id] of
        [_ | _] -> true;
        [] ->
            case asked(get, Account, path(Account, "pods", Pod), none) of
                {ok, 404, _} -> true;
                {ok, 200, #{"metadata"."uid" := Uid} = Found} -> (Found?."status"?."phase" ?? "") in ["Succeeded", "Failed"];
                {ok, 200, _} -> true;
                Other -> failed(Other)
            end
    end,
    Ended =:= true ? have_ended(Account, Running, T) : Ended.

-spec path(account(), Kind :: binary(), Name :: binary() | none) -> binary().
path(Account, Kind, Name) ->
    Of = <<"/api/v1/namespaces/", (namespace(Account))/binary, "/", Kind/binary>>,
    Name =:= none ? Of : <<Of/binary, "/", Name/binary>>.

-spec failed({ok, integer(), map()} | {error, binary()}) -> {error, binary()}.
failed({ok, Code, Body}) ->
    Message = Body?."message" ?? "",
    {error, ~f"the API server answered {{Code}}: {{Message}}"};
failed({error, Why}) -> {error, Why}.

%% The token changes while the pod runs: it is read each time.
%% inets runs since before the group, and until after it: nothing starts while the program ends, and the last one of the group still says it.
-spec asked(get | post | put, account(), binary(), map() | none) -> {ok, integer(), map()} | {error, binary()}.
asked(Method, Account, Path, Body) ->
    maybe
        Host = os:getenv(~s"KUBERNETES_SERVICE_HOST", ~s""),
        true ?= Host =/= ~s"" orelse {error, "KUBERNETES_SERVICE_HOST: this program is not in a pod"},
        {ok, Token} ?= read_account(Account, "token"),
        Address = lists:member($:, Host) ? [$[, Host, $]] : Host,
        Url = unicode:characters_to_list(["https://", Address, ":", os:getenv(~s"KUBERNETES_SERVICE_PORT", ~s"443"), Path]),
        Headers = [{~s"authorization", binary_to_list(<<"Bearer ", (string:trim(Token))/binary>>)}, {~s"accept", ~s"application/json"}],
        Ca = binary_to_list(<<Account/binary, "/ca.crt">>),
        Tls = [{verify, verify_peer}, {cacertfile, Ca}, {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
        Request = Body =:= none ? {Url, Headers} : {Url, Headers, ~s"application/json", iolist_to_binary(json:encode(Body))},
        case httpc:request(Method, Request, [{timeout, ?MS}, {connect_timeout, ?MS}, {autoredirect, false}, {ssl, Tls}], [{body_format, binary}]) of
            {ok, {{_, Code, _}, _, Text}} -> {ok, Code, try json:decode(Text) of #{} = Map -> Map; _ -> #{} catch error:_ -> #{} end};
            {error, _} -> {error, "the API server does not answer"}
        end
    end.

-spec read_account(account(), binary()) -> {ok, binary()} | {error, binary()}.
read_account(Account, Name) ->
    case file:read_file(<<Account/binary, "/", Name/binary>>) of {ok, Text} -> {ok, Text}; {error, Why} -> {error, ~f"{{Account}}/{{Name}}: {{file:format_error(Why)}}"} end.
