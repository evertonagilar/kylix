-module(spec_route_valid).
-route({"/healthz", [get], healthz}).
-export([healthz/1]).
-spec healthz(request()) -> response().
healthz(_) -> "ok".
-spec healthz.before(request()) -> request().
healthz.before(Req) -> Req.
-spec healthz.after(request(), response()) -> response().
healthz.after(_, Res) -> Res.
