%%%-------------------------------------------------------------------
%%% Kylix Real-World Project Integration Test: erlangMS/ems-bus
%%% 1. Runs the UNMODIFIED `./build.sh` (rebar3) of erlangMS/ems-bus
%%%    with `build/otp/bin` on `PATH` (Kylix `erl`, `erlc` and `escript`).
%%% 2. Audits EVERY generated .beam in test/projects/erlangms/ems-bus/_build to prove
%%%    100% have compile_info {version, "kylix-1.0.5"} (zero erlc usage).
%%% 3. Boots ems-bus from test/projects/erlangms/ems-bus/_build/default/lib/*/ebin (exact
%%%    same paths as start.sh) and verifies live HTTP 200 OK & 404 JSON.
%%%-------------------------------------------------------------------
-module(kylix_emsbus_test).
-export([run/0, verify_runtime/0]).

run() ->
    io:format("~n=== Kylix Real-World Project Test: erlangMS/ems-bus (via rebar3 ./build.sh) ===~n~n"),
    Root = filename:absname("test/projects/erlangms/ems-bus"),
    OtpBin = filename:absname("build/otp/bin"),
    BuildBase = filename:join(Root, "_build"),

    %% [1/3] Run unmodified ./build.sh with build/otp/bin on PATH
    io:format("  [1/3] Running unmodified ems-bus ./build.sh (rebar3) via Kylix... "),
    file:del_dir_r(BuildBase),
    T0 = erlang:monotonic_time(millisecond),
    BuildCmd = lists:flatten(io_lib:format(
        "cd \"~s\" && PATH=\"~s:$PATH\" ./build.sh 2>&1; echo \"EXIT_CODE=$?\"",
        [Root, OtpBin])),
    BuildOut = os:cmd(BuildCmd),
    ElapsedMs = erlang:monotonic_time(millisecond) - T0,
    case string:find(BuildOut, "EXIT_CODE=0") of
        nomatch ->
            io:format("FAIL~n~s~n", [BuildOut]),
            halt(1);
        _ ->
            io:format("PASS (~p ms)~n", [ElapsedMs])
    end,

    %% [2/3] Forensic CInf audit: every .beam in test/projects/erlangms/ems-bus/_build MUST be compiled by Kylix
    io:format("  [2/3] Auditing CInf version stamp on all rebar3-generated .beam files... "),
    Beams = lists:sort(filelib:wildcard(BuildBase ++ "/default/lib/*/ebin/*.beam")),
    true = length(Beams) >= 200,
    NonKylix = lists:filtermap(fun(F) ->
        {ok, {Mod, [{compile_info, Info}]}} = beam_lib:chunks(F, [compile_info]),
        case proplists:get_value(version, Info) of
            "kylix-1.0.5" -> false;
            Other -> {true, {Mod, Other, F}}
        end
    end, Beams),
    case NonKylix of
        [] ->
            io:format("PASS (~p/~p beams stamped \"kylix-1.0.5\")~n",
                      [length(Beams), length(Beams)]);
        _ ->
            io:format("FAIL (~p non-Kylix beams found)~n        ~p~n",
                      [length(NonKylix), lists:sublist(NonKylix, 10)]),
            halt(1)
    end,

    %% [3/3] Boot ems-bus using test/projects/erlangms/ems-bus/_build/default/lib/*/ebin (exact start.sh layout)
    io:format("  [3/3] Booting Kylix-built ems-bus and executing live HTTP checks... "),
    TestEbin = filename:absname("build/test"),
    DbDir = filename:join([Root, "priv", "db"]),
    os:cmd("rm -rf " ++ DbDir),
    EbinDirs = filelib:wildcard(BuildBase ++ "/default/lib/*/ebin"),
    PaArgs = lists:flatten([" -pa \"" ++ D ++ "\"" || D <- EbinDirs]),
    Cmd = lists:flatten(io_lib:format(
        "cd \"~s\" && timeout 35 erl -sname emsbus_kylix_test -setcookie erlangms~s "
        "-pa \"~s\" -noshell -eval 'kylix_emsbus_test:verify_runtime().' 2>&1",
        [Root, PaArgs, TestEbin])),
    Output = os:cmd(Cmd),
    case string:find(Output, "KYLIX_EMSBUS_RUNTIME_OK") of
        nomatch ->
            io:format("FAIL~n~s~n", [Output]),
            halt(1);
        _ ->
            Lines = [L || L <- string:split(Output, "\n", all),
                          lists:prefix("EMSBUS_CHECK:", L)],
            io:format("PASS~n"),
            lists:foreach(fun(L) -> io:format("        ~s~n", [L]) end, Lines),
            io:format("~n=== Real-World Project Test (ems-bus via rebar3 + Kylix): PASSED ===~n"),
            halt(0)
    end.

%% Executed inside the isolated ems-bus node
verify_runtime() ->
    try
        %% ems_bus:start/0 leaves os_mon to the release.
        {ok,_} = application:ensure_all_started(os_mon),
        ok = ems_bus:start(),
        %% Verify exprecs-generated record constructor works
        ServiceRec = ems_schema:new(service),
        service = element(1, ServiceRec),
        Children = supervisor:which_children(ems_bus_sup),
        true = length(Children) >= 15,
        io:format("EMSBUS_CHECK: ems_bus:start() = ok, ~p supervised workers active, exprecs OK~n",
                  [length(Children)]),

        %% Wait for Cowboy/Ranch HTTP listener (ems_http_server has 12s start_timeout)
        ok = wait_for_ranch(100),
        Listeners = maps:keys(ranch:info()),
        true = lists:member(ems_http_server_port_2301_listener_1, Listeners),
        io:format("EMSBUS_CHECK: Cowboy/Ranch listener active: ~p~n", [Listeners]),

        %% Live HTTP GET / (ems_info_service:info) -> expect 200 OK + JSON body
        {ok, {{_, 200, _}, _, Body200}} =
            httpc:request(get, {"http://127.0.0.1:2301/", []}, [{timeout, 5000}], []),
        true = string:find(Body200, "It works") =/= nomatch,
        io:format("EMSBUS_CHECK: GET http://127.0.0.1:2301/ -> HTTP 200 OK: ~s~n", [Body200]),

        %% Live HTTP GET /unknown_route -> expect 404 + {"error": "enoent_service_contract"}
        {ok, {{_, 404, _}, _, Body404}} =
            httpc:request(get, {"http://127.0.0.1:2301/unknown_route", []}, [{timeout, 5000}], []),
        true = string:find(Body404, "enoent_service_contract") =/= nomatch,
        io:format("EMSBUS_CHECK: GET http://127.0.0.1:2301/unknown_route -> HTTP 404: ~s~n",
                  [Body404]),

        ems_bus:stop(),
        io:format("KYLIX_EMSBUS_RUNTIME_OK~n"),
        halt(0)
    catch
        C:R:S ->
            io:format("EMSBUS_RUNTIME_FAIL: ~p:~p~n~p~n", [C, R, lists:sublist(S, 8)]),
            halt(1)
    end.

wait_for_ranch(0) -> timeout;
wait_for_ranch(N) ->
    case maps:size(ranch:info()) > 0 of
        true -> ok;
        false ->
            timer:sleep(250),
            wait_for_ranch(N - 1)
    end.
