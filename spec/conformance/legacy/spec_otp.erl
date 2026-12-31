-module(spec_otp).
-export([run/0]).
-spec run() -> boolean().
run() -> is_list("abc").
