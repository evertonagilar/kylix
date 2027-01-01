%% The users and the groups of a realm of Keycloak, by its API of administration (kaptain#36): the identity manager `keycloak`.
%%
%%     {ok, Realm} = kylix_auth:manager(Config.security),
%%     {ok, Ana} = kylix_keycloak:create_user(Realm.state, Caller, #{username => "ana"}).
%%
%% The credential is a client of the same realm, with a service account that has only the roles of realm-management that it needs:
%% view-users and query-groups to read, manage-users to create and to disable. What the program may do is read from the token that
%% the realm gives to it. Keycloak only knows this client, and not who asked: the program verifies that, and writes it down.
%%
%% No password passes here. Who is created gets one by the ways of Keycloak.
-module(kylix_keycloak).
-behaviour(kylix_identity_manager).
-export([names/0, init/1, close/1, capabilities/1, status/1, get_user/2, list_users/2, create_user/3, disable_user/3, list_groups/2]).
-export_type([state/0]).

-type json() :: kylix_jwt:json().
-type fault() :: kylix_security:identity_error().
%% base: the address of the realm in the API of administration
-type state() :: #{
    issuer := kylix_issuer:issuer(),
    base := binary(),
    credential := {Id :: binary(), Secret :: binary()},
    groups := path | name
}.

-define(NAMES, [client_id, client_secret, group_names, cacertfile, timeout]).
-define(TOKEN, "kylix_keycloak").

%% group_names: what the tokens of the realm have in the claim of the groups, "path" as /company/shop, or only the "name".
-spec names() -> [atom()].
names() -> ?NAMES.

%% A realm that does not answer now may answer later. One that refuses the credential is a wrong configuration.
-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, state()} | {error, {atom(), binary()}}.
init(#{issuer := Issuer} = Given) when is_binary(Issuer) ->
    Text = fun(Name) -> case Given of #{Name := T} when is_binary(T), T =/= "" -> {ok, T}; #{Name := _} -> {error, {invalid_option, atom_to_binary(Name)}}; _ -> {error, {missing_option, atom_to_binary(Name)}} end end,
    maybe
        [] ?= maps:keys(maps:without([issuer | ?NAMES], Given)),
        {ok, Id} ?= Text(client_id),
        {ok, Secret} ?= Text(client_secret),
        {ok, Groups} ?= case maps:get(group_names, Given, "path") of "path" -> {ok, path}; "name" -> {ok, name}; _ -> {error, {invalid_option, "group_names"}} end,
        true ?= is_time(maps:get(timeout, Given, 5000)) orelse {error, {invalid_option, "timeout"}},
        true ?= is_binary(maps:get(cacertfile, Given, "")) orelse {error, {invalid_option, "cacertfile"}},
        {ok, Base} ?= base(Issuer),
        {ok, Server} ?= kylix_issuer:start_link((maps:with([cacertfile, timeout], Given))#{issuer => Issuer, with_keys => false}),
        State = #{issuer => Server, base => Base, credential => {Id, Secret}, groups => Groups},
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

-spec is_time(kylix_security:sec_val()) -> boolean().
is_time(T) -> is_integer(T) andalso T > 0.

%% https://host/realms/shop is managed at https://host/admin/realms/shop: never another realm.
-spec base(binary()) -> {ok, binary()} | {error, {atom(), binary()}}.
base(Issuer) ->
    case re:run(Issuer, "^(https?://.+)/realms/([^/?#]+)$", [{capture, all_but_first, binary}, dollar_endonly]) of
        {match, [Host, Realm]} -> {ok, ~f"{{Host}}/admin/realms/{{Realm}}"};
        nomatch -> {error, {invalid_option, "issuer"}}
    end.

-spec close(state()) -> ok.
close(#{issuer := Server}) -> kylix_issuer:stop(Server).

%% By the roles that the client has now. Without an answer of the realm, nothing may be done.
-spec capabilities(state()) -> kylix_security:provider_capabilities().
capabilities(State) ->
    Roles = case token(State) of {ok, _, Given} -> Given; _ -> [] end,
    Has = fun(Some) -> lists:any(R -> R in Roles, ["realm-admin" | Some]) end,
    #{read_users => Has(["view-users", "manage-users"]), write_users => Has(["manage-users"]),
      read_groups => Has(["query-groups", "view-users", "manage-users"]), write_groups => false}.

-spec status(state()) -> ok | {error, fault()}.
status(State) -> case token(State) of {ok, _, _} -> ok; Error -> Error end.

%% --- Users ---

%% By the id, that is the sub of the tokens.
-spec get_user(state(), Id :: binary()) -> {ok, kylix_identity_manager:user_record()} | {error, fault()}.
get_user(#{groups := Groups} = State, Id) ->
    maybe
        {ok, User} ?= raw_user(State, Id),
        {ok, #{} = Record} ?= record(User),
        {ok, Of} ?= asked(State, get, ~f"/users/{{Id}}/groups?max=1000", none),
        {ok, Record#{groups => [Name || G <- listed(Of), Name <- [group_name(Groups, G)], is_binary(Name)]}}
    end.

-spec raw_user(state(), binary()) -> {ok, json()} | {error, fault()}.
raw_user(State, Id) ->
    re:run(Id, "^[A-Za-z0-9:_-]{1,255}$", [{capture, none}, dollar_endonly]) === match ? asked(State, get, ~f"/users/{{Id}}", none) : {error, not_found}.

-spec list_users(state(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, fault()}.
list_users(State, Options) ->
    Wanted = case Options of
        #{name := Name} -> [{"username", Name}, {"exact", "true"}];
        #{filter := Part} -> [{"search", Part}];
        _ -> []
    end,
    case page(State, "/users", Wanted, Options) of
        {ok, Found, More} -> {ok, #{items => [R || U <- Found, {ok, R} <- [record(U)]], has_more => More}};
        Error -> Error
    end.

%% Only a name, and no password: who is created has to choose one when it comes in for the first time.
-spec create_user(state(), Caller :: kylix_security:principal(), #{atom() => kylix_security:sec_val()}) -> {ok, kylix_identity_manager:user_record()} | {error, fault()}.
create_user(State, _, #{username := Name} = Given) ->
    Known = #{username => "username", email => "email", first_name => "firstName", last_name => "lastName"},
    Right = Name =/= "" andalso lists:all(fun({K, V}) -> is_map_key(K, Known) andalso is_binary(V) andalso byte_size(V) < 256 end, maps:to_list(Given)),
    maybe
        true ?= Right orelse {error, invalid_argument},
        Body = #{map_get(K, Known) => V || K := V <- Given},
        {ok, _} ?= asked(State, post, "/users", Body#{"enabled" => true, "requiredActions" => ["UPDATE_PASSWORD"]}),
        {ok, #{items := [User]}} ?= list_users(State, #{name => Name}),
        {ok, User}
    else
        {ok, _} -> {error, unavailable};
        {error, conflict} -> {error, already_exists};
        {error, _} = Error -> Error
    end;
create_user(_, _, _) -> {error, invalid_argument}.

%% The sessions end too. It may be asked for again, if the realm stopped answering in the middle. A token that it gave before is
%% good until it expires, for who verifies only its signature.
-spec disable_user(state(), Caller :: kylix_security:principal(), Id :: binary()) -> ok | {error, fault()}.
disable_user(State, _, Id) ->
    maybe
        {ok, #{} = User} ?= raw_user(State, Id),
        %% All of it goes back: what is not there, Keycloak erases.
        {ok, _} ?= asked(State, put, ~f"/users/{{Id}}", User#{"enabled" => false}),
        {ok, _} ?= asked(State, post, ~f"/users/{{Id}}/logout", #{}),
        ok
    else
        {ok, _} -> {error, unavailable};
        {error, _} = Error -> Error
    end.

-spec record(json()) -> {ok, kylix_identity_manager:user_record()} | error.
record(#{"id" := Id, "username" := Name} = User) when is_binary(Id), is_binary(Name) ->
    Shown = iolist_to_binary(lists:join(" ", [T || K <- ["firstName", "lastName"], #{K := T} <- [User], is_binary(T), T =/= ""])),
    {ok, #{id => Id, username => Name, display_name => (Shown === "" ? Name : Shown), kind => user, enabled => maps:get("enabled", User, false) === true}};
record(_) -> error.

%% --- Groups ---

%% The ones of the first level. With a name, or a part of one, the ones that are inside of others too.
-spec list_groups(state(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, fault()}.
list_groups(#{groups := Groups} = State, Options) ->
    Wanted = case Options of
        #{name := Name} -> [{"search", lists:last(binary:split(Name, "/", [global]))}, {"exact", "true"}];
        #{filter := Part} -> [{"search", Part}];
        _ -> []
    end,
    case page(State, "/groups", Wanted, Options) of
        {ok, Found, More} ->
            All = [#{id => Id, name => Called} || #{"id" := Id} = G <- with_inner(Found), is_binary(Id), Called <- [group_name(Groups, G)], is_binary(Called)],
            Items = case Options of
                #{name := Whole} -> [G || #{name := N} = G <- All, N === Whole];
                %% A group is there also because of what is inside of it.
                #{filter := Some} -> [G || #{name := N} = G <- All, string:find(string:casefold(N), string:casefold(Some)) =/= nomatch];
                _ -> All
            end,
            {ok, #{items => Items, has_more => More}};
        Error -> Error
    end.

-spec with_inner([json()]) -> [json()].
with_inner(Groups) -> lists:append([[G | with_inner(listed(maps:get("subGroups", G, [])))] || #{} = G <- Groups]).

-spec group_name(path | name, json()) -> binary() | none.
group_name(path, #{"path" := Path}) when is_binary(Path) -> Path;
group_name(name, #{"name" := Name}) when is_binary(Name) -> Name;
group_name(_, _) -> none.

%% --- The API ---

%% One more than what was asked for, to know if there are others.
-spec page(state(), binary(), [{binary(), binary()}], kylix_identity_manager:list_options()) -> {ok, [json()], More :: boolean()} | {error, fault()}.
page(State, Path, Wanted, Options) ->
    Limit = maps:get(limit, Options, 50),
    Query = Wanted ++ [{"first", integer_to_binary(maps:get(offset, Options, 0))}, {"max", integer_to_binary(Limit + 1)}],
    case asked(State, get, ~f"{{Path}}?{{iolist_to_binary(uri_string:compose_query(Query))}}", none) of
        {ok, Found} -> {ok, lists:sublist(listed(Found), Limit), length(listed(Found)) > Limit};
        Error -> Error
    end.

-spec listed(json()) -> [json()].
listed(L) when is_list(L) -> L;
listed(_) -> [].

-spec asked(state(), get | post | put, binary(), json() | none) -> {ok, json()} | {error, fault()}.
asked(#{issuer := Server, base := Base} = State, Method, Path, Body) ->
    maybe
        {ok, Token, _} ?= token(State),
        {ok, Status, Answer} ?= kylix_issuer:ask(Server, Method, ~f"{{Base}}{{Path}}", Token, Body),
        case Status of
            _ when Status >= 200, Status < 300 -> {ok, Answer};
            400 -> {error, invalid_argument};
            %% The token of before a change of the client is not used again.
            _ when Status === 401; Status === 403 -> ok = kylix_issuer:keep(Server, ?TOKEN, #{}, 0), {error, Status === 403 ? forbidden : unavailable};
            404 -> {error, not_found};
            409 -> {error, conflict};
            _ -> {error, unavailable}
        end
    else
        {error, forbidden} -> {error, forbidden};
        {error, _} -> {error, unavailable}
    end.

%% The one that there is, or another, and the roles that it has of the administration. It came from the realm itself, by TLS, and
%% it is the realm that verifies it: here it is only read.
-spec token(state()) -> {ok, binary(), Roles :: [json()]} | {error, unavailable | forbidden}.
token(#{issuer := Server, credential := {Id, Secret}}) ->
    case kylix_issuer:recall(Server, ?TOKEN) of
        {ok, #{"token" := Token, "roles" := Roles}} when is_binary(Token), is_list(Roles) -> {ok, Token, Roles};
        _ ->
            Basic = base64:encode(<<(uri_string:quote(Id))/binary, ":", (uri_string:quote(Secret))/binary>>),
            maybe
                {ok, Url} ?= kylix_issuer:endpoint(Server, "token_endpoint"),
                {ok, 200, #{"access_token" := Token} = Answer} ?= kylix_issuer:post(Server, Url, [{"grant_type", "client_credentials"}], [{"authorization", <<"Basic ", Basic/binary>>}]),
                true ?= is_binary(Token),
                {ok, #{claims := Claims}} ?= kylix_jwt:decode(Token),
                Roles = case Claims of #{"resource_access" := #{"realm-management" := #{"roles" := L}}} when is_list(L) -> L; _ -> [] end,
                Seconds = case Answer of #{"expires_in" := N} when is_integer(N) -> N; _ -> 0 end,
                ok = kylix_issuer:keep(Server, ?TOKEN, #{"token" => Token, "roles" => Roles}, erlang:monotonic_time(second) + Seconds - 10),
                {ok, Token, Roles}
            else
                {ok, Status, _} when Status === 400; Status === 401 -> {error, forbidden};
                _ -> {error, unavailable}
            end
    end.
