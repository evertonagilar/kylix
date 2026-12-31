%% O que tem de continuar lá depois que o programa termina.
-module(estado_preferencias).
-export([theme/0, started/0]).

-enum theme { light, dark }.
-type preferences :: #{theme := theme, starts := non_neg_integer}.

-kv(preferences, string, preferences).

-spec theme() -> theme().
theme() ->
    case kylix_kv:get(preferences, "local") of
        {ok, #{theme := Theme}} -> Theme;
        {error, not_found} -> light
    end.

%% Quantas vezes o programa partiu
-spec started() -> {ok, pos_integer()} | {error, kylix_kv:kv_error}.
started() ->
    _ = kylix_kv:put(preferences, "local", #{theme => dark, starts => 0}, #{if_absent => true}),
    maybe
        {ok, #{starts := Starts}} ?= kylix_kv:update(preferences, "local", P -> P#{starts := P.starts + 1}),
        {ok, Starts}
    end.
