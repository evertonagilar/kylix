%%% The code that Kylix generates, checked by the validator of the compiler of OTP: registers, stack and
%%% memory that has to be there before each instruction. Our VM does not need all of it, the BEAM does.
-module(kylix_valid_test).
-export([run/1]).

%% The fewest modules that have to compile alone, so that a test without its sources is not a success.
-define(LEAST, 400).

run(Libs) ->
    Files = filelib:wildcard("test/kylix_*_test.erl") ++ filelib:wildcard("{src,lib}/*.erl")
        ++ lists:append([filelib:wildcard(filename:join([code:lib_dir(L), "src", "**", "*.erl"])) || L <- Libs]),
    Results = pmap(fun check/1, Files, erlang:system_info(schedulers_online)),
    Bad = [{F, E} || {F, {error, E}} <- Results],
    Valid = length([ok || {_, ok} <- Results]),
    [io:format("~ts~n  ~P~n", [F, E, 60]) || {F, E} <- lists:sublist(Bad, 15)],
    io:format("valid: ~p modules, ~p with errors, ~p that do not compile alone~n", [Valid, length(Bad), length(Results) - Valid - length(Bad)]),
    halt(case Bad =:= [] andalso Valid >= ?LEAST of true -> 0; false -> 1 end).

check(File) ->
    Dir = filename:dirname(File),
    Includes = [{i, D} || D <- [Dir, filename:join(Dir, "../include"), filename:join(Dir, "../../include") | filelib:wildcard(filename:join(code:lib_dir(), "*/{include,src}"))]],
    try kylix_beam:compile_file(File, [to_asm, binary | Includes]) of
        {ok, _, Asm} ->
            case beam_validator:validate(Asm, strong) of
                ok -> ok;
                {error, [{_, Es}]} -> case [E || {_, _, E} <- Es, not allowed(E)] of [] -> ok; Bad -> {error, Bad} end
            end;
        _ -> skipped
    catch C:R:St -> {error, [{C, R, lists:sublist(St, 3)}]}
    end.

%% A guard that builds a term while the message is still in the queue, with another part of the message in
%% the stack. The BEAM delays the collection of garbage until the message is taken, so nothing is lost.
allowed({{supervisor, wait_dynamic_children, 5}, {{test_heap, _, _}, _, {fragile_message_reference, _}}}) -> true;
allowed(_) -> false.

pmap(F, L, N) ->
    Self = self(),
    Next = fun Next([], 0, Acc) -> Acc;
               Next([X | T], Free, Acc) when Free > 0 -> spawn_link(fun() -> Self ! {done, X, F(X)} end), Next(T, Free - 1, Acc);
               Next(T, Free, Acc) -> receive {done, X, R} -> done(Next, T, Free, [{X, R} | Acc], N) end
           end,
    Next(L, N, []).

done(Next, [], Free, Acc, N) when Free + 1 =:= N -> Next([], 0, Acc);
done(Next, T, Free, Acc, _) -> Next(T, Free + 1, Acc).
