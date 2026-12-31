%% Kylix Config: externalized application configuration via application.yaml,
%% process environment variables, optional YAML envfile, and ${...} placeholders (RFC #182).
%%
%% The way to use it is -configfile (#252), in the module with main/1: the file is read, converted to the type and published
%% before main/1 begins, and any module of the application reads it by its name.
%%   -configfile(config, app_config).
%%   Port = config.server.port.
%% load/1,2 are for who needs the map as it is in the file, with texts as keys.
%%
%% Precedence:
%%   1. Process environment variable (empty string "" counts as present)
%%   2. Optional YAML envfile (flat string -> string map)
%%   3. Placeholder default (${VAR:default})
%%
%% Security:
%% - Parses YAML first via kylix_yaml (safe bounded decoder, binary keys only).
%% - Never re-parses environment/envfile values as YAML or code.
%% - Enforces max_depth, max_expansions, and max_value_bytes.
%% - Detects direct and indirect cycles in internal property references (${a.b}).
%% - Never leaks secret values in error diagnostics or origins map.
-module(kylix_config).

-export([
    load/1, load/2,
    load_safe/1, load_safe/2,
    load_with_origins/1, load_with_origins/2,
    from_yaml/1, from_yaml/2,
    from_yaml_with_origins/1, from_yaml_with_origins/2,
    redact/2,
    start/4, restart/3, remove/1, format_error/1
]).

-export_type([origin/0, options/0, resource/0, keys/0]).

%% What the compiler makes of each -configfile. keys: the ones of the file that have another name in the type, as idle-timeout.
%% every: a map with any key, that is the same in both.
-type keys :: none | {'list', keys} | {'every', keys} | #{string() => {string, keys}}.
-type resource :: #{
    name := atom,
    file := charlist,
    keys := keys,
    convert := fun((dynamic()) -> dynamic()),
    loaded := none | fun((dynamic()) -> ok),
    %% The section kv of the value
    stores := none | fun((dynamic()) -> kylix_kv:config() | none)
}.
%% Each -kv of the application, and the module that declares it.
-type stores :: [{module, atom}].

-type origin ::
    'literal'
    | {'environment', string}
    | {'envfile', string}
    | {'default', string}
    | {'property_ref', [string]}
    | {'interpolated', [origin]}.

-type options :: #{
    env => #{string() => string()},
    envfile => string | charlist | none,
    args => [string | charlist],
    file => string | charlist,
    yaml => binary | charlist,
    max_bytes => pos_integer,
    max_depth => pos_integer,
    max_expansions => pos_integer,
    max_value_bytes => pos_integer
}.

-define(DEFAULT_MAX_BYTES, 4194304). %% 4 MiB
-define(DEFAULT_MAX_DEPTH, 32).
-define(DEFAULT_MAX_EXPANSIONS, 1000).
-define(DEFAULT_MAX_VALUE_BYTES, 65536).

%% --- Public API ---

%% Fail-fast loader: returns resolved immutable map or raises error({config_error, Reason}).
-spec load(atom()) -> map().
load(App) ->
    load(App, #{}).

-spec load(atom(), options()) -> map().
load(App, Opts) ->
    case load_safe(App, Opts) of
        {ok, Config} -> Config;
        {error, Reason} -> error({config_error, Reason})
    end.

-type config_error() :: atom() | tuple().
-type config_val() :: binary() | charlist() | number() | boolean() | atom() | [config_val()] | #{binary() | atom() => config_val()}.
-spec load_safe(atom()) -> {ok, map()} | {error, config_error()}.
load_safe(App) ->
    load_safe(App, #{}).

-spec load_safe(atom(), options()) -> {ok, map()} | {error, config_error()}.
load_safe(App, Opts) ->
    case load_with_origins(App, Opts) of
        {ok, Config, _Origins} -> {ok, Config};
        {error, _} = Err -> Err
    end.

-spec load_with_origins(atom()) -> {ok, map(), #{[binary()] => origin()}} | {error, config_error()}.
load_with_origins(App) ->
    load_with_origins(App, #{}).

-spec load_with_origins(atom(), options()) -> {ok, map(), #{[binary()] => origin()}} | {error, config_error()}.
load_with_origins(App, Opts) when is_atom(App), is_map(Opts) ->
    case read_app_yaml(App, Opts) of
        {ok, YamlBin} ->
            from_yaml_with_origins(YamlBin, Opts);
        {error, _} = Err -> Err
    end.

%% Pure YAML decoder + placeholder resolver (ideal for unit tests with injected env map).
-spec from_yaml(binary() | charlist()) -> {ok, map()} | {error, config_error()}.
from_yaml(YamlText) ->
    from_yaml(YamlText, #{}).

-spec from_yaml(binary() | charlist(), options()) -> {ok, map()} | {error, config_error()}.
from_yaml(YamlText, Opts) ->
    case from_yaml_with_origins(YamlText, Opts) of
        {ok, Config, _Origins} -> {ok, Config};
        {error, _} = Err -> Err
    end.

-spec from_yaml_with_origins(binary() | charlist()) -> {ok, map(), #{[binary()] => origin()}} | {error, config_error()}.
from_yaml_with_origins(YamlText) ->
    from_yaml_with_origins(YamlText, #{}).

-spec from_yaml_with_origins(binary() | charlist(), options()) -> {ok, map(), #{[binary()] => origin()}} | {error, config_error()}.
from_yaml_with_origins(YamlText, Opts) when is_map(Opts) ->
    MaxBytes = maps:get(max_bytes, Opts, ?DEFAULT_MAX_BYTES),
    MaxDepth = maps:get(max_depth, Opts, ?DEFAULT_MAX_DEPTH),
    EnvOpts = maps:with([env, envfile, args, max_bytes, max_vars, path], Opts),
    case kylix_env:snapshot(EnvOpts) of
        {error, _} = Err -> Err;
        {ok, EnvSnap} ->
            case kylix_yaml:decode(YamlText, #{max_bytes => MaxBytes, max_depth => MaxDepth}) of
                {ok, Doc} -> resolve_document(Doc, EnvSnap, Opts);
                {error, Reason} -> {error, {config_yaml, Reason}}
            end
    end.

%% The placeholders of a document that was read.
-spec resolve_document(config_val(), kylix_env:snapshot(), options()) -> {ok, map(), #{[binary()] => origin()}} | {error, config_error()}.
resolve_document(null, _, _) -> {ok, #{}, #{}};
resolve_document(Doc, EnvSnap, Opts) when is_map(Doc) ->
    Ctx0 = #{
        root => Doc,
        env => EnvSnap,
        max_depth => maps:get(max_depth, Opts, ?DEFAULT_MAX_DEPTH),
        max_expansions => maps:get(max_expansions, Opts, ?DEFAULT_MAX_EXPANSIONS),
        max_value_bytes => maps:get(max_value_bytes, Opts, ?DEFAULT_MAX_VALUE_BYTES),
        expansions => 0,
        cache => #{},
        origins => #{}
    },
    try
        {Resolved, Ctx1} = resolve_map(Doc, [], [], Ctx0),
        {ok, Resolved, maps:get(origins, Ctx1)}
    catch
        throw:{config_err, Reason} -> {error, Reason}
    end;
resolve_document(_, _, _) -> {error, {config_yaml, expected_root_mapping}}.

%% --- The contexts of an application (#251, #252) ---

%% Reads all of the files, opens the stores of -kv (#253), then runs the hooks, in the order of the -configfile, and then publishes
%% all of the values, once. If anything fails nothing is published nor stays open, and the application does not start. The answer is Args without --envfile, that is of here.
%% Called by the main/1 that the compiler makes. A program that calls its own main/1 again stays as it is.
-spec start(module(), [resource()], stores(), [string() | charlist()]) -> [string() | charlist()].
start(App, Resources, Stores, Args) ->
    kylix_context:is_installed(App) orelse publish(App, Resources, Stores, Args),
    without_envfile(Args).

%% For the start/2 of an application of OTP, that may stop and start again: the files are read each time.
-spec restart(module(), [resource()], stores()) -> ok.
restart(App, Resources, Stores) ->
    remove(App),
    publish(App, Resources, Stores, []).

%% What was published goes away, and the stores are closed: for the end of an application, and for tests.
-spec remove(module()) -> ok.
remove(App) ->
    ok = kylix_kv:close(App),
    ok = kylix_context:remove(App),
    ok.

-spec publish(module(), [resource()], stores(), [string() | charlist()]) -> ok.
publish(App, Resources, Stores, Args) ->
    Env = case kylix_env:snapshot(#{args => Args}) of
        {ok, Snapshot} -> Snapshot;
        {error, Why} -> failed("--envfile", Why)
    end,
    Values = [{R, read_resource(App, R, Env)} || R <- Resources],
    Stores === [] orelse opened(App, Stores, [{R, Config} || {#{stores := Of} = R, Value} <- Values, Of =/= none, Config <- [Of(Value)], Config =/= none]),
    try [loaded(R, Value) || {R, Value} <- Values]
    catch error:Why1:Stack ->
        ok = kylix_kv:close(App),
        erlang:raise(error, Why1, Stack)
    end,
    ok = kylix_context:install(App, [{R.name, Value} || {R, Value} <- Values]),
    ok.

-spec opened(module(), stores(), [{resource(), kylix_kv:config()}]) -> ok.
opened(App, Stores, Found) ->
    {Resource, Config} = case Found of [{#{file := File}, Of} | _] -> {unicode:characters_to_binary(File), Of}; [] -> {"-kv", none} end,
    case kylix_kv:open(App, Stores, Config) of
        ok -> ok;
        {error, Why} -> failed(Resource, {store, Why})
    end.

-spec read_resource(module(), resource(), kylix_env:snapshot()) -> dynamic().
read_resource(App, #{file := File, keys := Keys, convert := Convert}, Env) ->
    Name = unicode:characters_to_binary(File),
    maybe
        {ok, Text} ?= read_beside(App, File),
        {ok, Doc} ?= decode_resource(filename:extension(File), Text),
        {ok, Resolved, _} ?= resolve_document(Doc, Env, #{}),
        {ok, Renamed} ?= renamed(Resolved, Keys, []),
        try Convert(Renamed)
        catch error:{badtype, #{path := Path} = Info} -> failed(Name, {invalid, Path, maps:remove(value, maps:remove(path, Info))})
        end
    else
        {error, Reason} -> failed(Name, Reason)
    end.

%% The file is in priv, beside the folder of the modules; while the program is not packed, in the src/main/resources of its project.
-spec read_beside(module(), charlist()) -> {ok, binary()} | {error, config_error()}.
read_beside(App, File) ->
    case code:which(App) of
        Beam when is_list(Beam), Beam =/= [] ->
            Ebin = filename:dirname(filename:absname(Beam)),
            Places = [filename:join([filename:dirname(Ebin), "priv", File]) | in_sources(Ebin, File, 5)],
            case [P || P <- Places, filelib:is_regular(P)] of
                [Found | _] -> read_yaml_file(Found);
                [] -> {error, {config_not_found, App, unicode:characters_to_binary(File)}}
            end;
        _ -> {error, {config_not_found, App, unicode:characters_to_binary(File)}}
    end.

-spec in_sources(charlist(), charlist(), non_neg_integer()) -> [charlist()].
in_sources(_, _, 0) -> [];
in_sources(Dir, File, Left) ->
    Up = filename:dirname(Dir),
    [unicode:characters_to_list(filename:join([Dir, "src", "main", "resources", File])) | (Up =:= Dir ? [] : in_sources(Up, File, Left - 1))].

-spec decode_resource(charlist(), binary()) -> {ok, config_val()} | {error, config_error()}.
decode_resource(~s".json", Text) when byte_size(Text) > ?DEFAULT_MAX_BYTES -> {error, {config_json, too_large}};
decode_resource(~s".json", Text) ->
    Start = fun({Depth, _}) -> Depth < ?DEFAULT_MAX_DEPTH ? {Depth + 1, []} : throw({config_err, max_depth_exceeded}) end,
    Push = fun(Key, Value, {Depth, Pairs}) ->
        lists:keymember(Key, 1, Pairs) andalso throw({config_err, {duplicate_key, Key}}),
        {Depth, [{Key, Value} | Pairs]}
    end,
    try json:decode(Text, {0, []}, #{
        object_start => Start, object_push => Push, object_finish => fun({_, Pairs}, Old) -> {maps:from_list(Pairs), Old} end,
        array_start => Start, array_push => fun(Value, {Depth, Values}) -> {Depth, [Value | Values]} end, array_finish => fun({_, Values}, Old) -> {lists:reverse(Values), Old} end
    }) of
        {Doc, _, Rest} -> string:trim(Rest) =:= "" ? {ok, Doc} : {error, {config_json, more_than_one_value}}
    catch
        throw:{config_err, Reason} -> {error, {config_json, Reason}};
        error:_ -> {error, {config_json, syntax}}
    end;
decode_resource(_, Text) ->
    case kylix_yaml:decode(Text, #{max_bytes => ?DEFAULT_MAX_BYTES, max_depth => ?DEFAULT_MAX_DEPTH}) of
        {ok, Doc} -> {ok, Doc};
        {error, Reason} -> {error, {config_yaml, Reason}}
    end.

%% idle-timeout is idle_timeout in the type, that has the keys as atoms. Both at the same time are one key twice.
-spec renamed(config_val(), keys(), [binary()]) -> {ok, config_val()} | {error, config_error()}.
renamed(Value, none, _) -> {ok, Value};
renamed(Values, {list, Keys}, Path) when is_list(Values) ->
    renamed_all([{integer_to_binary(I), V, V, Keys} || {I, V} <- lists:enumerate(Values)], Path, [], fun(L) -> [V || {_, V} <- L] end);
renamed(Map, {every, Keys}, Path) when is_map(Map) ->
    renamed_all([{K, K, V, Keys} || {K, V} <- maps:to_list(Map)], Path, [], fun(L) -> maps:from_list(L) end);
renamed(Map, Keys, Path) when is_map(Map), is_map(Keys) ->
    Twice = [K || {K, {Name, _}} <- maps:to_list(Keys), K =/= Name, is_map_key(K, Map), is_map_key(Name, Map)],
    case Twice of
        [K | _] -> {error, {duplicate_key, lists:join(".", Path ++ [K]).to_binary()}};
        [] ->
            renamed_all([case Keys of #{K := {Name, Inside}} -> {K, Name, V, Inside}; _ -> {K, K, V, none} end || {K, V} <- maps:to_list(Map)], Path, [], fun(L) -> maps:from_list(L) end)
    end;
renamed(Value, _, _) -> {ok, Value}.

-spec renamed_all([{Key :: binary(), Name :: config_val(), config_val(), keys()}], [binary()], [{config_val(), config_val()}], fun(([{config_val(), config_val()}]) -> config_val())) ->
    {ok, config_val()} | {error, config_error()}.
renamed_all([{Key, Name, Value, Keys} | T], Path, Acc, Finish) ->
    case renamed(Value, Keys, Path ++ [Key]) of
        {ok, New} -> renamed_all(T, Path, [{Name, New} | Acc], Finish);
        {error, _} = Error -> Error
    end;
renamed_all([], _, Acc, Finish) -> {ok, Finish(lists:reverse(Acc))}.

%% What a hook fails with may have what is in the file, so only its kind is told. A text, as error("use KNOTE_DATABASE_URL"), was
%% written for who starts the program, and is told as it is.
-spec loaded(resource(), dynamic()) -> ok.
loaded(#{loaded := none}, _) -> ok;
loaded(#{name := Name, file := File, loaded := Loaded}, Value) ->
    try Loaded(Value) of
        ok -> ok;
        _ -> failed(unicode:characters_to_binary(File), {hook, Name, did_not_return_ok})
    catch
        error:{config_error, _} = Known -> error(Known);
        _:Why -> failed(unicode:characters_to_binary(File), {hook, Name, kind_of_error(Why)})
    end.

-spec kind_of_error(dynamic()) -> atom() | string().
kind_of_error(Why) when is_atom(Why); is_binary(Why) -> Why;
kind_of_error(Why) when is_tuple(Why), tuple_size(Why) > 0, is_atom(element(1, Why)) -> element(1, Why);
kind_of_error(_) -> failed.

-type failure() :: #{resource := string(), reason := config_error(), message := string()}.
-spec failed(string(), config_error()) -> no_return().
failed(Resource, Reason) ->
    error({config_error, #{resource => Resource, reason => Reason, message => format_error(#{resource => Resource, reason => Reason})}}).

%% For who starts the program. It has the path and what was expected there, and never the value.
-spec format_error(#{resource := string(), reason := config_error(), message => string()}) -> string().
format_error(#{resource := Resource, reason := Reason}) ->
    unicode:characters_to_binary([Resource, ": ", said(Reason)]).

-spec said(config_error()) -> iodata().
said({invalid, Path, #{unknown := true}}) -> [path_text(Path), ": there is no such key"];
said({invalid, Path, #{reason := {What, Which}}}) when is_atom(What), is_atom(Which) orelse is_binary(Which) -> [path_text(Path), ": ", io_lib:format("~ts, ~ts", [What, Which])];
said({invalid, Path, #{type := Type}}) -> [path_text(Path), ": expected ", io_lib:format("~ts", [Type])];
said({missing_env_var, Path, Key}) -> [path_text(Path), ": the environment has no ", Key];
said({config_not_found, App, File}) -> ["there is no ", io_lib:format("~tp", [File]), " in the resources of ", atom_to_list(App)];
said({duplicate_key, Key}) -> [Key, ": it is there twice"];
said({store, Why}) -> Why;
said({hook, _, Why}) when is_binary(Why) -> Why;
said({hook, Name, Why}) -> [atom_to_list(Name), ".loaded failed: ", atom_to_list(Why)];
said(Reason) -> io_lib:format("~0tp", [Reason]).

-spec path_text([binary() | atom() | integer()]) -> iodata().
path_text([]) -> "the file";
path_text(Path) -> lists:join(".", [case P of _ when is_atom(P) -> atom_to_binary(P); _ when is_integer(P) -> integer_to_binary(P); _ -> P end || P <- Path]).

%% The other arguments stay as they came.
-spec without_envfile([string() | charlist()]) -> [string() | charlist()].
without_envfile([Arg | Rest]) ->
    case unicode:characters_to_binary(Arg) of
        "--envfile" -> without_envfile(lists:nthtail(min(1, length(Rest)), Rest));
        <<"--envfile=", _/binary>> -> without_envfile(Rest);
        _ -> [Arg | without_envfile(Rest)]
    end;
without_envfile([]) -> [].

%% Redact sensitive paths (declared by application schema) for safe logging/inspection.
-spec redact(map(), [[atom() | binary()]]) -> map().
redact(Config, Paths) when is_map(Config), is_list(Paths) ->
    lists:foldl(fun(Path, Acc) ->
        redact_path(Acc, Path)
    end, Config, Paths).

%% --- Resource loading ---

-spec read_app_yaml(atom(), map()) -> {ok, binary()} | {error, config_error()}.
read_app_yaml(App, Opts) ->
    case maps:find(yaml, Opts) of
        {ok, Bin} when is_binary(Bin) -> {ok, Bin};
        {ok, List} when is_list(List) -> {ok, unicode:characters_to_binary(List)};
        error ->
            case maps:find(file, Opts) of
                {ok, Path} ->
                    read_yaml_file(Path);
                error ->
                    case code:priv_dir(App) of
                        {error, bad_name} ->
                            {error, {config_not_found, App, priv_dir_unavailable}};
                        PrivDir ->
                            Path = filename:join(PrivDir, "application.yaml"),
                            read_yaml_file(Path)
                    end
            end
    end.

-spec read_yaml_file(binary() | charlist()) -> {ok, binary()} | {error, config_error()}.
read_yaml_file(Path) ->
    PathList = case is_binary(Path) of
        true -> unicode:characters_to_list(Path);
        false -> Path
    end,
    case file:read_file(PathList) of
        {ok, Bin} -> {ok, Bin};
        {error, Reason} -> {error, {config_file, unicode:characters_to_binary(PathList), Reason}}
    end.

%% --- Recursive resolution ---

-spec resolve_map(map(), [binary()], [[binary()]], map()) -> {map(), map()}.
resolve_map(Map, Path, Visiting, Ctx0) ->
    lists:foldl(fun({K, V}, {AccMap, CtxAcc}) ->
        ChildPath = Path ++ [K],
        {V1, CtxNext} = resolve_value(V, ChildPath, Visiting, CtxAcc),
        {AccMap#{K => V1}, CtxNext}
    end, {#{}, Ctx0}, maps:to_list(Map)).

-spec resolve_list([config_val()], [binary()], [[binary()]], map()) -> {[config_val()], map()}.
resolve_list(List, Path, Visiting, Ctx0) ->
    {RevItems, Ctx1} = lists:foldl(fun({Idx, Item}, {Acc, CtxAcc}) ->
        ChildPath = Path ++ [integer_to_binary(Idx)],
        {Item1, CtxNext} = resolve_value(Item, ChildPath, Visiting, CtxAcc),
        {[Item1 | Acc], CtxNext}
    end, {[], Ctx0}, lists:enumerate(List)),
    {lists:reverse(RevItems), Ctx1}.

-spec resolve_value(config_val(), [binary()], [[binary()]], map()) -> {config_val(), map()}.
resolve_value(V, Path, Visiting, Ctx) when is_map(V) ->
    resolve_map(V, Path, Visiting, Ctx);
resolve_value(V, Path, Visiting, Ctx) when is_list(V) ->
    resolve_list(V, Path, Visiting, Ctx);
resolve_value(V, Path, Visiting, Ctx) when is_binary(V) ->
    case maps:find(Path, maps:get(cache, Ctx)) of
        {ok, Cached} -> {Cached, Ctx};
        error ->
            {Resolved, Origin, Ctx1} = resolve_string(V, Path, Visiting, Ctx),
            Cache1 = maps:put(Path, Resolved, maps:get(cache, Ctx1)),
            Origins1 = maps:put(Path, Origin, maps:get(origins, Ctx1)),
            {Resolved, Ctx1#{cache => Cache1, origins => Origins1}}
    end;
resolve_value(V, Path, _Visiting, Ctx) ->
    Origins1 = maps:put(Path, literal, maps:get(origins, Ctx)),
    {V, Ctx#{origins => Origins1}}.

%% --- String placeholder parser and evaluator ---
%% Supports:
%%   \${...} or $${...} -> literal "${...}"
%%   ${ENV_VAR}         -> required env/envfile lookup
%%   ${ENV_VAR:default} -> env/envfile with default (default may contain ':' or nested ${...})
%%   ${a.b.c}           -> internal YAML property reference
%%   ${a.b.c:default}   -> internal property reference with fallback default

-spec resolve_string(binary(), [binary()], [[binary()]], map()) -> {binary(), origin(), map()}.
resolve_string(Bin, Path, Visiting, Ctx) ->
    case binary:match(Bin, <<"$">>) of
        nomatch ->
            {Bin, literal, Ctx};
        _ ->
            {PartsRev, OriginsRev, Ctx1} = scan_string(Bin, Path, Visiting, Ctx, [], []),
            Parts = lists:reverse(PartsRev),
            Result = iolist_to_binary(Parts),
            MaxBytes = maps:get(max_value_bytes, Ctx1),
            case byte_size(Result) > MaxBytes of
                true -> throw({config_err, {value_too_large, Path, byte_size(Result), MaxBytes}});
                false -> ok
            end,
            Origin = case lists:reverse(OriginsRev) of
                [] -> literal;
                [Single] -> Single;
                Many -> {interpolated, Many}
            end,
            {Result, Origin, Ctx1}
    end.

-spec scan_string(binary(), [binary()], [[binary()]], map(), [binary()], [origin()]) -> {[binary()], [origin()], map()}.
scan_string(<<>>, _Path, _Visiting, Ctx, Parts, Origins) ->
    {Parts, Origins, Ctx};
scan_string(<<"\\${", Rest/binary>>, Path, Visiting, Ctx, Parts, Origins) ->
    scan_string(Rest, Path, Visiting, Ctx, [<<"${">> | Parts], [literal | Origins]);
scan_string(<<"$${", Rest/binary>>, Path, Visiting, Ctx, Parts, Origins) ->
    scan_string(Rest, Path, Visiting, Ctx, [<<"${">> | Parts], [literal | Origins]);
scan_string(<<"${", Rest/binary>>, Path, Visiting, Ctx, Parts, Origins) ->
    {Expr, After} = take_placeholder_body(Rest, 0, <<>>, Path),
    {Val, Orig, Ctx1} = eval_placeholder(Expr, Path, Visiting, Ctx),
    scan_string(After, Path, Visiting, Ctx1, [Val | Parts], [Orig | Origins]);
scan_string(Bin, Path, Visiting, Ctx, Parts, Origins) ->
    %% Take plain text up to next '\' or '$'
    {Chunk, Rest} = take_plain(Bin, 0),
    scan_string(Rest, Path, Visiting, Ctx, [Chunk | Parts], [literal | Origins]).

-spec take_plain(binary(), non_neg_integer()) -> {binary(), binary()}.
take_plain(Bin, Idx) when Idx >= byte_size(Bin) ->
    {Bin, <<>>};
take_plain(Bin, Idx) ->
    case binary:at(Bin, Idx) of
        $$ when Idx > 0 ->
            {binary:part(Bin, 0, Idx), binary:part(Bin, Idx, byte_size(Bin) - Idx)};
        $\\ when Idx > 0 ->
            {binary:part(Bin, 0, Idx), binary:part(Bin, Idx, byte_size(Bin) - Idx)};
        _ ->
            take_plain(Bin, Idx + 1)
    end.

-spec take_placeholder_body(binary(), non_neg_integer(), binary(), [binary()]) -> {binary(), binary()}.
take_placeholder_body(<<>>, _Depth, _Acc, Path) ->
    throw({config_err, {malformed_placeholder, Path, unclosed}});
take_placeholder_body(<<"${", Rest/binary>>, Depth, Acc, Path) ->
    take_placeholder_body(Rest, Depth + 1, <<Acc/binary, "${">>, Path);
take_placeholder_body(<<"}", Rest/binary>>, 0, Acc, _Path) ->
    {Acc, Rest};
take_placeholder_body(<<"}", Rest/binary>>, Depth, Acc, Path) ->
    take_placeholder_body(Rest, Depth - 1, <<Acc/binary, "}">>, Path);
take_placeholder_body(<<C, Rest/binary>>, Depth, Acc, Path) ->
    take_placeholder_body(Rest, Depth, <<Acc/binary, C>>, Path).

-spec eval_placeholder(binary(), [binary()], [[binary()]], map()) -> {binary(), origin(), map()}.
eval_placeholder(<<>>, Path, _Visiting, _Ctx) ->
    throw({config_err, {malformed_placeholder, Path, empty_name}});
eval_placeholder(Expr, Path, Visiting, Ctx0) ->
    ExpCount = maps:get(expansions, Ctx0) + 1,
    MaxExp = maps:get(max_expansions, Ctx0),
    case ExpCount > MaxExp of
        true -> throw({config_err, {max_expansions_exceeded, Path, MaxExp}});
        false -> ok
    end,
    Ctx = Ctx0#{expansions => ExpCount},
    {Key, HasDefault, DefaultRaw} = split_key_default(Expr),
    case byte_size(Key) =:= 0 of
        true -> throw({config_err, {malformed_placeholder, Path, empty_name}});
        false -> ok
    end,
    case binary:match(Key, <<".">>) of
        nomatch ->
            %% Environment variable lookup (case-sensitive, [A-Za-z_][A-Za-z0-9_]*)
            case kylix_env:is_valid_var_name(Key) of
                false -> throw({config_err, {invalid_placeholder_name, Path, Key}});
                true ->
                    case kylix_env:get(Key, maps:get(env, Ctx)) of
                        {ok, Val, Source} ->
                            %% External value is strictly literal (never re-expanded or re-parsed)
                            {Val, {Source, Key}, Ctx};
                        undefined when HasDefault ->
                            {DefVal, _DefOrig, Ctx1} = resolve_default(DefaultRaw, Path, Visiting, Ctx),
                            {DefVal, {default, Key}, Ctx1};
                        undefined ->
                            throw({config_err, {missing_env_var, Path, Key}})
                    end
            end;
        _ ->
            %% Internal property reference (${a.b.c})
            RefPath = binary:split(Key, <<".">>, [global]),
            case lists:any(fun(Seg) -> byte_size(Seg) =:= 0 end, RefPath) of
                true -> throw({config_err, {invalid_placeholder_name, Path, Key}});
                false -> resolve_property_ref(RefPath, HasDefault, DefaultRaw, Path, Visiting, Ctx)
            end
    end.

-spec split_key_default(binary()) -> {binary(), boolean(), binary()}.
split_key_default(Expr) ->
    case binary:split(Expr, <<":">>) of
        [Key, Default] -> {Key, true, Default};
        [Key] -> {Key, false, <<>>}
    end.

-spec resolve_default(binary(), [binary()], [[binary()]], map()) -> {binary(), origin(), map()}.
resolve_default(DefaultRaw, Path, Visiting, Ctx) ->
    MaxDepth = maps:get(max_depth, Ctx),
    case length(Visiting) >= MaxDepth of
        true -> throw({config_err, {max_depth_exceeded, Path, MaxDepth}});
        false -> resolve_string(DefaultRaw, Path, [Path | Visiting], Ctx)
    end.

-spec resolve_property_ref([binary()], boolean(), binary(), [binary()], [[binary()]], map()) -> {binary(), origin(), map()}.
resolve_property_ref(RefPath, HasDefault, DefaultRaw, FromPath, Visiting, Ctx) ->
    MaxDepth = maps:get(max_depth, Ctx),
    NewVisiting = [FromPath | Visiting],
    case lists:member(RefPath, NewVisiting) of
        true ->
            throw({config_err, {cyclic_reference, FromPath, RefPath}});
        false ->
            case length(NewVisiting) > MaxDepth of
                true -> throw({config_err, {max_depth_exceeded, FromPath, MaxDepth}});
                false ->
                    case lookup_in_root(maps:get(root, Ctx), RefPath) of
                        {ok, RawVal} ->
                            {Resolved, Ctx1} = resolve_value(RawVal, RefPath, NewVisiting, Ctx),
                            case scalar_to_bin(Resolved) of
                                {ok, BinVal} -> {BinVal, {property_ref, RefPath}, Ctx1};
                                error -> throw({config_err, {non_scalar_property_ref, FromPath, RefPath}})
                            end;
                        error when HasDefault ->
                            {DefVal, _DefOrig, Ctx1} = resolve_default(DefaultRaw, FromPath, Visiting, Ctx),
                            {DefVal, {default, iolist_to_binary(lists:join(<<".">>, RefPath))}, Ctx1};
                        error ->
                            throw({config_err, {missing_property_ref, FromPath, RefPath}})
                    end
            end
    end.

-spec lookup_in_root(config_val(), [binary()]) -> {ok, config_val()} | error.
lookup_in_root(Val, []) -> {ok, Val};
lookup_in_root(Map, [K | Rest]) when is_map(Map) ->
    case maps:find(K, Map) of
        {ok, Sub} -> lookup_in_root(Sub, Rest);
        error -> error
    end;
lookup_in_root(_, _) -> error.

-spec scalar_to_bin(config_val()) -> {ok, binary()} | error.
scalar_to_bin(V) when is_binary(V) -> {ok, V};
scalar_to_bin(V) when is_integer(V) -> {ok, integer_to_binary(V)};
scalar_to_bin(V) when is_float(V) -> {ok, float_to_binary(V, [short])};
scalar_to_bin(true) -> {ok, <<"true">>};
scalar_to_bin(false) -> {ok, <<"false">>};
scalar_to_bin(_) -> error.

%% --- Redaction ---

-spec redact_path(map(), [atom() | binary()]) -> map().
redact_path(Map, []) -> Map;
redact_path(Map, [Key]) when is_map(Map) ->
    case find_matching_key(Map, Key) of
        {ok, RealKey} -> Map#{RealKey := <<"***REDACTED***">>};
        error -> Map
    end;
redact_path(Map, [Key | Rest]) when is_map(Map) ->
    case find_matching_key(Map, Key) of
        {ok, RealKey} ->
            case maps:get(RealKey, Map) of
                Sub when is_map(Sub) -> Map#{RealKey := redact_path(Sub, Rest)};
                _ -> Map
            end;
        error -> Map
    end;
redact_path(Other, _) -> Other.

-spec find_matching_key(map(), atom() | binary()) -> {ok, atom() | binary()} | error.
find_matching_key(Map, Key) ->
    case maps:is_key(Key, Map) of
        true -> {ok, Key};
        false ->
            Alt = case Key of
                A when is_atom(A) -> atom_to_binary(A, utf8);
                B when is_binary(B) ->
                    try binary_to_existing_atom(B, utf8) catch error:_ -> none end
            end,
            case Alt =/= none andalso maps:is_key(Alt, Map) of
                true -> {ok, Alt};
                false -> error
            end
    end.
