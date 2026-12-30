%% Safe bounded YAML decoder and multi-document file/glob Query Provider (RFC #181).
%%
%% Implements both `kylix_query_provider` and `kylix_stream` behaviours:
%% - `decode/1`, `decode_all/1`, `read/1`, `read_all/1` decode YAML into JSON-compatible values.
%% - `file/1,2`, `files/1,2` return lazy query source descriptors usable in both
%%   `[from D in kylix_yaml:files("manifests/**/*.yaml") ...]` and `lazy from ...`.
%%
%% Security bounds (RFC #181 §8.3):
%% - UTF-8 binary keys only (never creates atoms from document keys).
%% - Rejects duplicate mapping keys, unsafe custom tags, and malformed syntax with line numbers.
%% - Enforces `max_bytes`, `max_docs`, `max_depth`, and `max_files`.
%% - Glob traversal is deterministic, shell-free, and guards against symlink cycles.
-module(kylix_yaml).
-behaviour(kylix_query_provider).
-behaviour(kylix_stream).

-export([
    decode/1, decode/2,
    decode_all/1, decode_all/2,
    read/1, read/2,
    read_all/1, read_all/2,
    file/1, file/2,
    files/1, files/2,
    expand_glob/2,
    %% kylix_query_provider callbacks
    describe/2, capabilities/1, plan/3, execute/3,
    %% kylix_stream callbacks
    open/1, pull/1, message/2, close/1
]).

-export_type([yaml_val/0, options/0]).

-type yaml_val :: map | [yaml_val] | binary | integer | float | boolean | null.
-type options :: #{
    max_bytes => pos_integer,
    max_docs => pos_integer,
    max_depth => pos_integer,
    max_files => pos_integer,
    follow_symlinks => boolean,
    extensions => [binary],
    provenance => boolean,
    policy => kylix_query_provider:policy()
}.

-define(DEFAULT_MAX_BYTES, 16777216). %% 16 MiB
-define(DEFAULT_MAX_DOCS, 10000).
-define(DEFAULT_MAX_DEPTH, 64).
-define(DEFAULT_MAX_FILES, 10000).

-grammar(flow, {
    value      <- _ V:node _ => V ;
    node       <- flow_map / flow_list / dquote / squote / bare_val ;

    flow_list  <- "[" _ Es:list_elems? _ "]" => case Es of undefined -> []; L -> L end ;
    list_elems <- H:node T:(_ "," _ V:node => V)* _ ","? => [H | T] ;

    flow_map   <- "{" _ Ps:map_pairs? _ "}" => case Ps of undefined -> #{}; L -> build_flow_map(L) end ;
    map_pairs  <- H:pair T:(_ "," _ P:pair => P)* _ ","? => [H | T] ;
    pair       <- K:map_key _ ":" _ V:node => {K, V} ;
    map_key    <- dquote / squote / <[^ \t\r\n:,{}\[\]]+> ;

    dquote     <- "\"" Cs:dq_char* "\"" => iolist_to_binary(Cs) ;
    dq_char    <- "\\n" => <<"\n">>
                / "\\r" => <<"\r">>
                / "\\t" => <<"\t">>
                / "\\\"" => <<"\"">>
                / "\\\\" => <<"\\">>
                / "\\" C:. => <<C>>
                / <[^"\\]+> ;

    squote     <- "'" Cs:sq_char* "'" => iolist_to_binary(Cs) ;
    sq_char    <- "''" => <<"'">>
                / <[^']+> ;

    bare_val   <- S:<[^,\[\]{}#\r\n]+> => decode_bare(S) ;
    _          <- [ \t\r\n]* ;
}).

%% --- Public document API ---

-type yaml_error() :: atom() | tuple().
-type yaml_param() :: atom() | number() | binary() | charlist() | boolean() | [yaml_param()] | map().
-spec decode(binary() | charlist()) -> {ok, yaml_val()} | {error, yaml_error()}.
decode(Text) -> decode(Text, #{}).

-spec decode(binary() | charlist(), options()) -> {ok, yaml_val()} | {error, yaml_error()}.
decode(Text, Opts) ->
    case decode_all(Text, Opts) of
        {ok, []} -> {ok, null};
        {ok, [One]} -> {ok, One};
        {ok, [_, _ | _]} -> {error, {yaml, 1, "expected a single YAML document, found multiple"}};
        {error, _} = Err -> Err
    end.

-spec decode_all(binary() | charlist()) -> {ok, [yaml_val()]} | {error, yaml_error()}.
decode_all(Text) -> decode_all(Text, #{}).

-spec decode_all(binary() | charlist(), options()) -> {ok, [yaml_val()]} | {error, yaml_error()}.
decode_all(Text, Opts) when is_list(Text) ->
    decode_all(unicode:characters_to_binary(Text), Opts);
decode_all(Bin, Opts) when is_binary(Bin), is_map(Opts) ->
    MaxBytes = Opts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
    MaxDocs = Opts?.max_docs ?? ?DEFAULT_MAX_DOCS,
    MaxDepth = Opts?.max_depth ?? ?DEFAULT_MAX_DEPTH,
    case byte_size(Bin) > MaxBytes of
        true -> {error, {yaml_limit, max_bytes, MaxBytes}};
        false ->
            Trimmed = Bin.trim(),
            case Trimmed of
                <<>> -> {ok, []};
                <<"{", _/binary>> -> decode_json_doc(Trimmed);
                <<"[", _/binary>> -> decode_json_doc(Trimmed);
                _ ->
                    Lines = split_lines(Bin),
                    Docs = split_yaml_docs(Lines),
                    parse_doc_list(Docs, MaxDocs, MaxDepth, 0, [])
            end
    end.

-spec read(file:filename_all()) -> {ok, yaml_val()} | {error, yaml_error()}.
read(Path) -> read(Path, #{}).

-spec read(file:filename_all(), options()) -> {ok, yaml_val()} | {error, yaml_error()}.
read(Path, Opts) ->
    case read_all(Path, Opts) of
        {ok, []} -> {ok, null};
        {ok, [One]} -> {ok, One};
        {ok, [_, _ | _]} -> {error, {yaml, Path, 1, "expected a single YAML document, found multiple"}};
        {error, _} = Err -> Err
    end.

-spec read_all(file:filename_all()) -> {ok, [yaml_val()]} | {error, yaml_error()}.
read_all(Path) -> read_all(Path, #{}).

-spec read_all(file:filename_all(), options()) -> {ok, [yaml_val()]} | {error, yaml_error()}.
read_all(Path, Opts) ->
    MaxBytes = Opts?.max_bytes ?? ?DEFAULT_MAX_BYTES,
    case file:read_file_info(Path) of
        {ok, Info} ->
            %% element(2, Info) is file_info.size
            Size = element(2, Info),
            case is_integer(Size) andalso Size > MaxBytes of
                true -> {error, {yaml_limit, Path, max_bytes, MaxBytes}};
                false ->
                    case file:read_file(Path) of
                        {ok, Bin} ->
                            case decode_all(Bin, Opts) of
                                {ok, Docs} -> {ok, Docs};
                                {error, {yaml, Ln, Msg}} -> {error, {yaml, Path, Ln, Msg}};
                                {error, {yaml_limit, K, Lim}} -> {error, {yaml_limit, Path, K, Lim}};
                                {error, Reason} -> {error, {yaml, Path, Reason}}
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
    kylix_query_provider:source(?MODULE, {file, to_bin_path(Path), Opts}, #{
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => ordered,
        policy => Opts?.policy ?? #{},
        name => to_bin_path(Path)
    }).

-spec files(file:filename_all()) -> kylix_query_provider:source_descriptor().
files(Pattern) -> files(Pattern, #{}).

-spec files(file:filename_all(), options()) -> kylix_query_provider:source_descriptor().
files(Pattern, Opts) when is_map(Opts) ->
    kylix_query_provider:source(?MODULE, {files, to_bin_path(Pattern), Opts}, #{
        schema => json,
        bounded => finite,
        replayable => replayable,
        ordering => ordered,
        policy => Opts?.policy ?? #{},
        name => to_bin_path(Pattern)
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
        dialect => yaml
    }}.

-spec capabilities(kylix_query_provider:source_metadata()) -> kylix_query_provider:capabilities().
capabilities(_Meta) ->
    kylix_query_provider:default_capabilities().

-spec plan(kylix_query_provider:source_descriptor(), kylix_query_provider:logical_plan(), kylix_query_provider:context()) ->
    {ok, kylix_query_provider:physical_plan(), kylix_query_provider:logical_plan(), kylix_query_provider:guarantees()}.
plan(Src, LogicalOps, _Context) ->
    {ok, Src, LogicalOps, #{ordered => true, distinct => false, bounded => true}}.

-spec execute(kylix_query_provider:physical_plan(), [yaml_param()], kylix_query_provider:context()) ->
    {ok, kylix_stream:pipeline()}.
execute(Src, _BoundParams, _Context) ->
    {ok, [{?MODULE, kylix_query_provider:args_of(Src)}]}.

%% --- kylix_stream callbacks (streams one file at a time) ---

-record state {
    files: [binary] = [],
    pending: [yaml_val] = [],
    opts: map = #{}
}.

-spec open({'file' | 'files', binary(), options()}) -> {ok, #state{}} | {error, yaml_error()}.
open({file, Path, Opts}) ->
    {ok, #state{files = [Path], opts = Opts}};
open({files, Pattern, Opts}) ->
    case expand_glob(Pattern, Opts) of
        {ok, Paths} -> {ok, #state{files = Paths, opts = Opts}};
        {error, _} = Err -> Err
    end.

-spec pull(#state{}) -> kylix_stream:answer().
pull(#state{pending = [Doc | Rest]} = S) ->
    {items, [Doc], S#state{pending = Rest}};
pull(#state{files = []}) ->
    done;
pull(#state{files = [Path | RestFiles], opts = Opts} = S) ->
    ReadRes = case is_json_path(Path) of
        true -> kylix_json:read_docs(Path, Opts);
        false -> read_all(Path, Opts)
    end,
    case ReadRes of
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

-spec message(yaml_param() | tuple(), #state{}) -> ignore.
message(_, _) -> ignore.

-spec close(#state{}) -> ok.
close(_) -> ok.

%% --- Deterministic, shell-free glob expansion (supports **) ---

-spec expand_glob(binary() | charlist(), options()) -> {ok, [binary()]} | {error, yaml_error()}.
expand_glob(Pattern, Opts) ->
    PatStr = unicode:characters_to_list(Pattern),
    MaxFiles = Opts?.max_files ?? ?DEFAULT_MAX_FILES,
    FollowSymlinks = Opts?.follow_symlinks ?? false,
    Exts = Opts?.extensions ?? [<<".yaml">>, <<".yml">>, <<".json">>],
    case has_glob_meta(PatStr) of
        false ->
            Path = to_bin_path(PatStr),
            case filelib:is_regular(PatStr) of
                true -> {ok, [Path]};
                false -> {error, {file, Path, enoent}}
            end;
        true ->
            Parts = filename:split(PatStr),
            {BaseParts, GlobParts} = lists:splitwith(fun(P) -> not has_glob_meta(P) end, Parts),
            BaseDir = case BaseParts of [] -> "."; _ -> filename:join(BaseParts) end,
            case filelib:is_dir(BaseDir) of
                false -> {ok, []};
                true ->
                    case walk_glob(BaseDir, GlobParts, Exts, FollowSymlinks, MaxFiles, #{}, []) of
                        {ok, Files} -> {ok, lists:sort(Files)};
                        {error, _} = Err -> Err
                    end
            end
    end.

-spec walk_glob(charlist(), [charlist()], [binary()], boolean(), pos_integer(), sets:set(charlist()), [binary()]) -> {ok, [binary()]} | {error, tuple()}.
walk_glob(Dir, [], Exts, _Follow, MaxFiles, _Seen, Acc) ->
    case filelib:is_regular(Dir) andalso matches_ext(Dir, Exts) of
        true -> add_file(to_bin_path(Dir), MaxFiles, Acc);
        false -> {ok, Acc}
    end;
walk_glob(Dir, ["**" | Rest], Exts, Follow, MaxFiles, Seen0, Acc0) ->
    Real = canonical_dir(Dir),
    case not Follow andalso maps:is_key(Real, Seen0) of
        true -> {ok, Acc0};
        false ->
            Seen = Seen0#{Real => true},
            Acc1Res = case Rest of
                [] -> {ok, Acc0};
                _ -> walk_glob(Dir, Rest, Exts, Follow, MaxFiles, Seen, Acc0)
            end,
            case Acc1Res of
                {error, _} = Err -> Err;
                {ok, Acc1} ->
                    case list_dir_sorted(Dir) of
                        {error, _} = Err -> Err;
                        {ok, Entries} ->
                            lists:foldl(fun(Entry, State) ->
                                case State of
                                    {error, _} = E -> E;
                                    {ok, Cur} ->
                                        Full = filename:join(Dir, Entry),
                                        case is_dir_safe(Full, Follow) of
                                            true -> walk_glob(Full, ["**" | Rest], Exts, Follow, MaxFiles, Seen, Cur);
                                            false -> {ok, Cur}
                                        end
                                end
                            end, {ok, Acc1}, Entries)
                    end
            end
    end;
walk_glob(Dir, [Seg | Rest], Exts, Follow, MaxFiles, Seen, Acc0) ->
    case list_dir_sorted(Dir) of
        {error, _} = Err -> Err;
        {ok, Entries} ->
            Regex = glob_segment_to_regex(Seg),
            Matched = [E || E <- Entries, re:run(E, Regex, [{capture, none}]) === match],
            lists:foldl(fun(Entry, State) ->
                case State of
                    {error, _} = E -> E;
                    {ok, Cur} ->
                        Full = filename:join(Dir, Entry),
                        case Rest of
                            [] ->
                                case filelib:is_regular(Full) andalso matches_ext(Full, Exts) of
                                    true -> add_file(to_bin_path(Full), MaxFiles, Cur);
                                    false -> {ok, Cur}
                                end;
                            _ ->
                                case is_dir_safe(Full, Follow) of
                                    true -> walk_glob(Full, Rest, Exts, Follow, MaxFiles, Seen, Cur);
                                    false -> {ok, Cur}
                                end
                        end
                end
            end, {ok, Acc0}, Matched)
    end.

-spec add_file(binary(), pos_integer(), [binary()]) -> {ok, [binary()]} | {error, {yaml_limit, max_files, pos_integer()}}.
add_file(Path, MaxFiles, Acc) ->
    case length(Acc) >= MaxFiles of
        true -> {error, {yaml_limit, max_files, MaxFiles}};
        false -> {ok, [Path | Acc]}
    end.

-spec list_dir_sorted(charlist()) -> {ok, [charlist()]} | {error, {dir, binary(), atom()}}.
list_dir_sorted(Dir) ->
    case file:list_dir(Dir) of
        {ok, Entries} -> {ok, lists:sort(Entries)};
        {error, Reason} -> {error, {dir, to_bin_path(Dir), Reason}}
    end.

-spec is_dir_safe(charlist(), boolean()) -> boolean().
is_dir_safe(Path, true) -> filelib:is_dir(Path);
is_dir_safe(Path, false) ->
    case file:read_link_info(Path) of
        {ok, Info} -> element(3, Info) === directory;
        _ -> false
    end.

-spec canonical_dir(charlist()) -> charlist().
canonical_dir(Dir) ->
    case filename:absname(Dir) of
        Abs -> Abs
    end.

-spec has_glob_meta(charlist()) -> boolean().
has_glob_meta(Str) ->
    lists:any(fun(C) -> C === $* orelse C === $? end, Str).

-spec glob_segment_to_regex(charlist()) -> charlist().
glob_segment_to_regex(Seg) ->
    Body = lists:flatmap(fun
        ($*) -> "[^/]*".to_charlist();
        ($?) -> "[^/]".to_charlist();
        (C) when C in [$., $^, $$, $+, $(, $), $[, $], ${, $}, $|, $\\] -> [$\\, C];
        (C) -> [C]
    end, Seg),
    [$^ | Body] ++ [$$].

-spec matches_ext(charlist() | binary(), [binary()]) -> boolean().
matches_ext(Path, Exts) ->
    Ext = unicode:characters_to_binary(string:lowercase(filename:extension(Path))),
    lists:member(Ext, Exts).

-spec is_json_path(binary() | charlist()) -> boolean().
is_json_path(Path) ->
    string:lowercase(filename:extension(Path)) === <<".json">>.

-spec to_bin_path(binary() | charlist()) -> binary().
to_bin_path(P) when is_binary(P) -> P;
to_bin_path(P) when is_list(P) -> unicode:characters_to_binary(P).

%% --- YAML decoder internals ---

-spec decode_json_doc(binary()) -> {ok, [yaml_val()]} | {error, {json, atom() | tuple()}}.
decode_json_doc(Bin) ->
    try json:decode(Bin) of
        Val when is_list(Val) -> {ok, Val};
        Val -> {ok, [Val]}
    catch
        _:Reason -> {error, {json, Reason}}
    end.

-spec parse_doc_list([[{pos_integer(), binary()}]], pos_integer(), pos_integer(), non_neg_integer(), [yaml_val()]) -> {ok, [yaml_val()]} | {error, tuple()}.
parse_doc_list([], _, _, _, Acc) -> {ok, lists:reverse(Acc)};
parse_doc_list([Lines | Rest], MaxDocs, MaxDepth, Count, Acc) ->
    NonEmpty = strip_empty_and_comments(Lines),
    case NonEmpty of
        [] -> parse_doc_list(Rest, MaxDocs, MaxDepth, Count, Acc);
        _ ->
            case Count >= MaxDocs of
                true -> {error, {yaml_limit, max_docs, MaxDocs}};
                false ->
                    case parse_node(NonEmpty, MaxDepth) of
                        {ok, Val, Rem} ->
                            case strip_empty_and_comments(Rem) of
                                [] -> parse_doc_list(Rest, MaxDocs, MaxDepth, Count + 1, [Val | Acc]);
                                [{Ln, Raw} | _] -> {error, {yaml, Ln, ~f"unexpected trailing content: {{Raw}}"}}
                            end;
                        {error, _} = Err -> Err
                    end
            end
    end.

-spec split_lines(binary()) -> [binary()].
split_lines(Bin) ->
    number_lines(binary:split(Bin, <<"\n">>, [global]), 1, []).

-spec number_lines([binary()], pos_integer(), [{pos_integer(), binary()}]) -> [{pos_integer(), binary()}].
number_lines([], _, Acc) -> lists:reverse(Acc);
number_lines([L | Rest], N, Acc) ->
    number_lines(Rest, N + 1, [{N, strip_cr(L)} | Acc]).

-spec strip_cr(binary()) -> binary().
strip_cr(B) ->
    S = byte_size(B),
    (S > 0 andalso binary:at(B, S - 1) === $\r) ? binary:part(B, 0, S - 1) : B.

-spec split_yaml_docs([{pos_integer(), binary()}]) -> [[{pos_integer(), binary()}]].
split_yaml_docs(Lines) ->
    split_yaml_docs(Lines, [], []).

-spec split_yaml_docs([{pos_integer(), binary()}], [{pos_integer(), binary()}], [[{pos_integer(), binary()}]]) -> [[{pos_integer(), binary()}]].
split_yaml_docs([], Cur, Docs) ->
    lists:reverse([lists:reverse(Cur) | Docs]);
split_yaml_docs([{_, Line} = Item | Rest], Cur, Docs) ->
    case is_doc_sep(Line) of
        true -> split_yaml_docs(Rest, [], [lists:reverse(Cur) | Docs]);
        false -> split_yaml_docs(Rest, [Item | Cur], Docs)
    end.

-spec is_doc_sep(binary()) -> boolean().
is_doc_sep(<<"---">>) -> true;
is_doc_sep(<<"--- ", _/binary>>) -> true;
is_doc_sep(<<"...">>) -> true;
is_doc_sep(<<"... ", _/binary>>) -> true;
is_doc_sep(_) -> false.

-spec strip_empty_and_comments([{pos_integer(), binary()}]) -> [{pos_integer(), binary()}].
strip_empty_and_comments([]) -> [];
strip_empty_and_comments([{_, L} = H | T]) ->
    is_blank_or_comment(L) ? strip_empty_and_comments(T) : [H | T].

-spec is_blank_or_comment(binary()) -> boolean().
is_blank_or_comment(Line) ->
    case trim_left(Line) of
        <<>> -> true;
        <<"#", _/binary>> -> true;
        _ -> false
    end.

-spec indent_of(binary()) -> non_neg_integer().
indent_of(Line) -> indent_of(Line, 0).
-spec indent_of(binary(), non_neg_integer()) -> non_neg_integer().
indent_of(<<" ", Rest/binary>>, N) -> indent_of(Rest, N + 1);
indent_of(_, N) -> N.

-spec parse_node([{pos_integer(), binary()}], non_neg_integer()) -> {ok, yaml_val(), [{pos_integer(), binary()}]} | {error, tuple()}.
parse_node(_, 0) ->
    {error, {yaml_limit, max_depth, ?DEFAULT_MAX_DEPTH}};
parse_node(Lines0, Depth) ->
    case strip_empty_and_comments(Lines0) of
        [] -> {ok, null, []};
        [{Ln, Line} | Rest] = Lines ->
            Indent = indent_of(Line),
            Content = binary:part(Line, Indent, byte_size(Line) - Indent),
            case is_unsafe_tag(Content) of
                true -> {error, {yaml, Ln, ~f"unsupported or unsafe YAML tag: {{Content}}"}};
                false ->
                    case is_seq_line(Content) of
                        true -> parse_seq(Lines, Indent, Depth - 1, []);
                        false ->
                            case split_key_val(Content) of
                                {ok, _, _} -> parse_map(Lines, Indent, Depth - 1, #{});
                                none ->
                                    case parse_scalar(strip_inline_comment(Content)) of
                                        {ok, Val} -> {ok, Val, Rest};
                                        {error, E} -> {error, {yaml, Ln, E}}
                                    end
                            end
                    end
            end
    end.

-spec is_unsafe_tag(binary()) -> boolean().
is_unsafe_tag(<<"!!", _/binary>>) -> true;
is_unsafe_tag(<<"!", Rest/binary>>) -> byte_size(Rest) > 0;
is_unsafe_tag(_) -> false.

-spec is_seq_line(binary()) -> boolean().
is_seq_line(<<"-">>) -> true;
is_seq_line(<<"- ", _/binary>>) -> true;
is_seq_line(_) -> false.

-spec parse_seq([{pos_integer(), binary()}], non_neg_integer(), non_neg_integer(), [yaml_val()]) -> {ok, [yaml_val()], [{pos_integer(), binary()}]} | {error, tuple()}.
parse_seq(Lines0, Indent, Depth, Acc) ->
    case strip_empty_and_comments(Lines0) of
        [] -> {ok, lists:reverse(Acc), []};
        [{Ln, Line} | Rest] = Lines ->
            CurIndent = indent_of(Line),
            if
                CurIndent < Indent -> {ok, lists:reverse(Acc), Lines};
                CurIndent > Indent -> {error, {yaml, Ln, "unexpected indentation in sequence"}};
                true ->
                    Content = binary:part(Line, CurIndent, byte_size(Line) - CurIndent),
                    case Content of
                        <<"-">> ->
                            parse_seq_nested(Rest, Indent, Depth, Acc);
                        <<"- ", After0/binary>> ->
                            After = trim_left(After0),
                            ExtraSpaces = byte_size(After0) - byte_size(After),
                            ItemIndent = Indent + 2 + ExtraSpaces,
                            parse_seq_inline(Ln, After, ItemIndent, Rest, Indent, Depth, Acc);
                        _ ->
                            {ok, lists:reverse(Acc), Lines}
                    end
            end
    end.

-spec parse_seq_nested([{pos_integer(), binary()}], non_neg_integer(), non_neg_integer(), [yaml_val()]) -> {ok, [yaml_val()], [{pos_integer(), binary()}]} | {error, tuple()}.
parse_seq_nested(Rest, Indent, Depth, Acc) ->
    case strip_empty_and_comments(Rest) of
        [] -> {ok, lists:reverse([null | Acc]), []};
        [{_, NextLine} | _] = NextLines ->
            case indent_of(NextLine) > Indent of
                true ->
                    case parse_node(NextLines, Depth) of
                        {ok, Val, Rem} -> parse_seq(Rem, Indent, Depth, [Val | Acc]);
                        {error, _} = Err -> Err
                    end;
                false ->
                    parse_seq(NextLines, Indent, Depth, [null | Acc])
            end
    end.

-spec parse_seq_inline(pos_integer(), binary(), non_neg_integer(), [{pos_integer(), binary()}], non_neg_integer(), non_neg_integer(), [yaml_val()]) -> {ok, [yaml_val()], [{pos_integer(), binary()}]} | {error, tuple()}.
parse_seq_inline(Ln, After, ItemIndent, Rest, Indent, Depth, Acc) ->
    case is_block_scalar_header(After) of
        {ok, Style, Chomp} ->
            {Text, Rem} = read_block_scalar(Rest, Indent, Style, Chomp),
            parse_seq(Rem, Indent, Depth, [Text | Acc]);
        none ->
            case is_unsafe_tag(After) of
                true -> {error, {yaml, Ln, ~f"unsupported or unsafe YAML tag: {{After}}"}};
                false ->
                    case is_seq_line(After) of
                        true ->
                            Pad = binary:copy(<<" ">>, ItemIndent),
                            Synthetic = [{Ln, <<Pad/binary, After/binary>>} | Rest],
                            case parse_seq(Synthetic, ItemIndent, Depth - 1, []) of
                                {ok, Val, Rem} -> parse_seq(Rem, Indent, Depth, [Val | Acc]);
                                {error, _} = Err -> Err
                            end;
                        false ->
                            case split_key_val(After) of
                                {ok, _, _} ->
                                    Pad = binary:copy(<<" ">>, ItemIndent),
                                    Synthetic = [{Ln, <<Pad/binary, After/binary>>} | Rest],
                                    case parse_map(Synthetic, ItemIndent, Depth - 1, #{}) of
                                        {ok, Val, Rem} -> parse_seq(Rem, Indent, Depth, [Val | Acc]);
                                        {error, _} = Err -> Err
                                    end;
                                none ->
                                    case parse_scalar(strip_inline_comment(After)) of
                                        {ok, Val} -> parse_seq(Rest, Indent, Depth, [Val | Acc]);
                                        {error, E} -> {error, {yaml, Ln, E}}
                                    end
                            end
                    end
            end
    end.

-spec parse_map([{pos_integer(), binary()}], non_neg_integer(), non_neg_integer(), map()) -> {ok, map(), [{pos_integer(), binary()}]} | {error, tuple()}.
parse_map(Lines0, Indent, Depth, Acc) ->
    case strip_empty_and_comments(Lines0) of
        [] -> {ok, Acc, []};
        [{Ln, Line} | Rest] = Lines ->
            CurIndent = indent_of(Line),
            if
                CurIndent < Indent -> {ok, Acc, Lines};
                CurIndent > Indent -> {error, {yaml, Ln, "unexpected indentation in mapping"}};
                true ->
                    Content = binary:part(Line, CurIndent, byte_size(Line) - CurIndent),
                    case is_seq_line(Content) of
                        true -> {ok, Acc, Lines};
                        false ->
                            case split_key_val(Content) of
                                {ok, KeyRaw, ValRaw0} ->
                                    Key = unquote_key(KeyRaw.trim()),
                                    case maps:is_key(Key, Acc) of
                                        true -> {error, {yaml, Ln, ~f"duplicate key: {{Key}}"}};
                                        false -> parse_map_val(Ln, Key, ValRaw0.trim(), Rest, Indent, Depth, Acc)
                                    end;
                                none ->
                                    {error, {yaml, Ln, ~f"expected 'key: value', got: {{Content}}"}}
                            end
                    end
            end
    end.

-spec parse_map_val(pos_integer(), binary(), binary(), [{pos_integer(), binary()}], non_neg_integer(), non_neg_integer(), map()) -> {ok, map(), [{pos_integer(), binary()}]} | {error, tuple()}.
parse_map_val(Ln, Key, ValRaw, Rest, Indent, Depth, Acc) ->
    CleanVal = strip_inline_comment(ValRaw),
    case CleanVal of
        <<>> ->
            parse_map_nested(Key, Rest, Indent, Depth, Acc);
        _ ->
            case is_unsafe_tag(CleanVal) of
                true -> {error, {yaml, Ln, ~f"unsupported or unsafe YAML tag: {{CleanVal}}"}};
                false ->
                    case is_block_scalar_header(CleanVal) of
                        {ok, Style, Chomp} ->
                            {Text, Rem} = read_block_scalar(Rest, Indent, Style, Chomp),
                            parse_map(Rem, Indent, Depth, Acc#{Key => Text});
                        none ->
                            case parse_scalar(CleanVal) of
                                {ok, Val} -> parse_map(Rest, Indent, Depth, Acc#{Key => Val});
                                {error, E} -> {error, {yaml, Ln, E}}
                            end
                    end
            end
    end.

-spec parse_map_nested(binary(), [{pos_integer(), binary()}], non_neg_integer(), non_neg_integer(), map()) -> {ok, map(), [{pos_integer(), binary()}]} | {error, tuple()}.
parse_map_nested(Key, Rest, Indent, Depth, Acc) ->
    case strip_empty_and_comments(Rest) of
        [] -> {ok, Acc#{Key => null}, []};
        [{_, NextLine} | _] = NextLines ->
            NextIndent = indent_of(NextLine),
            NextContent = binary:part(NextLine, NextIndent, byte_size(NextLine) - NextIndent),
            IsNestedSeq = (NextIndent === Indent) andalso is_seq_line(NextContent),
            if
                NextIndent > Indent orelse IsNestedSeq ->
                    case parse_node(NextLines, Depth) of
                        {ok, Val, Rem} -> parse_map(Rem, Indent, Depth, Acc#{Key => Val});
                        {error, _} = Err -> Err
                    end;
                true ->
                    parse_map(NextLines, Indent, Depth, Acc#{Key => null})
            end
    end.

-spec is_block_scalar_header(binary()) -> none | {ok, literal | folded, clip | strip | keep}.
is_block_scalar_header(<<"|">>) -> {ok, literal, clip};
is_block_scalar_header(<<"|-">>) -> {ok, literal, strip};
is_block_scalar_header(<<"|+">>) -> {ok, literal, keep};
is_block_scalar_header(<<">">>) -> {ok, folded, clip};
is_block_scalar_header(<<">-">>) -> {ok, folded, strip};
is_block_scalar_header(<<">+">>) -> {ok, folded, keep};
is_block_scalar_header(_) -> none.

-spec read_block_scalar([{pos_integer(), binary()}], non_neg_integer(), literal | folded, clip | strip | keep) -> {binary(), [{pos_integer(), binary()}]}.
read_block_scalar(Lines, ParentIndent, Style, Chomp) ->
    {Collected, Rem} = collect_block_lines(Lines, ParentIndent, undefined, []),
    RawLines = lists:reverse(Collected),
    Joined = case Style of
        literal -> join_bins(RawLines, <<"\n">>);
        folded -> join_bins(RawLines, <<" ">>)
    end,
    Final = case Chomp of
        strip -> trim_trailing_newlines(Joined);
        clip ->
            T = trim_trailing_newlines(Joined),
            T === <<>> ? <<>> : <<T/binary, "\n">>;
        keep -> <<Joined/binary, "\n">>
    end,
    {Final, Rem}.

-spec collect_block_lines([{pos_integer(), binary()}], non_neg_integer(), none | non_neg_integer(), [binary()]) -> {[binary()], [{pos_integer(), binary()}]}.
collect_block_lines([], _, _, Acc) -> {Acc, []};
collect_block_lines([{_, Line} | Rest] = All, ParentIndent, BlockIndent, Acc) ->
    case Line.trim() of
        <<>> ->
            collect_block_lines(Rest, ParentIndent, BlockIndent, [<<>> | Acc]);
        _ ->
            Ind = indent_of(Line),
            case BlockIndent of
                undefined ->
                    if
                        Ind > ParentIndent ->
                            Text = binary:part(Line, Ind, byte_size(Line) - Ind),
                            collect_block_lines(Rest, ParentIndent, Ind, [Text | Acc]);
                        true -> {Acc, All}
                    end;
                BI ->
                    if
                        Ind >= BI ->
                            Text = binary:part(Line, BI, byte_size(Line) - BI),
                            collect_block_lines(Rest, ParentIndent, BI, [Text | Acc]);
                        true -> {Acc, All}
                    end
            end
    end.

-spec split_key_val(binary()) -> none | {binary(), binary()}.
split_key_val(<<C, _/binary>>) when C === $[; C === ${ -> none;
split_key_val(Line) -> find_colon(Line, 0, none).

-spec find_colon(binary(), non_neg_integer(), none | double | single) -> none | {binary(), binary()}.
find_colon(Line, Pos, _) when Pos >= byte_size(Line) -> none;
find_colon(Line, Pos, none) ->
    case binary:at(Line, Pos) of
        $" -> find_colon(Line, Pos + 1, double);
        $' -> find_colon(Line, Pos + 1, single);
        $# -> none;
        $: ->
            Next = Pos + 1,
            if
                Next >= byte_size(Line) -> {ok, binary:part(Line, 0, Pos), <<>>};
                true ->
                    NC = binary:at(Line, Next),
                    (NC === $\s orelse NC === $\t) ?
                        {ok, binary:part(Line, 0, Pos), binary:part(Line, Next, byte_size(Line) - Next)}
                    : find_colon(Line, Next, none)
            end;
        _ -> find_colon(Line, Pos + 1, none)
    end;
find_colon(Line, Pos, double) ->
    case binary:at(Line, Pos) of
        $\\ -> find_colon(Line, Pos + 2, double);
        $" -> find_colon(Line, Pos + 1, none);
        _ -> find_colon(Line, Pos + 1, double)
    end;
find_colon(Line, Pos, single) ->
    case binary:at(Line, Pos) of
        $' -> find_colon(Line, Pos + 1, none);
        _ -> find_colon(Line, Pos + 1, single)
    end.

-spec strip_inline_comment(binary()) -> binary().
strip_inline_comment(Bin) ->
    (strip_comment_loop(Bin, 0, none)).trim().

-spec strip_comment_loop(binary(), non_neg_integer(), none | double | single) -> binary().
strip_comment_loop(Bin, Pos, _) when Pos >= byte_size(Bin) -> Bin;
strip_comment_loop(Bin, Pos, none) ->
    case binary:at(Bin, Pos) of
        $" -> strip_comment_loop(Bin, Pos + 1, double);
        $' -> strip_comment_loop(Bin, Pos + 1, single);
        $# ->
            IsStartOrWs = (Pos === 0) orelse
                          (binary:at(Bin, Pos - 1) === $\s) orelse
                          (binary:at(Bin, Pos - 1) === $\t),
            IsStartOrWs ? binary:part(Bin, 0, Pos) : strip_comment_loop(Bin, Pos + 1, none);
        _ -> strip_comment_loop(Bin, Pos + 1, none)
    end;
strip_comment_loop(Bin, Pos, double) ->
    case binary:at(Bin, Pos) of
        $\\ -> strip_comment_loop(Bin, Pos + 2, double);
        $" -> strip_comment_loop(Bin, Pos + 1, none);
        _ -> strip_comment_loop(Bin, Pos + 1, double)
    end;
strip_comment_loop(Bin, Pos, single) ->
    case binary:at(Bin, Pos) of
        $' -> strip_comment_loop(Bin, Pos + 1, none);
        _ -> strip_comment_loop(Bin, Pos + 1, single)
    end.

-spec parse_scalar(binary()) -> {ok, yaml_val()} | {error, tuple()}.
parse_scalar(<<>>) -> {ok, null};
parse_scalar(Bin) ->
    case Bin of
        <<"[", _/binary>> -> parse_flow(Bin);
        <<"{", _/binary>> -> parse_flow(Bin);
        <<"\"", _/binary>> -> parse_flow(Bin);
        <<"'", _/binary>> -> parse_flow(Bin);
        _ -> {ok, decode_bare(Bin)}
    end.

-spec parse_flow(binary()) -> {ok, yaml_val()} | {error, tuple()}.
parse_flow(Bin) ->
    try parse(flow, Bin) of
        {ok, Val} -> {ok, Val};
        {error, Err} -> {error, Err}
    catch
        throw:{duplicate_key, K} -> {error, ~f"duplicate key: {{K}}"}
    end.

-spec build_flow_map([{yaml_val(), yaml_val()}]) -> {ok, map()} | {error, tuple()}.
build_flow_map(Pairs) ->
    lists:foldl(fun({K, V}, Acc) ->
        case maps:is_key(K, Acc) of
            true -> throw({duplicate_key, K});
            false -> Acc#{K => V}
        end
    end, #{}, Pairs).

-spec decode_bare(binary()) -> yaml_val().
decode_bare(Raw) ->
    S = Raw.trim(),
    case S of
        <<"true">> -> true;
        <<"True">> -> true;
        <<"TRUE">> -> true;
        <<"false">> -> false;
        <<"False">> -> false;
        <<"FALSE">> -> false;
        <<"null">> -> null;
        <<"Null">> -> null;
        <<"NULL">> -> null;
        <<"~">> -> null;
        <<>> -> null;
        _ ->
            try binary_to_integer(S) of
                I -> I
            catch
                _:_ ->
                    try binary_to_float(S) of
                        F -> F
                    catch
                        _:_ -> S
                    end
            end
    end.

-spec unquote_key(binary()) -> binary().
unquote_key(<<"\"", _/binary>> = K) ->
    case parse(flow, dquote, K) of {ok, V} -> V; _ -> K end;
unquote_key(<<"'", _/binary>> = K) ->
    case parse(flow, squote, K) of {ok, V} -> V; _ -> K end;
unquote_key(K) -> K.

-spec trim_left(binary()) -> binary().
trim_left(<<" ", R/binary>>) -> trim_left(R);
trim_left(<<"\t", R/binary>>) -> trim_left(R);
trim_left(B) -> B.

-spec trim_trailing_newlines(binary()) -> binary().
trim_trailing_newlines(B) ->
    S = byte_size(B),
    (S > 0 andalso binary:at(B, S - 1) === $\n) ?
        trim_trailing_newlines(binary:part(B, 0, S - 1))
    : B.

-spec join_bins([binary()], binary()) -> binary().
join_bins([], _) -> <<>>;
join_bins([H], _) -> H;
join_bins([H | T], Sep) ->
    iolist_to_binary([H | [[Sep, X] || X <- T]]).
