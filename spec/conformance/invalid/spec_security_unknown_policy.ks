-module(spec_security_unknown_policy).
-auth(#{default => deny}).
-route(#{path => "/items", methods => [get], handler => items, policy => missing_policy}).
-export([items/1]).
-spec items(kylix_flash:request()) -> binary().
items(_Req) -> "items".
