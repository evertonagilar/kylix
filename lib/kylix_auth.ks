%% The authenticator that the configuration chooses, among the ones that Kylix has (#198):
%%
%%     Config = kylix_config:load(loja),
%%     {ok, Authenticator} = kylix_auth:start(Config.security.authentication),
%%     kylix_flash:run(loja_web, #{authenticator => Authenticator}).
%%
%% It is not in kylix_security so that only who chooses by the configuration has the client of HTTP and TLS in the executable:
%% a program that names its provider calls kylix_security:start_provider.
-module(kylix_auth).
-export([start/1, stop/1]).

%% The section of application.yaml: "provider" says which one, and the rest are its options, as "client-id". The error has the
%% name of the option that is wrong, and never what is in it.
-spec start(#{string() => kylix_security:sec_val()}) -> {ok, kylix_security:provider_handle()} | {error, {atom(), string()}}.
start(#{"provider" := "oauth2"} = Section) -> started(oauth2, kylix_oauth2, kylix_oauth2:names(), Section);
start(#{"provider" := "local"} = Section) -> started(local, kylix_local_auth, kylix_local_auth:names(), Section);
start(#{"provider" := Name}) when is_binary(Name) -> {error, {unknown_provider, Name}};
start(_) -> {error, {missing_option, "provider"}}.

-spec stop(kylix_security:provider_handle()) -> ok.
stop(Authenticator) -> kylix_security:stop_provider(Authenticator).

-spec started(atom(), module(), [atom()], #{string() => kylix_security:sec_val()}) -> {ok, kylix_security:provider_handle()} | {error, {atom(), string()}}.
started(Id, Module, Names, Section) ->
    Known = #{binary:replace(atom_to_binary(N), "_", "-", [global]) => N || N <- Names},
    Given = maps:remove("provider", Section),
    case [K || K := _ <- Given, not is_map_key(K, Known)] of
        [K | _] -> {error, {unknown_option, is_binary(K) ? K : "?"}};
        [] ->
            ok = kylix_security:register_provider(authenticator, Id, Module),
            case kylix_security:start_provider(authenticator, Id, #{map_get(K, Known) => V || K := V <- Given}) of
                {error, Why} when is_atom(Why) -> {error, {Why, atom_to_binary(Id)}};
                Other -> Other
            end
    end.
