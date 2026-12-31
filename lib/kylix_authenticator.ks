%% Behaviour contract for Kylix Security Authenticators (#199).
%%
%% Implementations validate credentials (Bearer JWT, opaque token, local
%% session, ServiceAccount token, client certificate) and return a normalized
%% `kylix_security:principal()` with verified provenance.
-module(kylix_authenticator).

-callback init(#{atom() => kylix_security:sec_val()}) ->
    {ok, kylix_security:sec_val()} | {error, atom() | {atom(), binary()}}.

-callback close(kylix_security:sec_val()) -> ok.

-callback capabilities(kylix_security:sec_val()) ->
    kylix_security:provider_capabilities().

-callback authenticate(kylix_security:sec_val(), kylix_security:credential(), kylix_security:request_context()) ->
    kylix_security:authn_result().

%% Optional web interactive login/callback/logout callbacks (for OIDC / local web apps).
-callback login_url(kylix_security:sec_val(), kylix_security:request_context()) ->
    {ok, binary(), #{atom() => kylix_security:sec_val()}} | {error, atom()}.

-callback handle_callback(kylix_security:sec_val(), kylix_security:request_context()) ->
    kylix_security:authn_result().

-callback logout(kylix_security:sec_val(), kylix_security:request_context()) ->
    ok | {ok, binary()} | {error, atom()}.

-optional_callbacks([login_url/2, handle_callback/2, logout/2]).
