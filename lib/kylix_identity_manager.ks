%% Behaviour contract for Kylix Security Identity Managers (#199).
%%
%% Identity administration is explicitly separate from authentication and
%% resource authorization. Every mutation receives the caller's verified
%% `principal` so implementations can enforce administrative authorization
%% and prevent privilege escalation.
-module(kylix_identity_manager).

-export_type([user_record/0, group_record/0, list_options/0, page_result/0]).

-type user_record :: #{
    id := string,
    username := string,
    display_name => string,
    kind := kylix_security:principal_kind,
    enabled := boolean,
    groups := [string],
    roles := [string]
}.

-type group_record :: #{
    id := string,
    name := string,
    members := [string]
}.

-type list_options :: #{
    limit => pos_integer,
    offset => non_neg_integer,
    filter => string
}.

-type page_result :: #{
    items := [user_record | group_record],
    total := non_neg_integer,
    has_more := boolean
}.

-callback init(#{atom() => kylix_security:sec_val()}) ->
    {ok, kylix_security:sec_val()} | {error, atom()}.

-callback close(kylix_security:sec_val()) -> ok.

-callback capabilities(kylix_security:sec_val()) ->
    kylix_security:provider_capabilities().

-callback get_user(kylix_security:sec_val(), string()) ->
    {ok, user_record()} | {error, kylix_security:identity_error()}.

-callback list_users(kylix_security:sec_val(), list_options()) ->
    {ok, page_result()} | {error, kylix_security:identity_error()}.

-callback create_user(kylix_security:sec_val(), kylix_security:principal(), #{atom() => kylix_security:sec_val()}) ->
    {ok, user_record()} | {error, kylix_security:identity_error()}.

-callback disable_user(kylix_security:sec_val(), kylix_security:principal(), string()) ->
    ok | {error, kylix_security:identity_error()}.

-callback list_groups(kylix_security:sec_val(), list_options()) ->
    {ok, page_result()} | {error, kylix_security:identity_error()}.

-callback set_membership(kylix_security:sec_val(), kylix_security:principal(), string(), [string()]) ->
    ok | {error, kylix_security:identity_error()}.

-optional_callbacks([create_user/3, disable_user/3, set_membership/4]).
