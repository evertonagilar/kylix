%% The routes beside their functions, and the methods of the request and of the answer. On Kylix and on the official Erlang.
-module(kylix_web_test).
-export([run/0, index/1, item/1, health/1, near/1, only/1, given/1, page/1, me/1, enter/1, list/1, thing/1, old/1, gate/1, stamp/2, told/1, parts/1, slow/1]).
-before(gate).
-after(stamp).
-errorhandler({410, gone}).
-export([gone/1, flow/1, live/1, upload/1, quiet/1, big/1]).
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

%% Events. Those of the module, that here only act on the requests that say so
gate(Req) ->
    case Req.header("x-gate") of
        undefined -> ok;
        ~"closed" -> {401, ~"closed"};
        ~"abort" -> Req.abort(403);
        ~"crash" -> error(oops);
        More -> {ok, Req#{more => More}}
    end.
stamp(Response, Req) -> Req.header("x-stamp") === undefined ? Response : Response.add_header("X-Stamp", [integer_to_binary(Response.status), " ", Req?.more ?? "none"]).

told(Req) get "/told" -> trace(told), [~"told ", Req.more].
-spec told.before(request()) -> ok | {ok, request()} | response().
told.before(#{query := #{~"stop" := _}}) -> trace(stop), {403, ~"stopped"};
told.before(Req) when Req.path === ~"/told"; Req.path === ~"/none" -> trace(before), Req?.more === undefined ? {ok, Req#{more => ~"by before"}} : ok.
told.after(Response, Req) -> trace('after'), Req.query?."crash" === undefined ? Response.add_header("X-Told", "1") : error(oops).
told.close(Reason, Req) -> trace({Reason, Req.more}).

%% A body in parts, that may fail or never end
parts(#{query := Q}) get "/parts" -> kylix_flash:stream(part(1, Q?."how" ?? ~"end")).
parts.close(Reason, Req) -> trace({Reason, Req.path}).
part(3, ~"fail") -> fun() -> error(broken) end;
part(3, ~"end") -> fun() -> done end;
part(N, How) -> fun() -> timer:sleep(How === ~"long" ? 20 : 0), {integer_to_binary(N), part(N + 1, How)} end.

slow(#{query := #{~"ms" := Ms}}) get "/slow" -> timer:sleep(Ms.to_integer()), ~"done".
slow.close(Reason, _) -> trace({slow, Reason}).
gone(Req) -> ~"gone ".then(T -> <<T/binary, (Req.path)/binary>>).

%% Streams
flow(_) get "/flow" -> {stream, [{list, [~"a", "b", ~"c"]}, {map, X -> [X, "\n"]}]}.
flow.close(Reason, _) -> trace({flow, Reason}).
live(#{query := Q}) get "/live" -> {events, [{list, [~"one", ~"two\nlines", #{n => 1}]}] ++ [{map, fun(X) when is_map(X) -> error(broken); (X) -> X end} || is_map_key(~"fail", Q)]}.
quiet(_) get "/quiet" -> {stream, [{inbox, () -> ok, _ -> ignore}]}.
quiet.close(Reason, _) -> trace({quiet, Reason}).
big(_) get "/big" -> {200, [{~"Content-Type", ~"a/b"}], {stream, [{unfold, fun(0) -> done; (N) -> {binary:copy(~"x", 65536), N - 1} end, 800}]}}.
upload(Req) post "/upload" ->
    {ok, {Size, Sum}} = kylix_stream:fold(Req.incoming(), fun(B, {N, C}) -> {N + byte_size(B), erlang:crc32(C, B)} end, {0, 0}),
    {json, [Size, Sum]};
upload(Req) put -> _ = Req.body(), kylix_stream:to_list(Req.incoming()).

trace(What) -> web_test ! {trace, What}.
traces(Ms) -> receive {trace, W} -> [W | traces(Ms)] after Ms -> [] end.


run() ->
    logger:set_primary_config(level, none),
    register(web_test, self()),
    _ = file:make_dir("web"),
    ok = file:write_file("web/web.html", ~"<p>{{Name}}</p>"),
    Tests = tests() ++ case code:ensure_loaded(cowboy) of {module, _} -> network(); _ -> io:format("  no cowboy: only the tests without network~n"), [] end,
    Failed = [begin io:format("  FAILED ~ts: ~tp~n    and not ~tp~n", [Name, Got, Want]), Name end || {Name, Want, F} <- Tests, Got <- [try F() catch C:R:St -> {C, R, St} end], Got !== Want],
    io:format("web: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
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
    {"from json", {#{~"a" => [1, null]}, unexpected_end}, () -> {~"{\"a\": [1, null]}".from_json(), try ~"[1,".from_json() catch error:E -> E end}},
    {"before and after of the module", [{~"200", [~"200 none"]}, {~"401", [~"401 none"]}, {~"403", [~"403 none"]}, {~"500", [~"500 none"]}, {~"401", [~"401 none"]}, {~"405", [~"405 none"]}],
        () -> [event(M, P, G) || {M, P, G} <- [{"GET", "/health", []}, {"GET", "/health", "closed"}, {"GET", "/health", "abort"}, {"GET", "/health", "crash"}, {"GET", "/nothing", "closed"}, {"POST", "/health", []}]]},
    {"the events of a function, in order", {{~"200", ~"told by before"}, [before, told, 'after', {done, ~"by before"}]}, () -> {ask("GET", "/told"), traces(50)}},
    {"what before adds", {{~"200", ~"told x"}, [before, told, 'after', {done, ~"x"}]}, () -> {ask("GET", "/told", [{"x-gate", "x"}]), traces(50)}},
    {"before gives the answer", {{~"403", ~"stopped"}, [stop, 'after']}, fun() -> A = ask("GET", "/told?stop=1", [{"x-gate", "x"}]), {A, [W || W <- traces(50), is_atom(W)]} end},
    {"after fails", {~"500", [before, told, 'after', {done, ~"by before"}]}, () -> {element(1, ask("GET", "/told?crash=1")), traces(50)}},
    {"HEAD closes", {{~"200", ~""}, [before, told, 'after', {done, ~"by before"}]}, () -> {ask("HEAD", "/told"), traces(50)}},
    {"close after the last part", {{~"200", ~"12"}, [{done, ~"/parts"}]}, () -> {ask("GET", "/parts"), traces(50)}},
    {"close after a failure", {aborted, ~"12", [{{error, broken}, ~"/parts"}]}, fun() -> {A, _, _, B} = whole("GET", "/parts?how=fail", [], ~""), {A, B, traces(50)} end},
    {"a stream", {{~"200", ~"a\nb\nc\n"}, [{flow, done}], {~"200", ~""}}, fun() -> A = ask("GET", "/flow"), T = traces(50), {A, T, ask("HEAD", "/flow")} end},
    {"events", {~"200", ~"data: one\n\ndata: two\ndata: lines\n\ndata: {\"n\":1}\n\n"}, () -> ask("GET", "/live")},
    {"events that fail", aborted, () -> element(1, whole("GET", "/live?fail=1", [], ~""))},
    {"what comes in pieces", [{~"200", ~"[5,3421846044]"}, {~"200", ~"[0,0]"}, {~"500", true}], fun() -> _ = traces(50),
        [ask("POST", "/upload", [], ~"12345"), ask("POST", "/upload"), case ask("PUT", "/upload", [], ~"1") of {S, B} -> {S, B.contains(~"500")} end] end}].

event(Method, Path, Gate) ->
    {S, Hs, _} = whole(Method, Path, [{"x-stamp", "1"} | [{"x-gate", Gate} || Gate !== []]], ~""),
    {binary:part(S, 0, 3), values(~"X-Stamp", Hs)}.

%% With the server
network() -> [
    {"the client is gone", [{gone, ~"/parts"}], () -> with(#{}, fun(Port) ->
        S = connect(Port, "/parts?how=long"), {ok, _} = gen_tcp:recv(S, 0, 3000), ok = gen_tcp:close(S), receive {trace, W} -> [W] after 5000 -> none end end)},
    {"no answer in time", {~"503", ~"200", ~"200", [{slow, done}, {slow, done}]}, () -> with(#{timeout => 200}, fun(Port) ->
        {get_status(Port, "/slow?ms=5000"), get_status(Port, "/slow?ms=1"), get_status(Port, "/parts"), [T || {slow, _} = T <- traces(300)]} end)},
    %% The body has more than the limit to go out.
    {"the limit is not for the body", true, () -> with(#{timeout => 100}, fun(Port) ->
        S = connect(Port, "/parts?how=long"), Start = erlang:monotonic_time(millisecond), Read = fun Read() -> {ok, _} = gen_tcp:recv(S, 0, 3000), erlang:monotonic_time(millisecond) - Start > 400 orelse Read() end, R = Read(), gen_tcp:close(S), _ = traces(300), R end)},
    {"the headers of a quiet stream, and who leaves it", {~"200", [{quiet, gone}]}, () -> with(#{}, fun(Port) ->
        S = connect(Port, "/quiet"), {ok, D} = gen_tcp:recv(S, 0, 3000), ok = gen_tcp:close(S), {get_status_of(D), receive {trace, W} -> [W] after 5000 -> none end} end)},
    %% 50 MB each way, with little memory. Who reads late makes the server wait.
    {"a body larger than the memory, out", {true, true}, () -> with(#{}, fun(Port) ->
        S = connect(Port, "/big"), timer:sleep(300), Before = erlang:memory(binary), Size = count(S, 0), {Size > 52428800, Before < 20000000} end)},
    {"a body larger than the memory, in, and longer than the limit", {52428800, true}, () -> with(#{timeout => 200}, fun(Port) ->
        {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
        ok = gen_tcp:send(S, "POST /upload HTTP/1.1\r\nHost: h\r\nConnection: close\r\nContent-Length: 52428800\r\n\r\n"),
        Piece = binary:copy(~"y", 524288),
        Most = lists:max([begin ok = gen_tcp:send(S, Piece), timer:sleep(3), erlang:memory(binary) end || _ <- lists:seq(1, 100)]),
        [_, Body] = binary:split(read(() -> gen_tcp:recv(S, 0, 3000)), ~"\r\n\r\n"),
        [Size, _] = Body.from_json(), {Size, Most < 30000000} end)},
    {"HTTPS, and HTTP/2 for who asks for it", {~"200", true, {ok, ~"h2"}, {error, protocol_not_negotiated}}, fun() ->
        #{server_config := Server, client_config := Client} = public_key:pkix_test_data(#{server_chain => chain([{extensions, [{'Extension', {2, 5, 29, 17}, false, [{dNSName, "localhost"}]}]}]), client_chain => chain([])}),
        {'ECPrivateKey', Key} = proplists:get_value(key, Server),
        ok = file:write_file("web/key.pem", public_key:pem_encode([{'ECPrivateKey', Key, not_encrypted}])),
        ok = file:write_file("web/cert.pem", public_key:pem_encode([{'Certificate', D, not_encrypted} || D <- [proplists:get_value(cert, Server) | proplists:get_value(cacerts, Server)]])),
        {cacerts, Cas} = lists:keyfind(cacerts, 1, Client),
        with(#{tls => #{cert => "web/cert.pem", key => "web/key.pem"}}, fun(Port) ->
            Connect = fun(More) -> {ok, S} = ssl:connect("localhost", Port, [binary, {active, false}, {verify, verify_peer}, {cacerts, Cas} | More], 5000), S end,
            One = Connect([]), Two = Connect([{alpn_advertised_protocols, [~"h2", ~"http/1.1"]}]),
            Plain = ssl:negotiated_protocol(One),
            ok = ssl:send(One, "GET /enter/ana HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"),
            Answer = read(() -> ssl:recv(One, 0, 3000)),
            R = {get_status_of(ssl_get(Connect([]), "/health")), Answer.contains(~"; Secure"), ssl:negotiated_protocol(Two), Plain}, ssl:close(Two), R end) end},
    {"a certificate that is not there", {tls, "web/none.pem", enoent}, () -> try kylix_flash:run(kylix_web_test, #{port => 0, tls => #{cert => "web/none.pem", key => "web/key.pem"}}) catch error:E -> E end}].

%% TLS 1.3 does not take the defaults of this function.
chain(More) -> P = [{digest, sha256}, {key, {namedCurve, secp256r1}}], #{root => P, intermediates => [], peer => P ++ More}.
with(Options, F) ->
    {ok, Port} = kylix_flash:run(kylix_web_test, maps:merge(#{port => 0, ip => {127, 0, 0, 1}, secret => ~"0123456789abcdef", templates => "web"}, Options)),
    try F(Port) after kylix_flash:stop(kylix_flash) end.
connect(Port, Path) ->
    {ok, S} = gen_tcp:connect({127, 0, 0, 1}, Port, [binary, {active, false}]),
    ok = gen_tcp:send(S, ["GET ", Path, " HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"]),
    S.
get_status(Port, Path) -> S = connect(Port, Path), get_status_of(read(() -> gen_tcp:recv(S, 0, 3000))).
ssl_get(S, Path) -> ok = ssl:send(S, ["GET ", Path, " HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"]), read(() -> ssl:recv(S, 0, 3000)).
get_status_of(<<"HTTP/1.1 ", Status:3/binary, _/binary>>) -> Status.
read(Recv) -> case Recv() of {ok, Data} -> <<Data/binary, (read(Recv))/binary>>; {error, _} -> ~"" end.
count(S, N) -> case gen_tcp:recv(S, 0, 3000) of {ok, D} -> count(S, N + byte_size(D)); {error, closed} -> N end.
