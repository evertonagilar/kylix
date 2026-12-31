%% The authenticator that the configuration chooses, among the ones that Kylix has (#198):
%%
%%     Config = kylix_config:load(loja),
%%     {ok, Authenticator} = kylix_auth:start(Config.security),
%%     kylix_flash:run(loja_web, #{authenticator => Authenticator}).
%%
%% It is not in kylix_security so that only who chooses by the configuration has the client of HTTP and TLS, and the driver of the
%% database, in the executable: a program that names its provider calls kylix_security:start_provider.
-module(kylix_auth).
-export([start/1, stop/1, accounts/1]).

-type section() :: #{binary() => kylix_security:sec_val()}.
-type fault() :: {atom(), binary()}.

%% The section security: of application.yaml. In authentication, "provider" says which one, and the rest are its options, as
%% "client-id". storage is where the local accounts are. The error has the name of the option that is wrong, and never what is in it.
-spec start(section()) -> {ok, kylix_security:provider_handle()} | {error, fault()}.
start(#{"authentication" := #{"provider" := Name} = Chosen} = Security) ->
    Given = maps:remove("provider", Chosen),
    Rest = maps:remove("authentication", Security),
    case Name of
        "oauth2" -> started(oauth2, kylix_oauth2, options(Given, "", kylix_oauth2:names()), left(Rest, []));
        "local" ->
            Storage = maps:get("storage", Rest, #{}),
            Where = is_map(Storage) ? options(Storage, "storage.", [driver, path]) : {error, {invalid_option, "storage"}},
            started(local, kylix_local_auth, both(options(Given, "", kylix_local_auth:names()), Where), left(maps:remove("storage", Rest), ["local"]));
        _ when is_binary(Name) -> {error, {unknown_provider, Name}};
        _ -> {error, {invalid_option, "provider"}}
    end;
start(_) -> {error, {missing_option, "authentication.provider"}}.

-spec stop(kylix_security:provider_handle()) -> ok.
stop(Authenticator) -> kylix_security:stop_provider(Authenticator).

%% To manage the accounts with kylix_local_auth. With another provider they are in the server of identity.
-spec accounts(kylix_security:provider_handle()) -> {ok, kylix_local_auth:accounts()} | {error, unsupported}.
accounts(#{module := kylix_local_auth, state := Accounts}) -> {ok, Accounts};
accounts(_) -> {error, unsupported}.

%% The rest of the section. What it asks for and is not there is an error, and not something that is passed over.
-spec left(section(), Managers :: [binary()]) -> ok | {error, fault()}.
left(Rest, Managers) ->
    Bad = [K || K := V <- maps:iterator(Rest, ordered), not is_met(K, V, Managers)],
    case Bad of
        [] -> ok;
        [K | _] when is_binary(K) -> {error, {K in ["identity-management", "authorization"] ? invalid_option : unknown_option, K}};
        _ -> {error, {unknown_option, "?"}}
    end.

-spec is_met(binary(), kylix_security:sec_val(), [binary()]) -> boolean().
is_met("authorization", #{"provider" := "policy"} = Section, _) -> map_size(Section) === 1;
is_met("identity-management", #{"provider" := Name} = Section, Managers) -> Name in Managers andalso map_size(Section) === 1;
is_met(_, _, _) -> false.

-spec options(section(), Prefix :: binary(), Names :: [atom()]) -> {ok, #{atom() => kylix_security:sec_val()}} | {error, fault()}.
options(Given, Prefix, Names) ->
    Known = #{binary:replace(atom_to_binary(N), "_", "-", [global]) => N || N <- Names},
    case [K || K := _ <- Given, not is_map_key(K, Known)] of
        [K | _] -> {error, {unknown_option, is_binary(K) ? <<Prefix/binary, K/binary>> : "?"}};
        [] -> {ok, #{map_get(K, Known) => V || K := V <- Given}}
    end.

-spec both({ok, map()} | {error, fault()}, {ok, map()} | {error, fault()}) -> {ok, map()} | {error, fault()}.
both({ok, A}, {ok, B}) -> {ok, maps:merge(A, B)};
both({ok, _}, Err) -> Err;
both(Err, _) -> Err.

-spec started(atom(), module(), {ok, map()} | {error, fault()}, ok | {error, fault()}) -> {ok, kylix_security:provider_handle()} | {error, fault()}.
started(Id, Module, {ok, Options}, ok) ->
    ok = kylix_security:register_provider(authenticator, Id, Module),
    case kylix_security:start_provider(authenticator, Id, Options) of
        {error, Why} when is_atom(Why) -> {error, {Why, atom_to_binary(Id)}};
        Other -> Other
    end;
started(_, _, {error, _} = Err, _) -> Err;
started(_, _, _, Err) -> Err.
