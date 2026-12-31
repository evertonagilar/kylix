-module(spec_security_bad_principal).
-auth(#{default => deny}).
-policy({bad_pol, #{principals => [servce]}}).
-export([run/0]).
-spec run() -> ok.
run() -> ok.
