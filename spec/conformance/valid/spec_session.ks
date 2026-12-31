-module(spec_session).
-export([run/0]).
-type kept :: #{theme => string}.
-session(kept).
-spec run() -> {atom(), atom(), #{atom() => integer()}, string()}.
run() ->
    Nobody = try session.data?.theme ?? "none" catch error:{no_context, 'session'} -> none end,
    {Nobody, 'session', #{session => 1}, theme(#session{id = "a", subject = kylix_security:subject("i", "ana"), created_at = 1, expires_at = 2, last_accessed = 1, data = #{theme => "dark"}})}.
-spec theme(#session{}) -> string().
theme(#session{data = #{theme := T}}) -> T.
