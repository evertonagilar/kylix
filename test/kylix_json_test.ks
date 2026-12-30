%% Differential test of the OTP json module: Kylix vs official Erlang.
-module(kylix_json_test).
-export([main/1, compare/1, large/1]).

-spec main([atom() | charlist()]) -> no_return().
main([run, File]) ->
    Results = cases(),
    ok = file:write_file(File, term_to_binary(Results)),
    halt();
main([large, File]) ->
    large([File]).

-spec compare([atom() | charlist()]) -> no_return().
compare([A, B]) ->
    [Fa, Fb] = [begin {ok, X} = file:read_file(F), binary_to_term(X) end || F <- [A, B]],
    Bad = [{K, V, W} || {{K, V}, {K, W}} <- lists:zip(Fa, Fb), V =/= W],
    [io:format("  DIFFERENT ~p~n    official: ~P~n    kylix:    ~P~n", [K, V, 30, W, 30])
     || {K, V, W} <- Bad],
    io:format("json: ~p of ~p equal~n", [length(Fa) - length(Bad), length(Fa)]),
    halt(min(1, length(Bad))).

-type jval() :: null | boolean() | number() | binary() | [jval()] | map().
-spec t(fun(() -> jval() | tuple() | list() | map())) -> {ok, jval() | tuple() | list() | map()} | {atom(), atom() | tuple()} | hung.
t(F) ->
    {_, M} = spawn_monitor(fun() -> exit(try {ok, F()} catch C:R -> {C, R} end) end),
    receive {'DOWN', M, _, _, V} -> V after 60000 -> hung end.

-spec dec(binary()) -> {ok, jval()} | {atom(), atom() | tuple()}.
dec(Bin) ->
    try {ok, json:decode(Bin)}
    catch C:R -> {C, R}
    end.

-spec cases() -> [{atom(), tuple() | hung}].
cases() ->
    [
        {numbers, t(fun numbers/0)},
        {strings, t(fun strings/0)},
        {string_1mb, t(fun string_1mb/0)},
        {structure, t(fun structure/0)},
        {one_of_two, t(fun one_of_two/0)},
        {written, t(fun written/0)},
        {deep_100k, t(fun deep_100k/0)},
        {streaming_cuts, t(fun streaming_cuts/0)},
        {streaming_errors, t(fun streaming_errors/0)},
        {random_roundtrip, t(fun random_roundtrip/0)}
    ].

%% json:decode/1 and decode/3 without functions give the same. In Kylix the first one is of the VM, and the other in Erlang.
-spec one_of_two() -> [true | {binary(), tuple(), tuple()}].
one_of_two() ->
    _ = rand:seed(exsss, {1, 2, 3}),
    Texts = [~B|{"a":1,"a":2,"b":{},"c":[],"\u00e9\ud83d\ude00":"x\n","":"\\/\b\f\r\t"}|, "[-0,-0.0,1e3,1E+2,123456789012345678901,123456789012345678,1.5e-3]",
        ~B| [ {"name":"a","long name of a key that is over thirty-two bytes":null,"x":true},{"name":"b","x":false},[[[]]],{"a":{"a":{"a":"é日本"}}} ] |,
        iolist_to_binary(json:encode(#{integer_to_binary(I) => [I, #{"k" => I / 3}] || I <- lists:seq(1, 200)}))],
    Trim = fun Trim(<<C, R/binary>>) when C =:= $\s; C =:= $\n; C =:= $\t; C =:= $\r -> Trim(R); Trim(B) -> B end,
    lists:usort([begin
        One = dec(B),
        Two = try json:decode(B, ok, #{}) of {V, ok, Rest} -> case Trim(Rest) of <<>> -> {ok, V}; <<C, _/binary>> -> {error, {invalid_byte, C}} end catch C:R -> {C, R} end,
        One =:= Two orelse {B, One, Two}
    end || T <- Texts, N <- lists:seq(1, 1500), B <- [mutated(T, N rem 4)]]).

%% json:encode/1 and encode/2, that is in Erlang, give the same text, and the same error.
-spec written() -> [jval() | tuple()].
written() ->
    _ = rand:seed(exsss, {4, 5, 6}),
    Of = fun(F) -> try iolist_to_binary(F()) catch C:R -> {C, R} end end,
    Fixed = [ok, null, undefined, 'é "x"', true, 1 bsl 80, -(1 bsl 63), 0.1, 1.0e22, -0.0, 5.0e-324, <<0:3>>, <<255>>, <<"a", 16#C3>>, {a}, self() =:= x, [a | b], [], #{}, [[]], #{[] => 1}, #{{} => 1}, #{1.5 => a, 2 => b, "c\n" => c, d => #{}},
        << <<C>> || C <- lists:seq(0, 127) >>, lists:foldl(fun(_, A) -> [A] end, [], lists:seq(1, 500)), #{1 => <<255>>}, [1, 2 | 3], lists:duplicate(300, "abcdefghij")],
    %% The order of the keys of a map is of each VM: here there is only one key, or the text is read again.
    Read = fun(B) when is_binary(B) -> try json:decode(B) catch _:_ -> B end; (E) -> E end,
    [begin
        One = Of(fun() -> json:encode(T) end),
        One =:= Of(fun() -> json:encode(T, fun(V, E) -> json:encode_value(V, E) end) end) orelse error({different, T}),
        Read(One)
    end || T <- Fixed ++ [value(5) || _ <- lists:seq(1, 1000)]].

-spec value(non_neg_integer()) -> jval().
value(0) -> rand:uniform(1000) - 500;
value(N) ->
    case rand:uniform(7) of
        1 -> [value(N - 1) || _ <- lists:seq(1, rand:uniform(4))];
        2 -> maps:from_list([{lists:nth(rand:uniform(4), [K, integer_to_binary(K), K / 7, list_to_atom([$a | integer_to_list(K)])]), value(N - 1)} || K <- lists:seq(1, rand:uniform(40))]);
        3 -> rand:uniform() * math:pow(10, rand:uniform(40) - 20);
        4 -> unicode:characters_to_binary([lists:nth(rand:uniform(8), [$a, $", $\\, $\n, 1, 233, 16#65E5, 16#1F600]) || _ <- lists:seq(1, rand:uniform(20))]);
        5 -> lists:nth(rand:uniform(5), [true, false, null, some, 'with "']);
        6 -> rand:uniform(1 bsl 40);
        7 -> value(0)
    end.

-spec mutated(binary(), non_neg_integer()) -> binary().
mutated(B, 0) -> B;
mutated(B, N) when byte_size(B) > 0 ->
    P = rand:uniform(byte_size(B)) - 1,
    <<X:P/binary, C, Y/binary>> = B,
    Other = binary:at("{}[]\",:\\u019-e. ", rand:uniform(17) - 1),
    mutated(case rand:uniform(4) of 1 -> <<X/binary, Y/binary>>; 2 -> <<X/binary, C, C, Y/binary>>; 3 -> <<X/binary, Other, Y/binary>>; 4 -> <<X/binary, C, Other, Y/binary>> end, N - 1);
mutated(B, _) -> B.

%% ---------------------------------------------------------------------------
%% 1. Numbers
%% ---------------------------------------------------------------------------

-spec numbers() -> [{binary(), tuple()}].
numbers() ->
    Big50 = binary:copy("9", 50),
    Big200 = <<$1, (binary:copy("0", 199))/binary, $7>>,
    ManyDigits = <<"0.", (binary:copy("1234567890", 50))/binary>>,
    ManyExp = <<(binary:copy("12345", 100))/binary, "e-250">>,
    ManyZeros = <<"1.", (binary:copy("0", 500))/binary, "1">>,
    Inputs = [
        "0", "-0", "1", "-1", "42",
        "9007199254740992", "-9007199254740993",
        Big50, <<$-, Big50/binary>>, Big200, <<$-, Big200/binary>>,
        "0.0", "-0.0", "1.5", "-1.5",
        "1e10", "1E-10", "1e308", "1.7976931348623157e308",
        "5e-324", "2.2250738585072014e-308",
        "1e400", "-1e400", "1E-400", "-1E-400",
        "1e999999", "1e-999999",
        ManyDigits, ManyExp, ManyZeros,
        %% Leading zeros and malformed numbers
        "00", "01", "-00", "-01", "+1",
        ".5", "1.", "1e", "1e+", "1e-",
        "-", "-.5", "01.5", "1.2.3",
        "NaN", "Infinity", "-Infinity"
    ],
    [{In, dec(In)} || In <- Inputs].

%% ---------------------------------------------------------------------------
%% 2. Strings: escapes, \^@, surrogates, invalid UTF-8, 1 MB string
%% ---------------------------------------------------------------------------

-spec strings() -> [{binary(), tuple()}].
strings() ->
    Inputs = [
        "\"\"",
        "\"hello world\"",
        "\"\\\"\\\\\\/\\b\\f\\n\\r\\t\"",
        "\"\\u0000\\u001f\\u007f\\u00e9\\u4e2d\"",
        %% Valid surrogate pairs
        "\"\\uD83D\\uDE00\"",
        "\"\\uD834\\uDD1E\"",
        "\"\\uD800\\uDC00\"",
        "\"\\uDBFF\\uDFFF\"",
        "\"a\\uD83D\\uDE00b\\uD834\\uDD1Ec\"",
        %% Control characters including \^@ (NUL = 0)
        <<$", 0, $">>,
        <<$", 1, $">>,
        <<$", 9, $">>,
        <<$", 10, $">>,
        <<$", 13, $">>,
        <<$", 31, $">>,
        %% Incomplete / invalid surrogates and escapes
        "\"\\uD83D\"",
        "\"\\uDE00\"",
        "\"\\uD83D\\u0041\"",
        "\"\\uD83D\\uD83D\"",
        "\"\\uDE00\\uD83D\"",
        "\"\\uD83D\\uDE0\"",
        "\"\\u123\"",
        "\"\\uZZZZ\"",
        "\"\\x41\"",
        "\"\\a\"",
        "\"unclosed",
        "\"unclosed\\",
        %% Invalid UTF-8 sequences inside JSON strings
        <<$", 16#80, $">>,
        <<$", 16#C0, 16#AF, $">>,
        <<$", 16#E0, 16#80, 16#AF, $">>,
        <<$", 16#ED, 16#A0, 16#80, $">>,
        <<$", 16#F4, 16#90, 16#80, 16#80, $">>,
        <<$", 16#FF, $">>,
        <<$", 16#C2, $">>,
        <<$", 16#E2, 16#82, $">>
    ],
    [{In, dec(In)} || In <- Inputs].

-spec string_1mb() -> {non_neg_integer(), binary(), non_neg_integer(), binary()}.
string_1mb() ->
    Body = binary:copy("abcdefghij", 104857), % 1,048,570 bytes (~1 MB)
    Json = <<$", Body/binary, $">>,
    Dec = json:decode(Json),
    true = (Dec =:= Body),
    Enc = iolist_to_binary(json:encode(Dec)),
    true = (Enc =:= Json),
    %% Also 1 MB with UTF-8 and escapes
    Unit = <<"olá\\n\\t\\uD83D\\uDE00"/utf8>>,
    Count = 1048576 div byte_size(Unit),
    Json2 = <<$", (binary:copy(Unit, Count))/binary, $">>,
    Dec2 = json:decode(Json2),
    Enc2 = iolist_to_binary(json:encode(Dec2)),
    Dec2Again = json:decode(Enc2),
    true = (Dec2 =:= Dec2Again),
    {byte_size(Dec), crypto:hash(sha256, Dec), byte_size(Dec2), crypto:hash(sha256, Dec2)}.

%% ---------------------------------------------------------------------------
%% 3. Structure: 100k nesting, duplicate keys, trailing commas, spaces, rest
%% ---------------------------------------------------------------------------

-spec structure() -> [{binary(), tuple()}].
structure() ->
    Inputs = [
        %% Duplicate keys
        "{\"a\":1,\"a\":2}",
        "{\"a\":1,\"b\":2,\"a\":3,\"b\":4}",
        "{\"x\":{\"k\":1,\"k\":2},\"x\":{\"k\":3}}",
        %% Trailing / extra commas
        "[1,2,]",
        "{\"a\":1,}",
        "[,]",
        "{,}",
        "[1,,2]",
        "{\"a\":1,,\"b\":2}",
        %% Whitespace (valid and invalid)
        " \t\r\n [ 1 , \t 2 \r\n ] \n ",
        <<11, "1">>,
        <<12, "1">>,
        <<16#C2, 16#A0, "1">>,
        <<16#EF, 16#BB, 16#BF, "1">>,
        %% Trailing data after valid JSON value
        "123 456",
        "true false",
        "\"a\"\"b\"",
        "{} []",
        "[] ,",
        "null x",
        "0a",
        %% Empty / invalid literals
        "",
        "   \t\r\n  ",
        "tru",
        "truee",
        "fals",
        "nul",
        "True",
        "NULL",
        "undefined"
    ],
    [{In, dec(In)} || In <- Inputs].

-spec deep_100k() -> {tuple(), tuple()}.
deep_100k() ->
    N = 100000,
    Open = binary:copy("[", N),
    Close = binary:copy("]", N),
    Closed = try
        V = json:decode(<<Open/binary, Close/binary>>),
        {ok, list_depth(V, 0)}
    catch C:R -> {C, R}
    end,
    Unclosed = try
        _ = json:decode(Open),
        unexpected_ok
    catch C2:R2 -> {C2, R2}
    end,
    {Closed, Unclosed}.

-spec list_depth(jval(), non_neg_integer()) -> non_neg_integer().
list_depth([Inner], Acc) -> list_depth(Inner, Acc + 1);
list_depth([], Acc) -> Acc + 1;
list_depth(_, Acc) -> Acc.

%% ---------------------------------------------------------------------------
%% 4. Streaming: decode_start / decode_continue cut at EVERY byte position
%% ---------------------------------------------------------------------------

-spec stream_chunks([binary()]) -> tuple().
stream_chunks(Chunks) ->
    try
        [First | Rest] = Chunks,
        St0 = json:decode_start(First, ok, #{}),
        stream_loop(Rest, St0)
    catch C:R -> {C, R}
    end.

-spec stream_loop([binary()], tuple()) -> tuple().
stream_loop([], {continue, Cont}) ->
    case json:decode_continue(end_of_input, Cont) of
        {Val, ok, Rest} -> {ok, Val, Rest};
        Other -> Other
    end;
stream_loop([H | T], {continue, Cont}) ->
    stream_loop(T, json:decode_continue(H, Cont));
stream_loop(Rest, {Val, ok, Left}) ->
    %% If trailing chunks exist, feed them to detect trailing garbage consistently
    Rem = iolist_to_binary([Left | Rest]),
    case string:trim(Rem, leading) of
        <<>> -> {ok, Val, <<>>};
        _ -> {trailing, Val, Rem}
    end.

-spec streaming_cuts() -> {pos_integer(), boolean(), boolean(), jval()}.
streaming_cuts() ->
    Sample = <<"{\"n\":-12345.67e+8,\"z\":-0.0,\"b\":[true,false,null],"
               "\"s\":\"hello\\n\\t\\\"\\\\\\u00e9\\uD83D\\uDE00\","
               "\"m\":{\"k1\":0,\"k2\":[1,2,3]}}"/utf8>>,
    Expected = json:decode(Sample),
    Len = byte_size(Sample),
    %% Cut at EVERY single byte position 0..Len
    AllOk = lists:all(fun(Pos) ->
        <<A:Pos/binary, B/binary>> = Sample,
        case stream_chunks([A, B]) of
            {ok, Val, <<>>} -> Val =:= Expected;
            _ -> false
        end
    end, lists:seq(0, Len)),
    %% Also 1 byte at a time
    OneByOne = stream_chunks([<<C>> || <<C>> <= Sample]),
    OneOk = case OneByOne of
        {ok, V1, <<>>} -> V1 =:= Expected;
        _ -> false
    end,
    {Len + 1, AllOk, OneOk, Expected}.

-spec streaming_errors() -> [{binary(), [tuple()]}].
streaming_errors() ->
    BadSamples = [
        "\"\\uD83D\"",
        "\"\\uD83D\\u0041\"",
        "1e+",
        "[1,]",
        "{\"a\":1,}",
        <<$", 16#ED, 16#A0, 16#80, $">>
    ],
    [begin
        Len = byte_size(S),
        Cuts = [begin
            <<A:P/binary, B/binary>> = S,
            stream_chunks([A, B])
        end || P <- lists:seq(0, Len)],
        {S, Cuts}
    end || S <- BadSamples].

%% ---------------------------------------------------------------------------
%% 5. Random round-trip with fixed seed (printed on failure)
%% ---------------------------------------------------------------------------

-spec random_roundtrip() -> binary().
random_roundtrip() ->
    Seed = {123456, 789012, 345678},
    S0 = rand:seed_s(exsss, Seed),
    {Hashes, _} = lists:mapfoldl(fun(Idx, St) ->
        {Val, St1} = rand_val(3, St),
        Bin = iolist_to_binary(json:encode(Val)),
        Dec = json:decode(Bin),
        case Dec =:= Val of
            true ->
                {crypto:hash(sha256, Bin), St1};
            false ->
                io:format("random_roundtrip FAILED seed=~p index=~p~n  val=~P~n  dec=~P~n",
                          [Seed, Idx, Val, 20, Dec, 20]),
                error({roundtrip_mismatch, Seed, Idx})
        end
    end, S0, lists:seq(1, 200)),
    crypto:hash(sha256, Hashes).

-spec rand_val(non_neg_integer(), rand:state()) -> {jval(), rand:state()}.
rand_val(0, St) ->
    {Kind, St1} = rand:uniform_s(6, St),
    rand_leaf(Kind, St1);
rand_val(Depth, St) ->
    {Kind, St1} = rand:uniform_s(8, St),
    case Kind of
        7 ->
            {Len, St2} = rand:uniform_s(6, St1),
            lists:mapfoldl(fun(_, S) -> rand_val(Depth - 1, S) end, St2, lists:seq(1, Len - 1));
        8 ->
            {Len, St2} = rand:uniform_s(6, St1),
            {Pairs, St3} = lists:mapfoldl(fun(_, S) ->
                {K, Sa} = rand_str(S),
                {V, Sb} = rand_val(Depth - 1, Sa),
                {{K, V}, Sb}
            end, St2, lists:seq(1, Len - 1)),
            {maps:from_list(Pairs), St3};
        _ ->
            rand_leaf(Kind, St1)
    end.

-spec rand_leaf(1..6, rand:state()) -> {jval(), rand:state()}.
rand_leaf(1, St) -> {null, St};
rand_leaf(2, St) -> {true, St};
rand_leaf(3, St) -> {false, St};
rand_leaf(4, St) ->
    {N, St1} = rand:uniform_s(1000000000000000000000000, St),
    {Sign, St2} = rand:uniform_s(2, St1),
    {if Sign == 1 -> N - 1; true -> -(N - 1) end, St2};
rand_leaf(5, St) ->
    {F, St1} = rand:uniform_s(St),
    {Sign, St2} = rand:uniform_s(2, St1),
    {if Sign == 1 -> F * 1000.0; true -> -F * 1000.0 end, St2};
rand_leaf(6, St) ->
    rand_str(St).

-spec rand_str(rand:state()) -> {binary(), rand:state()}.
rand_str(St) ->
    Alphabet = {
        "a", "Z", "0", " ", "\"", "\\", "/", "\n", "\t",
        <<"é"/utf8>>, <<"中"/utf8>>, <<"😀"/utf8>>
    },
    Size = tuple_size(Alphabet),
    {Len, St1} = rand:uniform_s(12, St),
    {Parts, St2} = lists:mapfoldl(fun(_, S) ->
        {I, S1} = rand:uniform_s(Size, S),
        {element(I, Alphabet), S1}
    end, St1, lists:seq(1, Len - 1)),
    {iolist_to_binary(Parts), St2}.

%% ---------------------------------------------------------------------------
%% 6. 10 MB file: time and peak memory (run with KYLIX_TARGET=8MB vs official)
%% ---------------------------------------------------------------------------

-spec large([atom() | charlist()]) -> no_return().
large([OutFile]) ->
    Path = ~f"/tmp/kylix_json_10mb.{{os:getpid()}}.json",
    try
        ok = write_10mb(Path),
        {ok, Bin} = file:read_file(Path),
        Size = byte_size(Bin),
        T0 = erlang:monotonic_time(millisecond),
        {Count, Hash} = stream_decode_file(Path),
        T1 = erlang:monotonic_time(millisecond),
        WallMs = T1 - T0,
        HwmKb = proc_vm_hwm_kb(),
        MemKb = erlang:memory(total) div 1024,
        io:format("json 10MB (~s): size=~p bytes, items=~p, wall=~p ms, VmHWM=~p kB, erl_mem=~p kB~n",
                  [vm_name(), Size, Count, WallMs, HwmKb, MemKb]),
        ok = file:write_file(OutFile, term_to_binary({Size, Count, Hash}))
    after
        _ = file:delete(Path)
    end,
    halt().

-spec vm_name() -> charlist().
vm_name() ->
    case erlang:is_builtin(kylix_helper, list, 0) of
        true -> "kylix";
        false -> "official"
    end.

-spec write_10mb(binary()) -> ok.
write_10mb(Path) ->
    %% ~147 bytes per object x 72,000 items ~= 10.6 MB
    Item = <<"{\"id\":123456,\"name\":\"item_alpha_beta_gamma\",\"ok\":true,"
             "\"score\":98.765,\"tags\":[\"one\",\"two\",\"three\"],"
             "\"note\":\"hello\\nworld \\uD83D\\uDE00\",\"extra\":null}">>,
    {ok, Fd} = file:open(Path, [write, raw, binary]),
    ok = file:write(Fd, <<"[">>),
    write_items(Fd, Item, 72000, true),
    ok = file:write(Fd, <<"]">>),
    ok = file:close(Fd).

-spec write_items(file:io_device(), binary(), non_neg_integer(), boolean()) -> ok.
write_items(_Fd, _Item, 0, _First) ->
    ok;
write_items(Fd, Item, N, true) ->
    ok = file:write(Fd, Item),
    write_items(Fd, Item, N - 1, false);
write_items(Fd, Item, N, false) ->
    Chunk = min(N, 256),
    Data = binary:copy(<<",", Item/binary>>, Chunk),
    ok = file:write(Fd, Data),
    write_items(Fd, Item, N - Chunk, false).

%% Decode the 10 MB array incrementally in 64 KB chunks using json:decode_start/3
%% and json:decode_continue/2 with custom array_push so peak memory stays bounded
%% even under KYLIX_TARGET=8MB.
-spec stream_decode_file(binary()) -> {non_neg_integer(), binary()}.
stream_decode_file(Path) ->
    {ok, Fd} = file:open(Path, [read, raw, binary]),
    try
        Push = fun(Elem, {N, Ctx}) ->
            Key = case Elem of
                #{<<"id">> := Id, <<"ok">> := true} -> integer_to_binary(Id);
                _ -> <<"x">>
            end,
            {N + 1, crypto:hash_update(Ctx, Key)}
        end,
        Decoders = #{
            array_start => fun(_) -> {0, crypto:hash_init(sha256)} end,
            array_push => Push,
            array_finish => fun({N, Ctx}, Acc) -> {{N, crypto:hash_final(Ctx)}, Acc} end
        },
        case file:read(Fd, 65536) of
            {ok, First} ->
                St0 = json:decode_start(First, ok, Decoders),
                stream_file_loop(Fd, St0);
            eof ->
                error(empty_file)
        end
    after
        _ = file:close(Fd)
    end.

-spec stream_file_loop(file:io_device(), tuple()) -> {non_neg_integer(), binary()}.
stream_file_loop(Fd, {continue, Cont}) ->
    case file:read(Fd, 65536) of
        {ok, Chunk} ->
            stream_file_loop(Fd, json:decode_continue(Chunk, Cont));
        eof ->
            {{N, Hash}, ok, _} = json:decode_continue(end_of_input, Cont),
            {N, Hash}
    end;
stream_file_loop(_Fd, {{N, Hash}, ok, _}) ->
    {N, Hash}.

-spec proc_vm_hwm_kb() -> non_neg_integer().
proc_vm_hwm_kb() ->
    case file:read_file("/proc/self/status") of
        {ok, Bin} ->
            case binary:split(Bin, <<"VmHWM:">>) of
                [_, Rest] ->
                    Line = hd(binary:split(Rest, <<"\n">>)),
                    case string:to_integer(string:trim(Line)) of
                        {N, _} when is_integer(N) -> N;
                        _ -> 0
                    end;
                _ -> 0
            end;
        _ -> 0
    end.
