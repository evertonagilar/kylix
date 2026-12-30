%% Safe bounded JSON document/file/glob Query Provider (RFC #181).
%%
%% Leaves OTP's `json` module completely untouched while exposing:
%% - `decode/1`, `encode/1`, `read/1`, `read_docs/1,2`
%% - `file/1,2`, `files/1,2` returning typed `kylix_query_provider:source_descriptor()`
%%   values usable directly in eager `[from D in kylix_json:file("...") ...]` and
%%   lazy `lazy from D in kylix_json:file("...") ...` queries with automatic `#152`
%%   binary-key dot access.
-module(kylix_json).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).

-export([
    decode/1, encode/1, read/1, read_docs/1, read_docs/2,
    file/1, file/2, files/1, files/2,
    %% kylix_query_provider callbacks
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks
    open/1, pull/1, message/2, close/1
]).

-define(DEFAULT_MAX_BYTES, 16777216). %% 16 MiB

-spec decode(binary()) -> {ok, term()} | {error, term()}.
decode(Bin) when is_binary(Bin) ->
    try {ok, json:decode(Bin)}
    catch _:Reason -> {error, {json, Reason}}
    end.

-spec encode(term()) -> binary().
encode(Val) ->
    iolist_to_binary(json:encode(Val)).

-spec read(file:filename_all()) -> {ok, term()} | {error, term()}.
read(Path) ->
    case file:read_file(Path) of
        {ok, Bin} -> decode(Bin);
        {error, Reason} -> {error, {file, Path, Reason}}
    end.

-spec read_docs(file:filename_all()) -> {ok, [term()]} | {error, term()}.
read_docs(Path) -> read_docs(Path, #{}).

-spec read_docs(file:filename_all(), map()) -> {ok, [term()]} | {error, term()}.
read_docs(Path, Opts) when is_map(Opts) ->
    MaxBytes = Opts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
    case file:read_file_info(Path) of
        {ok, Info} ->
            Size = element(2, Info),
            case is_integer(Size) andalso Size > MaxBytes of
                true -> {error, {json_limit, Path, max_bytes, MaxBytes}};
                false ->
                    case file:read_file(Path) of
                        {ok, Bin} ->
                            case decode(Bin) of
                                {ok, Val} when is_list(Val) ->
                                    case Opts?.array_as_rows ?? true of
                                        true -> {ok, Val};
                                        false -> {ok, [Val]}
                                    end;
                                {ok, Val} -> {ok, [Val]};
                                {error, Reason} -> {error, {json, Path, Reason}}
                            end;
                        {error, Reason} -> {error, {file, Path, Reason}}
                    end
            end;
        {error, Reason} ->
            {error, {file, Path, Reason}}
    end.

%% --- Query source descriptors (lazy; no I/O until execution) ---

-spec file(file:filename_all()) -> kylix_query_provider:source_descriptor().
file(Path) -> file(Path, #{}).

-spec file(file:filename_all(), map()) -> kylix_query_provider:source_descriptor().
file(Path, Opts) when is_map(Opts) ->
    BinPath = to_bin_path(Path),
    kylix_query_provider:source(?MODULE, {file, BinPath, Opts}, #{
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => ordered,
        policy => Opts?.policy ?? #{},
        name => BinPath
    }).

-spec files(file:filename_all()) -> kylix_query_provider:source_descriptor().
files(Pattern) -> files(Pattern, #{}).

-spec files(file:filename_all(), map()) -> kylix_query_provider:source_descriptor().
files(Pattern, Opts) when is_map(Opts) ->
    BinPat = to_bin_path(Pattern),
    kylix_query_provider:source(?MODULE, {files, BinPat, Opts}, #{
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => ordered,
        policy => Opts?.policy ?? #{},
        name => BinPat
    }).

%% --- kylix_query_provider callbacks ---

-spec describe(kylix_query_provider:source_descriptor(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:source_metadata()}.
describe(Src, _Context) ->
    {ok, #{
        name => Src.name,
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => ordered,
        estimated_cardinality => unknown,
        remote => false,
        dialect => json
    }}.

-spec capabilities(kylix_query_provider:source_metadata()) -> kylix_query_provider:capabilities().
capabilities(_Meta) ->
    kylix_query_provider:default_capabilities().

-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:physical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}.
plan(Src, LogicalOps, _Context) ->
    {ok, Src, LogicalOps, #{ordered => true, distinct => false, bounded => true}}.

-spec execute(kylix_query_provider:physical_plan(), [term()], kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()}.
execute(Src, _BoundParams, _Context) ->
    {ok, [{?MODULE, kylix_query_provider:args_of(Src)}]}.

%% --- kylix_stream callbacks ---

-record state {
    files: [binary] = [],
    pending: [term] = [],
    opts: map = #{}
}.

-spec open({'file' | 'files', binary(), map()}) -> {ok, #state{}} | {error, term()}.
open({file, Path, Opts}) ->
    {ok, #state{files = [Path], opts = Opts}};
open({files, Pattern, Opts}) ->
    case kylix_yaml:expand_glob(Pattern, Opts#{extensions => Opts?.extensions ?? [<<".json">>]}) of
        {ok, Paths} -> {ok, #state{files = Paths, opts = Opts}};
        {error, _} = Err -> Err
    end.

-spec pull(#state{}) -> kylix_stream:answer().
pull(#state{pending = [Doc | Rest]} = S) ->
    {items, [Doc], S#state{pending = Rest}};
pull(#state{files = []}) ->
    done;
pull(#state{files = [Path | RestFiles], opts = Opts} = S) ->
    case read_docs(Path, Opts) of
        {ok, []} -> pull(S#state{files = RestFiles});
        {ok, Docs} ->
            Out = case Opts?.provenance ?? false of
                true -> [#{doc => D, path => Path, index => I} || {I, D} <- lists:enumerate(Docs)];
                false -> Docs
            end,
            [First | Tail] = Out,
            {items, [First], S#state{files = RestFiles, pending = Tail}};
        {error, _} = Err -> Err
    end.

-spec message(term(), #state{}) -> ignore.
message(_, _) -> ignore.

-spec close(#state{}) -> ok.
close(_) -> ok.

to_bin_path(P) when is_binary(P) -> P;
to_bin_path(P) when is_list(P) -> unicode:characters_to_binary(P).
