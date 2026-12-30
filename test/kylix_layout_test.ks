-module(kylix_layout_test).

-export([run/0]).

-spec run() -> ok.
run() ->
    Tests = [
        {"kylix_new_validations", fun test_kylix_new_validations/0},
        {"cli_new_build_and_run_isolated_from_tests", fun test_cli_new_build_and_run/0},
        {"config_executable_three_modes", fun test_config_executable_three_modes/0},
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
