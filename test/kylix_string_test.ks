%% Differential conformance tests for kylix_string and string() methods (#153 Stage 4).
%% Runs identically on the Kylix VM and on official Erlang/OTP.
-module(kylix_string_test).
-export([run/0]).

-spec run() -> no_return().
run() ->
    Tests = [
        {"inspection: length, byte_size, graphemes", fun test_lengths/0},
        {"inspection: is_empty, is_blank, char_at, first, last, tail", fun test_access/0},
        {"inspection: contains, starts_with, ends_with, compare_to, equals_ignore_case", fun test_checks/0},
        {"inspection: index_of, last_index_of, count", fun test_indices/0},
        {"inspection: matches with ~r regex and flags", fun test_matches/0},
        {"transformation: upper, lower, capitalize, trim variants", fun test_case_trim/0},
        {"transformation: substring, take, drop", fun test_slices/0},
        {"transformation: replace, replace_all, replace_first (literal and ~r)", fun test_replace/0},
        {"transformation: split (literal, regex, empty, limit), lines, words, indent", fun test_split_lines/0},
        {"complementary: reverse, repeat, concat, pad_start, pad_end, normalize", fun test_complementary/0},
        {"conversions: chars, code_points, join, to_charlist, to_integer, to_float, to_atom", fun test_conversions/0},
        {"chained methods and static type inference", fun test_chains/0}
    ],
    Bad = [Name || {Name, F} <- Tests, not one(Name, F)],
    io:format("string: ~w of ~w passed~n", [length(Tests) - length(Bad), length(Tests)]),
    halt(length(Bad)).

-spec one(charlist(), fun(() -> ok)) -> boolean().
one(Name, F) ->
    try F(), true
    catch C:R:St ->
        io:format("  FAILED ~ts: ~0tp~n    ~0tp~n", [Name, {C, R}, lists:sublist(St, 4)]),
        false
    end.

-spec test_lengths() -> ok.
test_lengths() ->
    0 = "".length(),
    0 = "".byte_size(),
    0 = "".grapheme_length(),
    [] = "".graphemes(),
    4 = "café".length(),
    5 = "café".byte_size(),
    4 = "café".grapheme_length(),
    1 = "😀".length(),
    4 = "😀".byte_size(),
    1 = "😀".grapheme_length(),
    5 = "Olá 🚀".length(),
    9 = "Olá 🚀".byte_size(),
    %% Combining character: e + combining acute accent = 2 code points, 1 grapheme
    Decomposed = "e\x{0301}",
    2 = Decomposed.length(),
    1 = Decomposed.grapheme_length(),
    [Decomposed] = Decomposed.graphemes(),
    ["c", "a", "f", "é"] = "café".graphemes(),
    %% Module-call equivalence
    4 = kylix_string:length("café"),
    5 = kylix_string:byte_size("café"),
    ok.

-spec test_access() -> ok.
test_access() ->
    true = "".is_empty(),
    false = " ".is_empty(),
    true = "".is_blank(),
    true = "  \t\r\n  ".is_blank(),
    true = "\x{00A0}\x{2003}".is_blank(),
    false = " a ".is_blank(),
    undefined = "".char_at(0),
    undefined = "café".char_at(-1),
    "c" = "café".char_at(0),
    "a" = "café".char_at(1),
    "f" = "café".char_at(2),
    "é" = "café".char_at(3),
    undefined = "café".char_at(4),
    "🚀" = "Olá 🚀".char_at(4),
    undefined = "".first(),
    undefined = "".last(),
    "c" = "café".first(),
    "é" = "café".last(),
    "🚀" = "Olá 🚀".last(),
    "" = "".tail(),
    "afé" = "café".tail(),
    "" = "🚀".tail(),
    ok.

-spec test_checks() -> ok.
test_checks() ->
    true = "café".contains(""),
    true = "".contains(""),
    true = "café".contains("fé"),
    false = "café".contains("fe"),
    true = "Olá 🚀".contains("🚀"),
    true = "café".starts_with(""),
    true = "café".starts_with("ca"),
    false = "café".starts_with("fé"),
    true = "café".ends_with(""),
    true = "café".ends_with("fé"),
    false = "café".ends_with("ca"),
    true = "Café".equals_ignore_case("CAFÉ"),
    true = "straße".equals_ignore_case("STRASSE"),
    false = "abc".equals_ignore_case("abd"),
    0 = "café".compare_to("café"),
    -1 = "a".compare_to("b"),
    1 = "b".compare_to("a"),
    -1 = "a".compare_to("é"),
    -1 = "é".compare_to("🚀"),
    ok.

-spec test_indices() -> ok.
test_indices() ->
    0 = "café".index_of(""),
    0 = "".index_of(""),
    3 = "café".index_of("é"),
    undefined = "café".index_of("x"),
    4 = "Olá 🚀!".index_of("🚀"),
    5 = "Olá 🚀!".index_of("!"),
    4 = "café".last_index_of(""),
    0 = "".last_index_of(""),
    4 = "abéabé".last_index_of("b"),
    5 = "abéabé".last_index_of("é"),
    undefined = "abéabé".last_index_of("z"),
    0 = "banana".count(""),
    3 = "banana".count("a"),
    2 = "banana".count("na"),
    1 = "aaaa".count("aaa"),
    2 = "é-é".count("é"),
    ok.

-spec test_matches() -> ok.
test_matches() ->
    true = "12345".matches(~r"^[0-9]+$"),
    false = "123a5".matches(~r"^[0-9]+$"),
    true = "Olá".matches(~r"^olá$"i),
    false = "Olá".matches(~r"^olá$"),
    true = "a\nb".matches(~r"^b$"m),
    true = "a\nb".matches(~r"a.b"s),
    %% Raw string must NOT be accepted as regex
    NotRegex = opaque_val("abc"),
    rejected = try "abc".matches(NotRegex) catch error:function_clause -> rejected end,
    ok.

-spec opaque_val(T) -> T when T :: term().
opaque_val(X) -> X.

-spec test_case_trim() -> ok.
test_case_trim() ->
    "CAFÉ" = "café".upper(),
    "café" = "CAFÉ".lower(),
    "" = "".capitalize(),
    "Café" = "cAFÉ".capitalize(),
    "Olá mundo" = "OLÁ MUNDO".capitalize(),
    "olá" = "  \t\nolá\r\n  ".trim(),
    "olá" = "---olá---".trim("-"),
    "olá  " = "  olá  ".trim_start(),
    "olá---" = "---olá---".trim_start("-"),
    "  olá" = "  olá  ".trim_end(),
    "---olá" = "---olá---".trim_end("-"),
    ok.

-spec test_slices() -> ok.
test_slices() ->
    %% 0-based, end-exclusive [Start, End)
    "af" = "café".substring(1, 3),
    "fé" = "café".substring(2),
    "café" = "café".substring(0, 4),
    "café" = "café".substring(-5, 99),
    "" = "café".substring(3, 3),
    "" = "café".substring(3, 1),
    "" = "café".substring(10),
    "á 🚀" = "Olá 🚀!".substring(2, 5),
    "🚀" = "Olá 🚀!".substring(4, 5),
    "" = "café".take(0),
    "" = "café".take(-1),
    "ca" = "café".take(2),
    "café" = "café".take(10),
    "café" = "café".drop(0),
    "café" = "café".drop(-1),
    "fé" = "café".drop(2),
    "" = "café".drop(10),
    ok.

-spec test_replace() -> ok.
test_replace() ->
    "a-b-c" = "a b c".replace(" ", "-"),
    "a-b-c" = "a b c".replace_all(" ", "-"),
    "a-b c" = "a b c".replace_first(" ", "-"),
    "abc" = "abc".replace("", "x"),
    "a_b_c" = "a123b456c".replace(~r"[0-9]+", "_"),
    "a_b456c" = "a123b456c".replace_first(~r"[0-9]+", "_"),
    "X-X" = "é-É".replace(~r"é"i, "X"),
    ok.

-spec test_split_lines() -> ok.
test_split_lines() ->
    ["a", "b", "c"] = "a,b,c".split(","),
    ["a", "b,c"] = "a,b,c".split(",", 2),
    ["a,b,c"] = "a,b,c".split(",", 1),
    ["c", "a", "f", "é"] = "café".split(""),
    ["c", "afé"] = "café".split("", 2),
    ["a", "b", "c"] = "a12b34c".split(~r"[0-9]+"),
    ["a", "b34c"] = "a12b34c".split(~r"[0-9]+", 2),
    [] = "".lines(),
    ["a", "b"] = "a\nb".lines(),
    ["a", "b"] = "a\nb\n".lines(),
    ["a", "b", ""] = "a\nb\n\n".lines(),
    ["a", "b"] = "a\r\nb\r\n".lines(),
    [] = "".words(),
    [] = "   \t\n ".words(),
    ["olá", "mundo", "🚀"] = "  olá   mundo\t🚀\n".words(),
    "" = "".indent(2),
    "  a\n  b\n" = "a\nb".indent(2),
    "a\n  b\n" = "  a\n    b".indent(-2),
    "a\nb\n" = " a\n\tb".indent(-4),
    ok.

-spec test_complementary() -> ok.
test_complementary() ->
    "" = "".reverse(),
    "🚀 éfac" = "café 🚀".reverse(),
    "" = "ab".repeat(0),
    "ababab" = "ab".repeat(3),
    "olá mundo" = "olá ".concat("mundo"),
    "00042" = "42".pad_start(5, "0"),
    "   42" = "42".pad_start(5),
    "42" = "42".pad_start(2, "0"),
    "42..." = "42".pad_end(5, "."),
    "42   " = "42".pad_end(5),
    "ab-ab" = "ab".pad_start(5, "ab-"),
    Decomp = "e\x{0301}",
    Comp = "é",
    Comp = Decomp.normalize(),
    Comp = Decomp.normalize(nfc),
    Decomp = Comp.normalize(nfd),
    "fi" = "\x{FB01}".normalize(nfkc),
    ok.

-spec test_conversions() -> ok.
test_conversions() ->
    ["c", "a", "f", "é"] = "café".chars(),
    [$c, $a, $f, $é] = "café".code_points(),
    ~s"café" = "café".to_charlist(),
    "a, b, c" = kylix_string:join(["a", "b", "c"], ", "),
    "a, b, c" = ["a", "b", "c"].join(", "),
    42 = "42".to_integer(),
    -7 = "-7".to_integer(),
    1.5 = "1.5".to_float(),
    3.0 = "3".to_float(),
    <<"olá"/utf8>> = "olá".to_binary(),
    hello = "hello".to_atom(),
    hello = "hello".to_existing_atom(),
    ok.

-spec normalize_name(string()) -> string().
normalize_name(Raw) ->
    Clean = Raw.trim().lower().replace(" ", "_"),
    [H | T] = Clean,
    H.upper() ++ T.

-spec test_chains() -> ok.
test_chains() ->
    "everton_agilar" = "  Everton Agilar  ".trim().lower().replace(" ", "_"),
    "Everton_agilar" = normalize_name("  Everton Agilar  "),
    ["ANA", "BIA"] = [from N in " ana , , bia ".split(",") where not N.is_blank() select N.trim().upper()],
    ok.
