%%% Kylix Language Specification conformance (#205).
%%% EBNF notation validator, not a second Kylix parser.
-module(kylix_spec_test).
-export([run/1]).

run(Root) ->
    Grammar = filename:join([Root, "spec", "kylix.ebnf"]),
    CasesDir = filename:join([Root, "spec", "conformance"]),
    {ok, Text} = file:read_file(Grammar),
    Count = grammar(Text),
    ok = check_operators(filename:join(Root, "spec")),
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

check_operators(SpecDir) ->
    SpecOps = parse_spec_operators(filename:join(SpecDir, "operators.md")),
    CompilerOps = kylix_ks:infix_operators(),
    ok = compare_operator_catalogs(SpecOps, CompilerOps),
    [] = [{Op, {P, A}, Actual} || {Op, P, A} <- SpecOps,
                                  Actual <- [kylix_ks:infix_info(Op)], Actual =/= {P, A}],
    %% Self-test bidirectional detection (addition, removal, precedence/assoc drift)
    {error, #{only_in_compiler := [{synthetic_op, 99, left}]}} =
        compare_operator_catalogs(SpecOps, [{synthetic_op, 99, left} | CompilerOps]),
    [{Dropped, P0, A0} | RestComp] = CompilerOps,
    {error, #{only_in_spec := [{Dropped, P0, A0}]}} =
        compare_operator_catalogs(SpecOps, RestComp),
    P1 = P0 + 1,
    {error, #{only_in_spec := [{Dropped, P0, A0}], only_in_compiler := [{Dropped, P1, A0}]}} =
        compare_operator_catalogs(SpecOps, [{Dropped, P1, A0} | RestComp]),
    ok.

compare_operator_catalogs(SpecOps, CompilerOps) ->
    SpecDupes = SpecOps -- lists:usort(SpecOps),
    CompDupes = CompilerOps -- lists:usort(CompilerOps),
    SpecSet = lists:usort(SpecOps),
    CompSet = lists:usort(CompilerOps),
    OnlyInSpec = SpecSet -- CompSet,
    OnlyInCompiler = CompSet -- SpecSet,
    case {SpecDupes, CompDupes, OnlyInSpec, OnlyInCompiler} of
        {[], [], [], []} -> ok;
        _ -> {error, #{
                spec_duplicates => SpecDupes,
                compiler_duplicates => CompDupes,
                only_in_spec => OnlyInSpec,
                only_in_compiler => OnlyInCompiler
             }}
    end.

parse_spec_operators(Path) ->
    {ok, Bin} = file:read_file(Path),
    Lines = string:split(binary_to_list(Bin), "\n", all),
    lists:append([parse_operator_row(string:trim(L)) || L <- Lines]).

parse_operator_row([$|| _] = Line) ->
    Cols = [string:trim(C) || C <- string:split(Line, "|", all), string:trim(C) =/= ""],
    case Cols of
        [LevelStr, OpsStr, AssocStr] ->
            case string:to_integer(LevelStr) of
                {Level, ""} when Level > 0 ->
                    Assoc = case AssocStr of
                        "L" ++ _ -> left;
                        "R" ++ _ -> right
                    end,
                    Ops = [normalize_spec_op(string:trim(O)) || O <- string:split(OpsStr, ",", all)],
                    [{Op, Level, Assoc} || Op <- Ops];
                _ -> []
            end;
        _ -> []
    end;
parse_operator_row(_) -> [].

normalize_spec_op("? :") -> '?';
normalize_spec_op("not in") -> not_in;
normalize_spec_op("union all") -> union_all;
normalize_spec_op("except all") -> except_all;
normalize_spec_op("intersect all") -> intersect_all;
normalize_spec_op(S) -> list_to_atom(S).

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
