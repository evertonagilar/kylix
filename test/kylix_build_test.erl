%%%-------------------------------------------------------------------
%%% kylix build: executables that run alone. Each one is started with an
%%% environment that has nothing of Kylix, and with variables that would
%%% break an Erlang that read them.
%%%-------------------------------------------------------------------
-module(kylix_build_test).
-export([run/0]).

run() ->
    ok = filelib:ensure_dir("exe/x"),
    Tests = tool() ++ provider() ++ service() ++ website() ++ mistakes() ++ sources() ++ dependencies() ++ vfs_and_project(),
    [io:format("FAIL ~ts~n  expected ~tp~n  got      ~tp~n", [N, E, G]) || {N, E, G} <- Tests, E =/= G],
    Failed = length([N || {N, E, G} <- Tests, E =/= G]),
    io:format("build: ~w of ~w passed~n", [length(Tests) - Failed, length(Tests)]),
    halt(min(1, Failed)).

sh(Command) ->
    os:cmd("cd exe && { " ++ Command ++ "; echo \"rc=$?\"; } 2>&1").

%% The rest of the environment is empty.
alone(Command) -> sh("env -i ERL_FLAGS=-invalid ERL_AFLAGS='-s none' ROOTDIR=/none ERL_LIBS=/none " ++ Command).

build(Args) -> sh(filename:join([code:root_dir(), "bin", "kylix"]) ++ " build " ++ Args).

file(Name, Text) ->
    ok = filelib:ensure_dir("exe/" ++ Name),
    ok = file:write_file("exe/" ++ Name, unicode:characters_to_binary(Text)).

%% -------------------------------------------------------------------
%% A Program with main/1
%% -------------------------------------------------------------------

tool() ->
    file("tool.erl", "-module(tool).\n-export([main/1]).\n"
        "main([\"args\" | As]) -> io:format(\"~tp~n\", [As]);\n"
        "main([\"halt\"]) -> halt(3);\n"
        "main([\"error\"]) -> tool_other:fail(1);\n"
        "main([\"stdin\"]) -> io:put_chars(string:uppercase(io:get_line(\"\")));\n"
        "main([\"env\"]) -> io:format(\"~p~n\", [[os:getenv(V) || V <- [\"ROOTDIR\", \"BINDIR\", \"PATH\", \"EMU\"]]]);\n"
        "main([\"libs\"]) ->\n"
        "    T = ets:new(t, []), true = ets:insert(T, {a, 1}),\n"
        "    <<\"abc\">> = zlib:uncompress(zlib:compress(<<\"abc\">>)),\n"
        "    X = {re:run(\"abc\", \"b\"), ets:tab2list(T), math:fmod(7.5, 2), json:decode(<<\"[1]\">>), byte_size(crypto:hash(sha256, \"a\"))},\n"
        "    io:format(\"~p~n\", [X]);\n"
        "main([\"files\"]) ->\n"
        "    F = code:which(lists), Root = code:root_dir(),\n"
        "    {ok, B} = file:read_file(F), {ok, H} = file:open(F, [read, binary, raw]),\n"
        "    X = {{ok, binary:part(B, 10, 20)} =:= file:pread(H, 10, 20), {ok, filelib:file_size(F)} =:= file:position(H, eof),\n"
        "         filelib:is_dir(filename:dirname(F)), lists:sort(element(2, file:list_dir(Root))), file:read_file(Root ++ \"/none\"), file:read_file(Root ++ \"/lib\"),\n"
        "         file:write_file(Root ++ \"/x\", \"\"), file:list_dir(F), filelib:is_regular(filename:dirname(F) ++ \"/../ebin/./lists.beam\"),\n"
        "         file:write_file(\"written\", \"abc\"), file:read_file(\"written\")},\n"
        "    io:format(\"~0p~n\", [X])."),
    file("tool_other.erl", "-module(tool_other).\n-export([fail/1]).\n\nfail(X) -> error({failed, X})."),
    Built = build("--app crypto -o tool tool.erl tool_other.erl"),
    Run = fun(As) -> alone("./tool " ++ As) end,
    Error = Run("error"),
    [
        {"build", {match, []}, re:run(Built, "^tool: [5-7]\\.[0-9] MB, with kernel stdlib crypto\nrc=0\n$", [{capture, none}]) =:= match andalso {match, []}},
        {"arguments", "[\"-extra\",\"a b\",\"-target\",\"-version\",\"--\",\"+S\",\"olá\"]\nrc=0\n", unicode(Run("args -extra 'a b' -target -version -- +S olá"))},
        {"halt", "rc=3\n", Run("halt")},
        {"error", {true, true, true}, {has(Error, "{failed,1}"), has(Error, "{line,4}"), has(Error, "rc=1")}},
        {"stdin", "ABC\nrc=0\n", sh("echo abc | env -i ./tool stdin")},
        {"environment", "[\"/none\",false,false,false]\nrc=0\n", Run("env")},
        {"libraries", "{{match,[{1,1}]},[{a,1}],1.5,[1],32}\nrc=0\n", Run("libs")},
        {"files", "{true,true,true,[\"args\",\"bin\",\"lib\"],{error,enoent},{error,eisdir},{error,erofs},{error,enotdir},true,ok,{ok,<<\"abc\">>}}\nrc=0\n", Run("files")},
        {"other folder and name", "[]\nrc=0\n", sh("cp tool /tmp/kylix_tool && cd / && env -i /tmp/kylix_tool args; rm /tmp/kylix_tool")},
        {"target", {true, true}, {has(alone("KYLIX_TARGET=nothing ./tool args"), "8MB"), has(alone("KYLIX_TARGET=16MB ./tool args"), "rc=0")}}
    ].

%% What a library of Kylix calls goes too: here the client of HTTP and TLS, and SQLite, that the program does not name.
provider() ->
    file("provider.erl", "-module(provider).\n-export([main/1]).\nmain(_) ->\n"
        "    S = #{<<\"provider\">> => <<\"oauth2\">>, <<\"audience\">> => <<\"a\">>, <<\"timeout\">> => 300},\n"
        "    Start = fun(More) -> kylix_auth:start(#{<<\"authentication\">> => maps:merge(S, More)}) end,\n"
        "    {ok, A} = Start(#{<<\"issuer\">> => <<\"https://127.0.0.1:1\">>}),\n"
        "    {ok, _} = Start(#{<<\"issuer\">> => <<\"i\">>, <<\"hs256-secret\">> => binary:copy(<<\"a\">>, 32)}),\n"
        "    Storage = #{<<\"driver\">> => <<\"sqlite\">>, <<\"path\">> => <<\"provider_data/identity.db\">>},\n"
        "    {ok, L} = kylix_auth:start(#{<<\"authentication\">> => #{<<\"provider\">> => <<\"local\">>}, <<\"storage\">> => Storage}),\n"
        "    {ok, Accounts} = kylix_auth:accounts(L),\n"
        "    io:format(\"~p ~p ~p~n\", [kylix_local_auth:needs_bootstrap(Accounts), kylix_local_auth:bootstrap_terminal(Accounts), kylix_auth:stop(L)]),\n"
        "    io:format(\"~p~n\", [kylix_auth:stop(A)]).\n"),
    _ = file:del_dir_r("exe/provider_data"),
    Built = build("-o provider provider.erl"),
    Ran = alone("./provider 2>/dev/null </dev/null"),
    Typed = typed("./provider", [{"Username: ", "admin\n"}, {"or more): ", "a long passwordX\b\n"}, {"again: ", "a long password\n"}]),
    [
        {"build of what the libraries call", true, lists:all(fun(A) -> has(Built, A) end, ["kylix", "crypto", "inets", "ssl", "public_key"])},
        {"a provider chosen by its name", true, has(Ran, "ok\nrc=0")},
        {"the local accounts, and no password without a terminal", true, has(Ran, "{ok,true} {error,no_terminal} ok")},
        {"the first account, by the terminal", {true, false}, {has(Typed, "<<\"admins\">>") andalso has(Typed, "0 of exit"), has(Typed, "long password")}}
    ].

%% A program with a terminal of its own: each text is typed after its question. All that the terminal shows, echo included.
typed(Program, Answers) ->
    Plan = [kylix_plan:call(ioctl, [0, 16#540E, 0]), kylix_plan:exec(<<"/bin/sh">>, [<<"-c">>, list_to_binary("cd exe && exec " ++ Program)], [])],
    typed(kylix_plan:open(Plan, [{pty, "/dev/ptmx"}, binary, exit_status]), Answers, <<>>, <<>>).

typed(Port, [{Question, Answer} | Rest] = Answers, New, All) ->
    case binary:match(New, list_to_binary(Question)) of
        nomatch -> more(Port, Answers, New, All);
        _ -> port_command(Port, Answer), typed(Port, Rest, <<>>, All)
    end;
typed(Port, [], New, All) -> more(Port, [], New, All).

more(Port, Answers, New, All) ->
    receive
        {Port, {data, Data}} -> typed(Port, Answers, <<New/binary, Data/binary>>, <<All/binary, Data/binary>>);
        {Port, {exit_status, Status}} -> binary_to_list(All) ++ integer_to_list(Status) ++ " of exit"
    after 10000 -> binary_to_list(All) ++ " without an end"
    end.

has(Text, Part) -> string:find(Text, Part) =/= nomatch.

unicode(Text) -> case unicode:characters_to_list(list_to_binary(Text)) of L when is_list(L) -> L; _ -> Text end.

%% -------------------------------------------------------------------
%% An Application, with Its Files, Configuration and a Web Server
%% -------------------------------------------------------------------

service() ->
    file("site/ebin/site.app", "{application, site, [{vsn, \"1\"}, {mod, {site, []}}, {modules, [site]}, {applications, [kernel, stdlib, cowboy, kylix]}]}."),
    file("site/priv/static/a.txt", "from priv"),
    file("site.erl", "-module(site).\n-behaviour(application).\n-behaviour(supervisor).\n-export([start/2, stop/1, init/1, index/1]).\n"
        "-route({\"/\", [get], index}).\n"
        "start(_, _) ->\n"
        "    {ok, Port} = kylix_flash:run(?MODULE, #{port => 0, static => filename:join(code:priv_dir(site), \"static\")}),\n"
        "    ok = file:write_file(\"port\", integer_to_list(Port)),\n"
        "    supervisor:start_link({local, ?MODULE}, ?MODULE, []).\n"
        "stop(_) -> file:write_file(\"stopped\", \"\").\n"
        "init(_) -> {ok, {#{}, []}}.\n"
        "index(_) -> {ok, V} = application:get_env(site, text), V.\n"),
    file("sys.config", "[{site, [{text, <<\"from the configuration\">>}]}]."),
    _ = file:delete("exe/port"), _ = file:delete("exe/stopped"),
    Root = code:root_dir(),
    "rc=0\n" = sh(filename:join(Root, "bin/erlc") ++ " -o site/ebin site.erl"),
    Built = build("--start site --config sys.config --target 16MB -o site.exe -pa site/ebin -pa ../../deps/cowboy/ebin -pa ../../deps/cowlib/ebin -pa ../../deps/ranch/ebin"),
    Run = open_port({spawn, "sh -c 'cd exe && exec env -i ERL_FLAGS=-invalid ./site.exe'"}, [exit_status, stderr_to_stdout]),
    Port = wait("exe/port", 100),
    {ok, _} = application:ensure_all_started(inets),
    Get = fun(Path) ->
        case httpc:request("http://127.0.0.1:" ++ Port ++ Path) of {ok, {{_, Code, _}, _, Body}} -> {Code, Body}; E -> E end
    end,
    Pages = [Get("/"), Get("/static/a.txt"), Get("/none")],
    {os_pid, Pid} = erlang:port_info(Run, os_pid),
    _ = os:cmd("kill " ++ integer_to_list(Pid)),
    Status = receive {Run, {exit_status, S}} -> S after 10000 -> timeout end,
    [
        {"build of the service", true, has(Built, "rc=0")},
        {"pages", [{200, "from the configuration"}, {200, "from priv"}, 404], [case P of {404, _} -> 404; _ -> P end || P <- Pages]},
        {"stops with a signal", {0, true}, {Status, filelib:is_file("exe/stopped")}}
    ].

%% The folders of -templates and -static go inside of the program, that runs in an empty folder.
website() ->
    _ = os:cmd("rm -rf exe/shop exe/empty"),
    file("shop/templates/base.html", "<link href=\"{{ url_for('static', filename='css/a.css') }}\">{% block body %}{% endblock %}"),
    file("shop/templates/items/list.html", "{% extends 'base.html' %}{% block body %}{% for i in items %}<li>{{ i }}{% endfor %}{% endblock %}"),
    file("shop/static/css/a.css", "a { color: red }"),
    BigCss = binary:copy(<<"body { color: #22d3ee; background: #0b1120; }\n">>, 100),
    file("shop/static/css/big.css", BigCss),
    file("shop/static/é.svg", "<svg/>"),
    file("shop.erl", "-module(shop).\n-export([main/1, index/1]).\n-templates(\"shop/templates\").\n-static(\"shop/static\").\n"
        "-route({\"/\", [get], index}).\n"
        "main(_) -> {ok, Port} = kylix_flash:run(?MODULE, #{port => 0, prefix => \"/shop\"}), ok = file:write_file(\"port\", integer_to_list(Port)), receive stop -> ok end.\n"
        "index(_) -> kylix_flash:render(<<\"items/list.html\">>, #{items => [<<\"a\">>, <<\"<b>\">>]}).\n"),
    Build = fun() -> build("-o empty/shop -pa ../../deps/cowboy/ebin -pa ../../deps/cowlib/ebin -pa ../../deps/ranch/ebin shop.erl") end,
    ok = filelib:ensure_path("exe/empty"),
    Built = Build(),
    _ = file:delete("exe/port"),
    Run = open_port({spawn, "sh -c 'cd exe/empty && exec env -i ./shop'"}, [exit_status, stderr_to_stdout]),
    Port = wait("exe/empty/port", 100),
    Get = fun(Path) ->
        {ok, {{_, Code, _}, Hs, Body}} = httpc:request("http://127.0.0.1:" ++ Port ++ Path),
        {Code, proplists:get_value("content-type", Hs), Body}
    end,
    Pages = [Get(P) || P <- ["/shop/", "/shop/static/css/a.css", "/static/%C3%A9.svg", "/static/../index.html", "/static/%2e%2e/args"]],
    {ok, {{_, 200, _}, GzHs, GzBody}} = httpc:request(get, {"http://127.0.0.1:" ++ Port ++ "/shop/static/css/big.css", [{"Accept-Encoding", "gzip"}]}, [], [{body_format, binary}]),
    {ok, {{_, 304, _}, _, _}} = httpc:request(get, {"http://127.0.0.1:" ++ Port ++ "/shop/static/css/big.css", [{"Accept-Encoding", "gzip"}, {"If-None-Match", proplists:get_value("etag", GzHs)}]}, [], []),
    {ok, {{_, 200, _}, HeadGzHs, <<>>}} = httpc:request(head, {"http://127.0.0.1:" ++ Port ++ "/shop/static/css/big.css", [{"Accept-Encoding", "gzip"}]}, [], [{body_format, binary}]),
    {ok, {{_, 200, _}, PlainHs, PlainBody}} = httpc:request(get, {"http://127.0.0.1:" ++ Port ++ "/shop/static/css/big.css", [{"Accept-Encoding", "gzip;q=0"}]}, [], [{body_format, binary}]),
    {os_pid, Pid} = erlang:port_info(Run, os_pid),
    _ = os:cmd("kill " ++ integer_to_list(Pid)),
    receive {Run, {exit_status, _}} -> ok after 10000 -> ok end,
    Page = "<link href=\"/shop/static/css/a.css\"><li>a<li>&lt;b&gt;",
    %% A page that is wrong is an error of the build, with its place
    file("shop/templates/items/list.html", "{% extends 'base.html' %}\n{% if %}"),
    [
        {"build of a site", true, has(Built, "rc=0")},
        {"a site does not take the compiler", {true, false}, {has(Built, "with kernel stdlib"), has(Built, "compiler")}},
        {"a site in an empty folder", [{200, "text/html; charset=utf-8", Page}, {200, "text/css; charset=utf-8", "a { color: red }"}, {200, "image/svg+xml", "<svg/>"}],
            lists:sublist(Pages, 3)},
        {"static gzip in empty folder", {"gzip", "Accept-Encoding", BigCss, true, "gzip", undefined, BigCss},
            {proplists:get_value("content-encoding", GzHs), proplists:get_value("vary", GzHs), zlib:gunzip(GzBody),
             proplists:get_value("etag", GzHs) =/= proplists:get_value("etag", PlainHs),
             proplists:get_value("content-encoding", HeadGzHs), proplists:get_value("content-encoding", PlainHs), PlainBody}},
        {"nothing out of the folder of the files", [404, 404], [Code || {Code, _, _} <- lists:nthtail(3, Pages)]},
        {"a wrong template", true, has(Build(), "shop/templates/items/list.html:2:7: expected")}
    ].

wait(_, 0) -> "0";
wait(File, N) -> case file:read_file(File) of {ok, B} when B =/= <<>> -> binary_to_list(B); _ -> timer:sleep(100), wait(File, N - 1) end.

%% -------------------------------------------------------------------
%% What Cannot Be Built or Started
%% -------------------------------------------------------------------

mistakes() ->
    file("bad.erl", "-module(bad).\n-export([main/1]).\nmain(_) -> length({a, b})."),
    file("nomain.erl", "-module(nomain).\n-export([f/0]).\nf() -> ok."),
    file("unknown.erl", "-module(unknown).\n-export([main/1]).\nmain(_) -> not_here:f()."),
    Is = fun(Text, Parts) -> [P || P <- Parts, not has(Text, P)] end,
    [
        {"error of types", [], Is(build("bad.erl"), ["bad.erl:3:19", "bad.erl was not compiled", "rc=1"])},
        {"without main", [], Is(build("nomain.erl"), ["nomain does not export main/1", "rc=1"])},
        {"unknown module", [], Is(build("unknown.erl"), ["not found: not_here", "rc=0"])},
        {"unknown file", [], Is(build("none.erl"), ["none.erl", "rc=1"])},
        {"unknown application", [], Is(build("--app none tool.erl tool_other.erl"), ["application none not found", "rc=1"])},
        {"unknown option", [], Is(build("--none tool.erl"), ["--none: not an option", "usage:", "rc=1"])},
        {"wrong target", [], Is(build("--target 8 tool.erl"), ["8: a size is as", "rc=1"])},
        {"without arguments", [], Is(sh(filename:join([code:root_dir(), "bin", "kylix"])), ["usage:", "rc=1"])},
        {"damaged", [], Is(sh("{ head -c 5000000 tool; tail -c 64 tool; } > cut; chmod +x cut; ./cut args"), ["the files of the program are not valid", "rc=1"])}
    ].

%% -------------------------------------------------------------------
%% Sources of Kylix, .ks
%% -------------------------------------------------------------------

sources() ->
    _ = os:cmd("rm -rf exe/ks exe/made"),
    file("ks/hi.hrl", "-record(hi, {name}).\n"),
    file("ks/hi.ks", "-module(hi).\n-include(\"hi.hrl\").\n-export([main/1]). -spec main([charlist()]) -> ok.\nmain([N]) ->\n    H = #hi{name = N},\n    io:format(\"~ts~n\", [~f\"Olá, {{H#hi.name:>5}}! {{hi_other:data().trin()}}\"]);\nmain([]) ->\n    error(none).\n"),
    file("ks/hi_other.ks", "-module(hi_other).\n-export([data/0]). -spec data() -> #{a := integer()}.\ndata() -> #{a => 7}.\n"),
    file("ks/two.ks", "-module(two).\n"), file("ks/two.erl", "-module(two).\n"),
    file("ks/wrong.ks", "-module(wrong).\n-export([main/1]). -spec main([charlist()]) -> string().\nmain(_) ->\n    ~f\"{{X}}\".\n"),
    file("ks/open.ks", "-module(open).\nf() ->\n    ~f\"{{X\".\n"),
    K = filename:join([code:root_dir(), "bin", "kylix"]),
    Is = fun(Text, Parts) -> [P || P <- Parts, not has(Text, P)] end,
    Wrong1 = build("-o hi ks/hi.ks ks/hi_other.ks"),
    file("ks/hi.ks", "-module(hi).\n-include(\"hi.hrl\").\n-export([main/1]). -spec main([charlist()]) -> ok.\nmain([N]) ->\n    H = #hi{name = N},\n    io:format(\"~ts~n\", [~f\"Olá, {{H#hi.name:>5}}! {{hi_other:data().a}}\"]);\nmain([]) ->\n    error(none).\n"),
    Built = build("-o hi ks/hi.ks ks/hi_other.ks"),
    Failed = alone("./hi"),
    Made = sh(K ++ " erl -o made ks/hi.ks ks/hi_other.ks"), Again = sh(K ++ " erl -o made ks/hi.ks"),
    Compiled = sh("cp ks/hi.hrl made; cd made && " ++ filename:join([code:root_dir(), "bin", "erlc"]) ++ " hi.erl hi_other.erl"),
    file("made/hi.erl", "-module(hi).\n"),
    [
        {"ks: a function that no type has", [], Is(Wrong1, ["ks/hi.ks:6:", "no type has .trin()", "rc=1"])},
        {"ks: build", {[], "Olá,   Ana! 7\nrc=0\n"}, {Is(Built, ["rc=0"]), unicode(alone("./hi Ana"))}},
        {"ks: lines of an error", [], Is(Failed, ["{line,8}", "rc=1"])},
        {"kylix erl", {"made/hi.erl\nmade/hi_other.erl\nrc=0\n", "made/hi.erl\nrc=0\n", "rc=0\n"}, {Made, Again, Compiled}},
        {"--checks", {"[[2],1]\nrc=0\n", "[[2],2]\nrc=0\n", "[result,1]\nrc=0\n", []}, begin
            file("ks/ck.ks", "-module(ck).\n-export([main/1]). -spec main([charlist()]) -> ok. -spec t(fun((integer()) -> A), integer()) -> A when A :: term().\n-type small() :: integer() where Value < 2.\n-spec f(integer()) -> [small()].\nf(X) -> [X].\n-spec g(small()) -> integer().\ng(X) -> X.\nt(F, X) -> try F(X) catch error:{badtype, #{argument := A}} -> A end.\nmain(_) -> io:format(\"~w~n\", [[t(fun f/1, 2), t(fun g/1, 2)]]).\n"),
            Run = fun(Option) -> _ = build(Option ++ "-o ck ks/ck.ks"), alone("./ck") end,
            {Run(""), Run("--checks off "), Run("--checks full "), Is(build("--checks some -o ck ks/ck.ks"), ["full, on or off", "rc=1"])} end},
        {"kylix erl: a file of the user", {[], "-module(hi).\n"}, {Is(sh(K ++ " erl -o made ks/hi.ks"), ["made/hi.erl was not made by kylix erl", "rc=1"]), binary_to_list(element(2, file:read_file("exe/made/hi.erl")))}},
        {"kylix grammar", {[], [], [], "[<<\"1\">>,<<\"2\">>]\nrc=0\n"}, begin
            file("ks/sum.kg", "a <- N:n \"+\" M:n => sum/2 ;\nn <- <[0-9]+> ;\n"), file("ks/bad.kg", "a <- \"x\" ;\nb <- c ;\n"),
            {Is(sh(K ++ " grammar check ks/sum.kg"), ["ks/sum.kg: ok", "rc=0"]), Is(sh(K ++ " grammar check ks/bad.kg"), ["ks/bad.kg:2: there is no rule c", "rc=1"]),
             Is(sh(K ++ " grammar test ks/sum.kg 1+x"), ["text:1:3: expected", "rc=1"]), sh(K ++ " grammar test ks/sum.kg 1+2")} end},
        {"kylix erl: not a .ks", [], Is(sh(K ++ " erl tool.erl"), ["tool.erl: not a .ks", "rc=1"])},
        {"ks: two sources of a module", [], Is(build("ks/two.ks"), ["ks/two.ks and ks/two.erl are the same module", "rc=1"])},
        {"ks: error", [], Is(build("ks/wrong.ks"), ["ks/wrong.ks:4: variable 'X' is unbound", "rc=1"])},
        {"ks: error of a text", [], Is(build("ks/open.ks"), ["ks/open.ks:3:7: \"{{\" without an expression", "rc=1"])}
    ].

%% -------------------------------------------------------------------
%% -depends: repositories in this computer, and nothing from the network
%% -------------------------------------------------------------------

dependencies() ->
    _ = os:cmd("rm -rf exe/deps exe/kylix.lock"),
    Here = filename:absname("exe/deps"),
    Url = fun(N) -> Here ++ "/repo/" ++ N end,
    Use = fun(Ds) -> ["-depends([", lists:join(", ", [io_lib:format("{~s, ~p, ~p}", [N, Url(N), R]) || {N, R} <- Ds]), "]).\n"] end,
    %% As rebar3 does it: a behaviour, a parse transform, a grammar, an include file, options and a file in priv.
    Shape = fun(V) -> [
        {"src/shape.app.src", "{application, shape, [{vsn, git}, {registered, []}, {applications, [kernel, stdlib, base]}]}."},
        {"rebar.config", "{erl_opts, [debug_info, warnings_as_errors, {d, 'SIDES', 4}, {platform_define, \"^[0-9]+\", 'MODERN'}]}."},
        {"include/shape.hrl", "-define(SHAPE, " ++ V ++ ").\n"},
        {"priv/data.txt", "data " ++ V},
        {"src/a_square.erl", "-module(a_square).\n-behaviour(shape_kind).\n-compile({parse_transform, shape_transform}).\n-include_lib(\"base/include/base.hrl\").\n-export([sides/0]).\n-ifdef(MODERN).\nsides() -> {?SIDES, ?BASE, base:name(), zero}.\n-endif.\n"},
        {"src/shape_kind.erl", "-module(shape_kind).\n-callback sides() -> term().\n"},
        {"src/shape_transform.erl", "-module(shape_transform).\n-export([parse_transform/2]).\nparse_transform(F, _) -> t(F).\nt({atom, L, zero}) -> {integer, L, 0};\nt(T) when is_tuple(T) -> list_to_tuple(t(tuple_to_list(T)));\nt([H | T]) -> [t(H) | t(T)];\nt(X) -> X.\n"},
        {"src/shape_parser.yrl", "Nonterminals s.\nTerminals a.\nRootsymbol s.\ns -> a : ok.\n"},
        {"src/shape.erl", ["-module(shape).\n", Use([{"base", "1.0"}]), "-export([all/0]).\nall() ->\n    {ok, D} = file:read_file(filename:join(code:priv_dir(shape), \"data.txt\")),\n    {a_square:sides(), shape_parser:parse([{a, 1}, {'$end', 1}]), D}.\n"]}] end,
    %% As erlang.mk does it.
    Base = fun(V) -> [
        {"Makefile", "PROJECT = base\nPROJECT_DESCRIPTION = Base \\\n  of all\nPROJECT_VERSION = " ++ V ++ "\nLOCAL_DEPS = crypto\ndefine PROJECT_ENV\n[{x, 1}]\nendef\ninclude erlang.mk\n"},
        {"include/base.hrl", "-define(BASE, \"" ++ V ++ "\").\n"},
        {"src/base.ks", "-module(base).\n-export([name/0]). -spec name() -> charlist().\nname() -> binary_to_list(~f\"base {{" ++ V ++ "}}\").\n"}] end,
    repository("shape", "v1", Shape("1")), repository("shape", "v2", Shape("2")),
    repository("base", "1.0", Base("1.0")), repository("base", "2.0", Base("2.0")),
    repository("other", "1", [{"src/other.app.src", "{application, other, [{vsn, \"1\"}, {applications, [kernel, stdlib]}]}."},
        {"src/other.erl", ["-module(other).\n", Use([{"base", "2.0"}]), "-export([f/0]).\nf() -> base:name().\n"]}]),
    repository("native", "1", [{"src/native.app.src", "{application, native, [{vsn, \"1\"}, {applications, [kernel, stdlib]}]}."}, {"c_src/native.c", ""}]),
    repository("broken", "1", [{"src/broken.app.src", "{application, broken, [{vsn, \"1\"}, {applications, [kernel, stdlib]}]}."}, {"src/broken.erl", "-module(broken).\nf( ->.\n"}]),
    Program = fun(Ds, Body) -> file("dep.erl", ["-module(dep).\n", Use(Ds), "-export([main/1]).\n", Body]) end,
    Build = fun(Args) -> sh("KYLIX_DEPS=deps/cache " ++ filename:join([code:root_dir(), "bin", "kylix"]) ++ " build " ++ Args ++ " dep.erl") end,
    Main = "-include_lib(\"shape/include/shape.hrl\").\nmain(_) -> io:format(\"~0p~n\", [{?SHAPE, shape:all()}]).\n",
    Is = fun(Text, Parts) -> [P || P <- Parts, not has(Text, P)] end,
    One = "{1,{{4,\"1.0\",\"base 1.0\",0},{ok,ok},<<\"data 1\">>}}\nrc=0\n",

    Program([{"shape", "v1"}], Main),
    First = Build(""), Ran = alone("./dep"),
    {ok, Lock} = file:read_file("exe/kylix.lock"),
    %% The tag goes to other content, and the repositories are not there: the same program is built.
    _ = os:cmd("cd exe/deps/repo/shape && git tag -f v1 v2; cd .. && mv shape hidden_shape; mv base hidden_base"),
    Again = Build(""), RanAgain = alone("./dep"),
    _ = os:cmd("cd exe/deps/repo && mv hidden_shape shape; mv hidden_base base; rm -rf ../cache"),
    Locked = Build(""), RanLocked = alone("./dep"),
    {ok, Lock1} = file:read_file("exe/kylix.lock"),
    Updated = Build("--update"), RanUpdated = alone("./dep"),
    {ok, Lock2} = file:read_file("exe/kylix.lock"),
    %% A commit that git would take as an option.
    ok = file:write_file("exe/kylix.lock", re:replace(Lock, "\"[0-9a-f]{40}\"", "\"--upload-pack=touch taken;\"", [global])),
    BadLock = Build(""), ok = file:write_file("exe/kylix.lock", Lock2),

    Program([{"shape", "v2"}, {"base", "2.0"}], Main),
    Chosen = Build(""), RanChosen = alone("./dep"),
    Program([{"shape", "v2"}, {"other", "1"}], "main(_) -> {shape:all(), other:f()}.\n"),
    Two = Build(""),
    Program([{"base", "2.0"}], "main(_) -> io:format(\"~s~n\", [base:name()]).\n"),
    file("local/base/ebin/base.app", "{application, base, [{vsn, \"0\"}, {modules, [base]}, {applications, [kernel, stdlib]}]}."),
    file("local/base/src/base.erl", "-module(base).\n-export([name/0]).\nname() -> local.\n"),
    _ = sh(filename:join([code:root_dir(), "bin", "erlc"]) ++ " -o local/base/ebin local/base/src/base.erl"),
    Local = Build("-pa local/base/ebin"), RanLocal = alone("./dep"),
    Fails = fun(Ds) -> Program(Ds, "main(_) -> ok.\n"), Build("") end,
    Wrong = fun(D) -> file("dep.erl", ["-module(dep).\n-depends([", D, "]).\n-export([main/1]).\nmain(_) -> ok.\n"]), Build("") end,
    NoRef = Fails([{"base", "9.9"}]), Native = Fails([{"native", "1"}]), Broken = Fails([{"broken", "1"}]),
    Entries = [Is(Wrong(D), ["dep.erl: -depends has", "rc=1"]) || D <- ["base", "{base, \"1.0\"}", "{'../base', \"/x\", \"1\"}", "{base, \"--upload-pack=x\", \"1\"}",
        "{base, \"ext::sh -c x\", \"1\"}", "{base, \"http://x/base\", \"1\"}", "{base, \"/x\", \"--force\"}"]],
    Program([{"base", "1.0"}], "main(_) -> ok.\n"),
    NoGit = sh("env -u KYLIX_DEPS PATH=/none HOME=" ++ Here ++ "/home " ++ filename:join([code:root_dir(), "bin", "kylix"]) ++ " build dep.erl"),

    %% A site in one file: what kylix_flash declares, from the copies that the Makefile made.
    file("page.erl", "-module(page).\n-export([main/1, index/1]).\n-route({\"/\", [get], index}).\nindex(_) -> <<\"from cowboy\">>.\n"
        "main(_) ->\n    {ok, P} = kylix_flash:run(?MODULE, #{port => 0}), {ok, S} = gen_tcp:connect(\"localhost\", P, [{active, false}]),\n"
        "    ok = gen_tcp:send(S, \"GET / HTTP/1.0\\r\\n\\r\\n\"), io:format(\"~p~n\", [gen_tcp:recv(S, 0, 5000)]).\n"),
    Site = sh("GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=url." ++ filename:absname("../deps") ++ "/.insteadOf GIT_CONFIG_VALUE_0=https://github.com/ninenines/ KYLIX_DEPS=deps/cache "
        ++ filename:join([code:root_dir(), "bin", "kylix"]) ++ " build page.erl"),
    [
        {"dependencies: build", [], Is(First, ["Downloading shape v1", "Downloading base 1.0", "Compiling base 1.0\nCompiling shape v1", "with kernel stdlib base shape crypto", "rc=0"])},
        {"dependencies: run", One, Ran},
        {"lock", {true, true}, {has(binary_to_list(Lock), "{base,"), has(binary_to_list(Lock), "\"v1\"")}},
        {"without the repositories", {[], false, false, One}, {Is(Again, ["rc=0"]), has(Again, "Downloading"), has(Again, "Compiling"), RanAgain}},
        {"the tag changed, not the lock", {[], One, Lock}, {Is(Locked, ["Downloading shape v1", "rc=0"]), RanLocked, Lock1}},
        {"a lock with something else", [], Is(BadLock, ["is not a commit", "rc=1"])},
        {"--update", {[], true, true}, {Is(Updated, ["rc=0"]), has(RanUpdated, "data 2"), Lock2 =/= Lock}},
        {"the program decides", {[], true}, {Is(Chosen, ["Warning: base 2.0 (dep.erl) is used, but", "asks for 1.0", "rc=0"]), has(RanChosen, "\"base 2.0\"")}},
        {"two libraries do not agree", [], Is(Two, ["two versions of base: ", "Choose one in the program: -depends([{base, \"", "rc=1"])},
        {"-pa before -depends", {[], false, "local\nrc=0\n"}, {Is(Local, ["rc=0"]), has(Local, "Downloading"), RanLocal}},
        {"no such version", [], Is(NoRef, ["base was not downloaded", "9.9", "rc=1"])},
        {"with a part in C", [], Is(Native, ["native has a part in C", "-pa", "rc=1"])},
        {"does not compile", [], Is(Broken, ["broken.erl:2", "broken 1 was not compiled", "rc=1"])},
        {"wrong entries", [], lists:append(Entries)},
        {"without git", [], Is(NoGit, ["git is needed to download base", "rc=1"])},
        {"a site in one file", {[], true}, {Is(Site, ["Compiling cowboy 2.22.0", "rc=0"]), has(alone("./page"), "from cowboy")}}
    ].

%% A commit with a tag.
repository(Name, Tag, Files) ->
    [file("deps/repo/" ++ Name ++ "/" ++ F, Text) || {F, Text} <- Files],
    Git = "git -c user.name=t -c user.email=t@localhost ",
    _ = os:cmd("cd exe/deps/repo/" ++ Name ++ " && git init -q . 2>&1; git add -A && " ++ Git ++ "commit -qm " ++ Tag ++ " && " ++ Git ++ "tag -a -m x " ++ Tag),
    ok.

%% -------------------------------------------------------------------
%% Virtual Filesystem (kylix_vfs / KYLIXFS1) & Project Mode (`kylix build .`)
%% -------------------------------------------------------------------

vfs_and_project() ->
    _ = os:cmd("rm -rf exe/proj exe/vfs_src exe/build.kvfs"),
    %% 1. Standalone kylix_vfs:create/info/list/read (.kvfs) with RAW, ZLIB and ZLIB_BLOCKS (>64 KiB)
    BigText = binary:copy(<<"0123456789abcdef\n">>, 10000), %% 170 KB -> ZLIB_BLOCKS
    RawGz = zlib:gzip(<<"hello compressed">>),
    file("vfs_src/static/app.js", "console.log('ok');"),
    file("vfs_src/static/big.txt", BigText),
    ok = file:write_file("exe/vfs_src/static/raw.gz", RawGz),
    file("vfs_src/templates/index.html", "<h1>Hi</h1>"),
    {ok, KvfsSize} = kylix_vfs:create("exe/build.kvfs", [
        {"static", "exe/vfs_src/static"},
        {"templates", "exe/vfs_src/templates"},
        {"meta/version.txt", {data, <<"1.0.7">>}}
    ]),
    {ok, KvfsInfo} = kylix_vfs:info("exe/build.kvfs"),
    {ok, KvfsRoot} = kylix_vfs:list("exe/build.kvfs"),
    {ok, ReadBig} = kylix_vfs:read("exe/build.kvfs", "static/big.txt"),
    {ok, ReadRaw} = kylix_vfs:read("exe/build.kvfs", "static/raw.gz"),
    {ok, ReadMeta} = kylix_vfs:read("exe/build.kvfs", "meta/version.txt"),
    %% 2. Project Mode: `kylix build .` with .app.src, static/, templates/, and ignored docs/
    file("proj/src/demo.app.src", "{application, demo, [{vsn, \"1.0.0\"}, {applications, [kernel, stdlib]}]}.\n"),
    file("proj/src/demo.ks",
        "-module(demo).\n"
        "-export([main/1]).\n"
        "-spec main([charlist()]) -> ok.\n"
        "main(_) ->\n"
        "    {ok, Root} = file:list_dir(\"/@kylix\"),\n"
        "    {ok, BigFd} = file:open(\"/@kylix/static/big.txt\", [read, raw, binary]),\n"
        "    {ok, Mid} = file:pread(BigFd, 70000, 17),\n"
        "    {ok, 10} = file:position(BigFd, {bof, 10}),\n"
        "    {ok, Seq} = file:read(BigFd, 6),\n"
        "    {ok, Info} = file:read_file_info(\"/@kylix/static/big.txt\"),\n"
        "    ok = file:close(BigFd),\n"
        "    Erofs = file:open(\"/@kylix/static/big.txt\", [write, raw, binary]),\n"
        "    HasDocs = filelib:is_dir(\"/@kylix/docs\"),\n"
        "    ok = application:load(demo),\n"
        "    {ok, AppVsn} = application:get_key(demo, vsn),\n"
        "    io:format(\"~0p~n\", [{lists:sort(Root), Mid, Seq, element(2, Info), Erofs, HasDocs, AppVsn}]).\n"),
    file("proj/static/big.txt", BigText),
    file("proj/templates/page.html", "<p>ok</p>"),
    file("proj/docs/secret.md", "should not be embedded"),
    K = filename:join([code:root_dir(), "bin", "kylix"]),
    ProjBuilt = sh("cd proj && " ++ K ++ " build ."),
    ProjRan = sh("cd proj && env -i ./demo"),
    ExpectedMid = binary:part(BigText, 70000, 17),
    ExpectedSeq = binary:part(BigText, 10, 6),
    ExpectedOut = lists:flatten(io_lib:format("~0p~nrc=0~n", [
        {["args", "bin", "lib", "static", "templates"], ExpectedMid, ExpectedSeq, byte_size(BigText), {error, erofs}, false, "1.0.0"}
    ])),
    [
        {"kvfs create & info", {true, 5, 4}, {KvfsSize > 0, maps:get(files, KvfsInfo), maps:get(dirs, KvfsInfo)}},
        {"kvfs list root", [<<"meta">>, <<"static">>, <<"templates">>], KvfsRoot},
        {"kvfs read blocks/raw/data", {BigText, RawGz, <<"1.0.7">>}, {ReadBig, ReadRaw, ReadMeta}},
        {"project mode build .", {true, true}, {has(ProjBuilt, "demo:"), has(ProjBuilt, "rc=0")}},
        {"project mode VFS pread/seek/erofs/no-docs", ExpectedOut, ProjRan}
    ].
