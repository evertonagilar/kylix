-module(spec_security_dsl).
-auth(#{default => deny}).
-policy({notes_read, #{principals => [user, agent], permissions => ["notes:read"]}}).
-route(#{path => "/healthz", methods => [get], handler => healthz, policy => public}).
-route(#{path => "/notes", methods => [get], handler => notes, policy => notes_read}).
-export([healthz/1, notes/1]).
-spec healthz(kylix_flash:request()) -> binary().
healthz(_Req) -> "ok".
-spec notes(kylix_flash:request()) -> binary().
notes(_Req) -> "notes".
