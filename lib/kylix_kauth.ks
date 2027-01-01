%% The users and the groups of KAuth, by its API of administration (kauth#5): the identity manager `kauth_admin`.
%%
%%     {ok, Manager} = kylix_auth:manager(Config.security),
%%     {ok, Ana} = kylix_kauth:create_user(Manager.state, Caller, #{username => "ana"}).
%%
%% It manages, and is not another way to come in: who authenticates is kylix_oauth2, with the same issuer. The credential is a client
%% of KAuth for kauth-admin, with only the scopes that it needs, and what the program may do is what these scopes say. KAuth only
%% knows this client, and not who asked: the program verifies that, and writes it down.
-module(kylix_kauth).
-behaviour(kylix_identity_manager).
-export([names/0, init/1, close/1, capabilities/1, status/1, get_user/2, list_users/2, create_user/3, disable_user/3, list_groups/2, set_membership/4]).
-export_type([state/0]).

-type json() :: kylix_jwt:json().
-type fault() :: kylix_security:identity_error().
%% base: the address of the API of administration
-type state() :: #{
    issuer := kylix_issuer:issuer(),
    base := binary(),
    credential := {Id :: binary(), Secret :: binary()}
}.

-define(NAMES, [client_id, client_secret, cacertfile, timeout]).
-define(TOKEN, "kylix_kauth").
-define(ASKED, [{"resource", "kauth-admin"}]).

-spec names() -> [atom()].
names() -> ?NAMES.

%% A KAuth that does not answer now may answer later. One that refuses the credential is a wrong configuration.
-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, state()} | {error, {atom(), binary()}}.
init(#{issuer := Issuer} = Given) when is_binary(Issuer) ->
    Text = fun(Name) -> case Given of #{Name := T} when is_binary(T), T =/= "" -> {ok, T}; #{Name := _} -> {error, {invalid_option, atom_to_binary(Name)}}; _ -> {error, {missing_option, atom_to_binary(Name)}} end end,
    Timeout = maps:get(timeout, Given, 5000),
    maybe
        [] ?= maps:keys(maps:without([issuer | ?NAMES], Given)),
        {ok, Id} ?= Text(client_id),
        {ok, Secret} ?= Text(client_secret),
        true ?= (is_integer(Timeout) andalso Timeout > 0) orelse {error, {invalid_option, "timeout"}},
        true ?= is_binary(maps:get(cacertfile, Given, "")) orelse {error, {invalid_option, "cacertfile"}},
        {ok, Server} ?= kylix_issuer:start_link((maps:with([cacertfile, timeout], Given))#{issuer => Issuer, with_keys => false}),
        State = #{issuer => Server, base => <<Issuer/binary, "/admin/v1">>, credential => {Id, Secret}},
        case status(State) of
            {error, forbidden} -> ok = close(State), {error, {invalid_option, "client_secret"}};
            _ -> {ok, State}
        end
    else
        [Unknown | _] -> {error, {unknown_option, atom_to_binary(Unknown)}};
        {error, Why} when is_atom(Why) -> {error, {Why, "issuer"}};
        {error, _} = Error -> Error
    end;
init(_) -> {error, {missing_option, "issuer"}}.

-spec close(state()) -> ok.
close(#{issuer := Server}) -> kylix_issuer:stop(Server).

%% By the scopes of the client. Without an answer of KAuth, nothing may be done.
-spec capabilities(state()) -> kylix_security:provider_capabilities().
capabilities(State) ->
    Scopes = case token(State) of {ok, #{"scope" := Text}} when is_binary(Text) -> binary:split(Text, " ", [global]); _ -> [] end,
    #{read_users => "users.read" in Scopes, write_users => "users.write" in Scopes, read_groups => "groups.read" in Scopes, write_groups => "groups.write" in Scopes}.

-spec status(state()) -> ok | {error, fault()}.
status(State) -> case token(State) of {ok, _} -> ok; Error -> Error end.

%% --- Users ---

%% By the id, that is the sub of the tokens.
-spec get_user(state(), Id :: binary()) -> {ok, kylix_identity_manager:user_record()} | {error, fault()}.
get_user(State, Id) ->
    maybe
        {ok, Path} ?= path(Id),
        {ok, User} ?= asked(State, get, Path, none),
        recorded(User)
    end.

-spec list_users(state(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, fault()}.
list_users(State, Options) ->
    Wanted = case Options of #{name := Name} -> [{"name", Name}]; #{filter := Part} -> [{"q", Part}]; _ -> [] end,
    Page = [{"limit", integer_to_binary(maps:get(limit, Options, 50))}, {"offset", integer_to_binary(maps:get(offset, Options, 0))}],
    case asked(State, get, ~f"/users?{{iolist_to_binary(uri_string:compose_query(Wanted ++ Page))}}", none) of
        {ok, #{"users" := Found, "total" := Total, "has_more" := More}} when is_list(Found), is_integer(Total) ->
            {ok, #{items => [R || U <- Found, {ok, R} <- [recorded(U)]], total => Total, has_more => More === true}};
        {ok, _} -> {error, unavailable};
        Error -> Error
    end.

%% No password passes here: the invitation is the address where the person chooses one. It comes only now, and is good once.
-spec create_user(state(), Caller :: kylix_security:principal(), #{atom() => kylix_security:sec_val()}) -> {ok, kylix_identity_manager:user_record()} | {error, fault()}.
create_user(State, _, #{username := Name} = Given) ->
    %% KAuth has no e-mail: who sends one has to know that it is not kept.
    Right = Name =/= "" andalso lists:all(fun({K, V}) -> K in [username, first_name, last_name] andalso is_binary(V) andalso byte_size(V) < 256 end, maps:to_list(Given)),
    Shown = iolist_to_binary(lists:join(" ", [T || K <- [first_name, last_name], #{K := T} <- [Given], T =/= ""])),
    maybe
        true ?= Right orelse {error, invalid_argument},
        {ok, #{"invitation" := Invitation} = User} ?= asked(State, post, "/users", maps:merge(#{"username" => Name}, Shown === "" ? #{} : #{"display_name" => Shown})),
        {ok, Record} ?= recorded(User),
        true ?= is_binary(Invitation),
        {ok, Record#{invitation => Invitation}}
    else
        {error, conflict} -> {error, already_exists};
        {error, _} = Error -> Error;
        _ -> {error, unavailable}
    end;
create_user(_, _, _) -> {error, invalid_argument}.

%% Its sessions and grants end too. It may be asked for again. A token that KAuth gave before is good until it expires, for who
%% verifies only its signature.
-spec disable_user(state(), Caller :: kylix_security:principal(), Id :: binary()) -> ok | {error, fault()}.
disable_user(State, _, Id) -> changed(State, patch, Id, "", #{"enabled" => false}).

%% All the groups of the user: the ones that are not here, it leaves.
-spec set_membership(state(), Caller :: kylix_security:principal(), Id :: binary(), Groups :: [binary()]) -> ok | {error, fault()}.
set_membership(State, _, Id, Groups) -> changed(State, put, Id, "/groups", #{"groups" => Groups}).

-spec changed(state(), patch | put, binary(), binary(), #{binary() => json()}) -> ok | {error, fault()}.
changed(State, Method, Id, What, Change) ->
    maybe
        {ok, Path} ?= path(Id),
        {ok, _} ?= asked(State, Method, <<Path/binary, What/binary>>, Change),
        ok
    end.

%% An id never becomes another address.
-spec path(binary()) -> {ok, binary()} | {error, not_found}.
path(Id) -> re:run(Id, "^[A-Za-z0-9_-]{1,255}$", [{capture, none}, dollar_endonly]) === match ? {ok, <<"/users/", Id/binary>>} : {error, not_found}.

-spec recorded(json()) -> {ok, kylix_identity_manager:user_record()} | {error, unavailable}.
recorded(#{"id" := Id, "username" := Name, "display_name" := Shown, "enabled" := Enabled, "groups" := Groups}) when is_binary(Id), is_binary(Name), is_binary(Shown), is_list(Groups) ->
    {ok, #{id => Id, username => Name, display_name => Shown, kind => user, enabled => Enabled === true, groups => [G || G <- Groups, is_binary(G)]}};
recorded(_) -> {error, unavailable}.

%% --- Groups ---

%% A group of KAuth is its name.
-spec list_groups(state(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, fault()}.
list_groups(State, Options) ->
    case asked(State, get, "/groups", none) of
        {ok, #{"groups" := Found}} when is_list(Found) ->
            Is = fun(Name) -> case Options of #{name := Whole} -> Name === Whole; #{filter := Part} -> string:find(string:casefold(Name), string:casefold(Part)) =/= nomatch; _ -> true end end,
            All = [#{id => N, name => N} || #{"name" := N} <- Found, is_binary(N), Is(N)],
            Rest = lists:nthtail(min(maps:get(offset, Options, 0), length(All)), All),
            Limit = maps:get(limit, Options, 50),
            {ok, #{items => lists:sublist(Rest, Limit), total => length(All), has_more => length(Rest) > Limit}};
        {ok, _} -> {error, unavailable};
        Error -> Error
    end.

%% --- The API ---

-spec asked(state(), get | post | put | patch, binary(), json() | none) -> {ok, json()} | {error, fault()}.
asked(#{issuer := Server, base := Base} = State, Method, Path, Body) ->
    maybe
        {ok, #{"access_token" := Token}} ?= token(State),
        {ok, Status, Answer} ?= kylix_issuer:ask(Server, Method, ~f"{{Base}}{{Path}}", Token, Body),
        case Status of
            _ when Status >= 200, Status < 300 -> {ok, Answer};
            400 -> {error, invalid_argument};
            %% The token of before a change of the client is not used again.
            _ when Status === 401; Status === 403 -> ok = kylix_issuer:forget(Server, ?TOKEN), {error, Status === 403 ? forbidden : unavailable};
            404 -> {error, not_found};
            _ when Status === 409; Status === 412 -> {error, conflict};
            _ -> {error, unavailable}
        end
    else
        {error, forbidden} -> {error, forbidden};
        {error, _} -> {error, unavailable}
    end.

-spec token(state()) -> {ok, kylix_issuer:metadata()} | {error, unavailable | forbidden}.
token(#{issuer := Server, credential := Credential}) -> kylix_issuer:program_token(Server, ?TOKEN, Credential, ?ASKED).
