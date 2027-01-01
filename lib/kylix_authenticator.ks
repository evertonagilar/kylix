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
    kylix_security:authn_result() | {ok, kylix_security:principal(), kylix_session:bound()}.

-export_type([login/0]).

%% The token goes in the cookie, and comes back as the credential of kind session.
-type login() :: #{token := binary(), principal := kylix_security:principal(), expires_at := integer()}.

%% The login in a browser, for kylix_login: none when it is not configured.
-callback web(kylix_security:sec_val()) -> kylix_login:web() | none.

%% form: the name and the password are given here.
-callback login(kylix_security:sec_val(), Username :: binary(), Password :: binary(), kylix_security:request_context()) ->
    {ok, login()} | {error, kylix_security:authn_error()}.

%% redirect: the address of the server, and what the browser keeps, that only the provider reads, until it comes back.
-callback login_url(kylix_security:sec_val(), Next :: binary()) ->
    {ok, Url :: binary(), Sealed :: binary()} | {error, unavailable}.

-callback handle_callback(kylix_security:sec_val(), Query :: #{binary() => binary()}, Sealed :: binary() | undefined) ->
    {ok, login(), Next :: binary()} | {error, unavailable | invalid_callback | denied | forbidden}.

%% Ends the session. With an address, the browser goes on to it, to leave the server too; the second one is for JavaScript.
-callback logout(kylix_security:sec_val(), Token :: binary()) ->
    ok | {ok, Url :: binary(), WithoutHint :: binary()} | {error, unavailable}.

%% The access token of a session, if it is for this audience: kylix_flash:delegated/1.
-callback delegated(kylix_security:sec_val(), Token :: binary(), Audience :: binary()) -> {ok, binary()} | {error, kylix_login:undelegated()}.

-optional_callbacks([web/1, login/4, login_url/2, handle_callback/3, logout/2, delegated/3]).
