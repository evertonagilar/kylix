%%% Kylix Language Specification conformance (#205).
%%% EBNF notation validator, not a second Kylix parser.
-module(kylix_spec_test).
-export([run/1]).

run(Root) ->
    Grammar = filename:join([Root, "spec", "kylix.ebnf"]),
    CasesDir = filename:join([Root, "spec", "conformance"]),
    {ok, Text} = file:read_file(Grammar),
    Count = grammar(Text),
    ok = check_operators(),
    {ok, [Cases]} = file:consult(filename:join(CasesDir, "cases.term")),
    ok = check_manifest(CasesDir, Cases),
    Results = [check_case(CasesDir, Case) || Case <- Cases],
    Failed = [R || {fail, R} <- Results],
    Counts = count_modalities(Results),
    [io:format("FAIL ~tp~n", [R]) || R <- Failed],
    [io:format("NOT RUN (no kylix_mid) ~s [~s]~n", [Rel, Rule]) || {mid_not_run, Rel, Rule} <- Results],
    io:format("spec: ~w EBNF productions, ~w/~w cases passed (run=~w, lower=~w, error=~w, mid_error=~w, mid_not_run=~w, legacy=~w)~n",
              [Count, length(Cases) - length(Failed), length(Cases),
               maps:get(run, Counts, 0), maps:get(lower, Counts, 0),
               maps:get(error, Counts, 0), maps:get(mid_error, Counts, 0),
               maps:get(mid_not_run, Counts, 0), maps:get(legacy, Counts, 0)]),
    halt(min(1, length(Failed))).

grammar(Text) ->
    Lines = binary:split(Text, <<"\n">>, [global]),
    Rules = lists:foldl(fun rule/2, #{}, Lines),
    Refs = lists:usort(lists:append(maps:values(Rules))),
    [] = [N || N <- Refs, not maps:is_key(N, Rules)],
    Reach = reachable([<<"module-file">>, <<"legacy-module-file">>], Rules, #{}),
    [] = lists:sort(maps:keys(Rules) -- maps:keys(Reach)),
    map_size(Rules).

rule(Line, Rules) ->
    case string:trim(Line) of
        <<>> -> Rules;
        <<"#", _/binary>> -> Rules;
        L ->
            [Name, Right] = binary:split(L, <<" = ">>),
            match = re:run(Name, <<"^[a-z][a-z0-9-]*$">>, [{capture, none}]),
            false = maps:is_key(Name, Rules),
            Size = byte_size(Right) - 1,
            <<Body:Size/binary, $;>> = Right,
            {Refs, []} = alternative(tokens(binary_to_list(Body), [])),
            Rules#{Name => lists:usort(Refs)}
    end.

tokens([], Acc) -> lists:reverse(Acc);
tokens([C | T], Acc) when C =:= $\s; C =:= $\t; C =:= $\r ->
    tokens(T, Acc);
tokens([$" | T], Acc) ->
    {Literal, [$" | Rest]} = lists:splitwith(fun(C) -> C =/= $" end, T),
    tokens(Rest, [{terminal, list_to_binary(Literal)} | Acc]);
tokens([C | T], Acc) when C >= $a, C =< $z ->
    {Tail, Rest} = lists:splitwith(fun name_char/1, T),
    tokens(Rest, [{name, list_to_binary([C | Tail])} | Acc]);
tokens([C | T], Acc) when C =:= $,; C =:= $|; C =:= 40; C =:= 41;
                         C =:= 91; C =:= 93; C =:= 123; C =:= 125 ->
    tokens(T, [C | Acc]);
tokens([C | _], _) -> error({invalid_ebnf_character, C}).

name_char(C) -> (C >= $a andalso C =< $z) orelse
    (C >= $0 andalso C =< $9) orelse C =:= $-.

alternative(Tokens) ->
    {Refs, Rest} = sequence(Tokens),
    alt_tail(Rest, [Refs]).
alt_tail([$| | Tail], Acc) ->
    {More, Rest} = sequence(Tail),
    alt_tail(Rest, [More | Acc]);
alt_tail(Rest, Acc) -> {lists:append(lists:reverse(Acc)), Rest}.
sequence(Tokens) ->
    {Refs, Rest} = factor(Tokens),
    seq_tail(Rest, [Refs]).
seq_tail([$, | Tail], Acc) ->
    {More, Rest} = factor(Tail),
    seq_tail(Rest, [More | Acc]);
seq_tail(Rest, Acc) -> {lists:append(lists:reverse(Acc)), Rest}.
factor([{name, Name} | Rest]) -> {[Name], Rest};
factor([{terminal, _} | Rest]) -> {[], Rest};
factor([40 | Rest]) -> group(Rest, 41);
factor([91 | Rest]) -> group(Rest, 93);
factor([123 | Rest]) -> group(Rest, 125);
factor(Bad) -> error({invalid_ebnf_factor, Bad}).
group(Tokens, Closing) ->
    {Refs, [Closing | Rest]} = alternative(Tokens),
    {Refs, Rest}.

reachable([], _, Seen) -> Seen;
reachable([N | T], Rules, Seen) ->
    case maps:is_key(N, Seen) of
        true -> reachable(T, Rules, Seen);
        false -> reachable(maps:get(N, Rules) ++ T, Rules, Seen#{N => true})
    end.

check_operators() ->
    Expected = [
        {'?=',18,right}, {'=',20,right}, {'!',20,right}, {'?',25,right},
        {'orelse',30,left}, {'andalso',40,left},
        {'==',50,left}, {'/=',50,left}, {'=<',50,left}, {'<',50,left},
        {'>=',50,left}, {'>',50,left}, {'=:=',50,left}, {'=/=',50,left},
        {in,50,left}, {not_in,50,left}, {is,50,left}, {as,50,left},
        {union,55,left}, {union_all,55,left}, {except,55,left}, {except_all,55,left},
        {intersect,57,left}, {intersect_all,57,left}, {'++',60,right}, {'--',60,right},
        {'..',62,left}, {'..<',62,left}, {'??',65,right},
        {'+',70,left}, {'-',70,left}, {'bor',70,left}, {'bxor',70,left},
        {'bsl',70,left}, {'bsr',70,left}, {'or',70,left}, {'xor',70,left},
        {'*',80,left}, {'/',80,left}, {'div',80,left}, {'rem',80,left},
        {'band',80,left}, {'and',80,left}
    ],
    [] = [{Op, {P,A}, Actual} || {Op,P,A} <- Expected,
                                Actual <- [kylix_ks:infix_info(Op)], Actual =/= {P,A}],
    ok.

check_manifest(Dir, Cases) ->
    Paths = [Rel || {Rel, _, _} <- Cases],
    true = length(Paths) =:= length(lists:usort(Paths)),
    Actual = lists:sort(lists:append(
        [[filename:join(D, filename:basename(F)) ||
          F <- filelib:wildcard(filename:join([Dir, D, Ext]))]
         || {D, Ext} <- [{"valid", "*.ks"}, {"invalid", "*.ks"}, {"legacy", "*.erl"}]])),
    Actual = lists:sort(Paths),
    ok.

count_modalities(Results) ->
    lists:foldl(fun
        ({fail, _}, Acc) -> Acc;
        ({mid_not_run, _, _}, Acc) -> Acc#{mid_not_run => maps:get(mid_not_run, Acc, 0) + 1};
        ({ok, Mode}, Acc) -> Acc#{Mode => maps:get(Mode, Acc, 0) + 1}
    end, #{}, Results).

check_case(Dir, {Rel, Rule, Expected}) ->
    Path = filename:join(Dir, Rel),
    try
        case Expected of
            {legacy, Value} ->
                Value = execute(Path),
                {ok, legacy};
            _ ->
                {ok, Source} = file:read_file(Path),
                Result = kylix_ks:string(Source, Path),
                verify(Result, Path, Rel, Rule, Expected)
        end
    catch Class:Reason -> {fail, {Rel, Rule, Expected, Class, Reason}}
    end.

verify({error, {Line, Col, Message}}, _, _, _, {error, Line, Fragment}) ->
    true = Col >= 1,
    true = string:find(Message, Fragment) =/= nomatch,
    {ok, error};
verify({ok, Code}, _, _, _, lower) ->
    true = is_binary(Code),
    true = byte_size(Code) > 0,
    {ok, lower};
verify({ok, Code}, Path, Rel, Rule, {mid_error, Line}) ->
    Output = filename:join("spec-generated", filename:basename(Path, ".ks") ++ ".erl"),
    ok = filelib:ensure_dir(Output),
    ok = file:write_file(Output, Code),
    case code:which(kylix_mid) of
        non_existing -> {mid_not_run, Rel, Rule};
        _ ->
            {error, _, [{_, Errors}]} = compile:file(Output, [binary, return_errors, return_warnings]),
            true = lists:any(fun({{L, _}, kylix_mid, _}) -> L =:= Line; (_) -> false end, Errors),
            {ok, mid_error}
    end;
verify({ok, Code}, Path, _, _, {run, Value}) ->
    Output = filename:join("spec-generated", filename:basename(Path, ".ks") ++ ".erl"),
    ok = filelib:ensure_dir(Output),
    ok = file:write_file(Output, Code),
    Value = execute(Output),
    {ok, run};
verify(Result, _, _, _, Expected) ->
    error({unexpected_conformance_result, Expected, Result}).

execute(Path) ->
    Compiled = compile:file(Path, [binary, return_errors, return_warnings]),
    {Module, Bin} = case Compiled of
        {ok, M, B, _Warnings} -> {M, B};
        {ok, M, B} -> {M, B};
        Other -> error({compile_failed, Other})
    end,
    {module, Module} = code:load_binary(Module, Path, Bin),
    try Module:run() after code:purge(Module), code:delete(Module) end.
