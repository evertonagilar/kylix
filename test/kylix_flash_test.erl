%% The web framework of lib/. Runs on Kylix and on the official Erlang; the tests of the network need
%% Cowboy in the code path.
-module(kylix_flash_test).
-export([run/0]).
-export([index/1, show/1, slug/1, file/1, form/1, data/1, login/1, who/1, logout/1, gone/1, crash/1, page/1, link/1, dir/1, count/1, made/1, old/1, own_404/1, big/1, hello/1]).
-export([init/2, only/1]).

-route({"/", [get, post], index}).
-route({"/item/<int:id>", [get, put, delete], show}).
-route({"/item/<name>", [get], slug}).
-route({"/item/new", [get], hello}).
-route({"/files/<path:p>", [get], file}).
-route({"/form", [post], form}).
-route({"/data", [post], data}).
-route({"/login/<who>", [get], login}).
-route({"/who", [get], who}).
-route({"/logout", [get], logout}).
-route({"/gone", [get], gone}).
-route({"/crash", [get], crash}).
-route({"/page", [get], page}).
-route({"/link", [get], link}).
-route({"/dir/", [get], dir}).
-route({"/count", [get], count}).
-route({"/made", [post], made}).
-route({"/old", [get], old}).
-route({"/only", [get], only}).
-route({"/big", [post], big}).
-errorhandler({404, own_404}).

-define(F, kylix_flash).
-define(KEY, <<"a secret of 16 or more">>).

index(#{method := M, query := Q}) -> [M, " é ", maps:get(<<"q">>, Q, <<"none">>)].
show(#{method := M, args := #{id := Id}}) -> #{method => M, id => Id + 1}.
only(#{method := <<"GET">>}) -> <<"only">>.
slug(#{args := #{name := N}}) -> ["slug ", N].
hello(_) -> <<"new">>.
file(#{args := #{p := P}}) -> P.
form(Req) -> maps:get(<<"a">>, ?F:form(Req), <<"no a">>).
data(Req) -> #{got => ?F:json_body(Req)}.
login(#{args := #{who := W}}) -> ?F:set_session(?F:redirect(?F:url_for(who)), #{who => W}).
who(Req) -> maps:get(<<"who">>, ?F:session(Req), <<"nobody">>).
logout(_) -> ?F:set_session(<<"bye">>, #{}).
gone(_) -> ?F:abort(410).
crash(_) -> error(oops).
page(#{query := Q}) -> ?F:render(page, #{title => maps:get(<<"t">>, Q, <<>>), items => [<<"<b>">>, <<"é"/utf8>>]}).
link(_) -> lists:join(" ", [?F:url_for(show, #{id => 3}), ?F:url_for(slug, #{name => <<"a/b é"/utf8>>, q => <<"x y">>}), ?F:url_for(file, #{p => <<"a/b c">>}), ?F:url_for(static, #{filename => <<"s.css">>})]).
dir(_) -> <<"dir">>.
count(_) -> ?F:events(fun(4) -> stop; (N) -> {integer_to_binary(N), N + 1} end, 1).
made(_) -> {201, [{<<"X-A">>, <<"1">>}], #{ok => true}}.
old(_) -> ?F:delete_cookie(?F:set_cookie(<<"x">>, "a", "1", #{max_age => 5, secure => true, same_site => strict, domain => "h"}), "b").
big(Req) -> integer_to_binary(byte_size(?F:body(Req))).
%% A handler of Cowboy, that does not go through the framework
init(Req, S) -> {ok, cowboy_req:reply(200, #{}, [S, " ", cowboy_req:binding(id, Req)], Req), S}.
own_404(#{path := P}) -> ["nothing at ", P].

run() ->
    logger:set_primary_config(level, none),
    file:make_dir("flash"), file:make_dir("flash/static"),
    ok = file:write_file("flash/page.html", <<"<h1>{{ title }}</h1>{% for i in items %}<li>{{ i }}{% endfor %}">>),
    ok = file:write_file("flash/static/s.css", binary:copy(<<"0123456789">>, 20000)),
    Net = case code:ensure_loaded(cowboy) of {module, _} -> [network, handlers, big_bodies, continue, client_leaves, cut_answers]; _ -> io:format("  no cowboy: only the tests without network~n"), [] end,
    Tests = [routes, methods, answers, bodies, templates, session, cookies, static, streams, environ, server_rules, status_and_headers, exc_info, lengths, closing, input, validator, middleware | Net],
    Failed = [T || T <- Tests, not try t(T), io:format("  ok ~p~n", [T]), true
                                   catch C:R:St -> io:format("  FAILED ~p: ~p~n", [T, {C, R, St}]), false end],
    io:format("flash: ~p of ~p passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(length(Failed)).

%% A module whose functions show the template of this name
module(Name, Attributes, Functions) ->
    {ok, Name, Beam} = compile:forms([{attribute, 1, module, Name}, {attribute, 1, export, [{F, 1} || {F, _} <- Functions]} | Attributes]
        ++ [begin {ok, Ts, _} = erl_scan:string(atom_to_list(F) ++ "(_) -> kylix_flash:render(" ++ T ++ ", #{})."), {ok, Form} = erl_parse:parse_form(Ts), Form end || {F, T} <- Functions]),
    {module, Name} = code:load_binary(Name, atom_to_list(Name), Beam),
    Name.

%% Everything goes through the validator too.
app() -> app(#{}).
app(O) -> ?F:validator(?F:wsgi(?MODULE, maps:merge(#{secret => ?KEY, templates => "flash", static => "flash/static"}, O))).
get(App, Path) -> get(App, Path, []).
get(App, Path, Hs) -> ?F:request(App, "GET", Path, Hs, <<>>).
value(N, Hs) -> proplists:get_value(N, Hs).
body(App, Path) -> {<<"200 OK">>, _, B} = get(App, Path), B.
bad(F) -> try F() of X -> {no_error, X} catch error:{wsgi, T} -> iolist_to_binary(T) end.

t(routes) ->
    A = app(),
    <<"GET é none"/utf8>> = body(A, "/"), <<"GET é a b"/utf8>> = body(A, "/?q=a+b&q=2"),
    <<"slug x y">> = body(A, "/item/x%20y"), <<"new">> = body(A, "/item/new"), <<"slug -1">> = body(A, "/item/-1"),
    #{<<"id">> := 8} = json:decode(body(A, "/item/7")),
    <<"a/b/c">> = body(A, "/files/a/b/c"),
    [{<<"404 Not Found">>, _, B} = get(A, P) || {P, B} <- [{"/no", <<"nothing at /no">>}, {"/item/", <<"nothing at /item/">>}, {"/files", <<"nothing at /files">>}, {"/item/1/2", <<"nothing at /item/1/2">>}, {"/who/", <<"nothing at /who/">>}]],
    {<<"308 Permanent Redirect">>, H, _} = get(A, "/dir?a=1"), <<"/dir/?a=1">> = value(<<"Location">>, H),
    <<"/item/3 /item/a%2Fb%20%C3%A9?q=x+y /files/a/b%20c /static/s.css">> = body(A, "/link"),
    {'EXIT', _} = catch_(fun() -> ?F:wsgi(lists) , ?F:wsgi(no_such_module) end);

t(methods) ->
    A = app(),
    {<<"405 Method Not Allowed">>, H, _} = ?F:request(A, "POST", "/item/1", [], <<>>), <<"DELETE, GET, HEAD, OPTIONS, PUT">> = value(<<"Allow">>, H),
    {<<"200 OK">>, Ho, <<>>} = ?F:request(A, "OPTIONS", "/item/1", [], <<>>), <<"DELETE, GET, HEAD, OPTIONS, PUT">> = value(<<"Allow">>, Ho),
    {<<"200 OK">>, Hg, G} = get(A, "/item/x"),
    {<<"200 OK">>, Hg, <<>>} = ?F:request(A, "HEAD", "/item/x", [], <<>>), true = value(<<"Content-Length">>, Hg) =:= integer_to_binary(byte_size(G)),
    {<<"200 OK">>, _, <<>>} = ?F:request(A, "HEAD", "/only", [], <<>>),
    #{<<"method">> := <<"PUT">>} = json:decode(element(3, ?F:request(A, "PUT", "/item/1", [], <<>>)));

t(answers) ->
    A = app(),
    {<<"201 Created">>, H, <<"{\"ok\":true}">>} = ?F:request(A, "POST", "/made", [], <<>>),
    <<"1">> = value(<<"X-A">>, H), <<"application/json">> = value(<<"Content-Type">>, H), <<"11">> = value(<<"Content-Length">>, H),
    {<<"410 Gone">>, _, _} = get(A, "/gone"),
    {<<"500 Internal Server Error">>, _, E} = get(A, "/crash"), nomatch = binary:match(E, <<"oops">>),
    {<<"400 Bad Request">>, _, _} = get(A, "/?a=%zz"),
    %% A text is no HTML, what the user sent neither.
    {<<"200 OK">>, T, _} = get(A, "/?q=%3Cscript%3E"), <<"text/plain; charset=utf-8">> = value(<<"Content-Type">>, T), <<"nosniff">> = value(<<"X-Content-Type-Options">>, T),
    {<<"200 OK">>, P, _} = get(app(#{templates => "flash"}), "/page"), <<"text/html; charset=utf-8">> = value(<<"Content-Type">>, P);

t(bodies) ->
    A = app(#{max_content_length => 100}),
    Post = fun(P, T, B) -> {S, _, R} = ?F:request(A, "POST", P, [{"Content-Type", T}], B), {S, R} end,
    {<<"200 OK">>, <<"1 é"/utf8>>} = Post("/form", "application/x-www-form-urlencoded; charset=utf-8", <<"b=2&a=1+%C3%A9&a=3">>),
    {<<"200 OK">>, <<"no a">>} = Post("/form", "application/x-www-form-urlencoded", <<>>),
    {<<"415", _/binary>>, _} = Post("/form", "text/plain", <<"a=1">>),
    {<<"200 OK">>, <<"{\"got\":[1,null]}">>} = Post("/data", "application/json", <<"[1, null]">>),
    {<<"400", _/binary>>, _} = Post("/data", "application/json", <<"[1,">>),
    {<<"200 OK">>, <<"100">>} = Post("/big", "a/b", binary:copy(<<"x">>, 100)),
    {<<"413", _/binary>>, _} = Post("/big", "a/b", binary:copy(<<"x">>, 101));

t(templates) ->
    Want = <<"<h1>&lt;i a=&#34;1&#34;&gt;&amp;&#39;</h1><li>&lt;b&gt;<li>é"/utf8>>,
    Path = "/page?t=<i%20a=\"1\">%26'",
    Want = body(app(), Path),
    %% The module of the templates of a module that declares a folder is the one that is used
    [ok = file:write_file("flash/" ++ N, T) || {N, T} <- [{"base.html", "[{% block b %}{% endblock %}]"}, {"in.txt", "{{ request.method }} {{ request.path }} {{ request.args.t }} {{ request.endpoint }}"}]],
    ok = filelib:ensure_path("flash/a"),
    ok = file:write_file("flash/a/c.html", "{% extends 'base.html' %}{% block b %}{{ url_for('show', id=3, q='<') }} {{ url_for('kylix_flash_test.who') }} {{ url_for('static', filename='css/a.css') }}{% endblock %}"),
    Web = module(flash_site, [{attribute, 1, templates, "flash"}, {attribute, 1, route, [{"/c", [get], c}, {"/t", [get], t}]}],
        [{c, "<<\"a/c.html\">>"}, {t, "<<\"in.txt\">>"}]),
    Both = fun(O) -> ?F:validator(?F:wsgi([Web, ?MODULE], O)) end,
    Page = <<"[/item/3?q=%3C /who /static/css/a.css]">>,
    Page = body(Both(#{static => "flash/static"}), "/c"),
    %% Behind a proxy, that takes the prefix away or not
    Under = Both(#{static => "flash/static", prefix => "/klink"}),
    [<<"[/klink/item/3?q=%3C /klink/who /klink/static/css/a.css]">> = body(Under, P) || P <- ["/c", "/klink/c"]],
    {<<"404", _/binary>>, _, _} = get(Under, "/klinkc"),
    %% What is not HTML is not escaped, and is not shown as HTML
    {_, Text, <<"GET /t <b> t">>} = get(Both(#{}), "/t?t=<b>"), <<"text/plain; charset=utf-8">> = value(<<"Content-Type">>, Text),
    %% A change is in the next page
    Site = Both(#{static => "flash/static"}),
    ok = file:write_file("flash/base.html", "({% block b %}{% endblock %})"), <<"(/item", _/binary>> = body(Site, "/c"),
    ok = file:write_file("flash/base.html", "{% if %}"), {<<"500", _/binary>>, _, _} = get(Site, "/c"),
    {error, {template, <<"base.html:1:7: expected", _/binary>>}} = try Both(#{}) catch error:E -> {error, E} end,
    ok = file:write_file("flash/base.html", "<{% block b %}{% endblock %}>"),
    ok = ?F:compile_templates("flash", flash_site_templates, "."),
    ok = file:write_file("flash/base.html", "not read"),
    Ready = Both(#{static => "flash/static"}), <<"</item", _/binary>> = body(Ready, "/c"),
    ok = file:write_file("flash/base.html", "[{% block b %}{% endblock %}]"),
    ok = file:delete("flash_site_templates.beam"), code:purge(flash_site_templates), code:delete(flash_site_templates),
    {error, {declared_twice, templates, flash_site, flash_site}} = try ?F:wsgi([Web, Web], #{}) catch error:E2 -> {error, E2} end;

t(session) ->
    A = app(),
    Cookie = fun(Hs) -> [C | _] = binary:split(value(<<"Set-Cookie">>, Hs), <<";">>), C end,
    {<<"302 Found">>, H, _} = get(A, "/login/ana%3Db"), <<"/who">> = value(<<"Location">>, H),
    {_, _} = binary:match(value(<<"Set-Cookie">>, H), <<"; Path=/; Max-Age=2678400; HttpOnly; SameSite=Lax">>),
    C = Cookie(H), Who = fun(App, V) -> element(3, get(App, "/who", [{"Cookie", ["z=1; ", V]}])) end,
    <<"ana=b">> = Who(A, C), <<"nobody">> = body(A, "/who"),
    %% Any byte changed, and signatures of another key
    <<"session=", V/binary>> = C,
    [<<"nobody">> = Who(A, [<<"session=">>, binary:part(V, 0, I), case binary:at(V, I) of $A -> $B; _ -> $A end, binary:part(V, I + 1, byte_size(V) - I - 1)]) || I <- lists:seq(0, byte_size(V) - 2)],
    [<<"nobody">> = Who(A, ["session=", X]) || X <- ["", ".", "..", "a.b.c", "a.1.", [V, ".x"]]],
    New = <<"another secret, newer">>,
    <<"ana=b">> = Who(app(#{secret => [New, ?KEY]}), C), <<"nobody">> = Who(app(#{secret => New}), C),
    timer:sleep(1100), <<"nobody">> = Who(app(#{session_lifetime => 0}), C),
    {_, Hs, _} = get(app(#{cookie_secure => true}), "/login/x"), {_, _} = binary:match(value(<<"Set-Cookie">>, Hs), <<"; Secure">>),
    {_, Ho, _} = get(A, "/logout"), {_, _} = binary:match(value(<<"Set-Cookie">>, Ho), <<"Max-Age=0">>),
    {<<"500", _/binary>>, _, _} = get(app(#{secret => []}), "/login/x"),
    S = ?F:sign([?KEY], <<"one">>, <<"d">>), {ok, <<"d">>} = ?F:unsign([?KEY], <<"one">>, 9, S), error = ?F:unsign([?KEY], <<"two">>, 9, S),
    {'EXIT', _} = catch_(fun() -> ?F:wsgi(?MODULE, #{secret => <<"short">>}) end);

t(cookies) ->
    {_, H, _} = get(app(), "/old"),
    [<<"a=1; Path=/; Domain=h; Max-Age=5; Secure; SameSite=Strict">>, <<"b=; Path=/; Max-Age=0">>] = [V || {<<"Set-Cookie">>, V} <- H],
    [{'EXIT', _} = catch_(fun() -> ?F:set_cookie(<<>>, "a", V) end) || V <- ["a;b", "a\r\nb", "a b", <<"é"/utf8>>]],
    [{'EXIT', _} = catch_(fun() -> ?F:set_cookie(<<>>, N, "v", O) end) || {N, O} <- [{"a=b", #{}}, {"a", #{path => "/; HttpOnly"}}, {"a", #{domain => "h\r\nX: 1"}}]],
    {200, _, {Next, _}} = ?F:events(fun(1) -> stop; (0) -> {<<"a\rdata: b\r\nc\n">>, 1} end, 0), {<<"data: a\ndata: data: b\ndata: c\ndata: \n\n">>, _} = Next();

t(static) ->
    A = app(),
    ok = file:write_file("flash/static/small.css", <<"body{color:red}">>),
    ok = file:write_file("flash/static/img.png", binary:copy(<<137,80,78,71,13,10,26,10>>, 512)),
    try
        {<<"200 OK">>, H, B} = get(A, "/static/s.css"), 200000 = byte_size(B), <<"200000">> = value(<<"Content-Length">>, H), <<"text/css; charset=utf-8">> = value(<<"Content-Type">>, H),
        undefined = value(<<"Content-Encoding">>, H), <<"Accept-Encoding">> = value(<<"Vary">>, H),
        {<<"304 Not Modified">>, H304, <<>>} = get(A, "/static/s.css", [{"If-None-Match", value(<<"ETag">>, H)}]),
        <<"Accept-Encoding">> = value(<<"Vary">>, H304),
        {<<"200 OK">>, H, <<>>} = ?F:request(A, "HEAD", "/static/s.css", [], <<>>),
        %% With Accept-Encoding: gzip
        {<<"200 OK">>, Hgz, Bgz} = get(A, "/static/s.css", [{"Accept-Encoding", "deflate, gzip"}]),
        <<"gzip">> = value(<<"Content-Encoding">>, Hgz), <<"Accept-Encoding">> = value(<<"Vary">>, Hgz),
        true = value(<<"ETag">>, Hgz) =/= value(<<"ETag">>, H),
        true = byte_size(Bgz) < byte_size(B),
        B = zlib:gunzip(Bgz),
        true = value(<<"Content-Length">>, Hgz) =:= integer_to_binary(byte_size(Bgz)),
        {<<"304 Not Modified">>, Hgz304, <<>>} = get(A, "/static/s.css", [{"Accept-Encoding", "gzip"}, {"If-None-Match", value(<<"ETag">>, Hgz)}]),
        <<"gzip">> = value(<<"Content-Encoding">>, Hgz304), <<"Accept-Encoding">> = value(<<"Vary">>, Hgz304),
        %% Plain ETag does not match gzip response
        {<<"200 OK">>, _, Bgz} = get(A, "/static/s.css", [{"Accept-Encoding", "gzip"}, {"If-None-Match", value(<<"ETag">>, H)}]),
        %% HEAD with gzip returns identical headers and empty body
        {<<"200 OK">>, Hgz, <<>>} = ?F:request(A, "HEAD", "/static/s.css", [{"Accept-Encoding", "gzip"}], <<>>),
        %% gzip;q=0 refused (even with *;q=1)
        {<<"200 OK">>, Hq0, B} = get(A, "/static/s.css", [{"Accept-Encoding", "gzip;q=0, *;q=1"}]),
        undefined = value(<<"Content-Encoding">>, Hq0), <<"Accept-Encoding">> = value(<<"Vary">>, Hq0),
        %% Small file (< 1 KB) and non-text file (.png) are not compressed
        {<<"200 OK">>, Hsm, <<"body{color:red}">>} = get(A, "/static/small.css", [{"Accept-Encoding", "gzip"}]),
        undefined = value(<<"Content-Encoding">>, Hsm),
        {<<"200 OK">>, Hpng, _} = get(A, "/static/img.png", [{"Accept-Encoding", "gzip"}]),
        undefined = value(<<"Content-Encoding">>, Hpng),
        [{<<"404", _/binary>>, _, _} = get(A, P) || P <- ["/static/../page.html", "/static/%2e%2e/page.html", "/static/..%2fpage.html", "/static//etc/passwd", "/static/", "/static/no", "/static/s.css%00", "/static/a\\b"]]
    after
        _ = file:delete("flash/static/img.png"),
        _ = file:delete("flash/static/small.css")
    end;

t(streams) ->
    {<<"200 OK">>, H, <<"data: 1\n\ndata: 2\n\ndata: 3\n\n">>} = get(app(), "/count"), <<"text/event-stream">> = value(<<"Content-Type">>, H);

t(environ) ->
    Me = self(),
    A = ?F:validator(fun(E, S) -> Me ! {env, E}, S(<<"200 OK">>, [{<<"Content-Type">>, <<"a/b">>}], undefined), [] end),
    {_, _, <<>>} = ?F:request(A, "POST", "/a%2Fb%20c?x=%20", [{"X-Two-Words", "1"}, {"x_two_words", "2"}, {"Content-Type", "t/u"}, {"Proxy", "evil"}], <<"abc">>),
    E = receive {env, X} -> X end,
    #{<<"REQUEST_METHOD">> := <<"POST">>, <<"SCRIPT_NAME">> := <<>>, <<"PATH_INFO">> := <<"/a/b c">>, <<"QUERY_STRING">> := <<"x=%20">>, <<"HTTP_X_TWO_WORDS">> := <<"1">>,
      <<"CONTENT_TYPE">> := <<"t/u">>, <<"CONTENT_LENGTH">> := <<"3">>, <<"wsgi.version">> := {1, 0}, <<"SERVER_PROTOCOL">> := <<"HTTP/1.1">>} = E,
    false = is_map_key(<<"HTTP_PROXY">>, E),
    %% What is not there is left out
    {_, _, _} = get(A, "/"), E2 = receive {env, Y} -> Y end, [] = [K || K <- [<<"CONTENT_TYPE">>, <<"CONTENT_LENGTH">>], is_map_key(K, E2)];

%% What the server does with applications that follow or break the rules, without the validator
t(server_rules) ->
    Get = fun(App) -> ?F:request(App, "GET", "/", [], <<>>) end, T = [{<<"Content-Type">>, <<"a/b">>}],
    %% The headers go only with the first part that is not empty
    {<<"201 Created">>, _, <<"x">>} = Get(fun(_, S) -> S(<<"200 OK">>, T, undefined), {fun() -> {<<>>, fun() -> S(<<"201 Created">>, T, {error, x, []}), {<<"x">>, fun() -> done end} end} end, fun() -> ok end} end),
    %% start_response may be called when the body is asked for
    {<<"200 OK">>, _, <<"x">>} = Get(fun(_, S) -> {fun() -> S(<<"200 OK">>, T, undefined), {<<"x">>, fun() -> done end} end, fun() -> ok end} end),
    {<<"200 OK">>, _, <<"abc">>} = Get(fun(_, S) -> W = S(<<"200 OK">>, T, undefined), W(<<"a">>), W(<<"b">>), [<<"c">>] end),
    [{<<"500", _/binary>>, _, _} = Get(App) || App <- [
        fun(_, _) -> [<<"x">>] end, fun(_, _) -> [] end, fun(_, _) -> error(x) end,
        fun(_, S) -> S(<<"200 OK">>, T, undefined), S(<<"200 OK">>, T, undefined), [] end,
        fun(_, S) -> S(<<"200 OK">>, T, undefined), ["text"] end,
        fun(_, S) -> S(<<"200 OK">>, T, undefined), not_a_body end]],
    {aborted, <<"200 OK">>, _, <<"a">>} = Get(fun(_, S) -> S(<<"200 OK">>, T, undefined), {fun() -> {<<"a">>, fun() -> error(x) end} end, fun() -> ok end} end);

t(status_and_headers) ->
    Try = fun(Status, Hs) -> {S, _, _} = ?F:request(fun(_, S) -> S(Status, Hs, undefined), [] end, "GET", "/", [], <<>>), S end,
    [<<"500 Internal Server Error">> = Try(S, []) || S <- ["200 OK", <<"200">>, <<"200 ">>, <<"200OK">>, <<"OK">>, <<"20 OK">>, <<"200  OK">>, <<"200 OK ">>, <<"200 OK\r\n">>, 200]],
    [<<"500 Internal Server Error">> = Try(<<"200 OK">>, Hs) || Hs <- [#{}, [{"a", <<"b">>}], [{<<"a">>, "b"}], [{<<"a:">>, <<"b">>}], [{<<"a b">>, <<"b">>}], [{<<>>, <<"b">>}], [{<<"a">>, <<"b\r\nc: d">>}], [{<<"a">>, <<0>>}]]
        ++ [[{N, <<"x">>}] || N <- [<<"Connection">>, <<"Keep-Alive">>, <<"Proxy-Authenticate">>, <<"Proxy-Authorization">>, <<"TE">>, <<"Trailers">>, <<"Transfer-Encoding">>, <<"UPGRADE">>]]],
    <<"999 Any é thing"/utf8>> = Try(<<"999 Any é thing"/utf8>>, [{<<"X-A">>, <<>>}]);

t(exc_info) ->
    T = [{<<"Content-Type">>, <<"a/b">>}], Exc = {error, broken, []},
    Get = fun(App) -> ?F:request(App, "GET", "/", [], <<>>) end,
    %% Before the headers are sent it replaces them; after, the error is raised again.
    {<<"500 Oh">>, _, <<"e">>} = Get(fun(_, S) -> S(<<"200 OK">>, T, undefined), S(<<"500 Oh">>, T, Exc), [<<"e">>] end),
    Me = self(),
    {aborted, <<"200 OK">>, _, <<"a">>} = Get(fun(_, S) -> W = S(<<"200 OK">>, T, undefined), W(<<"a">>), try S(<<"500 Oh">>, T, Exc) catch C:R -> Me ! {C, R}, error(R) end, [] end),
    receive {error, broken} -> ok after 0 -> error(not_raised) end;

t(lengths) ->
    App = fun(L, Body) -> fun(_, S) -> S(<<"200 OK">>, [{<<"Content-Type">>, <<"a/b">>} | [{<<"Content-Length">>, integer_to_binary(L)} || L =/= none]], undefined), Body end end,
    Get = fun(L, B) -> ?F:request(App(L, B), "GET", "/", [], <<>>) end, Len = fun({_, H, _}) -> value(<<"Content-Length">>, H) end,
    <<"3">> = Len(Get(none, [<<"abc">>])), undefined = Len(Get(none, [<<"a">>, <<"b">>])), <<"0">> = Len(Get(none, [])),
    {_, _, <<"abc">>} = Get(3, [<<"ab">>, <<"cd">>, <<"e">>]), {aborted, _, _, <<"ab">>} = Get(3, [<<"ab">>]),
    {<<"200 OK">>, _, <<>>} = ?F:request(App(3, []), "HEAD", "/", [], <<>>),
    {<<"204 No Content">>, [], <<>>} = ?F:request(fun(_, S) -> S(<<"204 No Content">>, [], undefined), [<<"x">>] end, "GET", "/", [], <<>>);

t(closing) ->
    Me = self(), Hs = [{<<"Content-Type">>, <<"a/b">>}],
    App = fun(Next) -> fun(_, S) -> S(<<"200 OK">>, Hs, undefined), {Next, fun() -> Me ! closed end} end end,
    Closed = fun() -> receive closed -> receive closed -> twice after 50 -> once end after 500 -> never end end,
    [begin ?F:request(App(N), M, "/", [], <<>>), once = Closed() end || M <- ["GET", "HEAD"], N <- [fun() -> done end, fun() -> error(x) end, fun() -> {<<"a">>, fun() -> error(x) end} end, fun() -> {bad, fun() -> done end} end]],
    %% The process of the request is killed in the middle
    spawn(fun() -> ?F:request(App(fun() -> exit(self(), kill), receive after infinity -> ok end end), "GET", "/", [], <<>>) end), once = Closed();

t(input) ->
    In = fun(B) -> ?F:input(B) end, Text = <<"one\ntwo\n\nlast">>,
    #{read := R1} = In(Text), <<"on">> = R1(2), <<>> = R1(0), <<"e\ntwo\n\nlast">> = R1(all), <<>> = R1(all), <<>> = R1(5),
    #{readline := L1} = In(Text), [<<"one\n">>, <<"tw">>, <<"o\n">>, <<"\n">>, <<"last">>, <<>>] = [L1(N) || N <- [all, 2, all, 9, 9, all]],
    #{readlines := Ls} = In(Text), [<<"one\n">>, <<"two\n">>, <<"\n">>, <<"last">>] = Ls(all), [] = Ls(all),
    #{readlines := L2} = In(Text), [<<"one\n">>, <<"two\n">>] = L2(5),
    #{next := N0} = In(<<"a\nb">>), {<<"a\n">>, N1} = N0(), {<<"b">>, N2} = N1(), done = N2(),
    %% A body that comes in pieces
    #{read := Rp, readline := Lp} = In(fun() -> {<<"ab">>, fun() -> {<<"c\nd">>, fun() -> eof end} end} end), <<"a">> = Rp(1), <<"bc\n">> = Lp(all), <<"d">> = Rp(9);

%% The validator finds each mistake, of the application and of the server
t(validator) ->
    T = [{<<"Content-Type">>, <<"a/b">>}], E = ?F:environ("GET", "/", [], <<>>), Start = fun(_, _, _) -> fun(_) -> ok end end,
    Run = fun(App) -> bad(fun() -> {Next, Close} = (?F:validator(App))(E, Start), (fun L(N) -> case N() of done -> ok; {_, M} -> L(M) end end)(Next), Close() end) end,
    Ok = fun(B) -> fun(_, S) -> S(<<"200 OK">>, T, undefined), B end end,
    {no_error, ok} = Run(Ok([<<"a">>])),
    [M = Run(App) || {App, M} <- [
        {Ok([a]), <<"a part of the body has to be {Binary, Next} or done">>}, {Ok(<<"a">>), <<"the body has to be a list of binaries or {Next, Close}">>},
        {fun(_, _) -> [<<"a">>] end, <<"the body started before start_response">>}, {fun(_, _) -> [] end, <<"start_response was not called">>},
        {fun(_, S) -> S(<<"200 OK">>, [], undefined), [] end, <<"there is no Content-Type">>}, {fun(_, S) -> S(<<"204 No Content">>, T, undefined), [] end, <<"status 204 has no Content-Type">>},
        {fun(_, S) -> S(<<"200 OK">>, T, undefined), S(<<"200 OK">>, T, undefined), [] end, <<"start_response was called again, without exc_info">>},
        {fun(_, S) -> S(<<"200 OK">>, T, x), [] end, <<"exc_info has to be undefined or {Class, Reason, Stacktrace}">>},
        {fun(_, S) -> (S(<<"200 OK">>, T, undefined))("a"), [] end, <<"write needs a binary">>},
        {fun(_, S) -> W = S(<<"200 OK">>, T, undefined), {fun() -> W(<<"a">>), done end, fun() -> ok end} end, <<"write was called while the body was being read">>},
        {fun(#{<<"wsgi.input">> := #{read := R}}, _) -> R(-1) end, <<"the size to read has to be an integer or all">>}]],
    Env = fun(E1) -> bad(fun() -> (?F:validator(Ok([])))(E1, Start) end) end,
    {no_error, _} = Env(E), <<"Environ has to be a map">> = Env([]),
    [<<"Environ has no ", K/binary>> = Env(maps:remove(K, E)) || K <- [<<"REQUEST_METHOD">>, <<"SERVER_NAME">>, <<"SERVER_PORT">>, <<"wsgi.version">>, <<"wsgi.url_scheme">>, <<"wsgi.input">>, <<"wsgi.errors">>, <<"wsgi.multithread">>, <<"wsgi.multiprocess">>, <<"wsgi.run_once">>]],
    [true = is_binary(Env(E#{K => V})) || {K, V} <- [{<<"wsgi.version">>, {2, 0}}, {<<"wsgi.url_scheme">>, <<"ftp">>}, {<<"REQUEST_METHOD">>, <<>>}, {<<"A">>, undefined}, {a, <<>>}, {<<"HTTP_CONTENT_TYPE">>, <<>>},
        {<<"SCRIPT_NAME">>, <<"/">>}, {<<"PATH_INFO">>, <<"a">>}, {<<"CONTENT_LENGTH">>, <<"x">>}, {<<"wsgi.input">>, #{}}, {<<"wsgi.errors">>, #{}}]],
    <<"StartResponse", _/binary>> = bad(fun() -> (?F:validator(Ok([])))(E, fun(_, _) -> ok end) end),
    {_, Close} = (?F:validator(Ok([])))(E, Start), Close(), <<"the body was closed twice">> = bad(Close),
    {Next, Close2} = (?F:validator(Ok([<<"a">>])))(E, Start), Close2(), <<"the body was asked for more after being closed">> = bad(Next);

%% An application between two others: every part goes on when it comes.
t(middleware) ->
    Upper = fun(App) -> fun(E, S) ->
        Body = App(E#{<<"x.seen">> => true}, fun(St, Hs, X) -> S(St, [H || {N, _} = H <- Hs, N =/= <<"Content-Length">>], X) end),
        {Next, Close} = case Body of {_, _} -> Body; _ -> {(fun F([]) -> fun() -> done end; F([H | R]) -> fun() -> {H, F(R)} end end)(Body), fun() -> ok end} end,
        {(fun U(N) -> fun() -> case N() of done -> done; {D, M} -> {string:uppercase(D), U(M)} end end end)(Next), Close}
    end end,
    A = ?F:validator(Upper(app())),
    <<"SLUG ABC">> = body(A, "/item/abc"), <<"DATA: 1\n\nDATA: 2\n\nDATA: 3\n\n">> = body(A, "/count");

%% ------------------------------------------------------------------------------------------------
%% With Cowboy

t(network) ->
    with(app(), fun(P) ->
        {200, H, <<"slug x">>} = ask(P, "GET /item/x HTTP/1.1\r\nHost: h\r\n\r\n"), "6" = value("content-length", H), true = is_list(value("date", H)),
        {200, Hs, <<"data: 1\n\ndata: 2\n\ndata: 3\n\n">>} = ask(P, "GET /count HTTP/1.1\r\nHost: h\r\n\r\n"), "chunked" = value("transfer-encoding", Hs),
        {200, Hc, _} = ask(P, "GET /old HTTP/1.1\r\nHost: h\r\n\r\n"), 2 = length([1 || {"set-cookie", _} <- Hc]),
        {400, _, _} = ask(P, "GET /%zz HTTP/1.1\r\nHost: h\r\n\r\n"),
        {304, _, <<>>} = begin {200, Ht, _} = ask(P, "GET /static/s.css HTTP/1.1\r\nHost: h\r\n\r\n"), ask(P, ["GET /static/s.css HTTP/1.1\r\nHost: h\r\nIf-None-Match: ", value("etag", Ht), "\r\n\r\n"]) end,
        %% One connection for all, and no body after HEAD
        S = connect(P), send(S, ["HEAD /item/x HTTP/1.1\r\nHost: h\r\n\r\nHEAD /count HTTP/1.1\r\nHost: h\r\n\r\nHEAD /static/s.css HTTP/1.1\r\nHost: h\r\n\r\nGET /item/y HTTP/1.1\r\nHost: h\r\n\r\n"]),
        {200, H1, R1} = head(S, <<>>), "6" = value("content-length", H1), {200, _, R2} = head(S, R1), {200, _, R3} = head(S, R2), {200, _, <<"slug y">>, _} = read(S, R3)
    end);

%% They come before the application, and what they do not take is of it.
t(handlers) ->
    {ok, P} = ?F:run(app(), #{port => 0, ip => {127, 0, 0, 1}, name => handlers_test, handlers => [{"/item/:id/live", ?MODULE, <<"live">>}]}),
    {200, _, <<"live 7">>} = ask(P, "GET /item/7/live HTTP/1.1\r\nHost: h\r\n\r\n"),
    {200, _, <<"slug x">>} = ask(P, "GET /item/x HTTP/1.1\r\nHost: h\r\n\r\n"),
    ok = cowboy:stop_listener(handlers_test);

t(big_bodies) ->
    with(app(#{max_content_length => 10000000}), fun(P) ->
        Big = binary:copy(<<"0123456789">>, 300000),
        {200, _, <<"3000000">>} = ask(P, ["POST /big HTTP/1.1\r\nHost: h\r\nContent-Length: 3000000\r\n\r\n", Big]),
        {200, _, <<"3000000">>} = ask(P, ["POST /big HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n", integer_to_list(3000000, 16), "\r\n", Big, "\r\n0\r\n\r\n"])
    end);

t(continue) ->
    with(app(), fun(P) ->
        S = connect(P), send(S, "POST /big HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 3\r\n\r\n"),
        {100, _, R} = head(S, <<>>), send(S, "abc"), {200, _, <<"3">>, _} = read(S, R)
    end);

t(client_leaves) ->
    Me = self(),
    App = fun(_, S) -> S(<<"200 OK">>, [{<<"Content-Type">>, <<"a/b">>}], undefined), {fun N() -> timer:sleep(20), {<<"tick">>, N} end, fun() -> Me ! closed end} end,
    with(App, fun(P) -> S = connect(P), send(S, "GET / HTTP/1.1\r\nHost: h\r\n\r\n"), {ok, _} = gen_tcp:recv(S, 0, 2000), gen_tcp:close(S), receive closed -> ok after 8000 -> error(never_closed) end end);

%% The client can tell that the answer is not complete.
t(cut_answers) ->
    T = {<<"Content-Type">>, <<"a/b">>},
    Short = fun(_, S) -> S(<<"200 OK">>, [T, {<<"Content-Length">>, <<"9">>}], undefined), [<<"abc">>] end,
    Error = fun(_, S) -> S(<<"200 OK">>, [T], undefined), {fun() -> {<<"abc">>, fun() -> error(x) end} end, fun() -> ok end} end,
    [with(App, fun(P) -> S = connect(P), send(S, "GET / HTTP/1.1\r\nHost: h\r\n\r\n"), All = all(S, <<>>), {_, _} = binary:match(All, <<"abc">>), nomatch = binary:match(All, <<"\r\n0\r\n">>) end) || App <- [Short, Error]].

catch_(F) -> try F() catch _:R -> {'EXIT', R} end.

with(App, F) ->
    {ok, Port} = ?F:run(App, #{port => 0, ip => {127, 0, 0, 1}}),
    try F(Port) after ?F:stop(?F) end.

connect(P) -> {ok, S} = gen_tcp:connect({127, 0, 0, 1}, P, [binary, {active, false}]), S.
send(S, D) -> ok = gen_tcp:send(S, D).
all(S, Acc) -> case gen_tcp:recv(S, 0, 5000) of {ok, D} -> all(S, <<Acc/binary, D/binary>>); {error, closed} -> Acc end.
ask(P, Text) -> S = connect(P), send(S, Text), {Code, Hs, B, _} = read(S, <<>>), gen_tcp:close(S), {Code, Hs, B}.

head(S, Buffer) ->
    case binary:split(Buffer, <<"\r\n\r\n">>) of
        [Head, Rest] ->
            [First | Lines] = binary:split(Head, <<"\r\n">>, [global]), <<"HTTP/1.1 ", Code:3/binary, _/binary>> = First,
            {binary_to_integer(Code), [begin [N, V] = binary:split(L, <<": ">>), {binary_to_list(string:lowercase(N)), binary_to_list(V)} end || L <- Lines], Rest};
        _ -> {ok, D} = gen_tcp:recv(S, 0, 5000), head(S, <<Buffer/binary, D/binary>>)
    end.

read(S, Buffer) ->
    {Code, Hs, Rest} = head(S, Buffer),
    case {value("content-length", Hs), value("transfer-encoding", Hs)} of
        {undefined, "chunked"} -> {B, R} = chunks(S, Rest, <<>>), {Code, Hs, B, R};
        {undefined, _} -> {Code, Hs, <<>>, Rest};
        {_, _} when Code =:= 304 -> {Code, Hs, <<>>, Rest};
        {L, _} -> N = list_to_integer(L), <<B:N/binary, R/binary>> = atleast(S, Rest, N), {Code, Hs, B, R}
    end.

chunks(S, Buffer, Acc) ->
    case binary:split(Buffer, <<"\r\n">>) of
        [Size, Rest] ->
            N = binary_to_integer(Size, 16), <<D:N/binary, "\r\n", R/binary>> = atleast(S, Rest, N + 2),
            case N of 0 -> {Acc, R}; _ -> chunks(S, R, <<Acc/binary, D/binary>>) end;
        _ -> {ok, D} = gen_tcp:recv(S, 0, 5000), chunks(S, <<Buffer/binary, D/binary>>, Acc)
    end.

atleast(_, B, N) when byte_size(B) >= N -> B;
atleast(S, B, N) -> {ok, D} = gen_tcp:recv(S, 0, 5000), atleast(S, <<B/binary, D/binary>>, N).
