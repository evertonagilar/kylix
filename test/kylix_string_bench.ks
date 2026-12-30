%% Reproducible string benchmarks comparing Kylix baseline, Kylix Rust BIFs, and OTP 29 (#153).
-module(kylix_string_bench).
-export([run/1, table/1]).

-spec table([charlist()]) -> ok.
table(Files) ->
    All = [maps:from_list(element(2, file:consult(F))) || F <- Files],
    [First | _] = All,
    Names = [N || {N, _} <- element(2, file:consult(hd(Files)))],
    Ratio = fun(N, M) -> map_get(N, First) / max(map_get(N, M), 0.005) end,
    GeoMean = fun(L) -> math:exp(lists:sum(L) / length(L)) end,
    io:format("~-22s~ts~n", ["benchmark (p50 ms)", [io_lib:format("~20ts", [filename:basename(F, ".bench")]) || F <- Files]]),
    [io:format("~-22s~ts~n", [N, [io_lib:format("~11.2f ~7.2fx", [map_get(N, M), Ratio(N, M)]) || M <- All]]) || N <- Names],
    io:format("~-22s~ts~n", ["geomean speedup", [io_lib:format("~19.2fx", [GeoMean([math:log(Ratio(N, M)) || N <- Names])]) || M <- All]]),
    ok.

-spec run(charlist()) -> ok.
run(File) ->
    Ascii1k = binary:copy("The quick brown fox jumps over the lazy dog 0123456789. ", 18),
    Utf8_1k = binary:copy("Olá, mundo! Café com pão de queijo ☕🚀 2026. ", 22),
    Utf8_64k = binary:copy(Utf8_1k, 64),
    PaddedAscii = "    \t  " ++ Ascii1k ++ "  \r\n   ",
    PaddedUtf8 = "\x{00A0}\x{2003}  " ++ Utf8_1k ++ "  \x{3000}\n",
    Csv1k = binary:copy("alpha,beta,gamma,delta,epsilon,", 32),
    Lines1k = binary:copy("line one\nline two\r\nline three\n", 34),
    Cases = [
        {is_utf8_ascii_1k,  fun() -> rep(2000, fun() -> is_valid_str(Ascii1k) end) end},
        {is_utf8_utf8_1k,   fun() -> rep(2000, fun() -> is_valid_str(Utf8_1k) end) end},
        {is_utf8_utf8_64k,  fun() -> rep(50,   fun() -> is_valid_str(Utf8_64k) end) end},
        {length_ascii_1k,   fun() -> rep(2000, fun() -> Ascii1k.length() end) end},
        {length_utf8_1k,    fun() -> rep(2000, fun() -> Utf8_1k.length() end) end},
        {char_at_ascii,     fun() -> rep(2000, fun() -> Ascii1k.char_at(500) end) end},
        {char_at_utf8,      fun() -> rep(2000, fun() -> Utf8_1k.char_at(400) end) end},
        {substring_ascii,   fun() -> rep(2000, fun() -> Ascii1k.substring(100, 700) end) end},
        {substring_utf8,    fun() -> rep(2000, fun() -> Utf8_1k.substring(100, 500) end) end},
        {starts_ends_with,  fun() -> rep(10000, fun() -> {Ascii1k.starts_with("The quick"), Ascii1k.ends_with("89. ")} end) end},
        {contains_miss,     fun() -> rep(5000, fun() -> Utf8_1k.contains("inexistente") end) end},
        {index_of_utf8,     fun() -> rep(2000, fun() -> Utf8_1k.index_of("2026") end) end},
        {last_index_utf8,   fun() -> rep(2000, fun() -> Utf8_1k.last_index_of("Café") end) end},
        {trim_ascii,        fun() -> rep(5000, fun() -> PaddedAscii.trim() end) end},
        {trim_utf8,         fun() -> rep(5000, fun() -> PaddedUtf8.trim() end) end},
        {upper_ascii,       fun() -> rep(1000, fun() -> Ascii1k.upper() end) end},
        {lower_ascii,       fun() -> rep(1000, fun() -> Ascii1k.lower() end) end},
        {reverse_ascii,     fun() -> rep(1000, fun() -> Ascii1k.reverse() end) end},
        {reverse_utf8,      fun() -> rep(1000, fun() -> Utf8_1k.reverse() end) end},
        {replace_1k,        fun() -> rep(1000, fun() -> Ascii1k.replace("fox", "wolf") end) end},
        {split_1k,          fun() -> rep(500,  fun() -> Csv1k.split(",") end) end},
        {words_1k,          fun() -> rep(200,  fun() -> Utf8_1k.words() end) end},
        {lines_1k,          fun() -> rep(500,  fun() -> Lines1k.lines() end) end},
        {count_1k,          fun() -> rep(2000, fun() -> Utf8_1k.count("Café") end) end}
    ],
    Times = [begin
        F(), %% warmup
        Samples = lists:sort([measure(F) || _ <- lists:seq(1, 7)]),
        P50 = lists:nth(4, Samples),
        {Name, P50 / 1000.0}
    end || {Name, F} <- Cases],
    ok = file:write_file(File, [io_lib:format("~p.~n", [T]) || T <- Times]),
    ok.

-spec is_valid_str(binary()) -> boolean().
is_valid_str(X) -> X is string().

-spec measure(fun(() -> ok)) -> non_neg_integer().
measure(F) ->
    garbage_collect(),
    element(1, timer:tc(F)).

-spec rep(non_neg_integer(), fun(() -> ok | boolean() | integer() | binary() | [binary()] | {boolean(), boolean()})) -> ok.
rep(0, _) -> ok;
rep(N, F) -> F(), rep(N - 1, F).
