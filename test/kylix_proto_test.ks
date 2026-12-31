%%%-------------------------------------------------------------------
%%% -proto: records with a layout in bits (lib/kylix_ks.ks). The same results
%%% on Kylix and on the official Erlang. See docs/PROTO.md.
%%%-------------------------------------------------------------------
-module(kylix_proto_test).
-export([run/0]).

-type port_number() :: u16().
-define(ONE, 1).

-proto(packet, {
    version = ?ONE :: u8(),
    id          :: u32(),   % the number of the message
    flags   = 0 :: u8()
}).
-proto(dns_flags, {
    qr = 0 :: bits(1), opcode = 0 :: bits(4), aa = 0 :: bits(1), tc = 0 :: bits(1), rd = 0 :: bits(1),
    ra = 0 :: bits(1), z = 0 :: bits(1), ad = 0 :: bits(1), cd = 0 :: bits(1), rcode = 0 :: bits(4)
}).
-proto(dns_header, {
    id :: u16(), flags = #dns_flags{} :: #dns_flags{},
    qdcount = 0 :: u16(), ancount = 0 :: u16(), nscount = 0 :: u16(), arcount = 0 :: u16()
}).
-proto(http2_header, {length :: bits(24), type :: u8(), flags = 0 :: u8(), _ :: bits(1), stream_id :: bits(31)}).
-proto(ws_prefix, {fin = 1 :: bits(1), _ :: bits(3), opcode :: bits(4), masked = 0 :: bits(1), length :: bits(7)}).
-proto(inotify_header, {wd :: i32(), mask :: u32(), cookie = (2 rem % none
    2) :: u32(), len :: u32()}, native).
-proto(netlink_header, {len :: u32(), type :: u16(), flags :: u16(), seq :: u32(), pid = 0 :: u32()}, native).
-proto(all, {
    a :: u64(), b :: i64(), c :: i8(), d :: f32(), e :: f64(), f :: float(), g :: byte(),
    h :: <<_:5>>, i :: i16(little), j :: port_number(), k :: bits(3), l :: u32(native), m :: bits(100)
}).
-record(frame, {header :: #http2_header{}, payload :: binary()}).

-spec run() -> no_return().
run() ->
    Tests = [
        {"the bytes", fun bytes/0}, {"only the fields that are asked for", fun fields/0}, {"a whole proto in every kind of pattern", fun wholes/0},
        {"every type, and its limits", fun types/0}, {"what does not fit is an error", fun refused/0}, {"size, bits and fields", fun info/0},
        {"an ordinary record", fun record/0}, {"protos of another module", fun others/0}, {"mistakes", fun mistakes/0}, {"the lines of the source", fun lines/0},
        {"300 random protos, against another encoder", fun random/0}],
    Failed = [Name || {Name, F} <- Tests, not passed(Name, F)],
    io:format("proto: ~b of ~b passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(Failed === [] ? 0 : 1).

-spec passed(binary(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() of ok -> true
    catch C:E:Stack -> io:format("FAIL ~ts~n  ~tp~n  ~tp~n", [Name, {C, E}, Stack]), false
    end.

-spec bytes() -> ok.
bytes() ->
    <<1, 0, 0, 3, 232, 2>> = <<#packet{id = 1000, flags = 2}/proto>>,
    P = #packet{id = 1000, flags = 2},
    <<1, 0, 0, 3, 232, 2, "rest">> = <<P:packet/proto, "rest">>,
    <<1, 0, 0, 0, 7, 2>> = <<P#packet{id = 7}/proto>>,
    <<5:16, 0:80>> = <<#dns_header{id = 5}/proto>>,
    %% A real query, for example.com
    <<16#1234:16, 16#0100:16, 1:16, 0:48>> = <<#dns_header{id = 16#1234, flags = #dns_flags{rd = 1}, qdcount = 1}/proto>>,
    <<16#1234:16, 16#8183:16, 0:64>> = <<#dns_header{id = 16#1234, flags = #dns_flags{qr = 1, rd = 1, ra = 1, rcode = 3}}/proto>>,
    <<0, 0, 5, 0, 1, 0, 0, 0, 3>> = <<#http2_header{length = 5, type = 0, flags = 1, stream_id = 3}/proto>>,
    <<16#81, 5>> = <<#ws_prefix{opcode = 1, length = 5}/proto>>,
    <<-1:32/signed-native, 256:32/native, 0:32, 16:32/native>> = <<#inotify_header{wd = -1, mask = 256, len = 16}/proto>>,
    <<20:32/native, 18:16/native, 16#301:16/native, 9:32/native, 0:32>> = <<#netlink_header{len = 20, type = 18, flags = 16#301, seq = 9}/proto>>,
    ok.

-spec fields() -> ok.
fields() ->
    Reply = <<7:16, 16#8183:16, 1:16, 2:16, 0:32, "more">>,
    <<#dns_header{id = Id, flags = #dns_flags{qr = 1, rcode = Code}, ancount = 2}/proto, Rest/binary>> = Reply,
    {7, 3, "more"} = {Id, Code, Rest},
    <<#dns_header{flags = Flags}/proto, _/binary>> = Reply,
    #dns_flags{qr = 1, rd = 1, ra = 1, rcode = 3} = Flags,
    <<_:dns_header/proto, "more">> = Reply,
    [data, headers, other, short] = [kind(B) || B <- [<<5:24, 0, 0, 1:32>>, <<5:24, 1, 0, 1:32>>, <<5:24, 9, 0, 1:32>>, <<5:24, 9>>]],
    %% The bit that is not used may be 1
    <<#http2_header{stream_id = 3}/proto>> = <<5:24, 0, 0, 1:1, 3:31>>,
    %% The length comes before the payload, in the same pattern
    <<H:http2_header/proto, Payload:(H#http2_header.length)/binary, Next/binary>> = <<3:24, 0, 0, 1:32, "abcdef">>,
    {"abc", "def"} = {Payload, Next},
    ok.

-spec kind(binary()) -> data | headers | other | short.
kind(<<#http2_header{type = 0}/proto>>) -> data;
kind(<<#http2_header{type = 1}/proto>>) -> headers;
kind(<<_:http2_header/proto>>) -> other;
kind(_) -> short.

-spec wholes() -> ok.
wholes() ->
    B = <<1, 0, 0, 3, 232, 2>>,
    P = #packet{id = 1000, flags = 2},
    {P, "x"} = head(<<B/binary, "x">>),
    low = head(<<1, 0, 0, 0, 1, 2>>),
    P = case B of <<A:packet/proto>> when A#packet.version === 2 -> {A, two}; <<C:packet/proto>> -> C end,
    F = fun Again(<<D:packet/proto, T/binary>>) -> [D | Again(T)]; Again(<<>>) -> [] end,
    [P, P] = F(<<B/binary, B/binary>>),
    [P, P] = [D || <<D:packet/proto>> <= <<B/binary, B/binary>>],
    [1000, 1000] = [Id || <<#packet{id = Id}/proto>> <= <<B/binary, B/binary>>],
    [{P, a}, {P, b}] = [{D, X} || <<D:packet/proto>> <= <<B/binary, B/binary>> && X <- [a, b]],
    <<1000:32>> = << <<(D#packet.id):32>> || <<D:packet/proto>> <= B >>,
    [1000] = [B].map((<<D:packet/proto>>) -> D#packet.id),
    self() ! {msg, B}, P = receive {msg, <<D1:packet/proto>>} when D1#packet.id > 5 -> D1 after 0 -> none end,
    {ok, P} = maybe <<D2:packet/proto>> ?= B, {ok, D2} else _ -> error end,
    error = maybe <<D3:packet/proto>> ?= <<>>, {ok, D3} else _ -> error end,
    P = try <<D4:packet/proto>> = B, D4 catch error:_ -> none end,
    none = try <<D5:packet/proto>> = <<>>, D5 catch error:_ -> none end,
    {P, P} = begin <<D6:packet/proto>> = D7 = <<B/binary>>, <<D8:packet/proto>> = D7, {D6, D8} end,
    <<N:dns_header/proto>> = <<0:16, 16#8180:16, 0:64>>, 1 = (N#dns_header.flags)#dns_flags.ra,
    %% The first proto gives the size of what is after it
    <<16#8180:16>> = begin Fl = N#dns_header.flags, <<Fl:dns_flags/proto>> end,
    ok.

-spec head(binary()) -> {#packet{}, binary()} | low.
head(<<P:packet/proto, Rest/binary>>) when P#packet.id > 5, is_record(P, packet) -> {P, Rest};
head(<<_:packet/proto, _/binary>>) -> low.

-spec types() -> ok.
types() ->
    [begin
        B = <<V:all/proto>>,
        <<V1:all/proto>> = B,
        true = V === V1,
        true = bit_size(B) === proto_info(bits, all)
    end || V <- [
        #all{a = 0, b = -(1 bsl 63), c = -128, d = 0.0, e = -0.0, f = 1.0e308, g = 0, h = <<0:5>>, i = -32768, j = 0, k = 0, l = 0, m = 0},
        #all{a = 1 bsl 64 - 1, b = 1 bsl 63 - 1, c = 127, d = -1.5, e = 5.0e-324, f = 0.1, g = 255, h = <<31:5>>, i = 32767, j = 65535, k = 7, l = 1 bsl 32 - 1, m = 1 bsl 100 - 1}]],
    X = #packet{id = 255, flags = 255},
    256 = X#packet.flags + 1,
    %% An integer in a float, and the nearest of 32 bits
    <<#all{d = 2.0, e = 3.0}/proto>> = begin Zero = all(0.0), <<Zero#all{d = 2, e = 3}/proto>> end,
    %% What is no number has no pattern
    nan = case <<0:136, 16#7FC00000:32, 0:128, 0:8, 0:5, 0:16, 0:16, 0:3, 0:32, 0:100>> of <<N:all/proto>> -> N; _ -> nan end,
    ok.

-spec all(float()) -> #all{}.
all(X) -> #all{a = 0, b = 0, c = 0, d = X, e = X, f = X, g = 0, h = <<0:5>>, i = 0, j = 0, k = 0, l = 0, m = 0}.

-spec refused() -> ok.
refused() ->
    Id = fun(V) -> <<#packet{id = V}/proto>> end,
    [{badproto, packet, id, V} = reason(fun() -> Id(V) end) || V <- [-1, 1 bsl 32, a, 1.0, undefined, 1 bsl 80]],
    P = #packet{version = 1, id = 1},
    {badproto, packet, flags, 256} = reason(fun() -> F = P#packet.flags + tuple_size(erlang:make_tuple(256, a)), <<P#packet{flags = F}/proto>> end),
    {badrecord, _} = reason(fun() -> X = binary_to_term(term_to_binary({a, 1})), <<X:packet/proto>> end),
    A = all(0.0),
    [{badproto, all, F, V} = reason(fun() -> B = setelement(N, A, V), <<B:all/proto>> end) || {N, F, V} <- [
        {2, a, 1 bsl 64}, {3, b, 1 bsl 63}, {4, c, 128}, {5, d, 1.0e39}, {5, d, -1.0e39}, {5, d, a}, {6, e, 1 bsl 2000}, {9, h, <<0:4>>}, {9, h, 0}, {10, i, -32769}, {12, k, 8}, {14, m, 1 bsl 100}]],
    ok.

-spec reason(fun(() -> R)) -> R | atom() | tuple() when R :: term().
reason(F) -> try F() catch error:E -> E end.

-spec info() -> ok.
info() ->
    {6, 12, 2, 9, 2, 16, 16} = {proto_info(size, packet), proto_info(size, dns_header), proto_info(size, dns_flags), proto_info(size, http2_header), proto_info(size, ws_prefix), proto_info(size, inotify_header), proto_info(size, netlink_header)},
    72 = proto_info(bits, http2_header),
    [{length, 0, 24}, {type, 24, 8}, {flags, 32, 8}, {stream_id, 41, 31}] = proto_info(fields, http2_header),
    [{version, 0, 8}, {id, 8, 32}, {flags, 40, 8}] = proto_info(fields, packet),
    <<_:proto_info(size, packet)/binary, "x">> = <<0:48, "x">>,
    ok.

%% What Erlang does with records is what it does with a proto.
-spec record() -> ok.
record() ->
    P = #packet{id = 1}, {packet, 1, 1, 0} = P,
    true = is_record(P, packet), [version, id, flags] = record_info(fields, packet), Q = P#packet{id = 2}, {1, 2} = {P#packet.id, Q#packet.id},
    F = #frame{header = #http2_header{length = 1, type = 0, stream_id = 1}, payload = "a"}, 1 = (F#frame.header)#http2_header.length,
    T = ets:new(t, [{keypos, #packet.id}]), ets:insert(T, [P, Q]), [Q] = ets:lookup(T, 2), [1] = ets:select(T, [{{packet, '_', '$1', '_'}, [{'<', '$1', 2}], ['$1']}]),
    P = binary_to_term(term_to_binary(P)),
    ok.

-spec others() -> ok.
others() ->
    ok = file:write_file("pt_wire.ks", "-module(pt_wire).\n-export([a/0]).\n-type small() :: bits(4).\n-proto(half, {a = 1 :: small(), b = 16#a :: small()}).\n-proto(pair, {x = #half{b = 2} :: #half{}, _ :: u8(), y = 0 :: u8()}).\n-spec a() -> ok.\na() -> ok.\n"),
    User = "-module(pt_user).\n-use_proto(pt_wire).\n-export([a/1]).\n-spec a(binary()) -> binary().\na(<<#half{b = B}/proto>>) -> <<#pair{x = #half{b = B}, y = 9}/proto>>.\n",
    {error, {4, 15, _}} = kylix_ks:string("-module(m).\n\n\n-proto(half, {a = 1 :: x4()}).\n", "m.ks"),
    ok = made("pt_user", User), <<1:4, 7:4, 0, 9>> = (pt_user:a(<<16#17>>)),
    %% Without the source, from the module
    ok = made("pt_wire2", "-module(pt_wire2).\n-export([a/0]).\n-proto(half, {a = 1 :: bits(4), b = 2 :: bits(4)}).\n-spec a() -> ok.\na() -> ok.\n"), ok = file:delete("pt_wire2.ks"),
    ok = made("pt_user2", "-module(pt_user2).\n-use_proto([pt_wire2]).\n-export([a/0]).\n-spec a() -> {binary(), #half{}}.\na() -> {<<#half{}/proto>>, #half{}}.\n"), {<<16#12>>, {half, 1, 2}} = (pt_user2:a()),
    ok = made("pt_late", "-module(pt_late).\n-export([a/0]).\n-spec a() -> binary().\na() -> <<#late{x = 1}/proto>>.\n-proto(late, {x :: u8()}).\n"), <<1>> = (pt_late:a()),
    ok.

%% The source as a module that is loaded, or the error of the compiler.
-spec made(unicode:chardata(), unicode:chardata()) -> ok | {error, atom() | tuple()} | {erlang:string(), tuple()} | binary().
made(Name, Source) ->
    KsFile = unicode:characters_to_list([Name, ".ks"]),
    ErlFile = unicode:characters_to_list([Name, ".erl"]),
    ok = file:write_file(KsFile, Source),
    case kylix_ks:file(KsFile) of
        {ok, Erl} ->
            ok = file:write_file(ErlFile, Erl),
            case compile:file(unicode:characters_to_list(Name), [return, warnings_as_errors]) of
                {ok, M, _} -> code:purge(M), {module, M} = code:load_file(M), ok;
                {error, [{File, [E | _]} | _], _} -> {File, E};
                {error, [], [{File, [E | _]} | _]} -> {File, E}
            end;
        Error -> Error
    end.

-spec mistakes() -> ok.
mistakes() ->
    Proto = "-proto(p, {a :: u8(), b = 1 :: i8(), c :: #q{}}). -proto(q, {d :: u16()}).\n",
    Cat = (S -> unicode:characters_to_list([Proto, S])),
    [{_, {true, _}} = {Source, begin {error, {_, _, Text}} = kylix_ks:string(unicode:characters_to_list(Source), "x.ks"), {string:find(Text, Why) =/= nomatch, Text} end} || {Source, Why} <- [
        {"-proto(p, {a :: integer()}).", "integer() has no fixed size"}, {"-proto(p, {a :: binary()}).", "binary() has no fixed size"}, {"-proto(p, {a :: boolean()}).", "no fixed size"},
        {"-proto(p, {a :: bits(0)}).", "no fixed size"}, {"-proto(p, {a :: bits(N)}).", "no fixed size"}, {"-proto(p, {a :: u8(little)}).", "no fixed size"}, {"-proto(p, {a :: u16(middle)}).", "no fixed size"},
        {"-type t() :: t().\n-proto(p, {a :: t()}).", "no fixed size"}, {"-type t() :: 0..255.\n-proto(p, {a :: t()}).", "no fixed size"}, {"-proto(p, {a :: <<_:_*8>>}).", "no fixed size"},
        {"-proto(p, {a}).", "needs its type"}, {"-proto(p, {}).", "needs a field"}, {"-proto(p, {a :: u8(), a :: u8()}).", "the field a is there twice"}, {"-proto(p, {a :: u8()}, middle).", "only big, little or native"},
        {"-proto(p, {a :: #p{}}).", "p has itself inside"}, {"-proto(p, {a :: #q{}}). -proto(q, {a :: #p{}}).", "has itself inside"}, {"-proto(p, {a :: #q{}}).", "there is no -proto(q, ...)"}, {"-proto(p).", "-proto is written as"},
        {Cat("f() -> <<#p{a = 256, c = #q{d = 1}}/proto>>."), "256 does not fit in a of p, that is 0..255"}, {Cat("f() -> <<#p{a = 1, b = -129, c = #q{d = 1}}/proto>>."), "-129 does not fit"},
        {Cat("f(<<#p{a = 300}/proto>>) -> ok."), "300 does not fit"}, {Cat("f() -> <<#p{a = x, c = #q{d = 1}}/proto>>."), "x does not fit"},
        {Cat("f() -> <<#p{a = 1}/proto>>."), "the field c of p has no value, and no default"}, {Cat("f() -> <<#p{z = 1}/proto>>."), "p has no field z"}, {Cat("f() -> <<#p{a = 1, a = 2}/proto>>."), "a is there twice"},
        {Cat("f() -> <<#p{a = 1, c = g()}/proto>>."), "c is another proto"}, {Cat("f(<<#p{c = 5}/proto>>) -> ok."), "c is a variable or #q{...}"}, {Cat("f() -> <<(g()):p/proto>>."), "/proto comes after"},
        {Cat("f(X) -> <<X/proto>>."), "/proto comes after"}, {Cat("f(X) -> <<X:z/proto>>."), "there is no -proto(z, ...)"},
        {Cat("f(B) -> <<X:p/proto>> = B."), "X is made after this match"}, {Cat("f(B) -> g(<<X:p/proto>> = B), X."), "X is made after this match"}, {Cat("f(X, <<X:p/proto>>) -> X."), "X is there twice"},
        {Cat("f(<<X:p/proto>>) when X#p.z > 1 -> X."), "p has no field z"}, {"-proto(h, {a :: bits(3)}).\nf() -> proto_info(size, h).", "h has 3 bits"}, {"-use_proto(pt_no).", "there is no pt_no.ks"}, {"-use_proto(lists).", "lists has no -proto"}]],
    ok.

%% The errors of the compiler are in the lines of the source.
-spec lines() -> ok.
lines() ->
    Head = "-module(pt_lines).\n-export([a/1]).\n-proto(p, {\n  a :: u8(), % one\n  _ :: u8(), % two\n\n  b = 1 ::\n    u8()\n}). % end\n",
    [{T, {<<"pt_lines.ks">>, {L, _}}} = {T, begin {File, {At, _, _}} = made("pt_lines", [Head, T]), {unicode:characters_to_binary(File), At} end} || {T, L} <- [
        {"-spec a(integer()) -> integer().\na(X) -> X + Y.", 11}, {"-spec a(integer()) -> integer().\na(X) ->\n  <<#p{\n    a = X, % one\n    b = 2\n  }/proto, 1>>,\n  Y.", 16}, {"-spec a(binary()) -> integer().\na(<<#p{\n  a = 1}/proto,\n  X:p/proto>>) ->\n  X, Y.", 14}]],
    {"pt_lines.ks", {{8, _}, _, _}} = begin {F0, E0} = made("pt_lines", "-module(pt_lines).\n-export([a/1]).\n-proto(p, {\n  a :: u8(), % one\n  _ :: u8(), % two\n\n  c :: u8(),\n  b = x(1) ::\n    u8()\n}).\n-spec a(integer()) -> #p{}.\na(_) -> #p{a = 1, c = 1}.\n"), {unicode:characters_to_binary(F0), E0} end,
    ok.

%% -------------------------------------------------------------------
%% Protos made by chance. What is expected comes from numbers alone, without the bit syntax of Erlang.
%% -------------------------------------------------------------------

-spec random() -> ok.
random() ->
    _ = rand:seed(exsss, {1, 2, 3}),
    Protos = [{list_to_atom(unicode:characters_to_list(["r", integer_to_list(I)])), [field(N) || N <- lists:seq(1, 1 + rand:uniform(8))]} || I <- lists:seq(1, 300)],
    ok = made("pt_random", unicode:characters_to_list(["-module(pt_random).\n-export([w/1, r/2]).\n",
        [["-proto(", atom_to_list(P), ", {", lists:join(", ", [[atom_to_list(N), " :: ", T] || {N, T, _, _, _} <- Fs]), "}).\n"] || {P, Fs} <- Protos],
        "-spec w(tuple()) -> bitstring().\n",
        lists:join(";\n", [["w(V) when element(1, V) =:= ", atom_to_list(P), " -> <<V:", atom_to_list(P), "/proto>>"] || {P, _} <- Protos]), ".\n",
        "-spec r(atom(), bitstring()) -> {tuple(), integer() | float() | bitstring(), bitstring()}.\n",
        lists:join(";\n", [["r(", atom_to_list(P), ", B) -> <<V:", atom_to_list(P), "/proto, R/bits>> = B, <<#", atom_to_list(P), "{", atom_to_list(element(1, lists:last(Fs))), " = L}/proto, _/bits>> = B, {V, L, R}"] || {P, Fs} <- Protos]), ".\n"])),
    [begin
        Values = [value(F) || F <- Fs],
        Record = list_to_tuple([P | Values]),
        {Number, Bits} = lists:foldl(fun({{_, _, N, _, E}, V}, {Acc, All}) -> {Acc bsl N bor bits(V, N, E), All + N} end, {0, 0}, Fs.zip(Values)),
        {_, Expected} = {P, <<Number:Bits>>},
        {_, _, Expected} = {P, Record, pt_random:w(Record)},
        {Record, Last, <<5:3>>} = pt_random:r(P, <<Expected/bits, 5:3>>),
        true = Last === Values.last(),
        %% A bit less is no match
        true = case Expected of <<Short:(Bits - 1)/bits, _:1>> -> try pt_random:r(P, Short), false catch error:{badmatch, _} -> true end end
    end || {P, Fs} <- Protos, _ <- lists:seq(1, 5)],
    ok.

-spec field(pos_integer()) -> {atom(), iolist(), Bits :: pos_integer(), Signed :: boolean(), big | little}.
field(I) ->
    N = list_to_atom(unicode:characters_to_list(["f", integer_to_list(I)])),
    Whole = lists:nth(rand:uniform(4), [8, 16, 32, 64]),
    E = Whole > 8 ? lists:nth(rand:uniform(2), [big, little]) : big,
    Args = E === little ? "(little)" : "()",
    case rand:uniform(3) of
        1 -> W = rand:uniform(70), {N, ["bits(", integer_to_list(W), ")"], W, false, big};
        2 -> {N, ["u", integer_to_list(Whole), Args], Whole, false, E};
        3 -> {N, ["i", integer_to_list(Whole), Args], Whole, true, E}
    end.

-spec value({atom(), iolist(), pos_integer(), boolean(), big | little}) -> integer().
value({_, _, N, Signed, _}) ->
    Low = Signed ? -(1 bsl (N - 1)) : 0,
    case rand:uniform(4) of 1 -> Low; 2 -> Low + (1 bsl N) - 1; _ -> Low + rand:uniform(1 bsl N) - 1 end.

-spec bits(integer(), pos_integer(), big | little) -> non_neg_integer().
bits(V, N, big) -> V band (1 bsl N - 1);
bits(V, N, little) -> lists:foldl(fun(I, Acc) -> Acc bsl 8 bor ((V bsr (8 * I)) band 255) end, 0, lists:seq(0, N div 8 - 1)).
