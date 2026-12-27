%% A small web framework, in the manner of Flask. See docs/FLASH.md.
%%
%% The routes are attributes of a module, the HTML comes from kylix_template, and the session is a
%% signed cookie. Between the application and the server is the contract of WSGI (PEP 3333), in Erlang:
%% application/0, below.
-module(kylix_flash).
%% For kylix build: docs/DEPENDENCIAS.md. The versions that RabbitMQ 4.4.2 uses, for programs with both.
-depends([
    {ranch, "https://github.com/ninenines/ranch", "2.5.0"},
    {cowlib, "https://github.com/ninenines/cowlib", "2.23.0"},
    {cowboy, "https://github.com/ninenines/cowboy", "2.22.0"}
]).
-export([app/2, received/2, response/2, routes/1, no_body/1, query/1]).
-export([connect/2, connect/3, pause/0, resume/0, wsgi/1, wsgi/2, run/2, stop/1, validator/1, request/5, environ/4, input/1, init/2]).
-export([websocket_init/1, websocket_handle/2, websocket_info/2, terminate/3]).
-export([render/1, render/2, compile_templates/3, url_for/1, url_for/2, redirect/1, redirect/2, abort/1, abort/2, json/1, events/2, stream/1]).
-export([header/2, cookie/2, body/1, form/1, json_body/1, json_body/2, session/1, incoming/1]).
-export([add_header/3, set_cookie/3, set_cookie/4, delete_cookie/2, set_session/2, sign/3, unsign/4]).

-export_type([application/0, environ/0, start_response/0, headers/0, wsgi_body/0, next/0, request/0, response/0, reply/0, complete/0, status/0, session/0, cookie_options/0, options/0]).

%% ------------------------------------------------------------------------------------------------
%% The contract of WSGI

-type application() :: fun((environ(), start_response()) -> wsgi_body()).
%% The keys of PEP 3333: "REQUEST_METHOD", "PATH_INFO", "HTTP_...", "wsgi.input"...
-type environ() :: #{binary() => term()}.
-type start_response() :: fun((Status :: binary(), headers(), exc_info()) -> Write :: fun((binary()) -> ok)).
-type headers() :: [{binary(), binary()}].
-type exc_info() :: undefined | {error | exit | throw, Reason :: term(), erlang:stacktrace()}.
%% The parts of the body. The server calls Close at the end, whatever happens.
-type wsgi_body() :: [binary()] | {next(), Close :: fun(() -> term())}.
-type next() :: fun(() -> {binary(), next()} | done).

%% ------------------------------------------------------------------------------------------------
%% What the functions of the routes receive and give

%% What it does is in kylix_request and kylix_response.
-type request() :: #{'__type__' := request, environ := environ(), method := binary(), path := binary(), args := #{atom() => binary() | integer()}, query := #{binary() => binary()}}.
%% {safe, Html}, a text, a map (JSON) or parts; also with a status, and with headers. A text is no HTML: a
%% value of the user in it would be read as such.
-type response() :: content() | {status(), response()} | {status(), headers(), response()}.
-type reply() :: #{'__type__' := response, status := status(), headers := headers(), body := wsgi_body()}.
%% {events, Pipeline}: each item is a text, or a map that goes as JSON.
-type content() :: reply() | {json, json:encode_value()} | {stream | events, kylix_stream:pipeline()} | {safe, iodata()} | unicode:chardata() | #{} | wsgi_body().
-type status() :: 100..599.
-type complete() :: {status(), headers(), wsgi_body()}.
-type session() :: #{binary() | atom() => json:encode_value()}.
-type cookie_options() :: #{max_age => integer(), path => iodata(), domain => iodata(), secure => boolean(), http_only => boolean(),
    same_site => lax | strict | none}.
%% secret signs the session: the first key does it, and the others, older, are only accepted.
%% templates and static are folders, instead of the ones of -templates and -static in a module of the application.
%% prefix: where a proxy shows the application, as "/klink". url_for puts it before each address.
-type options() :: #{secret => binary() | [binary()], templates => file:name_all(), static => file:name_all(), prefix => string(),
    session_lifetime => Seconds :: pos_integer(), cookie_secure => boolean(), max_content_length => Bytes :: non_neg_integer(), atom() => term()}.

-type part() :: binary() | {string | int | path, atom()}.
-type route() :: {[part()], Methods :: [binary()], Function :: own() | static}.
%% A function of a module of the application
-type own() :: {module(), Function :: atom()}.
-type app() :: #{routes := [route()], keys := [binary()], error_handlers := #{status() => own()},
    before := [own()], 'after' := [own()], events := #{{own(), Event :: atom()} => own()}, atom() => term()}.
%% What the server does with an answer. abort: it cannot be completed, and the connection has to close.
-type out() :: fun(({headers, Status :: binary(), headers()} | {data, binary()} | fin | abort) -> term()).

-define(CHUNK, 65536).
-define(MONTH, 2678400).
%% The largest message of a WebSocket, in bytes, without the option max_message
-define(MESSAGE, 1000000).
%% Of silence in {events, _}: what is between the server and the browser closes a connection that seems dead.
-define(PING, 15000).
-define(BAD(Text), error({wsgi, Text})).

%% ------------------------------------------------------------------------------------------------
%% The application: from the -route attributes of a module to WSGI

-spec wsgi(module() | [module()], options()) -> application().
wsgi(Modules, Options ?= #{}) ->
    App = app(Modules, Options),
    fun(Environ, StartResponse) -> application(App, Environ, StartResponse) end.

%% More than one module is as if all were written in one.
-spec app(module() | [module()], options()) -> app().
app(Module, Options) when is_atom(Module) -> app([Module], Options);
app(Modules, Options) ->
    Attributes = [{N, {M, V}} || M <- Modules, {N, Vs} <- M:module_info(attributes), V <- Vs],
    Own = [{Parts, Ms, {M, F}} || {route, {M, R}} <- Attributes, {Parts, Ms, F} <- [route(R)]],
    Folders = #{templates => templates(Options, Modules), static => static_folder(Options, Modules)},
    Static = Folders.static =/= none ? [route({"/static/<path:filename>", [get], static})] : [],
    Routes = (Static ++ Own).sort_by(R -> weight(R)),
    [Before, After] = [[F || {N, F} <- Attributes, N === Name] || Name <- [before, 'after']],
    [erlang:function_exported(M, F, A) orelse error({not_exported, {M, F, A}}) || {{M, F}, A} <- [{F, 1} || {_, _, F} <- Own] ++ [{F, 1} || F <- Before] ++ [{F, 2} || F <- After]],
    Keys = case Options of #{secret := K} when is_binary(K) -> [K]; #{secret := Ks} -> Ks; _ -> [] end,
    Keys.all(K -> byte_size(K) >= 16) orelse error(short_secret),
    case Folders of #{templates := {folder, Dir}} -> fresh(Dir); _ -> ok end,
    (maps:merge(Options, Folders))#{prefix => bytes(Options?.prefix ?? ""), routes => Routes, keys => Keys, before => Before, 'after' => After, events => own_events([F || {_, _, F} <- Own]),
        cookie_secure => Options?.cookie_secure ?? (tls in Options),
        error_handlers => #{from {errorhandler, {M, {Code, F}}} in lists:reverse(Attributes) select Code => {M, F}}}.

-spec own_events([own()]) -> #{{own(), Event :: atom()} => own()}.
own_events(Functions) ->
    #{from {M, F} in Functions, {E, A} in [{before, 1}, {'after', 2}, {close, 2}, {text, 2}, {binary, 2}, {info, 2}, {timeout, 1}] let N = list_to_atom(lists:concat([F, ".", E])) where erlang:function_exported(M, N, A) select {{M, F}, E} => {M, N}}.

%% The routes of a module, in the order in which they are written.
-spec routes(module()) -> [{Path :: string(), Methods :: [atom()], Function :: atom()}].
routes(Module) -> [R || {route, Rs} <- Module:module_info(attributes), R <- Rs].

-spec route({Path :: string(), Methods :: [atom()], Function :: atom()}) -> route().
route({Path, Methods, Function}) ->
    ["" | Parts] = string:split(Path, "/", all),
    {Parts.map(P -> part(P, Path)), Methods.map(M -> atom_to_binary(M).string:uppercase()).lists:usort(), Function}.

-spec part(string(), string()) -> part().
part([$< | T], Path) ->
    case string:split(string:trim(T, trailing, ">"), ":") of
        [Name] -> {string, list_to_atom(Name)};
        [How, Name] when How in ["string", "int", "path"] -> {list_to_atom(How), list_to_atom(Name)};
        _ -> error({bad_route, Path})
    end;
part(Text, Path) ->
    $< in Text andalso error({bad_route, Path}),
    unicode:characters_to_binary(Text).

%% The most exact route comes first.
-spec weight(route()) -> [0..3].
weight({Parts, _, _}) -> Parts.map(fun({int, _}) -> 1; ({string, _}) -> 2; ({path, _}) -> 3; (_) -> 0 end).

-spec match([part()], [binary()], #{atom() => binary() | integer()}) -> none | #{atom() => binary() | integer()}.
match([{path, N}], [_ | _] = Ps, Args) -> Args#{N => iolist_to_binary(lists:join($/, Ps))};
match([{string, N} | T], [P | Ps], Args) when P !== <<>> -> match(T, Ps, Args#{N => P});
match([{int, N} | T], [P | Ps], Args) ->
    is_number_text(P) ? match(T, Ps, Args#{N => binary_to_integer(P)}) : none;
match([P | T], [P | Ps], Args) -> match(T, Ps, Args);
match([], [], Args) -> Args;
match(_, _, _) -> none.

%% Only digits
-spec is_number_text(binary()) -> boolean().
is_number_text(<<C, T/binary>>) when C in $0..$9 -> T === <<>> orelse is_number_text(T);
is_number_text(_) -> false.

%% -before, f.before, f, f.after, -after; and f.close when all of the body is out.
-spec application(app(), environ(), start_response()) -> wsgi_body().
application(App, Environ, StartResponse) ->
    Req0 = received(App, Environ),
    {Function, Req1, Run} = case attempt(App, Req0, () -> found(App, Req0#{query := query(Environ?."QUERY_STRING" ?? ~"")})) of
        {value, Found} -> Found;
        {failed, Bad} -> {none, Req0, _ -> Bad}
    end,
    put(?MODULE, (get(?MODULE))#{endpoint => (case Function of {_, Name} -> Name; none -> none end)}),
    {Req, Answer} = case App of
        #{late := true} -> {Req1, answer(App, Req1, _ -> abort(503))};
        _ -> before(App.before ++ event(App, Function, before), App, Req1, Run)
    end,
    {Status, Headers, Body} = (event(App, Function, 'after') ++ App.'after').fold(Answer, (F, Complete) -> changed(F, Complete, App, Req)),
    StartResponse(status(Status), Headers, undefined),
    %% The close of a socket is of one that was open.
    Body1 = case App.routes.any(fun({_, Ms, Of}) -> Of === Function andalso ~"SOCKET" in Ms end) ? [] : event(App, Function, close) of [F] -> closing(F, Body, App, Req); [] -> Body end,
    case {Environ."REQUEST_METHOD", Body1} of
        {~"HEAD", {_, Close}} -> put({?MODULE, ended}, done), Close(), [];
        {~"HEAD", _} -> [];
        _ -> Body1
    end.

%% The function that Module has for this event of the one of the route
-spec event(app(), own() | none, Event :: atom()) -> [own()].
event(#{events := Events}, Function, Event) -> case Events of #{{Function, Event} := F} -> [F]; _ -> [] end.

%% Runs what is of the application: what leaves it by abort or by an error is an answer too.
-spec attempt(app(), request(), fun(() -> T)) -> {value, T} | {failed, complete()}.
attempt(App, #{path := Path} = Req, F) ->
    try {value, F()}
    catch
        throw:{?MODULE, Code, undefined} -> {failed, failed(App, Req, Code, [])};
        throw:{?MODULE, _, Response} -> {failed, response(Response, 200)};
        throw:{?MODULE, not_allowed, Hs, Code} -> {failed, failed(App, Req, Code, Hs)};
        throw:{?MODULE, upgrade, _, _, _} = Upgrade -> throw(Upgrade);
        C:R:St ->
            logger:error("~ts ~ts: ~tp", [Req.environ."REQUEST_METHOD", Path, {C, R, St}]),
            {failed, failed(App, Req, 500, [])}
    end.

-spec answer(app(), request(), fun((request()) -> response())) -> complete().
answer(App, Req, Run) -> {_, Complete} = attempt(App, Req, () -> response(Run(Req), 200)), Complete.

%% Each one gives ok, {ok, Req} with something more in it, or the answer; and then nothing else runs.
-spec before([own()], app(), request(), fun((request()) -> response())) -> {request(), complete()}.
before([], App, Req, Run) -> {Req, answer(App, Req, Run)};
before([{M, F} | T], App, Req, Run) ->
    case attempt(App, Req, () -> M:F(Req)) of
        {value, ok} -> before(T, App, Req, Run);
        {value, {ok, Req1}} -> before(T, App, Req1, Run);
        {value, Response} -> {Req, answer(App, Req, _ -> Response)};
        {failed, Complete} -> {Req, Complete}
    end.

-spec changed(own(), complete(), app(), request()) -> complete().
changed({M, F}, {S, Hs, Body}, App, Req) ->
    {_, _, Body1} = Complete = answer(App, Req, R -> M:F(#{'__type__' => response, status => S, headers => Hs, body => Body}, R)),
    case Body of
        {_, Close} when Body1 !== Body -> Close();
        _ -> ok
    end,
    Complete.

%% Calls F(done | gone | {error, Reason}, Req). When the client is gone, this process is killed, and it is another one
%% that closes: see watch/1.
-spec closing(own(), wsgi_body(), app(), request()) -> wsgi_body().
closing({M, F}, Body, App, Req) ->
    {Next, Close} = case Body of {_, _} -> Body; _ -> {from_list(Body), () -> ok} end,
    Key = {?MODULE, ended},
    erase(Key),
    {ending(Key, Next), fun() ->
        Reason = get(Key) ?? gone,
        put(?MODULE, App),
        try Close() after attempt(App, Req, () -> M:F(Reason, Req)) end
    end}.

-spec ending(term(), next()) -> next().
ending(Key, Next) -> fun() ->
    try Next() of
        {Data, More} -> {Data, ending(Key, More)};
        done -> put(Key, done), done
    catch C:R:St -> put(Key, {error, R}), erlang:raise(C, R, St)
    end
end.

%% What the functions of this module and of kylix_request need, for this request.
-spec received(app(), environ()) -> request().
received(App, Environ) ->
    Prefix = App?.prefix ?? ~"",
    %% A proxy may take the prefix away or not.
    Given = Environ?."PATH_INFO" ?? ~"",
    Path = case string:prefix(Given, Prefix) of
        <<"/", _/binary>> = Inside when Prefix =/= ~"" -> Inside;
        _ -> Given
    end,
    put(?MODULE, App#{script => <<(Environ?."SCRIPT_NAME" ?? ~"")/binary, Prefix/binary>>, environ => Environ, path => Path}),
    erase({?MODULE, body}),
    #{'__type__' => request, environ => Environ, method => Environ."REQUEST_METHOD", path => Path, args => #{}, query => #{}}.

%% The function of the route, or none, and what gives the answer
-spec found(app(), request()) -> {own() | none, request(), fun((request()) -> response())}.
found(#{routes := Routes} = App, #{method := Method, path := Path} = Req) ->
    Parts = case Path of <<"/", P/binary>> -> binary:split(P, ~"/", [global]); _ -> [<<>>] end,
    All = [{Ms, F, Args} || {Ps, Ms, F} <- Routes, Args <- [match(Ps, Parts, #{})], Args !== none],
    %% socket is no method of HTTP: a request that has it as its method gets nothing.
    {Sockets, Found} = lists:partition(fun({Ms, _, _}) -> ~"SOCKET" in Ms end, All),
    Wanted = Method === ~"HEAD" ? [~"HEAD", ~"GET"] : [Method],
    case [{F, Args, Ms} || {Ms, F, Args} <- Found, Wanted.any(M -> M in Ms)] of
        _ when Sockets !== [], is_map_key(~"kylix.upgrade", Req.environ) ->
            [{_, F, Args} | _] = Sockets,
            {F, Req#{args := Args}, R -> upgrade(App, F, R)};
        [{static, #{filename := Name}, _} | _] when App.static =/= none -> {none, Req, R -> static(Name, R)};
        %% For a function that answers get, a HEAD is a get whose body no one sees.
        [{{Module, F} = Own, Args, Ms} | _] -> {Own, Req#{args := Args, method := (Method in Ms ? Method : ~"GET")}, R -> Module:F(R)};
        [] when Sockets !== [], Found === [] ->
            {none, Req, _ -> {400, ~"This address is of a WebSocket\n"}};
        [] when Found !== [] ->
            Ms = lists:append([M || {M, _, _} <- Found]),
            Allow = lists:usort([~"OPTIONS" | Ms] ++ [~"HEAD" || ~"GET" in Ms]),
            Hs = [{~"Allow", iolist_to_binary(lists:join(", ", Allow))}],
            {none, Req, _ -> (Method === ~"OPTIONS" ? {200, Hs, ~""} : throw({?MODULE, not_allowed, Hs, 405}))};
        [] ->
            %% As in Flask, "/a" goes to "/a/" if only this one exists.
            case Path !== <<>> andalso [1 || {Ps, _, _} <- Routes, match(Ps, Parts ++ [<<>>], #{}) !== none, lists:last(Ps) === <<>>] of
                [_ | _] ->
                    Query = case Req.environ?."QUERY_STRING" ?? ~"" of ~"" -> []; Q -> [$?, Q] end,
                    {none, Req, _ -> redirect([get(?MODULE).script, quote_path(Path), $/, Query], 308)};
                _ -> {none, Req, _ -> abort(404)}
            end
    end.

-spec failed(app(), request(), status(), headers()) -> complete().
failed(#{error_handlers := Handlers}, Req, Code, Headers) ->
    {S, Hs, Body} = case Handlers of
        #{Code := {Module, F}} ->
            try
                case Module:F(Req) of
                    #{'__type__' := response, status := 200} = Reply -> response({Code, Reply}, Code);
                    Other -> response(Other, Code)
                end
            catch
                throw:{?MODULE, Bad, undefined} -> plain(Bad);
                C:R:St -> logger:error("~ts: ~tp", [F, {C, R, St}]), plain(500)
            end;
        _ -> plain(Code)
    end,
    {S, Headers ++ Hs, Body}.

-spec plain(status()) -> complete().
plain(Code) -> response(~h"<!doctype html>\n<title>{{status(Code)}}</title>\n<h1>{{status(Code)}}</h1>\n", Code).

%% The status, the headers and the body of what a function of a route gave.
-spec response(response(), status()) -> complete().
response(#{'__type__' := response, status := S, headers := Hs, body := B}, _) -> {S, Hs, B};
%% The status outside is the one that counts: {401, Req.render(login)}.
response({S, #{'__type__' := response} = Reply}, _) when is_integer(S) -> response(kylix_response:status(Reply, S), S);
response({json, Value}, S) -> response({S, json(Value)}, S);
response({stream, Pipeline}, S) -> response({S, from_stream(Pipeline, Items -> Items.map(I -> bytes(I)), none)}, S);
response({events, Pipeline}, S) -> response({S, event_headers(), from_stream(Pipeline, Items -> Items.map(I -> event_text(I)), ?PING)}, S);
response({S, {_, Hs, B}}, _) when is_integer(S) -> response({S, Hs, B}, S);
response({S, B}, _) when is_integer(S) -> response(B, S);
response({S, Hs, B}, _) when is_integer(S) ->
    {_, Hs1, Body} = response(B, S),
    Given = #{string:lowercase(N) || {N, _} <- Hs},
    {S, Hs ++ [H || {N, _} = H <- Hs1, string:lowercase(N) not in Given], Body};
response(Map, S) when is_map(Map) -> response({S, json(Map)}, S);
response({safe, Html}, S) -> response(Html, ~"text/html; charset=utf-8", S);
response({Next, Close}, S) when is_function(Next) -> {S, content(~"text/plain; charset=utf-8"), {Next, Close}};
response(Text, S) -> response(Text, ~"text/plain; charset=utf-8", S).

%% Without the second, a browser may look at the text and take it for HTML.
-spec content(binary()) -> headers().
content(Type) -> [{~"Content-Type", Type}, {~"X-Content-Type-Options", ~"nosniff"}].

-spec response(unicode:chardata(), Type :: binary(), status()) -> complete().
response(Text, Type, S) ->
    B = bytes(Text),
    {S, no_body(S) ? [] : content(Type) ++ [{~"Content-Length", integer_to_binary(byte_size(B))}],
     B === ~"" ? [] : [B]}.

-spec bytes(unicode:chardata()) -> binary().
bytes(B) when is_binary(B) -> B;
bytes(L) -> case unicode:characters_to_binary(L) of B when is_binary(B) -> B; _ -> iolist_to_binary(L) end.

%% ------------------------------------------------------------------------------------------------
%% For the functions of the routes

%% The page of a template: devices is "devices.html", and ~"devices/list.html" is in a folder. The templates of Jinja are
%% in docs/TEMPLATES.md. {safe, Html}: an answer, or a value for another template.
-spec render(Template :: atom() | unicode:chardata(), kylix_template:values()) -> {safe, iodata()} | {200, headers(), iodata()}.
render(Template, Values ?= #{}) ->
    #{templates := Templates} = App = get(?MODULE),
    Name = is_atom(Template) ? <<(atom_to_binary(Template))/binary, ".html">> : bytes(Template),
    Module = case Templates of
        {folder, Dir} -> fresh(Dir);
        {compiled, M} -> M;
        none -> error(no_templates)
    end,
    Page = Module:render(Name, Values, globals(App)),
    %% Only HTML is escaped, so nothing else may go as HTML.
    case mime(filename:extension(Name)) of
        ~"text/html; charset=utf-8" -> {safe, Page};
        Type -> {200, content(Type), Page}
    end.

%% What each template sees, besides its values: url_for('show', id=3) and request
-spec globals(app()) -> kylix_template:values().
globals(#{environ := Environ, path := Path} = App) ->
    #{url_for => {function, fun([Function], Args) -> url_for(kylix_jinja_run:str(Function), Args) end},
      request => #{method => Environ."REQUEST_METHOD", path => Path, endpoint => App?.endpoint ?? none, args => query(Environ?."QUERY_STRING" ?? ~"")}}.

%% kylix build makes a module of the templates of m, m_templates, and it is the one that a program that is ready uses.
-spec templates(options(), [module()]) -> {folder, file:name_all()} | {compiled, module()} | none.
templates(#{templates := Dir}, _) -> {folder, Dir};
templates(_, Modules) ->
    case declared(templates, Modules) of
        {M, Dir} ->
            Made = list_to_atom(atom_to_list(M) ++ "_templates"),
            code:ensure_loaded(Made) =:= {module, Made} ? {compiled, Made} : {folder, Dir};
        none -> none
    end.

%% In a program made by kylix build the files are inside of it.
-spec static_folder(options(), [module()]) -> file:name_all() | none.
static_folder(#{static := Dir}, _) -> Dir;
static_folder(_, Modules) ->
    case declared(static, Modules) of
        {M, Dir} ->
            Inside = filename:join([code:root_dir(), "lib", "program", "static", M]),
            filelib:is_dir(Inside) ? Inside : Dir;
        none -> none
    end.

-spec declared(templates | static, [module()]) -> {module(), file:name_all()} | none.
declared(Name, Modules) ->
    case [{M, unicode:characters_to_list(Dir)} || M <- Modules, {N, Dir} <- M:module_info(attributes), N === Name] of
        [] -> none;
        [One] -> One;
        [{A, _}, {B, _} | _] -> error({declared_twice, Name, A, B})
    end.

%% The module with the templates of a folder. It is another one when a file changes: while a program is written, the next page has the change.
-spec fresh(file:name_all()) -> module().
fresh(Dir) ->
    Path = filename:absname(Dir),
    Module = binary_to_atom(unicode:characters_to_binary(["templates of ", Path])),
    global:trans({Module, self()}, fun() ->
        Files = kylix_template:files(Path),
        Hash = erlang:phash2(Files, 1 bsl 32),
        case persistent_term:get({?MODULE, Module}, none) of
            Hash -> Module;
            _ ->
                case kylix_template:load(Module, Files) of
                    ok -> persistent_term:put({?MODULE, Module}, Hash), Module;
                    {error, E} -> error({template, kylix_template:format(E)})
                end
        end
    end, [node()]).

%% Writes the module that a program uses in the place of the folder, as kylix build does, so that it needs neither the texts nor the compiler.
-spec compile_templates(file:name_all(), module(), Out :: file:name_all()) -> ok.
compile_templates(Dir, Module, Out) ->
    case kylix_template:compile(Module, kylix_template:files(Dir)) of
        {ok, Module, Beam} -> ok = file:write_file(filename:join(Out, atom_to_list(Module) ++ ".beam"), Beam);
        {error, E} -> error({template, kylix_template:format(E)})
    end.

%% The address of a function of a route: show, or {items, show} when more than one module has it. A template writes
%% 'show' and 'items.show'. What is not part of the path goes to the query.
-spec url_for(Function :: atom() | {module(), atom()} | binary(), #{atom() => term()}) -> binary().
url_for(Function, Args ?= #{}) ->
    #{routes := Routes, script := Script} = get(?MODULE),
    case [Ps || {Ps, _, Own} <- Routes, is_named(Function, Own), Ps.all(fun({_, N}) -> N in Args; (_) -> true end)] of
        [Ps | _] ->
            Text = (Name -> bytes(kylix_jinja_run:str(map_get(Name, Args)))),
            Path = Ps.map(fun
                ({path, N}) -> [$/, quote_path(Text(N))];
                ({_, N}) -> [$/, uri_string:quote(Text(N))];
                (P) -> [$/, uri_string:quote(P)]
            end),
            Query = [{atom_to_binary(N), Text(N)} || N <- Args.keys(), not lists:keymember(N, 2, [P || {_, _} = P <- Ps])],
            bytes([Script, Path, Query === [] ? [] : [$?, uri_string:compose_query(Query)]]);
        [] -> error({no_route, Function, Args})
    end.

-spec is_named(atom() | {module(), atom()} | binary(), own() | static) -> boolean().
is_named(Name, {_, Name}) -> true;
is_named(Name, Name) -> true;
is_named(Name, {M, F}) when is_binary(Name) -> Name === atom_to_binary(F) orelse Name === <<(atom_to_binary(M))/binary, ".", (atom_to_binary(F))/binary>>;
is_named(Name, static) -> Name === ~"static";
is_named(_, _) -> false.

-spec quote_path(binary()) -> iodata().
quote_path(Path) -> lists:join($/, Path.split(~"/").map(P -> uri_string:quote(P))).

-spec redirect(unicode:chardata(), status()) -> response().
redirect(Location, Status ?= 302) -> {Status, [{~"Location", bytes(Location)}], ~""}.

%% Leaves the function with this status, or with this answer.
-spec abort(status() | not_allowed) -> no_return().
abort(Status) -> throw({?MODULE, Status, undefined}).

-spec abort(status(), response()) -> no_return().
abort(Status, Response) -> throw({?MODULE, Status, response(Response, Status)}).

-spec json(json:encode_value()) -> {200, headers(), binary()}.
json(Value) ->
    {200, [{~"Content-Type", ~"application/json"}], Value.to_json()}.

%% A body in parts: Next() -> {Data, Next} | done.
-spec stream(next()) -> wsgi_body().
stream(Next) -> {Next, () -> ok}.

%% Server-sent events: Step(State) -> {Data, State} | stop. Data goes to EventSource.onmessage.
-spec events(fun((State) -> {unicode:chardata(), State} | stop), State) -> response().
events(Step, State) ->
    Next = fun Next(S) -> fun() ->
        case Step(S) of
            {Data, S1} -> {event_text(Data), Next(S1)};
            stop -> done
        end
    end end,
    {200, event_headers(), stream(Next(State))}.

-spec event_headers() -> headers().
event_headers() -> [{~"Content-Type", ~"text/event-stream"}, {~"Cache-Control", ~"no-cache"}, {~"X-Accel-Buffering", ~"no"}].

-spec event_text(unicode:chardata() | map()) -> binary().
event_text(Map) when is_map(Map) -> event_text(Map.to_json());
event_text(Data) -> iolist_to_binary([[["data: ", L, $\n] || L <- binary:split(bytes(Data), [~"\r\n", ~"\n", ~"\r"], [global])], $\n]).

%% The items of a kylix_stream as a body. The stream starts when the body is asked for, and stops with it.
-spec from_stream(kylix_stream:pipeline(), fun(([term()]) -> iodata()), Ping :: none | pos_integer()) -> wsgi_body().
from_stream(Pipeline, Format, Ping) ->
    Key = {?MODULE, make_ref()},
    {fun() ->
        Stream = kylix_stream:start(Pipeline),
        put(Key, Stream),
        kylix_stream:ask(Stream, 2),
        Ping === none orelse headers_now(),
        %% A source that fails at once can still be a 500. One that is only quiet does not hold the headers.
        (items(Stream, {2, 2}, Format, Ping, Ping === none ? 100 : Ping))()
    end, fun() -> case erase(Key) of undefined -> ok; Stream -> kylix_stream:stop(Stream) end end}.

%% Window: how many items may be on their way, and how many are. Small ones go many at a time, and of large ones only two
%% are in the memory.
-spec items(kylix_stream:stream(), Window :: {pos_integer(), non_neg_integer()}, fun(([term()]) -> iodata()), Ping :: none | pos_integer(), timeout()) -> next().
items({_, Ref} = Stream, {Window, Coming}, Format, Ping, Wait) -> fun() ->
    receive
        {stream, Ref, Items} ->
            Data = iolist_to_binary(Format(Items)),
            Window1 = byte_size(Data) < 16384 ? min(64, Window * 2) : max(2, Window div 2),
            Left = Coming - length(Items),
            Window1 > Left andalso kylix_stream:ask(Stream, Window1 - Left),
            {Data, items(Stream, {Window1, max(Left, Window1)}, Format, Ping, Ping === none ? infinity : Ping)};
        {'DOWN', Ref, _, _, normal} -> done;
        {'DOWN', Ref, _, _, Why} -> error({stream, Why})
    after Wait ->
        headers_now(),
        case Ping of
            none -> (items(Stream, {Window, Coming}, Format, none, infinity))();
            _ -> {~":\n\n", items(Stream, {Window, Coming}, Format, Ping, Ping)}
        end
    end
end.

%% With the server of this module, that runs in the same process
-spec headers_now() -> term().
headers_now() -> case get({?MODULE, server}) of #{sent := false} -> send_headers(unknown); _ -> ok end.

-spec header(iodata(), request()) -> undefined | binary().
header(Name, #{environ := E}) ->
    Key = variable(iolist_to_binary(Name)),
    maps:get(Key in [~"CONTENT_TYPE", ~"CONTENT_LENGTH"] ? Key : <<"HTTP_", Key/binary>>, E, undefined).

%% The name of a header as in Environ, without HTTP_
-spec variable(binary()) -> binary().
variable(Name) -> <<from <<C>> in Name select <<(C === $- ? $_ : C in $a..$z ? C - 32 : C)>>>>.

-spec cookie(iodata(), request()) -> undefined | binary().
cookie(Name, #{environ := E}) ->
    Pairs = [case binary:split(string:trim(P), ~"=") of [N, V] -> {N, string:trim(V, both, "\"")}; [V] -> {<<>>, V} end
        || P <- (E?."HTTP_COOKIE" ?? ~"").split(~";")],
    proplists:get_value(iolist_to_binary(Name), Pairs).

%% The body is read when it is asked for, and only once.
-spec body(request()) -> binary().
body(#{environ := E}) ->
    get({?MODULE, body}) === taken andalso error(body_was_taken),
    get({?MODULE, body}) ?? begin
        Max = get(?MODULE)?.max_content_length ?? (1 bsl 20),
        %% PEP 3333: it may be absent or empty.
        Length = case E?."CONTENT_LENGTH" ?? ~"" of ~"" -> ~"0"; L -> L end,
        is_number_text(Length) orelse abort(400),
        binary_to_integer(Length) > Max andalso abort(413),
        #{~"wsgi.input" := #{read := Read}} = E,
        Body = Read(Max + 1),
        byte_size(Body) > Max andalso abort(413),
        put({?MODULE, body}, Body),
        Body
    end.

%% The body as the source of a kylix_stream, for one of any size: it comes as it is used, and max_content_length does
%% not count. The limit of time neither, from here on.
-spec incoming(request()) -> kylix_stream:pipeline().
incoming(#{environ := E}) ->
    get({?MODULE, body}) === undefined orelse error(body_was_taken),
    put({?MODULE, body}, taken),
    case get({?MODULE, limit}) of undefined -> ok; Other -> Other ! {unlimited, self()} end,
    #{~"wsgi.input" := #{source := Source}} = E,
    [{unfold, fun part_of_body/1, Source}].

-spec part_of_body(fun()) -> {binary(), fun()} | done.
part_of_body(Source) ->
    case Source() of
        {<<>>, Next} -> part_of_body(Next);
        {Data, Next} -> {Data, Next};
        eof -> done
    end.

%% The fields of an HTML form: #{Name => Value}, the first one of each name.
-spec form(request()) -> #{binary() => binary()}.
form(Req) ->
    content_type(Req) === ~"application/x-www-form-urlencoded" orelse abort(415),
    query(body(Req)).

-spec json_body(request()) -> json:decode_value().
json_body(Req) ->
    content_type(Req) === ~"application/json" orelse abort(415),
    case from_json(body(Req)) of {ok, Value} -> Value; _ -> abort(400) end.

%% The body as the type that To converts to: Req.json(vote()) is this. What does not fit is a 400 that says where.
-spec json_body(request(), fun((json:decode_value()) -> {ok, T} | {[term()], #{}})) -> T.
json_body(Req, To) ->
    case To(json_body(Req)) of
        {ok, Value} -> Value;
        {Path, What} ->
            Names = Path.map(fun(P) when is_atom(P); is_binary(P); is_integer(P) -> P; (P) -> ~f"{{P:p}}" end),
            abort(400, {json, (What.without([value, reason]))#{error => ~"badtype", path => Names}})
    end.

-spec from_json(binary()) -> {ok, json:decode_value()} | {error, term()}.
from_json(Text) safecall -> json:decode(Text).

-spec content_type(request()) -> binary().
content_type(Req) ->
    [Type | _] = (header(~"content-type", Req) ?? ~"").split(~";"),
    Type.trim().lowercase().

-spec query(binary()) -> #{binary() => binary()}.
query(Text) ->
    case dissected(Text) of
        {ok, Pairs} -> #{from {K, V} in Pairs.reverse() select K => (V === true ? ~"" : V)};
        _ -> abort(400)
    end.

%% Some errors are given, and others are exceptions.
-spec dissected(binary()) -> {ok, [{binary(), binary() | true}]} | {error, term()}.
dissected(Text) safecall -> case uri_string:dissect_query(Text) of Pairs when is_list(Pairs) -> Pairs end.

%% ------------------------------------------------------------------------------------------------
%% Answers with more headers, cookies and the session

-spec add_header(response(), iodata(), unicode:chardata()) -> complete().
add_header(Response, Name, Value) ->
    %% An answer already complete passes through it again: its body is a list or a pair.
    {S, Hs, B} = response(Response, 200),
    {S, Hs ++ [{iolist_to_binary(Name), bytes(Value)}], B}.

-spec set_cookie(response(), iodata(), iodata(), cookie_options()) -> complete().
set_cookie(Response, Name, Value, Options ?= #{}) ->
    Free = fun(Text, Not) -> [C || <<C>> <= iolist_to_binary(Text), C not in 32..126 orelse C in Not] === [] end,
    Free(Name, " \",;\\=") andalso Free(Value, " \",;\\") andalso Free([Options?.path ?? "", Options?.domain ?? ""], ";") orelse error({bad_cookie, Name}),
    add_header(Response, ~"Set-Cookie", [Name, $=, Value, "; Path=", Options?.path ?? "/",
        case Options of #{domain := D} -> ["; Domain=", D]; _ -> [] end,
        case Options of #{max_age := A} -> ["; Max-Age=", integer_to_binary(A)]; _ -> [] end,
        Options?.secure === true ? "; Secure" : [],
        Options?.http_only === true ? "; HttpOnly" : [],
        case Options of #{same_site := H} -> ["; SameSite=", case H of lax -> "Lax"; strict -> "Strict"; none -> "None" end]; _ -> [] end]).

-spec delete_cookie(response(), iodata()) -> complete().
delete_cookie(Response, Name) -> set_cookie(Response, Name, ~"", #{max_age => 0}).

%% The session is a map with the types of JSON. Who has the cookie can read it, but not change it.
-spec session(request()) -> #{binary() => json:decode_value()}.
session(Req) ->
    #{keys := Keys} = App = get(?MODULE),
    case cookie(~"session", Req) of
        undefined -> #{};
        Signed ->
            case unsign(Keys, ~"session", App?.session_lifetime ?? ?MONTH, Signed) of
                {ok, Json} -> json:decode(Json);
                error -> #{}
            end
    end.

-spec set_session(response(), session()) -> complete().
set_session(Response0, Session) ->
    Response = add_header(Response0, ~"Vary", ~"Cookie"),
    #{keys := Keys} = App = get(?MODULE),
    Keys === [] andalso error(no_secret),
    Options = #{http_only => true, same_site => lax, secure => App?.cookie_secure ?? false},
    case map_size(Session) of
        0 -> set_cookie(Response, ~"session", ~"", Options#{max_age => 0});
        _ ->
            Signed = sign(Keys, ~"session", iolist_to_binary(json:encode(Session))),
            byte_size(Signed) > 3800 andalso error(session_too_large),
            set_cookie(Response, ~"session", Signed, Options#{max_age => App?.session_lifetime ?? ?MONTH})
    end.

%% Data.Time.Signature. What the text is for takes part in the key: one cannot be used as another.
-spec sign(Keys :: [binary()], For :: binary(), Data :: binary()) -> binary().
sign([Key | _], For, Data) ->
    Text = <<(encode64(Data))/binary, $., (integer_to_binary(os:system_time(second)))/binary>>,
    <<Text/binary, $., (encode64(signature(Key, For, Text)))/binary>>.

-spec unsign(Keys :: [binary()], For :: binary(), MaxAge :: integer(), Signed :: binary()) -> {ok, binary()} | error.
unsign(Keys, For, MaxAge, Signed) ->
    maybe
        [Data, Time, Signature] ?= Signed.split(~"."),
        {ok, S} ?= decode64(Signature),
        true ?= Keys.any(K -> byte_size(S) === 32 andalso crypto:hash_equals(S, signature(K, For, <<Data/binary, $., Time/binary>>))),
        true ?= os:system_time(second) - binary_to_integer(Time) =< MaxAge,
        {ok, _} ?= decode64(Data)
    else
        _ -> error
    end.

-spec signature(binary(), binary(), binary()) -> binary().
signature(Key, For, Text) -> crypto:mac(hmac, sha256, crypto:mac(hmac, sha256, Key, [~"kylix_flash.", For]), Text).

-spec encode64(binary()) -> binary().
encode64(Data) -> base64:encode(Data, #{mode => urlsafe, padding => false}).

-spec decode64(binary()) -> {ok, binary()} | {error, term()}.
decode64(Text) safecall -> base64:decode(Text, #{mode => urlsafe, padding => false}).

%% ------------------------------------------------------------------------------------------------
%% Files

-spec static(binary(), request()) -> response().
static(Name, Req) ->
    Bad = Name.split(~"/").any(P -> P in [~"", ~"..", ~"."]) orelse binary:match(Name, [<<0>>, ~"\\"]) !== nomatch,
    Path = filename:join(get(?MODULE).static, Name),
    case not Bad andalso file:read_file_info(Path, [raw, {time, posix}]) of
        {ok, Info} when element(3, Info) === regular ->
            Size = element(2, Info),
            Mime = mime(filename:extension(Name)),
            CanGzip = Size >= 1024 andalso compressible_mime(Mime),
            BaseHs = CanGzip ? [{~"Cache-Control", ~"no-cache"}, {~"Vary", ~"Accept-Encoding"}] : [{~"Cache-Control", ~"no-cache"}],
            case CanGzip andalso accepts_gzip(Req) andalso gzip_source(Path, Info, Size) of
                {file, GzPath, GzInfo, GzSize} ->
                    Tag = etag(version(GzPath, GzInfo), GzSize, ~"-gz"),
                    Hs = [{~"ETag", Tag}, {~"Content-Encoding", ~"gzip"} | BaseHs],
                    case header(~"if-none-match", Req) of
                        Tag -> {304, Hs, ~""};
                        _ -> stream_file(GzPath, Mime, GzSize, Hs)
                    end;
                {bin, Gz, GzSize} ->
                    Tag = etag(version(Path, Info), Size, ~"-gz"),
                    Hs = [{~"ETag", Tag}, {~"Content-Encoding", ~"gzip"} | BaseHs],
                    case header(~"if-none-match", Req) of
                        Tag -> {304, Hs, ~""};
                        _ -> {200, [{~"Content-Type", Mime}, {~"Content-Length", integer_to_binary(GzSize)} | Hs], Gz}
                    end;
                _ ->
                    Tag = etag(version(Path, Info), Size, ~""),
                    Hs = [{~"ETag", Tag} | BaseHs],
                    case header(~"if-none-match", Req) of
                        Tag -> {304, Hs, ~""};
                        _ -> stream_file(Path, Mime, Size, Hs)
                    end
            end;
        _ -> abort(404)
    end.

-spec etag(non_neg_integer(), non_neg_integer(), binary()) -> binary().
etag(Ver, Size, Suffix) ->
    iolist_to_binary([$", integer_to_binary(Ver, 16), $-, integer_to_binary(Size, 16), Suffix, $"]).

-spec stream_file(file:name_all(), binary(), non_neg_integer(), headers()) -> response().
stream_file(Path, Mime, Size, Hs) ->
    {ok, File} = file:open(Path, [read, raw, binary]),
    Next = fun Next() -> case file:read(File, ?CHUNK) of {ok, Data} -> {Data, Next}; eof -> done end end,
    {200, [{~"Content-Type", Mime}, {~"Content-Length", integer_to_binary(Size)} | Hs], {Next, () -> file:close(File)}}.

-spec compressible_mime(binary()) -> boolean().
compressible_mime(<<"text/", _/binary>>) -> true;
compressible_mime(<<"application/json", _/binary>>) -> true;
compressible_mime(<<"application/javascript", _/binary>>) -> true;
compressible_mime(<<"image/svg+xml", _/binary>>) -> true;
compressible_mime(_) -> false.

-spec accepts_gzip(request()) -> boolean().
accepts_gzip(Req) ->
    case header(~"accept-encoding", Req) of
        undefined -> false;
        Val ->
            Items = [parse_encoding(string:trim(Part)) || Part <- binary:split(Val, ~",", [global])],
            case lists:keyfind(~"gzip", 1, Items) of
                {_, Q} -> Q > 0.0;
                false ->
                    case lists:keyfind(~"x-gzip", 1, Items) of
                        {_, Q} -> Q > 0.0;
                        false ->
                            case lists:keyfind(~"*", 1, Items) of
                                {_, Q} -> Q > 0.0;
                                false -> false
                            end
                    end
            end
    end.

-spec parse_encoding(binary()) -> {binary(), float()}.
parse_encoding(Item) ->
    [Name | Params] = binary:split(Item, ~";", [global]),
    {string:lowercase(string:trim(Name)), parse_q(Params)}.

-spec parse_q([binary()]) -> float().
parse_q([]) -> 1.0;
parse_q([P | Rest]) ->
    case binary:split(string:trim(P), ~"=") of
        [K, V] ->
            case string:lowercase(string:trim(K)) of
                ~"q" -> parse_q_val(string:trim(V));
                _ -> parse_q(Rest)
            end;
        _ -> parse_q(Rest)
    end.

-spec parse_q_val(binary()) -> float().
parse_q_val(Bin) ->
    S = binary_to_list(Bin),
    case string:to_float(S) of
        {F, []} -> F;
        _ ->
            case string:to_integer(S) of
                {I, []} -> float(I);
                _ -> 0.0
            end
    end.

-spec gzip_source(file:name_all(), tuple(), non_neg_integer()) -> {file, file:name_all(), tuple(), non_neg_integer()} | {bin, binary(), non_neg_integer()} | false.
gzip_source(Path, Info, Size) ->
    PathList = unicode:characters_to_list(Path),
    GzPath = PathList ++ ".gz",
    Inside = string:prefix(PathList, "/@kylix/") =/= nomatch,
    case file:read_file_info(GzPath, [raw, {time, posix}]) of
        {ok, GzInfo} when element(3, GzInfo) === regular, element(2, GzInfo) < Size,
                          (Inside orelse element(6, GzInfo) >= element(6, Info)) ->
            {file, GzPath, GzInfo, element(2, GzInfo)};
        _ when Inside ->
            false;
        _ ->
            Mtime = element(6, Info),
            Key = {gzip, PathList},
            Tab = static_cache(),
            case ets:lookup(Tab, Key) of
                [{Key, Mtime, Size, none}] -> false;
                [{Key, Mtime, Size, Gz}] -> {bin, Gz, byte_size(Gz)};
                _ ->
                    case file:read_file(Path) of
                        {ok, Data} ->
                            Gz = zlib:gzip(Data),
                            case byte_size(Gz) < Size of
                                true -> ets:insert(Tab, {Key, Mtime, Size, Gz}), {bin, Gz, byte_size(Gz)};
                                false -> ets:insert(Tab, {Key, Mtime, Size, none}), false
                            end;
                        _ -> false
                    end
            end
    end.

-spec static_cache() -> ets:table().
static_cache() ->
    case ets:whereis(kylix_flash_static_cache) of
        undefined ->
            Heir = case whereis(kernel_sup) of Pid when is_pid(Pid) -> [{heir, Pid, none}]; _ -> [] end,
            try ets:new(kylix_flash_static_cache, [named_table, public, set, {read_concurrency, true} | Heir])
            catch error:badarg -> kylix_flash_static_cache
            end;
        Tab -> Tab
    end.

%% Tells a file from the one that it was before. Those inside of a program have no date of their own.
-spec version(file:name_all(), tuple()) -> non_neg_integer().
version(Path, Info) ->
    PathList = unicode:characters_to_list(Path),
    case string:prefix(PathList, "/@kylix/") of
        nomatch -> element(6, Info);
        _ ->
            Tab = static_cache(),
            Key = {crc, PathList},
            case ets:lookup(Tab, Key) of
                [{Key, Crc}] -> Crc;
                [] ->
                    {ok, Data} = file:read_file(Path),
                    Crc = erlang:crc32(Data),
                    ets:insert(Tab, {Key, Crc}),
                    Crc
            end
    end.

-spec mime(binary()) -> binary().
mime(~".html") -> ~"text/html; charset=utf-8";
mime(~".css") -> ~"text/css; charset=utf-8";
mime(~".js") -> ~"text/javascript; charset=utf-8";
mime(~".txt") -> ~"text/plain; charset=utf-8";
mime(~".json") -> ~"application/json";
mime(~".svg") -> ~"image/svg+xml";
mime(~".png") -> ~"image/png";
mime(~".jpg") -> ~"image/jpeg";
mime(~".gif") -> ~"image/gif";
mime(~".webp") -> ~"image/webp";
mime(~".ico") -> ~"image/x-icon";
mime(~".woff2") -> ~"font/woff2";
mime(~".pdf") -> ~"application/pdf";
mime(_) -> ~"application/octet-stream".

-spec status(status()) -> binary().
status(Code) -> ~f"{{Code}} {{reason(Code)}}".

-spec reason(status()) -> binary().
reason(200) -> ~"OK";
reason(201) -> ~"Created";
reason(202) -> ~"Accepted";
reason(204) -> ~"No Content";
reason(206) -> ~"Partial Content";
reason(301) -> ~"Moved Permanently";
reason(302) -> ~"Found";
reason(303) -> ~"See Other";
reason(304) -> ~"Not Modified";
reason(307) -> ~"Temporary Redirect";
reason(308) -> ~"Permanent Redirect";
reason(400) -> ~"Bad Request";
reason(401) -> ~"Unauthorized";
reason(403) -> ~"Forbidden";
reason(404) -> ~"Not Found";
reason(405) -> ~"Method Not Allowed";
reason(406) -> ~"Not Acceptable";
reason(409) -> ~"Conflict";
reason(410) -> ~"Gone";
reason(412) -> ~"Precondition Failed";
reason(413) -> ~"Content Too Large";
reason(415) -> ~"Unsupported Media Type";
reason(422) -> ~"Unprocessable Content";
reason(429) -> ~"Too Many Requests";
reason(500) -> ~"Internal Server Error";
reason(501) -> ~"Not Implemented";
reason(502) -> ~"Bad Gateway";
reason(503) -> ~"Service Unavailable";
reason(504) -> ~"Gateway Timeout";
reason(_) -> ~"Status".

%% ------------------------------------------------------------------------------------------------
%% The side of the server of WSGI

-spec serve(application(), environ(), out()) -> term().
serve(App, Environ, Out) ->
    Key = {?MODULE, server},
    put(Key, #{status => none, sent => false, left => infinity, out => Out, head => map_get(~"REQUEST_METHOD", Environ) === ~"HEAD"}),
    try
        Body = App(Environ, fun start_response/3),
        Watcher = watch(Body),
        try iterate(Body, true) after close(Body, Watcher) end,
        case get(Key) of
            #{sent := false} -> send_headers(0), Out(fin);
            #{left := Left, head := false} when is_integer(Left), Left > 0 ->
                logger:error("~ts: the body has ~p bytes less than its Content-Length", [Environ?."PATH_INFO" ?? ~"", Left]),
                Out(abort);
            _ -> Out(fin)
        end
    catch
        throw:{?MODULE, too_long} ->
            logger:error("~ts: the body is longer than its Content-Length", [Environ?."PATH_INFO" ?? ~""]),
            Out(fin);
        exit:{?MODULE, aborted} -> exit({?MODULE, aborted});
        throw:{?MODULE, upgrade, _, _, _} = Upgrade -> throw(Upgrade);
        C:R:St ->
            logger:error("~ts: ~tp", [Environ?."PATH_INFO" ?? ~"", {C, R, St}]),
            case get(Key) of
                #{sent := true} -> Out(abort);
                S ->
                    Text = ~"Internal Server Error\n",
                    put(Key, S#{status := {~"500 Internal Server Error", [{~"Content-Type", ~"text/plain"}]}, left := infinity}),
                    send_headers(byte_size(Text)),
                    data(Text),
                    Out(fin)
            end
    after
        erase(Key)
    end.

-spec start_response(binary(), headers(), exc_info()) -> fun((binary()) -> ok).
start_response(Status, Headers, ExcInfo) ->
    Key = {?MODULE, server},
    check_start(Status, Headers, ExcInfo),
    #{status := Before, sent := Sent} = S = get(Key),
    case ExcInfo of
        undefined when Before !== none -> ?BAD("start_response was called again, without exc_info");
        {C, R, St} when Sent -> erlang:raise(C, R, St);
        _ -> put(Key, S#{status := {Status, Headers}})
    end,
    fun(Data) -> is_binary(Data) orelse ?BAD("write needs a binary"), send(Data, unknown) end.

%% One part goes out before the next one is asked for. Of a list with one part the length is known.
-spec iterate(wsgi_body(), First :: boolean()) -> ok.
iterate([One], First) -> send(One, First ? size : unknown);
iterate([Data | T], _) -> send(Data, unknown), iterate(T, false);
iterate([], _) -> ok;
iterate({Next, _}, _) -> parts(Next).

-spec parts(next()) -> ok.
parts(Next) ->
    case Next() of
        {Data, More} -> send(Data, unknown), parts(More);
        done -> ok
    end.

-spec send(binary(), size | unknown) -> term().
send(Data, _) when not is_binary(Data) -> ?BAD("a part of the body is not a binary");
send(<<>>, _) -> ok;
send(Data, Length) ->
    case get({?MODULE, server}) of
        #{sent := false} -> send_headers(Length === size ? byte_size(Data) : unknown);
        _ -> ok
    end,
    data(Data).

%% The headers wait for the first data. Length is that of the whole body, or unknown.
-spec send_headers(Length :: unknown | non_neg_integer()) -> term().
send_headers(Length) ->
    Key = {?MODULE, server},
    #{status := Status, out := Out, head := Head} = S = get(Key),
    case Status of
        none -> ?BAD("start_response was not called");
        {Text, Headers} ->
            Given = [binary_to_integer(V) || {N, V} <- Headers, string:lowercase(N) === ~"content-length"],
            <<Code:3/binary, _/binary>> = Text,
            None = no_body(binary_to_integer(Code)),
            All = case Given of [] when is_integer(Length), not None, not Head -> Headers ++ [{~"Content-Length", integer_to_binary(Length)}]; _ -> Headers end,
            put(Key, S#{sent := true, left := case Given of _ when None -> none; [N | _] -> N; [] -> infinity end}),
            Out({headers, Text, All})
    end.

-spec data(binary()) -> term().
data(Data) ->
    Key = {?MODULE, server},
    #{left := Left, out := Out, head := Head} = S = get(Key),
    if
        Left === none; Head -> ok;
        byte_size(Data) =< Left ->
            put(Key, S#{left := (Left === infinity ? infinity : Left - byte_size(Data))}),
            Out({data, Data});
        true ->
            Left > 0 andalso Out({data, binary:part(Data, 0, Left)}),
            throw({?MODULE, too_long})
    end.

-spec no_body(status()) -> boolean().
no_body(S) -> S in [204, 304] orelse S < 200.

%% Close runs once, also if the client goes away and this process is killed.
-spec watch(wsgi_body()) -> none | pid().
watch({_, Close}) ->
    Me = self(),
    {Pid, _} = spawn_monitor(fun() ->
        Ref = monitor(process, Me),
        receive {closed, Me} -> ok; {'DOWN', Ref, _, _, _} -> Close() end
    end),
    Pid;
watch(_) -> none.

-spec close(wsgi_body(), none | pid()) -> term().
close({_, Close}, Watcher) ->
    Watcher ! {closed, self()},
    receive {'DOWN', _, process, Watcher, _} -> ok end,
    Close();
close(_, _) -> ok.

%% The rules for what start_response is given
-spec check_start(binary(), headers(), exc_info()) -> ok.
check_start(Status, Headers, ExcInfo) ->
    case Status of
        <<A, B, C, " ", R, _/binary>> when A in $1..$9, B in $0..$9, C in $0..$9, R > 32 -> text(Status, "status");
        _ -> ?BAD("the status has to be a binary such as <<\"200 OK\">>")
    end,
    binary:last(Status) === $\s andalso ?BAD("the status has a space at the end"),
    is_list(Headers) orelse ?BAD("the headers have to be a list of {Name, Value}"),
    [case H of
        {N, V} when is_binary(N), is_binary(V), N !== <<>> ->
            [?BAD(["bad name of header: ", N]) || <<C>> <= N, C =< 32 orelse C >= 127 orelse C in "()<>@,;:\\\"/[]?={}"],
            text(V, N),
            string:lowercase(N) in [~"connection", ~"keep-alive", ~"proxy-authenticate",
                ~"proxy-authorization", ~"te", ~"trailers", ~"transfer-encoding", ~"upgrade"] andalso ?BAD(["a header of the connection is for the server: ", N]);
        _ -> ?BAD("a header has to be {Name, Value}, two binaries")
    end || H <- Headers],
    case ExcInfo of
        undefined -> ok;
        {_, _, St} when is_list(St) -> ok;
        _ -> ?BAD("exc_info has to be undefined or {Class, Reason, Stacktrace}")
    end.

-spec text(binary(), iodata()) -> ok.
text(Text, Name) -> [?BAD(["a control character in ", Name]) || <<C>> <= Text, C < 32 orelse C === 127], ok.

%% wsgi.input: it ends where the body ends. Source() -> {Data, Source} | eof.
-spec input(binary() | fun(() -> {binary(), fun()} | eof)) -> #{atom() => fun()}.
input(Body) when is_binary(Body) -> input(() -> {Body, fun() -> eof end});
input(Source) ->
    Key = {?MODULE, make_ref()},
    put(Key, {<<>>, Source}),
    Read = fun(N) -> read(Key, N) end,
    Line = fun(N) -> line(Key, N) end,
    %% source: who takes it from there does not use the others.
    #{source => Source, read => Read, readline => Line,
      readlines => fun Lines(Hint) -> case Line(all) of
          <<>> -> [];
          L when is_integer(Hint), Hint > 0, byte_size(L) >= Hint -> [L];
          L when is_integer(Hint), Hint > 0 -> [L | Lines(Hint - byte_size(L))];
          L -> [L | Lines(Hint)]
      end end,
      next => fun Next() -> case Line(all) of <<>> -> done; L -> {L, Next} end end}.

-spec read(term(), all | non_neg_integer()) -> binary().
read(Key, N) ->
    case get(Key) of
        {Buffer, _} when is_integer(N), byte_size(Buffer) >= N -> take(Key, N);
        {Buffer, eof} -> take(Key, byte_size(Buffer));
        {Buffer, Source} -> {Data, Next} = fill(Source, N, byte_size(Buffer), [Buffer]), put(Key, {Data, Next}), read(Key, N)
    end.

%% The parts are joined only once: a body may have thousands of them.
-spec fill(fun(), all | non_neg_integer(), non_neg_integer(), [binary()]) -> {binary(), fun() | eof}.
fill(Source, N, Size, Parts) ->
    case Source() of
        {Data, Next} when is_integer(N), Size + byte_size(Data) >= N -> {iolist_to_binary(lists:reverse(Parts, [Data])), Next};
        {Data, Next} -> fill(Next, N, Size + byte_size(Data), [Data | Parts]);
        eof -> {iolist_to_binary(lists:reverse(Parts)), eof}
    end.

-spec line(term(), all | non_neg_integer()) -> binary().
line(Key, N) ->
    {Buffer, Source} = get(Key),
    case binary:match(Buffer, ~"\n") of
        {At, 1} when is_integer(N) -> take(Key, min(N, At + 1));
        {At, 1} -> take(Key, At + 1);
        nomatch when is_integer(N), byte_size(Buffer) >= N -> take(Key, N);
        nomatch when Source === eof -> take(Key, byte_size(Buffer));
        nomatch -> more(Key), line(Key, N)
    end.

-spec take(term(), non_neg_integer()) -> binary().
take(Key, N) ->
    {Buffer, Source} = get(Key),
    <<Data:N/binary, Rest/binary>> = Buffer,
    put(Key, {Rest, Source}),
    Data.

-spec more(term()) -> term().
more(Key) ->
    {Buffer, Source} = get(Key),
    put(Key, case Source() of {Data, Next} -> {<<Buffer/binary, Data/binary>>, Next}; eof -> {Buffer, eof} end).

-spec errors() -> #{atom() => fun()}.
errors() ->
    Write = (Text -> io:put_chars(standard_error, Text)),
    #{write => Write, writelines => fun(Lines) -> Lines.foreach(Write) end, flush => fun() -> ok end}.

%% ------------------------------------------------------------------------------------------------
%% A server without a network, for tests: {Status, Headers, Body}

-spec request(application(), Method :: iodata(), Target :: iodata(), [{iodata(), iodata()}], Body :: binary()) -> {none | binary(), headers(), binary()} | {aborted, none | binary(), headers(), binary()} | {down, term()}.
request(App, Method, Target, Headers, Body) ->
    Me = self(),
    {Pid, Ref} = spawn_monitor(() -> serve(App, environ(Method, Target, Headers, Body), fun(M) -> Me ! {self(), M}, ok end)),
    (fun Loop(S, Hs, Data) ->
        receive
            {Pid, {headers, S1, Hs1}} -> Loop(S1, Hs1, Data);
            {Pid, {data, D}} -> Loop(S, Hs, [Data, D]);
            {Pid, abort} -> demonitor(Ref, [flush]), {aborted, S, Hs, iolist_to_binary(Data)};
            {Pid, fin} -> demonitor(Ref, [flush]), {S, Hs, iolist_to_binary(Data)};
            {'DOWN', Ref, _, _, Why} -> {down, Why}
        end
    end)(none, [], []).

-spec environ(Method :: iodata(), Target :: iodata(), [{iodata(), iodata()}], Body :: binary()) -> environ().
environ(Method, Target, Headers, Body) ->
    {Path, Query} = case binary:split(iolist_to_binary(Target), ~"?") of [P, Q] -> {P, Q}; [P] -> {P, <<>>} end,
    environment(iolist_to_binary(Method), Path, Query, [{string:lowercase(iolist_to_binary(N)), iolist_to_binary(V)} || {N, V} <- Headers]
        ++ [{~"content-length", integer_to_binary(byte_size(Body))} || Body !== <<>>],
        ~"http", ~"localhost", 80, ~"HTTP/1.1", ~"127.0.0.1", input(Body)).

-spec environment(binary(), binary(), binary(), headers(), binary(), binary(), inet:port_number(), binary(), none | binary(), #{atom() => fun()}) -> environ().
environment(Method, Path, Query, Headers, Scheme, Host, Port, Version, Peer, Input) ->
    %% A name with "_" could pass for one with "-", and is left out as other servers do.
    Fields = #{from {N, V} in Headers
        where ~"_" not in N andalso N !== ~"proxy"
        let Prefix = N in [~"content-type", ~"content-length"] ? ~"" : ~"HTTP_"
        select <<Prefix/binary, (variable(N))/binary>> => V},
    (Peer === none ? Fields : Fields#{~"REMOTE_ADDR" => Peer})#{
        ~"REQUEST_METHOD" => Method, ~"SCRIPT_NAME" => <<>>, ~"PATH_INFO" => unquote(Path), ~"QUERY_STRING" => Query,
        ~"SERVER_NAME" => (Host === ~"" ? ~"localhost" : Host), ~"SERVER_PORT" => integer_to_binary(Port),
        ~"SERVER_PROTOCOL" => Version, ~"wsgi.version" => {1, 0}, ~"wsgi.url_scheme" => Scheme, ~"wsgi.input" => Input,
        ~"wsgi.input_terminated" => true, ~"wsgi.errors" => errors(), ~"wsgi.multithread" => true, ~"wsgi.multiprocess" => false, ~"wsgi.run_once" => false}.

-spec unquote(binary()) -> binary().
unquote(Path) ->
    [First | Rest] = binary:split(Path, ~"%", [global]),
    iolist_to_binary([First | [unquote_part(P) || P <- Rest]]).

%% What comes after a %.
-spec unquote_part(binary()) -> iolist().
unquote_part(<<H, L, T/binary>>) when H =/= $+, H =/= $- ->
    case byte([H, L]) of
        {ok, B} -> [B, T];
        _ -> throw({?MODULE, bad_path})
    end;
unquote_part(_) -> throw({?MODULE, bad_path}).

-spec byte(string()) -> {ok, integer()} | {error, term()}.
byte(Digits) safecall -> list_to_integer(Digits, 16).

%% ------------------------------------------------------------------------------------------------
%% Cowboy

%% App is a WSGI application, or a module with routes. Options: those of wsgi/2, and ip, port (8080),
%% name, environ => a map to add to each Environ, cowboy => options of the protocol, handlers => paths of
%% Cowboy that come before the application, as the ones of WebSocket: [{Path, Module, State}]. {ok, Port}.
%% tls => #{cert => File, key => File}, with other options of ssl, makes it HTTPS, and HTTP/2 for who asks for it.
%% timeout => Milliseconds: 503 to what has no answer until then.
-spec run(module() | [module()] | application(), options()) -> {ok, inet:port_number()}.
run(Modules, Options) when is_atom(Modules); is_list(Modules) ->
    App = app(Modules, Options),
    Late = App#{late => true},
    run((E, Start) -> application(App, E, Start), (E, Start) -> application(Late, E, Start), Options);
run(App, Options) ->
    run(App, fun(_, Start) -> {S, Hs, Body} = plain(503), Start(status(S), Hs, undefined), Body end, Options).

-spec run(application(), Late :: application(), options()) -> {ok, inet:port_number()}.
run(App, Late, Options) ->
    Limit = case Options of #{timeout := Ms} -> {Ms, Late}; _ -> none end,
    Name = Options?.name ?? ?MODULE,
    Dispatch = cowboy_router:compile([{'_', (Options?.handlers ?? []) ++ [{'_', ?MODULE, {App, Options?.environ ?? #{}, Limit}}]}]),
    Socket = [{port, Options?.port ?? 8080}, {ip, Options?.ip ?? {0, 0, 0, 0}}],
    %% HTTP/2: without the first one, who gives a window of less than 16 KB would never get the body. The others are how much
    %% waits for slow readers, that is 8 MB for each stream in Cowboy (and the limit of the connection is of the 100 streams
    %% together: a smaller one makes all of them wait for the slow ones), and how many frames may come in ten seconds: with its
    %% 10000 it closes the connection of who sends more than 16 MB a second. The limits of cancelled streams are the ones of it.
    Protocol = maps:merge(#{env => #{dispatch => Dispatch}, reset_idle_timeout_on_send => true, stream_window_data_threshold => 0, stream_handlers => [kylix_flow, cowboy_stream_h], connection_window_margin_size => 1048576,
        max_stream_buffer_size => ?CHUNK * 4, max_connection_buffer_size => ?CHUNK * 400, max_received_frame_rate => {1000000, 10000}}, Options?.cowboy ?? #{}),
    {ok, _} = application:ensure_all_started([crypto, cowboy]),
    {ok, _} = case Options of
        #{tls := Tls} -> {ok, _} = application:ensure_all_started(ssl), cowboy:start_tls(Name, Socket ++ tls(Tls), Protocol);
        _ -> cowboy:start_clear(Name, Socket, Protocol)
    end,
    {ok, ranch:get_port(Name)}.

%% ssl would only tell of a missing file in the first connection.
-spec tls(#{cert := file:name_all(), key := file:name_all(), atom() => term()}) -> [{atom(), term()}].
tls(#{cert := Cert, key := Key} = Tls) ->
    [case file:read_file(F) of {ok, _} -> ok; {error, E} -> error({tls, F, E}) end || F <- [Cert, Key]],
    [{certfile, Cert}, {keyfile, Key} | Tls.without([cert, key]).to_list()].

-spec stop(Name :: term()) -> ok | {error, not_found}.
stop(Name) -> cowboy:stop_listener(Name).

%% The handler
-type limit() :: none | {Ms :: pos_integer(), Late :: application()}.

-spec init(cowboy_req:req(), {application(), environ(), limit()}) -> {ok, cowboy_req:req(), {application(), environ(), limit()}} | {cowboy_websocket, cowboy_req:req(), {socket, app(), own(), request()}, map()}.
init(Req, {App, Extra, Limit} = State) ->
    Key = {?MODULE, cowboy},
    put(Key, Req),
    #{method := Method, path := Path, qs := Query, headers := Headers, scheme := Scheme, host := Host, port := Port, version := Version, peer := {Peer, _}} = Req,
    %% What came, at once: in a conversation the other side waits for the answer to a small part. Another process may read
    %% it: see incoming/1.
    Source = fun Source(R) -> fun() -> case cowboy_req:read_body(R, #{length => 1, period => 5000}) of
        {more, Data, R1} -> {Data, Source(R1)};
        {ok, Data, _} -> {Data, () -> eof}
    end end end,
    Input = input(cowboy_req:has_body(Req) ? Source(Req) : (() -> eof)),
    try environment(Method, Path, Query, maps:to_list(Headers), Scheme, Host, Port, atom_to_binary(Version), address(Peer), Input) of
        Environ0 ->
            Environ = maps:merge(cowboy_websocket:is_upgrade_request(Req) ? Environ0#{~"kylix.upgrade" => true} : Environ0, Extra),
            Out = (M -> out(Key, M)),
            try
                serve(App, Environ, case Limit of none -> Out; _ -> in_time(Limit, Environ, Out, () -> put(Key, Req)) end),
                {ok, get(Key), State}
            catch
                throw:{?MODULE, upgrade, SocketApp, Function, SocketReq} ->
                    Chosen = case SocketReq of
                        #{protocol := Protocol} -> cowboy_req:set_resp_header(~"sec-websocket-protocol", Protocol, Req);
                        _ -> Req
                    end,
                    {cowboy_websocket, Chosen, {socket, SocketApp, Function, SocketReq}, #{compress => SocketApp?.compress ?? false, max_frame_size => SocketApp?.max_message ?? ?MESSAGE}}
            end
    catch
        throw:{?MODULE, bad_path} -> {ok, cowboy_req:reply(400, Req), State}
    end.

%% Another process gives the answer when this one takes too long, and ends it. Before the headers go out this one asks
%% whether it still may: there is only one answer.
-spec in_time({pos_integer(), application()}, environ(), out(), fun(() -> term())) -> out().
in_time({Ms, Late}, Environ, Out, Prepare) ->
    Me = self(),
    Other = spawn(fun() ->
        Ref = monitor(process, Me),
        (fun Wait(Time) -> receive
            {ready, Me} -> Me ! {self(), go};
            {unlimited, Me} -> Wait(infinity);
            {'DOWN', Ref, _, _, _} -> ok
        after Time ->
            logger:error("~ts ~ts: no answer in ~w ms", [Environ."REQUEST_METHOD", Environ."PATH_INFO", Ms]),
            Prepare(),
            serve(Late, Environ, Out),
            exit(Me, shutdown),
            receive {'DOWN', Ref, _, _, _} -> ok after 100 -> exit(Me, kill) end
        end end)(Ms)
    end),
    put({?MODULE, limit}, Other),
    fun({headers, _, _} = M) -> Other ! {ready, Me}, receive {Other, go} -> Out(M) end; (M) -> Out(M) end.

%% ------------------------------------------------------------------------------------------------
%% WebSocket: a function with the method socket, and its events. It runs in the process of the connection, that reads the
%% next message only when the event of the one before has ended.

%% How often who is quiet is asked whether it is still there: Cowboy closes a connection that says nothing for 60 s.
-define(ASK, 25000).

-type message() :: unicode:chardata() | map() | {text | binary, iodata()}.
-type socket() :: #{app := app(), function := own(), req := request() | link(), state := term(), timer := none | reference(),
    streams := #{reference() => kylix_stream:stream()}, reason := none | {error, term()}}.

%% A browser sends the cookies of the user with a connection that any other page asks for. So the page has to be of here.
-spec upgrade(app(), own(), request()) -> no_return().
upgrade(App, Function, Req) ->
    Origin = header(~"origin", Req),
    Host = header(~"host", Req),
    IsKnown = Origin === undefined orelse case App?.origins ?? [] of
        any -> true;
        Known -> Origin in [bytes(K) || K <- Known] orelse lists:last(binary:split(Origin, ~"://")) === Host
    end,
    IsKnown orelse abort(403),
    %% It is no request any more, that has to be answered in some time.
    case erase({?MODULE, limit}) of undefined -> ok; Other -> Other ! {ready, self()}, receive {Other, go} -> ok end end,
    throw({?MODULE, upgrade, App, Function, Req}).

-spec websocket_init({socket, app(), own(), request()}) -> {list(), socket()}.
websocket_init({socket, App, Function, Req}) ->
    _ = received(App, Req.environ),
    _ = erlang:send_after(?ASK, self(), {?MODULE, ask}),
    started(App, Function, Req).

-spec started(app(), own(), request() | link()) -> {list(), socket()}.
started(App, {M, F} = Function, Req) ->
    handled(() -> M:F(Req), #{app => App, function => Function, req => Req, state => none, timer => none, streams => #{}, reason => none}).

-spec websocket_handle(ping | pong | {text | binary | ping | pong, binary()}, socket()) -> {list(), socket()}.
websocket_handle({Kind, Data}, S) when Kind === text; Kind === binary -> told(Kind, Data, S);
websocket_handle(_, S) -> {[], S}.

-spec websocket_info(term(), socket()) -> {list(), socket()}.
websocket_info({?MODULE, ask}, S) -> _ = erlang:send_after(?ASK, self(), {?MODULE, ask}), {[{ping, ~""}], S};
websocket_info({timeout, Timer, ?MODULE}, #{timer := Timer} = S) ->
    case event(S.app, S.function, timeout) of
        [{M, F}] -> handled(() -> M:F(S.state), S);
        [] -> {[{close, 1000, ~""}], S}
    end;
websocket_info({timeout, _, ?MODULE}, S) -> {[], S};
websocket_info({stream, Ref, Items}, #{streams := Streams} = S) when is_map_key(Ref, Streams) ->
    kylix_stream:ask(map_get(Ref, Streams), length(Items)),
    {[frame(I) || I <- Items], S};
websocket_info({'DOWN', Ref, _, _, Why}, #{streams := Streams} = S) when is_map_key(Ref, Streams) ->
    told(info, {stream, Why === normal ? done : {error, Why}}, S#{streams := maps:remove(Ref, Streams)});
websocket_info(Message, S) -> told(info, Message, S).

%% For who has no function for the event, nothing happened.
-spec told(text | binary | info, term(), socket()) -> {list(), socket()}.
told(Event, What, #{app := App, function := Function, state := State} = S) ->
    case event(App, Function, Event) of
        [{M, F}] -> handled(() -> M:F(What, State), S);
        [] -> {[], S}
    end.

%% In an event of a socket, or of connect: the other side is not read any more, until resume(). For who gives what comes to
%% another process, and has too much of it waiting. What was already here still comes. To send goes on.
-spec pause() -> ok.
pause() -> put({?MODULE, listening}, false), ok.
-spec resume() -> ok.
resume() -> put({?MODULE, listening}, true), ok.

%% Who is not read cannot say that it is there.
-spec listening() -> list().
listening() -> case erase({?MODULE, listening}) of
    undefined -> [];
    Is -> [{active, Is}, {set_options, #{idle_timeout => (Is ? 60000 : infinity)}}]
end.

%% What an event gives, as a command of Cowboy. An error is told to the program, in close, and not to the client.
-spec handled(fun(() -> term()), socket()) -> {list(), socket()}.
handled(F, #{timer := Timer} = S0) ->
    Timer === none orelse erlang:cancel_timer(Timer),
    S = S0#{timer := none},
    {Commands, S1} = result(F, S),
    {listening() ++ Commands, S1}.

-spec result(fun(() -> term()), socket()) -> {list(), socket()}.
result(F, #{req := Req} = S) ->
    try case F() of
        {ok, State} -> {[], S#{state := State}};
        {ok, State, Ms} -> {[], in(Ms, S#{state := State})};
        {send, Message, State} -> {[frame(Message)], S#{state := State}};
        {send, Message, State, Ms} -> {[frame(Message)], in(Ms, S#{state := State})};
        {stream, Pipeline, State} ->
            {_, Ref} = Stream = kylix_stream:start(Pipeline),
            kylix_stream:ask(Stream, 2),
            {[], S#{state := State, streams := S.streams.merge(#{Ref => Stream})}};
        {close, State} -> {[{close, 1000, ~""}], S#{state := State}};
        {close, Message, State} -> {[frame(Message), {close, 1000, ~""}], S#{state := State}}
    end
    catch
        throw:{?MODULE, _, _} -> {[{close, 1008, ~""}], S};
        C:R:St -> logger:error("socket ~ts: ~tp", [Req.path, {C, R, St}]), {[{close, 1011, ~""}], S#{reason := {error, R}}}
    end.

-spec in(pos_integer(), socket()) -> socket().
in(Ms, S) -> S#{timer := erlang:start_timer(Ms, self(), ?MODULE)}.

-spec frame(message()) -> {text | binary, iodata()}.
frame({text, Text}) -> {text, bytes(Text)};
frame({binary, Data}) -> {binary, Data};
frame(Map) when is_map(Map) -> {text, Map.to_json()};
frame(Text) -> {text, bytes(Text)}.

%% Cowboy calls it at the end of any request.
-spec terminate(term(), term(), term()) -> ok.
terminate(Why, _, #{app := App, function := Function, state := State, streams := Streams, reason := Reason, req := Req}) ->
    Streams.values().foreach(S -> kylix_stream:stop(S)),
    Told = case Why of
        _ when Reason !== none -> Reason;
        {crash, _, R} -> {error, R};
        {error, _} -> gone;
        timeout -> gone;
        _ -> done
    end,
    _ = [attempt(App, Req, () -> M:F(Told, State)) || {M, F} <- event(App, Function, close)],
    ok;
terminate(_, _, _) -> ok.

%% ------------------------------------------------------------------------------------------------
%% The other side of a WebSocket. F is a function of a module, fun Module:canal/1, and the events are of it, with the same
%% names and answers of a socket of the server: canal.text, canal.info... The connection is of Gun, that is only asked for
%% here, and the events run in a process that is linked to who calls.

%% What F takes. headers: those of the answer of the server; args: the option of this name
-type link() :: #{path := binary(), headers := #{binary() => binary()}, protocol := undefined | binary(), args := term()}.
-type line() :: #{gun := pid(), ref := reference(), monitor := reference(), sent := non_neg_integer(), heard := boolean(), ask := pos_integer(), listening := boolean(), owed := non_neg_integer()}.

%% Gun takes what it has to send in its mailbox. After this many bytes, wait until they went out.
-define(WAITING, 65536).

%% Options: headers, protocols, args, tls (options of ssl), timeout to open, max_message, ping, and retry => Milliseconds, to
%% open it again, always, until F or an event of it gives close. With retry it does not wait for the connection.
-spec connect(unicode:chardata(), fun((link()) -> term()), options()) -> {ok, pid()} | {error, Reason :: term()}.
connect(Url, F, Options ?= #{}) ->
    [external, Module, Function] = [element(2, erlang:fun_info(F, I)) || I <- [type, module, name]],
    {module, _} = code:ensure_loaded(Module),
    App = Options#{events => own_events([{Module, Function}])},
    Where = address_of(Url),
    {ok, _} = application:ensure_all_started(gun),
    Me = self(),
    {Pid, Ref} = spawn_opt(fun() -> linked(Where, App, {Module, Function}, Result -> begin Result === ok orelse unlink(Me), Me ! {?MODULE, self(), Result} end) end, [link, monitor]),
    Result = case Options of
        #{retry := _} -> {ok, Pid};
        _ -> receive {?MODULE, Pid, ok} -> {ok, Pid}; {?MODULE, Pid, Error} -> Error; {'DOWN', Ref, _, _, Why} -> {error, Why} end
    end,
    demonitor(Ref, [flush]),
    Result.

-spec address_of(unicode:chardata()) -> {tcp | tls, Host :: string(), inet:port_number(), Path :: binary(), Query :: binary()}.
address_of(Url) ->
    case uri_string:parse(bytes(Url)) of
        #{scheme := Scheme, host := Host} = Uri when Scheme in [~"ws", ~"wss"] ->
            {Scheme === ~"ws" ? tcp : tls, binary_to_list(Host), Uri?.port ?? (Scheme === ~"ws" ? 80 : 443), Uri.path === ~"" ? ~"/" : Uri.path, case Uri of #{query := Q} -> <<"?", Q/binary>>; _ -> ~"" end};
        _ -> error({bad_url, Url})
    end.

-spec linked(tuple(), app(), own(), fun((ok | {error, term()}) -> term())) -> ok.
linked(Where, App, Function, Tell) ->
    Again = App?.retry,
    IsOver = case dial(Where, App) of
        {ok, Line, Link} ->
            Again === undefined andalso Tell(ok),
            _ = received(App#{late => false}, #{~"REQUEST_METHOD" => ~"GET"}),
            _ = erlang:send_after(Line.ask, self(), {?MODULE, ask, Line.ref}),
            {Commands, S} = started(App, Function, Link),
            does(Commands, Line, S);
        {error, Why} when Again === undefined -> Tell({error, Why}), true;
        {error, Why} -> logger:warning("~ts: ~tp", [element(2, Where), Why]), false
    end,
    case IsOver orelse Again === undefined of
        true -> ok;
        false -> timer:sleep(Again), linked(Where, App, Function, Tell)
    end.

-spec dial(tuple(), app()) -> {ok, line(), link()} | {error, term()}.
dial({Transport, Host, Port, Path, Query}, App) ->
    Time = App?.timeout ?? 10000,
    Protocols = [bytes(P) || P <- App?.protocols ?? []],
    {ok, Gun} = gun:open(Host, Port, #{transport => Transport, protocols => [http], retry => 0, connect_timeout => Time, tls_handshake_timeout => Time,
        tls_opts => case App?.tls ?? [] of Map when is_map(Map) -> maps:to_list(Map); List -> List end}),
    Monitor = monitor(process, Gun),
    Opened = case gun:await_up(Gun, Time, Monitor) of
        {ok, _} ->
            Ws = gun:ws_upgrade(Gun, [Path, Query], [{string:lowercase(bytes(N)), bytes(V)} || {N, V} <- App?.headers ?? []],
                maps:merge(#{flow => 1, compress => App?.compress ?? false, silence_pings => false, closing_timeout => 3000, max_frame_size => App?.max_message ?? ?MESSAGE},
                    Protocols === [] ? #{} : #{protocols => [{P, gun_ws_h} || P <- Protocols]})),
            receive
                {gun_upgrade, Gun, Ws, _, Hs} ->
                    Headers = maps:from_list(Hs),
                    {ok, #{gun => Gun, ref => Ws, monitor => Monitor, sent => 0, heard => true, ask => App?.ping ?? ?ASK, listening => true, owed => 0},
                        #{path => Path, headers => Headers, protocol => Headers?."sec-websocket-protocol", args => App?.args}};
                {gun_response, Gun, Ws, _, Status, _} -> {error, {status, Status}};
                {gun_error, Gun, Ws, Why} -> {error, Why};
                {gun_error, Gun, Why} -> {error, Why};
                {'DOWN', Monitor, _, _, Why} -> {error, cause(Why)}
            after Time -> {error, timeout}
            end;
        {error, {down, Why}} -> {error, cause(Why)};
        Error -> Error
    end,
    element(1, Opened) === error andalso hang(Gun, Monitor),
    Opened.

-spec cause(term()) -> term().
cause({shutdown, Why}) -> cause(Why);
cause(Why) -> Why.

%% Nothing of Gun stays, not even in the mailbox.
-spec hang(pid(), reference()) -> ok.
hang(Gun, Monitor) ->
    demonitor(Monitor, [flush]),
    _ = gun:close(Gun),
    gun:flush(Gun).

%% Gives whether it is over: the application asked for the end.
-spec listen(line(), socket()) -> boolean().
listen(#{gun := Gun, ref := Ref, monitor := Monitor, heard := IsHeard, listening := IsListening} = Line0, S) ->
    Line = case Line0 of
        #{listening := true, owed := N} when N > 0 -> gun:update_flow(Gun, Ref, N), Line0#{owed := 0};
        _ -> Line0
    end,
    receive
        {gun_ws, Gun, Ref, Frame} ->
            %% One more may come, when this one is done.
            Line1 = Line#{heard := true, owed := Line.owed + 1},
            case Frame of
                {close, Code, Why} -> ended({remote, Code, Why}, Line1, S);
                close -> ended(remote, Line1, S);
                _ ->
                    {Commands, S1} = websocket_handle(Frame, S),
                    does(Commands, Line1, S1)
            end;
        {gun_error, Gun, Ref, Why} -> ended({error, Why}, Line, S);
        {gun_error, Gun, Why} -> ended({error, Why}, Line, S);
        {gun_down, Gun, _, Why, _} -> ended({error, Why}, Line, S);
        {'DOWN', Monitor, _, _, Why} -> ended({error, Why}, Line, S);
        {?MODULE, ask, Ref} when IsHeard; not IsListening ->
            _ = erlang:send_after(Line.ask, self(), {?MODULE, ask, Ref}),
            does([{ping, ~""}], Line#{heard := false}, S);
        {?MODULE, ask, Ref} -> ended({error, silent}, Line, S);
        {?MODULE, ask, _} -> listen(Line, S);
        Message -> {Commands, S1} = websocket_info(Message, S), does(Commands, Line, S1)
    end.

%% The same commands that the server gives to Cowboy
-spec does([cow_ws:frame()], line(), socket()) -> boolean().
does([], Line, S) -> listen(Line, S);
does([{active, Is}, _ | T], Line, S) -> does(T, Line#{listening := Is}, S);
does(Frames, #{gun := Gun, ref := Ref, monitor := Monitor, sent := Sent0} = Line, S) ->
    gun:ws_send(Gun, Ref, Frames),
    case lists:last(Frames) of
        {close, Code, _} ->
            %% The answer to it may come after other messages, that no one wants any more.
            gun:update_flow(Gun, Ref, 1000000),
            receive
                {gun_ws, Gun, Ref, Frame} when Frame === close; element(1, Frame) === close -> ok;
                {gun_down, Gun, _, _, _} -> ok;
                {'DOWN', Monitor, _, _, _} -> ok
            after 5000 -> ok
            end,
            _ = ended(stop, Line, S),
            Code === 1000;
        _ ->
            Sent = Sent0 + lists:sum([iolist_size(D) || {_, D} <- Frames]),
            Sent < ?WAITING orelse try sys:get_state(Gun, infinity) catch exit:_ -> gone end,
            listen(Line#{sent := (Sent < ?WAITING ? Sent : 0)}, S)
    end.

-spec ended(term(), line(), socket()) -> false.
ended(Why, #{gun := Gun, monitor := Monitor}, #{timer := Timer} = S) ->
    Timer === none orelse erlang:cancel_timer(Timer),
    hang(Gun, Monitor),
    terminate(Why, none, S),
    false.

-spec address(inet:ip_address()) -> none | binary().
address(Ip) -> case inet:ntoa(Ip) of {error, _} -> none; Text -> list_to_binary(Text) end.

-spec out(term(), {headers, binary(), headers()} | {data, binary()} | fin | abort) -> term().
out(Key, {headers, Status, Headers0}) ->
    Req = get(Key),
    Headers = [{string:lowercase(N), V} || {N, V} <- Headers0],
    Cookies = [V || {~"set-cookie", V} <- Headers],
    Joined = [H || {N, _} = H <- Headers, N !== ~"set-cookie"].fold(#{},
        ({N, V}, M) -> M#{N => (N in M ? <<(map_get(N, M))/binary, ", ", V/binary>> : V)}),
    %% cowboy_req has only a function that writes the attributes by itself, and these are ready.
    Req1 = Cookies === [] ? Req : Req#{resp_cookies => maps:from_list(lists:enumerate(Cookies))},
    put(Key, cowboy_req:stream_reply(Status, Joined, Req1)), ok;
out(Key, {data, Data}) -> cowboy_req:stream_body(Data, nofin, get(Key));
out(Key, fin) ->
    %% With 204 and 304 the answer is already complete.
    case get(Key) of #{has_sent_resp := headers} = Req -> cowboy_req:stream_body(<<>>, fin, Req); _ -> ok end;
out(Key, abort) ->
    %% Cowboy ends a chunked answer as if it were complete when this process fails. Without the
    %% connection the client knows that it is not. In HTTP/2 only the stream fails.
    case get(Key) of #{version := V, pid := Pid} when V !== 'HTTP/2' -> exit(Pid, kill); _ -> ok end,
    exit({?MODULE, aborted}).

%% ------------------------------------------------------------------------------------------------
%% As wsgiref.validate: goes between a server and an application, and fails with {wsgi, Text} if one
%% of them breaks a rule.

-spec validator(application()) -> application().
validator(App) -> fun(Environ, StartResponse) ->
    check_environ(Environ),
    is_function(StartResponse, 3) orelse ?BAD("StartResponse has to be a function of 3 arguments"),
    Key = {?MODULE, validator, make_ref()},
    put(Key, #{started => false, iterating => false, state => open}),
    Body = App(Environ#{~"wsgi.input" := checked_input(map_get(~"wsgi.input", Environ))}, fun(Status, Headers, ExcInfo) ->
        check_start(Status, Headers, ExcInfo),
        #{started := Started} = S = get(Key),
        Started andalso ExcInfo === undefined andalso ?BAD("start_response was called again, without exc_info"),
        <<Code:3/binary, _/binary>> = Status,
        Type = Headers.any(({N, _}) -> string:lowercase(N) === ~"content-type"),
        not Type andalso not no_body(binary_to_integer(Code)) andalso Code not in [~"301", ~"302", ~"303", ~"307", ~"308"] andalso ?BAD("there is no Content-Type"),
        Type andalso no_body(binary_to_integer(Code)) andalso ?BAD(["status ", Code, " has no Content-Type"]),
        Write = StartResponse(Status, Headers, ExcInfo),
        is_function(Write, 1) orelse ?BAD("StartResponse did not give a function to write"),
        put(Key, S#{started := true}),
        fun(Data) ->
            is_binary(Data) orelse ?BAD("write needs a binary"),
            map_get(iterating, get(Key)) andalso ?BAD("write was called while the body was being read"),
            Write(Data)
        end
    end),
    First = case Body of
        {Next, Close} when is_function(Next, 0), is_function(Close, 0) -> Next;
        _ when is_list(Body) -> from_list(Body);
        _ -> ?BAD("the body has to be a list of binaries or {Next, Close}")
    end,
    {checked_next(Key, First), fun() ->
        #{state := State} = S = get_or(Key),
        State === closed andalso ?BAD("the body was closed twice"),
        put(Key, S#{state := closed}),
        case Body of {_, C} -> C(); _ -> ok end
    end}
end.

-spec from_list([binary()]) -> next().
from_list([]) -> fun() -> done end;
from_list([H | T]) -> fun() -> {H, from_list(T)} end;
from_list(_) -> ?BAD("the body has to be a proper list").

%% The process that closes may be another one, when this one was killed.
-spec get_or(term()) -> map().
get_or(Key) -> case get(Key) of undefined -> #{state => open}; S -> S end.

-spec checked_next(term(), next()) -> next().
checked_next(Key, Next) -> fun() ->
    #{state := State} = S = get(Key),
    State !== open andalso ?BAD(["the body was asked for more after being ", atom_to_list(State)]),
    put(Key, S#{iterating := true}),
    Part = Next(),
    #{started := Started} = S1 = get(Key),
    put(Key, S1#{iterating := false}),
    case Part of
        done ->
            Started orelse ?BAD("start_response was not called"),
            put(Key, S1#{iterating := false, state := finished}), done;
        {Data, More} when is_binary(Data), is_function(More, 0) ->
            not Started andalso Data !== <<>> andalso ?BAD("the body started before start_response"),
            {Data, checked_next(Key, More)};
        _ -> ?BAD("a part of the body has to be {Binary, Next} or done")
    end
end.

-spec checked_input(#{atom() => fun()}) -> #{atom() => fun()}.
checked_input(#{read := Read, readline := Line, readlines := Lines} = Input) ->
    Size = fun(F) -> fun(N) ->
        (not (N === all orelse is_integer(N) andalso N >= 0)) andalso ?BAD("the size to read has to be an integer or all"),
        case F(N) of B when is_binary(B), N === all orelse byte_size(B) =< N -> B; _ -> ?BAD("wsgi.input gave something wrong") end
    end end,
    Input#{read := Size(Read), readline := Size(Line), readlines := Lines}.

-spec check_environ(environ()) -> ok.
check_environ(E) ->
    is_map(E) orelse ?BAD("Environ has to be a map"),
    [?BAD(["Environ has no ", K]) || K <- [~"REQUEST_METHOD", ~"SERVER_NAME", ~"SERVER_PORT", ~"wsgi.version", ~"wsgi.url_scheme", ~"wsgi.input",
        ~"wsgi.errors", ~"wsgi.multithread", ~"wsgi.multiprocess", ~"wsgi.run_once"], not is_map_key(K, E)],
    [?BAD(["Environ has ", K, ", that goes without HTTP_"]) || K <- [~"HTTP_CONTENT_TYPE", ~"HTTP_CONTENT_LENGTH"], K in E],
    [?BAD(io_lib:format("not a binary in Environ: ~tp", [K])) || K := V <- E, not is_binary(K) orelse (binary:match(K, ~".") === nomatch andalso not is_binary(V))],
    #{~"wsgi.version" := Version, ~"wsgi.url_scheme" := Scheme, ~"REQUEST_METHOD" := Method, ~"SERVER_NAME" := Name, ~"SERVER_PORT" := Port,
      ~"wsgi.input" := Input, ~"wsgi.errors" := Errors} = E,
    Version !== {1, 0} andalso ?BAD("wsgi.version has to be {1, 0}"),
    Scheme !== ~"http" andalso Scheme !== ~"https" andalso ?BAD("wsgi.url_scheme has to be http or https"),
    <<>> in [Method, Name, Port] andalso ?BAD("an empty variable that cannot be empty"),
    Has = fun(M, Fs) -> is_map(M) andalso Fs.all(({F, A}) -> is_function(maps:get(F, M, none), A)) end,
    Has(Input, [{read, 1}, {readline, 1}, {readlines, 1}, {next, 0}]) orelse ?BAD("wsgi.input lacks functions"),
    Has(Errors, [{write, 1}, {writelines, 1}, {flush, 0}]) orelse ?BAD("wsgi.errors lacks functions"),
    Script = maps:get(~"SCRIPT_NAME", E, <<>>), Path = maps:get(~"PATH_INFO", E, <<>>),
    Script === ~"/" andalso ?BAD("SCRIPT_NAME cannot be /"),
    [?BAD([K, " has to start with /"]) || {K, V} <- [{~"SCRIPT_NAME", Script}, {~"PATH_INFO", Path}], V !== <<>>, binary:first(V) !== $/, V !== ~"*"],
    [?BAD("a bad CONTENT_LENGTH") || #{~"CONTENT_LENGTH" := L} <- [E], not is_number_text(L)],
    ok.
