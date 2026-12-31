%% The types with where of a .ks: X is T in a body and in a guard, the arguments of a -spec, and what is told when one is wrong.
%% Each type has beside it the function that it must be equal to, and both see the same values.
-module(kylix_refine_test).
-export([run/0, connect/2, sum/1, row/1, configure/1, settings/1, safe/1, start/1, start/2, count/2, over/2, forest/1, tagged/1, bounded/1, open/1, open/2, open/3, calculate/2, calculate/3, buffer/1, first/0, only/0]).
-include("kylix_refine.hrl").

-define(MAX, 65535).
-type port() :: u16() where Value in 1..?MAX.
-type privileged() :: port() where Value < 1024.
-type percentage() :: u8() where Value in 0..100.
-type positive_float() :: float() where Value > 0.0.
-type even() :: integer() where Value rem 2 === 0.
-type odd() :: integer() where Value rem 2 !== 0.
-type non_zero() :: integer() where Value != 0.
-type power_of_two() :: pos_integer()
    where (Value band (Value - 1)) === 0.
-type mac() :: binary() where byte_size(Value) === 6.
-type username() :: binary() where byte_size(Value) in 3..32.
-type non_empty(T) :: [T] where Value != [].
-type row3() :: [number()] where length(Value) === 3.
-type matrix() :: [row3()] where length(Value) === 3.
-type operation() :: atom() where Value in [add, subtract].
%% The predicate fails for most of the values, and then they are not of the type.
-type test_val() :: integer() | float() | atom() | binary() | bitstring() | list() | tuple() | map() | pid() | reference() | function().
-type first_one() :: test_val() where hd(Value) === 1.
-type not_first_one() :: test_val() where not (hd(Value) === 1).
-type six_or_x() :: test_val() where byte_size(Value) === 6 orelse Value === x.
-type ratio() :: test_val() where 10 div Value > 2.
-type pointed() :: tuple() where element(1, Value) in [a, b].
-type nested() :: test_val() where Value.port is port().
-type big_map() :: map() where map_size(Value) > 1.
-type tree() :: leaf | {tree(), percentage(), tree()}.
-type auto() :: #limits{} where Value#limits.low =< Value#limits.high.
-type open() :: #{port := port(), atom() | binary() => test_val()}.
-type deployment() :: #{min := non_neg_integer(), max := pos_integer(), replicas := non_neg_integer(), name => username()}
    where Value.min =< Value.max andalso Value.replicas in Value.min..Value.max.
-type tags() :: #{port := port(), atom() => percentage()}.
-type counts() :: #{atom() := integer()}.
-type version() :: bits(4) where Value === 4.
-record(server, {port = 8080 :: port(), cpu = 80 :: percentage(), tags = [] :: [username()]}).
-proto(prefix, {version = 4 :: version(), ihl = 5 :: bits(4), length :: u16()}).

%% ------------------------------------------------------------------- contracts

-spec connect(binary(), Port :: port()) -> {ok, integer()}.
connect(<<>>, Port) -> {ok, Port};
connect(_, 80) -> {ok, 0};
connect(_, Port) -> {ok, Port}.

%% The call inside does not look at the list again.
-spec sum([percentage()]) -> integer().
sum([H | T]) -> H + sum(T);
sum([]) -> 0.

-spec row(row3()) -> number().
row([A, B, C]) -> A + B + C.

-spec configure(#server{}) -> integer().
configure(Config) -> Config#server.port.

-spec settings(undefined | deployment()) -> undefined | deployment().
settings(Value) -> Value.

-spec safe(port()) -> {ok, integer()} | {error, badarith | {badtype, map()}}.
safe(P) safecall -> 65535 div (P - 1).

-spec start(port(), [port()]) -> {port(), [port()]}.
start(P, Others ?= [P + 1]) -> {P, Others}.

-spec count([port()], non_zero()) -> integer().
count([_ | T], N) when N > 0 -> count(T, N + 1);
count([], N) -> N;
count(L, N) -> fun count/2 =:= fun ?MODULE:count/2 orelse length(L) - N.

%% One with where in one clause only: what each position may be is what any clause says.
-spec over(port(), a) -> a; (atom(), b) -> b.
over(_, X) -> X.

-spec forest([tree()]) -> non_neg_integer().
forest(L) -> length(L).

-spec tagged(tags()) -> ok.
tagged(_) -> ok.

-spec bounded(X) -> X when X :: {ok, Y}, Y :: port().
bounded(X) -> X.

%% The defaults of a specification.
-spec open(
    Host    :: binary(),
    Port    :: port()        ?= 443, % the one of https
    Timeout :: pos_integer() ?= Port * 2
) -> {binary(), port(), pos_integer()}.
open(Host, P, T) when is_binary(Host) -> {Host, P, T}.

-spec calculate(add | multiply, A :: number(), B :: number() ?= 2) -> number().
calculate(add, A, B) -> A + B;
calculate(multiply, A, B) -> A * B.

%% The names are of the specification, and not of the clauses; and a default is evaluated only when it is used.
-spec buffer(Size :: pos_integer(), pos_integer() ?= noted(Size) > 4 ? 1 : 2) -> {pos_integer(), pos_integer()}.
buffer(Other, Size) -> {Other, Size}.
-spec noted(pos_integer()) -> pos_integer().
noted(N) -> put(noted, [N | get(noted) ?? []]), N.

-spec first(port() ?= 5) -> {ok, port()} | {error, badarith | {badtype, map()}}.
first(X) safecall -> X.

-spec only(X, [X] ?= []) -> [X].
only(X, L) -> [X | L].
-spec only() -> [integer()].
only() -> only(1).

-spec signed() -> [{charlist(), tuple() | list(), tuple() | list()}].
signed() ->
    erase(noted),
    [{"the defaults of a specification", {{<<>>, 443, 886}, {<<>>, 80, 160}, {<<>>, 80, 1}}, {open(<<>>), open(<<>>, 80), open(<<>>, 80, 1)}},
     {"with many clauses", {5, 6, 9}, {calculate(add, 3), calculate(multiply, 3), calculate(multiply, 3, 3)}},
     {"evaluated when it is used", {{4, 2}, {5, 1}, {6, 9}, [5, 4]}, {buffer(4), buffer(5), buffer(6, 9), get(noted)}},
     {"with safecall, and with variables of types", {{ok, 5}, [1]}, {first(), only()}},
     {"a wrong argument of one that was made", {badtype, 2, 0}, try open(<<>>, 0) catch error:{badtype, #{argument := N, value := V}} -> {badtype, N, V} end},
     {"the specifications that were made", [{2, 1}, {3, 1}], begin
        {ok, Erl} = kylix_ks:string("-module(m).\n-spec f(A :: integer(), B :: integer() ?= 1, C :: a ?= a) -> A when A :: integer().\nf(_, B, _) -> B.\n-spec g(A :: integer(), B :: b ?= b) -> {A :: a, b}.\ng(A, _) -> A.\n-spec h(x, a ?= a) -> y.\nh(_, _) -> y.", "m.ks"),
        [{2, length(string:split(Erl, "-spec g(", all)) - 1 - 1}, {3, length(string:split(Erl, "-spec h(", all)) - 2}] end}].

-spec contracts() -> [{charlist(), tuple() | list() | atom(), tuple() | list() | atom()}].
contracts() ->
    Bad = fun(F, Args) -> try apply(?MODULE, F, Args) of V -> {returned, V} catch error:{badtype, What}:Stack -> [{?MODULE, F1, Args, _} | _] = Stack, true = F1 in [F, list_to_atom(unicode:characters_to_list([atom_to_list(F), ".body"]))], maps:without([type], What) end end,
    Is = fun(F, Args) -> try apply(?MODULE, F, Args) catch error:{badtype, #{type := T}} -> T end end,
    [{"an argument", {{ok, 1}, {ok, 0}, {ok, 65535}}, {connect(<<>>, 1), connect(<<"a">>, 80), connect(<<"a">>, 65535)}},
     {"a wrong argument", [#{argument => 2, path => [], value => V} || V <- [0, 65536, 1.0, <<"80">>, undefined]], [Bad(connect, [<<>>, V]) || V <- [0, 65536, 1.0, <<"80">>, undefined]]},
     {"its type", <<"port() where Value in 1..?MAX">>, Is(connect, [<<>>, 0])},
     {"a list", {150, #{argument => 1, path => [2], value => 101}, #{argument => 1, path => [], value => x}, #{argument => 1, path => [], value => 3}}, {sum([50, 100]), Bad(sum, [[1, 101]]), Bad(sum, [x]), Bad(sum, [[1, 2 | 3]])}},
     {"a list by its length", {6, #{argument => 1, path => [], value => [1, 2]}, #{argument => 1, path => [3], value => a}}, {row([1, 2, 3]), Bad(row, [[1, 2]]), Bad(row, [[1, 2, a]])}},
     {"a record", {8080, #{argument => 1, path => [port], value => 70000}, #{argument => 1, path => [cpu], value => 150}, #{argument => 1, path => [tags, 2], value => <<"b">>}, #{argument => 1, path => [], value => {server, 1}}},
        {configure(#server{}), Bad(configure, [#server{port = 70000}]), Bad(configure, [#server{cpu = 150}]), Bad(configure, [#server{tags = [<<"abc">>, <<"b">>]}]), Bad(configure, [{server, 1}])}},
     {"a map", {undefined, #{min => 1, max => 5, replicas => 3}}, {settings(undefined), settings(#{min => 1, max => 5, replicas => 3})}},
     {"a wrong map", [#{argument => 1, path => [max], missing => true}, #{argument => 1, path => [name], value => <<>>}, #{argument => 1, path => [other], unknown => true}, #{argument => 1, path => [], value => #{min => 1, max => 5, replicas => 6}}, #{argument => 1, path => [], value => 7}],
        [Bad(settings, [M]) || M <- [#{min => 1}, #{min => 1, max => 5, replicas => 3, name => <<>>}, #{min => 1, max => 5, replicas => 3, other => 1}, #{min => 1, max => 5, replicas => 6}, 7]]},
     {"with safecall", {{ok, 65535}, {error, badarith}, true}, {safe(2), safe(1), case safe(0) of {error, {badtype, #{value := 0}}} -> true; Other -> Other end}},
     {"with ?=", {{1, [2]}, {1, [3]}, #{argument => 1, path => [], value => 0}, #{argument => 2, path => [1], value => 0}}, {start(1), start(1, [3]), Bad(start, [0, []]), Bad(start, [1, [0]])}},
     {"a function that calls itself", {4, #{argument => 2, path => [], value => 0}}, {count([1, 2, 3], 1), Bad(count, [[], 0])}},
     {"two clauses of a specification", {a, b, #{argument => 1, path => [], value => 0}}, {over(1, a), over(x, b), Bad(over, [0, a])}},
     {"a type that contains itself", {2, #{argument => 1, path => [2, 3, 2], value => 200}}, {forest([leaf, {leaf, 5, leaf}]), Bad(forest, [[leaf, {leaf, 1, {leaf, 200, leaf}}]])}},
     {"keys of a type", {ok, #{argument => 1, path => [a], value => 101}, #{argument => 1, path => [<<"a">>], unknown => true}}, {tagged(#{port => 80, a => 1}), Bad(tagged, [#{port => 80, a => 101}]), Bad(tagged, [#{port => 80, <<"a">> => 1}])}},
     {"when of a specification", {{ok, 1}, #{argument => 1, path => [2], value => 0}}, {bounded({ok, 1}), Bad(bounded, [{ok, 0}])}},
     {"of another module", {{ok, 1}, ok, true, true}, {kylix_refine_types:listen(1), kylix_refine_types:both(6, none),
        try kylix_refine_types:listen(0) catch error:{badtype, #{value := 0}} -> true end, try kylix_refine_types:both(5, 4) catch error:{badtype, #{argument := 1}} -> true end}}].

%% ------------------------------------------------------------------- X is T

%% {Name, Test in a body, the same with is not, the reference}
-spec types() -> [{charlist(), fun((test_val()) -> boolean()), fun((test_val()) -> boolean()), fun((test_val()) -> boolean())}].
types() ->
    Proper = fun(L) -> is_list(L) andalso (try length(L) of _ -> true catch _:_ -> false end) end,
    Port = fun(V) -> is_integer(V) andalso V >= 1 andalso V =< 65535 end,
    Percentage = fun(V) -> is_integer(V) andalso V >= 0 andalso V =< 100 end,
    Name = fun(V) -> is_binary(V) andalso byte_size(V) >= 3 andalso byte_size(V) =< 32 end,
    Row = fun(V) -> Proper(V) andalso length(V) =:= 3 andalso lists:all(fun is_number/1, V) end,
    Tree = fun T(leaf) -> true; T({A, P, B}) -> T(A) andalso Percentage(P) andalso T(B); T(_) -> false end,
    Limits = fun({limits, L, H}) -> is_integer(L) andalso is_integer(H) andalso H > 0; (_) -> false end,
    Tested = fun(F) -> fun(V) -> try F(V) catch error:_ -> false end end end,
    [{"port()", fun(V) -> V is port() end, fun(V) -> V is not port() end, Port},
     {"privileged()", fun(V) -> V is privileged() end, fun(V) -> V is not privileged() end, fun(V) -> Port(V) andalso V < 1024 end},
     {"percentage()", fun(V) -> V is percentage() end, fun(V) -> V is not percentage() end, Percentage},
     {"positive_float()", fun(V) -> V is positive_float() end, fun(V) -> V is not positive_float() end, fun(V) -> is_float(V) andalso V > 0 end},
     {"even()", fun(V) -> V is even() end, fun(V) -> V is not even() end, fun(V) -> is_integer(V) andalso V rem 2 =:= 0 end},
     {"odd()", fun(V) -> V is odd() end, fun(V) -> V is not odd() end, fun(V) -> is_integer(V) andalso V rem 2 =/= 0 end},
     {"non_zero()", fun(V) -> V is non_zero() end, fun(V) -> V is not non_zero() end, fun(V) -> is_integer(V) andalso V =/= 0 end},
     {"power_of_two()", fun(V) -> V is power_of_two() end, fun(V) -> V is not power_of_two() end, fun(V) -> lists:member(V, [1 bsl N || N <- lists:seq(0, 100)]) end},
     {"mac()", fun(V) -> V is mac() end, fun(V) -> V is not mac() end, fun(V) -> is_binary(V) andalso byte_size(V) =:= 6 end},
     {"username()", fun(V) -> V is username() end, fun(V) -> V is not username() end, Name},
     {"non_empty(port())", fun(V) -> V is non_empty(port()) end, fun(V) -> V is not non_empty(port()) end, fun(V) -> Proper(V) andalso V =/= [] andalso lists:all(Port, V) end},
     {"row3()", fun(V) -> V is row3() end, fun(V) -> V is not row3() end, Row},
     {"matrix()", fun(V) -> V is matrix() end, fun(V) -> V is not matrix() end, fun(V) -> Proper(V) andalso length(V) =:= 3 andalso lists:all(Row, V) end},
     {"operation()", fun(V) -> V is operation() end, fun(V) -> V is not operation() end, fun(V) -> V =:= add orelse V =:= subtract end},
     {"first_one()", fun(V) -> V is first_one() end, fun(V) -> V is not first_one() end, Tested(fun(V) -> hd(V) =:= 1 end)},
     {"not_first_one()", fun(V) -> V is not_first_one() end, fun(V) -> V is not not_first_one() end, Tested(fun(V) -> not (hd(V) =:= 1) end)},
     {"six_or_x()", fun(V) -> V is six_or_x() end, fun(V) -> V is not six_or_x() end, fun(V) -> V =:= x orelse is_bitstring(V) andalso byte_size(V) =:= 6 end},
     {"ratio()", fun(V) -> V is ratio() end, fun(V) -> V is not ratio() end, Tested(fun(V) -> 10 div V > 2 end)},
     {"pointed()", fun(V) -> V is pointed() end, fun(V) -> V is not pointed() end, Tested(fun(V) -> lists:member(element(1, V), [a, b]) end)},
     {"nested()", fun(V) -> V is nested() end, fun(V) -> V is not nested() end, fun(#{port := P}) -> Port(P); (_) -> false end},
     {"big_map()", fun(V) -> V is big_map() end, fun(V) -> V is not big_map() end, fun(V) -> is_map(V) andalso map_size(V) > 1 end},
     {"tree()", fun(V) -> V is tree() end, fun(V) -> V is not tree() end, Tree},
     {"auto()", fun(V) -> V is auto() end, fun(V) -> V is not auto() end, fun(V) -> Limits(V) andalso element(2, V) =< element(3, V) end},
     {"open()", fun(V) -> V is open() end, fun(V) -> V is not open() end, fun(#{port := P}) -> Port(P); (_) -> false end},
     {"deployment()", fun(V) -> V is deployment() end, fun(V) -> V is not deployment() end,
        fun(#{min := A, max := B, replicas := R} = V) -> is_integer(A) andalso A >= 0 andalso is_integer(B) andalso B > 0 andalso is_integer(R) andalso A =< B andalso R >= A andalso R =< B andalso maps:keys(V) -- [min, max, replicas, name] =:= [] andalso (not is_map_key(name, V) orelse Name(map_get(name, V))); (_) -> false end},
     {"tags()", fun(V) -> V is tags() end, fun(V) -> V is not tags() end, fun(#{port := P} = V) -> Port(P) andalso lists:all(fun({K, X}) -> is_atom(K) andalso Percentage(X) end, maps:to_list(maps:remove(port, V))); (_) -> false end},
     {"counts()", fun(V) -> V is counts() end, fun(V) -> V is not counts() end, fun(V) -> is_map(V) andalso map_size(V) > 0 andalso lists:all(fun({K, X}) -> is_atom(K) andalso is_integer(X) end, maps:to_list(V)) end},
     {"version()", fun(V) -> V is version() end, fun(V) -> V is not version() end, fun(V) -> V =:= 4 end},
     {"#server{}", fun(V) -> V is #server{} end, fun(V) -> V is not #server{} end, fun({server, P, C, T}) -> Port(P) andalso Percentage(C) andalso Proper(T) andalso lists:all(Name, T); (_) -> false end},
     {"#prefix{}", fun(V) -> V is #prefix{} end, fun(V) -> V is not #prefix{} end, fun({prefix, 4, I, L}) -> is_integer(I) andalso I >= 0 andalso I < 16 andalso is_integer(L) andalso L >= 0 andalso L =< 65535; (_) -> false end},
     {"small()", fun(V) -> V is small() end, fun(V) -> V is not small() end, fun(V) -> V =:= none orelse lists:member(V, [0, 1, 2, 3]) end},
     {"port_number()", fun(V) -> V is kylix_refine_types:port_number() end, fun(V) -> V is not kylix_refine_types:port_number() end, Port},
     {"pair(port())", fun(V) -> V is kylix_refine_types:pair(port()) end, fun(V) -> V is not kylix_refine_types:pair(port()) end, fun({A, B}) -> Port(A) andalso Port(B); (_) -> false end},
     {"config()", fun(V) -> V is kylix_refine_types:config() end, fun(V) -> V is not kylix_refine_types:config() end, fun(#{port := P} = V) -> Port(P) andalso maps:keys(V) -- [port, name] =:= [] andalso (not is_map_key(name, V) orelse lists:member(map_get(name, V), [0, 1, 2, 3, none])); (_) -> false end},
     {"inet:port_number()", fun(V) -> V is inet:port_number() end, fun(V) -> V is not inet:port_number() end, fun(V) -> is_integer(V) andalso V >= 0 andalso V =< 65535 end},
     {"calendar:datetime()", fun(V) -> V is calendar:datetime() end, fun(V) -> V is not calendar:datetime() end, fun({{Y, M, D}, {H, I, X}}) -> lists:all(fun is_integer/1, [Y, M, D, H, I, X]) andalso Y >= 0 andalso M in 1..12 andalso D in 1..31 andalso H in 0..23 andalso I in 0..59 andalso X in 0..59; (_) -> false end},
     {"iodata()", fun(V) -> V is iodata() end, fun(V) -> V is not iodata() end, Tested(fun(V) -> iolist_size(V) >= 0 end)},
     {"string()", fun(V) -> V is string() end, fun(V) -> V is not string() end, fun(V) -> is_binary(V) andalso unicode:characters_to_binary(V) =:= V end},
     {"charlist()", fun(V) -> V is charlist() end, fun(V) -> V is not charlist() end, fun(V) -> Proper(V) andalso lists:all(fun(C) -> is_integer(C) andalso C >= 0 andalso C =< 16#10FFFF end, V) end},
     {"erlang:string()", fun(V) -> V is erlang:string() end, fun(V) -> V is not erlang:string() end, fun(V) -> Proper(V) andalso lists:all(fun(C) -> is_integer(C) andalso C >= 0 andalso C =< 16#10FFFF end, V) end},
     {"timeout()", fun(V) -> V is timeout() end, fun(V) -> V is not timeout() end, fun(V) -> V =:= infinity orelse is_integer(V) andalso V >= 0 end},
     {"<<_:3, _:_*2>>", fun(V) -> V is <<_:3, _:_*2>> end, fun(V) -> V is not <<_:3, _:_*2>> end, fun(V) -> is_bitstring(V) andalso bit_size(V) >= 3 andalso bit_size(V) rem 2 =:= 1 end},
     {"fun((_, _) -> any())", fun(V) -> V is fun((_, _) -> any()) end, fun(V) -> V is not fun((_, _) -> any()) end, fun(V) -> is_function(V, 2) end},
     {"a | {ok, port()} | -1", fun(V) -> V is (a | {ok, port()} | -1) end, fun(V) -> V is not (a | {ok, port()} | -1) end, fun(V) -> V =:= a orelse V =:= -1 orelse is_tuple(V) andalso tuple_size(V) =:= 2 andalso element(1, V) =:= ok andalso Port(element(2, V)) end},
     {"nonempty_list()", fun(V) -> V is [term(), ...] end, fun(V) -> V is not [term(), ...] end, fun([_ | _]) -> true; (_) -> false end},
     {"none()", fun(V) -> V is none() end, fun(V) -> V is not none() end, fun(_) -> false end}].

%% The same types in guards.
-spec kind(test_val()) -> atom().
kind(V) when V is privileged() -> privileged;
kind(V) when V is port(), V is not percentage() -> port;
kind(V) when V is operation() orelse V is mac() -> operation_or_mac;
kind(V) when V is deployment(); V is auto() -> limits;
kind(V) when V is not even(), V is not (atom() | tuple() | map() | list() | bitstring()) -> other;
kind(V) when V is even() -> even;
kind(_) -> none.

-spec kind_too(test_val()) -> atom().
kind_too(V) ->
    [Port, Privileged, Percentage, Operation, Mac, Deployment, Auto, Even] = [begin {_, _, _, F} = lists:keyfind(N, 1, types()), F(V) end || N <- ["port()", "privileged()", "percentage()", "operation()", "mac()", "deployment()", "auto()", "even()"]],
    if Privileged -> privileged; Port, not Percentage -> port; Operation; Mac -> operation_or_mac; Deployment; Auto -> limits;
        not Even, not is_atom(V), not is_tuple(V), not is_map(V), not is_list(V), not is_bitstring(V) -> other; Even -> even; true -> none end.

-spec values() -> [test_val()].
values() ->
    Simple = [0, 1, 2, 3, 4, 5, 7, 8, 80, 99, 100, 101, 1023, 1024, 65534, 65535, 65536, 1 bsl 64, 1 bsl 64 + 1, -1, -2, -(1 bsl 70), 0.0, -0.0, 1.0, 0.5, -3.0, 1.0e300, add, subtract, a, x, leaf, infinity, none, true, undefined, '',
        <<>>, <<"ab">>, <<"abc">>, <<1:7>>, <<1:3>>, <<1:44>>, <<1:48>>, binary:copy(<<"a">>, 32), binary:copy(<<"a">>, 33), [], "abc", [1], [1, 2, 3], [1, 2.0, 3], [1, 2 | 3], [1 | 2], [[1, 2, 3], [1, 2, 3], [4, 5, 6]], [[1, 2, 3], [1, 2, 3], [4, 5]],
        [<<"a">>, [$b | <<"c">>]], [a], [$a, 300], {}, {a}, {b, 1}, {c}, {ok, 1}, {ok, 0}, {1, 2}, {1, 2, 3}, {leaf, 1, leaf}, {leaf, 101, leaf}, {{leaf, 0, leaf}, 100, {leaf, 5, leaf}}, {{2025, 2, 29}, {1, 2, 3}}, {{2025, 13, 1}, {1, 2, 3}},
        #limits{}, #limits{low = 11}, #limits{low = x}, {limits}, #{}, #{port => 1}, #{port => 0}, #{port => 1, name => 3}, #{port => 1, name => 4}, #{port => 1, a => 100}, #{port => 1, <<"a">> => 100}, #{a => 1}, #{a => 1, b => 2}, #{a => x}, #{1 => 1},
        #{min => 1, max => 5, replicas => 3}, #{min => 1, max => 5, replicas => 6}, #{min => 6, max => 5, replicas => 6}, #{min => 1, max => 5, replicas => 3, name => <<"abc">>}, #{min => 1, max => 5, replicas => 3, name => <<>>}, #{min => 1, max => 5, replicas => 3, other => 1}, #{min => 1, max => 5},
        #server{}, #server{port = 0}, #server{tags = [<<"abc">>]}, #server{tags = [<<"abc">> | x]}, {server, 1}, #prefix{length = 3}, #prefix{version = 6, length = 3}, #prefix{length = 65536}, self(), make_ref(), fun kind/1, fun(_, _) -> ok end],
    rand:seed(exsss, {1, 2, 3}),
    Simple ++ [random(3) || _ <- lists:seq(1, 1500)].

-spec random(non_neg_integer()) -> test_val().
random(0) -> case rand:uniform(6) of 1 -> rand:uniform(130) - 10; 2 -> rand:uniform(70000); 3 -> lists:nth(rand:uniform(6), [leaf, a, add, x, ok, none]); 4 -> binary:copy(<<"z">>, rand:uniform(8)); 5 -> rand:uniform() * 4 - 2; 6 -> 1 bsl rand:uniform(70) end;
random(N) ->
    case rand:uniform(6) of
        1 -> [random(N - 1) || _ <- lists:seq(1, rand:uniform(4) - 1)];
        2 -> {random(N - 1), random(0), random(N - 1)};
        3 -> {ok, random(N - 1)};
        4 -> #{lists:nth(rand:uniform(6), [port, min, max, replicas, name, a]) => random(0) || _ <- lists:seq(1, 5)};
        5 -> #server{port = random(0), cpu = random(0)};
        6 -> random(0)
    end.

-spec is_types() -> [{charlist(), [], [test_val() | tuple() | charlist()]}].
is_types() ->
    Values = values(),
    [{Name, [], [V || V <- Values, Yes(V) =/= Reference(V) orelse No(V) =:= Reference(V)]} || {Name, Yes, No, Reference} <- types()]
        ++ [{"some are, and some are not", [], [Name || {Name, Yes, _, _} <- types(), Name =/= "none()", not (lists:any(Yes, Values) andalso not lists:all(Yes, Values))]},
            {"in guards", [], [{V, kind(V), kind_too(V)} || V <- Values, kind(V) =/= kind_too(V)]}].

%% ------------------------------------------------------------------- where it may be

-define(PORT(X), X is port()).

-spec places() -> [{charlist(), tuple() | list() | binary(), tuple() | list() | binary()}].
places() ->
    put(n, 0),
    Once = fun() -> put(n, get(n) + 1), get(n) end,
    Value = 3,
    M = #{port => 443, max => 5, min => 1, replicas => 3},
    [{"evaluated once", {true, false, 2}, {Once() is non_zero(), Once() is not non_zero(), get(n)}},
     {"the variable Value of the program", {3, true, false}, {Value, Value is odd(), Value is even()}},
     {"with other operators", {yes, no, true, true, false, true}, {80 is port() ? yes : no, 0 is port() ? yes : no, 0 is port() orelse 1 is port(), not 0 is port(), 1 is port() =:= false, 5 is integer() andalso 6 is not atom()}},
     {"after a field and a change", {true, false, true}, {M.port is port(), M#{port := 0}.port is port(), maps:remove(port, M) is deployment()}},
     {"a change that ends it", {true, false, true, false}, {#limits{} is auto(), (#limits{})#limits{low = 11} is auto(), maps:remove(port, M) is deployment(), (maps:remove(port, M))#{replicas := 6} is deployment()}},
     {"in a query and in functions", {[1, 2], [0, 70000], [1]}, {[from X in [0, 1, 2] where X is port() select X], [X || X <- [0, 1, 70000], X is not port()], [0, 1].filter(X -> X is port())}},
     {"in a table", [{b, 2}], begin T = ets:new(t, []), ets:insert(T, [{a, 0}, {b, 2}]), [from {K, V} in ets(T) where V is port() select {K, V}] end},
     {"in a text", <<"1: true">>, ~f"{{1}}: {{1 is port()}}"},
     {"in a macro", {true, false}, {?PORT(1), ?PORT(0)}},
     {"in a case and an if", {a, b}, {case 1 of X when X is port() -> a; _ -> b end, if Value is even() -> a; true -> b end}},
     {"the word is", {is, [is], #{is => 1}}, {is, [is], #{is => 1}}},
     {"a -proto with a refined field", {true, <<4:4, 5:4, 9:16>>, 6, false}, begin
        P = #prefix{length = 9}, B = <<P:prefix/proto>>, <<#prefix{version = V6}/proto>> = <<6:4, 5:4, 9:16>>, {P is #prefix{}, B, V6, V6 is version()} end}].

%% ------------------------------------------------------------------- X as T, and json()

-type action() :: atom() where Value in [add, subtract].
-type ballot() :: #{vote := cats | dogs, age => pos_integer(), birthday => {1..12, 1..31}}.
-type branch() :: #{v := integer(), kids := [branch()]}.
-type short_doc() :: json() where byte_size(Value) < 20.
-type tally() :: #{name := binary(), atom() => integer()}.
-type loose() :: #{name := binary(), atom() | binary() => test_val()}.
-record(host, {port = 8080 :: port(), name :: binary(), load = 0.5 :: float()}).

-spec keep(atom(), json()) -> {atom(), json()}.
keep(K, J) -> {K, J}.

-spec page(integer()) -> json().
page(0) -> [];
page(N) when N === 1 -> M = #{a => N}, {x, "{}"} = keep(x, #{}), M#{b => 2};
page(2) -> "[1]";
page(N) when N > 2 -> #{n => N}.

-spec conversions() -> [{binary(), test_val(), test_val()}].
conversions() ->
    Wrong = fun(F) -> try F() catch error:{badtype, #{path := Path} = W} -> {Path, maps:keys(maps:without([path, type, value], W))} end end,
    Big = 1 bsl 70,
    X = #{b => 1},
    [{~f"as {{I}}", Expected, Wrong(F)} || {I, {Expected, F}} <- lists:enumerate([
        {80, fun() -> 80 as port() end}, {8080, fun() -> "8080" as port() end}, {8080, fun() -> binary_to_list("8080") as port() end}, {80, fun() -> 80.0 as port() end},
        {{[], []}, fun() -> 80.5 as port() end}, {{[], []}, fun() -> "0" as port() end}, {{[], []}, fun() -> "80x" as port() end}, {{[], []}, fun() -> [] as port() end},
        {81, fun() -> 1 + ("80" as port()) end}, {{add, subtract}, fun() -> {"add" as action(), binary_to_list("subtract") as action()} end}, {{[], []}, fun() -> "multiply" as action() end},
        {#{vote => cats, age => 42, birthday => {12, 25}}, fun() -> ~b'{"vote": "cats", "age": "42", "birthday": [12, 25]}' as ballot() end},
        {#{vote => dogs}, fun() -> #{vote => "dogs"} as ballot() end}, {{[vote], []}, fun() -> ~b'{"vote": "birds"}' as ballot() end}, {{[vote], [missing]}, fun() -> "{}" as ballot() end},
        {{["x"], [unknown]}, fun() -> ~b'{"vote": "cats", "x": 1}' as ballot() end}, {{[], []}, fun() -> ~b'{"vote":' as ballot() end}, {{[birthday, 1], []}, fun() -> #{vote => cats, birthday => [13, 1]} as ballot() end},
        {{[vote], []}, fun() -> #{vote => "cats"} as #{vote := dogs} end},
        {#{v => 1, kids => [#{v => 2, kids => []}]}, fun() -> ~b'{"v":1,"kids":[{"v":2,"kids":[]}]}' as branch() end}, {{[kids, 2, v], []}, fun() -> ~b'{"v":1,"kids":[{"v":2,"kids":[]},{"v":"x","kids":[]}]}' as branch() end},
        {~b'{"a":[1,2.5,"x"]}', fun() -> #{a => [1, 2.5, "x"]} as json() end}, {~b'{"a": 1}', fun() -> ~b'{"a": 1}' as json() end}, {{[], []}, fun() -> "abc" as json() end}, {{[], []}, fun() -> {a, 1} as json() end},
        {"[1,2]", fun() -> [1, 2] as short_doc() end}, {{[], []}, fun() -> (0 .. 20) as short_doc() end},
        {#{name => "x", element => 3}, fun() -> ~b'{"name":"x","element":"3"}' as tally() end}, {{["no atom of this name"], [unknown]}, fun() -> ~b'{"name":"x","no atom of this name":"3"}' as tally() end},
        {#{name => "x", "y" => "3"}, fun() -> ~b'{"name":"x","y":"3"}' as loose() end}, {{["a"], [ambiguous]}, fun() -> #{name => "x", a => 1, "a" => 2} as tally() end},
        {#host{name = "n"}, fun() -> #{name => "n"} as #host{} end}, {{[name], [missing]}, fun() -> #{port => 1} as #host{} end}, {{[port], []}, fun() -> #{port => 0, name => ""} as #host{} end}, {{["cpu"], [unknown]}, fun() -> #{"cpu" => 0, name => ""} as #host{} end},
        {#host{port = 99, name = "abc", load = 1.0}, fun() -> {host, "99", abc, 1} as #host{} end},
        {{infinity, 50}, fun() -> {"infinity" as timeout(), "50" as timeout()} end}, {50, fun() -> "50" as (integer() | float()) end}, {1.5, fun() -> "1.5" as number() end}, {{true, false}, fun() -> {"true" as boolean(), "false" as boolean()} end},
        {{[], [ambiguous]}, fun() -> 5 as (charlist() | binary()) end}, {"5", fun() -> 5 as (string() | binary()) end},
        {{"42", "0.1", "a", "\x{e9}"}, fun() -> {42 as binary(), 0.1 as binary(), a as binary(), [16#e9] as binary()} end}, {{[], []}, fun() -> undefined as binary() end},
        {{"abc", "42", "x", "café"}, fun() -> {"abc" as string(), 42 as string(), ~s"x" as string(), ~s"café" as string()} end},
        {{[], []}, fun() -> <<255>> as string() end}, {{[], []}, fun() -> <<16#C0, 16#AF>> as string() end}, {{[], []}, fun() -> <<16#ED, 16#A0, 16#80>> as string() end}, {{[], []}, fun() -> <<16#C3>> as string() end}, {{[], []}, fun() -> undefined as string() end},
        {{~s"abc", ~s"42", ~s"x"}, fun() -> {"abc" as charlist(), 42 as charlist(), ~s"x" as charlist()} end}, {{[2], []}, fun() -> ["1", y] as [integer()] end}, {[1, 2], fun() -> ["1", 2] as [integer(), ...] end}, {{[], []}, fun() -> [] as [integer(), ...] end},
        {float(Big), fun() -> Big as float() end}, {{[], []}, fun() -> Big + 1 as float() end}, {self(), fun() -> self() as pid() end}, {{[], []}, fun() -> "<0.1.0>" as pid() end},
        {{[], []}, fun() -> "no atom of this name either" as atom() end}, {conversions, fun() -> "conversions" as atom() end},
        {{money, 1250}, fun() -> "12.50" as kylix_refine_money:money() end}, {{money, 700}, fun() -> 7 as kylix_refine_money:money() end}, {{money, 7}, fun() -> {money, 7} as kylix_refine_money:money() end},
        {{[], [reason]}, fun() -> "12,50" as kylix_refine_money:money() end}, {{[], []}, fun() -> "5000.00" as kylix_refine_money:money() end}, {{[2], []}, fun() -> 1.5 as kylix_refine_money:money() end}, {{[], [reason]}, fun() -> abc as kylix_refine_money:money() end},
        {#{price => {money, 100}}, fun() -> #{"price" => 1} as #{price := kylix_refine_money:money()} end},
        {{true, false, false, false, true}, fun() -> {"[1, 2]" is json(), "[1, 2" is json(), 1 is json(), "1" is not json(), "{}" is short_doc()} end},
        {{a, ~b'{"k":[1,"x"]}'}, fun() -> keep(a, #{k => [1, "x"]}) end}, {{b, ~b'{"b":1}'}, fun() -> keep(b, X) end}, {{b, "[2,4]"}, fun() -> keep(b, [N * 2 || N <- [1, 2]]) end}, {{c, ~b'{"b":2}'}, fun() -> keep(c, X#{b := 2}) end},
        {["[]", 2, "[1]", ~b'{"n":3}'], fun() -> [page(0), map_size(json:decode(page(1))), page(2), page(3)] end}, {ok, fun() -> kylix_refine_types:save(#{a => 1}) end}, {{[], [argument]}, fun() -> kylix_refine_types:save("{") end}])].

%% X is json() answers as json:decode/1 does: these documents, with some changes, of which one in ten is still JSON.
-spec texts() -> [{charlist(), {[], true}, {[binary()], boolean()}}].
texts() ->
    rand:seed(exsss, {1, 2, 3}),
    Docs = [~b'{"a":[1,-2.5e3,true,null,"x\n\u00e9\ud83d\ude00"],"b":{},"c":[]}', " [ 1 , 0.5 , -0 , 1E5, 1e+5, 1e-400 ] ", ~b'{"k":{"k":[[[]]]}}', "1e308", ~b'[false,"caf\x{e9}\x{1f600}"]'],
    Reads = fun(B) -> try json:decode(B) of _ -> true catch error:_ -> false end end,
    Some = ["", "01", "-", "1.", "1e", "1e999", ~B("\ud800"), ~B("\udc00"), ~B("\udbff\udfff"), ~B("\ud800\ud800"), ~b'{"a":1,}', "[1,]", "{1:2}", "nul", "nullx", "1 2", <<"\"", 16#ED, 16#A0, 16#80, "\"">>, <<"\"", 16#C0, 16#80, "\"">>, <<16#EF, 16#BB, 16#BF, "1">>, <<"\"", 1, "\"">>, <<1:3>>],
    All = Some ++ Docs ++ [lists:foldl(fun(_, B) -> changed(B) end, D, lists:seq(1, rand:uniform(3))) || D <- Docs, _ <- lists:seq(1, 1500)],
    [{"texts", {[], true}, {[B || B <- All, (B is json()) =/= Reads(B)], length([B || B <- All, Reads(B)]) > 300}}].

-spec changed(binary()) -> binary().
changed(B) ->
    P = rand:uniform(byte_size(B) + 1) - 1,
    <<A:P/binary, R/binary>> = B,
    C = binary:at("{}[]\",:\\ue0123456789dD8c-+.Etfn \n\t", rand:uniform(34) - 1),
    case {rand:uniform(5), R} of
        {1, <<_, T/binary>>} -> <<A/binary, T/binary>>;
        {2, <<_, T/binary>>} -> <<A/binary, C, T/binary>>;
        {3, _} -> <<A/binary, C, R/binary>>;
        {4, _} -> <<A/binary, (rand:uniform(256) - 1), R/binary>>;
        _ -> <<A/binary, R/binary, R/binary>>
    end.

%% ------------------------------------------------------------------- what is not accepted

-spec mistakes() -> [{charlist(), ok | {pos_integer(), match}, ok | {pos_integer(), match | charlist()}}].
mistakes() ->
    Told = fun(Text) -> case kylix_ks:string(unicode:characters_to_list(["-module(m).\n", Text]), "m.ks") of {error, {L, _, Why}} -> {L, Why}; {ok, _} -> ok end end,
    [{Text, {Line, match}, case Told(Text) of {L, Why} -> {L, case string:find(Why, Part) of nomatch -> Why; _ -> match end}; Other -> Other end} || {Text, Line, Part} <- [
        {"-type a() :: integer() where X > 1.\nf(V) -> V is a().", 2, "only the variable Value"},
        {"-type a() :: integer()\n where foo(Value).\nf(V) -> V is a().", 3, "foo/1 is not for a guard"},
        {"-type a() :: integer() where .", 2, "nothing after where"},
        {"-type a() :: integer() where Value > 1, Value < 3.", 2, "one expression"},
        {"-type a() :: 1..5 where Value > 7.", 2, "no value is a a()"},
        {"-type a() :: atom() where Value in [1, 2].", 2, "no value is a a()"},
        {"-type a() :: any() where Value is a().", 2, "asks for a() itself"},
        {"-type a() :: #r{} where Value#r.x > 1.\n-record(r, {y}).", 2, "no field x"},
        {"f(V) ->\n V is nothing().", 3, "there is no type nothing/0"},
        {"f(V) -> V is lists:nothing().", 2, "there is no type lists:nothing()"},
        {"f(V) -> V is no_such_module:t().", 2, "there is no type no_such_module:t()"},
        {"f(V) -> V is #r{}.", 2, "the record #r{}"},
        {"f(V) when V is [atom()] -> V.", 2, "is not for guards"},
        {"-type a() :: [any()] where length(Value) > 2.\nf(V) when V is not a() -> V.", 3, "may fail"},
        {"-spec f(A :: b(), B :: c() ?= C, C :: d() ?= 1) -> ok.\nf(_, _, _) -> ok.", 2, "uses C, that is not an argument before it"},
        {"-spec f(A :: b() ?= 1, B :: c()) -> ok.\nf(_, _) -> ok.", 3, "are the last ones"},
        {"-spec f(a ?= 1) -> ok.\nf(_ ?= 1) -> ok.", 3, "the specification of f/1, in line 2, has ?= too"},
        {"-spec f(a ?= 1) -> ok; (b) -> ok.\nf(_) -> ok.", 2, "only one clause"},
        {"-spec f(a, b ?= 1) -> ok.\nf(_) -> ok.", 2, "no function f/2"},
        {"-spec f(a) -> ok ?= 1.\nf(_) -> ok.", 2, "goes after an argument"},
        {"-type p() :: 0..65535 where Value > 0.\n-spec f(P :: p()\n ?= 70000) -> ok.\nf(_) -> ok.", 4, "the default 70000 is not p() where Value > 0"},
        {"f(V) when V as integer() > 1 -> V.", 2, "as is not for guards"},
        {"f(V) -> V as nothing().", 2, "there is no type nothing/0"},
        {"-type a(T) :: {T, a({T})} | none.\nf(V) -> V is a(1).", 1, "never ends"}]]
    ++ [{Text, ok, Told(Text)} || Text <- [
        "-type where() :: a.\n-type b() :: where() | {where}.\n-spec where() -> where().\nwhere() -> where.",
        "-type a() :: integer() where Value > 1.\n-spec f(no_such_module:t(), a()) -> ok.\nf(_, _) -> ok.",
        "-spec f(?X) -> ok.\nf(_) -> ok.", "-spec f(atom(), atom()) -> boolean().\nf(is, X) -> X =:= is.", "-spec f(atom(), atom()) -> {atom(), [atom()], boolean()}.\nf(as, X) -> {as, [as], X =:= as}."]].

%% -checks(full), for the tests of a program, and -checks(off). The one of the module comes before the option.
-spec results() -> [{tuple() | charlist(), list() | {error, tuple()}, list() | {error, tuple()}}].
results() ->
    Of = fun(Attribute, Options) ->
        Text = unicode:characters_to_list(["-module(kylix_refine_made).\n-export([f/1, g/1]).\n", Attribute, "\n-type small() :: integer() where Value < 10.\n-spec f(integer()) -> {ok, small()}.\nf(X) -> {ok, X}.\n-spec g(small()) -> {small(), boolean()}.\ng(X) -> {X, X is small()}.\n"]),
        {ok, Erl} = kylix_ks:string(Text, "kylix_refine_made.ks", Options),
        {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list(Erl)),
        {ok, M, Beam} = compile:forms([begin {ok, F} = erl_parse:parse_form(Ts), F end || Ts <- split(Tokens, [])], []),
        {module, M} = code:load_binary(M, ~s"", Beam),
        code:purge(M),
        [try F(X) catch error:{badtype, #{argument := A}} -> A end || {F, X} <- [{fun M:f/1, 9}, {fun M:f/1, 10}, {fun M:g/1, 9}, {fun M:g/1, 10}]]
    end,
    Full = [{ok, 9}, result, {9, true}, 1],
    On = [{ok, 9}, {ok, 10}, {9, true}, 1],
    Off = [{ok, 9}, {ok, 10}, {9, true}, {10, false}],
    [{{checks, A, O}, Expected, Of(A, O)} || {A, O, Expected} <- [
        {"", #{}, On}, {"", #{checks => full}, Full}, {"", #{checks => off}, Off},
        {"-checks(full).", #{}, Full}, {"-checks(off).", #{checks => full}, Off}, {"-checks(on).", #{checks => off}, On}]]
    ++ [{"-checks(some)", {error, {2, 8, ~s"-checks is only one, of full, on or off"}}, kylix_ks:string("-module(m).\n-checks(some).\n", "m.ks")}].


-spec split([tuple()], [tuple()]) -> [[tuple()]].
split([{dot, _} = D | T], Acc) -> [lists:reverse(Acc, [D]) | split(T, [])];
split([H | T], Acc) -> split(T, [H | Acc]);
split([], _) -> [].

-spec run() -> no_return().
run() ->
    Tests = is_types() ++ conversions() ++ texts() ++ contracts() ++ signed() ++ places() ++ mistakes() ++ results(),
    Wrong = [T || {_, Expected, Found} = T <- Tests, Expected =/= Found],
    [io:format("~ts~n  expected ~0tP~n  found    ~0tP~n", [N, E, 40, F, 40]) || {N, E, F} <- Wrong],
    io:format("refine: ~w of ~w passed~n", [length(Tests) - length(Wrong), length(Tests)]),
    halt(case Wrong of [] -> 0; _ -> 1 end).
