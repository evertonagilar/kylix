%% A program that installs itself as a service of systemd, and that takes itself away:
%%
%%     {ok, _} = kylix_service:install(#{name => ~"site", program => ~"site", args => [~"--port", ~"8080"], state => true}),
%%     ok = kylix_service:remove(~"site").
%%
%% The service never runs as root: systemd makes a user for it, that only exists while it runs (DynamicUser), and it only
%% writes in its own folder, /var/lib/NAME. What it reads and is a secret stays with root, in /etc/NAME, and is given to it
%% by systemd (LoadCredential). unit/1 says what would be written, and touches nothing.
%%
%% What only root may do has a helper: another start of the same program, short, as root and with only what it asked for. It
%% runs each time that the service writes a file, and once more when the service ends.
-module(kylix_service).
-export([unit/1, install/1, install/2, args/1, args/2, remove/1, remove/2, status/1, log/2, is_name/1, home/0]).
-export([system/0]).
-export_type([spec/0, system/0, problem/0]).

%% In the first line of what is ours. A unit without it is of another, and is not touched.
-define(MARK, "# Made by kylix_service").
-define(BIN, "/usr/local/bin").
-define(UNITS, "/etc/systemd/system").

-type spec() :: #{
    name := binary(),                       %% of the service: a-z, 0-9 and -
    program := binary(),                    %% the name of the executable in /usr/local/bin. It is this one, copied
    args => [binary()],                     %% {state}, {credentials} and {runtime} are the folders of the service
    description => binary(),
    credentials => #{binary() => file:name_all()},  %% name => the file to copy. Only root reads the copy
    state => boolean() | file:name_all(),   %% a folder that stays, and what it begins with
    helper => helper(),
    env => #{binary() => binary()},
    memory => binary(),                     %% the most that it may use: ~"64M"
    low_ports => boolean()                  %% may listen in ports below 1024
}.
%% file: in {runtime}, that everybody may read. What the service writes there may be anything, if it falls in bad hands.
-type helper() :: #{file := binary(), args := [binary()], stop := [binary()], writes => [binary()], capabilities => [binary()]}.
%% Where things are. The tests use another root and another systemctl.
-type system() :: #{root := unicode:chardata(), systemctl := ([unicode:chardata]) -> {integer, binary}, program := unicode:chardata()}.
-type problem() :: not_root | no_systemd | {not_ours, charlist()} | {bad_name, binary()} | {bad_text, binary()}
    | {file, file:name_all(), file:posix() | badarg | terminated} | {systemctl, [unicode:chardata()], binary()} | {stopped, binary()} | not_installed.

-spec system() -> system().
system() ->
    Self = case file:read_link("/proc/self/exe") of {ok, Path} -> Path; {error, _} -> "" end,
    #{root => "", systemctl => fun(Args) -> execute("systemctl", Args) end, program => Self}.

%% --- What is written ---

-spec unit(spec()) -> binary().
unit(#{name := Name, program := Program} = Spec) ->
    is_name(Name) orelse throw({bad_name, Name}),
    is_name(Program) orelse throw({bad_name, Program}),
    Helper = is_map_key(helper, Spec) ? [$\s, Name, "-helper.path"] : "",
    iolist_to_binary([
        ?MARK, ~f". {{Program}} takes it away with its own command.\n",
        "[Unit]\n",
        ~f"Description={{line(Spec?.description ?? Name)}}\n",
        "After=network-online.target", Helper, "\nWants=network-online.target", Helper, $\n,
        "\n[Service]\nType=exec\n",
        "ExecStart=", command(Program, Spec?.args ?? []), $\n,
        "Restart=on-failure\nRestartSec=2\n",
        [~f"Environment=\"{{K}}={{quoted(V)}}\"\n" || {K, V} <- lists:sort(maps:to_list(Spec?.env ?? #{}))],
        [~f"MemoryMax={{line(M)}}\n" || #{memory := M} <- [Spec]],
        "\n# A user that only exists while the service runs\nDynamicUser=yes\n",
        [~f"StateDirectory={{Name}}\nStateDirectoryMode=0700\n" || has_state(Spec)],
        [~f"LoadCredential={{C}}:/etc/{{Name}}/{{C}}\n" || C <- credentials(Spec)],
        [[~f"RuntimeDirectory={{Name}}\nRuntimeDirectoryMode=0755\n", "# As root, after the end\nExecStopPost=+", command(Program, Stop), $\n] || #{helper := #{stop := Stop}} <- [Spec]],
        limits(Spec?.low_ports ?? false),
        "\n[Install]\nWantedBy=multi-user.target\n"
    ]).

-spec command(binary(), [binary()]) -> iodata().
command(Program, Args) -> [?BIN, $/, Program, [[$\s, argument(A)] || A <- Args]].

%% The two of the helper: one waits for the file, and the other one runs.
-spec helpers(spec()) -> [{binary(), binary()}].
helpers(#{name := Name, program := Program, helper := #{file := File, args := Args} = Helper}) -> [
    {<<Name/binary, "-helper.path">>, iolist_to_binary([?MARK, ~f"\n[Unit]\nDescription=The file of {{Name}} that its helper reads\nPartOf={{Name}}.service\n\n[Path]\nPathChanged=/run/{{Name}}/{{File}}\n"])},
    {<<Name/binary, "-helper.service">>, iolist_to_binary([?MARK, ~f"\n[Unit]\nDescription=What {{Name}} needs of root\nStartLimitIntervalSec=0\n\n[Service]\nType=oneshot\n",
        "ExecStart=", binary:replace(iolist_to_binary(command(Program, Args)), "${RUNTIME_DIRECTORY}", ~f"/run/{{Name}}", [global]), $\n,
        "ProtectSystem=strict\n", [~f"ReadWritePaths={{line(W)}}\n" || W <- Helper?.writes ?? []],
        "CapabilityBoundingSet=", lists:join($\s, Helper?.capabilities ?? []), $\n,
        "NoNewPrivileges=yes\nProtectHome=yes\nPrivateTmp=yes\nPrivateDevices=yes\nProtectKernelTunables=yes\nProtectControlGroups=yes\n",
        "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX AF_NETLINK\nRestrictNamespaces=yes\nRestrictSUIDSGID=yes\nLockPersonality=yes\nMemoryMax=64M\n"])}];
helpers(_) -> [].

%% MemoryDenyWriteExecute is not here: Kylix makes machine code while it runs.
-spec limits(boolean()) -> [binary()].
limits(LowPorts) -> [
    "\n# What it may not do\n",
    "NoNewPrivileges=yes\nProtectSystem=strict\nProtectHome=yes\nPrivateTmp=yes\nPrivateDevices=yes\n",
    "ProtectKernelTunables=yes\nProtectKernelModules=yes\nProtectControlGroups=yes\n",
    "RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX\nRestrictNamespaces=yes\nRestrictSUIDSGID=yes\nLockPersonality=yes\n",
    LowPorts ? "CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n" : "CapabilityBoundingSet=\n"
].

%% In quotes, and with nothing that systemd would change
-spec argument(binary()) -> iodata().
argument(Arg) ->
    Text = binary:replace(quoted(Arg), "$", "$$", [global]),
    [$", lists:foldl(fun({Ours, Its}, T) -> binary:replace(T, Ours, Its, [global]) end, Text, folders()), $"].

-spec folders() -> [{binary(), binary()}].
folders() -> [{"{state}", "${STATE_DIRECTORY}"}, {"{credentials}", "${CREDENTIALS_DIRECTORY}"}, {"{runtime}", "${RUNTIME_DIRECTORY}"}].

-spec quoted(binary()) -> binary().
quoted(Text) ->
    Escapes = [{"\\", "\\\\"}, {"\"", "\\\""}, {"%", "%%"}],
    lists:foldl(fun({From, To}, T) -> binary:replace(T, From, To, [global]) end, line(Text), Escapes).

-spec line(binary()) -> binary().
line(Text) -> case binary:match(Text, ["\n", "\r", <<0>>]) of nomatch -> Text; _ -> throw({bad_text, Text}) end.

-spec is_name(binary()) -> boolean().
is_name(Name) -> re:run(Name, "^[a-z][a-z0-9-]{0,62}$", [{capture, none}, dollar_endonly]) === match.

-spec credentials(spec()) -> [binary()].
credentials(Spec) -> lists:sort(maps:keys(Spec?.credentials ?? #{})).

-spec has_state(spec()) -> boolean().
has_state(Spec) -> (Spec?.state ?? false) !== false.

%% --- Install and remove ---

%% One that is already there is changed and begins again, and what it had in its folder stays.
%% If it does not stay on its feet, what there was before comes back: the service of before, with its program, or nothing.
-spec install(spec()) -> {ok, installed | updated} | {error, problem()}.
install(Spec) -> install(Spec, system()).

-spec install(spec(), system()) -> {ok, installed | updated} | {error, problem()}.
install(#{name := Name, program := Program} = Spec, System) ->
    try
        Unit = unit(Spec),
        is_ready(System),
        Before = owner(Name, System),
        %% All is read before anything is written.
        Secrets = [{C, read(File)} || C := File <- Spec?.credentials ?? #{}],
        Folder = path(System, ["/etc/", Name]),
        Before === none andalso filelib:is_dir(Folder) andalso throw({not_ours, Folder}),
        HadState = filelib:is_dir(path(System, ["/var/lib/", Name])),
        Units = [{unit_file(Name, System), Unit} | [{path(System, [?UNITS, "/", N]), Text} || {N, Text} <- helpers(Spec)]],
        Old = Before === ours ? saved([path(System, [?BIN, "/", Program]), unit_file(Name, System) | helper_files(Name, System)] ++ in_folder(Folder)) : [],
        copy_program(Program, System),
        _ = file:del_dir_r(Folder),
        Secrets === [] orelse begin make_folder(Folder), [write(filename:join(Folder, C), Data, 8#600) || {C, Data} <- Secrets] end,
        begin_state(Name, Spec?.state ?? false, System),
        [delete(F) || F <- helper_files(Name, System), not lists:keymember(F, 1, Units)],
        [write(F, Text, 8#644) || {F, Text} <- Units],
        try begins(Name, System)
        catch throw:Why ->
            Before === none ? remove(Name, #{state => not HadState, system => System}) : comes_back(Name, Folder, Units, Old, System),
            throw(Why)
        end,
        {ok, Before === none ? installed : updated}
    catch throw:Problem -> {error, Problem}
    end.

-spec helper_files(binary(), system()) -> [charlist()].
helper_files(Name, System) -> [path(System, [?UNITS, "/", Name, End]) || End <- ["-helper.path", "-helper.service"]].

-spec in_folder(charlist()) -> [charlist()].
in_folder(Folder) -> case file:list_dir(Folder) of {ok, Files} -> [filename:join(Folder, F) || F <- Files]; {error, _} -> [] end.

-spec saved([charlist()]) -> [{charlist(), binary(), non_neg_integer()}].
saved(Files) -> [{F, Data, element(8, Info) band 8#777} || F <- Files, {ok, Data} <- [file:read_file(F)], {ok, Info} <- [file:read_file_info(F)]].

-spec comes_back(binary(), charlist(), [{charlist(), binary()}], [{charlist(), binary(), non_neg_integer()}], system()) -> {integer(), binary()}.
comes_back(Name, Folder, Units, Old, System) ->
    _ = file:del_dir_r(Folder),
    [delete(F) || {F, _} <- Units, not lists:keymember(F, 1, Old)],
    [make_folder(Folder) || lists:any(fun({F, _, _}) -> filename:dirname(F) === Folder end, Old)],
    [write(F, Data, Mode) || {F, Data, Mode} <- Old],
    _ = run(System, ["daemon-reload"]), run(System, ["restart", service(Name)]).

%% The arguments with which it was installed, as they were in the spec. To install it again with something more.
-spec args(binary()) -> {ok, [binary()]} | {error, problem()}.
args(Name) -> args(Name, system()).

-spec args(binary(), system()) -> {ok, [binary()]} | {error, problem()}.
args(Name, System) ->
    try
        is_name(Name) orelse throw({bad_name, Name}),
        owner(Name, System) === ours orelse throw(not_installed),
        {match, [Line]} = re:run(read(unit_file(Name, System)), ["^ExecStart=", ?BIN, "/[a-z0-9-]+(.*)$"], [multiline, {capture, [1], binary}]),
        {ok, given(Line)}
    catch throw:Problem -> {error, Problem}
    end.

-spec given(binary()) -> [binary()].
given("") -> [];
given(<<" \"", T/binary>>) -> {Arg, Rest} = given(T, ""), [Arg | given(Rest)].

-spec given(binary(), binary()) -> {binary(), binary()}.
given(<<$", T/binary>>, Arg) -> {lists:foldl(fun({Ours, Its}, A) -> binary:replace(A, Its, Ours, [global]) end, Arg, folders()), T};
given(<<$\\, C, T/binary>>, Arg) -> given(T, <<Arg/binary, C>>);
given(<<"%%", T/binary>>, Arg) -> given(T, <<Arg/binary, $%>>);
given(<<"$$", T/binary>>, Arg) -> given(T, <<Arg/binary, $$>>);
given(<<C, T/binary>>, Arg) -> given(T, <<Arg/binary, C>>).

-spec remove(binary()) -> ok | {error, problem() | not_installed}.
remove(Name) -> remove(Name, #{}).

%% What it had in /var/lib/NAME only goes with state => true.
-spec remove(binary(), #{state => boolean(), system => system()}) -> ok | {error, problem() | not_installed}.
remove(Name, Options) ->
    System = Options?.system ?? system(),
    try
        is_name(Name) orelse throw({bad_name, Name}),
        is_ready(System),
        Owner = owner(Name, System),
        Owner === ours andalso begin
            {ok, Unit} = file:read_file(unit_file(Name, System)),
            systemctl(System, ["disable", "--now", service(Name)]),
            Helpers = helper_files(Name, System),
            [run(System, ["stop", filename:basename(F)]) || F <- Helpers, filelib:is_regular(F)],
            [delete(F) || F <- [unit_file(Name, System) | Helpers]],
            _ = file:del_dir_r(path(System, ["/etc/", Name])),
            systemctl(System, ["daemon-reload"]),
            _ = run(System, ["reset-failed", service(Name)]),
            [remove_program(Program, System) || {match, [Program]} <- [re:run(Unit, ["^ExecStart=", ?BIN, "/([a-z0-9-]+)"], [multiline, {capture, [1], list}])]]
        end,
        HadState = (Options?.state ?? false) andalso remove_state(Name, System),
        Owner === ours orelse HadState ? ok : {error, not_installed}
    catch throw:Problem -> {error, Problem}
    end.

%% active, failed, inactive..., as systemd says
-spec status(binary()) -> not_installed | binary().
status(Name) ->
    System = system(),
    case owner(Name, System) of
        none -> not_installed;
        ours -> element(2, run(System, ["is-active", service(Name)]))
    end.

%% The last lines that it wrote
-spec log(binary(), pos_integer()) -> binary().
log(Name, Lines) -> element(2, execute("journalctl", ["-u", service(Name), "-n", integer_to_list(Lines), "--no-pager", "-o", "cat"])).

%% The folder of the person, also when the command came by sudo, where HOME is the one of root.
-spec home() -> charlist().
home() ->
    case {os:getenv(~s"SUDO_USER"), os:getenv(~s"HOME", ~s"/")} of
        {false, Home} -> Home;
        {User, Home} ->
            case execute("getent", ["passwd", "--", User]) of
                {0, Line} -> [_, _, _, _, _, Its | _] = binary:split(Line, ":", [global]), unicode:characters_to_list(Its);
                _ -> Home
            end
    end.

%% --- Files ---

-spec path(system(), [unicode:chardata()]) -> charlist().
path(#{root := Root}, Rest) -> unicode:characters_to_list([Root | Rest]).

-spec service(binary()) -> charlist().
service(Name) -> unicode:characters_to_list([Name, ".service"]).

-spec unit_file(binary(), system()) -> charlist().
unit_file(Name, System) -> path(System, [?UNITS, "/", service(Name)]).

-spec owner(binary(), system()) -> ours | none.
owner(Name, System) ->
    File = unit_file(Name, System), Size = byte_size(?MARK),
    case file:read_file(File) of
        {ok, <<Begin:Size/binary, _/binary>>} when Begin === ?MARK -> ours;
        {ok, _} -> throw({not_ours, File});
        {error, enoent} ->
            %% One of the distribution, that ours would hide
            Its = path(System, ["/usr/lib/systemd/system/", service(Name)]),
            filelib:is_regular(Its) andalso throw({not_ours, Its}),
            none;
        {error, Why} -> throw({file, File, Why})
    end.

%% Changed at once: the one that runs goes on with the old file until it begins again.
-spec copy_program(binary(), system()) -> ok | true.
copy_program(Program, #{program := Self} = System) ->
    To = path(System, [?BIN, "/", Program]),
    To === Self orelse begin
        ok(To, filelib:ensure_dir(To)),
        New = ~f"{{To}}.new",
        case file:copy(Self, New) of {ok, _} -> ok; {error, Why} -> throw({file, Self, Why}) end,
        ok(New, file:change_mode(New, 8#755)),
        ok(To, file:rename(New, To))
    end.

%% Another service may use the same one.
-spec remove_program(binary() | charlist(), system()) -> ok | false.
remove_program(Program, System) ->
    Line = iolist_to_binary(["ExecStart=", ?BIN, "/", Program, " "]),
    Others = [F || F <- filelib:wildcard(path(System, [?UNITS, "/*.service"])), {ok, Text} <- [file:read_file(F)], binary:match(Text, Line) !== nomatch],
    Others === [] andalso delete(path(System, [?BIN, "/", Program])).

%% The folder is of root now. systemd takes it to /var/lib/private and gives it to the user of the service.
-spec begin_state(binary(), boolean() | file:name_all(), system()) -> ok | true | [ok].
begin_state(Name, From, System) when is_list(From); is_binary(From) ->
    To = path(System, ["/var/lib/", Name]),
    filelib:is_dir(To) orelse begin
        {ok, Files} = case file:list_dir(From) of {ok, L} -> {ok, L}; {error, Why} -> throw({file, From, Why}) end,
        Contents = [{F, read(filename:join(From, F))} || F <- Files, filelib:is_regular(filename:join(From, F))],
        make_folder(To),
        [write(filename:join(To, F), Data, 8#600) || {F, Data} <- Contents]
    end;
begin_state(_, _, _) -> ok.

-spec remove_state(binary(), system()) -> boolean().
remove_state(Name, System) ->
    Link = path(System, ["/var/lib/", Name]), Folder = path(System, ["/var/lib/private/", Name]),
    Had = filelib:is_dir(Link) orelse filelib:is_dir(Folder),
    case file:read_link(Link) of {ok, _} -> delete(Link); {error, _} -> _ = file:del_dir_r(Link) end,
    _ = file:del_dir_r(Folder),
    Had.

-spec make_folder(charlist()) -> ok.
make_folder(Dir) -> ok(Dir, filelib:ensure_path(Dir)), ok(Dir, file:change_mode(Dir, 8#700)).

-spec read(file:name_all()) -> binary().
read(File) -> case file:read_file(File) of {ok, Data} -> Data; {error, Why} -> throw({file, File, Why}) end.

%% It is closed to the others before it has anything.
-spec write(charlist(), iodata(), non_neg_integer()) -> ok.
write(File, Data, Mode) ->
    ok(File, filelib:ensure_dir(File)),
    New = unicode:characters_to_list([File, ".new"]),
    ok(New, file:write_file(New, "")), ok(New, file:change_mode(New, Mode)), ok(New, file:write_file(New, Data)),
    ok(File, file:rename(New, File)).

-spec delete(charlist()) -> ok.
delete(File) -> case file:delete(File) of ok -> ok; {error, enoent} -> ok; {error, Why} -> throw({file, File, Why}) end.

-spec ok(file:name_all(), ok | {error, file:posix() | badarg | terminated}) -> ok.
ok(_, ok) -> ok;
ok(File, {error, Why}) -> throw({file, File, Why}).

%% --- systemd ---

-spec is_ready(system()) -> ok.
is_ready(#{root := Root} = System) ->
    Root !== [] andalso Root !== "" orelse filelib:is_dir("/run/systemd/system") orelse throw(no_systemd),
    Units = path(System, [?UNITS]),
    case file:read_file_info(Units) of
        {ok, Info} when element(4, Info) === read_write -> ok;
        {ok, _} -> throw(not_root);
        {error, Why} -> throw({file, Units, Why})
    end.

-spec begins(binary(), system()) -> ok.
begins(Name, System) ->
    [systemctl(System, Args) || Args <- [["daemon-reload"], ["enable", service(Name)], ["restart", service(Name)]]],
    stays(Name, System, 20).

%% One that ends right after it began says why: a port in use, a file that is not there.
-spec stays(binary(), system(), non_neg_integer()) -> ok.
stays(_, _, 0) -> ok;
stays(Name, System, Left) ->
    case run(System, ["show", "-p", "ActiveState,NRestarts", service(Name)]) of
        {0, Text} ->
            Is = fun(X) -> binary:match(Text, X) !== nomatch end,
            Is("ActiveState=active") andalso Is("NRestarts=0") orelse begin
                _ = run(System, ["stop", service(Name)]),
                throw({stopped, said(Name, System)})
            end,
            timer:sleep(100), stays(Name, System, Left - 1);
        {_, Why} -> throw({systemctl, ["show"], Why})
    end.

-spec said(binary(), system()) -> binary().
said(Name, #{root := ""}) -> log(Name, 10);
said(_, _) -> "".

-spec systemctl(system(), [unicode:chardata()]) -> ok.
systemctl(System, Args) -> case run(System, Args) of {0, _} -> ok; {_, Why} -> throw({systemctl, Args, Why}) end.

-spec run(system(), [unicode:chardata()]) -> {integer(), binary()}.
run(#{systemctl := Do}, Args) -> Do(Args).

-spec execute(unicode:chardata(), [unicode:chardata()]) -> {integer(), binary()}.
execute(Program, Args) ->
    case os:find_executable(unicode:characters_to_list(Program)) of
        false -> {127, unicode:characters_to_binary([Program, " is not here"])};
        Path -> collect(open_port({spawn_executable, Path}, [{args, Args}, binary, stderr_to_stdout, exit_status]), "")
    end.

-spec collect(port(), binary()) -> {integer(), binary()}.
collect(Port, Text) ->
    receive
        {Port, {data, More}} -> collect(Port, <<Text/binary, More/binary>>);
        {Port, {exit_status, Code}} -> {Code, string:trim(Text)}
    end.
