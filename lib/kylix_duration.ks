%% A time of a configuration, in seconds: idle-timeout: 30m, or 1800. The units are s, m, h and d.
-module(kylix_duration).
-type_helper(duration).
-export([from_binary/1]).
-export_type([duration/0]).

-type duration() :: pos_integer().

-spec from_binary(binary()) -> {ok, pos_integer()} | {error, not_a_duration}.
from_binary(Text) ->
    case string:to_integer(Text) of
        {N, Unit} when is_integer(N), N > 0, Unit in ["", "s", "m", "h", "d"] ->
            {ok, N * (case Unit of "m" -> 60; "h" -> 3600; "d" -> 86400; _ -> 1 end)};
        _ -> {error, not_a_duration}
    end.
