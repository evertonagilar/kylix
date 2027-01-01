%% The authenticator that the configuration chooses, among the ones that Kylix has (#198):
%%
%%     Config = kylix_config:load(loja),
%%     {ok, Authenticator} = kylix_auth:start(Config.security),
%%     kylix_flash:run(loja_web, #{authenticator => Authenticator}).
%%
%% It is not in kylix_security so that only who chooses by the configuration has the client of HTTP and TLS, and the driver of the
%% database, in the executable: a program that names its provider calls kylix_security:start_provider.
-module(kylix_auth).
-export([start/1, stop/1, accounts/1, manager/1]).

-type section() :: #{binary() => kylix_security:sec_val()}.
-type fault() :: {atom(), binary()}.

%% The section security: of application.yaml. In authentication, "provider" says which one, and the rest are its options, as
%% "client-id". storage is where the local accounts are. The error has the name of the option that is wrong, and never what is in it.
-spec start(section()) -> {ok, kylix_security:provider_handle()} | {error, fault()}.
start(#{"authentication" := #{"provider" := Name} = Chosen} = Security) ->
    case Name of
        "oauth2" -> started(oauth2, kylix_oauth2, maps:remove("provider", Chosen), [session], [], Security);
        "local" -> started(local, kylix_local_auth, maps:remove("provider", Chosen), [session, storage], ["local"], Security);
        _ when is_binary(Name) -> {error, {unknown_provider, Name}};
        _ -> {error, {invalid_option, "provider"}}
    end;
start(_) -> {error, {missing_option, "authentication.provider"}}.

%% The options of the provider are in the section authentication and in Sections, that it knows by name. In the other ones there is
%% only which provider they have.
-spec started(oauth2 | local, module(), section(), Sections :: [atom()], Managers :: [binary()], section()) -> {ok, kylix_security:provider_handle()} | {error, fault()}.
started(Id, Module, Chosen, Sections, Managers, Security) ->
    Names = [atom_to_binary(S) || S <- Sections],
    maybe
        ok ?= left(maps:without(["authentication" | Names], Security), Managers),
        {ok, Own} ?= options(Chosen, "", names(Id, authentication)),
        {ok, More} ?= sections(Sections, Id, Security, Own),
        ok = kylix_security:register_provider(authenticator, Id, Module),
        case kylix_security:start_provider(authenticator, Id, More) of
            {error, Why} when is_atom(Why) -> {error, {Why, atom_to_binary(Id)}};
            Other -> Other
        end
    end.

-spec sections([atom()], oauth2 | local, section(), map()) -> {ok, map()} | {error, fault()}.
sections([], _, _, Options) -> {ok, Options};
sections([Section | Rest], Id, Security, Options) ->
    Name = atom_to_binary(Section),
    case maps:get(Name, Security, #{}) of
        Given when is_map(Given) ->
            Store = Section === session ? kylix_session:names() : [],
            case options(Given, <<Name/binary, ".">>, names(Id, Section) ++ Store) of
                {ok, More} ->
                    %% Where the sessions are: its timeout is not the one of the server of identity.
                    Own = maps:without(Store, More),
                    Kept = maps:with(Store, More),
                    sections(Rest, Id, Security, maps:merge(Options, map_size(Kept) > 0 ? Own#{session_store => Kept} : Own));
                {error, _} = Err -> Err
            end;
        _ -> {error, {invalid_option, Name}}
    end.

%% Called by their names: it is how kylix build knows that the two providers, and what they use, go in the executable.
-spec names(oauth2 | local, authentication | session | storage) -> [atom()].
names(oauth2, Section) when Section !== storage -> kylix_oauth2:names(Section);
names(local, Section) -> kylix_local_auth:names(Section).

-spec stop(kylix_security:provider_handle()) -> ok.
stop(Authenticator) -> kylix_security:stop_provider(Authenticator).

%% To manage the accounts with kylix_local_auth. With another provider they are in the server of identity.
-spec accounts(kylix_security:provider_handle()) -> {ok, kylix_local_auth:accounts()} | {error, unsupported}.
accounts(#{module := kylix_local_auth, state := Accounts}) -> {ok, Accounts};
accounts(_) -> {error, unsupported}.

%% Who manages the users and the groups of the server of identity, by the section identity-management. It is of the same issuer that
%% authenticates, and its credential is another one, with only the rights that it needs. start/1 does not know this section for
%% oauth2, so that nobody asks for it and does not use it: take it out of what goes there.
-spec manager(section()) -> {ok, kylix_security:provider_handle()} | none | {error, fault()}.
manager(#{"identity-management" := #{"provider" := Name} = Given, "authentication" := #{"issuer" := Issuer} = Authentication}) when Name === "keycloak"; Name === "kauth_admin" ->
    %% By their names, as the providers of above
    {Provider, Module, Names} = case Name of "keycloak" -> {keycloak, kylix_keycloak, kylix_keycloak:names()}; "kauth_admin" -> {kauth_admin, kylix_kauth, kylix_kauth:names()} end,
    maybe
        {ok, Own} ?= options(maps:remove("provider", Given), "identity-management.", Names),
        Trust = case Authentication of #{"cacertfile" := File} -> #{cacertfile => File}; _ -> #{} end,
        ok = kylix_security:register_provider(identity_manager, Provider, Module),
        case kylix_security:start_provider(identity_manager, Provider, maps:merge(Trust, Own#{issuer => Issuer})) of
            {error, Why} when is_atom(Why) -> {error, {Why, "identity-management"}};
            {error, {What, Which}} -> {error, {What, <<"identity-management.", (binary:replace(Which, "_", "-", [global]))/binary>>}};
            Started -> Started
        end
    end;
manager(#{"identity-management" := #{"provider" := "none"} = Given}) when map_size(Given) === 1 -> none;
manager(#{"identity-management" := #{"provider" := Name}}) when is_binary(Name), Name =/= "none" -> {error, {unknown_provider, Name}};
manager(#{"identity-management" := _}) -> {error, {invalid_option, "identity-management"}};
manager(_) -> none.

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
        [] -> {ok, #{map_get(K, Known) => value(map_get(K, Known), V) || K := V <- Given}}
    end.

%% What comes from the environment, as "${SESSION_TIME:1800}", is a text. A time of a session may have its unit, as 30m.
-spec value(atom(), kylix_security:sec_val()) -> kylix_security:sec_val().
value(Name, V) when is_binary(V), Name === idle_timeout orelse Name === absolute_timeout ->
    case kylix_duration:from_binary(V) of {ok, Seconds} -> Seconds; {error, _} -> V end;
value(Name, V) when is_binary(V) ->
    IsNumber = Name in [clock_skew, timeout, refresh, max_age, max_entries, wait, introspection_cache, kdf_iterations, kdf_workers, kdf_queue, password_min],
    IsNumber andalso re:run(V, "^[0-9]{1,12}$", [{capture, none}, dollar_endonly]) === match ? binary_to_integer(V) : V;
value(_, V) -> V.
