%% The local accounts (#203): kylix_password, kylix_local_store and kylix_local_auth, with a real SQLite in a folder of the test.
-module(kylix_local_auth_test).
-export([run/0]).

-define(ADMIN, "uma frase longa do admin").
-define(ANA, "uma frase longa da ana é").
-define(NEW, "outra frase longa da ana").
-define(FAST, 2000).

-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    Tests = [
        {"password", fun test_password/0}, {"gate", fun test_gate/0}, {"options", fun test_options/0}, {"configuration", fun test_configuration/0},
        {"bootstrap", fun test_bootstrap/0}, {"login", fun test_login/0}, {"sessions", fun test_sessions/0}, {"session_ends", fun test_session_ends/0},
        {"management", fun test_management/0}, {"last_admin", fun test_last_admin/0}, {"stale_caller", fun test_stale_caller/0},
        {"change_password", fun test_change_password/0}, {"attempts", fun test_attempts/0}, {"concurrency", fun test_concurrency/0},
        {"file", fun test_file/0}, {"file_mode", fun test_file_mode/0}, {"rehash", fun test_rehash/0}, {"no_secrets", fun test_no_secrets/0},
        {"database_gone", fun test_database_gone/0}, {"backup", fun test_backup/0}, {"load", fun test_load/0}
    ],
    Failed = [Name || {Name, Test} <- Tests, passed(Name, Test) =:= false],
    io:format("local-auth: ~p/~p passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(Failed === [] ? 0 : 1).

-spec passed(binary(), fun(() -> ok)) -> boolean().
passed(Name, Test) ->
    Folder = folder(Name),
    try Test() of ok -> true
    catch Class:Reason:Stack ->
        io:format("FAIL ~ts: ~p:~tp~n~tp~n", [Name, Class, Reason, Stack]),
        false
    after file:del_dir_r(Folder)
    end.

-spec folder(binary()) -> binary().
folder(Name) -> filename:join(unicode:characters_to_binary(filename:absname(~s"local_auth")), Name).

-spec path(binary()) -> binary().
path(Name) -> filename:join(folder(Name), "identity.db").

-spec memory() -> kylix_local_auth:accounts().
memory() -> memory(#{}).

-spec memory(#{atom() => pos_integer()}) -> kylix_local_auth:accounts().
memory(More) ->
    {ok, Accounts} = kylix_local_auth:init(maps:merge(#{driver => memory, kdf_iterations => ?FAST}, More)),
    Accounts.

-spec with_admin(kylix_local_auth:accounts()) -> kylix_security:principal().
with_admin(Accounts) ->
    {ok, #{username := "admin", groups := ["admins"], roles := ["admin"]}} = kylix_local_auth:bootstrap_admin(Accounts, "admin", ?ADMIN, "Admin"),
    {ok, Admin} = kylix_local_auth:verify_login(Accounts, "admin", ?ADMIN),
    true = kylix_security:is_verified_principal(Admin),
    Admin.

-spec with_ana(kylix_local_auth:accounts(), kylix_security:principal()) -> binary().
with_ana(Accounts, Admin) ->
    {ok, #{id := Id, kind := user, enabled := true}} = kylix_local_auth:create_user(Accounts, Admin,
        #{username => "Ana", password => ?ANA, display_name => "Ana Souza", groups => ["dev"], roles => ["reader"]}),
    Id.

%% ------------------------------------------------------------------

-spec test_password() -> ok.
test_password() ->
    A = kylix_password:hash(?ANA, ?FAST),
    B = kylix_password:hash(?ANA, ?FAST),
    false = A === B,
    ["pbkdf2-sha256", "2000", Salt, _] = binary:split(A, "$", [global]),
    {ok, <<_:16/binary>>} = kylix_jwt:decode64(Salt),
    true = kylix_password:verify(?ANA, A),
    true = kylix_password:verify(?ANA, B),
    false = kylix_password:verify(?NEW, A),
    false = kylix_password:verify(<<>>, A),
    %% RFC 7914, section 11: PBKDF2-HMAC-SHA256 with 80000 iterations.
    <<Known:32/binary, _/binary>> = binary:decode_hex("4DDCD8F60B98BE21830CEE5EF22701F9641A4418D04C0414AEFF08876B34AB56A1D425A1225833549ADB841B51C9B3176A272BDEBBA1D078478F62B397F33C8D"),
    NaCl = kylix_jwt:encode64("NaCl"),
    true = kylix_password:verify("Password", ~f"pbkdf2-sha256$80000${{NaCl}}${{kylix_jwt:encode64(Known)}}"),
    %% What is not a hash is never the right one, nor asks for work without end.
    [false = kylix_password:verify(?ANA, Bad) || Bad <- ["", "x", ?ANA, "pbkdf2-sha256$0$AAAA$AAAA", "pbkdf2-sha256$99999999999$AAAA$AAAA", "md5$1$AAAA$AAAA",
        "pbkdf2-sha256$2000$AAAA$", "pbkdf2-sha256$2000$AAAA$AAAA"]],
    false = kylix_password:needs_rehash(A, ?FAST),
    true = kylix_password:needs_rehash(A, ?FAST + 1),
    %% Characters, and not bytes.
    true = kylix_password:is_acceptable("éééééééé", 8),
    false = kylix_password:is_acceptable("ééééééé", 8),
    false = kylix_password:is_acceptable(<<255, 254, 253, 252, 251, 250, 249, 248>>, 8),
    false = kylix_password:is_acceptable(binary:copy("a", 1025), 8),
    ok.

%% Two at a time and one waiting: the others are refused, and a process that dies leaves its place.
-spec test_gate() -> ok.
test_gate() ->
    {ok, Gate} = kylix_password:start_link(#{workers => 2, queue => 1}),
    Slow = 400000,
    Self = self(),
    Pids = [spawn(fun() -> Self ! {self(), kylix_password:waste(Gate, ?ANA, Slow)} end) || _ <- lists:seq(1, 8)],
    Answers = [receive {P, R} -> R after 20000 -> late end || P <- Pids],
    true = length([ok || ok <- Answers]) >= 3,
    true = lists:member({error, busy}, Answers),
    [] = [A || A <- Answers, A =/= ok, A =/= {error, busy}],
    Dying = [spawn(fun() -> kylix_password:waste(Gate, ?ANA, 5000000) end) || _ <- lists:seq(1, 3)],
    timer:sleep(50),
    [exit(P, kill) || P <- Dying],
    ok = eventually(fun() -> kylix_password:waste(Gate, ?ANA, ?FAST) === ok end),
    {ok, true} = kylix_password:verify(Gate, ?ANA, kylix_password:hash(?ANA, ?FAST)),
    kylix_password:stop(Gate).

-spec eventually(fun(() -> boolean())) -> ok | error.
eventually(Is) -> eventually(Is, 100).

-spec eventually(fun(() -> boolean()), non_neg_integer()) -> ok | error.
eventually(_, 0) -> error;
eventually(Is, N) ->
    case Is() of
        true -> ok;
        false -> timer:sleep(50), eventually(Is, N - 1)
    end.

-spec test_options() -> ok.
test_options() ->
    Bad = [
        {#{}, {missing_option, "driver"}},
        {#{driver => sqlite}, {missing_option, "path"}},
        {#{driver => sqlite, path => ""}, {invalid_option, "path"}},
        {#{driver => sqlite, path => "a.db?mode=memory"}, {invalid_option, "path"}},
        {#{driver => postgres}, {invalid_option, "driver"}},
        {#{driver => memory, path => "a.db"}, {unused_option, "path"}},
        {#{driver => memory, other => 1}, {unknown_option, "other"}},
        {#{driver => memory, kdf_iterations => 999}, {invalid_option, "kdf_iterations"}},
        %% The weak parameters are only for the accounts of a test.
        {#{driver => sqlite, path => path("options"), kdf_iterations => 599999}, {invalid_option, "kdf_iterations"}},
        {#{driver => memory, password_min => 7}, {invalid_option, "password_min"}},
        {#{driver => memory, absolute_timeout => 0}, {invalid_option, "absolute_timeout"}},
        {#{driver => sqlite, path => "/proc/nothing/identity.db"}, {unavailable, "storage"}}
    ],
    [{error, Why} = kylix_local_auth:init(Options) || {Options, Why} <- Bad],
    {error, enoent} = file:read_file_info(path("options")),
    ok.

%% As application.yaml has it.
-spec test_configuration() -> ok.
test_configuration() ->
    Security = #{
        "authentication" => #{"provider" => "local", "password-min" => 20},
        "identity-management" => #{"provider" => "local"},
        "storage" => #{"driver" => "sqlite", "path" => path("configuration")},
        "authorization" => #{"provider" => "policy"}
    },
    {ok, Provider} = kylix_auth:start(Security),
    {ok, Accounts} = kylix_auth:accounts(Provider),
    {error, invalid_argument} = kylix_local_auth:bootstrap_admin(Accounts, "admin", "nineteen characters", "Admin"),
    {ok, _} = kylix_local_auth:bootstrap_admin(Accounts, "admin", ?ADMIN, "Admin"),
    {ok, #{token := Token}} = kylix_local_auth:login(Accounts, "admin", ?ADMIN, #{}),
    {ok, #{roles := ["admin"]}} = kylix_security:authenticate(Provider, #{kind => session, token => Token}, #{}),
    {error, unsupported_credential} = kylix_security:authenticate(Provider, #{kind => bearer, token => Token}, #{}),
    {error, missing_credentials} = kylix_security:authenticate(Provider, #{kind => none}, #{}),
    ok = kylix_auth:stop(Provider),
    Bad = [
        {maps:remove("storage", Security), {missing_option, "driver"}},
        {Security#{"storage" => "x"}, {invalid_option, "storage"}},
        {Security#{"storage" => #{"driver" => "sqlite", "url" => "x"}}, {unknown_option, "storage.url"}},
        {Security#{"identity-management" => #{"provider" => "scim"}}, {invalid_option, "identity-management"}},
        {Security#{"authorization" => #{"provider" => "none"}}, {invalid_option, "authorization"}},
        {Security#{"others" => 1}, {unknown_option, "others"}},
        {Security#{"authentication" => #{"provider" => "local", "path" => "x"}}, {unknown_option, "path"}},
        {#{}, {missing_option, "authentication.provider"}}
    ],
    [{error, Why} = kylix_auth:start(Section) || {Section, Why} <- Bad],
    ok.

%% Many at the same time make one account, and after it nobody else does.
-spec test_bootstrap() -> ok.
test_bootstrap() ->
    Accounts = memory(),
    {ok, true} = kylix_local_auth:needs_bootstrap(Accounts),
    {error, invalid_credentials} = kylix_local_auth:verify_login(Accounts, "admin", "admin"),
    {error, invalid_argument} = kylix_local_auth:bootstrap_admin(Accounts, "admin", "admin", "Admin"),
    {error, invalid_argument} = kylix_local_auth:bootstrap_admin(Accounts, "", ?ADMIN, "Admin"),
    Self = self(),
    Pids = [spawn(fun() -> Self ! {self(), kylix_local_auth:bootstrap_admin(Accounts, ~f"admin{{N}}", ?ADMIN, "Admin")} end) || N <- lists:seq(1, 10)],
    Answers = [receive {P, R} -> R after 20000 -> late end || P <- Pids],
    [_] = [U || {ok, U} <- Answers],
    9 = length([x || {error, already_exists} <- Answers]),
    {ok, false} = kylix_local_auth:needs_bootstrap(Accounts),
    {ok, #{total := 1}} = kylix_local_auth:list_users(Accounts, #{}),
    kylix_local_auth:close(Accounts).

-spec test_login() -> ok.
test_login() ->
    Accounts = memory(),
    Admin = with_admin(Accounts),
    Id = with_ana(Accounts, Admin),
    {ok, #{token := Token, principal := Ana, expires_at := Expires}} = kylix_local_auth:login(Accounts, "ana", ?ANA, #{remote_addr => "10.0.0.7"}),
    true = Expires > erlang:system_time(second),
    43 = byte_size(Token),
    #{subject := #{issuer := "kylix:local", id := Id}, groups := ["dev"], roles := ["reader"], display_name := "Ana Souza", attributes := #{"username" := "Ana"}} = Ana,
    {ok, Ana2} = kylix_local_auth:verify_session(Accounts, Token),
    true = kylix_security:same_subject(Ana.subject, Ana2.subject),
    %% The same answer, whatever is wrong.
    {error, invalid_credentials} = kylix_local_auth:login(Accounts, "ana", ?NEW, #{}),
    {error, invalid_credentials} = kylix_local_auth:login(Accounts, "nobody", ?ANA, #{}),
    {error, invalid_credentials} = kylix_local_auth:login(Accounts, "' OR 1=1 --", ?ANA, #{}),
    ok = kylix_local_auth:disable_user(Accounts, Admin, "ANA"),
    {error, invalid_credentials} = kylix_local_auth:login(Accounts, "ana", ?ANA, #{}),
    ok = kylix_local_auth:enable_user(Accounts, Admin, "ana"),
    {ok, _} = kylix_local_auth:login(Accounts, "ana", ?ANA, #{}),
    {error, invalid_credentials} = kylix_local_auth:verify_session(Accounts, Token),
    kylix_local_auth:close(Accounts).

-spec test_sessions() -> ok.
test_sessions() ->
    Accounts = memory(),
    Admin = with_admin(Accounts),
    _ = with_ana(Accounts, Admin),
    [{ok, #{token := A}}, {ok, #{token := B}}] = [kylix_local_auth:login(Accounts, "ana", ?ANA, #{}) || _ <- [1, 2]],
    false = A === B,
    %% The rights are the ones of now.
    ok = kylix_local_auth:set_membership(Accounts, Admin, "ana", ["dev", "loja", "dev"]),
    {ok, #{groups := ["dev", "loja"]}} = kylix_local_auth:verify_session(Accounts, A),
    %% One that was changed, and the hash that is in the database, are not tokens.
    <<First, Rest/binary>> = A,
    [{error, invalid_credentials} = kylix_local_auth:verify_session(Accounts, T) ||
        T <- [<<>>, "x", <<(First bxor 1), Rest/binary>>, <<A/binary, "=">>, kylix_jwt:encode64(crypto:hash(sha256, A))]],
    ok = kylix_local_auth:revoke_session(Accounts, A),
    {error, invalid_credentials} = kylix_local_auth:verify_session(Accounts, A),
    {ok, New} = kylix_local_auth:rotate_session(Accounts, B),
    {error, invalid_credentials} = kylix_local_auth:verify_session(Accounts, B),
    {error, invalid_credentials} = kylix_local_auth:rotate_session(Accounts, B),
    {ok, _} = kylix_local_auth:verify_session(Accounts, New),
    ok = kylix_local_auth:revoke_user_sessions(Accounts, Admin, "ana"),
    {error, invalid_credentials} = kylix_local_auth:verify_session(Accounts, New),
    %% Of many, the newest ones stay.
    Many = [begin {ok, #{token := T}} = kylix_local_auth:create_session(Accounts, "ana"), T end || _ <- lists:seq(1, 25)],
    20 = length([T || T <- Many, element(1, kylix_local_auth:verify_session(Accounts, T)) === ok]),
    {ok, _} = kylix_local_auth:verify_session(Accounts, lists:last(Many)),
    {error, not_found} = kylix_local_auth:create_session(Accounts, "nobody"),
    kylix_local_auth:close(Accounts).

%% By the time since the login, and by the time since the last use.
-spec test_session_ends() -> ok.
test_session_ends() ->
    Short = memory(#{absolute_timeout => 2}),
    _ = with_admin(Short),
    {ok, #{token := A}} = kylix_local_auth:login(Short, "admin", ?ADMIN, #{}),
    Idle = memory(#{idle_timeout => 3}),
    _ = with_admin(Idle),
    [{ok, #{token := B}}, {ok, #{token := C}}] = [kylix_local_auth:login(Idle, "admin", ?ADMIN, #{}) || _ <- [1, 2]],
    {ok, _} = kylix_local_auth:verify_session(Short, A),
    Used = [begin timer:sleep(1000), element(1, kylix_local_auth:verify_session(Idle, B)) end || _ <- lists:seq(1, 5)],
    [ok, ok, ok, ok, ok] = Used,
    {error, invalid_credentials} = kylix_local_auth:verify_session(Idle, C),
    {error, invalid_credentials} = kylix_local_auth:verify_session(Short, A),
    {error, invalid_credentials} = kylix_local_auth:rotate_session(Short, A),
    kylix_local_auth:close(Short),
    kylix_local_auth:close(Idle).

-spec test_management() -> ok.
test_management() ->
    Accounts = memory(),
    Admin = with_admin(Accounts),
    Id = with_ana(Accounts, Admin),
    {ok, Ana} = kylix_local_auth:verify_login(Accounts, "ana", ?ANA),
    %% Nobody gives rights to themselves, nor somebody that says to be who is not.
    Forged = maps:remove('__kylix_verified__', Admin),
    [begin
        {error, forbidden} = kylix_local_auth:create_user(Accounts, Who, #{username => "mallory", password => ?NEW}),
        {error, forbidden} = kylix_local_auth:set_membership(Accounts, Who, "ana", ["admins"]),
        {error, forbidden} = kylix_local_auth:set_roles(Accounts, Who, "ana", ["admin"]),
        {error, forbidden} = kylix_local_auth:set_permissions(Accounts, Who, "ana", ["identity:admin"]),
        {error, forbidden} = kylix_local_auth:set_password(Accounts, Who, "admin", ?NEW),
        {error, forbidden} = kylix_local_auth:disable_user(Accounts, Who, "admin"),
        {error, forbidden} = kylix_local_auth:enable_user(Accounts, Who, "admin"),
        {error, forbidden} = kylix_local_auth:revoke_user_sessions(Accounts, Who, "admin"),
        {error, forbidden} = kylix_local_auth:list_audit(Accounts, Who, #{}),
        {error, forbidden} = kylix_local_auth:backup(Accounts, Who, path("management"))
    end || Who <- [Ana, Forged]],
    {ok, #{groups := ["dev"], roles := ["reader"]}} = kylix_local_auth:get_user(Accounts, "ana"),
    %% The same name for a person is the same account: other letters, and the same letter written in two ways.
    {error, already_exists} = kylix_local_auth:create_user(Accounts, Admin, #{username => "ANA", password => ?NEW}),
    {ok, _} = kylix_local_auth:create_user(Accounts, Admin, #{username => "José", password => ?NEW, kind => service}),
    {error, already_exists} = kylix_local_auth:create_user(Accounts, Admin, #{username => <<"jose", 16#301/utf8>>, password => ?NEW}),
    [{error, invalid_argument} = kylix_local_auth:create_user(Accounts, Admin, maps:merge(#{username => "x", password => ?NEW}, Bad)) || Bad <- [
        #{username => ""}, #{username => " x"}, #{username => <<"a", 0, "b">>}, #{username => <<255>>}, #{username => binary:copy("a", 257)},
        #{password => "short"}, #{groups => "dev"}, #{roles => [""]}, #{kind => robot}]],
    {error, invalid_argument} = kylix_local_auth:set_membership(Accounts, Admin, "ana", ["ok", ""]),
    {error, not_found} = kylix_local_auth:set_membership(Accounts, Admin, "nobody", []),
    {error, not_found} = kylix_local_auth:get_user(Accounts, "nobody"),
    ok = kylix_local_auth:set_membership(Accounts, Admin, "ana", ["loja"]),
    ok = kylix_local_auth:set_roles(Accounts, Admin, "ana", []),
    {ok, #{items := [#{name := "admins", members := ["admin"]}, #{name := "loja", members := ["Ana"]}], total := 2}} = kylix_local_auth:list_groups(Accounts, #{}),
    {ok, #{items := [#{username := "Ana"} = Listed], total := 3, has_more := true}} = kylix_local_auth:list_users(Accounts, #{limit => 1, offset => 1}),
    [display_name, enabled, groups, id, kind, roles, username] = lists:sort(maps:keys(Listed)),
    {ok, #{total := 1}} = kylix_local_auth:list_users(Accounts, #{filter => "JOS"}),
    %% Each change has its note, and the ones that were refused do not.
    {ok, Notes} = kylix_local_auth:list_audit(Accounts, Admin, #{}),
    #{id := AdminId} = Admin.subject,
    [{"set-roles", ""}, {"set-groups", "loja"}, {"create", "José"}, {"create", "Ana"}, {"create", "admin"}] = [{N.action, N.detail} || N <- Notes],
    [Id, Id] = [N.target || N <- lists:sublist(Notes, 2)],
    [AdminId, AdminId, AdminId, AdminId, "bootstrap"] = [N.actor || N <- Notes],
    {ok, #{id := AnaId}} = kylix_local_auth:get_user(Accounts, "ana"),
    {ok, #{username := "Ana"}} = kylix_local_auth:get_user_by_id(Accounts, AnaId),
    {error, not_found} = kylix_local_auth:get_user_by_id(Accounts, "ana"),
    ok = kylix_local_auth:set_display_name(Accounts, Admin, "ana", "Ana Lima"),
    {ok, #{display_name := "Ana Lima"}} = kylix_local_auth:get_user(Accounts, "ana"),
    ok = kylix_local_auth:set_display_name(Accounts, Admin, "ana", "Ana Souza"),
    {error, invalid_argument} = kylix_local_auth:set_display_name(Accounts, Admin, "ana", ""),
    ok = kylix_local_auth:rename_user(Accounts, Admin, "ana", "ana.souza"),
    {ok, #{id := AnaId}} = kylix_local_auth:get_user(Accounts, "ana.souza"),
    {error, already_exists} = kylix_local_auth:rename_user(Accounts, Admin, "ana.souza", "ADMIN"),
    {error, not_found} = kylix_local_auth:rename_user(Accounts, Admin, "ana", "x"),
    %% One that another one checks has the same limits.
    Here = #{remote_addr => "203.0.113.77"},
    {ok, yes} = kylix_local_auth:limited(Accounts, "of-there", Here, () -> {ok, yes}),
    [{error, unavailable} = kylix_local_auth:limited(Accounts, "of-there", Here, () -> {error, unavailable}) || _ <- lists:seq(1, 30)],
    [{error, invalid_credentials} = kylix_local_auth:limited(Accounts, "of-there", Here, () -> {error, invalid_credentials}) || _ <- lists:seq(1, 30)],
    {error, invalid_credentials} = kylix_local_auth:limited(Accounts, "of-there", Here, () -> error(it_is_not_asked)),
    kylix_local_auth:close(Accounts).

%% Without anybody to manage them, the accounts would be lost.
-spec test_last_admin() -> ok.
test_last_admin() ->
    Accounts = memory(),
    Admin = with_admin(Accounts),
    _ = with_ana(Accounts, Admin),
    {ok, #{token := Token}} = kylix_local_auth:login(Accounts, "admin", ?ADMIN, #{}),
    {error, conflict} = kylix_local_auth:disable_user(Accounts, Admin, "admin"),
    %% It was undone: the account and its session are as before.
    {ok, #{enabled := true}} = kylix_local_auth:get_user(Accounts, "admin"),
    {ok, _} = kylix_local_auth:verify_session(Accounts, Token),
    ok = kylix_local_auth:set_roles(Accounts, Admin, "admin", []),
    {error, conflict} = kylix_local_auth:set_permissions(Accounts, Admin, "admin", []),
    ok = kylix_local_auth:set_roles(Accounts, Admin, "ana", ["admin"]),
    ok = kylix_local_auth:set_permissions(Accounts, Admin, "admin", []),
    kylix_local_auth:close(Accounts).

%% A principal of before does not manage anything after it lost the right. One of another issuer has what that issuer says.
-spec test_stale_caller() -> ok.
test_stale_caller() ->
    Accounts = memory(),
    Admin = with_admin(Accounts),
    _ = with_ana(Accounts, Admin),
    ok = kylix_local_auth:set_roles(Accounts, Admin, "ana", ["admin"]),
    {ok, Ana} = kylix_local_auth:verify_login(Accounts, "ana", ?ANA),
    ok = kylix_local_auth:disable_user(Accounts, Ana, "admin"),
    {error, forbidden} = kylix_local_auth:enable_user(Accounts, Admin, "admin"),
    {ok, Outside} = kylix_security:principal_from_claims(#{subject => kylix_security:subject("https://sso.example.com", "42"), kind => user, groups => [],
        roles => ["admin"], permissions => []}, #{provider => oauth2, source => "https://sso.example.com"}),
    ok = kylix_local_auth:enable_user(Accounts, Outside, "admin"),
    {ok, [#{actor := "https://sso.example.com#42", action := "enable"} | _]} = kylix_local_auth:list_audit(Accounts, Ana, #{}),
    kylix_local_auth:close(Accounts).

-spec test_change_password() -> ok.
test_change_password() ->
    Accounts = memory(),
    Admin = with_admin(Accounts),
    _ = with_ana(Accounts, Admin),
    {ok, #{token := Token}} = kylix_local_auth:login(Accounts, "ana", ?ANA, #{}),
    {error, invalid_credentials} = kylix_local_auth:change_password(Accounts, "ana", ?NEW, ?NEW),
    {error, invalid_argument} = kylix_local_auth:change_password(Accounts, "ana", ?ANA, "short"),
    {ok, _} = kylix_local_auth:verify_session(Accounts, Token),
    ok = kylix_local_auth:change_password(Accounts, "ana", ?ANA, ?NEW),
    {error, invalid_credentials} = kylix_local_auth:verify_session(Accounts, Token),
    {error, invalid_credentials} = kylix_local_auth:verify_login(Accounts, "ana", ?ANA),
    {ok, #{token := Token2}} = kylix_local_auth:login(Accounts, "ana", ?NEW, #{}),
    ok = kylix_local_auth:set_password(Accounts, Admin, "ana", ?ANA),
    {error, invalid_credentials} = kylix_local_auth:verify_session(Accounts, Token2),
    {ok, _} = kylix_local_auth:verify_login(Accounts, "ana", ?ANA),
    kylix_local_auth:close(Accounts).

-spec test_attempts() -> ok.
test_attempts() ->
    Accounts = memory(),
    Admin = with_admin(Accounts),
    _ = with_ana(Accounts, Admin),
    Try = fun(Name, Password, Origin) -> element(1, kylix_local_auth:verify_login(Accounts, Name, Password, #{remote_addr => Origin})) end,
    %% All at the same time: five are looked at, and the right password after them is not.
    Self = self(),
    Pids = [spawn(fun() -> Self ! {self(), Try("ana", ~f"wrong password {{N}}", "10.0.0.1")} end) || N <- lists:seq(1, 30)],
    [error = receive {P, R} -> R after 20000 -> late end || P <- Pids],
    error = Try("ana", ?ANA, "10.0.0.1"),
    error = Try("ANA", ?ANA, "10.0.0.1"),
    %% The owner is somewhere else, and comes in.
    ok = Try("ana", ?ANA, "10.0.0.2"),
    %% One address that tries many names.
    [error = Try(~f"name{{N}}", "a wrong password", "10.0.0.3") || N <- lists:seq(1, 50)],
    error = Try("ana", ?ANA, "10.0.0.3"),
    ok = Try("ana", ?ANA, "10.0.0.2"),
    kylix_local_auth:close(Accounts).

-spec test_concurrency() -> ok.
test_concurrency() ->
    Accounts = memory(#{kdf_queue => 200}),
    Admin = with_admin(Accounts),
    Self = self(),
    Work = [fun() -> kylix_local_auth:create_user(Accounts, Admin, #{username => "same", password => ?NEW}) end || _ <- lists:seq(1, 10)]
        ++ [fun() -> kylix_local_auth:create_user(Accounts, Admin, #{username => ~f"user{{N}}", password => ?NEW, groups => ["all"]}) end || N <- lists:seq(1, 20)]
        ++ [fun() -> kylix_local_auth:set_membership(Accounts, Admin, "admin", ["g1", "g2", "g3"]) end || _ <- lists:seq(1, 10)],
    Pids = [spawn(fun() -> Self ! {self(), W()} end) || W <- Work],
    Answers = [receive {P, R} -> R after 30000 -> late end || P <- Pids],
    21 = length([U || {ok, U} <- Answers]),
    9 = length([x || {error, already_exists} <- Answers]),
    10 = length([x || ok <- Answers]),
    {ok, #{groups := ["g1", "g2", "g3"]}} = kylix_local_auth:get_user(Accounts, "admin"),
    {ok, #{items := [#{name := "all", members := All} | _]}} = kylix_local_auth:list_groups(Accounts, #{}),
    20 = length(All),
    kylix_local_auth:close(Accounts).

%% The accounts and the sessions are there after the program starts again, and in another one that opens the same file.
-spec test_file() -> ok.
test_file() ->
    Options = #{driver => sqlite, path => path("file")},
    {ok, A} = kylix_local_auth:init(Options),
    Admin = with_admin(A),
    Id = with_ana(A, Admin),
    {ok, #{token := Token}} = kylix_local_auth:login(A, "ana", ?ANA, #{}),
    {ok, #{token := Ended}} = kylix_local_auth:login(A, "ana", ?ANA, #{}),
    ok = kylix_local_auth:revoke_session(A, Ended),
    ok = kylix_local_auth:close(A),
    {ok, B} = kylix_local_auth:init(Options),
    {ok, #{subject := #{id := Id}}} = kylix_local_auth:verify_session(B, Token),
    {error, invalid_credentials} = kylix_local_auth:verify_session(B, Ended),
    {error, already_exists} = kylix_local_auth:bootstrap_admin(B, "other", ?ADMIN, "Other"),
    {ok, _} = kylix_local_auth:verify_login(B, "ana", ?ANA),
    {ok, C} = kylix_local_auth:init(Options),
    ok = kylix_local_auth:disable_user(C, Admin, "ana"),
    {error, invalid_credentials} = kylix_local_auth:verify_session(B, Token),
    ok = kylix_local_auth:close(C),
    ok = kylix_local_auth:close(B).

-spec mode(binary()) -> non_neg_integer().
mode(Path) ->
    {ok, Info} = file:read_file_info(Path),
    element(8, Info) band 8#777.

-spec test_file_mode() -> ok.
test_file_mode() ->
    Path = path("file_mode"),
    Options = #{driver => sqlite, path => Path},
    {ok, A} = kylix_local_auth:init(Options),
    8#700 = mode(folder("file_mode")),
    [8#600 = mode(P) || P <- [Path, <<Path/binary, "-wal">>, <<Path/binary, "-shm">>]],
    ok = kylix_local_auth:close(A),
    ok = file:change_mode(Path, 8#644),
    {error, {insecure_file, "storage"}} = kylix_local_auth:init(Options),
    8#644 = mode(Path),
    %% What is not a database of accounts is left as it is.
    ok = file:write_file(Path, "not a database, but something of somebody"),
    ok = file:change_mode(Path, 8#600),
    {error, {_, "storage"}} = kylix_local_auth:init(Options),
    {ok, "not a database, but something of somebody"} = file:read_file(Path),
    ok.

%% A hash with fewer iterations is made again in the login, and the password is the same.
-spec test_rehash() -> ok.
test_rehash() ->
    Accounts = memory(#{kdf_iterations => ?FAST}),
    Admin = with_admin(Accounts),
    _ = with_ana(Accounts, Admin),
    #{settings := Settings, store := Store} = Accounts,
    Newer = Accounts#{settings := Settings#{kdf_iterations := 3 * ?FAST}},
    Kept = fun() -> {ok, {ok, #{password_hash := H}}} = kylix_local_store:read(Store, Conn -> kylix_local_store:find(Conn, "ana")), H end,
    <<"pbkdf2-sha256$2000$", _/binary>> = Kept(),
    {error, invalid_credentials} = kylix_local_auth:verify_login(Newer, "ana", ?NEW),
    <<"pbkdf2-sha256$2000$", _/binary>> = Kept(),
    {ok, #{token := Token}} = kylix_local_auth:login(Newer, "ana", ?ANA, #{}),
    <<"pbkdf2-sha256$6000$", _/binary>> = Upgraded = Kept(),
    {ok, _} = kylix_local_auth:verify_session(Newer, Token),
    {ok, _} = kylix_local_auth:verify_login(Newer, "ana", ?ANA),
    Upgraded = Kept(),
    kylix_local_auth:close(Accounts).

%% Neither the passwords nor the tokens are in the files, nor in what the lists give.
-spec test_no_secrets() -> ok.
test_no_secrets() ->
    {ok, A} = kylix_local_auth:init(#{driver => sqlite, path => path("no_secrets")}),
    Admin = with_admin(A),
    _ = with_ana(A, Admin),
    {ok, #{token := Token}} = kylix_local_auth:login(A, "ana", ?ANA, #{}),
    ok = kylix_local_auth:change_password(A, "ana", ?ANA, ?NEW),
    Said = iolist_to_binary(io_lib:format("~tp ~tp ~tp", [kylix_local_auth:list_users(A, #{}), kylix_local_auth:list_audit(A, Admin, #{}), Admin])),
    nomatch = binary:match(Said, "pbkdf2"),
    ok = kylix_local_auth:close(A),
    {ok, Files} = file:list_dir(folder("no_secrets")),
    Text = iolist_to_binary([element(2, {ok, _} = file:read_file(filename:join(folder("no_secrets"), F))) || F <- Files]),
    {_, _} = binary:match(Text, "pbkdf2-sha256$600000$"),
    nomatch = binary:match(<<Text/binary, Said/binary>>, [?ADMIN, ?ANA, ?NEW, Token]),
    ok.

%% The program of the database dies. A file is opened again; what was in memory is not there any more, and nobody comes in.
-spec test_database_gone() -> ok.
test_database_gone() ->
    {ok, A} = kylix_local_auth:init(#{driver => sqlite, path => path("database_gone")}),
    _ = with_admin(A),
    {ok, #{token := Token}} = kylix_local_auth:login(A, "admin", ?ADMIN, #{}),
    ok = end_helper(A),
    {error, unavailable} = kylix_local_auth:verify_session(A, Token),
    {ok, _} = kylix_local_auth:verify_session(A, Token),
    ok = kylix_local_auth:close(A),
    M = memory(),
    _ = with_admin(M),
    {ok, #{token := Lost}} = kylix_local_auth:login(M, "admin", ?ADMIN, #{}),
    ok = end_helper(M),
    [{error, unavailable} = kylix_local_auth:verify_session(M, Lost) || _ <- [1, 2]],
    {error, unavailable} = kylix_local_auth:login(M, "admin", ?ADMIN, #{}),
    {error, unavailable} = kylix_local_auth:bootstrap_admin(M, "admin", ?ADMIN, "Admin"),
    kylix_local_auth:close(M).

-spec end_helper(kylix_local_auth:accounts()) -> ok.
end_helper(#{store := Store}) ->
    #{conn := #{state := #{worker := Worker}}} = sys:get_state(Store),
    Ref = monitor(process, Worker),
    exit(Worker, kill),
    receive {'DOWN', Ref, process, _, _} -> ok end.

-spec test_backup() -> ok.
test_backup() ->
    {ok, A} = kylix_local_auth:init(#{driver => sqlite, path => path("backup")}),
    Admin = with_admin(A),
    Copy = filename:join(folder("backup"), "copy.db"),
    ok = kylix_local_auth:backup(A, Admin, Copy),
    8#600 = mode(Copy),
    {error, already_exists} = kylix_local_auth:backup(A, Admin, Copy),
    _ = with_ana(A, Admin),
    ok = kylix_local_auth:close(A),
    {ok, B} = kylix_local_auth:init(#{driver => sqlite, path => Copy}),
    {ok, _} = kylix_local_auth:verify_login(B, "admin", ?ADMIN),
    {error, not_found} = kylix_local_auth:get_user(B, "ana"),
    {ok, Files} = file:list_dir(folder("backup")),
    [] = [F || F <- Files, lists:suffix(~s".making", F)],
    kylix_local_auth:close(B).

%% With the parameters of production and more logins than the workers do, who has a session does not wait for them.
-spec test_load() -> ok.
test_load() ->
    {ok, A} = kylix_local_auth:init(#{driver => sqlite, path => path("load"), kdf_workers => 2, kdf_queue => 8}),
    _ = with_admin(A),
    {ok, #{token := Token}} = kylix_local_auth:login(A, "admin", ?ADMIN, #{}),
    Self = self(),
    One = took(fun() -> {ok, _} = kylix_local_auth:verify_login(A, "admin", ?ADMIN) end),
    Pids = [spawn(fun() -> Self ! {self(), kylix_local_auth:verify_login(A, ~f"user{{N}}", ?ANA, #{})} end) || N <- lists:seq(1, 40)],
    Times = lists:sort([took(fun() -> {ok, _} = kylix_local_auth:verify_session(A, Token) end) || _ <- lists:seq(1, 100)]),
    Answers = [receive {P, R} -> R after 30000 -> late end || P <- Pids],
    Checked = length([x || {error, invalid_credentials} <- Answers]),
    Refused = length([x || {error, unavailable} <- Answers]),
    40 = Checked + Refused,
    true = Checked >= 10 andalso Refused > 0,
    Middle = lists:nth(50, Times),
    io:format("load: a login in ~.1f ms; with 40 at once, ~p checked and ~p refused, a session in ~.2f ms (middle) and ~.2f ms (99%)~n",
        [One, Checked, Refused, Middle, lists:nth(99, Times)]),
    true = Middle < One,
    kylix_local_auth:close(A).

-spec took(fun(() -> _)) -> float().
took(Work) ->
    {Us, _} = timer:tc(Work),
    Us / 1000.
