%% kylix_service, in a folder that makes the part of the system, with a systemctl that only writes down what it was asked.
%% On Kylix and on the official Erlang. With the real systemd, see docs/SERVICO.md.
-module(kylix_service_test).
-export([run/0]).

-define(NAME, "kylix-test").

-spec run() -> no_return().
run() ->
    Root = filename:absname(~s"service-root"),
    Failed = [Name || {Name, Test} <- tests(Root), not passes(Name, Test, Root)],
    _ = file:del_dir_r(Root),
    io:format("kylix_service: ~s~n", [Failed =:= [] ? "all passed" : "FAILED"]),
    halt(Failed =:= [] ? 0 : 1).

-spec passes(charlist(), fun(() -> ok | {error, tuple()}), charlist()) -> boolean().
passes(Name, Test, Root) ->
    fresh(Root),
    Result = try Test() catch C:R:St -> {C, R, St} end,
    Result =:= ok orelse io:format("FAILED ~ts~n  ~0tp~n", [Name, Result]),
    Result =:= ok.

-spec tests(charlist()) -> [{charlist(), fun(() -> ok | {error, tuple()})}].
tests(Root) -> [
    {"the unit: arguments in quotes, and nothing that systemd would change", fun unit/0},
    {"a line more in a text is refused, and a bad name", fun refused/0},
    {"only who needs a low port has the capability", fun low_ports/0},
    {"install, change and remove", fun() -> life(Root) end},
    {"what does not stay leaves the one of before, whole", fun() -> comes_back(Root) end},
    {"the arguments, as they were given", fun() -> args(Root) end},
    {"the helper: as root, only with what it asked for", fun() -> helper(Root) end},
    {"the state begins with a copy, stays, and only goes when asked", fun() -> state(Root) end},
    {"what is of another is not touched", fun() -> of_another(Root) end},
    {"one that does not stay is taken away, and says why", fun() -> falls(Root) end},
    {"a file that is not there: nothing is written", fun() -> missing(Root) end},
    {"who is not root is told so", fun() -> not_root(Root) end}
].

-spec unit() -> ok | {missing, binary(), binary()}.
unit() ->
    Text = kylix_service:unit((spec())#{args => ["--dir", "{state}", "a b", "100%", "$HOME", "say \"x\" \\"], env => #{"A" => "1 $2"}, memory => "64M"}),
    ok = has(Text, "ExecStart=/usr/local/bin/tool \"--dir\" \"${STATE_DIRECTORY}\" \"a b\" \"100%%\" \"$$HOME\" \"say \\\"x\\\" \\\\\"\n"),
    ok = has(Text, "Environment=\"A=1 $2\"\n"),
    ok = has(Text, "MemoryMax=64M\n"),
    ok = has(Text, "DynamicUser=yes\n"),
    ok = has(Text, "StateDirectory=kylix-test\n"),
    has(Text, "LoadCredential=secret:/etc/kylix-test/secret\n").

-spec refused() -> ok.
refused() ->
    {bad_text, _} = catch_throw(fun() -> kylix_service:unit((spec())#{args => ["a\nExecStartPre=/bin/x"]}) end),
    {bad_text, _} = catch_throw(fun() -> kylix_service:unit((spec())#{description => "a\nUser=root"}) end),
    [{bad_name, N} = catch_throw(fun() -> kylix_service:unit((spec())#{name := N}) end) || N <- ["", "../a", "A", "a b", "a\n", "-a"]],
    ok.

-spec low_ports() -> ok | {missing, binary(), binary()}.
low_ports() ->
    ok = has(kylix_service:unit((spec())#{low_ports => true}), "AmbientCapabilities=CAP_NET_BIND_SERVICE\n"),
    nomatch = binary:match(kylix_service:unit(spec()), "Ambient"),
    has(kylix_service:unit(spec()), "\nCapabilityBoundingSet=\n").

-spec life(charlist()) -> ok.
life(Root) ->
    System = system(Root),
    {ok, installed} = kylix_service:install(spec(), System),
    ["daemon-reload", "enable kylix-test.service", "restart kylix-test.service"] = asked(3),
    {"the program", 8#755} = file(Root, "/usr/local/bin/tool"),
    {"hidden", 8#600} = file(Root, "/etc/kylix-test/secret"),
    8#700 = mode(join(Root, "/etc/kylix-test")),
    %% Another secret and no other one: what was there before does not stay
    ok = file:write_file("other-secret", "new"),
    {ok, updated} = kylix_service:install((spec())#{credentials := #{"key" => "other-secret"}}, System),
    {ok, [~s"key"]} = file:list_dir(join(Root, "/etc/kylix-test")),
    _ = file:delete("other-secret"),
    %% Two services of one program: it goes with the last one.
    {ok, installed} = kylix_service:install((spec())#{name := "kylix-two"}, System),
    ok = kylix_service:remove(?NAME, #{system => System}),
    [false, false, true] = [filelib:is_file(join(Root, F)) || F <- ["/etc/systemd/system/kylix-test.service", "/etc/kylix-test", "/usr/local/bin/tool"]],
    ok = kylix_service:remove("kylix-two", #{system => System}),
    false = filelib:is_file(join(Root, "/usr/local/bin/tool")),
    {error, not_installed} = kylix_service:remove(?NAME, #{system => System}),
    ok.

-spec comes_back(charlist()) -> ok.
comes_back(Root) ->
    System = system(Root), All = fun() -> [{F, file(Root, F)} || F <- ["/etc/systemd/system/kylix-test.service", "/usr/local/bin/tool", "/etc/kylix-test/secret"]] end,
    {ok, installed} = kylix_service:install(spec(), System),
    Before = All(),
    ok = file:write_file("service-new", "a bad one"),
    {error, {stopped, _}} = kylix_service:install((with_helper())#{args := ["other"], credentials := #{"key" => "service-new"}},
        System#{program := filename:absname(~s"service-new"), systemctl := fun(["show" | _]) -> {0, "NRestarts=1\nActiveState=activating"}; (_) -> {0, ""} end}),
    Before = All(),
    {ok, [~s"secret"]} = file:list_dir(join(Root, "/etc/kylix-test")),
    {ok, [~s"kylix-test.service"]} = file:list_dir(join(Root, "/etc/systemd/system")),
    file:delete("service-new").

-spec args(charlist()) -> ok.
args(Root) ->
    System = system(Root), Args = ["--dir", "{state}", "{credentials}/ca.pem", "a b", "100%", "$HOME", "say \"x\" \\", ""],
    {error, not_installed} = kylix_service:args(?NAME, System),
    [begin {ok, _} = kylix_service:install((spec())#{args := A}, System), {ok, A} = kylix_service:args(?NAME, System) end || A <- [Args, []]],
    ok.

-spec with_helper() -> map().
with_helper() -> (spec())#{helper => #{file => "wish", args => ["help", "{runtime}"], stop => ["help", "clear"], writes => ["/etc"], capabilities => ["CAP_NET_ADMIN"]}}.
-spec helper(charlist()) -> ok.
helper(Root) ->
    System = system(Root), Units = join(Root, "/etc/systemd/system"),
    {ok, installed} = kylix_service:install(with_helper(), System),
    {ok, Main} = file:read_file(join(Units, "/kylix-test.service")), {ok, Path} = file:read_file(join(Units, "/kylix-test-helper.path")), {ok, Helper} = file:read_file(join(Units, "/kylix-test-helper.service")),
    [ok, ok, ok] = [has(Main, P) || P <- ["\nExecStopPost=+/usr/local/bin/tool \"help\" \"clear\"\n", "\nRuntimeDirectory=kylix-test\n", "\nWants=network-online.target kylix-test-helper.path\n"]],
    ok = has(Path, "\nPathChanged=/run/kylix-test/wish\n"),
    [ok, ok, ok, ok] = [has(Helper, P) || P <- ["\nExecStart=/usr/local/bin/tool \"help\" \"/run/kylix-test\"\n", "\nReadWritePaths=/etc\n", "\nCapabilityBoundingSet=CAP_NET_ADMIN\n", "\nProtectSystem=strict\n"]],
    %% Without it, its files go; and with the service too.
    {ok, updated} = kylix_service:install(spec(), System),
    {ok, [~s"kylix-test.service"]} = file:list_dir(Units),
    {ok, updated} = kylix_service:install(with_helper(), System),
    ok = kylix_service:remove(?NAME, #{system => System}),
    {ok, []} = file:list_dir(Units),
    ok.

-spec state(charlist()) -> ok.
state(Root) ->
    System = system(Root), Data = join(Root, "/var/lib/kylix-test/data"),
    ok = filelib:ensure_path("service-from"), ok = file:write_file("service-from/data", "one"),
    {ok, installed} = kylix_service:install((spec())#{state := "service-from"}, System),
    {"one", 8#600} = file(Root, "/var/lib/kylix-test/data"),
    ok = file:write_file(Data, "two"),
    {ok, updated} = kylix_service:install((spec())#{state := "service-from"}, System),
    {ok, "two"} = file:read_file(Data),
    ok = kylix_service:remove(?NAME, #{system => System}),
    {ok, "two"} = file:read_file(Data),
    ok = kylix_service:remove(?NAME, #{system => System, state => true}),
    false = filelib:is_file(Data),
    _ = file:del_dir_r("service-from"),
    ok.

-spec of_another(charlist()) -> ok.
of_another(Root) ->
    System = system(Root), Unit = join(Root, "/etc/systemd/system/kylix-test.service"),
    ok = file:write_file(Unit, "[Service]\n"),
    {error, {not_ours, Unit}} = kylix_service:install(spec(), System),
    {error, {not_ours, Unit}} = kylix_service:remove(?NAME, #{system => System, state => true}),
    {ok, "[Service]\n"} = file:read_file(Unit),
    fresh(Root), ok = filelib:ensure_path(join(Root, "/etc/kylix-test")),
    {error, {not_ours, _}} = kylix_service:install(spec(), System),
    fresh(Root), Its = join(Root, "/usr/lib/systemd/system/kylix-test.service"), ok = filelib:ensure_dir(Its), ok = file:write_file(Its, ""),
    {error, {not_ours, Its}} = kylix_service:install(spec(), System),
    ok.

-spec falls(charlist()) -> ok.
falls(Root) ->
    Bad = (system(Root))#{systemctl := fun(["show" | _]) -> {0, "NRestarts=1\nActiveState=activating"}; (_) -> {0, ""} end},
    {error, {stopped, _}} = kylix_service:install(spec(), Bad),
    [] = [F || F <- ["/etc/systemd/system/kylix-test.service", "/etc/kylix-test", "/usr/local/bin/tool", "/var/lib/kylix-test"], filelib:is_file(join(Root, F))],
    %% One that worked before is not taken away by a bad change.
    {ok, installed} = kylix_service:install(spec(), system(Root)),
    {error, {stopped, _}} = kylix_service:install(spec(), Bad),
    true = filelib:is_file(join(Root, "/etc/systemd/system/kylix-test.service")),
    {error, {systemctl, ["enable" | _], "no"}} = kylix_service:install(spec(), Bad#{systemctl := fun(["enable" | _]) -> {1, "no"}; (_) -> {0, ""} end}),
    ok.

-spec missing(charlist()) -> ok.
missing(Root) ->
    {error, {file, "not-there", enoent}} = kylix_service:install((spec())#{credentials := #{"key" => "not-there"}}, system(Root)),
    false = filelib:is_file(join(Root, "/usr/local/bin/tool")),
    ok.

-spec not_root(charlist()) -> ok.
not_root(Root) ->
    Units = join(Root, "/etc/systemd/system"),
    ok = file:change_mode(Units, 8#500),
    Result = kylix_service:install(spec(), system(Root)),
    ok = file:change_mode(Units, 8#700),
    %% Root may write anyway.
    true = Result =:= {error, not_root} orelse os:cmd(~s"id -u") =:= ~s"0\n",
    ok.

%% ---

-spec spec() -> map().
spec() -> #{name => ?NAME, program => "tool", args => ["serve"], credentials => #{"secret" => "service-root/secret"}, state => true}.

-spec system(charlist()) -> map().
system(Root) ->
    Me = self(),
    #{root => Root, program => join(Root, "/program"), systemctl => fun
        (["show" | _]) -> {0, "NRestarts=0\nActiveState=active"};
        (Args) -> Me ! {asked, iolist_to_binary(lists:join(" ", Args))}, {0, ""}
    end}.

-spec fresh(charlist()) -> ok.
fresh(Root) ->
    _ = file:del_dir_r(Root),
    ok = filelib:ensure_path(join(Root, "/etc/systemd/system")),
    ok = file:write_file(join(Root, "/program"), "the program"),
    ok = file:write_file(join(Root, "/secret"), "hidden").

-spec asked(non_neg_integer()) -> [binary() | none].
asked(N) -> [receive {asked, A} -> A after 0 -> none end || _ <- lists:seq(1, N)].
-spec join(charlist(), binary() | charlist()) -> charlist().
join(A, B) -> unicode:characters_to_list([A, B]).
-spec file(charlist(), binary() | charlist()) -> {binary(), non_neg_integer()}.
file(Root, Name) -> {ok, Text} = file:read_file(join(Root, Name)), {Text, mode(join(Root, Name))}.
-spec mode(charlist()) -> non_neg_integer().
mode(File) -> {ok, Info} = file:read_file_info(File), element(8, Info) band 8#777.
-spec has(binary(), binary()) -> ok | {missing, binary(), binary()}.
has(Text, Part) -> case binary:match(Text, Part) of nomatch -> {missing, Part, Text}; _ -> ok end.
-spec catch_throw(fun(() -> binary())) -> binary() | tuple().
catch_throw(F) -> try F() catch throw:Why -> Why end.
