%% The contexts (#251) and -configfile (#252): the programs of each test are written to a folder, translated, compiled and run here.
-module(kylix_context_test).

-auth(#{default => deny}).
-policy({signed_in, #{authenticated => true}}).
-route(#{path => "/who", methods => [get], handler => who, policy => signed_in}).
-route(#{path => "/child", methods => [get], handler => child, policy => signed_in}).
-route(#{path => "/fail", methods => [get], handler => fail, policy => signed_in}).
-route(#{path => "/parts", methods => [get], handler => parts, policy => signed_in}).
-route(#{path => "/open", methods => [get], handler => open, policy => public}).

-export([run/0, bench/0, who/1, child/1, fail/1, parts/1, open/1]).
-export([init/1, close/1, capabilities/1, authenticate/3]).

-type files() :: [{Name :: string(), Text :: string()}].

-spec run() -> ok.
run() ->
    Tests = [
        {"any module reads it", fun reads/0},
        {"yaml and json give the same", fun formats/0},
        {"environment, envfile and default", fun precedence/0},
        {"what is wrong in the file", fun wrong_files/0},
        {"the hooks", fun hooks/0},
        {"nothing is published by half", fun all_or_nothing/0},
        {"the atom is still an atom", fun atoms/0},
        {"what does not compile", fun wrong_programs/0},
        {"two applications", fun two_applications/0},
        {"an application of OTP", fun application/0},
        {"many processes", fun many_processes/0},
        {"who asks", fun principal/0},
        {"the tests of an application", fun of_tests/0},
        {"the types of another folder", fun folders/0},
        {"nobody else writes", fun writers/0}
    ],
    Bad = [N || {N, F} <- Tests, not passed(N, F)],
    io:format("context: ~w of ~w passed~n", [length(Tests) - length(Bad), length(Tests)]),
    Bad === [] orelse halt(1),
    ok.

-spec passed(string(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() === ok
    catch C:R:St -> io:format("FAILED ~ts: ~tp~n~tp~n", [Name, {C, R}, St]), false
    end.

%% ---- The programs

-define(TYPES, <<"-type port_num() :: pos_integer() where Value =< 65535.\n-enum level { debug, info, warning }.\n"
    "-type app_config() :: #{server := #{host := string(), port := port_num(), idle_timeout => kylix_duration:duration()}, logging := #{level := level()}, secret => string()}.\n">>).
-define(YAML, <<"server:\n  host: \"${KTX_HOST:localhost}\"\n  port: \"${KTX_PORT:8080}\"\n  idle-timeout: 30m\nlogging:\n  level: \"${KTX_LEVEL:info}\"\n">>).

-spec main(atom(), string(), string()) -> {string(), string()}.
main(App, Attributes, Body) ->
    {~f"{{App}}.ks", <<"-module(", (atom_to_binary(App))/binary, ").\n-export([main/1]).\n", ?TYPES/binary, Attributes/binary, "\n", Body/binary>>}.

%% What main/1 gives, or the error. The folders are the ones of the standard layout.
-spec started(atom(), files(), [charlist()]) -> dynamic().
started(App, Files, Args) ->
    ok = built(App, Files),
    try {ok, App:main(Args)} catch error:{config_error, #{message := Message}} -> {error, Message} end.

-spec built(atom(), files()) -> ok.
built(App, Files) ->
    kylix_context:is_installed(App) andalso forgotten(App),
    Root = filename:absname(~s"contexts/" ++ atom_to_list(App)),
    _ = file:del_dir_r(Root),
    [ok = written(place(Root, Name), Text) || {Name, Text} <- Files],
    Ebin = Root ++ ~s"/build/ebin",
    ok = filelib:ensure_path(Ebin),
    _ = code:add_patha(Ebin),
    [begin
        {ok, Erlang} = kylix_ks:file(F),
        Out = filename:join([Root, ~s"build", filename:basename(F, ~s".ks") ++ ~s".erl"]),
        ok = file:write_file(Out, Erlang),
        {ok, M} = compile:file(Out, [{outdir, Ebin}, return_errors, nowarn_types]),
        _ = code:purge(M),
        {module, M} = code:load_file(M)
    end || F <- filelib:wildcard(Root ++ ~s"/src/main/kylix/**/*.ks")],
    ok.

-spec place(charlist(), string()) -> file:filename().
place(Root, Name) -> filename:join([Root, ~s"src/main", (filename:extension(Name) === ".ks" ? ~s"kylix" : ~s"resources"), Name.to_charlist()]).

-spec written(file:filename(), string()) -> ok.
written(File, Text) -> ok = filelib:ensure_dir(File), file:write_file(File, Text).

%% An application that starts again reads its files again: here the library does what restart/2 does.
-spec forgotten(atom()) -> ok.
forgotten(App) -> kylix_config:remove(App).

-spec reason(() -> dynamic()) -> dynamic().
reason(F) -> try F() of _ -> none catch error:Why -> Why end.

-spec contains(string(), string()) -> ok.
contains(Text, Part) -> binary:match(Text, Part) !== nomatch orelse error({Text, no, Part}), ok.

%% ---- Reading

-spec reads() -> ok.
reads() ->
    Web = <<"-module(ktx_web).\n-export([all/0]).\n"
        "-spec all() -> [integer() | string() | boolean()].\n"
        "all() ->\n"
        "    #{server := #{host := Host, port := Port}} = config,\n"
        "    Whole = config,\n"
        "    [Host, Port, config.server.port, Whole.server.port, ~f\"{{config.server.host}}:{{config.server.port + 1:d}}\", config.server?.idle_timeout ?? 0]\n"
        "        ++ [1, 2].map(X -> X + config.server.port) ++ [X || X <- [config.server.port], X < config.server.port + 1]\n"
        "        ++ names() ++ [config.server.port > 80 ? \"high\" : \"low\", last()].\n"
        "-spec names() -> [string()].\nnames() -> [from S in services.services where S.enabled === true select S.name].\n"
        "-spec last() -> integer().\nlast() ->\n    receive never -> 0 after config.server.port rem 2 -> (fun() -> config.server.port end)() end.\n">>,
    Files = [
        main(ktx, <<"-type service() :: #{name := string(), enabled := boolean()}.\n-type service_config() :: #{services := [service()]}.\n"
            "-configfile(config, app_config).\n-configfile(services, service_config, \"more/services.json\").\n">>,
            "-spec main([charlist()]) -> {[charlist()], [integer() | string() | boolean()]}.\nmain(Args) -> {Args, ktx_web:all()}.\n"),
        {"web/ktx_web.ks", Web},
        {"application.yaml", ?YAML},
        {"more/services.json", "{\"services\": [{\"name\": \"a\", \"enabled\": true}, {\"name\": \"b\", \"enabled\": false}]}"}
    ],
    {ok, {[~s"serve", ~s"--x"], ["localhost", 8080, 8080, 8080, "localhost:8081", 1800, 8081, 8082, 8080, "a", "high", 8080]}} = started(ktx, Files, [~s"serve", ~s"--x"]),
    %% What it was at the start is what it is.
    ok = written(place(filename:absname(~s"contexts/ktx"), "application.yaml"), "x: 1\n"),
    ["localhost", 8080 | _] = ktx_web:all(),
    ok.

-define(GIVES, "-spec main([charlist()]) -> {[charlist()], app_config()}.\nmain(Args) -> {Args, config}.\n").
-define(JSON, <<"{\"server\": {\"host\": \"${KTX_HOST:localhost}\", \"port\": 8080, \"idle_timeout\": \"1800s\"}, \"logging\": {\"level\": \"info\"}}">>).

-spec formats() -> ok.
formats() ->
    {ok, {_, Value}} = started(ktx_yaml, [main(ktx_yaml, "-configfile(config, app_config).", ?GIVES), {"application.yaml", ?YAML}], []),
    {ok, {_, Value}} = started(ktx_json, [main(ktx_json, "-configfile(config, app_config, \"app.json\").", ?GIVES), {"app.json", ?JSON}], []),
    #{server := #{host := "localhost", port := 8080, idle_timeout := 1800}, logging := #{level := info}} = Value,
    ok.

-spec precedence() -> ok.
precedence() ->
    Files = [main(ktx_env, "-configfile(config, app_config).", ?GIVES), {"application.yaml", ?YAML}],
    Env = filename:absname(~s"contexts/env.yaml"),
    ok = written(Env, "KTX_PORT: \"9090\"\nKTX_LEVEL: debug\n"),
    true = os:putenv(~s"KTX_LEVEL", ~s"warning"),
    try
        {ok, {[~s"a", ~s"b"], #{server := #{port := 9090}, logging := #{level := warning}}}} = started(ktx_env, Files, [~s"a", ~s"--envfile=" ++ Env, ~s"b"]),
        {ok, {[~s"a"], #{server := #{port := 9090}}}} = started(ktx_env, Files, [~s"--envfile", Env, ~s"a"]),
        {ok, {[], #{server := #{port := 8080}}}} = started(ktx_env, Files, []),
        {error, <<"--envfile: ", _/binary>>} = started(ktx_env, Files, [~s"--envfile=/there/is/none.yaml"])
    after os:unsetenv(~s"KTX_LEVEL")
    end,
    ok.

%% The message has the place and what was expected, and never the value.
-spec wrong_files() -> ok.
wrong_files() ->
    Yaml = fun(Text) -> {error, M} = started(ktx_bad, [main(ktx_bad, "-configfile(config, app_config).", ?GIVES), {"application.yaml", Text}], []), M end,
    Changed = fun(Old, New) -> Yaml(binary:replace(?YAML, Old, New)) end,
    Range = Changed("${KTX_PORT:8080}", "70001"),
    contains(Range, "application.yaml: server.port: expected port_num()"), nomatch = binary:match(Range, "70001"),
    contains(Changed("${KTX_PORT:8080}", "s3cret"), "server.port: expected"),
    contains(Changed("${KTX_LEVEL:info}", "verbose"), "logging.level: expected level()"),
    contains(Changed("${KTX_LEVEL:info}", "${KTX_NONE}"), "logging.level: the environment has no KTX_NONE"),
    contains(Changed("host:", "hots:"), "server.host: expected"),
    contains(Changed("30m", "30 minutes"), "server.idle_timeout: expected"),
    contains(Changed("  idle-timeout: 30m", "  idle-timeout: 30m\n  idle_timeout: 1"), "server.idle-timeout: it is there twice"),
    contains(Changed("logging:", "extra: 1\nlogging:"), "extra: there is no such key"),
    contains(Changed("logging:", "logging: {}\nlogging:"), "application.yaml: "),
    contains(Yaml("a: [1"), "application.yaml: "),
    contains(Yaml("- 1"), "application.yaml: "),
    Json = fun(Text) -> {error, M} = started(ktx_bad, [main(ktx_bad, "-configfile(config, app_config, \"a.json\").", ?GIVES), {"a.json", Text}], []), M end,
    contains(Json("{\"server\": 1, \"server\": 2}"), "duplicate_key"),
    contains(Json("{\"server\": "), "syntax"),
    contains(Json("{} {}"), "more_than_one_value"),
    contains(Json(binary:copy("[", 100)), "max_depth_exceeded"),
    {error, None} = started(ktx_bad, [main(ktx_bad, "-configfile(config, app_config).", ?GIVES)], []),
    contains(None, "there is no "),
    ok.

%% ---- The hooks

-define(HOOKS, <<"-type other() :: #{n := integer()}.\n-configfile(config, app_config).\n-configfile(second, other, \"second.yaml\").\n"
    "-spec config.loaded(app_config()) -> ok.\nconfig.loaded(#{server := #{port := Port}}) when Port < 100 -> error({bad_port, \"s3cret\"});\n"
    "config.loaded(#{server := #{port := Port}}) when Port < 200 -> error(\"a port over 200\");\n"
    "config.loaded(#{server := #{port := Port}}) -> kylix_context_seen ! {'config', Port, kylix_context:is_installed(ktx_hook)}, ok.\n"
    "-spec 'second.loaded'(other()) -> ok.\nsecond.loaded(#{n := N}) -> kylix_context_seen ! {'second', N}, ok.">>).

-spec seen() -> [dynamic()].
seen() -> receive {K, _, _} = M when K === config -> [M | seen()]; {second, _} = M -> [M | seen()] after 0 -> [] end.

-spec hooks() -> ok.
hooks() ->
    true = register(kylix_context_seen, self()),
    try
        Files = fun(Port, N) -> [main(ktx_hook, ?HOOKS, ?GIVES), {"application.yaml", binary:replace(?YAML, "${KTX_PORT:8080}", Port)}, {"second.yaml", <<"n: ", N/binary>>}] end,
        {ok, _} = started(ktx_hook, Files("8080", "2"), []),
        [{config, 8080, false}, {second, 2}] = seen(),
        %% main/1 again is not another start.
        {[~s"x"], _} = ktx_hook:main([~s"x"]),
        [] = seen(),
        %% All of the files are read before the first hook.
        {error, _} = started(ktx_hook, Files("8080", "two"), []),
        [] = seen(),
        {error, Why} = started(ktx_hook, Files("80", "2"), []),
        contains(Why, "config.loaded failed: bad_port"), nomatch = binary:match(Why, "s3cret"),
        {error, Told} = started(ktx_hook, Files("150", "2"), []),
        contains(Told, "application.yaml: a port over 200"),
        [] = seen(),
        false = kylix_context:is_installed(ktx_hook)
    after unregister(kylix_context_seen)
    end,
    ok.

-spec all_or_nothing() -> ok.
all_or_nothing() ->
    {error, _} = started(ktx_half, [main(ktx_half, <<"-type other() :: #{n := integer()}.\n-configfile(config, app_config).\n-configfile(second, other, \"second.yaml\").">>, ?GIVES), {"application.yaml", ?YAML}], []),
    false = kylix_context:is_installed(ktx_half),
    ok.

%% ---- The compiler

-spec atoms() -> ok.
atoms() ->
    Files = [main(ktx_atom, <<"-export([config/1]).\n-configfile(config, app_config).">>, <<
        "-spec config(atom()) -> atom().\nconfig('config') -> yes;\nconfig(_) -> no.\n"
        "-spec main([charlist()]) -> [dynamic()].\n"
        "main(_) ->\n    M = #{config => 1, other => config.server.port},\n    #{config := One} = M,\n"
        "    [One, M.config, config('config'), ktx_atom:config(other), [1].map(fun config/1), M#{config := 2}, map_get(server, config) === config.server, principal].\n">>), {"application.yaml", ?YAML}],
    {ok, [1, 1, yes, no, [no], #{config := 2, other := 8080}, true, principal]} = started(ktx_atom, Files, []),
    ok.

-spec wrong_programs() -> ok.
wrong_programs() ->
    Main = "-spec main([charlist()]) -> ok.\nmain(_) -> ok.\n",
    Error = fun(Attributes, Body) ->
        {Name, Text} = main(ktx_wrong, Attributes, Body),
        {error, {L, _, Why}} = kylix_ks:string(Text, Name),
        true = L > 1,
        unicode:characters_to_binary(Why)
    end,
    Declared = "-configfile(config, app_config).",
    Uses = fun(E) -> <<"-spec main([charlist()]) -> dynamic().\nmain(_) -> ", E/binary, ".\n">> end,
    contains(Error(Declared, Uses("config.server.prot")), "the context config.server has no prot: it has "),
    contains(Error(Declared, Uses("config.sever.port")), "the context config has no sever"),
    contains(Error(Declared, Uses("case self() of config -> 1; _ -> 2 end")), "write 'config'"),
    contains(Error(Declared, Uses("{config, 1} = {1, 1}")), "write 'config'"),
    contains(Error(Declared, Uses("if config.server.port > 1 -> 1; true -> 2 end")), "cannot be read in a guard"),
    contains(Error("-configfile(config, app_config).\n-configfile(config, app_config, \"b.yaml\").", Main), "there twice"),
    contains(Error("-configfile(config, no_such_type).", Main), "there is no type no_such_type"),
    contains(Error("-type open() :: map().\n-configfile(config, open).", Main), "takes any key"),
    contains(Error("-type number_of() :: integer().\n-configfile(config, number_of).", Main), "is not a map"),
    contains(Error("-configfile(principal, app_config).", Main), "this name is of Kylix"),
    contains(Error("-configfile(config).", Main), "takes a name, a type"),
    contains(Error("-configfile(config, app_config, \"../a.yaml\").", Main), "folder of resources"),
    contains(Error("-configfile(config, app_config, \"/etc/a.yaml\").", Main), "folder of resources"),
    contains(Error("-configfile(config, app_config, \"a.ini\").", Main), "reads .yaml, .yml and .json"),
    contains(Error(Declared, <<Main/binary, "-spec other.loaded(integer()) -> ok.\nother.loaded(_) -> ok.\n">>), "that is not in a -configfile"),
    {error, {_, _, NoMain}} = kylix_ks:string(<<"-module(a).\n-export([f/0]).\n-type t() :: #{a := integer()}.\n-configfile(config, t).\n-spec f() -> integer().\nf() -> config.a.\n">>, "a.ks"),
    contains(unicode:characters_to_binary(NoMain), "module with main/1"),
    %% One module of the application has all of them.
    Root = filename:absname(~s"contexts/ktx_two"),
    [ok = written(place(Root, Name), Text) || {Name, Text} <- [main(ktx_two_a, Declared, Main), main(ktx_two_b, "-configfile(other, app_config).", Main)]],
    {error, {_, _, Two}} = kylix_ks:file(place(Root, "ktx_two_a.ks")),
    contains(unicode:characters_to_binary(Two), "the ones of this application are in ktx_two_b"),
    ok.

%% ---- Applications

-spec two_applications() -> ok.
two_applications() ->
    Of = fun(App, Port) -> [main(App, <<"-export([port/0, through/1]).\n-configfile(config, app_config).">>,
        <<?GIVES/binary, "-spec port() -> integer().\nport() -> config.server.port.\n-spec through(module()) -> integer().\nthrough(M) -> M:port().\n">>),
        {"application.yaml", binary:replace(?YAML, "${KTX_PORT:8080}", Port)}] end,
    {ok, _} = started(ktx_one, Of(ktx_one, "1001"), []),
    ok = built(ktx_other, Of(ktx_other, "1002")),
    %% It has not started: there is nothing for it, and the one of who calls is not used in its place.
    {no_context, {ktx_other, config}} = reason(() -> ktx_one:through(ktx_other)),
    {_, _} = ktx_other:main([]),
    {1001, 1002, 1002, 1001} = {ktx_one:port(), ktx_other:port(), ktx_one:through(ktx_other), ktx_other:through(ktx_one)},
    ok = kylix_config:remove(ktx_one),
    1002 = ktx_other:port(),
    ok.

-spec application() -> ok.
application() ->
    Files = fun(Port) -> [{"ktx_otp.ks", <<"-module(ktx_otp).\n-behaviour(application).\n-export([start/2, stop/1, port/0]).\n", ?TYPES/binary, "-configfile(config, app_config).\n"
        "-spec start(application:start_type(), [integer()]) -> {ok, pid()}.\nstart(_, _) -> P = config.server.port, {ok, spawn_link(fun() -> receive P -> ok end end)}.\n"
        "-spec stop([integer()]) -> ok.\nstop(_) -> ok.\n-spec port() -> integer().\nport() -> config.server.port.\n">>},
        {"application.yaml", binary:replace(?YAML, "${KTX_PORT:8080}", Port)}] end,
    ok = built(ktx_otp, Files("1003")),
    ok = application:load({application, ktx_otp, [{mod, {ktx_otp, []}}, {modules, [ktx_otp]}, {applications, [kernel, stdlib]}]}),
    ok = application:start(ktx_otp),
    1003 = ktx_otp:port(),
    ok = application:stop(ktx_otp),
    ok = written(place(filename:absname(~s"contexts/ktx_otp"), "application.yaml"), binary:replace(?YAML, "${KTX_PORT:8080}", "1004")),
    ok = application:start(ktx_otp),
    1004 = ktx_otp:port(),
    ok = application:stop(ktx_otp),
    ok.

%% ---- Processes

%% The value is one, however many read it.
-spec many_processes() -> ok.
many_processes() ->
    {ok, _} = started(ktx_many, many(), []),
    Me = self(),
    Before = erlang:memory(total),
    Ps = [spawn_link(fun() -> Me ! {self(), ktx_many:port()}, receive stop -> ok end end) || _ <- lists:seq(1, 2000)],
    [receive {P, 8080} -> ok end || P <- Ps],
    Each = (erlang:memory(total) - Before) div 2000,
    [P ! stop || P <- Ps],
    %% The secret alone has 100000 bytes.
    Each < 50000 orelse error({each_process_takes, Each}),
    ok.

-spec many() -> files().
many() ->
    [main(ktx_many, <<"-export([port/0, whole/0]).\n-configfile(config, app_config).">>,
        <<?GIVES/binary, "-spec port() -> integer().\nport() -> config.server.port.\n-spec whole() -> app_config().\nwhole() -> config.\n">>),
        {"application.yaml", <<?YAML/binary, "secret: ", (binary:copy("x", 100000))/binary, "\n">>}].

%% ---- Who asks

-spec who(kylix_flash:request()) -> string().
who(_) -> principal.subject.id.

%% A process that the request starts is not the request.
-spec child(kylix_flash:request()) -> string().
child(_) ->
    Me = self(),
    Id = principal.subject.id,
    spawn(fun() -> Me ! {child, Id, try principal.subject.id catch error:{no_context, principal} -> "nobody" end} end),
    receive {child, Id, Its} -> ~f"{{Id}} and {{Its}}" end.

-spec fail(kylix_flash:request()) -> string().
fail(_) -> error({failed_for, byte_size(principal.subject.id)}).

-spec open(kylix_flash:request()) -> string().
open(_) -> try principal.subject.id catch error:{no_context, principal} -> "nobody" end.

%% The parts of an answer are made after the function ends.
-spec parts(kylix_flash:request()) -> kylix_flash:response().
parts(_) -> kylix_flash:stream(fun() -> {principal.subject.id, fun() -> done end} end).

-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, #{atom() => kylix_security:sec_val()}}.
init(Opts) -> {ok, Opts}.
-spec close(#{atom() => kylix_security:sec_val()}) -> ok.
close(_) -> ok.
-spec capabilities(#{atom() => kylix_security:sec_val()}) -> kylix_security:provider_capabilities().
capabilities(_) -> #{bearer => true}.
-spec authenticate(#{atom() => kylix_security:sec_val()}, kylix_security:credential(), kylix_security:request_context()) -> kylix_security:authn_result().
authenticate(_, #{kind := bearer, token := Token}, _) ->
    kylix_security:principal_from_claims(#{subject => kylix_security:subject("https://idp.test", Token), kind => user, groups => [], roles => [], permissions => []}, #{provider => ktx, source => "test"});
authenticate(_, _, _) -> {error, missing_credentials}.

-spec principal() -> ok.
principal() ->
    ok = kylix_security:register_provider(authenticator, ktx, ?MODULE),
    {ok, Handle} = kylix_security:start_provider(authenticator, ktx, #{}),
    App = kylix_flash:wsgi(?MODULE, #{authenticator => Handle}),
    Ask = fun(Path, Who) -> {<<Status:3/binary, _/binary>>, _, Body} = kylix_flash:request(App, "GET", Path, [{"authorization", <<"Bearer ", Who/binary>>} || Who !== ""], <<>>), {Status, Body} end,
    {"200", "ana"} = Ask("/who", "ana"),
    {"200", "bia"} = Ask("/who", "bia"),
    {"200", "ana and nobody"} = Ask("/child", "ana"),
    {"200", "ana"} = Ask("/parts", "ana"),
    {"401", _} = Ask("/who", ""),
    {"200", "nobody"} = Ask("/open", "ana"),
    %% The same process goes on after a failure, with nobody.
    logger:set_primary_config(level, none),
    {"500", _} = Ask("/fail", "ana"),
    logger:set_primary_config(level, notice),
    {"200", "nobody"} = Ask("/open", ""),
    {no_context, principal} = reason(() -> principal.subject.id),
    ok = kylix_security:stop_provider(Handle),
    ok.

-spec of_tests() -> ok.
of_tests() ->
    {ok, _} = started(ktx_tested, [main(ktx_tested, "-configfile(config, app_config).", ?GIVES), {"application.yaml", ?YAML}], []),
    Dir = filename:absname(~s"contexts/ktx_tested/src/test/kylix"),
    ok = filelib:ensure_path(Dir),
    Module = fun(Name, Text) -> File = filename:join(Dir, Name), ok = file:write_file(File, Text), kylix_ks:file(File) end,
    {ok, Reads} = Module(~s"a_test.ks", "-module(a_test).\n-export([port/0]).\n-spec port() -> integer().\nport() -> config.server.port.\n"),
    true = binary:match(Reads, "kylix_context:value(ktx_tested, config)") !== nomatch,
    {ok, Own} = Module(~s"b_test.ks", "-module(b_test).\n-export([main/1]).\n-type t :: #{n := integer}.\n-configfile(config, t).\n-spec main([charlist()]) -> integer().\nmain(_) -> config.n.\n"),
    true = binary:match(Own, "kylix_context:value(b_test, config)") !== nomatch,
    ok.

%% A module finds the types and the names of the arguments of another one in any folder of the application, before it is compiled.
-spec folders() -> ok.
folders() ->
    Main = {"ktx_folders.ks", "-module(ktx_folders).\n-export([main/1]).\n-type t() :: #{level := ktx_far:level(), n := ktx_far:small()}.\n-configfile(config, t).\n"
        "-spec main([charlist()]) -> {atom(), integer()}.\nmain(_) -> {config.level, ktx_far:twice(N := config.n)}.\n"},
    Far = {"deep/down/ktx_far.ks", "-module(ktx_far).\n-export([twice/1]).\n-export_type([level/0, small/0]).\n-enum level { low, high }.\n-type small() :: integer() where Value < 10.\n"
        "-spec twice(N :: integer()) -> integer().\ntwice(N) -> N * 2.\n"},
    {ok, {high, 6}} = started(ktx_folders, [Main, Far, {"application.yaml", "level: high\nn: 3\n"}], []),
    {error, Level} = started(ktx_folders, [Main, Far, {"application.yaml", "level: higher\nn: 3\n"}], []),
    contains(Level, "level: "),
    {error, Small} = started(ktx_folders, [Main, Far, {"application.yaml", "level: low\nn: 30\n"}], []),
    contains(Small, "n: "),
    ok.

%% In the VM of Kylix only the library writes. The official Erlang cannot know who calls.
-spec writers() -> ok.
writers() ->
    {ok, _} = started(ktx_many, many(), []),
    case erlang:is_builtin(kylix_context, value, 2) of
        true ->
            [not_allowed = reason(F) || F <- [
                fun() -> kylix_context:install(ktx_many, [{config, #{}}]) end, fun() -> kylix_context:install(ktx_new, []) end,
                fun() -> kylix_context:remove(ktx_many) end, fun() -> apply(kylix_context, bind, [#{}, none]) end, fun() -> kylix_context:unbind() end,
                fun() -> kylix_context:bound() end, fun() -> apply(kylix_context, rebind, [#{}]) end]],
            [] = [K || {{kylix_context, _} = K, _} <- persistent_term:get()];
        false -> installed = reason(() -> kylix_context:install(ktx_many, []))
    end,
    8080 = ktx_many:port(),
    ok.

%% ---- make bench-context

-spec bench() -> ok.
bench() ->
    {ok, _} = started(ktx_many, many(), []),
    Value = ktx_many:whole(),
    T = ets:new(ktx, [public, {read_concurrency, true}]),
    true = ets:insert(T, {config, Value}),
    persistent_term:put(ktx, Value),
    N = 1_000_000,
    Ways = [
        {"config.server.port", fun() -> ktx_many:port() end},
        {"persistent_term", fun() -> #{server := #{port := P}} = persistent_term:get(ktx), P end},
        {"ets:lookup", fun() -> [{_, #{server := #{port := P}}}] = ets:lookup(T, config), P end},
        {"an argument", fun() -> #{server := #{port := P}} = Value, P end}
    ],
    [begin
        Runs = lists:sort([element(1, timer:tc(fun() -> loop(F, N) end)) * 1000 / N || _ <- lists:seq(1, 21)]),
        io:format("~-20ts ~6.1f ns, median ~.1f, 95% ~.1f~n", [Name, hd(Runs), lists:nth(11, Runs), lists:nth(20, Runs)])
    end || {Name, F} <- Ways],
    [begin
        garbage_collect(),
        Me = self(),
        Before = erlang:memory(total),
        {Us, Ps} = timer:tc(fun() ->
            L = [spawn_link(fun() -> Me ! {self(), ktx_many:port()}, receive stop -> ok end end) || _ <- lists:seq(1, C)],
            [receive {P, _} -> ok end || P <- L],
            L
        end),
        io:format("~w processes that read it: ~w bytes and ~.1f us each~n", [C, (erlang:memory(total) - Before) div C, Us / C]),
        [P ! stop || P <- Ps]
    end || C <- [1, 1000, 10000]],
    ok.

-spec loop(fun(() -> dynamic()), non_neg_integer()) -> ok.
loop(_, 0) -> ok;
loop(F, N) -> F(), loop(F, N - 1).
