%% Process environment snapshot, optional YAML envfile loader, and --envfile CLI helper (RFC #182).
%%
%% Precedence:
%%   1. Process environment (os:getenv() snapshot, or injected map for pure tests)
%%   2. Optional YAML envfile (flat string -> string map, never shell-evaluated)
%%   3. Absent (undefined)
%%
%% Security:
%% - Never mutates process environment via os:putenv/2.
%% - Rejects duplicate keys, unsafe tags, multi-doc YAML, nested maps/lists, null,
%%   and non-string values in envfile (preserving values like "00123").
%% - Enforces max_bytes and max_vars limits.
-module(kylix_env).

-export([
    snapshot/0, snapshot/1,
    parse_envfile/1, parse_envfile/2,
    decode_envfile/1, decode_envfile/2,
    parse_args/1,
    get/2,
    get_value/2, get_value/3,
    is_valid_var_name/1
]).

-export_type([source/0, snapshot/0, options/0, env_error/0]).

-enum source { environment, envfile }.
-type env_error() ::
    {envfile, atom()}
    | {envfile, binary(), atom() | tuple()}
    | {cli, duplicate_envfile | empty_envfile_path | missing_envfile_path}.
-type snapshot :: #{
    env := #{string() => string()},
    envfile := #{string() => string()},
    envfile_path := string | none
}.
-type options :: #{
    env => #{string() => string()},
    envfile => string | charlist | none,
    args => [string | charlist],
    max_bytes => pos_integer,
    max_vars => pos_integer,
    path => string
}.

-define(DEFAULT_MAX_BYTES, 1048576). %% 1 MiB
-define(DEFAULT_MAX_VARS, 4096).

%% --- Public API ---

-spec snapshot() -> {ok, snapshot()} | {error, env_error()}.
snapshot() ->
    snapshot(#{}).

-spec snapshot(options()) -> {ok, snapshot()} | {error, env_error()}.
snapshot(Opts) when is_map(Opts) ->
    EnvMap = case maps:find(env, Opts) of
        {ok, M} when is_map(M) -> normalize_env_map(M);
        error -> read_os_env()
    end,
    case resolve_envfile_path(Opts) of
        {error, _} = Err -> Err;
        {ok, none} ->
            {ok, #{env => EnvMap, envfile => #{}, envfile_path => none}};
        {ok, Path} ->
            case parse_envfile(Path, Opts) of
                {ok, FileMap} ->
                    {ok, #{env => EnvMap, envfile => FileMap, envfile_path => to_bin(Path)}};
                {error, _} = Err -> Err
            end
    end.

-spec get(string(), snapshot()) -> {ok, string(), source()} | undefined.
get(Name, #{env := Env, envfile := EnvFile}) when is_binary(Name) ->
    case maps:find(Name, Env) of
        {ok, Val} -> {ok, Val, environment};
        error ->
            case maps:find(Name, EnvFile) of
                {ok, Val} -> {ok, Val, envfile};
                error -> undefined
            end
    end.

-spec get_value(string(), snapshot()) -> string() | undefined.
get_value(Name, Snap) ->
    get_value(Name, Snap, undefined).

-spec get_value(string(), snapshot(), T) -> string() | T.
get_value(Name, Snap, Default) ->
    case get(Name, Snap) of
        {ok, Val, _} -> Val;
        undefined -> Default
    end.

%% Parse --envfile=PATH or --envfile PATH from CLI arguments.
%% Rejects duplicate --envfile flags, empty paths, or missing values.
-spec parse_args([string() | charlist()]) -> {ok, {string() | none, [string()]}} | {error, env_error()}.
parse_args(Args) when is_list(Args) ->
    parse_args_loop([to_bin(A) || A <- Args], none, []).

-spec parse_envfile(string() | charlist()) -> {ok, #{string() => string()}} | {error, env_error()}.
parse_envfile(Path) ->
    parse_envfile(Path, #{}).

-spec parse_envfile(string() | charlist(), map()) -> {ok, #{string() => string()}} | {error, env_error()}.
parse_envfile(Path, Opts) ->
    PathBin = to_bin(Path),
    case byte_size(PathBin) =:= 0 of
        true -> {error, {envfile, empty_path}};
        false ->
            MaxBytes = maps:get(max_bytes, Opts, ?DEFAULT_MAX_BYTES),
            PathList = unicode:characters_to_list(PathBin),
            case file:read_file(PathList) of
                {ok, Bin} when byte_size(Bin) > MaxBytes ->
                    {error, {envfile, PathBin, {too_large, byte_size(Bin), MaxBytes}}};
                {ok, Bin} ->
                    decode_envfile(Bin, Opts#{path => PathBin});
                {error, Reason} ->
                    {error, {envfile, PathBin, {read_failed, Reason}}}
            end
    end.

-spec decode_envfile(binary() | charlist()) -> {ok, #{string() => string()}} | {error, env_error()}.
decode_envfile(Text) ->
    decode_envfile(Text, #{}).

-spec decode_envfile(binary() | charlist(), map()) -> {ok, #{string() => string()}} | {error, env_error()}.
decode_envfile(Text, Opts) ->
    PathBin = maps:get(path, Opts, <<"<envfile>">>),
    MaxBytes = maps:get(max_bytes, Opts, ?DEFAULT_MAX_BYTES),
    MaxVars = maps:get(max_vars, Opts, ?DEFAULT_MAX_VARS),
    case kylix_yaml:decode(Text, #{max_bytes => MaxBytes, max_depth => 2}) of
        {ok, null} ->
            {ok, #{}};
        {ok, Doc} when is_map(Doc) ->
            case map_size(Doc) > MaxVars of
                true -> {error, {envfile, PathBin, {too_many_vars, map_size(Doc), MaxVars}}};
                false -> validate_envfile_entries(maps:to_list(Doc), PathBin, #{})
            end;
        {ok, _Other} ->
            {error, {envfile, PathBin, expected_flat_mapping}};
        {error, Reason} ->
            {error, {envfile, PathBin, Reason}}
    end.

-spec is_valid_var_name(binary()) -> boolean().
is_valid_var_name(<<C, Rest/binary>>) when (C >= $A andalso C =< $Z) orelse (C >= $a andalso C =< $z) orelse C =:= $_ ->
    is_valid_var_rest(Rest);
is_valid_var_name(_) -> false.

%% --- Internal helpers ---

-spec is_valid_var_rest(binary()) -> boolean().
is_valid_var_rest(<<>>) -> true;
is_valid_var_rest(<<C, Rest/binary>>) when (C >= $A andalso C =< $Z) orelse (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9) orelse C =:= $_ ->
    is_valid_var_rest(Rest);
is_valid_var_rest(_) -> false.

-spec validate_envfile_entries([{K, V}], binary(), #{binary() => binary()}) -> {ok, #{binary() => binary()}} | {error, env_error()} when K :: term(), V :: term().
validate_envfile_entries([], _, Acc) -> {ok, Acc};
validate_envfile_entries([{K, V} | Rest], PathBin, Acc) ->
    case is_binary(K) andalso is_valid_var_name(K) of
        false ->
            {error, {envfile, PathBin, {invalid_var_name, K}}};
        true ->
            case is_binary(V) of
                true ->
                    validate_envfile_entries(Rest, PathBin, Acc#{K => V});
                false ->
                    {error, {envfile, PathBin, {non_string_value, K}}}
            end
    end.

-spec resolve_envfile_path(map()) -> {ok, string() | none} | {error, env_error()}.
resolve_envfile_path(Opts) ->
    FromOpt = maps:get(envfile, Opts, none),
    FromArgs = case maps:find(args, Opts) of
        {ok, Args} ->
            case parse_args(Args) of
                {ok, {P, _}} -> {ok, P};
                {error, _} = Err -> Err
            end;
        error -> {ok, none}
    end,
    case {FromOpt, FromArgs} of
        {_, {error, _} = Err1} -> Err1;
        {none, {ok, P1}} -> {ok, P1};
        {P2, {ok, none}} -> {ok, to_bin(P2)};
        {_, {ok, _}} -> {error, {envfile, duplicate_envfile}}
    end.

-spec parse_args_loop([binary()], binary() | none, [binary()]) -> {ok, {binary() | none, [binary()]}} | {error, env_error()}.
parse_args_loop([], Found, Acc) ->
    {ok, {Found, lists:reverse(Acc)}};
parse_args_loop([<<"--envfile=", Path/binary>> | Rest], Found, Acc) ->
    case Found =/= none of
        true -> {error, {cli, duplicate_envfile}};
        false ->
            case byte_size(Path) =:= 0 of
                true -> {error, {cli, empty_envfile_path}};
                false -> parse_args_loop(Rest, Path, Acc)
            end
    end;
parse_args_loop([<<"--envfile">>], _Found, _Acc) ->
    {error, {cli, missing_envfile_path}};
parse_args_loop([<<"--envfile">>, Path | Rest], Found, Acc) ->
    case Found =/= none of
        true -> {error, {cli, duplicate_envfile}};
        false ->
            case byte_size(Path) =:= 0 orelse binary:part(Path, 0, 1) =:= <<"-">> of
                true -> {error, {cli, empty_envfile_path}};
                false -> parse_args_loop(Rest, Path, Acc)
            end
    end;
parse_args_loop([Arg | Rest], Found, Acc) ->
    parse_args_loop(Rest, Found, [Arg | Acc]).

-spec read_os_env() -> #{binary() => binary()}.
read_os_env() ->
    lists:foldl(fun(Entry, Acc) ->
        Bin = unicode:characters_to_binary(Entry),
        case binary:split(Bin, <<"=">>) of
            [K, V] -> Acc#{K => V};
            _ -> Acc
        end
    end, #{}, os:getenv()).

-spec normalize_env_map(map()) -> #{binary() => binary()}.
normalize_env_map(M) ->
    maps:from_list([{to_bin(K), to_bin(V)} || {K, V} <- maps:to_list(M)]).

-spec to_bin(binary() | charlist()) -> binary().
to_bin(B) when is_binary(B) -> B;
to_bin(L) when is_list(L) -> unicode:characters_to_binary(L).
