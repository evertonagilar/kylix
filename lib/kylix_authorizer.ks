%% Behaviour contract for Kylix Security Authorizers (#199).
%%
%% Pure authorizers may implement `authorize/1` directly (e.g. `kaptain_rbac`).
%% Stateful authorizers implement `init/1`, `close/1`, and `authorize/2`.
-module(kylix_authorizer).

-callback init(#{atom() => kylix_security:sec_val()}) ->
    {ok, kylix_security:sec_val()} | {error, atom()}.

-callback close(kylix_security:sec_val()) -> ok.

-callback authorize(kylix_security:authorization_context()) ->
    kylix_security:decision().

-callback authorize(kylix_security:sec_val(), kylix_security:authorization_context()) ->
    kylix_security:decision().

-optional_callbacks([init/1, close/1, authorize/1, authorize/2]).
