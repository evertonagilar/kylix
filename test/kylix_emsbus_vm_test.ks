%% Live test of erlangMS/ems-bus on the Kylix VM (HTTP + OAuth2 + LDAPv3), written in pure Kylix.
%% Uses only 127.0.0.1 and fictitious credentials; never modifies ems-bus files or external processes.
-module(kylix_emsbus_vm_test).
-export([run/1]).

-define(HTTP_PORT, 2301).
-define(LDAP_PORT, 2389).

-spec run([charlist()]) -> no_return().
%% The answer goes to halt only when the VM has ended and its files are gone.
run([KylixRoot]) ->
    _ = inets:start(),
    Status = try live(KylixRoot), 0 catch
        throw:{fail, Check, Expected, Got} ->
            io:format("FAIL ~ts~n  expected: ~p~n  got:      ~p~n", [Check, Expected, Got]),
            1
    end,
    halt(Status).

-spec live(charlist()) -> ok.
live(KylixRoot) ->
    io:put_chars("=== Kylix VM Live Test: erlangMS/ems-bus HTTP + OAuth2 + LDAP (ZERO erl/beam.smp) ===\n"),
    check_port_free(?HTTP_PORT),
    check_port_free(?LDAP_PORT),
    EmsDir = filename:join([KylixRoot, "test", "projects", "erlangms", "ems-bus"]),
    VmPath = filename:join([KylixRoot, "build", "kylix_vm"]),
    ConfDir = ~f"/tmp/emsbus_vm_test_conf_{{os:getpid()}}_{{erlang:unique_integer([positive])}}",
    ConfDirStr = binary_to_list(ConfDir),
    ok = filelib:ensure_dir(filename:join(ConfDirStr, "x")),
    _ = file:del_dir_r(filename:join([EmsDir, "priv", "db"])),
    defer file:del_dir_r(ConfDirStr),
    ConfFile = write_config(ConfDirStr),
    Ebins = filelib:wildcard(unicode:characters_to_list(filename:join([EmsDir, "_build", "default", "lib", "*", "ebin"]))),
    PaArgs = lists:append([["-pa", D] || D <- Ebins]),
    Args = ["-sname", "emsbus_vm_test", "-setcookie", "erlangms", "-conf", ConfFile] ++ PaArgs ++
           ["-noinput", "-eval", "application:ensure_all_started(os_mon), ems_bus:start()"],
    Port = open_port({spawn_executable, VmPath},
        [{args, Args}, {cd, EmsDir}, exit_status, stderr_to_stdout, binary, hide]),
    OsPid = case erlang:port_info(Port, os_pid) of {os_pid, P} -> P; _ -> 0 end,
    defer stop_vm(Port, OsPid),

    ok = wait_ready(40),
    check_1_root(),
    check_2_404(),
    check_3_oauth_metadata(),
    check_4_robots(),
    check_5_favicon(),
    check_6_userinfo_401(),
    check_7_options_cors(),
    check_8_concurrent_5(),
    check_9_oauth_authorize(),
    check_10_ldap_bind(),
    io:put_chars("=== Kylix VM Live Test (ems-bus HTTP + OAuth2 + LDAP, 10/10 checks): PASSED ===\n").

-spec check_port_free(inet:port_number()) -> ok.
check_port_free(PortNum) ->
    case gen_tcp:connect({127, 0, 0, 1}, PortNum, [binary, {active, false}], 500) of
        {ok, S} ->
            gen_tcp:close(S),
            throw({fail, "before the start", {free, PortNum}, "another program has the port, and is left alone"});
        {error, _} -> ok
    end.

-spec write_config(charlist()) -> charlist().
write_config(ConfDir) ->
    Clients = filename:join(ConfDir, "clients.json"),
    Users = filename:join(ConfDir, "users.json"),
    Conf = filename:join(ConfDir, "emsbus.conf"),
    ok = file:write_file(Clients,
        "[\{\"id\":1,\"name\":\"kylix_app\",\"description\":\"Kylix Test Client\",\"secret\":\"kylix_secret\",\"redirect_uri\":\"http://127.0.0.1:2301/\",\"active\":true}]\n"),
    ok = file:write_file(Users,
        "[\{\"id\":1,\"name\":\"Kylix Test User\",\"login\":\"kylix_user\",\"password\":\"kylix_pass\",\"passwd_crypto\":\"\",\"active\":true,\"admin\":true,\"type\":1,\"email\":\"kylix@unb.br\",\"type_email\":1}]\n"),
    ok = file:write_file(Conf, iolist_to_binary([
        "{\"enable_services\":[\"ems_ldap_server\"],\"disable_services\":[],",
        "\"client_path_search\":\"", Clients, "\",",
        "\"user_path_search\":\"", Users, "\",",
        "\"tcp_listen_address\":[\"127.0.0.1\"],\"tcp_allowed_address\":[\"*.*.*.*\"],",
        "\"ldap_admin\":\"uid=admin,dc=unb,dc=br\",\"ldap_password_admin\":\"kylix_ldap_pass\",",
        "\"authorization\":\"oauth2\",\"oauth2_with_check_constraint\":false,\"oauth2_refresh_token\":7200,",
        "\"auth_default_scope\":[\"user_fs\"],\"auth_default_scope_ldap\":[\"user_fs\"],",
        "\"auth_password_check_between_scope\":true,\"sufixo_email_institucional\":\"@unb.br\",",
        "\"force_https\":false,\"debug\":false}\n"
    ])),
    Conf.

-spec wait_ready(non_neg_integer()) -> ok.
wait_ready(0) ->
    throw({fail, "start", {listening, ?HTTP_PORT}, "nothing in 20 seconds"});
wait_ready(N) ->
    case httpc:request(get, {~s"http://127.0.0.1:2301/", []}, [{timeout, 1000}, {ssl, [{verify, verify_none}]}], [{body_format, binary}]) of
        {ok, _} -> timer:sleep(500), ok;
        _ -> timer:sleep(500), wait_ready(N - 1)
    end.

-spec http_req(get | post | options, charlist()) -> {pos_integer(), [{charlist(), charlist()}], binary()}.
http_req(Method, Path) ->
    Url = unicode:characters_to_list(["http://127.0.0.1:2301", Path]),
    Req = case Method of
        post -> {Url, [], ~s"application/x-www-form-urlencoded", <<>>};
        _ -> {Url, []}
    end,
    case httpc:request(Method, Req, [{timeout, 5000}, {ssl, [{verify, verify_none}]}], [{body_format, binary}]) of
        {ok, {{_, Code, _}, Headers, Body}} -> {Code, Headers, Body};
        {error, Reason} -> throw({fail, Path, http_ok, {error, Reason}})
    end.

-spec expect_code(charlist(), pos_integer(), pos_integer(), binary()) -> ok.
expect_code(Check, Expected, Got, Body) ->
    case Got =:= Expected of
        true -> ok;
        false -> throw({fail, Check, {http_status, Expected}, {http_status, Got, Body}})
    end.

-spec expect_contains(charlist(), binary(), binary()) -> ok.
expect_contains(Check, Needle, Haystack) ->
    case binary:match(Haystack, Needle) of
        nomatch -> throw({fail, Check, {contains, Needle}, Haystack});
        _ -> ok
    end.

-spec check_1_root() -> ok.
check_1_root() ->
    {Code, _, Body} = http_req(get, "/"),
    expect_code("[1/10] GET /", 200, Code, Body),
    expect_contains("[1/10] GET /", "It works", Body),
    io:format("  [1/10] GET / -> HTTP 200 OK: ~ts~n", [string:trim(Body)]).

-spec check_2_404() -> ok.
check_2_404() ->
    {Code, _, Body} = http_req(get, "/unknown_route"),
    expect_code("[2/10] GET /unknown_route", 404, Code, Body),
    expect_contains("[2/10] GET /unknown_route", "enoent_service_contract", Body),
    io:format("  [2/10] GET /unknown_route -> HTTP 404: ~ts~n", [string:trim(Body)]).

-spec check_3_oauth_metadata() -> ok.
check_3_oauth_metadata() ->
    {Code, _, Body} = http_req(get, "/.well-known/oauth-authorization-server"),
    expect_code("[3/10] OAuth2 metadata", 200, Code, Body),
    expect_contains("[3/10] OAuth2 metadata", "authorization_endpoint", Body),
    io:put_chars("  [3/10] GET /.well-known/oauth-authorization-server -> HTTP 200 OK (OAuth2 metadata)\n").

-spec check_4_robots() -> ok.
check_4_robots() ->
    {Code, _, Body} = http_req(get, "/robots.txt"),
    expect_code("[4/10] GET /robots.txt", 200, Code, Body),
    expect_contains("[4/10] GET /robots.txt", "User-agent", Body),
    io:put_chars("  [4/10] GET /robots.txt -> HTTP 200 OK (static text file)\n").

-spec check_5_favicon() -> ok.
check_5_favicon() ->
    {Code, _, Body} = http_req(get, "/favicon.ico"),
    expect_code("[5/10] GET /favicon.ico", 200, Code, Body),
    Sz = byte_size(Body),
    case Sz =:= 1406 of
        true -> io:format("  [5/10] GET /favicon.ico -> HTTP 200 OK (~bB binary static file)~n", [Sz]);
        false -> throw({fail, "[5/10] GET /favicon.ico", {size, 1406}, {size, Sz}})
    end.

-spec check_6_userinfo_401() -> ok.
check_6_userinfo_401() ->
    {Code, _, Body} = http_req(get, "/userinfo"),
    expect_code("[6/10] GET /userinfo", 401, Code, Body),
    expect_contains("[6/10] GET /userinfo", "invalid_token", Body),
    io:put_chars("  [6/10] GET /userinfo -> HTTP 401 Unauthorized (OAuth2 guard)\n").

-spec check_7_options_cors() -> ok.
check_7_options_cors() ->
    {Code, Headers, Body} = http_req(options, "/"),
    expect_code("[7/10] OPTIONS /", 200, Code, Body),
    HasCors = lists:any(fun({K, _}) -> string:lowercase(K) =:= ~s"access-control-allow-methods" end, Headers),
    case HasCors of
        true -> io:put_chars("  [7/10] OPTIONS / -> HTTP 200 OK (CORS preflight)\n");
        false -> throw({fail, "[7/10] OPTIONS /", {header, "access-control-allow-methods"}, Headers})
    end.

-spec check_8_concurrent_5() -> ok.
check_8_concurrent_5() ->
    Self = self(),
    Pids = [spawn(fun() ->
        Res = try {Code, _, _} = http_req(get, "/"), Code catch _:_ -> err end,
        Self ! {self(), Res}
    end) || _ <- lists:seq(1, 5)],
    Codes = [receive {P, R} -> R after 10000 -> timeout end || P <- Pids],
    OkCount = length([C || C <- Codes, C =:= 200]),
    case OkCount =:= 5 of
        true -> io:put_chars("  [8/10] 5x concurrent GET / -> 5/5 HTTP 200 OK\n");
        false -> throw({fail, "[8/10] concurrent GET /", {ok_count, 5}, {ok_count, OkCount, Codes}})
    end.

-spec check_9_oauth_authorize() -> ok.
check_9_oauth_authorize() ->
    {Code, _, Body} = http_req(post, "/authorize?grant_type=password&username=kylix_user&password=kylix_pass&client_id=1&client_secret=kylix_secret"),
    expect_code("[9/10] POST /authorize", 200, Code, Body),
    expect_contains("[9/10] POST /authorize", "\"access_token\"", Body),
    expect_contains("[9/10] POST /authorize", "\"kylix_user\"", Body),
    io:put_chars("  [9/10] POST /authorize (OAuth2 password grant) -> HTTP 200 OK (access_token minted for kylix_user)\n").

-spec check_10_ldap_bind() -> ok.
check_10_ldap_bind() ->
    R1 = ldap_bind("uid=admin,dc=unb,dc=br", "kylix_ldap_pass"),
    expect_contains("[10/10] LDAP admin bind", <<16#0a, 16#01, 16#00>>, R1),
    R2 = ldap_bind("uid=kylix_user,dc=unb,dc=br", "kylix_pass"),
    expect_contains("[10/10] LDAP user bind", <<16#0a, 16#01, 16#00>>, R2),
    R3 = ldap_bind("uid=admin,dc=unb,dc=br", "wrong_pass"),
    expect_contains("[10/10] LDAP wrong_pass rejected", <<16#0a, 16#01, 16#32>>, R3),
    io:put_chars("  [10/10] LDAPv3 TCP :2389 -> BindResponse admin+user success (0x00) + wrong_pass rejected (0x32)\n").

-spec ldap_bind(binary(), binary()) -> binary().
ldap_bind(Dn, Pw) ->
    BindBody = <<2, 1, 3, 4, (byte_size(Dn)), Dn/binary, 16#80, (byte_size(Pw)), Pw/binary>>,
    BindReq = <<16#60, (byte_size(BindBody)), BindBody/binary>>,
    MsgBody = <<2, 1, 1, BindReq/binary>>,
    Packet = <<16#30, (byte_size(MsgBody)), MsgBody/binary>>,
    case gen_tcp:connect({127, 0, 0, 1}, ?LDAP_PORT, [binary, {active, false}], 5000) of
        {ok, Sock} ->
            defer gen_tcp:close(Sock),
            ok = gen_tcp:send(Sock, Packet),
            case gen_tcp:recv(Sock, 0, 5000) of
                {ok, Resp} -> Resp;
                {error, Why} -> throw({fail, "[10/10] LDAP recv", ldap_response, {error, Why}})
            end;
        {error, Why} ->
            throw({fail, "[10/10] LDAP connect", connected, {error, Why}})
    end.

-spec stop_vm(port(), non_neg_integer()) -> ok.
stop_vm(Port, OsPid) ->
    Gone = monitor(port, Port),
    [kylix_plan:run([kylix_plan:call(kill, [OsPid, 9])]) || OsPid > 0],
    receive {'DOWN', Gone, port, _, _} -> ok; {Port, {exit_status, _}} -> ok after 5000 -> ok end.
