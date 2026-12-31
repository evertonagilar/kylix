%% Arguments by name: f(Host, Secure := true).
-module(kylix_named_test).
-export([run/0, itself/2]).

-define(ORDER(X), area(3, Height := X)).
-define(SAME, same(B := 2, A := 1)).

-spec area(Width :: number(), Height :: number()) -> {number(), number()}.
area(W, H) -> {W, H}.

-spec same(A :: T, B :: U) -> {T, U} when T :: term(), U :: term().
same(A, B) -> {A, B}.

-spec send(To :: atom(), Body :: json(), Retry :: non_neg_integer() ?= 3, Wait :: pos_integer() ?= Retry * 10) -> {atom(), json(), non_neg_integer(), pos_integer()}.
send(To, Body, Retry, Wait) -> {To, Body, Retry, Wait}.

%% Two arities that are not of ?=.
-spec pick(A :: T) -> {one, T} when T :: term().
pick(A) -> {one, A}.
-spec pick(A :: T, B :: U, C :: V) -> {three, T, U, V} when T :: term(), U :: term(), V :: term().
pick(A, B, C) -> {three, A, B, C}.

-spec head(A :: T, B :: U, C :: V) -> {T, U, V} when T :: term(), U :: term(), V :: term().
head(A, B ?= 2, C ?= A + B) -> {A, B, C}.

-spec itself(A :: T, B :: U) -> {T, U} when T :: term(), U :: term().
itself(A, B) -> {A, B}.

-spec run() -> no_return().
run() ->
    Tests = [
        %% by place, by name, and out of order
        {all, fun() -> {area(Width := 1, Height := 2), area(1, Height := 2), area(Height := 2, Width := 1)} end, {{1, 2}, {1, 2}, {1, 2}}},
        {macro, fun() -> {?ORDER(4), ?SAME} end, {{3, 4}, {1, 2}}},
        {nested, fun() -> same(B := area(Height := 1, Width := 2), A := [area(5, Height := 6)]) end, {[{5, 6}], {2, 1}}},
        {'fun', fun() -> {F, G} = same(B := X -> X + 1, A := fun(X) -> X * 2 end), {F(4), G(4)} end, {8, 5}},
        {operators, fun() -> Ok = get(nothing) === undefined, same(B := Ok ? 1 : 2, A := undefined ?? 7) end, {7, 1}},
        {lines, fun() ->
            same(
                B := begin
                    2 % a comment, with a :=
                end,
                A :=
                    1
            ) end, {1, 2}},
        %% the order is the one that is written, and the defaults come after
        {order, fun() -> traced(fun() -> same(B := trace(b), A := trace(a)) end) end, {{a, b}, [b, a]}},
        {order_with_place, fun() -> traced(fun() -> head(trace(1), C := trace(3), B := trace(2)) end) end, {{1, 2, 3}, [1, 3, 2]}},
        {order_remote, fun() -> traced(fun() -> kylix_named_calls:open(Mode := trace(write), File := trace("a")) end) end, {{"a", write, {size, 10}}, [write, "a", {size, 10}]}},
        %% defaults
        {left_out, fun() -> {send(a, "1"), send(a, "1", Retry := 5), send(a, "1", Wait := 7), send(Wait := 1, Body := "2", To := b)} end,
            {{a, "1", 3, 30}, {a, "1", 5, 50}, {a, "1", 3, 7}, {b, "2", 3, 1}}},
        {to_json, fun() -> send(a, Wait := 7, Body := #{x => 1}) end, {a, "{\"x\":1}", 3, 7}},
        {in_the_head, fun() -> {head(1), head(1, C := 9), head(A := 5, B := 6)} end, {{1, 2, 3}, {1, 2, 9}, {5, 6, 11}}},
        {arities, fun() -> {pick(A := 1), pick(1, C := 3, B := 2)} end, {{one, 1}, {three, 1, 2, 3}}},
        {variable, fun() -> Secure = false, kylix_named_calls:connect("h", Secure := Secure) end, {"h", 443, false}},
        %% other modules
        {remote, fun() -> {kylix_named_calls:connect("h"), kylix_named_calls:connect("h", Port := 80), kylix_named_calls:connect(Secure := true, Host := "h"), kylix_named_calls:connect("h", Secure := true, Port := 81)} end,
            {{"h", 443, true}, {"h", 80, false}, {"h", 443, true}, {"h", 81, true}}},
        {remote_wrap, fun() -> kylix_named_calls:wrap(Times := 2, Value := x) end, [x, x]},
        {remote_only_by_name, fun() -> kylix_named_calls:open(File := "f", Size := 1) end, {"f", read, 1}},
        {otp, fun() -> {lists:seq(From := 1, To := 3), lists:nth(List := [a, b], N := 2)} end, {[1, 2, 3], b}},
        {module, fun() -> ?MODULE:itself(B := 1, A := 2) end, {2, 1}},
        %% what a type refuses is told as in any call
        {badtype, fun() -> try kylix_named_calls:connect("h", Secure := true, Port := 1 - 1) catch error:{badtype, #{argument := 2}} -> refused; error:E -> E end end, refused},
        {safecall, fun() -> {kylix_named_calls:risky(1, C := 2), kylix_named_calls:risky(1, C := 2, B := 3)} end, {{error, no_b}, {ok, {1, 3, 2}}}}
    ],
    Bad = [{Name, Got} || {Name, F, Expected} <- Tests, Got <- [try F() catch C:R:St -> {C, R, St} end], Got !== Expected],
    [io:format("  ~p: ~p~n", [Name, Got]) || {Name, Got} <- Bad],
    Errors = [E || {Call, Expected} = E <- errors(), Got <- [translate(Call)], Got !== Expected, io:format("  ~ts~n    ~0tp~n    ~0tp~n", [Call, Got, Expected]) === ok],
    N = length(Tests) + length(errors()),
    io:format("named: ~w of ~w passed~n", [N - length(Bad) - length(Errors), N]),
    halt(Bad === [] andalso Errors === [] ? 0 : 1).

-spec trace(T) -> T when T :: term().
trace(X) -> kylix_named_calls:trace(X).

-spec traced(fun(() -> R)) -> {R, [atom() | integer() | binary() | tuple()]} when R :: term().
traced(F) ->
    erase(trace),
    R = F(),
    {R, lists:reverse(erase(trace))}.

%% The column is of the name that is wrong, or of the function.
-spec translate(binary()) -> ok | {integer(), binary()} | {error, unicode:chardata()}.
translate(Call) ->
    Head = "-module(m).\n-export([f/3, t/0]).\n-spec f(Host :: a(), Port :: b(), Time :: c() ?= 1) -> ok.\nf(_, _, _) -> ok.\n-spec p(A :: a()) -> ok.\np(_) -> ok.\n-spec p(A :: a(), B :: a(), C :: a()) -> ok.\np(_, _, _) -> ok.\n-type a() :: integer(). -type b() :: integer(). -type c() :: integer().\nno(_) -> ok.\nq(A, B ?= 1, C, D) -> {A, B, C, D}.\n",
    %% Every function needs its -spec, but one is asked about without it.
    Spec = Call.starts_with("no(") ? "" : "-spec no(integer()) -> ok. ",
    Text = unicode:characters_to_list([binary:replace(Head, "q(A, B ?= 1, C, D) -> {A, B, C, D}.\n", <<>>), Spec, "-spec t() -> ok. t() -> ", Call, ".\n"]),
    case kylix_ks:string(Text, "/nowhere/m.ks") of
        {ok, _} -> ok;
        {error, {11, C, Why}} -> {C - 25 - byte_size(Spec), unicode:characters_to_binary(Why)};
        {error, {_, _, Why}} -> {error, Why}
    end.

-spec errors() -> [{charlist(), ok | {integer(), binary()}}].
errors() -> [
    {"f(1, Port := 2)", ok},
    {"f(1, Prt := 2)", {5, "f/3 has no argument Prt: it has Host, Port, Time"}},
    {"f(1, Port := 2, Port := 3)", {16, "the argument Port is there twice"}},
    {"f(1, 2, Host := 3)", {8, "the argument Host of f/3 is there already, in the place 1"}},
    {"f(1, Time := 3)", {0, "f/3 needs the argument Port"}},
    {"f(Host := 1, 2)", {13, "an argument without a name goes before the ones that have it"}},
    {"no(A := 1)", {0, "the arguments of no have no names here: they are in its -spec, as no(Host :: binary()), or in its first clause with ?="}},
    {"p(B := 1, A := 2)", {0, "p/3 needs the argument C"}},
    {"not_here:f(A := 1)", {10, "the names of the arguments of not_here:f are not known: there is no not_here.ks here, nor a .beam"}},
    {"lists:seq(Fro := 1, To := 2)", {10, "lists:seq/2 has no argument Fro: it has From, To"}},
    {"F = fun(X) -> X end, F(X := 1)", {23, "a name goes only in the call of a function that is known here: f(X := ...) or m:f(X := ...)"}}
].
