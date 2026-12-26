%% Differential, cross-compatibility, streaming, and GC/memory tests for the zstd module.
%% Runs against official Erlang (OTHER) and Kylix, following the model of kylix_crypto_test:
%%   main([first, File])         -> runs fixed() + made() and writes them to File
%%   main([second, Theirs, Mine])-> verifies accept() on Theirs (cross-decompress), writes Mine
%%   compare([A, B])             -> compares fixed() results between official Erlang and Kylix
%%   leak()                      -> creates thousands of abandoned contexts without close/1
%%                                  and verifies RSS stays bounded (no resource leak)
-module(kylix_zstd_test).
-compile(nowarn_types).
-export([main/1, compare/1, leak/0]).

main([first, File]) ->
    save(File),
    halt();
main([second, Theirs, Mine]) ->
    {ok, B} = file:read_file(Theirs),
    {_, Given} = binary_to_term(B),
    save(Mine),
    Bad = [K || {K, V} <- Given,
                try accept(K, V) of true -> false; _ -> true catch _:_ -> true end],
    [io:format("  REFUSED ~p~n", [K]) || K <- Bad],
    halt(min(1, length(Bad))).

save(File) ->
    ok = file:write_file(File, term_to_binary({fixed(), made()})).

compare([A, B]) ->
    [{Fa, _}, {Fb, _}] = [begin {ok, X} = file:read_file(F), binary_to_term(X) end || F <- [A, B]],
    Bad = [{K, V, W} || {{K, V}, {K, W}} <- lists:zip(Fa, Fb), V =/= W],
    [io:format("  DIFFERENT ~p~n    official: ~P~n    kylix:    ~P~n", [K, V, 30, W, 30])
     || {K, V, W} <- Bad],
    io:format("zstd: ~p of ~p equal~n", [length(Fa) - length(Bad), length(Fa)]),
    halt(min(1, length(Bad))).

%% Only class and reason (stack traces differ between VMs).
t(F) ->
    try F() of
        V when is_reference(V) -> ref;
        V -> {ok, V}
    catch
        C:R -> {C, R}
    end.

data() ->
    <<"The quick brown fox jumps over the lazy dog. ",
      "Pack my box with five dozen liquor jugs. ",
      "Sphinx of black quartz, judge my vow!">>.

bytes(N) ->
    binary:part(iolist_to_binary([<<X:32>> || X <- lists:seq(1, N div 4 + 1)]), 0, N).

raw_dict() ->
    <<"common prefix: {\"service\":\"kcri\",\"layer\":\"application/vnd.oci.image.layer.v1.tar+zstd\"} ">>.

fixed() ->
    D = data(),
    Big = bytes(320000),
    Comp = iolist_to_binary(zstd:compress(D)),
    CompChk = iolist_to_binary(zstd:compress(D, #{checksumFlag => true})),
    %% Bit-flip inside payload of checksummed frame to trigger checksum error
    CorruptChk = begin
        Sz = byte_size(CompChk),
        <<Pre:(Sz - 2)/binary, Byte:8, Last:8>> = CompChk,
        <<Pre/binary, (Byte bxor 16#FF):8, Last:8>>
    end,
    Skip = <<16#50, 16#2A, 16#4D, 16#18, 4:32/little, "test">>,
    {ok, StreamCtx} = zstd:context(compress),
    {continue, Sc1} = zstd:stream(StreamCtx, <<"hello ">>),
    {done, Sc2} = zstd:finish(StreamCtx, <<"world">>),
    StreamedFrame = iolist_to_binary([Sc1, Sc2]),
    ok = zstd:close(StreamCtx),

    lists:flatten([
        %% 1. Basic compress & decompress
        {empty_bin, t(fun() -> iolist_to_binary(zstd:decompress(zstd:compress(<<>>))) end)},
        {empty_iolist, t(fun() -> iolist_to_binary(zstd:decompress(zstd:compress([]))) end)},
        {small, t(fun() -> iolist_to_binary(zstd:decompress(zstd:compress(D))) end)},
        {iolist_in, t(fun() -> iolist_to_binary(zstd:decompress(zstd:compress(["abc", [<<"def">>, $g]]))) end)},
        {big_320k, t(fun() -> Big =:= iolist_to_binary(zstd:decompress(zstd:compress(Big))) end)},
        {multi_frame, t(fun() -> iolist_to_binary(zstd:decompress([Comp, Comp, Comp])) end)},
        {compress_ctx, t(fun() ->
            {ok, C} = zstd:context(compress, #{compressionLevel => 5}),
            {ok, Dc} = zstd:context(decompress),
            R1 = iolist_to_binary(zstd:decompress(zstd:compress(D, C), Dc)),
            R2 = iolist_to_binary(zstd:decompress(zstd:compress(<<"second">>, C), Dc)),
            ok = zstd:close(C),
            ok = zstd:close(Dc),
            {R1, R2}
        end)},

        %% 2. Compression levels and strategies
        [{{level, L}, t(fun() -> D =:= iolist_to_binary(zstd:decompress(zstd:compress(D, #{compressionLevel => L}))) end)}
         || L <- [-5, 0, 1, 3, 9, 19]],
        [{{strategy, S}, t(fun() ->
            {ok, C} = zstd:context(compress),
            ok = zstd:set_parameter(C, strategy, S),
            Got = zstd:get_parameter(C, strategy),
            Out = iolist_to_binary(zstd:decompress(zstd:compress(D, C))),
            ok = zstd:close(C),
            {Got, Out =:= D}
        end)} || S <- [default, fast, dfast, greedy, lazy, lazy2, btlazy2, btopt, btultra, btultra2]],

        %% 3. Streaming: stream/2, flush/1, finish/2, reset/1
        {stream_chunks, t(fun() ->
            {ok, C} = zstd:context(compress),
            {continue, A1} = zstd:stream(C, <<"hello ">>),
            {continue, A2} = zstd:flush(C),
            {continue, A3} = zstd:stream(C, ["stream ", <<"world">>]),
            {done, A4} = zstd:finish(C, <<"!">>),
            Compressed = iolist_to_binary([A1, A2, A3, A4]),
            {ok, Dc} = zstd:context(decompress),
            Decomp = decompress_by_chunks(Dc, Compressed, 5),
            ok = zstd:close(C),
            ok = zstd:close(Dc),
            Decomp
        end)},
        {stream_big_chunks, t(fun() ->
            {ok, C} = zstd:context(compress),
            Compressed = compress_by_chunks(C, Big, 16384),
            {ok, Dc} = zstd:context(decompress),
            Decomp = decompress_by_chunks(Dc, Compressed, 777),
            ok = zstd:close(C),
            ok = zstd:close(Dc),
            Decomp =:= Big
        end)},
        {stream_reset_compress, t(fun() ->
            {ok, C} = zstd:context(compress, #{compressionLevel => 7}),
            {continue, _} = zstd:stream(C, <<"abandoned partial data">>),
            ok = zstd:reset(C),
            Lvl = zstd:get_parameter(C, compressionLevel),
            {done, Out} = zstd:finish(C, <<"fresh data">>),
            ok = zstd:close(C),
            {Lvl, iolist_to_binary(zstd:decompress(Out))}
        end)},
        {stream_reset_decompress, t(fun() ->
            {ok, Dc} = zstd:context(decompress),
            {continue, _} = zstd:stream(Dc, binary:part(Comp, 0, 6)),
            ok = zstd:reset(Dc),
            {done, Out} = zstd:finish(Dc, Comp),
            ok = zstd:close(Dc),
            iolist_to_binary(Out) =:= D
        end)},
        {pledged_ok, t(fun() ->
            {ok, C} = zstd:context(compress, #{pledgedSrcSize => 10}),
            {continue, A} = zstd:stream(C, <<"12345">>),
            {done, B} = zstd:finish(C, <<"67890">>),
            Hdr = zstd:get_frame_header([A, B]),
            ok = zstd:close(C),
            {Hdr, iolist_to_binary(zstd:decompress([A, B]))}
        end)},
        {pledged_mismatch, t(fun() ->
            {ok, C} = zstd:context(compress, #{pledgedSrcSize => 5}),
            {continue, _} = zstd:stream(C, <<"123">>),
            zstd:finish(C, <<"456">>)
        end)},

        %% 4. Parameters: set_parameter & get_parameter
        {params_int, t(fun() ->
            {ok, C} = zstd:context(compress),
            Defaults = [zstd:get_parameter(C, K) || K <- [
                compressionLevel, windowLog, hashLog, chainLog, searchLog,
                minMatch, targetLength, targetCBlockSize,
                ldmHashLog, ldmMinMatch, ldmBucketSizeLog, ldmHashRateLog]],
            ok = zstd:set_parameter(C, compressionLevel, 11),
            ok = zstd:set_parameter(C, windowLog, 14),
            ok = zstd:set_parameter(C, targetCBlockSize, 1340),
            After = [zstd:get_parameter(C, K) || K <- [compressionLevel, windowLog, targetCBlockSize]],
            ok = zstd:close(C),
            {Defaults, After}
        end)},
        {params_flags_header, t(fun() ->
            C1 = iolist_to_binary(zstd:compress(D, #{checksumFlag => true, contentSizeFlag => true})),
            C2 = iolist_to_binary(zstd:compress(D, #{checksumFlag => false, contentSizeFlag => false})),
            C3 = iolist_to_binary(zstd:compress(D, #{enableLongDistanceMatching => true})),
            {zstd:get_frame_header(C1), zstd:get_frame_header(C2),
             D =:= iolist_to_binary(zstd:decompress(C3))}
        end)},
        {params_decompress, t(fun() ->
            {ok, Dc} = zstd:context(decompress),
            D0 = zstd:get_parameter(Dc, windowLogMax),
            ok = zstd:set_parameter(Dc, windowLogMax, 20),
            D1 = zstd:get_parameter(Dc, windowLogMax),
            ok = zstd:close(Dc),
            {D0, D1}
        end)},

        %% 5. Dictionaries: dict/2, dict/3, get_dict_id/1, dictionary param
        {dict_raw_param, t(fun() ->
            Dict = raw_dict(),
            Payload = <<Dict/binary, " payload 12345">>,
            C = zstd:compress(Payload, #{dictionary => Dict}),
            Out = iolist_to_binary(zstd:decompress(C, #{dictionary => Dict})),
            WrongErr = t(fun() -> zstd:decompress(C, #{dictionary => <<"wrong dictionary">>}) end),
            {Out =:= Payload, WrongErr}
        end)},
        {dict_cdict_ddict, t(fun() ->
            Dict = raw_dict(),
            Payload = <<Dict/binary, " repeated ", Dict/binary>>,
            {ok, CDict} = zstd:dict(compress, Dict, #{compressionLevel => 5}),
            {ok, DDict} = zstd:dict(decompress, Dict),
            Ids = {zstd:get_dict_id(CDict), zstd:get_dict_id(DDict), zstd:get_dict_id(Dict)},
            C = zstd:compress(Payload, #{dictionary => CDict}),
            Out = iolist_to_binary(zstd:decompress(C, #{dictionary => DDict})),
            %% Reset dictionary to empty <<>>
            {ok, Ctx} = zstd:context(compress, #{dictionary => CDict}),
            ok = zstd:set_parameter(Ctx, dictionary, <<>>),
            CNoDict = zstd:compress(Payload, Ctx),
            OutNoDict = iolist_to_binary(zstd:decompress(CNoDict)),
            ok = zstd:close(Ctx),
            {Ids, Out =:= Payload, OutNoDict =:= Payload}
        end)},
        {dict_id_magic, t(fun() ->
            %% Raw binary with zstd dict magic 0xEC30A437 (LE) and dictID = 12345
            FakeDict = <<16#37, 16#A4, 16#30, 16#EC, 12345:32/little, 0:64>>,
            zstd:get_dict_id(FakeDict)
        end)},
        {dict_load_iolist, t(fun() ->
            {ok, C} = zstd:context(compress),
            R = zstd:set_parameter(C, dictionary, ["ab", <<"cd">>]),
            ok = zstd:close(C),
            R
        end)},

        %% 6. get_frame_header/1
        {header_normal, t(fun() -> zstd:get_frame_header(Comp) end)},
        {header_iolist, t(fun() -> zstd:get_frame_header([binary:part(Comp, 0, 3), binary:part(Comp, 3, byte_size(Comp) - 3)]) end)},
        {header_streamed, t(fun() -> zstd:get_frame_header(StreamedFrame) end)},
        {header_skippable, t(fun() -> zstd:get_frame_header(Skip) end)},
        {header_garbage, t(fun() -> zstd:get_frame_header(<<"not a zstd frame at all">>) end)},
        {header_badarg, t(fun() -> zstd:get_frame_header(123) end)},

        %% 7. Corrupted data & truncated frames
        {corrupt_garbage, t(fun() -> zstd:decompress(<<"not zstd data">>) end)},
        {corrupt_checksum, t(fun() -> zstd:decompress(CorruptChk) end)},
        {trunc_frame, t(fun() -> iolist_to_binary(zstd:decompress(binary:part(Comp, 0, 6))) end)},

        %% 8. Controlling process & lifecycle errors
        {other_proc, t(fun() ->
            {ok, C} = zstd:context(compress),
            {ok, Dc} = zstd:context(decompress),
            Self = self(),
            spawn(fun() ->
                Self ! {
                    t(fun() -> zstd:stream(C, <<"a">>) end),
                    t(fun() -> zstd:set_parameter(C, compressionLevel, 1) end),
                    t(fun() -> zstd:get_parameter(C, compressionLevel) end),
                    t(fun() -> zstd:reset(C) end),
                    t(fun() -> zstd:close(C) end),
                    t(fun() -> zstd:stream(Dc, <<>>) end),
                    t(fun() -> zstd:close(Dc) end)
                }
            end),
            Res = receive M -> M end,
            ok = zstd:close(C),
            ok = zstd:close(Dc),
            Res
        end)},
        {use_after_close, t(fun() ->
            {ok, C} = zstd:context(compress),
            ok = zstd:close(C),
            {ok, Dc} = zstd:context(decompress),
            ok = zstd:close(Dc),
            {
                t(fun() -> zstd:close(C) end),
                t(fun() -> zstd:stream(C, <<"a">>) end),
                t(fun() -> zstd:set_parameter(C, compressionLevel, 1) end),
                t(fun() -> zstd:get_parameter(C, compressionLevel) end),
                t(fun() -> zstd:reset(C) end),
                t(fun() -> zstd:close(Dc) end),
                t(fun() -> zstd:stream(Dc, <<>>) end),
                t(fun() -> zstd:reset(Dc) end)
            }
        end)},

        %% 9. Invalid arguments & parameter errors
        {err_bad_ctx_set, t(fun() -> zstd:set_parameter(not_a_ctx, compressionLevel, 1) end)},
        {err_bad_ctx_get, t(fun() -> zstd:get_parameter(not_a_ctx, compressionLevel) end)},
        {err_flush_decompress, t(fun() ->
            {ok, Dc} = zstd:context(decompress),
            try zstd:flush(Dc)
            catch error:{badarg, {invalid_context, {decompress, R}}} when is_reference(R) ->
                error({badarg, {invalid_context, {decompress, ref}}})
            after zstd:close(Dc)
            end
        end)},
        {err_cparam_unknown, t(fun() -> {ok, C} = zstd:context(compress), try zstd:set_parameter(C, bogus, 1) after zstd:close(C) end end)},
        {err_cparam_get_unknown, t(fun() -> {ok, C} = zstd:context(compress), try zstd:get_parameter(C, bogus) after zstd:close(C) end end)},
        {err_cparam_bad_val, t(fun() -> {ok, C} = zstd:context(compress), try zstd:set_parameter(C, compressionLevel, foo) after zstd:close(C) end end)},
        {err_cparam_bad_strat, t(fun() -> {ok, C} = zstd:context(compress), try zstd:set_parameter(C, strategy, bogus) after zstd:close(C) end end)},
        {err_cparam_bad_bool, t(fun() -> {ok, C} = zstd:context(compress), try zstd:set_parameter(C, checksumFlag, 1) after zstd:close(C) end end)},
        {err_cparam_oob, t(fun() -> {ok, C} = zstd:context(compress), try zstd:set_parameter(C, windowLog, 99) after zstd:close(C) end end)},
        {err_pledged_neg, t(fun() -> {ok, C} = zstd:context(compress), try zstd:set_parameter(C, pledgedSrcSize, -1) after zstd:close(C) end end)},
        {err_dparam_unknown, t(fun() -> {ok, Dc} = zstd:context(decompress), try zstd:set_parameter(Dc, bogus, 1) after zstd:close(Dc) end end)},
        {err_dparam_bad_val, t(fun() -> {ok, Dc} = zstd:context(decompress), try zstd:set_parameter(Dc, windowLogMax, foo) after zstd:close(Dc) end end)},
        {err_dparam_oob, t(fun() -> {ok, Dc} = zstd:context(decompress), try zstd:set_parameter(Dc, windowLogMax, 99) after zstd:close(Dc) end end)},
        {err_dict_c_iolist, t(fun() -> zstd:dict(compress, "abc") end)},
        {err_dict_d_iolist, t(fun() -> zstd:dict(decompress, "abc") end)},
        {err_dict_c_bad_lvl, t(fun() -> zstd:dict(compress, <<"abc">>, #{compressionLevel => foo}) end)},
        {err_get_dict_id_bad, t(fun() -> zstd:get_dict_id(123) end)},
        {err_compress_badarg, t(fun() -> zstd:compress(123) end)},
        {err_decompress_badarg, t(fun() -> zstd:decompress(123) end)},
        {err_stream_badarg, t(fun() -> {ok, C} = zstd:context(compress), try zstd:stream(C, 123) after zstd:close(C) end end)}
    ]).

%% Artifacts compressed by one VM and decompressed by the other VM.
made() ->
    D = data(),
    Big = bytes(400000),
    Dict = raw_dict(),
    DictPayload = <<Dict/binary, " cross-vm dictionary payload ", Dict/binary>>,
    {ok, CDict} = zstd:dict(compress, Dict, #{compressionLevel => 6}),
    {ok, CS} = zstd:context(compress, #{checksumFlag => true}),
    Streamed = compress_by_chunks(CS, Big, 12345),
    ok = zstd:close(CS),
    [
        {simple, {D, iolist_to_binary(zstd:compress(D))}},
        {level19, {D, iolist_to_binary(zstd:compress(D, #{compressionLevel => 19, checksumFlag => true}))}},
        {big, {Big, iolist_to_binary(zstd:compress(Big))}},
        {streamed_big, {Big, Streamed}},
        {with_dict, {Dict, DictPayload, iolist_to_binary(zstd:compress(DictPayload, #{dictionary => CDict}))}},
        {empty, {<<>>, iolist_to_binary(zstd:compress(<<>>))}}
    ].

accept(with_dict, {Dict, Expected, Compressed}) ->
    {ok, DDict} = zstd:dict(decompress, Dict),
    Expected =:= iolist_to_binary(zstd:decompress(Compressed, #{dictionary => DDict}));
accept(streamed_big, {Expected, Compressed}) ->
    {ok, Dc} = zstd:context(decompress),
    Out = decompress_by_chunks(Dc, Compressed, 4096),
    ok = zstd:close(Dc),
    Expected =:= Out;
accept(_Key, {Expected, Compressed}) ->
    Expected =:= iolist_to_binary(zstd:decompress(Compressed)).

compress_by_chunks(Ctx, Bin, ChunkSize) ->
    iolist_to_binary(compress_chunks_loop(Ctx, Bin, ChunkSize)).

compress_chunks_loop(Ctx, Bin, ChunkSize) when byte_size(Bin) =< ChunkSize ->
    {done, Out} = zstd:finish(Ctx, Bin),
    [Out];
compress_chunks_loop(Ctx, Bin, ChunkSize) ->
    <<Chunk:ChunkSize/binary, Rest/binary>> = Bin,
    Out = drain_stream(Ctx, Chunk),
    [Out | compress_chunks_loop(Ctx, Rest, ChunkSize)].

decompress_by_chunks(Ctx, Bin, ChunkSize) ->
    iolist_to_binary(decompress_chunks_loop(Ctx, Bin, ChunkSize)).

decompress_chunks_loop(Ctx, Bin, ChunkSize) when byte_size(Bin) =< ChunkSize ->
    {done, Out} = zstd:finish(Ctx, Bin),
    [Out];
decompress_chunks_loop(Ctx, Bin, ChunkSize) ->
    <<Chunk:ChunkSize/binary, Rest/binary>> = Bin,
    Out = drain_stream(Ctx, Chunk),
    [Out | decompress_chunks_loop(Ctx, Rest, ChunkSize)].

drain_stream(Ctx, Data) ->
    case zstd:stream(Ctx, Data) of
        {continue, Rem, Out} -> [Out | drain_stream(Ctx, Rem)];
        {continue, Out} -> Out
    end.

%% Test 3: Memory stability after thousands of abandoned contexts without close/1,
%% plus large streaming decompression (8 MB) in small chunks without total size.
leak() ->
    %% Warmup
    abandon_contexts(200),
    erlang:garbage_collect(),
    Rss0 = rss_kb(),
    %% Abandon 4000 compress + 4000 decompress contexts + dicts without calling close/1
    abandon_contexts(4000),
    erlang:garbage_collect(),
    Rss1 = rss_kb(),
    Delta = Rss1 - Rss0,
    io:format("zstd leak check: RSS before=~p KB, after=~p KB, delta=~p KB~n", [Rss0, Rss1, Delta]),
    %% 4000 leaked ZSTD_CCtx + 4000 ZSTD_DCtx would be > 500 MB; allow generous 64 MB headroom.
    true = (Delta < 65536),

    %% Large streaming test: 8 MB decompressed in 64 KB chunks without knowing total size
    Chunk = binary:copy(<<"0123456789abcdef">>, 4096), %% 64 KB
    {ok, CCtx} = zstd:context(compress),
    {ok, DCtx} = zstd:context(decompress),
    Total = stream_roundtrip(CCtx, DCtx, Chunk, 128, 0),
    ok = zstd:close(CCtx),
    ok = zstd:close(DCtx),
    ExpectedTotal = 128 * byte_size(Chunk),
    io:format("zstd 8MB stream roundtrip: ~p bytes OK~n", [Total]),
    ExpectedTotal = Total,
    halt(0).

abandon_contexts(0) -> ok;
abandon_contexts(N) ->
    {ok, C} = zstd:context(compress),
    {ok, D} = zstd:context(decompress),
    {ok, CD} = zstd:dict(compress, <<"sample dict">>),
    ok = zstd:set_parameter(C, dictionary, CD),
    {done, Out} = zstd:finish(C, <<"hello">>),
    {done, _} = zstd:finish(D, Out),
    %% Intentionally do NOT call zstd:close(C) or zstd:close(D)
    abandon_contexts(N - 1).

stream_roundtrip(CCtx, DCtx, _Chunk, 0, Acc) ->
    {done, FinalC} = zstd:finish(CCtx, <<>>),
    {done, FinalD} = zstd:finish(DCtx, FinalC),
    Acc + iolist_size(FinalD);
stream_roundtrip(CCtx, DCtx, Chunk, N, Acc) ->
    C = iolist_to_binary(drain_stream(CCtx, Chunk)),
    D = case C of
        <<>> -> <<>>;
        _ -> iolist_to_binary(drain_stream(DCtx, C))
    end,
    stream_roundtrip(CCtx, DCtx, Chunk, N - 1, Acc + byte_size(D)).

rss_kb() ->
    {ok, Bin} = file:read_file("/proc/self/statm"),
    [_Size, Resident | _] = string:tokens(binary_to_list(Bin), " \n"),
    list_to_integer(Resident) * 4.
