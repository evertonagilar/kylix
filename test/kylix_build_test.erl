%%%-------------------------------------------------------------------
%%% kylix build: executables that run alone. Each one is started with an
%%% environment that has nothing of Kylix, and with variables that would
%%% break an Erlang that read them.
%%%-------------------------------------------------------------------
-module(kylix_build_test).
-export([run/0]).

run() ->
    ok = filelib:ensure_dir("exe/x"),
    Tests = tool() ++ service() ++ mistakes(),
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
    Port = wait(100),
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

wait(0) -> "0";
wait(N) -> case file:read_file("exe/port") of {ok, B} when B =/= <<>> -> binary_to_list(B); _ -> timer:sleep(100), wait(N - 1) end.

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
        {"damaged", [], Is(sh("{ head -c 5000000 tool; tail -c 32 tool; } > cut; chmod +x cut; ./cut args"), ["the files of the program are not valid", "rc=1"])}
    ].
