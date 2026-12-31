-module(spec_macros_otp).
-export([run/0]).
-define(BASE, 40).
-define(ADD(X), (?BASE + (X))).
-spec run() -> {integer(), string()}.
run() ->
    S = """
        olá
        """,
    {?ADD(2), S}.
