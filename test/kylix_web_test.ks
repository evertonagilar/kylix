%% Explicit -route attributes and the methods of the request and of the answer. On Kylix and on the official Erlang.
-module(kylix_web_test).
-route({"/", [get, post], index}).
-route({"/item/<int:id>", [get, delete, put], item}).
-route({"/thing/<int:id>", [get, delete, put], item}).
-route({"/ballot", [put], ballot}).
-route({"/health", [get], health}).
-route({"/livez", [get], health}).
-route({"/near/<int:n>", [get, put, post], near}).
-route({"/given", [get, post], given}).
-route({"/old", [get], old}).
-route({"/only", [get], only}).
-route({"/page", [get], page}).
-route({"/me", [get], me}).
-route({"/enter/<who>", [get], enter}).
-route({"/list", [delete], list}).
-route({"/size", [post], thing}).
-route({"/told", [get], told}).
-route({"/parts", [get], parts}).
-route({"/slow", [get], slow}).
-route({"/flow", [get], flow}).
-route({"/live", [get], live}).
-route({"/quiet", [get], quiet}).
-route({"/big", [get], big}).
-route({"/upload", [post, put], upload}).
-route({"/chat/<int:id>", [socket], chat}).
-route({"/feed", [socket], feed}).
-route({"/bare", [get], bare}).
-route({"/bare", [socket], raw}).
-route({"/raw", [socket], raw}).
-export([run/0, index/1, item/1, health/1, near/1, only/1, given/1, page/1, me/1, enter/1, list/1, thing/1, old/1, gate/1, stamp/2, told/1, parts/1, slow/1]).
-before(gate).
-after(stamp).
-errorhandler({410, gone}).
-export([gone/1, flow/1, live/1, upload/1, quiet/1, big/1, chat/1, bare/1, raw/1, canal/1, feed/1, ballot/1]).
-type ballot() :: #{vote := cats | dogs, weight => 1..10}.

-spec index(request()) -> response().
index(#{method := "GET"} = Req) -> Req.reply("get").add_header("X-A", "1");
index(#{method := "POST"} = Req) ->
    Vote = Req.form()?."vote",
    Vote in ["a", "b"] orelse Req.abort(400),
    {201, #{vote => Vote}}.

%% More than one method, and more than one path
-spec item(request()) -> response().
item(#{method := M, args := #{id := Id}}) when M === "GET" orelse M === "DELETE" -> {json, [M, Id]};
item(#{method := "PUT"} = Req) -> Req.json().

%% The body as a type: what does not fit is a 400.
-spec ballot(request()) -> response().
ballot(Req) -> Ballot = Req.json(ballot()), {json, [Ballot.vote === cats, Ballot?.weight ?? 0]}.

-spec health(request()) -> response().
health(_) -> "ok".

%% The guard is still the one that was written, for each method of the clause.
-spec near(request()) -> response().
near(#{method := M, args := #{n := N}}) when (M === "GET" orelse M === "PUT"), (N > 5 orelse N < 2) -> "far";
near(#{method := M}) when M === "GET" orelse M === "PUT" -> "near";
near(#{method := "POST"}) -> "post".

%% A clause without a method is for all of them.
-spec given(request()) -> response().
given(#{query := #{"a" := A}}) -> A;
given(_) -> "none".

-spec only(request()) -> response().
only(#{method := "GET"}) -> "only".

-spec page(request()) -> response().
page(Req) -> Req.render(web, #{name => "<Ana>"}).status(503).set_cookie("c", "1").delete_cookie("d").
-spec me(request()) -> response().
me(Req) -> [Req.session()?."who" ?? "nobody", $\s, Req.header("x-b") ?? "", $\s, Req.cookie("z") ?? ""].
-spec enter(request()) -> response().
enter(#{args := #{who := Who}} = Req) -> Req.redirect(Req.url_for(me)).set_session(#{who => Who}).
-spec list(request()) -> response().
list(Req) -> Req.reply("it goes").status(204).
-spec thing(request()) -> response().
thing(Req) -> Req.body().size().to_binary().
-spec old(request()) -> response().
old(Req) -> Req.url_for(item, #{id => 3, q => 1}).

%% Events. Those of the module, that here only act on the requests that say so
-spec gate(request()) -> ok | {ok, request()} | response().
gate(Req) ->
    case Req.header("x-gate") of
        undefined -> ok;
        "closed" -> {401, "closed"};
        "page" -> {401, Req.render(web, #{name => "in"})};
        "abort" -> Req.abort(403);
        "gone" -> Req.abort(410);
        "crash" -> error(oops);
        More -> {ok, Req#{more => More}}
    end.
-spec stamp(response(), request()) -> response().
stamp(Response, Req) -> Req.header("x-stamp") === undefined ? Response : Response.add_header("X-Stamp", [integer_to_binary(Response.status), " ", Req?.more ?? "none"]).

-spec told(request()) -> response().
told(Req) -> trace(told), ["told ", Req.more].
-spec 'told.before'(request()) -> ok | {ok, request()} | response().
told.before(#{query := #{"stop" := _}}) -> trace(stop), {403, "stopped"};
told.before(Req) when Req.path === "/told"; Req.path === "/none" -> trace(before), Req?.more === undefined ? {ok, Req#{more => "by before"}} : ok.
-spec 'told.after'(response(), request()) -> response().
told.after(Response, Req) -> trace('after'), Req.query?."crash" === undefined ? Response.add_header("X-Told", "1") : error(oops).
-spec 'told.close'(atom() | tuple(), request()) -> ok | {trace, tuple()}.
told.close(Reason, Req) -> trace({Reason, Req.more}).

%% A body in parts, that may fail or never end
-spec parts(request()) -> response().
parts(#{query := Q}) -> kylix_flash:stream(part(1, Q?."how" ?? "end")).
-spec 'parts.close'(atom() | tuple(), request()) -> ok | {trace, tuple()}.
parts.close(Reason, Req) -> trace({Reason, Req.path}).
-spec part(pos_integer(), binary()) -> fun(() -> done | {binary(), fun()}).
part(3, "fail") -> fun() -> error(broken) end;
part(3, "end") -> fun() -> done end;
part(N, How) -> fun() -> timer:sleep(How === "long" ? 20 : 0), {integer_to_binary(N), part(N + 1, How)} end.

-spec slow(request()) -> response().
slow(#{query := #{"ms" := Ms}}) -> timer:sleep(Ms.to_integer()), "done".
-spec 'slow.close'(atom() | tuple(), request()) -> ok | {trace, tuple()}.
slow.close(Reason, _) -> trace({slow, Reason}).
-spec gone(request()) -> response().
gone(#{query := #{"page" := _}} = Req) -> Req.reply("a page");
gone(Req) -> "gone ".then(T -> <<T/binary, (Req.path)/binary>>).

%% Streams
-spec flow(request()) -> response().
flow(_) -> {stream, [{list, ["a", "b", "c"]}, {map, X -> [X, "\n"]}]}.
-spec 'flow.close'(atom() | tuple(), request()) -> ok | {trace, tuple()}.
flow.close(Reason, _) -> trace({flow, Reason}).
-spec live(request()) -> response().
live(#{query := Q}) -> {events, [{list, ["one", "two\nlines", #{n => 1}]}] ++ [{map, fun(X) when is_map(X) -> error(broken); (X) -> X end} || is_map_key("fail", Q)]}.
-spec quiet(request()) -> response().
quiet(_) -> {stream, [{inbox, () -> ok, _ -> ignore}]}.
-spec 'quiet.close'(atom() | tuple(), request()) -> ok | {trace, tuple()}.
quiet.close(Reason, _) -> trace({quiet, Reason}).
-spec big(request()) -> response().
big(_) -> {200, [{"Content-Type", "a/b"}], {stream, [{unfold, fun(0) -> done; (N) -> {binary:copy("x", 65536), N - 1} end, 800}]}}.
-spec upload(request()) -> response().
upload(#{method := "POST"} = Req) ->
    {ok, {Size, Sum}} = kylix_stream:fold(Req.incoming(), fun(B, {N, C}) -> {N + byte_size(B), erlang:crc32(C, B)} end, {0, 0}),
    {json, [Size, Sum]};
upload(#{method := "PUT"} = Req) -> _ = Req.body(), {ok, All} = kylix_stream:to_list(Req.incoming()), {json, length(All)}.

%% A socket that echoes, and does what the text says
-spec chat(request()) -> {ok, integer()} | {send, iodata(), integer()}.
chat(#{args := #{id := Id}} = Req) ->
    trace({chat, self()}),
    Id === 9 ? {send, ["by ", Req?.more ?? "none"], Id} : {ok, Id}.
-spec 'chat.before'(request()) -> ok | {ok, request()} | response().
chat.before(#{args := #{id := 0}}) -> {403, "not you"};
chat.before(Req) -> "v2" in Req.protocols() ? {ok, Req#{protocol => "v2"}} : ok.
-spec 'chat.text'(binary(), integer()) -> {ok, integer()} | {ok, integer(), timeout()} | {close, binary(), integer()} | {send, iodata() | map(), integer()} | {stream, kylix_stream:pipeline(), integer()}.
chat.text("wait", Id) -> {ok, Id, 50};
chat.text("bye", Id) -> {close, "ok bye", Id};
chat.text("crash", _) -> error(oops);
chat.text("pause", Id) -> kylix_flash:pause(), erlang:send_after(400, self(), resume), {ok, Id};
chat.text("json", Id) -> {send, #{id => Id}, Id};
chat.text("many", Id) -> {stream, [{unfold, fun(0) -> done; (N) -> {integer_to_binary(N), N - 1} end, 40}], Id};
chat.text("quiet", Id) -> {stream, [{inbox, () -> ok, _ -> ignore}], Id};
chat.text(T, Id) -> {send, [T, "!"], Id + 1}.
-spec 'chat.binary'(binary(), integer()) -> {send, {binary, iodata()}, integer()}.
chat.binary(B, Id) -> {send, {binary, [integer_to_binary(Id), B]}, Id}.
-spec 'chat.info'(atom() | tuple(), integer()) -> {send, iodata(), integer()}.
chat.info(resume, Id) -> kylix_flash:resume(), {send, "on", Id};
chat.info({stream, Why}, Id) -> {send, ["end ", atom_to_binary(Why)], Id};
chat.info({say, T}, Id) -> {send, T, Id}.
-spec 'chat.timeout'(integer()) -> {send, binary(), integer()}.
chat.timeout(Id) -> {send, "late", Id}.
-spec 'chat.close'(atom() | tuple(), integer()) -> ok | {trace, tuple()}.
chat.close(Reason, Id) -> trace({Reason, Id}).
%% The other side: a client with the same events
-spec canal(map()) -> {ok, non_neg_integer()} | {send, binary(), non_neg_integer()}.
canal(#{args := Args} = Link) -> trace({canal, self(), Link.path, Link.protocol}), Args?.first === undefined ? {ok, 0} : {send, Args.first, 0}.
-spec 'canal.text'(binary(), non_neg_integer()) -> {ok, non_neg_integer()}.
canal.text(T, N) -> trace({text, T}), {ok, N + 1}.
-spec 'canal.binary'(binary(), non_neg_integer()) -> {ok, non_neg_integer()}.
canal.binary(B, N) -> trace({binary, byte_size(B)}), {ok, N + 1}.
-spec 'canal.info'(atom() | tuple(), non_neg_integer()) -> {ok, non_neg_integer()} | {send, binary() | map() | tuple(), non_neg_integer()} | {stream, kylix_stream:pipeline(), non_neg_integer()} | {close, binary(), non_neg_integer()}.
canal.info({say, M}, N) -> {send, M, N};
canal.info({pour, F}, N) -> {stream, F, N};
canal.info({stream, Why}, N) -> trace({poured, Why}), {ok, N};
canal.info(pause, N) -> kylix_flash:pause(), {ok, N};
canal.info(resume, N) -> kylix_flash:resume(), {ok, N};
canal.info(crash, _) -> error(oops);
canal.info(stop, N) -> {close, "last", N}.
-spec 'canal.close'(atom() | tuple(), non_neg_integer()) -> ok | {trace, tuple()}.
canal.close(Reason, N) -> trace({closed, Reason, N}).
%% Who hears slowly, who sends without end, and who counts
-spec feed(request()) -> {ok, non_neg_integer()} | {stream, kylix_stream:pipeline(), non_neg_integer()}.
feed(#{query := Q} = Req) -> trace({feed, self(), Req.header("authorization")}),
    case Q of #{"n" := N} -> {stream, [{unfold, fun(0) -> done; (I) -> {{binary, binary:copy("z", 65536)}, I - 1} end, N.to_integer()}], 0}; _ -> {ok, 0} end.
-spec 'feed.binary'(binary(), non_neg_integer()) -> {ok, non_neg_integer()}.
feed.binary(B, N) -> timer:sleep(2), {ok, N + byte_size(B)}.
-spec 'feed.info'(drop | {stream, done}, non_neg_integer()) -> {ok, non_neg_integer()} | {close, non_neg_integer()}.
feed.info(drop, _) -> exit(self(), kill), {ok, 0};
feed.info({stream, done}, N) -> {close, N}.
-spec 'feed.close'(atom() | tuple(), non_neg_integer()) -> ok | {trace, tuple()}.
feed.close(Reason, N) -> trace({feed, Reason, N}).
%% Without events, and with a page in the same address
-spec bare(request()) -> response().
bare(_) -> "page".
-spec raw(request()) -> {ok, none}.
raw(_) -> {ok, none}.

-spec trace(atom() | tuple()) -> {trace, atom() | tuple()}.
trace(What) -> web_test ! {trace, What}.
-spec traces(timeout()) -> [atom() | tuple()].
traces(Ms) -> receive {trace, W} -> [W | traces(Ms)] after Ms -> [] end.


-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    register(web_test, self()),
    _ = file:make_dir("web"),
    ok = file:write_file("web/web.html", "<p>{{ name }}</p>"),
    Tests = tests() ++ case code:ensure_loaded(cowboy) of {module, _} -> network() ++ sockets() ++ case code:ensure_loaded(gun) of {module, _} -> clients(); _ -> [] end; _ -> io:format("  no cowboy: only the tests without network~n"), [] end,
    Failed = [begin io:format("  FAILED ~ts: ~tp~n    and not ~tp~n", [Name, Got, Want]), Name end || {Name, Want, F} <- Tests, Got <- [try F() catch C:R:St -> {C, R, St} end], Got !== Want],
    io:format("web: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(length(Failed)).

%% {Status, Body} of a request, that goes through the validator of the contract too
-spec ask(binary(), binary(), [{binary(), binary()}], iodata()) -> {binary(), binary()}.
ask(Method, Path, Headers ?= [], Body ?= "") -> {S, _, B} = whole(Method, Path, Headers, Body), {binary:part(S, 0, 3), B}.
-spec whole(binary(), binary(), [{binary(), binary()}], iodata()) -> tuple().
whole(Method, Path, Headers, Body) -> kylix_flash:request(app(), Method, Path, Headers, Body).
-spec app() -> fun().
app() -> kylix_flash:validator(kylix_flash:wsgi(kylix_web_test, #{secret => "0123456789abcdef", templates => "web"})).
-spec values(binary(), [{binary(), binary()}]) -> [binary()].
values(Name, Headers) -> proplists:get_all_values(Name, Headers).
-spec vote(iodata()) -> {binary(), binary()}.
vote(Body) -> ask("POST", "/", [{"Content-Type", "application/x-www-form-urlencoded"}], Body).
-spec put_json(iodata()) -> {binary(), binary()}.
put_json(Body) -> put_json("/item/1", Body).
-spec put_json(binary(), iodata()) -> {binary(), binary()}.
put_json(Path, Body) -> ask("PUT", Path, [{"Content-Type", "application/json"}], Body).

-spec tests() -> [{charlist(), tuple() | list() | atom() | boolean(), fun(() -> tuple() | list() | atom() | boolean())}].
tests() -> [
    {"a method for each clause", [{"200", "get"}, {"201", "{\"vote\":\"a\"}"}, {"405", true}],
        () -> [ask("GET", "/"), vote("vote=a"), case ask("PUT", "/") of {S, B} -> {S, B.contains("Not Allowed")} end]},
    {"HEAD is a get without its body", [{"200", ""}, {"200", ""}, {"200", "only"}], () -> [ask("HEAD", "/"), ask("HEAD", "/only"), ask("GET", "/only")]},
    {"the body as a type", [{"200", "[true,0]"}, {"200", "[false,7]"}, {"400", ["badtype", ["vote"], "cats | dogs"]}, {"400", ["badtype", ["x"], true]}, {"400", ["badtype", ["weight"], "1..10"]}],
        () -> [case put_json("/ballot", B) of {"400", T} -> E = T.from_json(), {"400", [E."error", E."path", E?."unknown" ?? E."type"]}; R -> R end
            || B <- [~b'{"vote":"cats"}', ~b'{"vote":"dogs","weight":7}', ~b'{"vote":1}', ~b'{"vote":"cats","x":1}', ~b'{"vote":"cats","weight":11}']]},
    {"abort", [{"400", true}, {"415", true}, {"400", true}], () -> [{S, B.contains("<h1>")} || {S, B} <- [vote("vote=c"), ask("POST", "/"), put_json("{")]]},
    {"many methods and paths", ["[\"GET\",3]", "[\"DELETE\",3]", "{\"a\":[1]}"], () -> [element(2, R) || R <- [ask("GET", "/item/3"), ask("DELETE", "/thing/3"), put_json("{\"a\": [1]}")]]},
    {"paths in two lines", ["ok", "ok"], () -> [element(2, ask("GET", P)) || P <- ["/health", "/livez"]]},
    {"guards", ["far", "near", "far", "far", "near", "far", "post", "post", "post"], () -> [element(2, ask(M, P)) || M <- ["GET", "PUT", "POST"], P <- ["/near/1", "/near/3", "/near/9"]]},
    {"a clause without a method", ["1", "none", "none"], () -> [element(2, R) || R <- [ask("GET", "/given?a=1"), ask("GET", "/given"), ask("POST", "/given")]]},
    {"an answer with methods", {"503 Service Unavailable", "<p>&lt;Ana&gt;</p>", ["c=1; Path=/", "d=; Path=/; Max-Age=0"], ["text/html; charset=utf-8"]},
        fun() -> {S, Hs, B} = whole("GET", "/page", [], ""), {S, B, values("Set-Cookie", Hs), values("Content-Type", Hs)} end},
    {"a status without a body", {"204 No Content", [], ""}, () -> whole("DELETE", "/list", [], "")},
    {"the session", {"302 Found", ["/me"], "ana B 1"}, fun() ->
        {S, Hs, _} = whole("GET", "/enter/ana", [], ""),
        [Cookie | _] = hd(values("Set-Cookie", Hs)).split(";"),
        {S, values("Location", Hs), element(2, ask("GET", "/me", [{"X-B", "B"}, {"Cookie", [Cookie, "; z=1"]}]))} end},
    {"the body and the address", ["5", "/item/3?q=1"], () -> [element(2, ask("POST", "/size", [], "12345")), element(2, ask("GET", "/old"))]},
    {"a request without a server", {{201, #{vote => "b"}}, "ana b ", {json, ["GET", 7]}, #{"n" => 1}, "/item/1"}, () ->
        {index(kylix_request:new(post, "/", #{form => #{"vote" => "b"}})),
         iolist_to_binary(me(kylix_request:new(get, "/me", #{session => #{who => "ana"}, headers => [{"x-b", "b"}]}))),
         item(kylix_request:new(get, "/", #{args => #{id => 7}})),
         kylix_request:json(kylix_request:new(post, "/", #{json => #{n => 1}})),
         kylix_request:url_for(kylix_request:new(get, "/", #{module => kylix_web_test}), item, #{id => 1})}},
    {"the routes", [{"/health", [get], health}, {"/item/<int:id>", [get, delete, put], item}, {"/livez", [get], health}, {"/old", [get], old}],
        () -> [{unicode:characters_to_binary(P), Ms, F} || {P, Ms, F} <- kylix_flash:routes(kylix_web_test), unicode:characters_to_binary(P) in ["/old", "/health", "/livez", "/item/<int:id>"]].sort()},
    {"json", ["[1,null,\"é\",{\"a\":{\"b\":true}}]", "\"x\"", "1.5"], () -> [V.to_json() || V <- [[1, null, "é", #{'__type__' => order, a => #{'__type__' => point, b => true}}], x, 1.5]]},
    {"the status outside is the one that counts, and the one of an error stays", {{"401 Unauthorized", true}, {"410 Gone", "a page"}}, fun() ->
        {S1, _, B1} = whole("GET", "/page", [{"x-gate", "page"}], ""), {S2, _, B2} = whole("GET", "/page?page=1", [{"x-gate", "gone"}], ""),
        {{S1, binary:match(B1, "in") !== nomatch}, {S2, B2}} end},
    {"more than one module", {[{"200", "get"}, {"200", "/item/3"}, {"200", "x"}, {"410", "other /other/gone"}], [closed_other], ["200 none"]}, fun() ->
        ok = module("-module(kylix_web_other). -export([o/1, x/1, gone/1, 'x.close'/2]). -route({\"/other/url\", [get], o}). -route({\"/other/<n>\", [get], x}). -errorhandler({410, gone}). "
            "o(_) -> kylix_flash:url_for(item, #{id => 3}). x(#{args := #{n := <<\"gone\">>}}) -> kylix_flash:abort(410); x(#{args := #{n := N}}) -> N. 'x.close'(done, _) -> web_test ! {trace, closed_other}. gone(#{path := P}) -> <<\"other \", P/binary>>."),
        App = kylix_flash:validator(kylix_flash:wsgi([kylix_web_other, kylix_web_test], #{secret => "0123456789abcdef"})), _ = traces(10),
        Ask = fun(P) -> {S, Hs, B} = kylix_flash:request(App, "GET", P, [{"x-stamp", "1"}], ""), {{binary:part(S, 0, 3), B}, values("X-Stamp", Hs)} end,
        Rs = [Ask(P) || P <- ["/", "/other/url", "/other/x", "/other/gone"]],
        {[R || {R, _} <- Rs], lists:uniq(traces(50)), element(2, hd(Rs))} end},
    {"from json", {#{"a" => [1, null]}, unexpected_end}, () -> {"{\"a\": [1, null]}".from_json(), try "[1,".from_json() catch error:E -> E end}},
    {"before and after of the module", [{"200", ["200 none"]}, {"401", ["401 none"]}, {"403", ["403 none"]}, {"500", ["500 none"]}, {"401", ["401 none"]}, {"405", ["405 none"]}],
        () -> [event(M, P, G) || {M, P, G} <- [{"GET", "/health", []}, {"GET", "/health", "closed"}, {"GET", "/health", "abort"}, {"GET", "/health", "crash"}, {"GET", "/nothing", "closed"}, {"POST", "/health", []}]]},
    {"the events of a function, in order", {{"200", "told by before"}, [before, told, 'after', {done, "by before"}]}, () -> {ask("GET", "/told"), traces(50)}},
    {"what before adds", {{"200", "told x"}, [before, told, 'after', {done, "x"}]}, () -> {ask("GET", "/told", [{"x-gate", "x"}]), traces(50)}},
    {"before gives the answer", {{"403", "stopped"}, [stop, 'after']}, fun() -> A = ask("GET", "/told?stop=1", [{"x-gate", "x"}]), {A, [W || W <- traces(50), is_atom(W)]} end},
    {"after fails", {"500", [before, told, 'after', {done, "by before"}]}, () -> {element(1, ask("GET", "/told?crash=1")), traces(50)}},
    {"HEAD closes", {{"200", ""}, [before, told, 'after', {done, "by before"}]}, () -> {ask("HEAD", "/told"), traces(50)}},
    {"close after the last part", {{"200", "12"}, [{done, "/parts"}]}, () -> {ask("GET", "/parts"), traces(50)}},
    {"close after a failure", {aborted, "12", [{{error, broken}, "/parts"}]}, fun() -> {A, _, _, B} = whole("GET", "/parts?how=fail", [], ""), {A, B, traces(50)} end},
    {"a stream", {{"200", "a\nb\nc\n"}, [{flow, done}], {"200", ""}}, fun() -> A = ask("GET", "/flow"), T = traces(50), {A, T, ask("HEAD", "/flow")} end},
    {"events", {"200", "data: one\n\ndata: two\ndata: lines\n\ndata: {\"n\":1}\n\n"}, () -> ask("GET", "/live")},
    {"events that fail", aborted, () -> element(1, whole("GET", "/live?fail=1", [], ""))},
    {"what comes in pieces", [{"200", "[5,3421846044]"}, {"200", "[0,0]"}, {"500", true}], fun() -> _ = traces(50),
        [ask("POST", "/upload", [], "12345"), ask("POST", "/upload"), case ask("PUT", "/upload", [], "1") of {S, B} -> {S, B.contains("500")} end] end}].

-spec event(binary(), binary(), charlist()) -> {binary(), [binary()]}.
event(Method, Path, Gate) ->
    {S, Hs, _} = whole(Method, Path, [{"x-stamp", "1"} | [{"x-gate", Gate} || Gate !== []]], ""),
    {binary:part(S, 0, 3), values("X-Stamp", Hs)}.

%% With the server
-spec network() -> [{charlist(), tuple() | list() | binary() | boolean(), fun(() -> tuple() | list() | binary() | boolean())}].
network() -> [
    {"the client is gone", [{gone, "/parts"}], () -> with(#{}, fun(Port) ->
        S = connect(Port, "/parts?how=long"), {ok, _} = gen_tcp:recv(S, 0, 3000), ok = gen_tcp:close(S), receive {trace, W} -> [W] after 5000 -> none end end)},
    {"no answer in time", {"503", "200", "200", [{slow, done}, {slow, done}]}, () -> with(#{timeout => 200}, fun(Port) ->
        {get_status(Port, "/slow?ms=5000"), get_status(Port, "/slow?ms=1"), get_status(Port, "/parts"), [T || {slow, _} = T <- traces(300)]} end)},
    %% The body has more than the limit to go out.
    {"the limit is not for the body", true, () -> with(#{timeout => 100}, fun(Port) ->
        S = connect(Port, "/parts?how=long"), Start = erlang:monotonic_time(millisecond), Read = fun Read() -> {ok, _} = gen_tcp:recv(S, 0, 3000), erlang:monotonic_time(millisecond) - Start > 400 orelse Read() end, R = Read(), gen_tcp:close(S), _ = traces(300), R end)},
    {"the headers of a quiet stream, and who leaves it", {"200", [{quiet, gone}]}, () -> with(#{}, fun(Port) ->
        S = connect(Port, "/quiet"), {ok, D} = gen_tcp:recv(S, 0, 3000), ok = gen_tcp:close(S), {get_status_of(D), receive {trace, W} -> [W] after 5000 -> none end} end)},
    %% 50 MB each way, with little memory. Who reads late makes the server wait.
    {"a body larger than the memory, out", {true, true}, () -> with(#{}, fun(Port) ->
        S = connect(Port, "/big"), timer:sleep(300), Before = erlang:memory(binary), Size = count(S, 0), {Size > 52428800, Before < 20000000} end)},
    {"a body larger than the memory, in, and longer than the limit", {52428800, true}, () -> with(#{timeout => 200}, fun(Port) ->
        {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
        ok = gen_tcp:send(S, "POST /upload HTTP/1.1\r\nHost: h\r\nConnection: close\r\nContent-Length: 52428800\r\n\r\n"),
        Piece = binary:copy("y", 524288),
        Most = lists:max([begin ok = gen_tcp:send(S, Piece), timer:sleep(3), erlang:memory(binary) end || _ <- lists:seq(1, 100)]),
        [_, Body] = binary:split(read(() -> gen_tcp:recv(S, 0, 3000)), "\r\n\r\n"),
        [Size, _] = Body.from_json(), {Size, Most < 30000000} end)},
    {"HTTPS, and HTTP/2 for who asks for it", {"200", true, {ok, "h2"}, {error, protocol_not_negotiated}}, fun() ->
        #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{server_chain => chain([{extensions, [{'Extension', {2, 5, 29, 17}, false, [{dNSName, ~s"localhost"}]}]}]), client_chain => chain([])}),
        {'ECPrivateKey', Key} = proplists:get_value(key, Server),
        ok = file:write_file("web/key.pem", public_key:pem_encode([{'ECPrivateKey', Key, not_encrypted}])),
        ok = file:write_file("web/cert.pem", public_key:pem_encode([{'Certificate', D, not_encrypted} || D <- [proplists:get_value(cert, Server) | proplists:get_value(cacerts, Server)]])),
        {cacerts, Cas} = lists:keyfind(cacerts, 1, Client),
        with(#{tls => #{cert => "web/cert.pem", key => "web/key.pem"}}, fun(Port) ->
            Connect = fun(More) -> {ok, S} = ssl:connect(~s"localhost", Port, [binary, {active, false}, {verify, verify_peer}, {cacerts, Cas} | More], 5000), S end,
            One = Connect([]), Two = Connect([{alpn_advertised_protocols, ["h2", "http/1.1"]}]),
            Plain = ssl:negotiated_protocol(One),
            ok = ssl:send(One, "GET /enter/ana HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"),
            Answer = read(() -> ssl:recv(One, 0, 3000)),
            R = {get_status_of(ssl_get(Connect([]), "/health")), Answer.contains("; Secure"), ssl:negotiated_protocol(Two), Plain}, ssl:close(Two), R end) end},
    {"HTTPS with a key that is in no file", "200", fun() ->
        #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{server_chain => chain([{extensions, [{'Extension', {2, 5, 29, 17}, false, [{dNSName, ~s"localhost"}]}]}]), client_chain => chain([])}),
        with(#{tls => maps:with([cert, key, cacerts], maps:from_list(Server))}, fun(Port) ->
            {ok, S} = ssl:connect(~s"localhost", Port, [binary, {active, false}, {verify, verify_peer}, {cacerts, proplists:get_value(cacerts, Client)}], 5000),
            get_status_of(ssl_get(S, "/health")) end) end},
    {"a certificate that is not there", {tls, "web/none.pem", enoent}, () -> try kylix_flash:run(kylix_web_test, #{port => 0, tls => #{cert => "web/none.pem", key => "web/key.pem"}}) catch error:E -> E end}].

%% WebSocket, with the frames of cowlib
-spec sockets() -> [{charlist(), tuple() | list(), fun(() -> tuple() | list())}].
sockets() -> [
    {"a socket", {[{text, "hi!"}, {text, "{\"id\":2}"}, {binary, <<"2", 0, 255>>}, {text, "told"}, {text, "late"}, {text, "ok bye"}, {close, 1000, ""}], [{done, 2}]}, () -> talk("/chat/1", fun(S, Pid) ->
        A = [say(S, {text, "hi"}), say(S, {text, "json"}), say(S, {binary, <<0, 255>>})],
        Pid ! {say, "told"}, B = hear(S), C = say(S, {text, "wait"}), D = say(S, {text, "bye"}), A ++ [B, C, D, hear(S)] end)},
    {"a stream in a socket, that still hears", {{[{text, integer_to_binary(N)} || N <- lists:seq(40, 1, -1)] ++ [{text, "end done"}], {text, "hi!"}}, [{gone, 2}]}, () -> talk("/chat/1", fun(S, _) ->
        send(S, {text, "many"}), Many = [hear(S) || _ <- lists:seq(1, 41)], send(S, {text, "quiet"}), {Many, say(S, {text, "hi"})} end)},
    {"an event that fails", {{close, 1011, ""}, [{{error, oops}, 1}]}, () -> talk("/chat/1", (S, _) -> say(S, {text, "crash"}))},
    {"a socket that does not read for a while", {[{text, "on"}, {text, "hi!"}], [{gone, 2}]}, () -> talk("/chat/1", fun(S, _) -> send(S, {text, "pause"}), timer:sleep(100), send(S, {text, "hi"}), [hear(S), hear(S)] end)},
    {"the client closes", {{close, 1000, ""}, [{done, 1}]}, () -> talk("/chat/1", (S, _) -> say(S, {close, 1000, ""}))},
    {"a large message", {true, [{gone, 2}]}, () -> talk("/chat/1", fun(S, _) -> Big = binary:copy("x", 900000), say(S, {text, Big}) === {text, <<Big/binary, "!">>} end)},
    {"a message in two parts, with a ping between them", {[{pong, "p"}, {text, "hey!"}], [{gone, 2}]}, () -> talk("/chat/1", fun(S, _) ->
        ok = gen_tcp:send(S, <<0:4, 1:4, 1:1, 2:7, 0:32, "he">>), Pong = say(S, {ping, "p"}), ok = gen_tcp:send(S, <<1:1, 0:3, 0:4, 1:1, 1:7, 0:32, "y">>), [Pong, hear(S)] end)},
    {"a frame without a mask, and a text that is not UTF-8", {{close, 1002, ""}, {close, 1007, ""}}, () -> {element(1, talk("/chat/1", fun(S, _) ->
        ok = gen_tcp:send(S, <<1:1, 0:3, 1:4, 0:1, 2:7, "hi">>), hear(S) end)), element(1, talk("/chat/1", (S, _) -> say(S, {text, <<255, 254>>})))}},
    {"a message too large", {{close, 1009, ""}, [{gone, 1}]}, () -> talk("/chat/1", (S, _) -> say(S, {text, binary:copy("x", 1100000)}))},
    {"what before adds, and the protocol", {{true, {text, "by before"}}, [{gone, 9}]}, fun() -> with(#{}, fun(Port) ->
        {S, Head} = open(Port, "/chat/9", "X-Gate: before\r\nSec-WebSocket-Protocol: v1, v2\r\n"),
        receive {trace, {chat, _}} -> ok end,
        R = {Head.contains("sec-websocket-protocol: v2"), hear(S)}, gen_tcp:close(S), {R, traces(300)} end) end},
    {"a socket without events, and the page of its address", {{pong, "a"}, {close, 1000, ""}, "200", "400"}, () -> with(#{}, fun(Port) ->
        {S, _} = open(Port, "/bare", ""), send(S, {text, "x"}), A = say(S, {ping, "a"}), B = say(S, {close, 1000, ""}), gen_tcp:close(S),
        {A, B, get_status(Port, "/bare"), get_status(Port, "/raw")} end)},
    {"who may not open it", {["403", "403", "101", "101", "404", "400", "400"], []}, () -> with(#{origins => ["https://b.c"]}, fun(Port) ->
        R = [begin {S, H} = open(Port, P, More), gen_tcp:close(S), get_status_of(H) end || {P, More} <- [{"/chat/0", ""}, {"/raw", "Origin: http://evil\r\n"}, {"/raw", "Origin: http://h\r\n"}, {"/raw", "Origin: https://b.c\r\n"}, {"/none", ""}]],
        No = [begin {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]), ok = gen_tcp:send(S, [M, " /chat/1 HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"]), get_status_of(read(() -> gen_tcp:recv(S, 0, 3000))) end || M <- ["SOCKET", "POST"]],
        {R ++ No, traces(200)} end)},
    {"the limit is not for a socket", {{text, "hi!"}, [{gone, 2}]}, () -> talk("/chat/1", fun(S, _) -> timer:sleep(400), say(S, {text, "hi"}) end, #{timeout => 150})}].

-spec talk(binary(), fun((gen_tcp:socket(), pid()) -> R), map()) -> {R, [atom() | tuple()]} when R :: term().
talk(Path, F, Options ?= #{}) -> with(Options, fun(Port) ->
    {S, Head} = open(Port, Path, ""),
    Pid = receive {trace, {chat, P}} -> P after 1000 -> error({not_open, Head}) end,
    R = F(S, Pid), gen_tcp:close(S), {R, traces(300)} end).
-spec open(inet:port_number(), binary(), iodata()) -> {gen_tcp:socket(), binary()}.
open(Port, Path, More) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(S, ["GET ", Path, " HTTP/1.1\r\nHost: h\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n", More, "\r\n"]),
    {S, head(S, "")}.
-spec head(gen_tcp:socket(), binary()) -> binary().
head(S, Got) -> Got.ends_with("\r\n\r\n") ? Got : (case gen_tcp:recv(S, 1, 3000) of {ok, B} -> head(S, <<Got/binary, B/binary>>); _ -> Got end).
-spec send(gen_tcp:socket(), tuple()) -> ok.
send(S, Frame) -> ok = gen_tcp:send(S, cow_ws:masked_frame(Frame, #{})).
-spec say(gen_tcp:socket(), tuple()) -> tuple().
say(S, Frame) -> send(S, Frame), hear(S).
%% The frames of a server have no mask, and Cowboy does not divide them.
-spec hear(gen_tcp:socket()) -> tuple().
hear(S) ->
    {ok, <<_:4, Op:4, 0:1, L:7>>} = gen_tcp:recv(S, 2, 3000),
    Size = case L of 126 -> {ok, <<N:16>>} = gen_tcp:recv(S, 2), N; 127 -> {ok, <<N:64>>} = gen_tcp:recv(S, 8), N; _ -> L end,
    {ok, Data} = Size === 0 ? {ok, ""} : gen_tcp:recv(S, Size, 3000),
    case Op of 1 -> {text, Data}; 2 -> {binary, Data}; 8 -> <<Code:16, Why/binary>> = Data, {close, Code, Why}; 9 -> {ping, Data}; 10 -> {pong, Data} end.

%% The client, with the server of here
-spec clients() -> [{charlist(), tuple() | list(), fun(() -> tuple() | list())}].
clients() -> [
    {"a client", {[{text, "first!"}, {text, "{\"a\":1}!"}, {binary, 3}, {text, "ok bye"}, {closed, done, 4}], false}, () -> with(#{}, fun(Port) ->
        {ok, Pid} = kylix_flash:connect(url(Port, "/chat/1"), fun ?MODULE:canal/1, #{args => #{first => "first"}}),
        [Pid ! {say, M} || M <- [#{a => 1}, {binary, "xy"}, "bye"]],
        {[T || T <- traces(300), element(1, T) in [text, binary, closed]], is_process_alive(Pid)} end)},
    {"the protocol and the headers", {{canal, "/chat/1", "v2"}, {feed, "Bearer x"}}, () -> with(#{}, fun(Port) ->
        {ok, A} = kylix_flash:connect(url(Port, "/chat/1?token=1"), fun ?MODULE:canal/1, #{protocols => ["v1", "v2"]}),
        {ok, B} = kylix_flash:connect(url(Port, "/feed"), fun ?MODULE:canal/1, #{headers => [{"Authorization", "Bearer x"}]}),
        R = {receive {trace, {canal, A, P, V}} -> {canal, P, V} end, receive {trace, {feed, _, H}} -> {feed, H} end}, [Pid ! stop || Pid <- [A, B]], _ = traces(300), R end)},
    {"what does not open", [{error, {status, 403}}, {error, {status, 404}}, {error, {status, 200}}, {error, econnrefused}], () -> with(#{}, fun(Port) ->
        [kylix_flash:connect(url(P, Path), fun ?MODULE:canal/1) || {P, Path} <- [{Port, "/chat/0"}, {Port, "/none"}, {Port, "/health"}, {1, "/"}]] end)},
    {"the client ends, or fails", {[{closed, done, 0}], [{closed, {error, oops}, 0}]}, () -> with(#{}, fun(Port) ->
        One = fun(What) -> {ok, Pid} = kylix_flash:connect(url(Port, "/chat/1"), fun ?MODULE:canal/1), Pid ! What, [T || T <- traces(300), element(1, T) in [closed, text]] end,
        {One(stop), One(crash)} end)},
    {"a client that does not read for a while", {[{text, "a!"}], true, [{text, "b!"}, {text, "c!"}]}, () -> with(#{}, fun(Port) ->
        {ok, Pid} = kylix_flash:connect(url(Port, "/chat/1"), fun ?MODULE:canal/1, #{ping => 50}), Texts = fun() -> [T || {text, _} = T <- traces(200)] end,
        Pid ! {say, "a"}, Pid ! pause, A = Texts(), [Pid ! {say, T} || T <- ["b", "c"]], B = Texts(), Pid ! resume, C = Texts(), Pid ! stop, _ = traces(200), {A, length(B) < 2, B ++ C} end)},
    {"the server is gone", [{closed, gone, 0}], () -> with(#{}, fun(Port) ->
        {ok, _} = kylix_flash:connect(url(Port, "/feed"), fun ?MODULE:canal/1), receive {trace, {feed, P, _}} -> P ! drop end, [T || {closed, _, _} = T <- traces(500)] end)},
    {"it opens again", {true, "again!"}, () -> with(#{}, fun(Port) ->
        {ok, Pid} = kylix_flash:connect(url(Port, "/feed"), fun ?MODULE:canal/1, #{retry => 50}),
        [receive {trace, {feed, P, _}} -> P ! drop after 3000 -> error(not_again) end || _ <- [1, 2]],
        receive {trace, {feed, _, _}} -> ok after 3000 -> error(not_again) end, R = is_process_alive(Pid), unlink(Pid), exit(Pid, kill), _ = traces(300),
        {ok, Other} = kylix_flash:connect(url(Port, "/chat/1"), fun ?MODULE:canal/1, #{retry => 50, args => #{first => "again"}}),
        A = receive {trace, {text, T}} -> T after 3000 -> none end, Other ! stop, _ = traces(300), {R, A} end)},
    {"no answer to the pings", [{closed, gone, 0}], fun() ->
        {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]), {ok, Port} = inet:port(L), Me = self(),
        Mute = spawn_link(fun() -> {ok, S} = gen_tcp:accept(L), Head = head(S, ""), [_, Rest] = binary:split(Head, "sec-websocket-key: "), [Key, _] = binary:split(Rest, "\r\n"),
            ok = gen_tcp:send(S, ["HTTP/1.1 101 Switching Protocols\r\nconnection: upgrade\r\nupgrade: websocket\r\nsec-websocket-accept: ", cow_ws:encode_key(Key), "\r\n\r\n"]), Me ! open, receive stop -> ok end end),
        {ok, _} = kylix_flash:connect(url(Port, "/"), fun ?MODULE:canal/1, #{ping => 100}), receive open -> ok end,
        R = [T || {closed, _, _} = T <- traces(1000)], Mute ! stop, gen_tcp:close(L), R end},
    %% The extension is only used if both want it. A few bytes that become more than a message may have end the connection.
    {"compression", {[false, true], {binary, 500001}, {closed, 1}}, () -> begin
        Ask = fun(Port) -> {S, Head} = open(Port, "/chat/1", "Sec-WebSocket-Extensions: permessage-deflate\r\n"), gen_tcp:close(S), _ = traces(100), binary:match(Head, "permessage-deflate") =/= nomatch end,
        No = with(#{}, Ask),
        with(#{compress => true}, fun(Port) ->
            Is = Ask(Port),
            {ok, Pid} = kylix_flash:connect(url(Port, "/chat/1"), fun ?MODULE:canal/1, #{compress => true}),
            Pid ! {say, {binary, binary:copy("x", 500000)}}, Back = receive {trace, {binary, _} = B} -> B after 3000 -> none end, _ = traces(100),
            Pid ! {say, {binary, binary:copy("x", 5000000)}}, Ends = receive {trace, {closed, _, N}} -> {closed, N}; {trace, {binary, _}} -> taken after 3000 -> open end, _ = traces(200),
            {[No, Is], Back, Ends} end) end},
    %% 32 MB each way. Who hears slowly makes the other wait, and little is in the memory.
    {"a slow side makes the other wait", {{feed, 33554432}, true, {binary, 512}, true}, () -> with(#{}, fun(Port) ->
        {ok, Pid} = kylix_flash:connect(url(Port, "/feed"), fun ?MODULE:canal/1),
        Pid ! {pour, [{unfold, fun(0) -> done; (I) -> {{binary, binary:copy("w", 65536)}, I - 1} end, 512}]},
        Most = most(fun W(M) -> receive {trace, {poured, done}} -> M after 20 -> W(max(M, erlang:memory(binary))) end end),
        Pid ! stop, Fed = receive {trace, {feed, done, N}} -> N after 5000 -> none end, _ = traces(100),
        {ok, _} = kylix_flash:connect(url(Port, "/feed?n=512"), fun ?MODULE:canal/1),
        In = most(fun W(M) -> receive {trace, {closed, done, 512}} -> M after 20 -> W(max(M, erlang:memory(binary))) end end),
        {{feed, Fed}, Most < 20000000, {binary, length([x || {binary, 65536} <- traces(100)])}, In < 20000000} end)},
    {"over TLS, and a certificate of no one", {{text, "safe!"}, true}, fun() ->
        with(#{tls => #{cert => "web/cert.pem", key => "web/key.pem"}}, fun(Port) ->
            Url = ["wss://localhost:", integer_to_list(Port), "/chat/1"],
            {ok, Pid} = kylix_flash:connect(Url, fun ?MODULE:canal/1, #{tls => #{cacertfile => "web/cert.pem"}, args => #{first => "safe"}}),
            A = receive {trace, {text, T}} -> {text, T} after 3000 -> none end, Pid ! stop, _ = traces(300),
            No = kylix_flash:connect(Url, fun ?MODULE:canal/1, #{tls => #{cacerts => []}}), {A, case No of {error, {tls_alert, {unknown_ca, _}}} -> true; _ -> No end} end) end}].

-spec module(charlist()) -> ok.
module(Text) ->
    {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list([Text, " "])),
    Forms = (fun Split(Ts) -> case lists:splitwith(T -> element(1, T) !== dot, Ts) of {F, [Dot | More]} -> {ok, Form} = erl_parse:parse_form(F ++ [Dot]), [Form | Split(More)]; {[], []} -> [] end end)(Tokens),
    {ok, M, Beam} = compile:forms(Forms), {module, M} = code:load_binary(M, ~s"none", Beam), ok.
-spec most(fun((non_neg_integer()) -> non_neg_integer())) -> non_neg_integer().
most(F) -> F(0).
-spec url(inet:port_number(), binary()) -> iodata().
url(Port, Path) -> ["ws://127.0.0.1:", integer_to_list(Port), Path].

%% TLS 1.3 does not take the defaults of this function.
-spec chain([tuple()]) -> map().
chain(More) -> P = [{digest, sha256}, {key, {namedCurve, secp256r1}}], #{root => P, intermediates => [], peer => P ++ More}.
-spec with(map(), fun((inet:port_number()) -> R)) -> R when R :: term().
with(Options, F) ->
    {ok, Port} = kylix_flash:run(kylix_web_test, maps:merge(#{port => 0, ip => {127, 0, 0, 1}, secret => "0123456789abcdef", templates => "web"}, Options)),
    try F(Port) after kylix_flash:stop(kylix_flash) end.
-spec connect(inet:port_number(), binary()) -> gen_tcp:socket().
connect(Port, Path) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(S, ["GET ", Path, " HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"]),
    S.
-spec get_status(inet:port_number(), binary()) -> closed | binary().
get_status(Port, Path) -> S = connect(Port, Path), get_status_of(read(() -> gen_tcp:recv(S, 0, 3000))).
-spec ssl_get(ssl:sslsocket(), binary()) -> binary().
ssl_get(S, Path) -> ok = ssl:send(S, ["GET ", Path, " HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"]), read(() -> ssl:recv(S, 0, 3000)).
-spec get_status_of(binary()) -> closed | binary().
get_status_of("") -> closed;
get_status_of(<<"HTTP/1.1 ", Status:3/binary, _/binary>>) -> Status.
-spec read(fun(() -> {ok, binary()} | {error, atom()})) -> binary().
read(Recv) -> case Recv() of {ok, Data} -> <<Data/binary, (read(Recv))/binary>>; {error, _} -> "" end.
-spec count(gen_tcp:socket(), non_neg_integer()) -> non_neg_integer().
count(S, N) -> case gen_tcp:recv(S, 0, 3000) of {ok, D} -> count(S, N + byte_size(D)); {error, closed} -> N end.
