%% A small web framework, in the manner of Flask. See docs/FLASH.md.
%%
%% The routes are attributes of a module, the HTML comes from kylix_template, and the session is a
%% signed cookie. Between the application and the server is the contract of WSGI (PEP 3333), in Erlang:
%%   Application = fun(Environ, StartResponse) -> Body
%%   StartResponse = fun(Status, Headers, ExcInfo) -> fun(Data) -> ok       ExcInfo: undefined | {Class, Reason, Stack}
%%   Body = [binary()] | {Next, Close}       Next = fun() -> {binary(), Next} | done       Close = fun()
-module(kylix_flash).
%% For kylix build: docs/DEPENDENCIAS.md. The versions that RabbitMQ 4.4.2 uses, for programs with both.
-depends([
    {ranch, "https://github.com/ninenines/ranch", "2.5.0"},
    {cowlib, "https://github.com/ninenines/cowlib", "2.23.0"},
    {cowboy, "https://github.com/ninenines/cowboy", "2.22.0"}
]).
-export([wsgi/1, wsgi/2, run/2, stop/1, validator/1, request/5, environ/4, input/1, init/2]).
-export([render/2, compile_templates/2, url_for/1, url_for/2, redirect/1, redirect/2, abort/1, abort/2, json/1, events/2, stream/1]).
-export([header/2, cookie/2, body/1, form/1, json_body/1, session/1]).
-export([add_header/3, set_cookie/3, set_cookie/4, delete_cookie/2, set_session/2, sign/3, unsign/4]).

-define(CHUNK, 65536).
-define(MONTH, 2678400).
-define(BAD(Text), error({wsgi, Text})).

%% ------------------------------------------------------------------------------------------------
%% The application: from the -route attributes of a module to WSGI

%% Options:
%%   secret => Key | [Key, Older...]    signs the session; the older ones are only accepted
%%   templates => Dir                   read at the start; without it render/2 uses compiled ones
%%   static => Dir                      served at /static/
%%   session_lifetime => Seconds, cookie_secure => boolean(), max_content_length => Bytes
wsgi(Module) -> wsgi(Module, #{}).
wsgi(Module, Options) ->
    Attributes = Module:module_info(attributes),
    Own = [route(R) || {route, Rs} <- Attributes, R <- Rs],
    Static = case Options of #{static := _} -> [route({"/static/<path:filename>", [get], static})]; _ -> [] end,
    Routes = lists:sort(fun(A, B) -> weight(A) =< weight(B) end, Static ++ Own),
    [error({not_exported, {Module, F, 1}}) || {_, _, F} <- Own, not erlang:function_exported(Module, F, 1)],
    Keys = case Options of #{secret := K} when is_binary(K) -> [K]; #{secret := Ks} -> Ks; _ -> [] end,
    [error(short_secret) || K <- Keys, byte_size(K) < 16],
    case Options of #{templates := Dir} -> prepare_templates(Dir); _ -> ok end,
    App = Options#{module => Module, routes => Routes, keys => Keys,
        error_handlers => maps:from_list([E || {errorhandler, Es} <- Attributes, E <- Es])},
    fun(Environ, StartResponse) -> application(App, Environ, StartResponse) end.

%% {Parts, Methods, Function}
route({Path, Methods, Function}) ->
    ["" | Parts] = string:split(Path, "/", all),
    {[part(P, Path) || P <- Parts], lists:usort([list_to_binary(string:uppercase(atom_to_list(M))) || M <- Methods]), Function}.

part([$< | T], Path) ->
    case string:split(string:trim(T, trailing, ">"), ":") of
        [Name] -> {string, list_to_atom(Name)};
        [How, Name] when How =:= "string"; How =:= "int"; How =:= "path" -> {list_to_atom(How), list_to_atom(Name)};
        _ -> error({bad_route, Path})
    end;
part(Text, Path) ->
    [error({bad_route, Path}) || lists:member($<, Text)],
    unicode:characters_to_binary(Text).

%% The most exact route comes first.
weight({Parts, _, _}) -> [case P of {int, _} -> 1; {string, _} -> 2; {path, _} -> 3; _ -> 0 end || P <- Parts].

match([{path, N}], [_ | _] = Ps, Args) -> Args#{N => iolist_to_binary(lists:join($/, Ps))};
match([{string, N} | T], [P | Ps], Args) when P =/= <<>> -> match(T, Ps, Args#{N => P});
match([{int, N} | T], [P | Ps], Args) ->
    case P =/= <<>> andalso << <<C>> || <<C>> <= P, C >= $0, C =< $9 >> =:= P of true -> match(T, Ps, Args#{N => binary_to_integer(P)}); false -> none end;
match([P | T], [P | Ps], Args) -> match(T, Ps, Args);
match([], [], Args) -> Args;
match(_, _, _) -> none.

application(App, Environ, StartResponse) ->
    #{<<"REQUEST_METHOD">> := Method} = Environ,
    Path = maps:get(<<"PATH_INFO">>, Environ, <<>>),
    put(?MODULE, App#{script => maps:get(<<"SCRIPT_NAME">>, Environ, <<>>)}),
    erase({?MODULE, body}),
    Req0 = #{environ => Environ, method => Method, path => Path, args => #{}, query => #{}},
    {Status, Headers, Body} = try
        Req = Req0#{query := query(maps:get(<<"QUERY_STRING">>, Environ, <<>>))},
        try response(dispatch(App, Req), 200)
        catch
            throw:{?MODULE, Code, undefined} -> failed(App, Req, Code, []);
            throw:{?MODULE, _, Response} -> response(Response, 200);
            throw:{?MODULE, not_allowed, Hs, Code} -> failed(App, Req, Code, Hs)
        end
    catch
        throw:{?MODULE, Bad, undefined} -> plain(Bad);
        C:R:St ->
            logger:error("~ts ~ts: ~tp", [Method, Path, {C, R, St}]),
            try failed(App, Req0, 500, []) catch _:_ -> plain(500) end
    end,
    StartResponse(status(Status), Headers, undefined),
    case {Method, Body} of
        {<<"HEAD">>, {_, Close}} -> Close(), [];
        {<<"HEAD">>, _} -> [];
        _ -> Body
    end.

dispatch(#{routes := Routes, module := Module} = App, #{method := Method, path := Path} = Req) ->
    Parts = case Path of <<"/", P/binary>> -> binary:split(P, <<"/">>, [global]); _ -> [<<>>] end,
    Found = [{Ms, F, Args} || {Ps, Ms, F} <- Routes, Args <- [match(Ps, Parts, #{})], Args =/= none],
    Wanted = case Method of <<"HEAD">> -> [<<"HEAD">>, <<"GET">>]; _ -> [Method] end,
    case [{F, Args} || {Ms, F, Args} <- Found, lists:any(fun(M) -> lists:member(M, Ms) end, Wanted)] of
        [{static, #{filename := Name}} | _] when is_map_key(static, App) -> static(Name, Req);
        [{F, Args} | _] -> Module:F(Req#{args := Args});
        [] when Found =/= [] ->
            Ms = lists:append([M || {M, _, _} <- Found]),
            Allow = lists:usort([<<"OPTIONS">> | Ms] ++ [<<"HEAD">> || lists:member(<<"GET">>, Ms)]),
            Hs = [{<<"Allow">>, iolist_to_binary(lists:join(", ", Allow))}],
            case Method of <<"OPTIONS">> -> {200, Hs, <<>>}; _ -> throw({?MODULE, not_allowed, Hs, 405}) end;
        [] ->
            %% As in Flask, "/a" goes to "/a/" if only this one exists.
            case Path =/= <<>> andalso [1 || {Ps, _, _} <- Routes, match(Ps, Parts ++ [<<>>], #{}) =/= none, lists:last(Ps) =:= <<>>] of
                [_ | _] ->
                    #{environ := Environ} = Req,
                    Query = case maps:get(<<"QUERY_STRING">>, Environ, <<>>) of <<>> -> []; Q -> [$?, Q] end,
                    redirect([maps:get(script, get(?MODULE)), quote_path(Path), $/, Query], 308);
                _ -> throw({?MODULE, 404, undefined})
            end
    end.

failed(#{error_handlers := Handlers, module := Module}, Req, Code, Headers) ->
    {S, Hs, Body} = case Handlers of #{Code := F} -> response(Module:F(Req), Code); _ -> plain(Code) end,
    {S, Headers ++ Hs, Body}.

plain(Code) -> response(html([<<"<!doctype html>\n<title>">>, status(Code), <<"</title>\n<h1>">>, status(Code), <<"</h1>\n">>]), Code).

%% What a function of a route may give: {safe, Html}, a text, a map (JSON), {Next, Close}, or
%% {Status, Any} and {Status, Headers, Any} with one of them. A text is no HTML: a value of the user in it would be read as such.
response({S, {_, Hs, B}}, _) when is_integer(S) -> response({S, Hs, B}, S);
response({S, B}, _) when is_integer(S) -> response(B, S);
response({S, Hs, B}, _) when is_integer(S) ->
    {_, Hs1, Body} = response(B, S),
    Given = [string:lowercase(N) || {N, _} <- Hs],
    {S, Hs ++ [H || {N, _} = H <- Hs1, not lists:member(string:lowercase(N), Given)], Body};
response(Map, S) when is_map(Map) -> response({S, json(Map)}, S);
response({safe, Html}, S) -> response(Html, <<"text/html; charset=utf-8">>, S);
response({Next, Close}, S) when is_function(Next) -> {S, content(<<"text/plain; charset=utf-8">>), {Next, Close}};
response(Text, S) -> response(Text, <<"text/plain; charset=utf-8">>, S).

%% Without the second, a browser may look at the text and take it for HTML.
content(Type) -> [{<<"Content-Type">>, Type}, {<<"X-Content-Type-Options">>, <<"nosniff">>}].

response(Text, Type, S) ->
    B = bytes(Text),
    {S, case no_body(S) of true -> []; false -> content(Type) ++ [{<<"Content-Length">>, integer_to_binary(byte_size(B))}] end,
     case B of <<>> -> []; _ -> [B] end}.

bytes(B) when is_binary(B) -> B;
bytes(L) -> case unicode:characters_to_binary(L) of B when is_binary(B) -> B; _ -> iolist_to_binary(L) end.

html(Text) -> {safe, Text}.

%% ------------------------------------------------------------------------------------------------
%% For the functions of the routes

%% {safe, Html}: an answer, or a value for another template.
render(Name, Values) ->
    case persistent_term:get({?MODULE, Name}, none) of
        none -> {safe, (template_module(Name)):render(Values)};
        Render -> case Render(Values) of {ok, Html} -> {safe, Html}; {error, E} -> error({template, Name, E}) end
    end.

template_module(Name) -> list_to_atom(atom_to_list(Name) ++ "_html").

prepare_templates(Dir) -> [begin
    {ok, Text} = file:read_file(File),
    case kylix_template:prepare(Text, html) of
        {ok, Render} -> persistent_term:put({?MODULE, list_to_atom(filename:basename(File, ".html"))}, Render);
        {error, E} -> error({template, unicode:characters_to_list(kylix_grammar:format(File, E))})
    end
end || File <- filelib:wildcard(filename:join(Dir, "*.html"))].

%% Makes a module of each template, so that the program needs neither the texts nor the compiler.
compile_templates(Dir, Out) -> [begin
    {ok, Text} = file:read_file(File),
    Module = template_module(list_to_atom(filename:basename(File, ".html"))),
    case kylix_template:compile(Module, Text, html) of
        {ok, Module, Beam} -> ok = file:write_file(filename:join(Out, atom_to_list(Module) ++ ".beam"), Beam), Module;
        {error, E} -> error({template, unicode:characters_to_list(kylix_grammar:format(File, E))})
    end
end || File <- filelib:wildcard(filename:join(Dir, "*.html"))].

%% The address of a function of a route. What is not part of the path goes to the query.
url_for(Function) -> url_for(Function, #{}).
url_for(Function, Args) ->
    #{routes := Routes, script := Script} = get(?MODULE),
    case [Ps || {Ps, _, F} <- Routes, F =:= Function, lists:all(fun({_, N}) -> is_map_key(N, Args); (_) -> true end, Ps)] of
        [Ps | _] ->
            Path = [[$/, case P of
                {path, N} -> quote_path(bytes(kylix_template:io(map_get(N, Args))));
                {_, N} -> uri_string:quote(bytes(kylix_template:io(map_get(N, Args))));
                _ -> uri_string:quote(P)
            end] || P <- Ps],
            Query = case maps:without([N || {_, N} <- Ps], Args) of
                Rest when Rest =:= #{} -> [];
                Rest -> [$?, uri_string:compose_query([{kylix_template:io(K), bytes(kylix_template:io(V))} || K := V <- Rest])]
            end,
            bytes([Script, Path, Query]);
        [] -> error({no_route, Function, Args})
    end.

quote_path(Path) -> lists:join($/, [uri_string:quote(P) || P <- binary:split(iolist_to_binary(Path), <<"/">>, [global])]).

redirect(Location) -> redirect(Location, 302).
redirect(Location, Status) -> {Status, [{<<"Location">>, bytes(Location)}], <<>>}.

%% Leaves the function with this status, or with this answer.
-spec abort(integer()) -> no_return().
abort(Status) -> throw({?MODULE, Status, undefined}).
-spec abort(integer(), term()) -> no_return().
abort(Status, Response) -> throw({?MODULE, Status, response(Response, Status)}).

json(Value) ->
    {200, [{<<"Content-Type">>, <<"application/json">>}], iolist_to_binary(json:encode(Value))}.

%% A body in parts: Next() -> {Data, Next} | done.
stream(Next) -> {Next, fun() -> ok end}.

%% Server-sent events: Step(State) -> {Data, State} | stop. Data goes to EventSource.onmessage.
events(Step, State) ->
    Next = fun Next(S) -> fun() ->
        case Step(S) of
            {Data, S1} -> {iolist_to_binary([[["data: ", L, $\n] || L <- binary:split(bytes(Data), <<"\n">>, [global])], $\n]), Next(S1)};
            stop -> done
        end
    end end,
    {200, [{<<"Content-Type">>, <<"text/event-stream">>}, {<<"Cache-Control">>, <<"no-cache">>}, {<<"X-Accel-Buffering">>, <<"no">>}], stream(Next(State))}.

header(Name, #{environ := E}) ->
    Key = << <<(case C of $- -> $_; _ when C >= $a, C =< $z -> C - 32; _ -> C end)>> || <<C>> <= iolist_to_binary(Name) >>,
    case Key of
        <<"CONTENT_TYPE">> -> maps:get(Key, E, undefined);
        <<"CONTENT_LENGTH">> -> maps:get(Key, E, undefined);
        _ -> maps:get(<<"HTTP_", Key/binary>>, E, undefined)
    end.

cookie(Name, #{environ := E}) ->
    Pairs = [case binary:split(string:trim(P), <<"=">>) of [N, V] -> {N, string:trim(V, both, "\"")}; [V] -> {<<>>, V} end
        || P <- binary:split(maps:get(<<"HTTP_COOKIE">>, E, <<>>), <<";">>, [global])],
    proplists:get_value(iolist_to_binary(Name), Pairs).

%% The body is read when it is asked for, and only once.
body(#{environ := E}) ->
    case get({?MODULE, body}) of
        undefined ->
            Max = maps:get(max_content_length, get(?MODULE), 1 bsl 20),
            [abort(413) || #{<<"CONTENT_LENGTH">> := L} <- [E], binary_to_integer(L) > Max],
            #{<<"wsgi.input">> := #{read := Read}} = E,
            Body = Read(Max + 1),
            [abort(413) || byte_size(Body) > Max],
            put({?MODULE, body}, Body),
            Body;
        Body -> Body
    end.

%% The fields of an HTML form: #{Name => Value}, the first one of each name.
form(Req) ->
    case content_type(Req) of
        <<"application/x-www-form-urlencoded">> -> query(body(Req));
        _ -> abort(415)
    end.

json_body(Req) ->
    case content_type(Req) of
        <<"application/json">> -> try json:decode(body(Req)) catch error:_ -> abort(400) end;
        _ -> abort(415)
    end.

content_type(Req) ->
    case header(<<"content-type">>, Req) of
        undefined -> <<>>;
        T -> string:lowercase(string:trim(hd(binary:split(T, <<";">>))))
    end.

query(Text) ->
    case catch_error(fun() -> uri_string:dissect_query(Text) end) of
        Pairs when is_list(Pairs) -> maps:from_list(lists:reverse([{K, case V of true -> <<>>; _ -> V end} || {K, V} <- Pairs]));
        _ -> abort(400)
    end.

catch_error(F) -> try F() catch error:E -> {error, E} end.

%% ------------------------------------------------------------------------------------------------
%% Answers with more headers, cookies and the session

add_header(Response, Name, Value) ->
    {S, Hs, B} = whole(Response),
    {S, Hs ++ [{iolist_to_binary(Name), bytes(Value)}], B}.

%% An answer already complete passes through response/2 again: its body is a list or a pair.
whole({S, Hs, B}) when is_integer(S) -> {S1, Hs1, B1} = response({S, Hs, B}, S), {S1, Hs1, B1};
whole(Response) -> response(Response, 200).

%% Options: max_age => Seconds, path, domain, secure, http_only, same_site => lax | strict | none
set_cookie(Response, Name, Value) -> set_cookie(Response, Name, Value, #{}).
set_cookie(Response, Name, Value0, Options) ->
    Value = iolist_to_binary(Value0),
    [error({bad_cookie, Name}) || <<C>> <= <<(iolist_to_binary(Name))/binary, Value/binary>>, C =< 32 orelse C >= 127 orelse lists:member(C, "\",;\\")],
    add_header(Response, <<"Set-Cookie">>, [Name, $=, Value, "; Path=", maps:get(path, Options, "/"),
        case Options of #{domain := D} -> ["; Domain=", D]; _ -> [] end,
        case Options of #{max_age := A} -> ["; Max-Age=", integer_to_binary(A)]; _ -> [] end,
        case Options of #{secure := true} -> "; Secure"; _ -> [] end,
        case Options of #{http_only := true} -> "; HttpOnly"; _ -> [] end,
        case Options of #{same_site := H} -> ["; SameSite=", case H of lax -> "Lax"; strict -> "Strict"; none -> "None" end]; _ -> [] end]).

delete_cookie(Response, Name) -> set_cookie(Response, Name, <<>>, #{max_age => 0}).

%% The session is a map with the types of JSON. Who has the cookie can read it, but not change it.
session(Req) ->
    #{keys := Keys} = App = get(?MODULE),
    case cookie(<<"session">>, Req) of
        undefined -> #{};
        Signed ->
            case unsign(Keys, <<"session">>, maps:get(session_lifetime, App, ?MONTH), Signed) of
                {ok, Json} -> json:decode(Json);
                error -> #{}
            end
    end.

set_session(Response0, Session) ->
    Response = add_header(Response0, <<"Vary">>, <<"Cookie">>),
    #{keys := Keys} = App = get(?MODULE),
    [error(no_secret) || Keys =:= []],
    Options = #{http_only => true, same_site => lax, secure => maps:get(cookie_secure, App, false)},
    case map_size(Session) of
        0 -> set_cookie(Response, <<"session">>, <<>>, Options#{max_age => 0});
        _ ->
            Signed = sign(Keys, <<"session">>, iolist_to_binary(json:encode(Session))),
            [error(session_too_large) || byte_size(Signed) > 3800],
            set_cookie(Response, <<"session">>, Signed, Options#{max_age => maps:get(session_lifetime, App, ?MONTH)})
    end.

%% Data.Time.Signature. What the text is for takes part in the key: one cannot be used as another.
sign([Key | _], For, Data) ->
    Text = <<(encode64(Data))/binary, $., (integer_to_binary(os:system_time(second)))/binary>>,
    <<Text/binary, $., (encode64(signature(Key, For, Text)))/binary>>.

unsign(Keys, For, MaxAge, Signed) ->
    maybe
        [Data, Time, Signature] ?= binary:split(Signed, <<".">>, [global]),
        {ok, S} ?= decode64(Signature),
        true ?= lists:any(fun(K) -> byte_size(S) =:= 32 andalso crypto:hash_equals(S, signature(K, For, <<Data/binary, $., Time/binary>>)) end, Keys),
        true ?= os:system_time(second) - binary_to_integer(Time) =< MaxAge,
        decode64(Data)
    else
        _ -> error
    end.

signature(Key, For, Text) -> crypto:mac(hmac, sha256, crypto:mac(hmac, sha256, Key, [<<"kylix_flash.">>, For]), Text).
encode64(Data) -> base64:encode(Data, #{mode => urlsafe, padding => false}).
decode64(Text) -> try {ok, base64:decode(Text, #{mode => urlsafe, padding => false})} catch error:_ -> error end.

%% ------------------------------------------------------------------------------------------------
%% Files

static(Name, Req) ->
    #{static := Dir} = get(?MODULE),
    Bad = lists:any(fun(P) -> P =:= <<>> orelse P =:= <<"..">> orelse P =:= <<".">> end, binary:split(Name, <<"/">>, [global]))
        orelse binary:match(Name, [<<0>>, <<"\\">>]) =/= nomatch,
    Path = filename:join(Dir, Name),
    case not Bad andalso file:read_file_info(Path, [raw, {time, posix}]) of
        {ok, Info} when element(3, Info) =:= regular ->
            Size = element(2, Info),
            Tag = iolist_to_binary([$", integer_to_binary(element(6, Info), 16), $-, integer_to_binary(Size, 16), $"]),
            Hs = [{<<"ETag">>, Tag}, {<<"Cache-Control">>, <<"no-cache">>}],
            case header(<<"if-none-match">>, Req) of
                Tag -> {304, Hs, <<>>};
                _ ->
                    {ok, File} = file:open(Path, [read, raw, binary]),
                    Next = fun Next() -> case file:read(File, ?CHUNK) of {ok, Data} -> {Data, Next}; eof -> done end end,
                    {200, [{<<"Content-Type">>, mime(filename:extension(Name))}, {<<"Content-Length">>, integer_to_binary(Size)} | Hs], {Next, fun() -> file:close(File) end}}
            end;
        _ -> abort(404)
    end.

mime(<<".html">>) -> <<"text/html; charset=utf-8">>;
mime(<<".css">>) -> <<"text/css; charset=utf-8">>;
mime(<<".js">>) -> <<"text/javascript; charset=utf-8">>;
mime(<<".txt">>) -> <<"text/plain; charset=utf-8">>;
mime(<<".json">>) -> <<"application/json">>;
mime(<<".svg">>) -> <<"image/svg+xml">>;
mime(<<".png">>) -> <<"image/png">>;
mime(<<".jpg">>) -> <<"image/jpeg">>;
mime(<<".gif">>) -> <<"image/gif">>;
mime(<<".webp">>) -> <<"image/webp">>;
mime(<<".ico">>) -> <<"image/x-icon">>;
mime(<<".woff2">>) -> <<"font/woff2">>;
mime(<<".pdf">>) -> <<"application/pdf">>;
mime(_) -> <<"application/octet-stream">>.

status(Code) -> <<(integer_to_binary(Code))/binary, $\s, (reason(Code))/binary>>.

reason(200) -> <<"OK">>;
reason(201) -> <<"Created">>;
reason(202) -> <<"Accepted">>;
reason(204) -> <<"No Content">>;
reason(206) -> <<"Partial Content">>;
reason(301) -> <<"Moved Permanently">>;
reason(302) -> <<"Found">>;
reason(303) -> <<"See Other">>;
reason(304) -> <<"Not Modified">>;
reason(307) -> <<"Temporary Redirect">>;
reason(308) -> <<"Permanent Redirect">>;
reason(400) -> <<"Bad Request">>;
reason(401) -> <<"Unauthorized">>;
reason(403) -> <<"Forbidden">>;
reason(404) -> <<"Not Found">>;
reason(405) -> <<"Method Not Allowed">>;
reason(406) -> <<"Not Acceptable">>;
reason(409) -> <<"Conflict">>;
reason(410) -> <<"Gone">>;
reason(412) -> <<"Precondition Failed">>;
reason(413) -> <<"Content Too Large">>;
reason(415) -> <<"Unsupported Media Type">>;
reason(422) -> <<"Unprocessable Content">>;
reason(429) -> <<"Too Many Requests">>;
reason(500) -> <<"Internal Server Error">>;
reason(501) -> <<"Not Implemented">>;
reason(502) -> <<"Bad Gateway">>;
reason(503) -> <<"Service Unavailable">>;
reason(504) -> <<"Gateway Timeout">>;
reason(_) -> <<"Status">>.

%% ------------------------------------------------------------------------------------------------
%% The side of the server of WSGI. Out receives {headers, Status, Headers}, {data, Binary}, fin or
%% abort: the last one says that the answer cannot be completed and the connection has to close.

serve(App, Environ, Out) ->
    Key = {?MODULE, server},
    put(Key, #{status => none, sent => false, left => infinity, out => Out, head => map_get(<<"REQUEST_METHOD">>, Environ) =:= <<"HEAD">>}),
    try
        Body = App(Environ, fun start_response/3),
        Watcher = watch(Body),
        try iterate(Body, true) after close(Body, Watcher) end,
        case get(Key) of
            #{sent := false} -> send_headers(0), Out(fin);
            #{left := Left, head := false} when is_integer(Left), Left > 0 ->
                logger:error("~ts: the body has ~p bytes less than its Content-Length", [maps:get(<<"PATH_INFO">>, Environ, <<>>), Left]),
                Out(abort);
            _ -> Out(fin)
        end
    catch
        throw:{?MODULE, too_long} ->
            logger:error("~ts: the body is longer than its Content-Length", [maps:get(<<"PATH_INFO">>, Environ, <<>>)]),
            Out(fin);
        exit:{?MODULE, aborted} -> exit({?MODULE, aborted});
        C:R:St ->
            logger:error("~ts: ~tp", [maps:get(<<"PATH_INFO">>, Environ, <<>>), {C, R, St}]),
            case get(Key) of
                #{sent := true} -> Out(abort);
                S ->
                    Text = <<"Internal Server Error\n">>,
                    put(Key, S#{status := {<<"500 Internal Server Error">>, [{<<"Content-Type">>, <<"text/plain">>}]}, left := infinity}),
                    send_headers(byte_size(Text)),
                    data(Text),
                    Out(fin)
            end
    after
        erase(Key)
    end.

start_response(Status, Headers, ExcInfo) ->
    Key = {?MODULE, server},
    check_start(Status, Headers, ExcInfo),
    #{status := Before, sent := Sent} = S = get(Key),
    case ExcInfo of
        undefined when Before =/= none -> ?BAD("start_response was called again, without exc_info");
        {C, R, St} when Sent -> erlang:raise(C, R, St);
        _ -> put(Key, S#{status := {Status, Headers}})
    end,
    fun(Data) -> [?BAD("write needs a binary") || not is_binary(Data)], send(Data, unknown) end.

%% One part goes out before the next one is asked for. Of a list with one part the length is known.
iterate([One], First) -> send(One, case First of true -> size; false -> unknown end);
iterate([Data | T], _) -> send(Data, unknown), iterate(T, false);
iterate([], _) -> ok;
iterate({Next, _}, _) -> parts(Next).

parts(Next) ->
    case Next() of
        {Data, More} -> send(Data, unknown), parts(More);
        done -> ok
    end.

send(Data, _) when not is_binary(Data) -> ?BAD("a part of the body is not a binary");
send(<<>>, _) -> ok;
send(Data, Length) ->
    case get({?MODULE, server}) of
        #{sent := false} -> send_headers(case Length of size -> byte_size(Data); _ -> unknown end);
        _ -> ok
    end,
    data(Data).

%% The headers wait for the first data. Length is that of the whole body, or unknown.
send_headers(Length) ->
    Key = {?MODULE, server},
    #{status := Status, out := Out, head := Head} = S = get(Key),
    case Status of
        none -> ?BAD("start_response was not called");
        {Text, Headers} ->
            Given = [binary_to_integer(V) || {N, V} <- Headers, string:lowercase(N) =:= <<"content-length">>],
            <<Code:3/binary, _/binary>> = Text,
            None = no_body(binary_to_integer(Code)),
            All = case Given of [] when is_integer(Length), not None, not Head -> Headers ++ [{<<"Content-Length">>, integer_to_binary(Length)}]; _ -> Headers end,
            put(Key, S#{sent := true, left := case Given of _ when None -> none; [N | _] -> N; [] -> infinity end}),
            Out({headers, Text, All})
    end.

data(Data) ->
    Key = {?MODULE, server},
    #{left := Left, out := Out, head := Head} = S = get(Key),
    if
        Left =:= none; Head -> ok;
        byte_size(Data) =< Left ->
            put(Key, S#{left := case Left of infinity -> infinity; _ -> Left - byte_size(Data) end}),
            Out({data, Data});
        true ->
            [Out({data, binary:part(Data, 0, Left)}) || Left > 0],
            throw({?MODULE, too_long})
    end.

no_body(S) -> S =:= 204 orelse S =:= 304 orelse S < 200.

%% Close runs once, also if the client goes away and this process is killed.
watch({_, Close}) ->
    Me = self(),
    {Pid, _} = spawn_monitor(fun() ->
        Ref = monitor(process, Me),
        receive {closed, Me} -> ok; {'DOWN', Ref, _, _, _} -> Close() end
    end),
    Pid;
watch(_) -> none.

close({_, Close}, Watcher) ->
    Watcher ! {closed, self()},
    receive {'DOWN', _, process, Watcher, _} -> ok end,
    Close();
close(_, _) -> ok.

%% The rules for what start_response is given
check_start(Status, Headers, ExcInfo) ->
    case Status of
        <<A, B, C, " ", R, _/binary>> when A >= $1, A =< $9, B >= $0, B =< $9, C >= $0, C =< $9, R > 32 -> text(Status, "status");
        _ -> ?BAD("the status has to be a binary such as <<\"200 OK\">>")
    end,
    [?BAD("the status has a space at the end") || binary:last(Status) =:= $\s],
    [?BAD("the headers have to be a list of {Name, Value}") || not is_list(Headers)],
    [case H of
        {N, V} when is_binary(N), is_binary(V), N =/= <<>> ->
            [?BAD(["bad name of header: ", N]) || <<C>> <= N, C =< 32 orelse C >= 127 orelse lists:member(C, "()<>@,;:\\\"/[]?={}")],
            text(V, N),
            [?BAD(["a header of the connection is for the server: ", N]) || lists:member(string:lowercase(N), [<<"connection">>, <<"keep-alive">>, <<"proxy-authenticate">>,
                <<"proxy-authorization">>, <<"te">>, <<"trailers">>, <<"transfer-encoding">>, <<"upgrade">>])];
        _ -> ?BAD("a header has to be {Name, Value}, two binaries")
    end || H <- Headers],
    case ExcInfo of
        undefined -> ok;
        {_, _, St} when is_list(St) -> ok;
        _ -> ?BAD("exc_info has to be undefined or {Class, Reason, Stacktrace}")
    end.

text(Text, Name) -> [?BAD(["a control character in ", Name]) || <<C>> <= Text, C < 32 orelse C =:= 127], ok.

%% wsgi.input: it ends where the body ends. Source() -> {Data, Source} | eof.
input(Body) when is_binary(Body) -> input(fun() -> {Body, fun() -> eof end} end);
input(Source) ->
    Key = {?MODULE, make_ref()},
    put(Key, {<<>>, Source}),
    Read = fun(N) -> read(Key, N) end,
    Line = fun(N) -> line(Key, N) end,
    #{read => Read, readline => Line,
      readlines => fun Lines(Hint) -> case Line(all) of
          <<>> -> [];
          L when is_integer(Hint), Hint > 0, byte_size(L) >= Hint -> [L];
          L when is_integer(Hint), Hint > 0 -> [L | Lines(Hint - byte_size(L))];
          L -> [L | Lines(Hint)]
      end end,
      next => fun Next() -> case Line(all) of <<>> -> done; L -> {L, Next} end end}.

read(Key, N) ->
    case get(Key) of
        {Buffer, _} when is_integer(N), byte_size(Buffer) >= N -> take(Key, N);
        {Buffer, eof} -> take(Key, byte_size(Buffer));
        _ -> more(Key), read(Key, N)
    end.

line(Key, N) ->
    {Buffer, Source} = get(Key),
    case binary:match(Buffer, <<"\n">>) of
        {At, 1} when is_integer(N) -> take(Key, min(N, At + 1));
        {At, 1} -> take(Key, At + 1);
        nomatch when is_integer(N), byte_size(Buffer) >= N -> take(Key, N);
        nomatch when Source =:= eof -> take(Key, byte_size(Buffer));
        nomatch -> more(Key), line(Key, N)
    end.

take(Key, N) ->
    {Buffer, Source} = get(Key),
    <<Data:N/binary, Rest/binary>> = Buffer,
    put(Key, {Rest, Source}),
    Data.

more(Key) ->
    {Buffer, Source} = get(Key),
    put(Key, case Source() of {Data, Next} -> {<<Buffer/binary, Data/binary>>, Next}; eof -> {Buffer, eof} end).

errors() ->
    Write = fun(Text) -> io:put_chars(standard_error, Text), ok end,
    #{write => Write, writelines => fun(Lines) -> lists:foreach(Write, Lines) end, flush => fun() -> ok end}.

%% ------------------------------------------------------------------------------------------------
%% A server without a network, for tests: {Status, Headers, Body}

request(App, Method, Target, Headers, Body) ->
    Me = self(),
    {Pid, Ref} = spawn_monitor(fun() -> serve(App, environ(Method, Target, Headers, Body), fun(M) -> Me ! {self(), M}, ok end) end),
    (fun Loop(S, Hs, Data) ->
        receive
            {Pid, {headers, S1, Hs1}} -> Loop(S1, Hs1, Data);
            {Pid, {data, D}} -> Loop(S, Hs, [Data, D]);
            {Pid, abort} -> demonitor(Ref, [flush]), {aborted, S, Hs, iolist_to_binary(Data)};
            {Pid, fin} -> demonitor(Ref, [flush]), {S, Hs, iolist_to_binary(Data)};
            {'DOWN', Ref, _, _, Why} -> {down, Why}
        end
    end)(none, [], []).

environ(Method, Target, Headers, Body) ->
    {Path, Query} = case binary:split(iolist_to_binary(Target), <<"?">>) of [P, Q] -> {P, Q}; [P] -> {P, <<>>} end,
    environment(iolist_to_binary(Method), Path, Query, [{string:lowercase(iolist_to_binary(N)), iolist_to_binary(V)} || {N, V} <- Headers]
        ++ [{<<"content-length">>, integer_to_binary(byte_size(Body))} || Body =/= <<>>],
        <<"http">>, <<"localhost">>, 80, <<"HTTP/1.1">>, <<"127.0.0.1">>, input(Body)).

environment(Method, Path, Query, Headers, Scheme, Host, Port, Version, Peer, Input) ->
    %% A name with "_" could pass for one with "-", and is left out as other servers do.
    (maps:from_list([{case N of
            <<"content-type">> -> <<"CONTENT_TYPE">>;
            <<"content-length">> -> <<"CONTENT_LENGTH">>;
            _ -> <<"HTTP_", (<< <<(case C of $- -> $_; _ -> string:to_upper(C) end)>> || <<C>> <= N >>)/binary>>
        end, V} || {N, V} <- Headers, binary:match(N, <<"_">>) =:= nomatch, N =/= <<"proxy">>] ++
        [{<<"REMOTE_ADDR">>, Peer} || Peer =/= none]))#{
        <<"REQUEST_METHOD">> => Method, <<"SCRIPT_NAME">> => <<>>, <<"PATH_INFO">> => unquote(Path), <<"QUERY_STRING">> => Query,
        <<"SERVER_NAME">> => case Host of <<>> -> <<"localhost">>; _ -> Host end, <<"SERVER_PORT">> => integer_to_binary(Port),
        <<"SERVER_PROTOCOL">> => Version, <<"wsgi.version">> => {1, 0}, <<"wsgi.url_scheme">> => Scheme, <<"wsgi.input">> => Input,
        <<"wsgi.input_terminated">> => true, <<"wsgi.errors">> => errors(), <<"wsgi.multithread">> => true, <<"wsgi.multiprocess">> => false, <<"wsgi.run_once">> => false}.

unquote(<<$%, H, L, T/binary>>) -> <<(try binary_to_integer(<<H, L>>, 16) of N when H =/= $-, H =/= $+ -> N; _ -> throw({?MODULE, bad_path}) catch error:_ -> throw({?MODULE, bad_path}) end), (unquote(T))/binary>>;
unquote(<<$%, _/binary>>) -> throw({?MODULE, bad_path});
unquote(<<C, T/binary>>) -> <<C, (unquote(T))/binary>>;
unquote(<<>>) -> <<>>.

%% ------------------------------------------------------------------------------------------------
%% Cowboy

%% App is a WSGI application, or a module with routes. Options: those of wsgi/2, and ip, port (8080),
%% name, environ => a map to add to each Environ, cowboy => options of the protocol. {ok, Port}.
run(Module, Options) when is_atom(Module) -> run(wsgi(Module, Options), Options);
run(App, Options) ->
    {ok, _} = application:ensure_all_started([crypto, cowboy]),
    Name = maps:get(name, Options, ?MODULE),
    {ok, _} = cowboy:start_clear(Name, [{port, maps:get(port, Options, 8080)}, {ip, maps:get(ip, Options, {0, 0, 0, 0})}],
        maps:merge(#{env => #{dispatch => cowboy_router:compile([{'_', [{'_', ?MODULE, {App, maps:get(environ, Options, #{})}}]}])},
            reset_idle_timeout_on_send => true}, maps:get(cowboy, Options, #{}))),
    {ok, ranch:get_port(Name)}.

stop(Name) -> cowboy:stop_listener(Name).

%% The handler
init(Req, {App, Extra} = State) ->
    Key = {?MODULE, cowboy},
    put(Key, Req),
    #{method := Method, path := Path, qs := Query, headers := Headers, scheme := Scheme, host := Host, port := Port, version := Version, peer := {Peer, _}} = Req,
    Source = fun Source() -> case cowboy_req:read_body(get(Key), #{length => ?CHUNK, period => 5000}) of
        {more, Data, R} -> put(Key, R), {Data, Source};
        {ok, Data, R} -> put(Key, R), {Data, fun() -> eof end}
    end end,
    Input = input(case cowboy_req:has_body(Req) of true -> Source; false -> fun() -> eof end end),
    try environment(Method, Path, Query, maps:to_list(Headers), Scheme, Host, Port, atom_to_binary(Version), address(Peer), Input) of
        Environ -> serve(App, maps:merge(Environ, Extra), fun(M) -> out(Key, M) end), {ok, get(Key), State}
    catch
        throw:{?MODULE, bad_path} -> {ok, cowboy_req:reply(400, Req), State}
    end.

address(Ip) -> case inet:ntoa(Ip) of {error, _} -> none; Text -> list_to_binary(Text) end.

out(Key, {headers, Status, Headers0}) ->
    Req = get(Key),
    Headers = [{string:lowercase(N), V} || {N, V} <- Headers0],
    Cookies = [V || {<<"set-cookie">>, V} <- Headers],
    Joined = lists:foldl(fun({N, V}, M) -> case M of #{N := V0} -> M#{N := <<V0/binary, ", ", V/binary>>}; _ -> M#{N => V} end end,
        #{}, [H || {N, _} = H <- Headers, N =/= <<"set-cookie">>]),
    %% cowboy_req has only a function that writes the attributes by itself, and these are ready.
    Req1 = case Cookies of [] -> Req; _ -> Req#{resp_cookies => maps:from_list(lists:enumerate(Cookies))} end,
    put(Key, cowboy_req:stream_reply(Status, Joined, Req1)), ok;
out(Key, {data, Data}) -> cowboy_req:stream_body(Data, nofin, get(Key));
out(Key, fin) ->
    %% With 204 and 304 the answer is already complete.
    case get(Key) of #{has_sent_resp := headers} = Req -> cowboy_req:stream_body(<<>>, fin, Req); _ -> ok end;
out(Key, abort) ->
    %% Cowboy ends a chunked answer as if it were complete when this process fails. Without the
    %% connection the client knows that it is not. In HTTP/2 only the stream fails.
    case get(Key) of #{version := V, pid := Pid} when V =/= 'HTTP/2' -> exit(Pid, kill); _ -> ok end,
    exit({?MODULE, aborted}).

%% ------------------------------------------------------------------------------------------------
%% As wsgiref.validate: goes between a server and an application, and fails with {wsgi, Text} if one
%% of them breaks a rule.

validator(App) -> fun(Environ, StartResponse) ->
    check_environ(Environ),
    [?BAD("StartResponse has to be a function of 3 arguments") || not is_function(StartResponse, 3)],
    Key = {?MODULE, validator, make_ref()},
    put(Key, #{started => false, iterating => false, state => open}),
    Body = App(Environ#{<<"wsgi.input">> := checked_input(map_get(<<"wsgi.input">>, Environ))}, fun(Status, Headers, ExcInfo) ->
        check_start(Status, Headers, ExcInfo),
        #{started := Started} = S = get(Key),
        [?BAD("start_response was called again, without exc_info") || Started, ExcInfo =:= undefined],
        <<Code:3/binary, _/binary>> = Status,
        Type = lists:any(fun({N, _}) -> string:lowercase(N) =:= <<"content-type">> end, Headers),
        [?BAD("there is no Content-Type") || not Type, not no_body(binary_to_integer(Code)), not lists:member(Code, [<<"301">>, <<"302">>, <<"303">>, <<"307">>, <<"308">>])],
        [?BAD(["status ", Code, " has no Content-Type"]) || Type, no_body(binary_to_integer(Code))],
        Write = StartResponse(Status, Headers, ExcInfo),
        [?BAD("StartResponse did not give a function to write") || not is_function(Write, 1)],
        put(Key, S#{started := true}),
        fun(Data) ->
            [?BAD("write needs a binary") || not is_binary(Data)],
            [?BAD("write was called while the body was being read") || map_get(iterating, get(Key))],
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
        [?BAD("the body was closed twice") || State =:= closed],
        put(Key, S#{state := closed}),
        case Body of {_, C} -> C(); _ -> ok end
    end}
end.

from_list([]) -> fun() -> done end;
from_list([H | T]) -> fun() -> {H, from_list(T)} end;
from_list(_) -> ?BAD("the body has to be a proper list").

%% The process that closes may be another one, when this one was killed.
get_or(Key) -> case get(Key) of undefined -> #{state => open}; S -> S end.

checked_next(Key, Next) -> fun() ->
    #{state := State} = S = get(Key),
    [?BAD(["the body was asked for more after being ", atom_to_list(State)]) || State =/= open],
    put(Key, S#{iterating := true}),
    Part = Next(),
    #{started := Started} = S1 = get(Key),
    put(Key, S1#{iterating := false}),
    case Part of
        done ->
            [?BAD("start_response was not called") || not Started],
            put(Key, S1#{iterating := false, state := finished}), done;
        {Data, More} when is_binary(Data), is_function(More, 0) ->
            [?BAD("the body started before start_response") || not Started, Data =/= <<>>],
            {Data, checked_next(Key, More)};
        _ -> ?BAD("a part of the body has to be {Binary, Next} or done")
    end
end.

checked_input(#{read := Read, readline := Line, readlines := Lines} = Input) ->
    Size = fun(F) -> fun(N) ->
        [?BAD("the size to read has to be an integer or all") || not (N =:= all orelse is_integer(N) andalso N >= 0)],
        case F(N) of B when is_binary(B), N =:= all orelse byte_size(B) =< N -> B; _ -> ?BAD("wsgi.input gave something wrong") end
    end end,
    Input#{read := Size(Read), readline := Size(Line), readlines := Lines}.

check_environ(E) ->
    [?BAD("Environ has to be a map") || not is_map(E)],
    [?BAD(["Environ has no ", K]) || K <- [<<"REQUEST_METHOD">>, <<"SERVER_NAME">>, <<"SERVER_PORT">>, <<"wsgi.version">>, <<"wsgi.url_scheme">>, <<"wsgi.input">>,
        <<"wsgi.errors">>, <<"wsgi.multithread">>, <<"wsgi.multiprocess">>, <<"wsgi.run_once">>], not is_map_key(K, E)],
    [?BAD(["Environ has ", K, ", that goes without HTTP_"]) || K <- [<<"HTTP_CONTENT_TYPE">>, <<"HTTP_CONTENT_LENGTH">>], is_map_key(K, E)],
    [?BAD(io_lib:format("not a binary in Environ: ~tp", [K])) || K := V <- E, not is_binary(K) orelse (binary:match(K, <<".">>) =:= nomatch andalso not is_binary(V))],
    #{<<"wsgi.version">> := Version, <<"wsgi.url_scheme">> := Scheme, <<"REQUEST_METHOD">> := Method, <<"SERVER_NAME">> := Name, <<"SERVER_PORT">> := Port,
      <<"wsgi.input">> := Input, <<"wsgi.errors">> := Errors} = E,
    [?BAD("wsgi.version has to be {1, 0}") || Version =/= {1, 0}],
    [?BAD("wsgi.url_scheme has to be http or https") || Scheme =/= <<"http">>, Scheme =/= <<"https">>],
    [?BAD("an empty variable that cannot be empty") || lists:member(<<>>, [Method, Name, Port])],
    Has = fun(M, Fs) -> is_map(M) andalso lists:all(fun({F, A}) -> is_function(maps:get(F, M, none), A) end, Fs) end,
    [?BAD("wsgi.input lacks functions") || not Has(Input, [{read, 1}, {readline, 1}, {readlines, 1}, {next, 0}])],
    [?BAD("wsgi.errors lacks functions") || not Has(Errors, [{write, 1}, {writelines, 1}, {flush, 0}])],
    Script = maps:get(<<"SCRIPT_NAME">>, E, <<>>), Path = maps:get(<<"PATH_INFO">>, E, <<>>),
    [?BAD("SCRIPT_NAME cannot be /") || Script =:= <<"/">>],
    [?BAD([K, " has to start with /"]) || {K, V} <- [{<<"SCRIPT_NAME">>, Script}, {<<"PATH_INFO">>, Path}], V =/= <<>>, binary:first(V) =/= $/, V =/= <<"*">>],
    [?BAD("a bad CONTENT_LENGTH") || #{<<"CONTENT_LENGTH">> := L} <- [E], L =:= <<>> orelse << <<C>> || <<C>> <= L, C >= $0, C =< $9 >> =/= L],
    ok.
