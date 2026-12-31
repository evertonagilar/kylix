-module(kylix_layout_test).

-export([run/0]).

-spec run() -> ok.
run() ->
    Tests = [
        {"kylix_new_validations", fun test_kylix_new_validations/0},
        {"cli_new_build_and_run_isolated_from_tests", fun test_cli_new_build_and_run/0},
        {"config_executable_three_modes", fun test_config_executable_three_modes/0},
        {"configfile_executable", fun test_configfile_executable/0},
        {"stores_executable", fun test_stores_executable/0},
        {"web_new_build_and_conventions", fun test_web_new_build_and_conventions/0},
        {"layout_conflict_and_static_collision", fun test_layout_conflict_and_static_collision/0}
    ],
    Results = [run_one(Name, F) || {Name, F} <- Tests],
    Passed = length([ok || ok <- Results]),
    Total = length(Tests),
    io:format("kylix_layout_test: ~w of ~w passed~n", [Passed, Total]),
    case Passed =:= Total of
        true -> ok;
        false -> error({failed, Total - Passed})
    end.

-spec run_one(erlang:string(), fun(() -> ok)) -> ok | fail.
run_one(Name, F) ->
    try
        ok = F(),
        io:format("  ok ~ts~n", [Name]),
        ok
    catch
        C:R:St ->
            io:format("  FAIL ~ts: ~p:~p~n~p~n", [Name, C, R, St]),
            fail
    end.

-spec tmp_dir(string()) -> charlist().
tmp_dir(Tag) ->
    Dir = unicode:characters_to_list(~f"/tmp/kylix_layout_{{Tag}}_{{erlang:unique_integer([positive])}}"),
    ok = filelib:ensure_path(Dir),
    Dir.

-spec run_cmd(charlist(), [charlist()], charlist(), [{charlist(), charlist()}]) -> {integer(), binary()}.
run_cmd(Exe, Args, Cwd, Env) ->
    Port = open_port({spawn_executable, Exe}, [
        {args, Args},
        {cd, Cwd},
        {env, Env},
        binary,
        exit_status,
        stderr_to_stdout
    ]),
    collect_port(Port, []).

-spec collect_port(port(), [binary()]) -> {integer(), binary()}.
collect_port(Port, Acc) ->
    receive
        {Port, {data, Data}} -> collect_port(Port, [Data | Acc]);
        {Port, {exit_status, Code}} -> {Code, iolist_to_binary(lists:reverse(Acc))}
    after 60000 ->
        try port_close(Port) catch _:_ -> ok end,
        {124, <<"timeout">>}
    end.

-spec kylix_bin() -> charlist().
kylix_bin() ->
    filename:join([code:root_dir(), ~s"bin", ~s"kylix"]).

%% 1. kylix new validations: invalid names, unknown template, no overwrite, --help
-spec test_kylix_new_validations() -> ok.
test_kylix_new_validations() ->
    Dir = tmp_dir("val"),
    defer file:del_dir_r(Dir),
    DirBin = unicode:characters_to_binary(Dir),

    {made, [_]} = kylix_new:run(["--help"]),
    {error, _} = kylix_new:run(["123bad", "--dir", DirBin]),
    {error, _} = kylix_new:run(["../escape", "--dir", DirBin]),
    {error, _} = kylix_new:run(["erlang", "--dir", DirBin]),
    {error, _} = kylix_new:run(["goodname", "--template=unknown", "--dir", DirBin]),

    %% Create once, then refuse to overwrite
    {made, _} = kylix_new:run(["sample", "--dir", DirBin]),
    Marker = filename:join([Dir, ~s"sample", ~s"README.md"]),
    ok = file:write_file(Marker, "KEEP_ME"),
    {error, _} = kylix_new:run(["sample", "--dir", DirBin]),
    {ok, "KEEP_ME"} = file:read_file(Marker),
    ok.

%% 2. kylix new hello -> broken test in src/test/kylix ignored -> kylix build -> run in empty dir
-spec test_cli_new_build_and_run() -> ok.
test_cli_new_build_and_run() ->
    Dir = tmp_dir("cli"),
    EmptyDir = tmp_dir("cli_empty"),
    defer file:del_dir_r(Dir),
    defer file:del_dir_r(EmptyDir),

    {made, _} = kylix_new:run(["hello", "--dir", unicode:characters_to_binary(Dir)]),
    Proj = filename:join(Dir, ~s"hello"),

    %% Intentionally broken file in src/test/kylix MUST NOT affect production build
    ok = file:write_file(filename:join([Proj, ~s"src", ~s"test", ~s"kylix", ~s"broken_test.ks"]),
        "-module(broken_test).\nthis is intentionally invalid syntax !!!\n"),

    {0, _Out} = run_cmd(kylix_bin(), [~s"build"], Proj, []),
    Exe = filename:join([Proj, ~s"build", ~s"hello"]),
    true = filelib:is_regular(Exe),

    %% Run from empty directory with no sources
    {0, Out1} = run_cmd(Exe, [], EmptyDir, []),
    "Hello from hello, world!" = string:trim(Out1),
    {0, Out2} = run_cmd(Exe, [~s"Kylix"], EmptyDir, []),
    "Hello from hello, Kylix!" = string:trim(Out2),
    ok.

%% 3. Standard layout + Kylix Config (#182 + #183): executable in empty dir across 3 modes + fail-fast
-spec test_config_executable_three_modes() -> ok.
test_config_executable_three_modes() ->
    Dir = tmp_dir("cfg"),
    EmptyDir = tmp_dir("cfg_empty"),
    defer file:del_dir_r(Dir),
    defer file:del_dir_r(EmptyDir),

    Proj = filename:join(Dir, ~s"cfgdemo"),
    ok = filelib:ensure_path(filename:join([Proj, ~s"src", ~s"main", ~s"kylix"])),
    ok = filelib:ensure_path(filename:join([Proj, ~s"src", ~s"main", ~s"resources"])),

    AppSrc = "{application, cfgdemo, [{description, \"cfg demo\"}, {vsn, \"0.1.0\"}, {registered, []}, {applications, [kernel, stdlib, kylix]}, {modules, []}]}.\n",
    ok = file:write_file(filename:join([Proj, ~s"src", ~s"main", ~s"kylix", ~s"cfgdemo.app.src"]), AppSrc),

    Yaml = "server:\n  host: \"${CFGDEMO_HOST:  127.0.0.1  }\"\n  port: \"${CFGDEMO_PORT:8080}\"\n",
    ok = file:write_file(filename:join([Proj, ~s"src", ~s"main", ~s"resources", ~s"application.yaml"]), Yaml),

    MainKs = "-module(cfgdemo).\n"
             "-export([main/1]).\n"
             "-type port_num() :: integer() where Value in 1..65535.\n"
             "-type server_cfg :: #{host := string { setter(_, V) -> V.trim() }, port := port_num}.\n"
             "-type app_cfg :: #{server := server_cfg}.\n"
             "-spec main([charlist()]) -> ok.\n"
             "main(Args) ->\n"
             "    Cfg = kylix_config:load(cfgdemo, #{args => Args}) as app_cfg(),\n"
             "    io:format(\"~ts:~w~n\", [Cfg.server.host, Cfg.server.port]).\n",
    ok = file:write_file(filename:join([Proj, ~s"src", ~s"main", ~s"kylix", ~s"cfgdemo.ks"]), MainKs),

    {0, _BuildOut} = run_cmd(kylix_bin(), [~s"build"], Proj, []),
    Exe = filename:join([Proj, ~s"build", ~s"cfgdemo"]),
    true = filelib:is_regular(Exe),

    %% Mode 1: defaults only, from empty dir
    {0, M1} = run_cmd(Exe, [], EmptyDir, []),
    "127.0.0.1:8080" = string:trim(M1),

    %% Mode 2: --envfile=local.yaml
    EnvFile = filename:join(EmptyDir, ~s"local.yaml"),
    ok = file:write_file(EnvFile, "CFGDEMO_PORT: \"9090\"\nCFGDEMO_HOST: \"0.0.0.0\"\n"),
    {0, M2} = run_cmd(Exe, [~s"--envfile=local.yaml"], EmptyDir, []),
    "0.0.0.0:9090" = string:trim(M2),

    %% Mode 3: real process env overrides envfile
    {0, M3} = run_cmd(Exe, [~s"--envfile=local.yaml"], EmptyDir, [{~s"CFGDEMO_PORT", ~s"7070"}]),
    "0.0.0.0:7070" = string:trim(M3),

    %% Fail-fast: invalid port exits non-zero
    {Code4, _} = run_cmd(Exe, [], EmptyDir, [{~s"CFGDEMO_PORT", ~s"99999"}]),
    true = (Code4 =/= 0),
    ok.

%% 3b. -configfile (#252): two resources inside the executable, another module reads them, and what is missing or wrong stops it
-spec test_configfile_executable() -> ok.
test_configfile_executable() ->
    Dir = tmp_dir("ctx"),
    EmptyDir = tmp_dir("ctx_empty"),
    defer file:del_dir_r(Dir),
    defer file:del_dir_r(EmptyDir),
    Write = fun(Name, Text) -> F = filename:join(Dir, Name), ok = filelib:ensure_dir(F), ok = file:write_file(F, Text) end,
    Write(~s"src/main/kylix/ctxdemo.ks", "-module(ctxdemo).\n-export([main/1]).\n-type port_num() :: pos_integer() where Value =< 65535.\n"
        "-type app_config :: #{server := #{host := string, port := port_num(), idle_timeout := kylix_duration:duration()}, password := string}.\n"
        "-type limits :: #{max := pos_integer}.\n"
        "-configfile(config, app_config).\n-configfile(limits, limits, \"limits.json\").\n"
        "-spec main([charlist()]) -> ok.\nmain(Args) -> io:format(\"~ts ~p~n\", [ctx_web:address(), Args]).\n"),
    Write(~s"src/main/kylix/web/ctx_web.ks", "-module(ctx_web).\n-export([address/0]).\n-spec address() -> string().\n"
        "address() -> ~f\"{{config.server.host}}:{{config.server.port}} {{config.server.idle_timeout}} {{limits.max}}\".\n"),
    Write(~s"src/main/resources/application.yaml", "server:\n  host: \"${CTX_HOST:127.0.0.1}\"\n  port: \"${CTX_PORT:8080}\"\n  idle-timeout: 30m\npassword: \"${CTX_PASSWORD:segredo}\"\n"),
    {Missing, Why} = run_cmd(kylix_bin(), [~s"build"], Dir, []),
    true = Missing =/= 0 andalso string:find(Why, "there is no limits.json") =/= nomatch,
    Write(~s"src/main/resources/limits.json", "{\"max\": 5}"),
    {0, _} = run_cmd(kylix_bin(), [~s"build"], Dir, []),
    Exe = filename:join([Dir, ~s"build", ~s"ctxdemo"]),
    {0, M1} = run_cmd(Exe, [~s"a"], EmptyDir, []),
    "127.0.0.1:8080 1800 5 [\"a\"]" = string:trim(M1),
    ok = file:write_file(filename:join(EmptyDir, ~s"local.yaml"), "CTX_PORT: \"9090\"\n"),
    {0, M2} = run_cmd(Exe, [~s"--envfile=local.yaml", ~s"b"], EmptyDir, []),
    "127.0.0.1:9090 1800 5 [\"b\"]" = string:trim(M2),
    {Code, M3} = run_cmd(Exe, [], EmptyDir, [{~s"CTX_PORT", ~s"99999"}]),
    true = Code =/= 0 andalso string:find(M3, "server.port") =/= nomatch,
    true = string:prefix(M3, "ctxdemo: application.yaml: server.port: ") =/= nomatch,
    nomatch = string:find(M3, "99999"),
    nomatch = string:find(M3, "segredo"),
    ok.

%% 3c. -kv (#253): the example of the docs, with what the SQLite needs inside; another provider is only another file
-spec test_stores_executable() -> ok.
test_stores_executable() ->
    Dir = tmp_dir("kv"),
    EmptyDir = tmp_dir("kv_empty"),
    defer file:del_dir_r(Dir),
    defer file:del_dir_r(EmptyDir),
    Example = filename:join([code:root_dir(), ~s"..", ~s"..", ~s"examples", ~s"estado"]),
    [begin
        To = filename:join(Dir, F),
        ok = filelib:ensure_dir(To),
        {ok, _} = file:copy(filename:join(Example, F), To)
    end || F <- filelib:wildcard(~s"src/**/*.*", Example)],
    Built = fun() -> {0, _} = run_cmd(kylix_bin(), [~s"build"], Dir, []), filename:join([Dir, ~s"build", ~s"estado"]) end,
    Exe = Built(),
    {0, M1} = run_cmd(Exe, [], EmptyDir, []),
    "em execução: resumir o relatório (60%)\nnós prontos: 10.0.0.1, 10.0.0.3\ntema dark, partida número 1" = string:trim(M1),
    {0, M2} = run_cmd(Exe, [], EmptyDir, []),
    true = string:find(M2, "partida número 2") =/= nomatch,
    Yaml = filename:join([Dir, ~s"src", ~s"main", ~s"resources", ~s"application.yaml"]),
    ok = file:write_file(Yaml, "kv:\n  agents: {provider: memory}\n  nodes: {provider: sqlite, url: \"sqlite://./nos.db\"}\n  preferences: {provider: memory}\n"),
    Other = Built(),
    [begin
        {0, M3} = run_cmd(Other, [], EmptyDir, []),
        true = string:find(M3, "partida número 1") =/= nomatch
    end || _ <- [1, 2]],
    true = filelib:is_regular(filename:join(EmptyDir, ~s"nos.db")),
    ok = file:write_file(Yaml, "kv:\n  agents: {provider: memory}\n  nodes: {provider: memory}\n"),
    {Code, M4} = run_cmd(Built(), [], EmptyDir, []),
    true = Code =/= 0,
    "estado: application.yaml: kv.preferences: it is not in the configuration, that says which provider it has" = string:trim(M4),
    ok.

%% 4. kylix new mysite --template=web -> builds with auto Flash/Jinja/Config conventions
-spec test_web_new_build_and_conventions() -> ok.
test_web_new_build_and_conventions() ->
    Dir = tmp_dir("web"),
    defer file:del_dir_r(Dir),

    {made, _} = kylix_new:run(["mysite", "--template=web", "--dir", unicode:characters_to_binary(Dir)]),
    Proj = filename:join(Dir, ~s"mysite"),
    {0, _Out} = run_cmd(kylix_bin(), [~s"build"], Proj, []),
    Exe = filename:join([Proj, ~s"build", ~s"mysite"]),
    true = filelib:is_regular(Exe),
    ok.

%% 5. Layout conflict (legacy src/*.ks + src/main/kylix) and static asset collision
-spec test_layout_conflict_and_static_collision() -> ok.
test_layout_conflict_and_static_collision() ->
    Dir = tmp_dir("conflict"),
    defer file:del_dir_r(Dir),

    {made, _} = kylix_new:run(["confapp", "--dir", unicode:characters_to_binary(Dir)]),
    Proj = filename:join(Dir, ~s"confapp"),

    %% Legacy file directly under src/ triggers actionable conflict error
    LegacyFile = filename:join([Proj, ~s"src", ~s"legacy.ks"]),
    ok = file:write_file(LegacyFile, "-module(legacy).\n"),
    {Code1, Out1} = run_cmd(kylix_bin(), [~s"build"], Proj, []),
    true = (Code1 =/= 0),
    true = (binary:match(Out1, <<"layout conflict">>) =/= nomatch),
    ok = file:delete(LegacyFile),

    %% Static asset collision between hand-written and generated-resources fails cleanly
    HandCss = filename:join([Proj, ~s"src", ~s"main", ~s"resources", ~s"static", ~s"app.css"]),
    GenCss = filename:join([Proj, ~s"build", ~s"generated-resources", ~s"static", ~s"app.css"]),
    ok = filelib:ensure_dir(HandCss),
    ok = filelib:ensure_dir(GenCss),
    ok = file:write_file(HandCss, "body { color: red; }\n"),
    ok = file:write_file(GenCss, "body { color: blue; }\n"),
    {Code2, Out2} = run_cmd(kylix_bin(), [~s"build"], Proj, []),
    true = (Code2 =/= 0),
    true = (binary:match(Out2, <<"static asset collision">>) =/= nomatch),
    ok.
