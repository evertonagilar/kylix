%%%-------------------------------------------------------------------
%%% Kylix Real-World Project Integration Test: erlangMS/ems-bus
%%% 1. Compiles all 202 .erl files (9 deps + ems-bus) using Stage-2 Kylix
%%%    including exprecs, qlc_pt, and ms_transform parse transforms.
%%% 2. Validates every .beam in OTP 29's BEAM loader.
%%% 3. Boots the real ems-bus OTP application and verifies live HTTP
%%%    responses on port 2301 (200 OK on / and 404 JSON on unknown route).
%%%-------------------------------------------------------------------
-module(kylix_emsbus_test).
-export([run/0, verify_runtime/0]).

run() ->
    io:format("~n=== Kylix Real-World Project Test: erlangMS/ems-bus ===~n~n"),
    Root = filename:absname("test/projects/ems-bus"),
    DepsDir = filename:join(Root, "_deps"),
    OutDir = filename:absname("build/ems_bus_test/ebin"),
    ok = filelib:ensure_dir(filename:join(OutDir, "x")),

    DepNames = ["parse_trans", "ranch", "cowlib", "cowboy", "jsx",
                "json_rec", "poolboy", "mochiweb", "rfc3339"],
    IncOpts = [{i, filename:join(Root, "include")},
               {i, Root},
               {i, DepsDir}] ++
              [{i, filename:join([DepsDir, D, "include"])} || D <- DepNames] ++
              [{i, filename:join([DepsDir, D, "src"])} || D <- DepNames],
    DepFiles = lists:append([lists:sort(filelib:wildcard(filename:join([DepsDir, D, "src", "**", "*.erl"])))
                             || D <- DepNames]),
    AppFiles = lists:sort(filelib:wildcard(filename:join([Root, "src", "**", "*.erl"]))),
    AllFiles = DepFiles ++ AppFiles,
    true = length(AllFiles) >= 200,

    %% Add OutDir so Kylix-compiled parse_trans (exprecs) is loaded when compiling ems-bus
    code:add_patha(OutDir),

    io:format("  [1/3] Compiling & BEAM-validating ~p modules with Stage-2 Kylix... ", [length(AllFiles)]),
    T0 = erlang:monotonic_time(millisecond),
    Failures = lists:filtermap(fun(F) ->
        Opts = [{outdir, OutDir} | IncOpts],
        case kylix_beam:compile_file(F, Opts) of
            {ok, Mod} ->
                BeamPath = filename:join(OutDir, atom_to_list(Mod) ++ ".beam"),
                {ok, Bin} = file:read_file(BeamPath),
                case code:load_binary(Mod, BeamPath, Bin) of
                    {module, Mod} -> false;
                    {error, R} -> {true, {load_err, F, R}}
                end;
            {error, E} -> {true, {compile_err, F, E}}
        end
    end, AllFiles),
    ElapsedMs = erlang:monotonic_time(millisecond) - T0,
    case Failures of
        [] ->
            io:format("PASS (~p/~p modules in ~p ms)~n",
                      [length(AllFiles), length(AllFiles), ElapsedMs]);
        _ ->
            io:format("FAIL (~p failures)~n", [length(Failures)]),
            lists:foreach(fun(X) -> io:format("        ~p~n", [X]) end, Failures),
            halt(1)
    end,

    %% Write .app descriptors for all 11 OTP applications
    io:format("  [2/3] Generating OTP .app descriptors... "),
    AppSrcs = [
        filename:join([DepsDir, "cowboy", "ebin", "cowboy.app"]),
        filename:join([DepsDir, "cowlib", "ebin", "cowlib.app"]),
        filename:join([DepsDir, "ranch", "ebin", "ranch.app"]),
        filename:join([DepsDir, "json_rec", "src", "json_rec.app.src"]),
        filename:join([DepsDir, "jsx", "src", "jsx.app.src"]),
        filename:join([DepsDir, "mochiweb", "src", "mochiweb.app.src"]),
        filename:join([DepsDir, "parse_trans", "src", "parse_trans.app.src"]),
        filename:join([DepsDir, "poolboy", "src", "poolboy.app.src"]),
        filename:join([DepsDir, "rfc3339", "src", "rfc3339.app.src"]),
        filename:join([Root, "src", "auth", "oauth2", "src", "oauth2.app.src"]),
        filename:join([Root, "src", "ems_bus.app.src"])
    ],
    lists:foreach(fun(F) ->
        {ok, [{application, Name, Props}]} = file:consult(F),
        Props2 = lists:map(fun({vsn, _}) -> {vsn, "1.0.0"}; (P) -> P end, Props),
        Out = filename:join(OutDir, atom_to_list(Name) ++ ".app"),
        ok = file:write_file(Out, io_lib:format("~p.~n", [{application, Name, Props2}]))
    end, AppSrcs),
    io:format("PASS (~p apps)~n", [length(AppSrcs)]),

    %% Boot ems-bus in a clean distributed Erlang node using ONLY Kylix-compiled beams
    io:format("  [3/3] Booting Kylix-built ems-bus and executing live HTTP checks... "),
    TestEbin = filename:absname("build/test"),
    DbDir = filename:join([Root, "priv", "db"]),
    os:cmd("rm -rf " ++ DbDir),
    Cmd = lists:flatten(io_lib:format(
        "cd \"~s\" && timeout 35 erl -sname emsbus_kylix_test -setcookie erlangms "
        "-pa \"~s\" -pa \"~s\" -noshell -eval 'kylix_emsbus_test:verify_runtime().' 2>&1",
        [Root, OutDir, TestEbin])),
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
            io:format("~n=== Real-World Project Test (ems-bus): PASSED ===~n"),
            halt(0)
    end.

%% Executed inside the isolated ems-bus node
verify_runtime() ->
    try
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
        true = length(Body200) > 10,
        io:format("EMSBUS_CHECK: GET http://127.0.0.1:2301/ -> HTTP 200 OK (~p bytes): ~s~n",
                  [length(Body200), lists:sublist(Body200, 120)]),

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
