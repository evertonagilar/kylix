%% Unified UTF-8 string API for Kylix (#153).
%%
%% All functions operate on UTF-8 binaries (string()) using 0-based code point indices
%% and end-exclusive substring ranges [Start, End). Grapheme operations are explicit
%% (graphemes/1, grapheme_length/1). Regex operations require an explicit ~r"..." literal.
-module(kylix_string).
-checks(off).

-export([
    %% Inspection
    length/1, byte_size/1, grapheme_length/1, graphemes/1,
    is_empty/1, is_blank/1, char_at/2,
    contains/2, starts_with/2, ends_with/2,
    equals_ignore_case/2, compare_to/2,
    index_of/2, last_index_of/2, matches/2,
    %% Transformation
    upper/1, lower/1, capitalize/1,
    trim/1, trim/2, trim_start/1, trim_start/2, trim_end/1, trim_end/2,
    substring/2, substring/3,
    replace/3, replace_all/3, replace_first/3,
    repeat/2, concat/2,
    split/2, split/3, lines/1, words/1, indent/2,
    %% Complementary & conversions
    reverse/1, first/1, last/1, tail/1, take/2, drop/2,
    pad_start/2, pad_start/3, pad_end/2, pad_end/3,
    count/2, normalize/1, normalize/2,
    chars/1, code_points/1, join/2,
    to_charlist/1, to_integer/1, to_float/1, to_binary/1, to_atom/1, to_existing_atom/1
]).

-export_type([regex/0, norm_form/0]).

-type regex() :: {regex, string(), [atom()]}.
-type norm_form() :: nfc | nfd | nfkc | nfkd.

%% -------------------------------------------------------------------
%% Inspection
%% -------------------------------------------------------------------

%% Number of Unicode code points (not bytes, not graphemes).
-spec length(string()) -> non_neg_integer().
length(S) when is_binary(S) -> length_cp(S, 0).

-spec length_cp(string(), non_neg_integer()) -> non_neg_integer().
length_cp(<<_/utf8, Rest/binary>>, N) -> length_cp(Rest, N + 1);
length_cp(<<>>, N) -> N.

%% Number of UTF-8 bytes.
-spec byte_size(string()) -> non_neg_integer().
byte_size(S) when is_binary(S) -> erlang:byte_size(S).

%% Number of Unicode grapheme clusters.
-spec grapheme_length(string()) -> non_neg_integer().
grapheme_length(S) when is_binary(S) -> string:length(S).

%% List of Unicode grapheme clusters as strings.
-spec graphemes(string()) -> [string()].
graphemes(S) when is_binary(S) -> graphemes_acc(S, []).

-spec graphemes_acc(string(), [string()]) -> [string()].
graphemes_acc(<<>>, Acc) -> lists:reverse(Acc);
graphemes_acc(S, Acc) ->
    case string:next_grapheme(S) of
        [] -> lists:reverse(Acc);
        [G | Rest] when is_integer(G) -> graphemes_acc(Rest, [<<G/utf8>> | Acc]);
        [G | Rest] when is_list(G) -> graphemes_acc(Rest, [unicode:characters_to_binary(G) | Acc])
    end.

-spec is_empty(string()) -> boolean().
is_empty(<<>>) -> true;
is_empty(S) when is_binary(S) -> false.

-spec is_blank(string()) -> boolean().
is_blank(S) when is_binary(S) -> trim_start_ws(S) === <<>>.

%% 0-based code point access returning a 1-codepoint string(), or undefined if out of bounds.
-spec char_at(string(), integer()) -> string() | undefined.
char_at(S, I) when is_binary(S), is_integer(I), I >= 0 -> char_at_loop(S, I);
char_at(S, I) when is_binary(S), is_integer(I) -> undefined.

-spec char_at_loop(string(), non_neg_integer()) -> string() | undefined.
char_at_loop(<<C/utf8, _/binary>>, 0) -> <<C/utf8>>;
char_at_loop(<<_/utf8, Rest/binary>>, I) -> char_at_loop(Rest, I - 1);
char_at_loop(<<>>, _) -> undefined.

-spec contains(string(), string() | char()) -> boolean().
contains(S, <<>>) when is_binary(S) -> true;
contains(S, Sub) when is_binary(S), is_binary(Sub) -> binary:match(S, Sub) !== nomatch;
contains(S, C) when is_binary(S), is_integer(C), C >= 0, C =< 16#10FFFF -> binary:match(S, <<C/utf8>>) !== nomatch.

-spec starts_with(string(), string()) -> boolean().
starts_with(S, <<>>) when is_binary(S) -> true;
starts_with(S, Prefix) when is_binary(S), is_binary(Prefix) ->
    Len = erlang:byte_size(Prefix),
    case S of
        <<Prefix:Len/binary, _/binary>> -> true;
        _ -> false
    end.

-spec ends_with(string(), string()) -> boolean().
ends_with(S, <<>>) when is_binary(S) -> true;
ends_with(S, Suffix) when is_binary(S), is_binary(Suffix) ->
    binary:longest_common_suffix([S, Suffix]) === erlang:byte_size(Suffix).

-spec equals_ignore_case(string(), string()) -> boolean().
equals_ignore_case(A, B) when is_binary(A), is_binary(B) ->
    unicode:characters_to_binary(string:casefold(A)) === unicode:characters_to_binary(string:casefold(B)).

%% Lexicographic code-point comparison: -1 | 0 | 1.
%% For valid UTF-8 binaries, unsigned byte order equals Unicode code point order.
-spec compare_to(string(), string()) -> -1 | 0 | 1.
compare_to(A, B) when is_binary(A), is_binary(B) ->
    if
        A < B -> -1;
        A > B -> 1;
        true -> 0
    end.

%% 0-based code point index of first occurrence, or undefined.
-spec index_of(string(), string()) -> non_neg_integer() | undefined.
index_of(S, <<>>) when is_binary(S) -> 0;
index_of(S, Sub) when is_binary(S), is_binary(Sub) ->
    case binary:match(S, Sub) of
        nomatch -> undefined;
        {BytePos, _} -> length_cp(binary:part(S, 0, BytePos), 0)
    end.

%% 0-based code point index of last occurrence, or undefined.
-spec last_index_of(string(), string()) -> non_neg_integer() | undefined.
last_index_of(S, <<>>) when is_binary(S) -> length_cp(S, 0);
last_index_of(S, Sub) when is_binary(S), is_binary(Sub) ->
    case last_match_pos(S, Sub, 0, erlang:byte_size(S), undefined) of
        undefined -> undefined;
        BytePos -> length_cp(binary:part(S, 0, BytePos), 0)
    end.

-spec last_match_pos(string(), string(), non_neg_integer(), non_neg_integer(), non_neg_integer() | undefined) -> non_neg_integer() | undefined.
last_match_pos(S, Sub, Start, Total, Best) when Start =< Total ->
    case binary:match(S, Sub, [{scope, {Start, Total - Start}}]) of
        nomatch -> Best;
        {Pos, _} ->
            Next = Pos + 1,
            last_match_pos(S, Sub, Next, Total, Pos)
    end;
last_match_pos(_, _, _, _, Best) -> Best.

%% Regex match — requires an explicit ~r"..." value ({regex, Pattern, Opts}).
-spec matches(string(), regex()) -> boolean().
matches(S, {regex, Pat, Opts}) when is_binary(S), is_binary(Pat), is_list(Opts) ->
    re:run(S, Pat, [{capture, none} | Opts]) === match.

%% -------------------------------------------------------------------
%% Transformation
%% -------------------------------------------------------------------

-spec upper(string()) -> string().
upper(S) when is_binary(S) -> unicode:characters_to_binary(string:uppercase(S)).

-spec lower(string()) -> string().
lower(S) when is_binary(S) -> unicode:characters_to_binary(string:lowercase(S)).

-spec capitalize(string()) -> string().
capitalize(<<>>) -> <<>>;
capitalize(<<C/utf8, Rest/binary>>) ->
    First = unicode:characters_to_binary(string:uppercase(<<C/utf8>>)),
    Tail = unicode:characters_to_binary(string:lowercase(Rest)),
    <<First/binary, Tail/binary>>.

-spec trim(string()) -> string().
trim(S) when is_binary(S) -> trim_end_ws(trim_start_ws(S)).

-spec trim(string(), string()) -> string().
trim(S, Chars) when is_binary(S), is_binary(Chars) ->
    unicode:characters_to_binary(string:trim(S, both, unicode:characters_to_list(Chars))).

-spec trim_start(string()) -> string().
trim_start(S) when is_binary(S) -> trim_start_ws(S).

-spec trim_start(string(), string()) -> string().
trim_start(S, Chars) when is_binary(S), is_binary(Chars) ->
    unicode:characters_to_binary(string:trim(S, leading, unicode:characters_to_list(Chars))).

-spec trim_end(string()) -> string().
trim_end(S) when is_binary(S) -> trim_end_ws(S).

-spec trim_end(string(), string()) -> string().
trim_end(S, Chars) when is_binary(S), is_binary(Chars) ->
    unicode:characters_to_binary(string:trim(S, trailing, unicode:characters_to_list(Chars))).

%% Unicode White_Space property (25 code points — matches Rust char::is_whitespace).
-spec is_ws(char()) -> boolean().
is_ws(C) when C === 16#20; (C >= 16#09 andalso C =< 16#0D);
              C === 16#85; C === 16#A0; C === 16#1680;
              (C >= 16#2000 andalso C =< 16#200A);
              C === 16#2028; C === 16#2029; C === 16#202F;
              C === 16#205F; C === 16#3000 -> true;
is_ws(_) -> false.

-spec trim_start_ws(string()) -> string().
trim_start_ws(<<C/utf8, Rest/binary>> = S) ->
    case is_ws(C) of
        true -> trim_start_ws(Rest);
        false -> S
    end;
trim_start_ws(<<>>) -> <<>>.

-spec trim_end_ws(string()) -> string().
trim_end_ws(S) -> trim_end_at(S, erlang:byte_size(S)).

-spec trim_end_at(string(), non_neg_integer()) -> string().
trim_end_at(_, 0) -> <<>>;
trim_end_at(S, End) ->
    B = binary:at(S, End - 1),
    if
        B === 16#20; (B >= 16#09 andalso B =< 16#0D) ->
            trim_end_at(S, End - 1);
        B < 16#80 ->
            binary:part(S, 0, End);
        true ->
            Start = utf8_char_start(S, End - 1),
            <<C/utf8>> = binary:part(S, Start, End - Start),
            case is_ws(C) of
                true -> trim_end_at(S, Start);
                false -> binary:part(S, 0, End)
            end
    end.

-spec utf8_char_start(string(), non_neg_integer()) -> non_neg_integer().
utf8_char_start(S, I) when I > 0 ->
    case binary:at(S, I) band 16#C0 of
        16#80 -> utf8_char_start(S, I - 1);
        _ -> I
    end;
utf8_char_start(_, 0) -> 0.

%% 0-based code point slice [Start, length(S)).
-spec substring(string(), integer()) -> string().
substring(S, Start) when is_binary(S), is_integer(Start) ->
    Start0 = max(0, Start),
    skip_cp(S, Start0).

%% 0-based code point slice [Start, End) (end-exclusive), zero-copy sub-binary.
-spec substring(string(), integer(), integer()) -> string().
substring(S, Start, End) when is_binary(S), is_integer(Start), is_integer(End) ->
    Start0 = max(0, Start),
    case End =< Start0 of
        true -> <<>>;
        false ->
            From = skip_cp(S, Start0),
            take_cp_bytes(From, End - Start0, 0, From)
    end.

-spec skip_cp(string(), non_neg_integer()) -> string().
skip_cp(S, 0) -> S;
skip_cp(<<>>, _) -> <<>>;
skip_cp(<<_/utf8, Rest/binary>>, N) -> skip_cp(Rest, N - 1).

-spec take_cp_bytes(string(), non_neg_integer(), non_neg_integer(), string()) -> string().
take_cp_bytes(_, 0, Bytes, Orig) -> binary:part(Orig, 0, Bytes);
take_cp_bytes(<<>>, _, Bytes, Orig) -> binary:part(Orig, 0, Bytes);
take_cp_bytes(<<C/utf8, Rest/binary>>, N, Bytes, Orig) ->
    take_cp_bytes(Rest, N - 1, Bytes + cp_bytes(C), Orig).

-spec cp_bytes(char()) -> 1..4.
cp_bytes(C) when C < 16#80 -> 1;
cp_bytes(C) when C < 16#800 -> 2;
cp_bytes(C) when C < 16#10000 -> 3;
cp_bytes(_) -> 4.

-spec replace(string(), string() | regex(), string()) -> string().
replace(S, {regex, Pat, Opts}, Replacement) when is_binary(S), is_binary(Pat), is_list(Opts), is_binary(Replacement) ->
    re:replace(S, Pat, Replacement, [global, {return, binary} | Opts]);
replace(S, <<>>, Replacement) when is_binary(S), is_binary(Replacement) -> S;
replace(S, Pattern, Replacement) when is_binary(S), is_binary(Pattern), is_binary(Replacement) ->
    binary:replace(S, Pattern, Replacement, [global]).

-spec replace_all(string(), string() | regex(), string()) -> string().
replace_all(S, Pattern, Replacement) -> replace(S, Pattern, Replacement).

-spec replace_first(string(), string() | regex(), string()) -> string().
replace_first(S, {regex, Pat, Opts}, Replacement) when is_binary(S), is_binary(Pat), is_list(Opts), is_binary(Replacement) ->
    re:replace(S, Pat, Replacement, [{return, binary} | Opts]);
replace_first(S, <<>>, Replacement) when is_binary(S), is_binary(Replacement) -> S;
replace_first(S, Pattern, Replacement) when is_binary(S), is_binary(Pattern), is_binary(Replacement) ->
    binary:replace(S, Pattern, Replacement).

-spec repeat(string(), non_neg_integer()) -> string().
repeat(S, N) when is_binary(S), is_integer(N), N >= 0 -> binary:copy(S, N).

-spec concat(string(), string()) -> string().
concat(A, B) when is_binary(A), is_binary(B) -> <<A/binary, B/binary>>.

-spec split(string(), string() | regex()) -> [string()].
split(S, {regex, Pat, Opts}) when is_binary(S), is_binary(Pat), is_list(Opts) ->
    re:split(S, Pat, [{return, binary} | Opts]);
split(S, <<>>) when is_binary(S) -> chars(S);
split(S, Sep) when is_binary(S), is_binary(Sep) ->
    binary:split(S, Sep, [global]).

%% Split into at most Limit parts (Limit >= 1).
-spec split(string(), string() | regex(), pos_integer()) -> [string()].
split(S, _, 1) when is_binary(S) -> [S];
split(S, {regex, Pat, Opts}, Limit) when is_binary(S), is_binary(Pat), is_list(Opts), is_integer(Limit), Limit > 1 ->
    re:split(S, Pat, [{parts, Limit}, {return, binary} | Opts]);
split(S, <<>>, Limit) when is_binary(S), is_integer(Limit), Limit > 1 ->
    split_chars_limit(S, Limit, []);
split(S, Sep, Limit) when is_binary(S), is_binary(Sep), is_integer(Limit), Limit > 1 ->
    split_lit_limit(S, Sep, Limit, []).

-spec split_chars_limit(string(), pos_integer(), [string()]) -> [string()].
split_chars_limit(<<>>, _, Acc) -> lists:reverse(Acc);
split_chars_limit(S, 1, Acc) -> lists:reverse([S | Acc]);
split_chars_limit(<<C/utf8, Rest/binary>>, Limit, Acc) ->
    split_chars_limit(Rest, Limit - 1, [<<C/utf8>> | Acc]).

-spec split_lit_limit(string(), string(), pos_integer(), [string()]) -> [string()].
split_lit_limit(S, _, 1, Acc) -> lists:reverse([S | Acc]);
split_lit_limit(S, Sep, Limit, Acc) ->
    case binary:split(S, Sep) of
        [Head, Rest] -> split_lit_limit(Rest, Sep, Limit - 1, [Head | Acc]);
        [Only] -> lists:reverse([Only | Acc])
    end.

%% Split into lines by \r\n, \n, or \r (trailing single line terminator is not an extra empty line).
-spec lines(string()) -> [string()].
lines(<<>>) -> [];
lines(S) when is_binary(S) ->
    Norm = binary:replace(binary:replace(S, "\r\n", "\n", [global]), "\r", "\n", [global]),
    Parts = binary:split(Norm, "\n", [global]),
    case lists:reverse(Parts) of
        [<<>> | Rest] -> lists:reverse(Rest);
        _ -> Parts
    end.

%% Split by Unicode whitespace, omitting empty leading/trailing segments.
-spec words(string()) -> [string()].
words(S) when is_binary(S) ->
    words_skip_ws(S, 0, S, []).

-spec words_skip_ws(string(), non_neg_integer(), string(), [string()]) -> [string()].
words_skip_ws(<<C/utf8, Rest/binary>>, Pos, Orig, Acc) ->
    Next = Pos + cp_bytes(C),
    case is_ws(C) of
        true -> words_skip_ws(Rest, Next, Orig, Acc);
        false -> words_take(Rest, Pos, Next, Orig, Acc)
    end;
words_skip_ws(<<>>, _, _, Acc) ->
    lists:reverse(Acc).

-spec words_take(string(), non_neg_integer(), non_neg_integer(), string(), [string()]) -> [string()].
words_take(<<C/utf8, Rest/binary>>, Start, Pos, Orig, Acc) ->
    Next = Pos + cp_bytes(C),
    case is_ws(C) of
        true ->
            Word = binary:part(Orig, Start, Pos - Start),
            words_skip_ws(Rest, Next, Orig, [Word | Acc]);
        false ->
            words_take(Rest, Start, Next, Orig, Acc)
    end;
words_take(<<>>, Start, Pos, Orig, Acc) ->
    lists:reverse([binary:part(Orig, Start, Pos - Start) | Acc]).

%% Adjusts indentation of every line (Java String.indent semantics):
%% N > 0 prepends N spaces to each line; N < 0 strips up to |N| leading spaces/tabs from each line.
-spec indent(string(), integer()) -> string().
indent(<<>>, _) -> <<>>;
indent(S, N) when is_binary(S), is_integer(N) ->
    Ls = lines(S),
    Adjusted = if
        N > 0 ->
            Pad = binary:copy(" ", N),
            [<<Pad/binary, L/binary>> || L <- Ls];
        N < 0 ->
            [strip_indent(L, -N) || L <- Ls];
        true ->
            Ls
    end,
    iolist_to_binary([[L, "\n"] || L <- Adjusted]).

-spec strip_indent(string(), non_neg_integer()) -> string().
strip_indent(S, 0) -> S;
strip_indent(<<" ", Rest/binary>>, N) -> strip_indent(Rest, N - 1);
strip_indent(<<"\t", Rest/binary>>, N) -> strip_indent(Rest, N - 1);
strip_indent(S, _) -> S.

%% -------------------------------------------------------------------
%% Complementary & Conversions
%% -------------------------------------------------------------------

-spec reverse(string()) -> string().
reverse(S) when is_binary(S) ->
    iolist_to_binary(reverse_cp(S, [])).

-spec reverse_cp(string(), [string()]) -> [string()].
reverse_cp(<<C/utf8, Rest/binary>>, Acc) -> reverse_cp(Rest, [<<C/utf8>> | Acc]);
reverse_cp(<<>>, Acc) -> Acc.

-spec first(string()) -> string() | undefined.
first(<<C/utf8, _/binary>>) -> <<C/utf8>>;
first(<<>>) -> undefined.

-spec last(string()) -> string() | undefined.
last(<<>>) -> undefined;
last(S) when is_binary(S) -> last_cp(S, undefined).

-spec last_cp(string(), char() | undefined) -> string().
last_cp(<<C/utf8, Rest/binary>>, _) -> last_cp(Rest, C);
last_cp(<<>>, C) -> <<C/utf8>>.

-spec tail(string()) -> string().
tail(<<_/utf8, Rest/binary>>) -> Rest;
tail(<<>>) -> <<>>.

-spec take(string(), integer()) -> string().
take(S, N) when is_binary(S), is_integer(N), N =< 0 -> <<>>;
take(S, N) when is_binary(S), is_integer(N) -> take_cp_bytes(S, N, 0, S).

-spec drop(string(), integer()) -> string().
drop(S, N) when is_binary(S), is_integer(N), N =< 0 -> S;
drop(S, N) when is_binary(S), is_integer(N) -> skip_cp(S, N).

-spec pad_start(string(), non_neg_integer()) -> string().
pad_start(S, Width) -> pad_start(S, Width, " ").

-spec pad_start(string(), non_neg_integer(), string()) -> string().
pad_start(S, Width, Pad) when is_binary(S), is_integer(Width), is_binary(Pad) ->
    Len = length_cp(S, 0),
    case Width - Len of
        Need when Need > 0 ->
            Prefix = pad_fill(Pad, Need),
            <<Prefix/binary, S/binary>>;
        _ -> S
    end.

-spec pad_end(string(), non_neg_integer()) -> string().
pad_end(S, Width) -> pad_end(S, Width, " ").

-spec pad_end(string(), non_neg_integer(), string()) -> string().
pad_end(S, Width, Pad) when is_binary(S), is_integer(Width), is_binary(Pad) ->
    Len = length_cp(S, 0),
    case Width - Len of
        Need when Need > 0 ->
            Suffix = pad_fill(Pad, Need),
            <<S/binary, Suffix/binary>>;
        _ -> S
    end.

-spec pad_fill(string(), pos_integer()) -> string().
pad_fill(<<>>, _) -> <<>>;
pad_fill(Pad, Need) ->
    PadLen = length_cp(Pad, 0),
    Full = Need div PadLen,
    Rem = Need rem PadLen,
    <<(binary:copy(Pad, Full))/binary, (take(Pad, Rem))/binary>>.

%% Count non-overlapping occurrences of Sub in S.
-spec count(string(), string()) -> non_neg_integer().
count(S, <<>>) when is_binary(S) -> 0;
count(S, Sub) when is_binary(S), is_binary(Sub) ->
    erlang:length(binary:matches(S, Sub)).

-spec normalize(string()) -> string().
normalize(S) -> normalize(S, nfc).

-spec normalize(string(), norm_form()) -> string().
normalize(S, nfc) when is_binary(S) -> unicode:characters_to_nfc_binary(S);
normalize(S, nfd) when is_binary(S) -> unicode:characters_to_nfd_binary(S);
normalize(S, nfkc) when is_binary(S) -> unicode:characters_to_nfkc_binary(S);
normalize(S, nfkd) when is_binary(S) -> unicode:characters_to_nfkd_binary(S).

-spec chars(string()) -> [string()].
chars(S) when is_binary(S) -> [<<C/utf8>> || <<C/utf8>> <= S].

-spec code_points(string()) -> [char()].
code_points(S) when is_binary(S) -> [C || <<C/utf8>> <= S].

-spec join([unicode:chardata()], string()) -> string().
join(List, Sep) when is_list(List), is_binary(Sep) ->
    iolist_to_binary(lists:join(Sep, List)).

-spec to_charlist(string()) -> charlist().
to_charlist(S) when is_binary(S) -> unicode:characters_to_list(S).

-spec to_integer(string()) -> integer().
to_integer(S) when is_binary(S) -> binary_to_integer(S).

-spec to_float(string()) -> float().
to_float(S) when is_binary(S) ->
    case string:to_integer(S) of
        {V, <<>>} -> float(V);
        _ -> binary_to_float(S)
    end.

-spec to_binary(string()) -> binary().
to_binary(S) when is_binary(S) -> S.

-spec to_atom(string()) -> atom().
to_atom(S) when is_binary(S) -> binary_to_atom(S, utf8).

-spec to_existing_atom(string()) -> atom().
to_existing_atom(S) when is_binary(S) -> binary_to_existing_atom(S, utf8).
