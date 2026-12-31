%% Kylix Config: externalized application configuration via application.yaml,
%% process environment variables, optional YAML envfile, and ${...} placeholders (RFC #182).
%%
%% Idiomatic usage with Typed Properties (#185):
%%   Config = kylix_config:load(knote) as application_config(),
%%   Port = Config.server.port.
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
    redact/2
]).

-export_type([origin/0, options/0]).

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
    MaxExp = maps:get(max_expansions, Opts, ?DEFAULT_MAX_EXPANSIONS),
    MaxValBytes = maps:get(max_value_bytes, Opts, ?DEFAULT_MAX_VALUE_BYTES),
    EnvOpts = maps:with([env, envfile, args, max_bytes, max_vars, path], Opts),
    case kylix_env:snapshot(EnvOpts) of
        {error, _} = Err -> Err;
        {ok, EnvSnap} ->
            case kylix_yaml:decode(YamlText, #{max_bytes => MaxBytes, max_depth => MaxDepth}) of
                {ok, null} ->
                    {ok, #{}, #{}};
                {ok, Doc} when is_map(Doc) ->
                    Ctx0 = #{
                        root => Doc,
                        env => EnvSnap,
                        max_depth => MaxDepth,
                        max_expansions => MaxExp,
                        max_value_bytes => MaxValBytes,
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
                {ok, _Other} ->
                    {error, {config_yaml, expected_root_mapping}};
                {error, Reason} ->
                    {error, {config_yaml, Reason}}
            end
    end.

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
