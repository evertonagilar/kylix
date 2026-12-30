%% Protocol Buffers from the .proto files that other languages use, with no code to generate:
%%
%%     {ok, S} = kylix_protobuf:load(~"priv/shop.proto"),
%%     Bytes = kylix_protobuf:encode(S, ~"shop.Order", #{id => 7, items => [#{name => ~"tea", price => 3.5}]}),
%%     {ok, #{id := 7}} = kylix_protobuf:decode(S, ~"shop.Order", Bytes)
%%
%% A message is a map whose keys are the names of the fields. What did not come has the default of its type, as in the other
%% languages. A message, an `optional` or a member of a `oneof` that did not come is not in the map.
-module(kylix_protobuf).
-export([load/1, load/2, schema/1, encode/3, decode/3, services/1, method/3, format/1]).
-export_type([schema/0, message/0, method/0]).

-type field_value() :: integer() | float() | boolean() | binary() | charlist() | atom() | message() | [field_value()] | #{field_value() => field_value()}.
-type message() :: #{atom() => field_value()}.
%% One of `.proto` files with all that they import. Names are full, as ~"shop.Order".
-type schema() :: #{messages := #{binary() => map()}, enums := #{binary() => map()}, services := #{binary() => #{binary() => method()}}}.
-type method() :: #{name := binary(), function := atom(), in := binary(), out := binary(), client_stream := boolean(), server_stream := boolean()}.
-type schema_error() :: {file:name_all(), file:posix() | badarg | terminated | system_limit}
    | {syntax, binary()} | {no_file, binary()} | {empty_enum, binary()}
    | {not_a_message, binary()} | {same_number, binary()}
    | {bad_number, binary(), binary()} | {no_type, binary()}.
-type decode_error() :: too_deep | bad_field_number | truncated | bad_wire_type | bad_group | bad_varint | bad_utf8.
-type proto_error() :: schema_error() | decode_error() | {no_message, binary()} | {no_field, [atom()]} | {bad_field, [atom()], field_value()}.
-type proto_type() :: double | float | int32 | int64 | uint32 | uint64 | sint32 | sint64
    | fixed32 | fixed64 | sfixed32 | sfixed64 | bool | string | bytes
    | {message, binary()} | {enum, binary()} | {map, proto_type(), proto_type()}.
-type ast_item() :: none | tuple().
-type syntax_how() :: #{presence := boolean(), packed := boolean()}.
-type field_def() :: #{name := atom(), number := pos_integer(), type := proto_type(), label := one | repeated | required | map,
    oneof := none | atom(), presence := boolean(), default := field_value(), packed := boolean(), rivals => [atom()]}.

%% How deep the messages that come may be
-define(DEEP, 100).

grammar
file       <- _ S:statement* => S ;
statement  <- syntax / import / package / option / message / enum / service / extend / empty ;
empty      <- ";" _ => none ;
syntax     <- K:("syntax" / "edition") _ "=" _ V:string ";" _ => {syntax, K, V} ;
import     <- "import" __ (("public" / "weak") __)? S:string ";" _ => {import, S} ;
package    <- "package" __ N:type ";" _ => {package, N} ;
option     <- "option" __ V:setting ";" _ => {option, V} ;
setting    <- N:option_name "=" _ V:constant => {N, V} ;
option_name "the name of an option" <- <("(" [a-zA-Z0-9_.]+ ")" / [a-zA-Z0-9_]+) ("." ("(" [a-zA-Z0-9_.]+ ")" / [a-zA-Z0-9_]+))*> _ ;
constant   <- aggregate => other / list => other / S:string+ => {text, iolist_to_binary(S)} / N:float => N / N:int => N / W:word => {word, W} ;
aggregate  <- "{" (aggregate / string / [^"'{}])* "}" _ => other ;
list       <- "[" (string / aggregate / [^"'{}\]])* "]" _ => other ;
message    <- "message" __ N:word "{" _ B:item* "}" _ => {message, N, B} ;
item       <- message / enum / oneof / mapped / reserved / extend / option / field / empty ;
oneof      <- "oneof" __ N:word "{" _ B:(option / field)* "}" _ => {oneof, N, B} ;
mapped     <- "map" _ "<" _ K:word "," _ V:type ">" _ N:word "=" _ I:int settings? ";" _ => {field, map, {K, V}, N, I, []} ;
field      <- L:(L1:("optional" / "required" / "repeated") __ => L1)? T:type N:word "=" _ I:int O:settings? ";" _ => {field, L, T, N, I, O} ;
settings   <- "[" _ A:setting B:("," _ S:setting => S)* "]" _ => [A | B] ;
enum       <- "enum" __ N:word "{" _ V:(option / reserved / value / empty)* "}" _ => {enum, N, V} ;
value      <- N:word "=" _ I:int settings? ";" _ => {value, N, I} ;
service    <- "service" __ N:word "{" _ R:(rpc / option / empty)* "}" _ => {service, N, R} ;
rpc        <- "rpc" __ N:word "(" _ I:argument ")" _ "returns" _ "(" _ O:argument ")" _ (";" _ / "{" _ (option / empty)* "}" _) => {rpc, N, I, O} ;
argument   <- "stream" __ T:type => {true, T} / T:type => {false, T} ;
reserved   <- ("reserved" / "extensions") __ [^;]* ";" _ => none ;
extend     <- "extend" __ type "{" _ (field / empty)* "}" _ => none ;
string "a text" <- "\"" S:("\\" C:. => escaped(C) / <[^"\\\n]+>)* "\"" _ => iolist_to_binary(S)
                 / "'" S:("\\" C:. => escaped(C) / <[^'\\\n]+>)* "'" _ => iolist_to_binary(S) ;
float "a number" <- N:<[-+]? [0-9]+ ("." [0-9]* ([eE] [-+]? [0-9]+)? / [eE] [-+]? [0-9]+)> _ => real(N) ;
int "a number" <- "0" [xX] N:<[0-9a-fA-F]+> _ => binary_to_integer(N, 16) / N:<[-+]? [0-9]+> _ => binary_to_integer(N) ;
word "a name" <- <[a-zA-Z_] [a-zA-Z0-9_]*> _ ;
type "a type" <- <"."? [a-zA-Z_] [a-zA-Z0-9_]* ("." [a-zA-Z_] [a-zA-Z0-9_]*)*> _ ;
_          <- ([ \t\r\n] / "//" [^\n]* / "/*" (!"*/" .)* "*/")* ;
__         <- ![a-zA-Z0-9_] _ ;
end.

-spec escaped(byte()) -> byte().
escaped($n) -> $\n;
escaped($t) -> $\t;
escaped($r) -> $\r;
escaped(C) -> C.

-spec real(binary()) -> float().
real(N) ->
    [Whole | Rest] = binary:split(N, ["e", "E"]),
    Dotted = case binary:split(Whole, ".") of [W, ""] -> <<W/binary, ".0">>; [_, _] -> Whole; [W] -> <<W/binary, ".0">> end,
    binary_to_float(iolist_to_binary([Dotted | [[$e, E] || E <- Rest]])).

%% ---- From the files to the schema

%% Imports are looked for in the folder of the file, and then in the others that are given.
-spec load(file:name_all(), [file:name_all()]) -> {ok, schema()} | {error, schema_error()}.
load(Path, Folders ?= []) ->
    case file:read_file(Path) of
        {ok, Text} -> build(Text, Path, [filename:dirname(Path) | Folders]);
        {error, Why} -> {error, {Path, Why}}
    end.

%% The same from a text, that may import only what comes with Protocol Buffers.
-spec schema(unicode:chardata()) -> {ok, schema()} | {error, schema_error()}.
schema(Text) -> build(unicode:characters_to_binary(Text), "the text", []).

-spec build(binary(), file:name_all(), [file:name_all()]) -> {ok, schema()} | {error, schema_error()}.
build(Text, Path, Folders) ->
    try
        Files = files([{Path, Text}], Folders, #{}),
        Types = maps:from_list([T || _ := Parts <- Files, T <- declared(package(Parts), Parts)]),
        All = [D || _ := Parts <- Files, D <- defined(package(Parts), Parts, syntax(Parts), Types)],
        Of = fun(Kind) -> maps:from_list([{N, V} || {K, N, V} <- All, K === Kind]) end,
        Enums = Of(enum),
        {ok, #{messages => #{N => settled(M, Enums) || N := M <- Of(message)}, enums => Enums, services => Of(service)}}
    catch throw:Why -> {error, Why}
    end.

-spec files([{file:name_all(), binary()}], [file:name_all()], #{file:name_all() => [ast_item()]}) -> #{file:name_all() => [ast_item()]}.
files([], _, Done) -> Done;
files([{Path, Text} | T], Folders, Done) ->
    Parts = case parse(Text) of {ok, P} -> P; {error, E} -> throw({syntax, iolist_to_binary(kylix_grammar:format(Path, E))}) end,
    New = lists:uniq([I || {import, I} <- Parts, not is_map_key(I, Done), not lists:keymember(I, 1, T)]),
    files([{I, import(I, Folders)} || I <- New] ++ T, Folders, Done#{Path => Parts}).

-spec import(binary(), [file:name_all()]) -> binary().
import(<<"google/protobuf/", Name/binary>> = Path, Folders) ->
    case known(Name) of none -> import_from(Path, Folders); Text -> iolist_to_binary(["syntax = \"proto3\"; package google.protobuf;", Text]) end;
import(Path, Folders) -> import_from(Path, Folders).

-spec import_from(binary(), [file:name_all()]) -> binary().
import_from(Path, Folders) ->
    case [Text || F <- Folders, {ok, Text} <- [file:read_file(filename:join(F, Path))]] of
        [Text | _] -> Text;
        [] -> throw({no_file, Path})
    end.

%% The default of an enum is its first value, that may be written after who uses it.
-spec settled(map(), #{binary() => map()}) -> map().
settled(#{fields := Fs0} = M, Enums) ->
    Fs = #{K => case F of
        #{type := {enum, E}, label := one, presence := false, default := 0} -> F#{default := Enums[E].first};
        _ -> F
    end || K := F <- Fs0},
    M#{fields := Fs, order => lists:sort(fun(A, B) -> A.number < B.number end, maps:values(Fs)), numbers := #{F.number => F || _ := F <- Fs}, defaults := #{K => F.default || K := F <- Fs, not F.presence}}.

-spec package([ast_item()]) -> binary().
package(Parts) -> case [P || {package, P} <- Parts] of [P | _] -> P; [] -> "" end.
%% Whether a field without a label tells that it did not come, and whether numbers go together
-spec syntax([ast_item()]) -> syntax_how().
syntax(Parts) ->
    case [S || {syntax, _, _} = S <- Parts] of
        [{_, "syntax", "proto3"} | _] -> #{presence => false, packed => true};
        [{_, "edition", _} | _] -> #{presence => true, packed => true};
        _ -> #{presence => true, packed => false}
    end.

-spec under(binary(), binary()) -> binary().
under("", Name) -> Name;
under(Scope, Name) -> <<Scope/binary, ".", Name/binary>>.

-spec declared(binary(), [ast_item()]) -> [{binary(), message | enum}].
declared(Scope, Parts) ->
    lists:flatmap(fun
        ({message, N, B}) -> Full = under(Scope, N), [{Full, message} | declared(Full, B)];
        ({enum, N, _}) -> [{under(Scope, N), enum}];
        (_) -> []
    end, Parts).

-spec defined(binary(), [ast_item()], syntax_how(), #{binary() => message | enum}) -> [{message | enum | service, binary(), map()}].
defined(Scope, Parts, How, Types) ->
    lists:flatmap(fun
        ({message, N, B}) -> Full = under(Scope, N), [{message, Full, fields(B, Full, How, Types)} | defined(Full, B, How, Types)];
        ({enum, N, Vs}) ->
            Values = [{binary_to_atom(V), I} || {value, V, I} <- Vs],
            Values === [] andalso throw({empty_enum, under(Scope, N)}),
            [{enum, under(Scope, N), #{numbers => maps:from_list(Values), names => maps:from_list(lists:reverse([{I, V} || {V, I} <- Values])), first => element(1, hd(Values))}}];
        ({service, N, Rs}) ->
            Type = fun(T) -> case resolve(T, Scope, Types) of {message, Full} -> Full; _ -> throw({not_a_message, T}) end end,
            [{service, under(Scope, N), #{R => #{name => R, function => snake(R), in => Type(I), out => Type(O), client_stream => Ci, server_stream => So} || {rpc, R, {Ci, I}, {So, O}} <- Rs}}];
        (_) -> []
    end, Parts).

-spec fields([ast_item()], binary(), syntax_how(), #{binary() => message | enum}) -> map().
fields(Body, Scope, How, Types) ->
    Fields0 = lists:flatmap(fun
        ({field, _, _, _, _, _} = F) -> [field(F, none, Scope, How, Types)];
        ({oneof, N, Fs}) -> [field(F, binary_to_atom(N), Scope, How, Types) || {field, _, _, _, _, _} = F <- Fs];
        (_) -> []
    end, Body),
    Fields = [F#{rivals => [G.name || G <- Fields0, F.oneof !== none, G.oneof === F.oneof, G.name !== F.name]} || F <- Fields0],
    length(lists:uniq([F.number || F <- Fields])) === length(Fields) orelse throw({same_number, Scope}),
    #{fields => #{F.name => F || F <- Fields}, numbers => #{F.number => F || F <- Fields},
      repeated => [F.name || F <- Fields, F.label === repeated],
      defaults => #{F.name => F.default || F <- Fields, not F.presence}}.

-spec field(tuple(), none | atom(), binary(), syntax_how(), #{binary() => message | enum}) -> field_def().
field({field, Label0, Type0, Name, Number, Settings}, Oneof, Scope, How, Types) ->
    Number in 1..536870911 orelse throw({bad_number, Scope, Name}),
    Type = case Type0 of {K, V} -> {map, resolve(K, Scope, Types), resolve(V, Scope, Types)}; _ -> resolve(Type0, Scope, Types) end,
    Label = case Label0 of "repeated" -> repeated; "required" -> required; map -> map; _ -> one end,
    Packed = case Settings === undefined orelse lists:keyfind("packed", 1, Settings) of {_, {word, W}} -> W === "true"; _ -> How.packed end,
    Written = case Settings === undefined orelse lists:keyfind("default", 1, Settings) of {_, V1} -> [written(V1, Type)]; _ -> [] end,
    Presence = Label in [one, required] andalso Written === [] andalso (Oneof !== none orelse Label0 !== undefined orelse How.presence orelse is_message(Type)),
    Default = case {Label, Written} of {repeated, _} -> []; {map, _} -> #{}; {_, [D]} -> D; _ when Presence -> none; _ -> zero(Type) end,
    #{name => binary_to_atom(Name), number => Number, type => Type, label => Label, oneof => Oneof, presence => Presence, default => Default,
      packed => Packed andalso Label === repeated andalso not is_message(Type) andalso Type not in [string, bytes]}.

-spec is_message(proto_type()) -> boolean().
is_message({message, _}) -> true;
is_message(_) -> false.

-spec written({text, binary()} | {word, binary()} | number(), proto_type()) -> field_value().
written({text, B}, _) -> B;
written({word, W}, bool) -> binary_to_atom(W);
written({word, "inf"}, _) -> infinity;
written({word, W}, _) -> binary_to_atom(W);
written(N, T) when T === double; T === float -> float(N);
written(N, _) -> N.

%% The first value of an enum is what 0 is in proto3.
-spec zero(proto_type()) -> field_value().
zero(string) -> "";
zero(bytes) -> "";
zero(bool) -> false;
zero(double) -> 0.0;
zero(float) -> 0.0;
zero(_) -> 0. % and of an enum, until settled/2

-spec resolve(binary(), binary(), #{binary() => message | enum}) -> proto_type().
resolve(T, Scope, Types) ->
    case T of
        <<".", Full/binary>> -> exists(Full, T, Types);
        _ when T in ["double", "float", "int32", "int64", "uint32", "uint64", "sint32", "sint64", "fixed32", "fixed64", "sfixed32", "sfixed64",
            "bool", "string", "bytes"] -> binary_to_atom(T);
        _ -> search(T, Scope, Types)
    end.

%% From the inside to the outside
-spec search(binary(), binary(), #{binary() => message | enum}) -> {message | enum, binary()}.
search(T, Scope, Types) ->
    Full = under(Scope, T),
    case Types of
        #{Full := Kind} -> {Kind, Full};
        _ when Scope === "" -> throw({no_type, T});
        _ -> search(T, outside(Scope), Types)
    end.

-spec exists(binary(), binary(), #{binary() => message | enum}) -> {message | enum, binary()}.
exists(Full, T, Types) -> case Types of #{Full := Kind} -> {Kind, Full}; _ -> throw({no_type, T}) end.

-spec outside(binary()) -> binary().
outside(Scope) -> iolist_to_binary(lists:join($., lists:droplast(binary:split(Scope, ".", [global])))).

%% SayHello is say_hello, and GetURL is get_url.
-spec snake(binary()) -> atom().
snake(Name) -> snake(binary_to_list(Name), []).

-spec snake(charlist(), charlist()) -> atom().
snake([], Done) -> list_to_atom(string:lowercase(lists:reverse(Done)));
snake([C | T], [P | _] = Done) when C in $A..$Z, P !== $_ ->
    IsWord = P in $a..$z orelse P in $0..$9 orelse (T !== [] andalso hd(T) in $a..$z),
    snake(T, IsWord ? [C, $_ | Done] : [C | Done]);
snake([C | T], Done) -> snake(T, [C | Done]).

-spec services(schema()) -> #{binary() => #{binary() => method()}}.
services(#{services := S}) -> S.

%% `Service` and `Name` as in the path of gRPC
-spec method(schema(), binary(), binary()) -> {ok, method()} | none.
method(#{services := S}, Service, Name) -> case S of #{Service := #{Name := M}} -> {ok, M}; _ -> none end.

%% A text for an error of load/1, encode/3 or decode/3
-spec format(proto_error()) -> unicode:chardata().
format({syntax, Text}) -> Text;
format(Why) -> io_lib:format("~0tp", [Why]).

%% ---- To bytes

%% A value that does not fit fails with {bad_field, Path, Value}, and a name that is not of the message with {no_field, Path}.
-spec encode(schema(), binary(), message()) -> binary().
encode(#{messages := Ms} = S, Name, Map) ->
    case Ms of #{Name := M} -> iolist_to_binary(put_message(Map, M, S, [])); _ -> error({no_message, Name}) end.

-spec put_message(field_value(), map(), schema(), [atom() | field_value()]) -> iodata().
put_message(Map, #{fields := Fields, order := Order}, S, Path) when is_map(Map) ->
    [error({no_field, lists:reverse([K | Path])}) || K := _ <- Map, not is_map_key(K, Fields)],
    [put_field(F, V, S, [K | Path]) || #{name := K} = F <- Order, #{K := V} <- [Map], V !== undefined];
put_message(V, _, _, Path) -> error({bad_field, lists:reverse(Path), V}).

-spec put_field(field_def(), field_value(), schema(), [atom() | field_value()]) -> iodata().
put_field(#{label := repeated, packed := true, number := N, type := T}, [_ | _] = L, S, Path) ->
    Data = iolist_to_binary([put_value(T, V, S, Path) || V <- L]),
    [varint(N bsl 3 bor 2), varint(byte_size(Data)), Data];
put_field(#{label := repeated, number := N, type := T}, L, S, Path) when is_list(L) -> [put_one(N, T, V, S, Path) || V <- L];
put_field(#{label := map, number := N, type := {map, K, V}}, M, S, Path) when is_map(M) ->
    [begin
        One = iolist_to_binary([put_one(1, K, Key, S, Path), put_one(2, V, Value, S, [Key | Path])]),
        [varint(N bsl 3 bor 2), varint(byte_size(One)), One]
    end || Key := Value <- maps:iterator(M, ordered)];
%% What has no presence and is the default does not go.
put_field(#{presence := false, default := D}, D, _, _) -> [];
put_field(#{presence := false, label := one, type := {enum, _} = T, default := D, number := N}, V, S, Path) ->
    I = number(T, V, S, Path),
    I === number(T, D, S, Path) ? [] : put_one(N, T, I, S, Path);
put_field(#{label := L, number := N, type := T}, V, S, Path) when L !== repeated, L !== map -> put_one(N, T, V, S, Path);
put_field(_, V, _, Path) -> error({bad_field, lists:reverse(Path), V}).

-spec put_one(pos_integer(), proto_type(), field_value(), schema(), [atom() | field_value()]) -> iodata().
put_one(N, T, V, S, Path) ->
    Data = put_value(T, V, S, Path),
    Wire = wire(T),
    Tag = varint(N bsl 3 bor Wire),
    Wire === 2 ? [Tag, varint(iolist_size(Data)), Data] : [Tag, Data].

-spec wire(proto_type()) -> 0 | 1 | 2 | 5.
wire(T) when T in [double, fixed64, sfixed64] -> 1;
wire(T) when T in [float, fixed32, sfixed32] -> 5;
wire(string) -> 2;
wire(bytes) -> 2;
wire({message, _}) -> 2;
wire(_) -> 0.

-spec put_value(proto_type(), field_value(), schema(), [atom() | field_value()]) -> binary().
put_value({message, Name}, V, #{messages := Ms} = S, Path) -> iolist_to_binary(put_message(V, Ms[Name], S, Path));
put_value({enum, _} = T, V, S, Path) -> varint(number(T, V, S, Path) band 16#FFFFFFFFFFFFFFFF);
put_value(int32, V, _, _) when V in -16#80000000..16#7FFFFFFF -> varint(V band 16#FFFFFFFFFFFFFFFF);
put_value(int64, V, _, _) when V in -16#8000000000000000..16#7FFFFFFFFFFFFFFF -> varint(V band 16#FFFFFFFFFFFFFFFF);
put_value(uint32, V, _, _) when V in 0..16#FFFFFFFF -> varint(V);
put_value(uint64, V, _, _) when V in 0..16#FFFFFFFFFFFFFFFF -> varint(V);
put_value(sint32, V, _, _) when V in -16#80000000..16#7FFFFFFF -> varint(zigzag(V));
put_value(sint64, V, _, _) when V in -16#8000000000000000..16#7FFFFFFFFFFFFFFF -> varint(zigzag(V));
put_value(fixed32, V, _, _) when V in 0..16#FFFFFFFF -> <<V:32/little>>;
put_value(fixed64, V, _, _) when V in 0..16#FFFFFFFFFFFFFFFF -> <<V:64/little>>;
put_value(sfixed32, V, _, _) when V in -16#80000000..16#7FFFFFFF -> <<V:32/little>>;
put_value(sfixed64, V, _, _) when V in -16#8000000000000000..16#7FFFFFFFFFFFFFFF -> <<V:64/little>>;
put_value(bool, true, _, _) -> <<1>>;
put_value(bool, false, _, _) -> <<0>>;
put_value(double, V, _, _) when is_number(V) -> <<V:64/float-little>>;
put_value(double, V, _, _) when V in [infinity, '-infinity', nan] -> special(V, <<0:48, 16#F0, 16#7F>>, <<0:48, 16#F0, 16#FF>>, <<0:48, 16#F8, 16#7F>>);
put_value(float, V, _, Path) when is_number(V) -> try <<V:32/float-little>> catch error:badarg -> error({bad_field, lists:reverse(Path), V}) end;
put_value(float, V, _, _) when V in [infinity, '-infinity', nan] -> special(V, <<0:16, 16#80, 16#7F>>, <<0:16, 16#80, 16#FF>>, <<0:16, 16#C0, 16#7F>>);
put_value(bytes, V, _, _) when is_binary(V) -> V;
put_value(string, V, _, Path) when is_binary(V); is_list(V) ->
    case try unicode:characters_to_binary(V) catch error:_ -> bad end of B when is_binary(B) -> B; _ -> error({bad_field, lists:reverse(Path), V}) end;
put_value(_, V, _, Path) -> error({bad_field, lists:reverse(Path), V}).

-spec special(infinity | '-infinity' | nan, binary(), binary(), binary()) -> binary().
special(infinity, B, _, _) -> B;
special('-infinity', _, B, _) -> B;
special(nan, _, _, B) -> B.

-spec number(proto_type(), field_value(), schema(), [atom() | field_value()]) -> integer().
number(_, V, _, _) when V in -16#80000000..16#7FFFFFFF -> V;
number({enum, Name}, V, #{enums := Es}, Path) -> case Es[Name] of #{numbers := #{V := I}} -> I; _ -> error({bad_field, lists:reverse(Path), V}) end.

-spec zigzag(integer()) -> non_neg_integer().
zigzag(V) when V >= 0 -> V bsl 1;
zigzag(V) -> -V bsl 1 - 1.

-spec unzigzag(non_neg_integer()) -> integer().
unzigzag(V) -> (V bsr 1) bxor -(V band 1).

-spec varint(non_neg_integer()) -> binary().
varint(N) when N < 128 -> <<N>>;
varint(N) when N < 16384 -> <<1:1, N:7, (N bsr 7)>>;
varint(N) -> <<1:1, N:7, (varint(N bsr 7))/binary>>.

%% ---- From bytes

%% Fields that the schema does not have are left out. The bytes may be of anybody: nothing here creates atoms.
-spec decode(schema(), binary(), binary()) -> {ok, message()} | {error, decode_error()}.
decode(#{messages := Ms} = S, Name, Bytes) ->
    #{Name := M} = Ms,
    try {ok, take_message(Bytes, M, S, M.defaults, ?DEEP)} catch throw:{?MODULE, Why} -> {error, Why} end.

-spec bad(decode_error()) -> no_return().
bad(Why) -> throw({?MODULE, Why}).

%% Lists grow from the end, and are put in order when the message is over.
-spec take_message(binary(), map(), schema(), message(), non_neg_integer()) -> message().
take_message(_, _, _, _, 0) -> bad(too_deep);
take_message(Bytes, #{repeated := []} = M, S, Map, Deep) -> take(Bytes, M, S, Map, Deep);
take_message(Bytes, #{repeated := Lists} = M, S, Map, Deep) -> turn(Lists, take(Bytes, M, S, turn(Lists, Map), Deep)).

-spec turn([atom()], message()) -> message().
turn(Lists, Map) -> lists:foldl(fun(K, A) -> case A of #{K := [_, _ | _] = L} -> A#{K := lists:reverse(L)}; _ -> A end end, Map, Lists).

-spec take(binary(), map(), schema(), message(), non_neg_integer()) -> message().
take(<<>>, _, _, Map, _) -> Map;
take(Bytes, #{numbers := Ns} = M, S, Map, Deep) ->
    {Tag, Rest} = get_varint(Bytes),
    {Value, Rest1} = raw(Tag band 7, Tag bsr 3, Rest),
    take(Rest1, M, S, case Ns of #{(Tag bsr 3) := F} -> set(F, Tag band 7, Value, S, Map, Deep); _ -> Map end, Deep).

-spec raw(non_neg_integer(), non_neg_integer(), binary()) -> {non_neg_integer() | binary() | none, binary()}.
raw(_, 0, _) -> bad(bad_field_number);
raw(0, _, B) -> get_varint(B);
raw(1, _, <<V:8/binary, R/binary>>) -> {V, R};
raw(5, _, <<V:4/binary, R/binary>>) -> {V, R};
raw(2, _, B) -> {N, R} = get_varint(B), case R of <<V:N/binary, R1/binary>> -> {V, R1}; _ -> bad(truncated) end;
%% A group, that is of before proto2
raw(3, N, B) -> {none, group(N, B, ?DEEP)};
raw(W, _, _) -> bad(W in [1, 5] ? truncated : bad_wire_type).

-spec group(non_neg_integer(), binary(), non_neg_integer()) -> binary().
group(_, _, 0) -> bad(too_deep);
group(N, B, Deep) ->
    case get_varint(B) of
        {T, R} when T band 7 === 4 -> T bsr 3 === N ? R : bad(bad_group);
        {T, R} when T band 7 === 3 -> group(N, group(T bsr 3, R, Deep - 1), Deep);
        {T, R} -> {_, R1} = raw(T band 7, T bsr 3, R), group(N, R1, Deep)
    end.

-spec get_varint(binary()) -> {non_neg_integer(), binary()}.
get_varint(<<0:1, A:7, R/binary>>) -> {A, R};
get_varint(<<1:1, A:7, 0:1, B:7, R/binary>>) -> {B bsl 7 bor A, R};
get_varint(<<_, _/binary>> = B) -> get_varint(B, 0, 0);
get_varint(<<>>) -> bad(truncated).

-spec get_varint(binary(), non_neg_integer(), non_neg_integer()) -> {non_neg_integer(), binary()}.
get_varint(_, Shift, _) when Shift >= 70 -> bad(bad_varint);
get_varint(<<1:1, A:7, R/binary>>, Shift, N) -> get_varint(R, Shift + 7, A bsl Shift bor N);
get_varint(<<0:1, A:7, R/binary>>, Shift, N) -> {(A bsl Shift bor N) band 16#FFFFFFFFFFFFFFFF, R};
get_varint(<<>>, _, _) -> bad(truncated).

-spec set(field_def(), non_neg_integer(), non_neg_integer() | binary() | none, schema(), message(), non_neg_integer()) -> message().
set(#{label := repeated, name := K, type := T} = F, W, V, S, Map, Deep) ->
    #{K := L} = Map,
    %% Numbers may come together, whatever the schema says.
    Map#{K := (W === 2 andalso wire(T) !== 2 ? together(T, V, S, L) : [value(F, T, W, V, S, none, Deep) | L])};
set(#{label := map, name := K, type := {map, KT, VT}}, 2, V, S, Map, Deep) ->
    #{K := Old} = Map,
    One = #{label => one, presence => true, oneof => none, default => none},
    Entry = #{repeated => [], numbers => #{1 => One#{name => key, number => 1, type => KT}, 2 => One#{name => value, number => 2, type => VT}}},
    Pair = take_message(V, Entry, S, #{}, Deep - 1),
    Default = fun(Type) -> case Type of {message, N} -> S.messages[N].defaults; {enum, _} -> value(#{}, Type, 0, 0, S, none, Deep); _ -> zero(Type) end end,
    Map#{K := Old#{(Pair?.key ?? Default(KT)) => (Pair?.value ?? Default(VT))}};
set(#{label := map}, _, _, _, _, _) -> bad(bad_wire_type);
set(#{name := K, type := T, oneof := none} = F, W, V, S, Map, Deep) -> Map#{K => value(F, T, W, V, S, maps:get(K, Map, none), Deep)};
%% The last one of a oneof is the one that counts.
set(#{name := K, type := T} = F, W, V, S, Map, Deep) ->
    Value = value(F, T, W, V, S, maps:get(K, Map, none), Deep),
    (maps:without(F.rivals, Map))#{K => Value}.

-spec together(proto_type(), binary(), schema(), [field_value()]) -> [field_value()].
together(_, <<>>, _, L) -> L;
together(T, B, S, L) ->
    W = wire(T),
    {V, R} = raw(W, 1, B),
    together(T, R, S, [value(#{}, T, W, V, S, none, 1) | L]).

-spec value(map(), proto_type(), non_neg_integer(), non_neg_integer() | binary() | none, schema(), field_value(), non_neg_integer()) -> field_value().
value(_, T, W, V, S, Old, Deep) ->
    wire(T) === W orelse bad(bad_wire_type),
    case T of
        {message, Name} -> M = S.messages[Name], take_message(V, M, S, Old === none ? M.defaults : Old, Deep - 1);
        {enum, Name} -> I = signed(V band 16#FFFFFFFF, 32), case S.enums[Name] of #{names := #{I := A}} -> A; _ -> I end;
        int32 -> signed(V band 16#FFFFFFFF, 32);
        int64 -> signed(V, 64);
        uint32 -> V band 16#FFFFFFFF;
        uint64 -> V;
        sint32 -> unzigzag(V band 16#FFFFFFFF);
        sint64 -> unzigzag(V);
        bool -> V !== 0;
        string -> case unicode:characters_to_binary(V) of V -> V; _ -> bad(bad_utf8) end;
        bytes -> V;
        fixed32 -> <<I:32/little>> = V, I;
        fixed64 -> <<I:64/little>> = V, I;
        sfixed32 -> <<I:32/little-signed>> = V, I;
        sfixed64 -> <<I:64/little-signed>> = V, I;
        double -> case V of <<F:64/float-little>> -> F; <<_:48, _:4, 0:4, 0:1, _:7>> -> infinity; <<_:48, _:4, 0:4, 1:1, _:7>> -> '-infinity'; _ -> nan end;
        float -> case V of <<F:32/float-little>> -> F; <<0:16, 16#80, 16#7F>> -> infinity; <<0:16, 16#80, 16#FF>> -> '-infinity'; _ -> nan end
    end.

-spec signed(non_neg_integer(), pos_integer()) -> integer().
signed(V, Bits) when V >= 1 bsl (Bits - 1) -> V - (1 bsl Bits);
signed(V, _) -> V.

%% ---- What comes with Protocol Buffers

-spec known(binary()) -> binary() | none.
known("any.proto") -> "message Any { string type_url = 1; bytes value = 2; }";
known("timestamp.proto") -> "message Timestamp { int64 seconds = 1; int32 nanos = 2; }";
known("duration.proto") -> "message Duration { int64 seconds = 1; int32 nanos = 2; }";
known("empty.proto") -> "message Empty {}";
known("field_mask.proto") -> "message FieldMask { repeated string paths = 1; }";
known("struct.proto") -> """
    message Struct { map<string, Value> fields = 1; }
    enum NullValue { NULL_VALUE = 0; }
    message ListValue { repeated Value values = 1; }
    message Value { oneof kind { NullValue null_value = 1; double number_value = 2; string string_value = 3; bool bool_value = 4;
        Struct struct_value = 5; ListValue list_value = 6; } }
    """;
known("wrappers.proto") -> iolist_to_binary([["message ", N, "Value { ", T, " value = 1; }\n"] || {N, T} <- [{"Double", "double"}, {"Float", "float"}, {"Int64", "int64"},
    {"UInt64", "uint64"}, {"Int32", "int32"}, {"UInt32", "uint32"}, {"Bool", "bool"}, {"String", "string"}, {"Bytes", "bytes"}]]);
known(_) -> none.
