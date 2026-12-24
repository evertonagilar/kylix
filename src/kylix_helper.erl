%% Helpers: modules with -helper(Module), that replace and add functions of another one.
%% Loading one changes nothing until load/1, or KYLIX_HELPERS, puts it in use.
-module(kylix_helper).
-export([load/1, unload/1, list/0]).

%% ok | {error, {{Module, Function, Arity}, Why}} | {error, Why}. All of its functions, or none.
load(Helper) ->
    case code:ensure_loaded(Helper) of
        {module, Helper} -> use(Helper);
        Error -> Error
    end.

%% The module stays loaded, and the original functions come back.
unload(Helper) -> drop(Helper).

%% [{{Module, Function, Arity}, Helper, replaced | added | waiting | {ignored, Why}}]
list() -> erlang:nif_error(undefined).

%% In kylix_bif.rs.
use(_Helper) -> erlang:nif_error(undefined).
drop(_Helper) -> erlang:nif_error(undefined).
