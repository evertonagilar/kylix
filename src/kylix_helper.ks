%% Helpers: modules with -helper(Module), that replace and add functions of another one.
%% Loading one changes nothing until load/1, or KYLIX_HELPERS, puts it in use.
-module(kylix_helper).
-export([load/1, unload/1, list/0, json/1]).

-type reason() :: {mfa(), Why :: atom()} | {atom(), atom()} | atom().

%% ok | {error, {{Module, Function, Arity}, Why}} | {error, Why}. All of its functions, or none.
-spec load(module()) -> ok | {error, reason()}.
load(Helper) ->
    case code:ensure_loaded(Helper) of
        {module, Helper} -> use(Helper);
        {error, _} = Error -> Error
    end.

%% The module stays loaded, and the original functions come back.
-spec unload(module()) -> ok | {error, reason()}.
unload(Helper) -> drop(Helper).

%% [{{Module, Function, Arity}, Helper, replaced | added | waiting | {ignored, Why}}]
-spec list() -> [{mfa(), module(), replaced | added | waiting | {ignored, atom()}}].
list() -> erlang:nif_error(undefined).

%% In kylix_bif.rs.
-spec use(module()) -> ok | {error, reason()}.
use(_Helper) -> erlang:nif_error(undefined).
-spec drop(module()) -> ok | {error, reason()}.
drop(_Helper) -> erlang:nif_error(undefined).

%% Whether json:decode/1 takes this text. What kylix_ks makes for json() uses it when it is there.
-spec json(binary()) -> boolean().
json(_Text) -> erlang:nif_error(undefined).
