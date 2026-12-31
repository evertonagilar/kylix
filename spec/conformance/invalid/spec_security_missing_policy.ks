-module(spec_security_missing_policy).
-auth(#{default => deny}).
-route({"/secret", [get], secret}).
-export([secret/1]).
-spec secret(kylix_flash:request()) -> binary().
secret(_Req) -> "nope".
