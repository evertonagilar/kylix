%% Safe bounded RFC 4180 CSV decoder and file/glob Query Provider (RFC #181 Stage E).
%%
%% Implements both `kylix_query_provider` and `kylix_stream` behaviours:
%% - `decode/1,2` and `read/1,2` return rows as UTF-8 binary-keyed maps (when `headers => true`,
%%   the default) or lists of binary fields (when `headers => false`).
%% - `file/1,2` and `files/1,2` return lazy query source descriptors usable directly in
%%   `[from R in kylix_csv:file("pods.csv") ...]` and `lazy from ...` with automatic `#152`
%%   binary-key dot access.
%%
%% Security bounds:
%% - UTF-8 binary keys only (never creates atoms from CSV headers).
%% - Enforces `max_bytes`, `max_rows`, and `max_files`.
%% - Glob traversal reuses `kylix_yaml:expand_glob/2` (deterministic, shell-free, symlink-safe).
-module(kylix_csv).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).

-export([
    decode/1, decode/2,
    read/1, read/2,
    file/1, file/2,
    files/1, files/2,
    %% kylix_query_provider callbacks
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks
    open/1, pull/1, message/2, close/1
]).

-export_type([options/0, row/0]).

-type row() :: #{binary() => binary() | integer() | float() | null} | [binary() | integer() | float() | null].
-type options() :: #{
    delimiter => byte(),
    headers => boolean(),
    parse_numbers => boolean(),
    max_bytes => pos_integer(),
    max_rows => pos_integer(),
    max_files => pos_integer(),
    follow_symlinks => boolean(),
    extensions => [binary()],
    provenance => boolean(),
    policy => kylix_query_provider:policy()
}.

-define(DEFAULT_MAX_BYTES, 16777216). %% 16 MiB
-define(DEFAULT_MAX_ROWS, 100000).

%% --- Public document API ---

-type csv_error() :: atom() | tuple().
-type csv_param() :: atom() | number() | binary() | charlist() | boolean() | [csv_param()] | map().
-spec decode(binary() | charlist()) -> {ok, [row()]} | {error, csv_error()}.
decode(Text) -> decode(Text, #{}).

-spec decode(binary() | charlist(), options()) -> {ok, [row()]} | {error, csv_error()}.
decode(Text, Opts) when is_list(Text) ->
    decode(unicode:characters_to_binary(Text), Opts);
decode(Bin, Opts) when is_binary(Bin), is_map(Opts) ->
    MaxBytes = Opts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
    MaxRows = Opts?.max_rows ?? ?DEFAULT_MAX_ROWS,
    Delim = Opts?.delimiter ?? $,,
    UseHeaders = Opts?.headers ?? true,
    ParseNums = Opts?.parse_numbers ?? false,
    case byte_size(Bin) > MaxBytes of
        true -> {error, {csv_limit, max_bytes, MaxBytes}};
        false ->
            CleanBin = strip_bom(Bin),
            case CleanBin of
                <<>> -> {ok, []};
                _ ->
                    case parse_records(CleanBin, Delim, MaxRows, 1) of
                        {ok, []} -> {ok, []};
                        {ok, [Header | Data]} when UseHeaders ->
                            Rows = rows_from_header(Header, Data, ParseNums, 2, []),
                            {ok, Rows};
                        {ok, All} ->
                            Rows = ParseNums ? [[coerce_val(F) || F <- R] || R <- All] : All,
                            {ok, Rows};
                        {error, _} = Err -> Err
                    end
            end
    end.

-spec read(file:filename_all()) -> {ok, [row()]} | {error, csv_error()}.
read(Path) -> read(Path, #{}).

-spec read(file:filename_all(), options()) -> {ok, [row()]} | {error, csv_error()}.
read(Path, Opts) when is_map(Opts) ->
    MaxBytes = Opts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
    case file:read_file_info(Path) of
        {ok, Info} ->
            Size = element(2, Info),
            case is_integer(Size) andalso Size > MaxBytes of
                true -> {error, {csv_limit, Path, max_bytes, MaxBytes}};
                false ->
                    case file:read_file(Path) of
                        {ok, Bin} ->
                            case decode(Bin, Opts) of
                                {ok, Rows} -> {ok, Rows};
                                {error, {csv, Ln, Msg}} -> {error, {csv, Path, Ln, Msg}};
                                {error, {csv_limit, K, Lim}} -> {error, {csv_limit, Path, K, Lim}};
                                {error, Reason} -> {error, {csv, Path, Reason}}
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

-spec file(file:filename_all(), options()) -> kylix_query_provider:source_descriptor().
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

-spec files(file:filename_all(), options()) -> kylix_query_provider:source_descriptor().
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
        dialect => csv
    }}.

-spec capabilities(kylix_query_provider:source_metadata()) -> kylix_query_provider:capabilities().
capabilities(_Meta) ->
    kylix_query_provider:default_capabilities().

-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:physical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}.
plan(Src, LogicalOps, _Context) ->
    {ok, Src, LogicalOps, #{ordered => true, distinct => false, bounded => true}}.

-spec execute(kylix_query_provider:physical_plan(), [csv_param()], kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()}.
execute(Src, _BoundParams, _Context) ->
    {ok, [{?MODULE, kylix_query_provider:args_of(Src)}]}.

%% --- kylix_stream callbacks ---

-record state {
    files: [binary] = [],
    pending: [row] = [],
    opts: map = #{}
}.

-spec open({'file' | 'files', binary(), options()}) -> {ok, #state{}} | {error, csv_error()}.
open({file, Path, Opts}) ->
    {ok, #state{files = [Path], opts = Opts}};
open({files, Pattern, Opts}) ->
    case kylix_yaml:expand_glob(Pattern, Opts#{extensions => Opts?.extensions ?? [<<".csv">>]}) of
        {ok, Paths} -> {ok, #state{files = Paths, opts = Opts}};
        {error, _} = Err -> Err
    end.

-spec pull(#state{}) -> kylix_stream:answer().
pull(#state{pending = [Row | Rest]} = S) ->
    {items, [Row], S#state{pending = Rest}};
pull(#state{files = []}) ->
    done;
pull(#state{files = [Path | RestFiles], opts = Opts} = S) ->
    case read(Path, Opts) of
        {ok, []} -> pull(S#state{files = RestFiles});
        {ok, Rows} ->
            Out = case Opts?.provenance ?? false of
                true -> [#{row => R, path => Path, index => I} || {I, R} <- lists:enumerate(Rows)];
                false -> Rows
            end,
            [First | Tail] = Out,
            {items, [First], S#state{files = RestFiles, pending = Tail}};
        {error, _} = Err -> Err
    end.

-spec message(csv_param() | tuple(), #state{}) -> ignore.
message(_, _) -> ignore.

-spec close(#state{}) -> ok.
close(_) -> ok.

%% --- RFC 4180 CSV parser internals ---

-spec strip_bom(binary()) -> binary().
strip_bom(<<16#EF, 16#BB, 16#BF, Rest/binary>>) -> Rest;
strip_bom(B) -> B.

-spec parse_records(binary(), byte(), non_neg_integer(), pos_integer()) -> {ok, [[binary()]]} | {error, {atom(), atom() | pos_integer(), integer() | string()}}.
parse_records(Bin, Delim, MaxRows, LineNo) ->
    parse_records(Bin, Delim, MaxRows, LineNo, 0, []).

-spec parse_records(binary(), byte(), non_neg_integer(), pos_integer(), non_neg_integer(), [[binary()]]) -> {ok, [[binary()]]} | {error, {atom(), atom() | pos_integer(), integer() | string()}}.
parse_records(<<>>, _Delim, _MaxRows, _LineNo, _Count, Acc) ->
    {ok, lists:reverse(Acc)};
parse_records(Bin, Delim, MaxRows, LineNo, Count, Acc) ->
    case parse_record(Bin, Delim, LineNo, []) of
        {ok, Fields, Rest, NextLine} ->
            case Count >= MaxRows of
                true -> {error, {csv_limit, max_rows, MaxRows}};
                false -> parse_records(Rest, Delim, MaxRows, NextLine, Count + 1, [Fields | Acc])
            end;
        {error, _} = Err -> Err
    end.

-spec parse_record(binary(), byte(), pos_integer(), [binary()]) -> {ok, [binary()], binary(), pos_integer()} | {error, {csv, pos_integer(), string()}}.
parse_record(Bin, Delim, LineNo, Acc) ->
    case Bin of
        <<$", Rest/binary>> ->
            case parse_quoted(Rest, LineNo, []) of
                {ok, Field, After, NextLine} ->
                    after_field(After, Delim, NextLine, [Field | Acc]);
                {error, _} = Err -> Err
            end;
        _ ->
            {Field, After, NextLine} = parse_unquoted(Bin, Delim, LineNo, []),
            after_field(After, Delim, NextLine, [Field | Acc])
    end.

-spec after_field(binary(), byte(), pos_integer(), [binary()]) -> {ok, [binary()], binary(), pos_integer()} | {error, {csv, pos_integer(), string()}}.
after_field(<<>>, _Delim, LineNo, Acc) ->
    {ok, lists:reverse(Acc), <<>>, LineNo};
after_field(<<C, Rest/binary>>, Delim, LineNo, Acc) when C === Delim ->
    parse_record(Rest, Delim, LineNo, Acc);
after_field(<<"\r\n", Rest/binary>>, _Delim, LineNo, Acc) ->
    {ok, lists:reverse(Acc), Rest, LineNo + 1};
after_field(<<"\n", Rest/binary>>, _Delim, LineNo, Acc) ->
    {ok, lists:reverse(Acc), Rest, LineNo + 1};
after_field(<<"\r", Rest/binary>>, _Delim, LineNo, Acc) ->
    {ok, lists:reverse(Acc), Rest, LineNo + 1};
after_field(_Other, _Delim, LineNo, _Acc) ->
    {error, {csv, LineNo, "unexpected character after quoted field"}}.

-spec parse_quoted(binary(), pos_integer(), iodata()) -> {ok, binary(), binary(), pos_integer()} | {error, {csv, pos_integer(), string()}}.
parse_quoted(<<>>, LineNo, _Acc) ->
    {error, {csv, LineNo, "unterminated quoted field"}};
parse_quoted(<<"\"\"", Rest/binary>>, LineNo, Acc) ->
    parse_quoted(Rest, LineNo, [$" | Acc]);
parse_quoted(<<$", Rest/binary>>, LineNo, Acc) ->
    {ok, iolist_to_binary(lists:reverse(Acc)), Rest, LineNo};
parse_quoted(<<"\r\n", Rest/binary>>, LineNo, Acc) ->
    parse_quoted(Rest, LineNo + 1, [<<"\r\n">> | Acc]);
parse_quoted(<<"\n", Rest/binary>>, LineNo, Acc) ->
    parse_quoted(Rest, LineNo + 1, [$\n | Acc]);
parse_quoted(<<C, Rest/binary>>, LineNo, Acc) ->
    parse_quoted(Rest, LineNo, [C | Acc]).

-spec parse_unquoted(binary(), byte(), pos_integer(), [byte()]) -> {binary(), binary(), pos_integer()}.
parse_unquoted(<<>>, _Delim, LineNo, Acc) ->
    {iolist_to_binary(lists:reverse(Acc)), <<>>, LineNo};
parse_unquoted(<<C, _/binary>> = Bin, Delim, LineNo, Acc) when C === Delim ->
    {iolist_to_binary(lists:reverse(Acc)), Bin, LineNo};
parse_unquoted(<<"\r\n", _/binary>> = Bin, _Delim, LineNo, Acc) ->
    {iolist_to_binary(lists:reverse(Acc)), Bin, LineNo};
parse_unquoted(<<"\n", _/binary>> = Bin, _Delim, LineNo, Acc) ->
    {iolist_to_binary(lists:reverse(Acc)), Bin, LineNo};
parse_unquoted(<<"\r", _/binary>> = Bin, _Delim, LineNo, Acc) ->
    {iolist_to_binary(lists:reverse(Acc)), Bin, LineNo};
parse_unquoted(<<C, Rest/binary>>, Delim, LineNo, Acc) ->
    parse_unquoted(Rest, Delim, LineNo, [C | Acc]).

-spec rows_from_header([binary()], [[binary()]], boolean(), pos_integer(), [#{binary() => binary() | integer() | float() | null}]) -> [#{binary() => binary() | integer() | float() | null}].
rows_from_header(_Header, [], _ParseNums, _LineNo, Acc) ->
    lists:reverse(Acc);
rows_from_header(Header, [Row | Rest], ParseNums, LineNo, Acc) ->
    Map = zip_row(Header, Row, ParseNums, #{}),
    rows_from_header(Header, Rest, ParseNums, LineNo + 1, [Map | Acc]).

-spec zip_row([binary()], [binary()], boolean(), #{binary() => binary() | integer() | float() | null}) -> #{binary() => binary() | integer() | float() | null}.
zip_row([], _Vals, _ParseNums, Acc) -> Acc;
zip_row([K | Ks], [], ParseNums, Acc) ->
    zip_row(Ks, [], ParseNums, Acc#{K => null});
zip_row([K | Ks], [V | Vs], ParseNums, Acc) ->
    Val = ParseNums ? coerce_val(V) : V,
    zip_row(Ks, Vs, ParseNums, Acc#{K => Val}).

-spec coerce_val(binary()) -> binary() | integer() | float() | null.
coerce_val(<<>>) -> null;
coerce_val(Bin) ->
    try binary_to_integer(Bin) of
        I -> I
    catch _:_ ->
        try binary_to_float(Bin) of
            F -> F
        catch _:_ -> Bin
        end
    end.

-spec to_bin_path(binary() | charlist()) -> binary().
to_bin_path(P) when is_binary(P) -> P;
to_bin_path(P) when is_list(P) -> unicode:characters_to_binary(P).
