%% The routes beside their functions, and the methods of the request and of the answer. On Kylix and on the official Erlang.
-module(kylix_web_test).
-export([run/0, index/1, item/1, health/1, near/1, only/1, given/1, page/1, me/1, enter/1, list/1, thing/1, old/1]).
%% The attribute is the same thing, and a function may only take GET: it answers HEAD too.
-route({"/old", [get], old}).
-route({"/only", [get], only}).

-spec index(request()) -> response().
index(Req) get "/" -> Req.reply(~"get").add_header("X-A", "1");
index(Req) post ->
    Vote = Req.form()?."vote",
    Vote in [~"a", ~"b"] orelse Req.abort(400),
    {201, #{vote => Vote}}.

%% More than one method, and more than one path
item(#{method := M, args := #{id := Id}}) get, delete "/item/<int:id>", "/thing/<int:id>" -> {json, [M, Id]};
item(Req) put -> Req.json().

health(_) get "/health", %% the second one is in another line
    "/livez" -> ~"ok".

%% The guard is still the one that was written, for each method of the clause.
near(#{args := #{n := N}}) get, put "/near/<int:n>" when N > 5; N < 2 -> ~"far";
near(#{}) get, put -> ~"near";
near(_) post -> ~"post".

%% A clause without a method is for all of them.
given(#{query := #{~"a" := A}}) get, post "/given" -> A;
given(_) -> ~"none".

only(#{method := ~"GET"}) -> ~"only".

page(Req) get "/page" -> Req.render(web, #{name => ~"<Ana>"}).status(503).set_cookie("c", "1").delete_cookie("d").
me(Req) get "/me" -> [Req.session()?."who" ?? "nobody", $\s, Req.header("x-b") ?? "", $\s, Req.cookie("z") ?? ""].
enter(#{args := #{who := Who}} = Req) get "/enter/<who>" -> Req.redirect(Req.url_for(me)).set_session(#{who => Who}).
list(Req) delete "/list" -> Req.reply(~"it goes").status(204).
thing(Req) post "/size" -> Req.body().size().to_binary().
old(Req) -> Req.url_for(item, #{id => 3, q => 1}).

run() ->
    logger:set_primary_config(level, none),
    _ = file:make_dir("web"),
    ok = file:write_file("web/web.html", ~"<p>{{Name}}</p>"),
    Failed = [begin io:format("  FAILED ~ts: ~tp~n    and not ~tp~n", [Name, Got, Want]), Name end || {Name, Want, F} <- tests(), Got <- [try F() catch C:R:St -> {C, R, St} end], Got !== Want],
    io:format("web: ~w of ~w passed~n", [length(tests()) - length(Failed), length(tests())]),
    halt(length(Failed)).

%% {Status, Body} of a request, that goes through the validator of the contract too
ask(Method, Path, Headers ?= [], Body ?= ~"") -> {S, _, B} = whole(Method, Path, Headers, Body), {binary:part(S, 0, 3), B}.
whole(Method, Path, Headers, Body) -> kylix_flash:request(app(), Method, Path, Headers, Body).
app() -> kylix_flash:validator(kylix_flash:wsgi(kylix_web_test, #{secret => ~"0123456789abcdef", templates => "web"})).
values(Name, Headers) -> proplists:get_all_values(Name, Headers).
vote(Body) -> ask("POST", "/", [{"Content-Type", "application/x-www-form-urlencoded"}], Body).
put_json(Body) -> ask("PUT", "/item/1", [{"Content-Type", "application/json"}], Body).

tests() -> [
    {"a method for each clause", [{~"200", ~"get"}, {~"201", ~"{\"vote\":\"a\"}"}, {~"405", true}],
        () -> [ask("GET", "/"), vote(~"vote=a"), case ask("PUT", "/") of {S, B} -> {S, B.contains(~"Not Allowed")} end]},
    {"HEAD is a get without its body", [{~"200", ~""}, {~"200", ~""}, {~"200", ~"only"}], () -> [ask("HEAD", "/"), ask("HEAD", "/only"), ask("GET", "/only")]},
    {"abort", [{~"400", true}, {~"415", true}, {~"400", true}], () -> [{S, B.contains(~"<h1>")} || {S, B} <- [vote(~"vote=c"), ask("POST", "/"), put_json(~"{")]]},
    {"many methods and paths", [~"[\"GET\",3]", ~"[\"DELETE\",3]", ~"{\"a\":[1]}"], () -> [element(2, R) || R <- [ask("GET", "/item/3"), ask("DELETE", "/thing/3"), put_json(~"{\"a\": [1]}")]]},
    {"paths in two lines", [~"ok", ~"ok"], () -> [element(2, ask("GET", P)) || P <- ["/health", "/livez"]]},
    {"guards", [~"far", ~"near", ~"far", ~"far", ~"near", ~"far", ~"post", ~"post", ~"post"], () -> [element(2, ask(M, P)) || M <- ["GET", "PUT", "POST"], P <- ["/near/1", "/near/3", "/near/9"]]},
    {"a clause without a method", [~"1", ~"none", ~"none"], () -> [element(2, R) || R <- [ask("GET", "/given?a=1"), ask("GET", "/given"), ask("POST", "/given")]]},
    {"an answer with methods", {~"503 Service Unavailable", ~"<p>&lt;Ana&gt;</p>", [~"c=1; Path=/", ~"d=; Path=/; Max-Age=0"], [~"text/html; charset=utf-8"]},
        fun() -> {S, Hs, B} = whole("GET", "/page", [], ~""), {S, B, values(~"Set-Cookie", Hs), values(~"Content-Type", Hs)} end},
    {"a status without a body", {~"204 No Content", [], ~""}, () -> whole("DELETE", "/list", [], ~"")},
    {"the session", {~"302 Found", [~"/me"], ~"ana B 1"}, fun() ->
        {S, Hs, _} = whole("GET", "/enter/ana", [], ~""),
        [Cookie | _] = hd(values(~"Set-Cookie", Hs)).split(~";"),
        {S, values(~"Location", Hs), element(2, ask("GET", "/me", [{"X-B", "B"}, {"Cookie", [Cookie, "; z=1"]}]))} end},
    {"the body and the address", [~"5", ~"/item/3?q=1"], () -> [element(2, ask("POST", "/size", [], ~"12345")), element(2, ask("GET", "/old"))]},
    {"a request without a server", {{201, #{vote => ~"b"}}, ~"ana b ", {json, [~"GET", 7]}, #{~"n" => 1}, ~"/item/1"}, () ->
        {index(kylix_request:new(post, "/", #{form => #{~"vote" => ~"b"}})),
         iolist_to_binary(me(kylix_request:new(get, "/me", #{session => #{who => ~"ana"}, headers => [{"x-b", "b"}]}))),
         item(kylix_request:new(get, "/", #{args => #{id => 7}})),
         kylix_request:json(kylix_request:new(post, "/", #{json => #{n => 1}})),
         kylix_request:url_for(kylix_request:new(get, "/", #{module => kylix_web_test}), item, #{id => 1})}},
    {"the routes", [{"/health", [get], health}, {"/item/<int:id>", [get, delete, put], item}, {"/livez", [get], health}, {"/old", [get], old}],
        () -> [R || {P, _, _} = R <- kylix_flash:routes(kylix_web_test), P in ["/old", "/health", "/livez", "/item/<int:id>"]].sort()},
    {"json", [~"[1,null,\"é\",{\"a\":{\"b\":true}}]", ~"\"x\"", ~"1.5"], () -> [V.to_json() || V <- [[1, null, ~"é", #{'__type__' => order, a => #{'__type__' => point, b => true}}], x, 1.5]]},
    {"from json", {#{~"a" => [1, null]}, unexpected_end}, () -> {~"{\"a\": [1, null]}".from_json(), try ~"[1,".from_json() catch error:E -> E end}}].
