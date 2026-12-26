%%% How long the VM takes with 30 small programs, in ms: the best of several turns.
%%%   make bench                      this Kylix and the official Erlang (OTHER)
%%%   make bench BEFORE=folder/otp    and another Kylix, as the one of a release
-module(kylix_bench).
-export([run/1, table/1, child/1]).
-record(st, {a = 0, b = 0, c = [], d = x, e = y}).

%% The table of the files that run/1 wrote. The last column of each one is how many times the first.
table(Files) ->
    [First | _] = All = [maps:from_list(element(2, file:consult(F))) || F <- Files],
    Names = [N || {N, _} <- element(2, file:consult(hd(Files)))],
    Times = fun(N, M) -> map_get(N, M) / max(map_get(N, First), 0.05) end,
    Mean = fun(L) -> math:exp(lists:sum(L) / length(L)) end,
    io:format("~-14s~ts~n", ["ms", [io_lib:format("~18ts", [filename:basename(F, ".bench")]) || F <- Files]]),
    [io:format("~-14s~ts~n", [N, [io_lib:format("~10.1f ~6.2fx", [map_get(N, M), Times(N, M)]) || M <- All]]) || N <- Names],
    io:format("~-14s~ts~n", ["mean", [io_lib:format("~17.2fx", [Mean([math:log(Times(N, M)) || N <- Names])]) || M <- All]]).

run(File) ->
  L = lists:seq(1, 1000), Ks = [{I, I * 2} || I <- L], M = maps:from_list(Ks), Bin = binary:copy(<<"hello, world 123;">>, 200),
  Times = [begin erase(), rand:seed(exsss, 1), {N, lists:min([time(F) || _ <- lists:seq(1, 5)]) / 1000} end || {N, F} <- [
   {fib, fun() -> fib(25) end},
   {loop_int, fun() -> loop(1000000, 0) end},
   {tuples, fun() -> tup(200000, {1, 2}) end},
   {record_update, fun() -> rec(200000, #st{}) end},
   {map_list, fun() -> rep(200, fun() -> lists:map(fun(X) -> X + 1 end, L) end) end},
   {foldl, fun() -> rep(200, fun() -> lists:foldl(fun(X, A) -> X + A end, 0, L) end) end},
   {body_rec, fun() -> rep(200, fun() -> dbl(L) end) end},
   {pairs, fun() -> rep(100, fun() -> [{K, V + 1} || {K, V} <- Ks, V > 5] end) end},
   {sort, fun() -> rep(20, fun() -> lists:sort(fun(A, B) -> A > B end, L) end) end},
   {sort_bif, fun() -> rep(100, fun() -> lists:sort([(X * 7919) rem 1009 || X <- L]) end) end},
   {keyfind, fun() -> [lists:keyfind(X, 1, Ks) || X <- L] end},
   {map_get, fun() -> rep(100, fun() -> [maps:get(X, M) || X <- L] end) end},
   {map_put, fun() -> rep(20, fun() -> lists:foldl(fun(X, A) -> A#{X => 1} end, #{}, L) end) end},
   {map_small, fun() -> ms(100000, #{a => 1, b => 2, c => 3}) end},
   {bin_scan, fun() -> rep(20, fun() -> scan(Bin, 0) end) end},
   {bin_build, fun() -> rep(20, fun() -> build(Bin, <<>>) end) end},
   {bin_split, fun() -> rep(50, fun() -> binary:split(Bin, <<";">>, [global]) end) end},
   {str_list, fun() -> S = binary_to_list(Bin), rep(20, fun() -> string:split(S, ";", all) end) end},
   {format, fun() -> rep(2000, fun() -> io_lib:format("~p ~s ~w", [{a, 1}, "abc", 12]) end) end},
   {json, fun() -> J = json:encode(#{<<"a">> => L}), B = iolist_to_binary(J), rep(20, fun() -> json:decode(B) end) end},
   {ets, fun() -> T = ets:new(t, []), [ets:insert(T, {X, X}) || X <- L], rep(30, fun() -> [ets:lookup(T, X) || X <- L] end), ets:delete(T) end},
   {msgs, fun() -> P = spawn_link(?MODULE, child, [self()]), pp(30000, P), P ! stop end},
   {spawn, fun() -> rep(10000, fun() -> S = self(), spawn(fun() -> S ! x end), receive x -> ok end end) end},
   {gen_call, fun() -> {ok, P} = gen_event:start(), rep(5000, fun() -> gen_event:which_handlers(P) end) end},
   {trycatch, fun() -> tc(100000) end},
   {atoms_case, fun() -> ac(300000, a) end},
   {sets, fun() -> S = sets:from_list(L), rep(30, fun() -> [sets:is_element(X, S) || X <- L] end) end},
   {gbtree, fun() -> lists:foldl(fun(X, T) -> gb_trees:enter((X * 7919) rem 10007, X, T) end, gb_trees:empty(), lists:seq(1, 5000)) end},
   {term_bin, fun() -> rep(100, fun() -> binary_to_term(term_to_binary(Ks)) end) end},
   {float, fun() -> fl(500000, 1.0) end}
  ]],
  ok = file:write_file(File, [io_lib:format("~p.~n", [T]) || T <- Times]).

time(F) -> garbage_collect(), element(1, timer:tc(F)).
rep(0, _) -> ok; rep(N, F) -> F(), rep(N - 1, F).
fib(N) when N < 2 -> N; fib(N) -> fib(N - 1) + fib(N - 2).
loop(0, A) -> A; loop(N, A) -> loop(N - 1, (A bxor N) band 16#ffffff).
tup(0, T) -> T; tup(N, {A, B}) -> tup(N - 1, {B, A}).
rec(0, S) -> S; rec(N, S = #st{a = A, b = B}) -> rec(N - 1, S#st{a = A + 1, b = B + A}).
dbl([H | T]) -> [H * 2 | dbl(T)]; dbl([]) -> [].
ms(0, M) -> M; ms(N, #{a := A} = M) -> ms(N - 1, M#{a := A + 1}).
scan(<<$;, R/binary>>, N) -> scan(R, N + 1); scan(<<_, R/binary>>, N) -> scan(R, N); scan(<<>>, N) -> N.
build(<<C, R/binary>>, A) -> build(R, <<A/binary, (C + 1)>>); build(<<>>, A) -> A.
child(P) -> receive stop -> ok; X -> P ! X, child(P) end.
pp(0, _) -> ok; pp(N, P) -> P ! N, receive N -> pp(N - 1, P) end.
tc(0) -> ok; tc(N) -> try (if N rem 2 =:= 0 -> throw(a); true -> ok end) catch throw:a -> ok end, tc(N - 1).
ac(0, _) -> ok; ac(N, S) -> ac(N - 1, case S of a -> b; b -> c; c -> d; d -> e; e -> a end).
fl(0, X) -> X; fl(N, X) -> fl(N - 1, X * 1.0000001 + 0.5).
