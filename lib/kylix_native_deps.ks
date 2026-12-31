%% Generic compile-time native feature resolver, dependency graph, lockfile,
%% and content-addressed runtime cache (#166, extensible for #181 providers).
%%
%% Features:
%% - Static analysis of reachable source for `kylix_db:connect/1` and the `#datasource{}` it gets,
%%   with literal URL inference and constant propagation (no live DB needed).
%% - Rejects unresolved dynamic URLs (`KYLIX-E0401`), unknown drivers (`KYLIX-E0402`),
%%   incompatible targets (`KYLIX-E0403`), and missing offline artifacts (`KYLIX-E0404`).
%% - Distinguishes self-contained drivers (SQLx: postgres, sqlite, mysql) from
%%   external native dependencies (odbc).
%% - Content-addressed runtime cache keyed by VM version, ABI, target triple,
%%   normalized feature set, lock digest, toolchain, profile, flags, and native deps
%%   (never query text or credentials), with atomic publication and SHA-256 checks.
%% - Deterministic lockfile with `locked` and `offline` verification.
-module(kylix_native_deps).

-export([
    known_drivers/0, driver_info/1, scheme_to_driver/1,
    parse_url_scheme/1, redact_url/1, has_credentials/1,
    check_url_allowed/2,
    analyze_source/2, analyze_file/1, analyze_project/2,
    resolve/2,
    cache_key/1, cache_root/0, cache_path/2,
    cache_publish/4, cache_lookup/2,
    write_lock/2, read_lock/1,
    format_error/1
]).

-export_type([driver_id/0, feature_spec/0, cache_spec/0, resolution/0, finding/0]).

-enum driver_id { postgres, sqlite, mysql, odbc }.

-type feature_spec :: #{
    id := atom(),
    kind := 'database' | 'provider' | 'runtime',
    feature := binary(),
    backend := binary(),
    schemes := [binary()],
    self_contained := boolean(),
    targets := ['any' | binary()],
    external_libs := [binary()]
}.

-type cache_spec :: #{
    vm_version := binary(),
    abi := binary(),
    target := binary(),
    features := [binary()],
    lock_digest := binary(),
    toolchain := binary(),
    profile := binary(),
    flags => [binary()],
    native_deps => [binary()]
}.

-type finding :: #{
    file := binary(),
    line := pos_integer(),
    module := atom(),
    function := atom(),
    kind := 'static' | 'dynamic',
    url => binary(),
    driver => atom(),
    expr => binary()
}.

-type resolution :: #{
    drivers := [atom()],
    features := [binary()],
    external_deps := [map()],
    self_contained := boolean(),
    lock_digest := binary(),
    target := binary(),
    findings := [finding()]
}.

%% --- Driver & native feature registry ---

-spec known_drivers() -> #{atom() => feature_spec()}.
known_drivers() ->
    #{
        postgres => #{
            id => postgres,
            kind => 'database',
            feature => <<"db-postgres">>,
            backend => <<"sqlx">>,
            schemes => [<<"postgres">>, <<"postgresql">>],
            self_contained => true,
            targets => [<<"x86_64-unknown-linux-gnu">>, <<"aarch64-unknown-linux-gnu">>,
                        <<"x86_64-unknown-linux-musl">>, <<"aarch64-unknown-linux-musl">>],
            external_libs => []
        },
        sqlite => #{
            id => sqlite,
            kind => 'database',
            feature => <<"db-sqlite">>,
            backend => <<"sqlx">>,
            schemes => [<<"sqlite">>],
            self_contained => true,
            targets => ['any'],
            external_libs => []
        },
        mysql => #{
            id => mysql,
            kind => 'database',
            feature => <<"db-mysql">>,
            backend => <<"sqlx">>,
            schemes => [<<"mysql">>, <<"mariadb">>],
            self_contained => true,
            targets => [<<"x86_64-unknown-linux-gnu">>, <<"aarch64-unknown-linux-gnu">>,
                        <<"x86_64-unknown-linux-musl">>, <<"aarch64-unknown-linux-musl">>],
            external_libs => []
        },
        odbc => #{
            id => odbc,
            kind => 'database',
            feature => <<"db-odbc">>,
            backend => <<"odbc-api">>,
            schemes => [<<"odbc">>],
            self_contained => false,
            targets => [<<"x86_64-unknown-linux-gnu">>, <<"aarch64-unknown-linux-gnu">>],
            external_libs => [<<"libodbc.so">>]
        }
    }.

-spec driver_info(atom() | binary()) -> {ok, feature_spec()} | {error, {unknown_driver, atom(), binary()}}.
driver_info(Name) when is_binary(Name) ->
    try binary_to_existing_atom(Name) of
        A -> driver_info(A)
    catch _:_ -> {error, {unknown_driver, 'KYLIX-E0402', Name}}
    end;
driver_info(Name) when is_atom(Name) ->
    case maps:find(Name, known_drivers()) of
        {ok, Spec} -> {ok, Spec};
        error -> {error, {unknown_driver, 'KYLIX-E0402', atom_to_binary(Name)}}
    end.

-spec scheme_to_driver(binary()) -> {ok, atom()} | error.
scheme_to_driver(Scheme) when is_binary(Scheme) ->
    Low = string:lowercase(Scheme),
    Drivers = maps:values(known_drivers()),
    case [D.id || D <- Drivers, lists:member(Low, D.schemes)] of
        [Id | _] -> {ok, Id};
        [] -> error
    end.

-spec parse_url_scheme(binary() | charlist()) -> {ok, binary()} | error.
parse_url_scheme(Url) when is_list(Url) ->
    parse_url_scheme(unicode:characters_to_binary(Url));
parse_url_scheme(Url) when is_binary(Url) ->
    case binary:split(Url, <<"://">>) of
        [Scheme, _] when byte_size(Scheme) > 0 -> {ok, string:lowercase(Scheme)};
        _ ->
            %% SQLx-compatible SQLite short forms: "sqlite::memory:" and "sqlite:path/to/db.sqlite"
            Low = string:lowercase(Url),
            case Low of
                <<"sqlite::memory:">> -> {ok, <<"sqlite">>};
                <<"sqlite:", Rest/binary>> when byte_size(Rest) > 0 -> {ok, <<"sqlite">>};
                _ -> error
            end
    end.

%% Strip userinfo (`user:pass@`) and the parameters that are secrets before putting any URL in diagnostics or logs.
%% A password with a raw @ or / is wrong in a URL, and must not appear either: all before the last @ goes away.
-spec redact_url(binary()) -> binary().
redact_url(Url) when is_binary(Url) ->
    [Address | Parameters] = binary:split(Url, <<"?">>),
    Clean = case userinfo_of(Address) of
        none -> Address;
        {Scheme, _, Host} -> <<Scheme/binary, "://[REDACTED]@", Host/binary>>
    end,
    case Parameters of
        [] -> Clean;
        [Query] ->
            Safe = re:replace(Query, "(?i)([^&=]*(?:password|passwd|pwd|secret|token|api_?key)[^&=]*)=[^&]*", "\\1=[REDACTED]", [global, {return, binary}]),
            <<Clean/binary, "?", Safe/binary>>
    end.

-spec has_credentials(binary()) -> boolean().
has_credentials(Url) ->
    [Address | _] = binary:split(Url, <<"?">>),
    userinfo_of(Address) !== none.

%% A SQLite address is a path, and an @ there is only a letter of it.
-spec userinfo_of(binary()) -> none | {Scheme :: binary(), Userinfo :: binary(), Host :: binary()}.
userinfo_of(Address) ->
    case binary:split(Address, <<"://">>) of
        [Scheme, Rest] ->
            case binary:matches(Rest, <<"@">>) of
                [_ | _] = Found when Scheme =/= <<"sqlite">> ->
                    {At, _} = lists:last(Found),
                    <<User:At/binary, _, Host/binary>> = Rest,
                    {Scheme, User, Host};
                _ -> none
            end;
        _ -> none
    end.

%% Runtime guard: rejects any connection URL whose scheme is outside the compiled driver set.
-type dep_error() :: atom() | tuple().
-spec check_url_allowed(binary() | charlist(), [atom()]) -> ok | {error, dep_error()}.
check_url_allowed(Url, CompiledDrivers) ->
    BinUrl = is_binary(Url) ? Url : unicode:characters_to_binary(Url),
    case parse_url_scheme(BinUrl) of
        error ->
            {error, {invalid_database_url, redact_url(BinUrl)}};
        {ok, Scheme} ->
            case scheme_to_driver(Scheme) of
                {ok, Driver} ->
                    case lists:member(Driver, CompiledDrivers) of
                        true -> ok;
                        false -> {error, {driver_not_compiled, Driver, Scheme, CompiledDrivers}}
                    end;
                error ->
                    {error, {unsupported_database_scheme, Scheme, CompiledDrivers}}
            end
    end.

%% --- Static source analysis for database driver inference ---

-spec analyze_file(file:filename_all()) -> {ok, [finding()]} | {error, dep_error()}.
analyze_file(File) ->
    case file:read_file(File) of
        {ok, Bin} -> analyze_source(unicode:characters_to_binary(File), Bin);
        {error, Reason} -> {error, {file, File, Reason}}
    end.

-spec analyze_source(binary(), binary()) -> {ok, [finding()]} | {error, dep_error()}.
analyze_source(FileBin, SourceBin) when is_binary(FileBin), is_binary(SourceBin) ->
    Lines = lists:enumerate(binary:split(SourceBin, <<"\n">>, [global])),
    %% Pass 1: collect literal string constants (`Var = "scheme://..."` and `-define(NAME, "scheme://...")`)
    Consts = collect_url_constants(Lines, #{}),
    %% Pass 2: find `kylix_db:connect(Arg)`. Arg is a `#datasource{...}`, or a variable that has one.
    Code = iolist_to_binary(lists:join(<<"\n">>, [is_comment(Line) ? <<>> : Line || {_, Line} <- Lines])),
    Sources = collect_datasources(Code),
    {ok, collect_db_calls(Code, FileBin, Consts, Sources)}.

-spec is_comment(binary()) -> boolean().
is_comment(Line) -> case Line.trim() of <<"%", _/binary>> -> true; _ -> false end.

%% Var = #datasource{...}: the fields, by the variable.
-spec collect_datasources(binary()) -> #{binary() => binary()}.
collect_datasources(Code) ->
    case re:run(Code, "([A-Z_][A-Za-z0-9_]*)\\s*=\\s*#datasource\\{", [global, {capture, all, index}]) of
        nomatch -> #{};
        {match, Found} -> #{binary:part(Code, Var) => fields_from(Code, At + Size) || [{At, Size}, Var] <- Found}
    end.

%% The inside of the { that ends before From. A brace in a text does not count.
-spec fields_from(binary(), non_neg_integer()) -> binary().
fields_from(Code, From) ->
    <<_:From/binary, Rest/binary>> = Code,
    case re:run(Rest, "^((?:[^{}\"]|\"(?:[^\"\\\\]|\\\\.)*\"|\\{(?1)\\})*)\\}", [{capture, [1], binary}]) of
        {match, [Fields]} -> Fields;
        _ -> <<>>
    end.

-spec collect_url_constants([{pos_integer(), binary()}], #{binary() => binary()}) -> #{binary() => binary()}.
collect_url_constants([], Acc) -> Acc;
collect_url_constants([{_, Line} | Rest], Acc) ->
    Acc1 = case re:run(Line, "([A-Z_][A-Za-z0-9_]*)\\s*=\\s*\"([a-zA-Z][a-zA-Z0-9+.-]*://[^\"]*)\"", [{capture, all_but_first, binary}]) of
        {match, [Var, Url]} -> Acc#{Var => Url};
        nomatch -> Acc
    end,
    Acc2 = case re:run(Line, "-define\\(\\s*([A-Za-z_][A-Za-z0-9_]*)\\s*,\\s*\"([a-zA-Z][a-zA-Z0-9+.-]*://[^\"]*)\"", [{capture, all_but_first, binary}]) of
        {match, [Macro, Url2]} -> Acc1#{<<$?, Macro/binary>> => Url2};
        nomatch -> Acc1
    end,
    collect_url_constants(Rest, Acc2).

-spec collect_db_calls(binary(), binary(), #{binary() => binary()}, #{binary() => binary()}) -> [finding()].
collect_db_calls(Code, FileBin, Consts, Sources) ->
    case re:run(Code, "\\b(db|kylix_db):connect\\(\\s*(#datasource\\{|[^)]+)", [global, {capture, all, index}]) of
        nomatch -> [];
        {match, Found} ->
            [begin
                Mod = binary:part(Code, ModAt) === <<"db">> ? db : kylix_db,
                Arg = case binary:part(Code, ArgAt).trim() of
                    <<"#datasource{">> -> url_field(fields_from(Code, From + Size));
                    Given -> url_field(maps:get(Given, Sources, Given))
                end,
                Line = 1 + length(binary:matches(binary:part(Code, 0, At), <<"\n">>)),
                classify_connect_arg(FileBin, Line, Mod, Arg, Consts)
            end || [{At, _}, ModAt, {From, Size} = ArgAt] <- Found]
    end.

%% What is in url = of the fields of a datasource. Without it, what was given: nobody knows its url here.
-spec url_field(binary()) -> binary().
url_field(Fields) ->
    case re:run(Fields, "\\burl\\s*=\\s*(\"(?:[^\"\\\\]|\\\\.)*\"|[^,]+)", [{capture, all_but_first, binary}]) of
        {match, [Url]} -> Url.trim();
        nomatch -> Fields
    end.

-spec classify_connect_arg(binary(), pos_integer(), db | kylix_db, binary(), #{binary() => binary()}) -> finding().
classify_connect_arg(FileBin, Ln, Mod, Arg, Consts) ->
    Resolved = case re:run(Arg, "^\"([^\"]+)\"$", [{capture, all_but_first, binary}]) of
        {match, [Lit]} -> {static, Lit};
        nomatch ->
            case maps:find(Arg, Consts) of
                {ok, Url} -> {static, Url};
                error -> dynamic
            end
    end,
    case Resolved of
        {static, UrlVal} ->
            case parse_url_scheme(UrlVal) of
                {ok, Scheme} ->
                    case scheme_to_driver(Scheme) of
                        {ok, Driver} ->
                            #{file => FileBin, line => Ln, module => Mod, function => connect,
                              kind => 'static', url => redact_url(UrlVal), driver => Driver};
                        error ->
                            #{file => FileBin, line => Ln, module => Mod, function => connect,
                              kind => 'static', url => redact_url(UrlVal), driver => unknown_scheme, expr => Scheme}
                    end;
                error ->
                    #{file => FileBin, line => Ln, module => Mod, function => connect,
                      kind => 'dynamic', expr => Arg}
            end;
        dynamic ->
            #{file => FileBin, line => Ln, module => Mod, function => connect,
              kind => 'dynamic', expr => Arg}
    end.

-spec analyze_project([file:filename_all()], map()) -> {ok, [finding()]} | {error, dep_error()}.
analyze_project(Files, _Opts) ->
    lists:foldl(fun(F, AccRes) ->
        case AccRes of
            {error, _} = Err -> Err;
            {ok, Acc} ->
                case analyze_file(F) of
                    {ok, Fs} -> {ok, Acc ++ Fs};
                    {error, _} = Err -> Err
                end
        end
    end, {ok, []}, Files).

%% --- Dependency resolution (merges inferred + declared drivers, validates target & lockfile) ---

-spec resolve([finding()], map()) -> {ok, resolution()} | {error, dep_error()}.
resolve(Findings, Config) when is_list(Findings), is_map(Config) ->
    Target = Config?.target ?? <<"x86_64-unknown-linux-gnu">>,
    Declared0 = Config?.drivers ?? [],
    Locked = Config?.locked ?? false,
    Offline = Config?.offline ?? false,
    LockInfo = Config?.lock ?? none,
    case validate_declared_drivers(Declared0, []) of
        {error, _} = Err -> Err;
        {ok, Declared} ->
            case check_findings(Findings, Declared) of
                {error, _} = Err -> Err;
                {ok, Inferred} ->
                    AllDrivers = lists:usort(Inferred ++ Declared),
                    case validate_targets_and_deps(AllDrivers, Target, Config) of
                        {error, _} = Err -> Err;
                        {ok, Features, ExtDeps, SelfContained} ->
                            LockDigest = compute_lock_digest(AllDrivers, Features, Target),
                            case check_lock_and_offline(Locked, Offline, LockInfo, LockDigest, Features, Config) of
                                {error, _} = Err -> Err;
                                ok ->
                                    {ok, #{
                                        drivers => AllDrivers,
                                        features => Features,
                                        external_deps => ExtDeps,
                                        self_contained => SelfContained,
                                        lock_digest => LockDigest,
                                        target => Target,
                                        findings => Findings
                                    }}
                            end
                    end
            end
    end.

-spec validate_declared_drivers([driver_id()], [driver_id()]) -> {ok, [driver_id()]} | {error, dep_error()}.
validate_declared_drivers([], Acc) -> {ok, lists:reverse(Acc)};
validate_declared_drivers([D | Rest], Acc) ->
    case driver_info(D) of
        {ok, Spec} -> validate_declared_drivers(Rest, [Spec.id | Acc]);
        {error, _} = Err -> Err
    end.

-spec check_findings([finding()], [driver_id()]) -> {ok, [driver_id()]} | {error, dep_error()}.
check_findings(Findings, Declared) ->
    lists:foldl(fun(F, State) ->
        case State of
            {error, _} = Err -> Err;
            {ok, Acc} ->
                case F of
                    #{kind := 'static', driver := unknown_scheme, expr := Scheme, file := File, line := Ln} ->
                        {error, {unknown_driver, 'KYLIX-E0402', File, Ln, Scheme}};
                    #{kind := 'static', driver := D} ->
                        {ok, [D | Acc]};
                    #{kind := 'dynamic', file := File, line := Ln, expr := Expr} ->
                        case Declared of
                            [] -> {error, {unresolved_driver, 'KYLIX-E0401', File, Ln, Expr}};
                            _ -> {ok, Acc}
                        end
                end
        end
    end, {ok, []}, Findings).

-spec validate_targets_and_deps([driver_id()], binary(), map()) -> {ok, [binary()], [map()], boolean()} | {error, dep_error()}.
validate_targets_and_deps(Drivers, Target, Config) ->
    AvailExt = Config?.external_libs ?? [],
    Res = lists:foldl(fun(D, State) ->
        case State of
            {error, _} = Err -> Err;
            {ok, {Feats, Ext, SC}} ->
                {ok, Spec} = driver_info(D),
                TargetOk = lists:member('any', Spec.targets) orelse lists:member(Target, Spec.targets),
                case TargetOk of
                    false ->
                        {error, {incompatible_target, 'KYLIX-E0403', D, Target}};
                    true ->
                        MissingExt = [L || L <- Spec.external_libs, not lists:member(L, AvailExt)],
                        ExtEntry = case Spec.self_contained of
                            true -> [];
                            false -> [#{driver => D, backend => Spec.backend, libs => Spec.external_libs, missing => MissingExt, self_contained => false}]
                        end,
                        case not Spec.self_contained andalso (Config?.require_self_contained ?? false) of
                            true -> {error, {external_dependency_required, 'KYLIX-E0405', D, Spec.external_libs}};
                            false ->
                                case MissingExt !== [] andalso (Config?.verify_external ?? false) of
                                    true -> {error, {missing_external_lib, 'KYLIX-E0406', D, MissingExt}};
                                    false ->
                                        {ok, {[Spec.feature | Feats], Ext ++ ExtEntry, SC andalso Spec.self_contained}}
                                end
                        end
                end
        end
    end, {ok, {[], [], true}}, Drivers),
    case Res of
        {ok, {Feats, Ext, SC}} -> {ok, lists:usort(Feats), Ext, SC};
        Err -> Err
    end.

-spec check_lock_and_offline(boolean(), boolean(), none | #{lock_digest := binary()}, binary(), [binary()], map()) -> ok | {error, dep_error()}.
check_lock_and_offline(false, false, _, _, _, _) -> ok;
check_lock_and_offline(true, _, none, _, _, _) ->
    {error, {missing_lockfile, 'KYLIX-E0404'}};
check_lock_and_offline(true, _, #{lock_digest := Expected}, Actual, _, _) when Expected !== Actual ->
    {error, {lock_mismatch, 'KYLIX-E0404', Expected, Actual}};
check_lock_and_offline(_, true, _, _, Features, Config) ->
    OfflineFeats = Config?.offline_features ?? [],
    Missing = [F || F <- Features, not lists:member(F, OfflineFeats)],
    Missing === [] ? ok : {error, {offline_missing_dependency, 'KYLIX-E0404', Missing}};
check_lock_and_offline(_, _, _, _, _, _) -> ok.

-spec compute_lock_digest([driver_id()], [binary()], binary()) -> binary().
compute_lock_digest(Drivers, Features, Target) ->
    Payload = [
        <<"drivers=">>, lists:join(<<",">>, [atom_to_binary(D) || D <- lists:usort(Drivers)]), <<"\n">>,
        <<"features=">>, lists:join(<<",">>, lists:usort(Features)), <<"\n">>,
        <<"target=">>, Target, <<"\n">>
    ],
    string:lowercase(binary:encode_hex(crypto:hash(sha256, Payload))).

%% --- Content-addressed runtime cache ---

-spec cache_root() -> file:filename_all().
cache_root() ->
    case os:getenv("KYLIX_RUNTIME_CACHE".to_charlist()) of
        false ->
            Home = case os:getenv("HOME".to_charlist()) of false -> "/tmp"; H -> H end,
            filename:join([Home, ".kylix", "cache", "runtimes"]);
        Dir -> Dir
    end.

-spec cache_key(cache_spec()) -> binary().
cache_key(Spec) when is_map(Spec) ->
    Features = lists:usort(Spec.features),
    Flags = lists:usort(Spec?.flags ?? []),
    NativeDeps = lists:usort(Spec?.native_deps ?? []),
    Canonical = [
        <<"vm=">>, Spec.vm_version, <<"\n">>,
        <<"abi=">>, Spec.abi, <<"\n">>,
        <<"target=">>, Spec.target, <<"\n">>,
        <<"features=">>, lists:join(<<",">>, Features), <<"\n">>,
        <<"lock=">>, Spec.lock_digest, <<"\n">>,
        <<"toolchain=">>, Spec.toolchain, <<"\n">>,
        <<"profile=">>, Spec.profile, <<"\n">>,
        <<"flags=">>, lists:join(<<",">>, Flags), <<"\n">>,
        <<"native_deps=">>, lists:join(<<",">>, NativeDeps), <<"\n">>
    ],
    string:lowercase(binary:encode_hex(crypto:hash(sha256, Canonical))).

-spec cache_path(binary(), file:filename_all()) -> file:filename_all().
cache_path(Key, Root) ->
    filename:join(Root, unicode:characters_to_list(Key)).

-spec cache_publish(cache_spec(), binary(), file:filename_all(), map()) -> {ok, binary(), file:filename_all()} | {error, dep_error()}.
cache_publish(Spec, ArtifactBytes, Root, ExtraMeta) when is_binary(ArtifactBytes) ->
    Key = cache_key(Spec),
    Dir = cache_path(Key, Root),
    ok = filelib:ensure_dir(filename:join(Dir, "x")),
    Checksum = string:lowercase(binary:encode_hex(crypto:hash(sha256, ArtifactBytes))),
    BinPath = filename:join(Dir, "runtime.bin"),
    BinTmp = ~f"{{unicode:characters_to_binary(BinPath)}}.tmp.{{erlang:unique_integer([positive])}}",
    ManPath = filename:join(Dir, "manifest.term"),
    ManTmp = ~f"{{unicode:characters_to_binary(ManPath)}}.tmp.{{erlang:unique_integer([positive])}}",
    Manifest = #{
        key => Key,
        checksum => Checksum,
        vm_version => Spec.vm_version,
        abi => Spec.abi,
        target => Spec.target,
        features => lists:usort(Spec.features),
        lock_digest => Spec.lock_digest,
        toolchain => Spec.toolchain,
        profile => Spec.profile,
        size => byte_size(ArtifactBytes),
        extra => ExtraMeta
    },
    ok = file:write_file(BinTmp, ArtifactBytes),
    ok = file:rename(BinTmp, BinPath),
    ok = file:write_file(ManTmp, io_lib:format("~tp.~n", [Manifest])),
    ok = file:rename(ManTmp, ManPath),
    {ok, Key, Dir}.

-spec cache_lookup(cache_spec(), file:filename_all()) ->
    {hit, binary(), map()} | {miss, 'not_found' | 'corrupt' | 'manifest_mismatch'}.
cache_lookup(Spec, Root) ->
    Key = cache_key(Spec),
    Dir = cache_path(Key, Root),
    BinPath = filename:join(Dir, "runtime.bin"),
    ManPath = filename:join(Dir, "manifest.term"),
    case {file:consult(ManPath), file:read_file(BinPath)} of
        {{ok, [Man]}, {ok, Bytes}} ->
            ActualSum = string:lowercase(binary:encode_hex(crypto:hash(sha256, Bytes))),
            ExpectedSum = Man?.checksum ?? <<>>,
            ExpectedKey = Man?.key ?? <<>>,
            if
                ExpectedKey !== Key -> {miss, 'manifest_mismatch'};
                ActualSum !== ExpectedSum -> {miss, 'corrupt'};
                true -> {hit, Bytes, Man}
            end;
        {{error, enoent}, _} -> {miss, 'not_found'};
        {_, {error, enoent}} -> {miss, 'not_found'};
        _ -> {miss, 'corrupt'}
    end.

%% --- Deterministic lockfile ---

-spec write_lock(file:filename_all(), resolution()) -> ok | {error, dep_error()}.
write_lock(Path, Res) ->
    Entry = #{
        version => 1,
        drivers => lists:usort(Res.drivers),
        features => lists:usort(Res.features),
        target => Res.target,
        lock_digest => Res.lock_digest,
        self_contained => Res.self_contained
    },
    file:write_file(Path, io_lib:format("~tp.~n", [Entry])).

-spec read_lock(file:filename_all()) -> {ok, map()} | {error, dep_error()}.
read_lock(Path) ->
    case file:consult(Path) of
        {ok, [Map]} when is_map(Map) -> {ok, Map};
        {error, Reason} -> {error, Reason};
        _ -> {error, invalid_lockfile}
    end.

%% --- Diagnostics ---

-spec format_error(dep_error()) -> binary().
format_error({unresolved_driver, Code, File, Ln, Expr}) ->
    ~f"{{atom_to_binary(Code)}}: Unresolved database driver at {{File}}:{{Ln}} for dynamic expression '{{Expr}}'; declare drivers in project configuration";
format_error({unknown_driver, Code, Name}) ->
    ~f"{{atom_to_binary(Code)}}: Unknown database driver '{{Name}}'";
format_error({unknown_driver, Code, File, Ln, Scheme}) ->
    ~f"{{atom_to_binary(Code)}}: Unknown database scheme '{{Scheme}}' at {{File}}:{{Ln}}";
format_error({incompatible_target, Code, Driver, Target}) ->
    ~f"{{atom_to_binary(Code)}}: Driver '{{atom_to_binary(Driver)}}' is incompatible with target '{{Target}}'";
format_error({missing_lockfile, Code}) ->
    ~f"{{atom_to_binary(Code)}}: Locked build requires kylix.lock";
format_error({lock_mismatch, Code, Expected, Actual}) ->
    ~f"{{atom_to_binary(Code)}}: Lockfile digest mismatch (expected {{Expected}}, got {{Actual}})";
format_error({offline_missing_dependency, Code, Missing}) ->
    ~f"{{atom_to_binary(Code)}}: Offline build missing dependencies: {{iolist_to_binary(lists:join(\", \", Missing))}}";
format_error({external_dependency_required, Code, Driver, Libs}) ->
    ~f"{{atom_to_binary(Code)}}: Driver '{{atom_to_binary(Driver)}}' requires external libraries: {{iolist_to_binary(lists:join(\", \", Libs))}}";
format_error({missing_external_lib, Code, Driver, Libs}) ->
    ~f"{{atom_to_binary(Code)}}: Driver '{{atom_to_binary(Driver)}}' missing target libraries: {{iolist_to_binary(lists:join(\", \", Libs))}}";
format_error({driver_not_compiled, Driver, Scheme, Compiled}) ->
    ~f"database driver '{{atom_to_binary(Driver)}}' (scheme '{{Scheme}}') is not in compiled set {{iolist_to_binary(io_lib:format(\"~0tp\", [Compiled]))}}";
format_error(Other) ->
    iolist_to_binary(io_lib:format("~0tp", [Other])).
