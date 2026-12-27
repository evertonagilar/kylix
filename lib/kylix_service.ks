%% A program that installs itself as a service of systemd, and that takes itself away:
%%
%%     {ok, _} = kylix_service:install(#{name => ~"site", program => ~"site", args => [~"--port", ~"8080"], state => true}),
%%     ok = kylix_service:remove(~"site").
%%
%% The service never runs as root: systemd makes a user for it, that only exists while it runs (DynamicUser), and it only
%% writes in its own folder, /var/lib/NAME. What it reads and is a secret stays with root, in /etc/NAME, and is given to it
%% by systemd (LoadCredential). unit/1 says what would be written, and touches nothing.
-module(kylix_service).
-export([unit/1, install/1, install/2, update/1, update/2, remove/1, remove/2, status/1, log/2, is_name/1, home/0]).
-export([system/0]).
-export_type([spec/0, system/0, problem/0]).

%% In the first line of what is ours. A unit without it is of another, and is not touched.
-define(MARK, ~"# Made by kylix_service").
-define(BIN, "/usr/local/bin").
-define(UNITS, "/etc/systemd/system").

-type spec() :: #{
    name := binary(),                       %% of the service: a-z, 0-9 and -
    program := binary(),                    %% the name of the executable in /usr/local/bin. It is this one, copied
    args => [binary()],                     %% {state} and {credentials} are the folders of the service
    description => binary(),
    credentials => #{binary() => file:name_all()},  %% name => the file to copy. Only root reads the copy
    state => boolean() | file:name_all(),   %% a folder that stays, and what it begins with
    env => #{binary() => binary()},
    memory => binary(),                     %% the most that it may use: ~"64M"
    low_ports => boolean()                  %% may listen in ports below 1024
}.
%% Where things are. The tests use another root and another systemctl.
-type system() :: #{root := string(), systemctl := fun(([string()]) -> {integer(), binary()}), program := string()}.
-type problem() :: not_root | no_systemd | {not_ours, string()} | {bad_name, binary()} | {bad_text, binary()}
    | {file, file:name_all(), file:posix() | badarg | terminated} | {systemctl, [string()], binary()} | {stopped, binary()} | same_program.

-spec system() -> system().
system() ->
    Self = case file:read_link("/proc/self/exe") of {ok, Path} -> Path; {error, _} -> "" end,
    #{root => "", systemctl => fun(Args) -> execute("systemctl", Args) end, program => Self}.

%% --- What is written ---

-spec unit(spec()) -> binary().
unit(#{name := Name, program := Program} = Spec) ->
    is_name(Name) orelse throw({bad_name, Name}),
    is_name(Program) orelse throw({bad_name, Program}),
    Args = [argument(A) || A <- Spec?.args ?? []],
    iolist_to_binary([
        ?MARK, ~f". {{Program}} takes it away with its own command.\n",
        ~"[Unit]\n",
        ~f"Description={{line(Spec?.description ?? Name)}}\n",
        ~"After=network-online.target\nWants=network-online.target\n",
        ~"\n[Service]\nType=exec\n",
        ~f"ExecStart={{?BIN}}/{{Program}}", [[$\s, A] || A <- Args], $\n,
        ~"Restart=on-failure\nRestartSec=2\n",
        [~f"Environment=\"{{K}}={{quoted(V)}}\"\n" || {K, V} <- lists:sort(maps:to_list(Spec?.env ?? #{}))],
        [~f"MemoryMax={{line(M)}}\n" || #{memory := M} <- [Spec]],
        ~"\n# A user that only exists while the service runs\nDynamicUser=yes\n",
        [~f"StateDirectory={{Name}}\nStateDirectoryMode=0700\n" || has_state(Spec)],
        [~f"LoadCredential={{C}}:/etc/{{Name}}/{{C}}\n" || C <- credentials(Spec)],
        limits(Spec?.low_ports ?? false),
        ~"\n[Install]\nWantedBy=multi-user.target\n"
    ]).

%% MemoryDenyWriteExecute is not here: Kylix makes machine code while it runs.
limits(LowPorts) -> [
    ~"\n# What it may not do\n",
    ~"NoNewPrivileges=yes\nProtectSystem=strict\nProtectHome=yes\nPrivateTmp=yes\nPrivateDevices=yes\n",
    ~"ProtectKernelTunables=yes\nProtectKernelModules=yes\nProtectControlGroups=yes\n",
    ~"RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX\nRestrictNamespaces=yes\nRestrictSUIDSGID=yes\nLockPersonality=yes\n",
    LowPorts ? ~"CapabilityBoundingSet=CAP_NET_BIND_SERVICE\nAmbientCapabilities=CAP_NET_BIND_SERVICE\n" : ~"CapabilityBoundingSet=\n"
].

%% In quotes, and with nothing that systemd would change
argument(Arg) ->
    Text = binary:replace(quoted(Arg), ~"$", ~"$$", [global]),
    Placed = binary:replace(binary:replace(Text, ~"{state}", ~"${STATE_DIRECTORY}", [global]), ~"{credentials}", ~"${CREDENTIALS_DIRECTORY}", [global]),
    [$", Placed, $"].

quoted(Text) ->
    Escapes = [{~"\\", ~"\\\\"}, {~"\"", ~"\\\""}, {~"%", ~"%%"}],
    lists:foldl(fun({From, To}, T) -> binary:replace(T, From, To, [global]) end, line(Text), Escapes).

line(Text) -> case binary:match(Text, [~"\n", ~"\r", <<0>>]) of nomatch -> Text; _ -> throw({bad_text, Text}) end.

-spec is_name(binary()) -> boolean().
is_name(Name) -> re:run(Name, ~"^[a-z][a-z0-9-]{0,62}$", [{capture, none}, dollar_endonly]) =:= match.

credentials(Spec) -> lists:sort(maps:keys(Spec?.credentials ?? #{})).
has_state(Spec) -> (Spec?.state ?? false) =/= false.

%% --- Install and remove ---

%% One that is already there is changed and begins again, and what it had in its folder stays.
%% A new one that does not stay on its feet is taken away: it is all there, or nothing is.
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
        Before =:= none andalso filelib:is_dir(Folder) andalso throw({not_ours, Folder}),
        HadState = filelib:is_dir(path(System, ["/var/lib/", Name])),
        copy_program(Program, System),
        _ = file:del_dir_r(Folder),
        Secrets =:= [] orelse begin make_folder(Folder), [write(filename:join(Folder, C), Data, 8#600) || {C, Data} <- Secrets] end,
        begin_state(Name, Spec?.state ?? false, System),
        write(unit_file(Name, System), Unit, 8#644),
        try begins(Name, System)
        catch throw:Why when Before =:= none ->
            _ = remove(Name, #{state => not HadState, system => System}),
            throw(Why)
        end,
        {ok, Before =:= none ? installed : updated}
    catch throw:Problem -> {error, Problem}
    end.

%% This program takes the place of the one that the service runs. Its arguments, secrets and folder stay as they are.
%% If the new one does not stay on its feet, the one of before comes back.
-spec update(binary()) -> ok | {error, problem() | not_installed}.
update(Name) -> update(Name, system()).

-spec update(binary(), system()) -> ok | {error, problem() | not_installed}.
update(Name, System) ->
    try
        is_name(Name) orelse throw({bad_name, Name}),
        is_ready(System),
        owner(Name, System) =:= ours orelse throw(not_installed),
        {ok, Unit} = file:read_file(unit_file(Name, System)),
        [Program] = programs(Unit),
        Installed = path(System, [?BIN, "/", Program]),
        Installed =:= System.program andalso throw(same_program),
        Before = read(Installed),
        copy_program(Program, System),
        try begins(Name, System)
        catch throw:Why ->
            write(Installed, Before, 8#755),
            _ = run(System, ["restart", service(Name)]),
            throw(Why)
        end
    catch throw:Problem -> {error, Problem}
    end.

programs(Unit) ->
    case re:run(Unit, [~"^ExecStart=", ?BIN, ~"/([a-z0-9-]+)"], [multiline, {capture, [1], list}]) of {match, Names} -> Names; nomatch -> [] end.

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
        Owner =:= ours andalso begin
            {ok, Unit} = file:read_file(unit_file(Name, System)),
            systemctl(System, ["disable", "--now", service(Name)]),
            delete(unit_file(Name, System)),
            _ = file:del_dir_r(path(System, ["/etc/", Name])),
            systemctl(System, ["daemon-reload"]),
            _ = run(System, ["reset-failed", service(Name)]),
            [remove_program(Program, System) || Program <- programs(Unit)]
        end,
        HadState = (Options?.state ?? false) andalso remove_state(Name, System),
        Owner =:= ours orelse HadState ? ok : {error, not_installed}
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
-spec home() -> string().
home() ->
    case {os:getenv("SUDO_USER"), os:getenv("HOME", "/")} of
        {false, Home} -> Home;
        {User, Home} ->
            case execute("getent", ["passwd", "--", User]) of
                {0, Line} -> [_, _, _, _, _, Its | _] = binary:split(Line, ~":", [global]), unicode:characters_to_list(Its);
                _ -> Home
            end
    end.

%% --- Files ---

path(#{root := Root}, Rest) -> unicode:characters_to_list([Root | Rest]).
service(Name) -> binary_to_list(Name) ++ ".service".
unit_file(Name, System) -> path(System, [?UNITS, "/", service(Name)]).

owner(Name, System) ->
    File = unit_file(Name, System), Size = byte_size(?MARK),
    case file:read_file(File) of
        {ok, <<Begin:Size/binary, _/binary>>} when Begin =:= ?MARK -> ours;
        {ok, _} -> throw({not_ours, File});
        {error, enoent} ->
            %% One of the distribution, that ours would hide
            Its = path(System, ["/usr/lib/systemd/system/", service(Name)]),
            filelib:is_regular(Its) andalso throw({not_ours, Its}),
            none;
        {error, Why} -> throw({file, File, Why})
    end.

%% Changed at once: the one that runs goes on with the old file until it begins again.
copy_program(Program, #{program := Self} = System) ->
    To = path(System, [?BIN, "/", Program]),
    To =:= Self orelse begin
        ok(To, filelib:ensure_dir(To)),
        New = To ++ ".new",
        case file:copy(Self, New) of {ok, _} -> ok; {error, Why} -> throw({file, Self, Why}) end,
        ok(New, file:change_mode(New, 8#755)),
        ok(To, file:rename(New, To))
    end.

%% Another service may use the same one.
remove_program(Program, System) ->
    Line = iolist_to_binary(["ExecStart=", ?BIN, "/", Program, " "]),
    Others = [F || F <- filelib:wildcard(path(System, [?UNITS, "/*.service"])), {ok, Text} <- [file:read_file(F)], binary:match(Text, Line) =/= nomatch],
    Others =:= [] andalso delete(path(System, [?BIN, "/", Program])).

%% The folder is of root now. systemd takes it to /var/lib/private and gives it to the user of the service.
begin_state(Name, From, System) when is_list(From); is_binary(From) ->
    To = path(System, ["/var/lib/", Name]),
    filelib:is_dir(To) orelse begin
        {ok, Files} = case file:list_dir(From) of {ok, L} -> {ok, L}; {error, Why} -> throw({file, From, Why}) end,
        Contents = [{F, read(filename:join(From, F))} || F <- Files, filelib:is_regular(filename:join(From, F))],
        make_folder(To),
        [write(filename:join(To, F), Data, 8#600) || {F, Data} <- Contents]
    end;
begin_state(_, _, _) -> ok.

remove_state(Name, System) ->
    Link = path(System, ["/var/lib/", Name]), Folder = path(System, ["/var/lib/private/", Name]),
    Had = filelib:is_dir(Link) orelse filelib:is_dir(Folder),
    case file:read_link(Link) of {ok, _} -> delete(Link); {error, _} -> _ = file:del_dir_r(Link) end,
    _ = file:del_dir_r(Folder),
    Had.

make_folder(Dir) -> ok(Dir, filelib:ensure_path(Dir)), ok(Dir, file:change_mode(Dir, 8#700)).
read(File) -> case file:read_file(File) of {ok, Data} -> Data; {error, Why} -> throw({file, File, Why}) end.

%% It is closed to the others before it has anything.
write(File, Data, Mode) ->
    ok(File, filelib:ensure_dir(File)),
    New = unicode:characters_to_list([File, ".new"]),
    ok(New, file:write_file(New, ~"")), ok(New, file:change_mode(New, Mode)), ok(New, file:write_file(New, Data)),
    ok(File, file:rename(New, File)).

delete(File) -> case file:delete(File) of ok -> ok; {error, enoent} -> ok; {error, Why} -> throw({file, File, Why}) end.
ok(_, ok) -> ok;
ok(File, {error, Why}) -> throw({file, File, Why}).

%% --- systemd ---

is_ready(#{root := Root} = System) ->
    Root =/= "" orelse filelib:is_dir("/run/systemd/system") orelse throw(no_systemd),
    Units = path(System, [?UNITS]),
    case file:read_file_info(Units) of
        {ok, Info} when element(4, Info) =:= read_write -> ok;
        {ok, _} -> throw(not_root);
        {error, Why} -> throw({file, Units, Why})
    end.

begins(Name, System) ->
    [systemctl(System, Args) || Args <- [["daemon-reload"], ["enable", service(Name)], ["restart", service(Name)]]],
    stays(Name, System, 20).

%% One that ends right after it began says why: a port in use, a file that is not there.
stays(_, _, 0) -> ok;
stays(Name, System, Left) ->
    case run(System, ["show", "-p", "ActiveState,NRestarts", service(Name)]) of
        {0, Text} ->
            Is = fun(X) -> binary:match(Text, X) =/= nomatch end,
            Is(~"ActiveState=active") andalso Is(~"NRestarts=0") orelse begin
                _ = run(System, ["stop", service(Name)]),
                throw({stopped, said(Name, System)})
            end,
            timer:sleep(100), stays(Name, System, Left - 1);
        {_, Why} -> throw({systemctl, ["show"], Why})
    end.

said(Name, #{root := ""}) -> log(Name, 10);
said(_, _) -> ~"".

systemctl(System, Args) -> case run(System, Args) of {0, _} -> ok; {_, Why} -> throw({systemctl, Args, Why}) end.
run(#{systemctl := Do}, Args) -> Do(Args).

execute(Program, Args) ->
    case os:find_executable(Program) of
        false -> {127, unicode:characters_to_binary([Program, " is not here"])};
        Path -> collect(open_port({spawn_executable, Path}, [{args, Args}, binary, stderr_to_stdout, exit_status]), ~"")
    end.
collect(Port, Text) ->
    receive
        {Port, {data, More}} -> collect(Port, <<Text/binary, More/binary>>);
        {Port, {exit_status, Code}} -> {Code, string:trim(Text)}
    end.
