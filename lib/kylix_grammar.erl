%% Parsers from a grammar (PEG), compiled to functions that match binaries.
%%
%%     -module(conf).
%%     -compile({parse_transform, kylix_grammar}).
%%     -grammar("""
%%     conf  <- _ Pairs:pair* => maps:from_list(Pairs) ;
%%     pair  <- Name:word "=" _ Value:word => {Name, Value} ;
%%     word "word" <- <[a-z0-9]+> _ ;
%%     _     <- [ \t\r\n]* ;
%%     """).
%%
%% gives conf:parse(Text) -> {ok, Value} | {error, Error}, and conf:parse(Rule, Text). load/2 makes the
%% same module from a text at run time. -grammar_file("conf.kg") reads it from a file, next to the source.
%% See docs/GRAMATICA.md.
-module(kylix_grammar).
-export([parse_transform/2, compile/2, load/2, check/1, try_it/3, format/2, error_at/3, explain/3, read_expressions/2, format_error/1]).

%% ===================================================================
%% Interface
%% ===================================================================

parse_transform(Forms, _Opts) ->
    case grammars(Forms, "nofile") of
        [] -> Forms;
        [{File, L, Name, Given}] ->
            try
                %% The text begins in the line after the three quotes.
                {From, Text, Line} = case Name of
                    grammar -> {File, Given, erl_anno:line(L) + 1};
                    grammar_file -> {filename:join(filename:dirname(File), Given), none, 1}
                end,
                {From, generate(rules_of(case Text of none -> read(From); _ -> Text end, Line), Line)}
            of
                {Place, Functions} ->
                    Made = [{attribute, 1, file, {Place, 1}} || Place =/= File] ++ Functions,
                    {Before, [Module | After]} = lists:splitwith(fun(F) -> element(3, F) =/= module end, Forms),
                    {Own, Eof} = lists:splitwith(fun(F) -> element(1, F) =/= eof end, After),
                    Before ++ [Module, exports() | [F || F <- Own, element(3, F) =/= Name]] ++ Made ++ Eof
            catch
                throw:{At, Why} when Name =:= grammar -> {error, [{File, [{At, ?MODULE, Why}]}], []};
                throw:{unread, Why} -> {error, [{File, [{erl_anno:line(L), ?MODULE, Why}]}], []};
                throw:{At, Why} -> {error, [{filename:join(filename:dirname(File), Given), [{At, ?MODULE, Why}]}], []}
            end;
        [_, {File, L, _, _} | _] -> {error, [{File, [{erl_anno:line(L), ?MODULE, "a module can have only one grammar"}]}], []}
    end.

%% With the file where each one is: it changes with -include and -file.
grammars([{attribute, _, file, {File, _}} | T], _) -> grammars(T, File);
grammars([{attribute, L, Name, Given} | T], File) when Name =:= grammar; Name =:= grammar_file -> [{File, L, Name, Given} | grammars(T, File)];
grammars([_ | T], File) -> grammars(T, File);
grammars([], _) -> [].

read(File) ->
    case file:read_file(File) of
        {ok, B} -> B;
        {error, E} -> throw({unread, [File, ": ", file:format_error(E)]})
    end.

%% Whether a grammar is well written, without the functions that it calls: ok | {error, [{Line, Message}]}
check(Text) ->
    try generate(rules_of(Text, 1), 1) of _ -> ok catch throw:{Line, Why} -> {error, [{Line, text(Why)}]} end.

%% What a grammar reads from a text, without its actions. Rule: where it begins, or first.
try_it(Grammar, Rule, Text) ->
    try
        Rules = [{N, L, Label, without_actions(E)} || {N, L, Label, E} <- rules_of(Grammar, 1)],
        Start = case Rule of first -> element(1, hd(Rules)); _ -> Rule end,
        lists:keymember(Start, 1, Rules) orelse throw({1, ["there is no rule ", atom_to_list(Start)]}),
        {ok, M, Beam} = compile:forms([{attribute, 1, module, kylix_grammar_try}, exports() | generate(Rules, 1)], []),
        {module, M} = code:load_binary(M, "", Beam),
        M:parse(Start, Text)
    catch throw:{Line, Why} -> {error, [{Line, text(Why)}]}
    end.

%% {ok, Module, Beam} | {error, [{Line, Message}]}
compile(Module, Text) ->
    try generate(rules_of(Text, 1), 1) of
        Functions ->
            Forms = [{attribute, 1, file, {atom_to_list(Module), 1}}, {attribute, 1, module, Module}, exports() | Functions],
            case compile:forms(Forms, [return_errors]) of
                {ok, Module, Beam} -> {ok, Module, Beam};
                {ok, Module, Beam, _} -> {ok, Module, Beam};
                {error, Errors, _} -> {error, [{line(L), text(M:format_error(E))} || {_, Es} <- Errors, {L, M, E} <- Es]}
            end
    catch
        throw:{Line, Why} -> {error, [{Line, text(Why)}]}
    end.

%% ok | {error, [{Line, Message}]}
load(Module, Text) ->
    case compile(Module, Text) of
        {ok, Module, Beam} ->
            code:purge(Module),
            {module, Module} = code:load_binary(Module, atom_to_list(Module), Beam),
            ok;
        Error -> Error
    end.

%% An error of a parser, for people: file, line, column, and the line with a mark under the place.
format(File, #{line := Line, column := Column, message := Message, source := Source}) ->
    Under = [case C of $\t -> $\t; _ -> $\s end || C <- string:slice(Source, 0, Column - 1)],
    text(io_lib:format("~ts:~w:~w: ~ts~n    ~ts~n    ~ts^~n", [File, Line, Column, Message, Source, Under])).

%% The same kind of error, for what a program finds later. Mark is the value of a @ in the grammar.
error_at(Text, Mark, Message) ->
    Bin = to_binary(Text),
    At = byte_size(Bin) - Mark,
    <<Before:At/binary, Rest/binary>> = Bin,
    LineStart = case binary:matches(Before, <<"\n">>) of [] -> 0; Ms -> element(1, lists:last(Ms)) + 1 end,
    <<_:LineStart/binary, Own/binary>> = Before,
    [Tail | _] = binary:split(Rest, [<<"\n">>, <<"\r">>]),
    #{line => 1 + length(binary:matches(Before, <<"\n">>)), column => 1 + length(chars(Own)),
      message => text(Message), source => chars(<<Own/binary, Tail/binary>>)}.

format_error(Why) -> Why.

line({L, _}) -> L;
line(L) -> L.

text(T) -> unicode:characters_to_binary(T).

to_binary(T) when is_binary(T) -> T;
to_binary(T) -> text(T).

%% The characters of a text, or its bytes if it is not UTF-8.
chars(Bin) -> case unicode:characters_to_list(Bin) of L when is_list(L) -> L; _ -> binary_to_list(Bin) end.

%% ===================================================================
%% Where a text is wrong
%% ===================================================================
%% The generated functions only say that it is. Here the grammar runs again over the text, noting what was
%% expected at the farthest place reached: that is almost always where the mistake is.

explain(Rules, Start, Bin) ->
    {Result, Noted} = follow({ref, Start, 0}, Bin, Rules, {byte_size(Bin), []}),
    {Left, Expected} = case Result of
        false -> Noted;
        Rest -> note(Rest, "end of input", Noted)
    end,
    Rest1 = binary:part(Bin, byte_size(Bin), -Left),
    Names = unique(lists:reverse(Expected)),
    Found = found(Rest1),
    Message = case Names of [] -> ["unexpected ", Found]; _ -> ["expected ", list(Names), ", found ", Found] end,
    (error_at(Bin, Left, Message))#{expected => [text(N) || N <- Names], found => text(Found)}.

%% {Rest | false, {Bytes left at the farthest failure, What was expected there}}. The latter is `quiet`
%% where failing is no news.
follow({lit, B}, In, _, N) ->
    Size = byte_size(B),
    case In of
        <<B:Size/binary, R/binary>> -> {R, N};
        _ -> {false, note(In, quote(B), N)}
    end;
follow({class, Neg, _, Text} = Class, In, _, N) ->
    case next(Class, In) of
        %% What goes on until something is not worth naming: that something is.
        false when Neg, N =/= quiet -> {false, farthest({byte_size(In), []}, N)};
        false -> {false, note(In, Text, N)};
        R -> {R, N}
    end;
follow(any, <<_, R/binary>>, _, N) -> {R, N};
follow(any, In, _, N) -> {false, note(In, "any character", N)};
follow(mark, In, _, N) -> {In, N};
follow({text, E}, In, Rules, N) -> follow(E, In, Rules, N);
follow({'not', E}, In, Rules, N) ->
    case follow(E, In, Rules, quiet) of {false, _} -> {In, N}; _ -> {false, N} end;
follow({'and', E}, In, Rules, N) ->
    case follow(E, In, Rules, N) of {false, N1} -> {false, N1}; {_, N1} -> {In, N1} end;
follow({opt, E}, In, Rules, N) ->
    case follow(E, In, Rules, N) of {false, N1} -> {In, N1}; Ok -> Ok end;
follow({star, E}, In, Rules, N) ->
    case follow(E, In, Rules, N) of {false, N1} -> {In, N1}; {R, N1} -> follow({star, E}, R, Rules, N1) end;
follow({plus, E}, In, Rules, N) ->
    case follow(E, In, Rules, N) of {false, N1} -> {false, N1}; {R, N1} -> follow({star, E}, R, Rules, N1) end;
follow({alt, []}, _, _, N) -> {false, N};
follow({alt, [E | Es]}, In, Rules, N) ->
    case follow(E, In, Rules, N) of {false, N1} -> follow({alt, Es}, In, Rules, N1); Ok -> Ok end;
follow({seq, [], _}, In, _, N) -> {In, N};
follow({seq, [{_, E} | Es], A}, In, Rules, N) ->
    case follow(E, In, Rules, N) of {false, N1} -> {false, N1}; {R, N1} -> follow({seq, Es, A}, R, Rules, N1) end;
follow({ref, Name, _}, In, Rules, N) ->
    #{Name := {Label, E}} = Rules,
    case is_quiet(Name) of
        true -> {R, _} = follow(E, In, Rules, quiet), {R, N};
        false when Label =:= none; N =:= quiet -> follow(E, In, Rules, N);
        false ->
            {R, {Left, _} = Inside} = follow(E, In, Rules, {byte_size(In), []}),
            {R, if
                %% It did not even begin: the name of the rule says more than its parts.
                R =:= false, Left =:= byte_size(In) -> note(In, Label, N);
                %% It ended. That it could go on is not interesting.
                R =/= false, Left >= byte_size(R) -> N;
                true -> farthest(Inside, N)
            end}
    end.

note(_, _, quiet) -> quiet;
note(In, What, N) -> farthest({byte_size(In), [What]}, N).

farthest({L, New}, {L, Old}) -> {L, New ++ Old};
farthest({L1, _} = New, {L2, _}) when L1 < L2 -> New;
farthest(_, Old) -> Old.

next({class, Neg, Items, _}, In) ->
    Char = case is_wide(Items) of
        true -> case In of <<C/utf8, R/binary>> -> {C, R}; _ -> false end;
        false -> case In of <<C, R/binary>> -> {C, R}; _ -> false end
    end,
    case Char of
        false -> false;
        {C1, R1} -> case lists:any(fun({A, B}) -> C1 >= A andalso C1 =< B end, Items) =/= Neg of true -> R1; false -> false end
    end.

unique([]) -> [];
unique([H | T]) -> [H | unique([X || X <- T, X =/= H])].

list([A]) -> A;
list([A, B]) -> [A, " or ", B];
list([A | T]) -> [A, ", " | list(T)].

%% The word, or the character, where the mistake is.
found(<<>>) -> "end of input";
found(Bin) ->
    Chars = chars(case Bin of <<Some:60/binary, _/binary>> -> Some; _ -> Bin end),
    case lists:takewhile(fun(C) -> C >= $a andalso C =< $z orelse C >= $A andalso C =< $Z orelse C >= $0 andalso C =< $9 orelse C =:= $_ end, Chars) of
        [] when hd(Chars) =:= $\n; hd(Chars) =:= $\r -> "end of line";
        [] -> quote([hd(Chars)]);
        Word -> quote(lists:sublist(Word, 30))
    end.

quote(T) -> io_lib:format("~tp", [case T of _ when is_binary(T) -> chars(T); _ -> T end]).

%% ===================================================================
%% The text of a grammar
%% ===================================================================
%% Rule: {Name, Line, Label | none, Expression}. Expressions: {lit, Bin}, {class, Negated, [{From, To}], Text},
%% any, mark, {text, E}, {'not', E}, {'and', E}, {opt, E}, {star, E}, {plus, E}, {ref, Name, Line}, {alt, Es}
%% and {seq, [{Variable | none, E}], Action | none}.

rules(S0, L0, Acc) ->
    case space(S0, L0) of
        {[], _} -> lists:reverse(Acc);
        {S1, L} ->
            {Name, S2} = name(S1, L, "the name of a rule"),
            {S3, L3} = space(S2, L),
            {Label, S4, L4} = case S3 of
                [$" | T] -> {Str, T1, _} = string(T, $", L3, []), {T2, L5} = space(T1, L3), {Str, T2, L5};
                _ -> {none, S3, L3}
            end,
            S5 = expect("<-", S4, L4),
            {E, S6, L6} = alternatives(S5, L4),
            rules(expect(";", S6, L6), L6, [{Name, L, Label, E} | Acc])
    end.

alternatives(S0, L0) ->
    {E, S1, L1} = sequence(S0, L0, []),
    case S1 of
        [$/ | S2] ->
            {More, S3, L3} = alternatives(S2, L1),
            {{alt, [E | case More of {alt, Es} -> Es; _ -> [More] end]}, S3, L3};
        _ -> {E, S1, L1}
    end.

sequence(S0, L0, Acc) ->
    case space(S0, L0) of
        {"=>" ++ S1, L} ->
            Acc =/= [] orelse throw({L, "there is nothing before =>"}),
            case re:run(S1, "^([ \t\r\n]*)([a-z][A-Za-z0-9_]*)/([0-9]+)(?=[ \t\r\n]*[;/)])", [{capture, all, list}, unicode]) of
                {match, [All, Space, Name, Count]} ->
                    L1 = L + newlines(Space),
                    {S2, L2} = space(lists:nthtail(length(All), S1), L1),
                    {applied(lists:reverse(Acc), list_to_atom(Name), list_to_integer(Count), L1), S2, L2};
                nomatch ->
                    {Action, S2, L2} = action(S1, L, []),
                    {{seq, lists:reverse(Acc), Action}, S2, L2}
            end;
        {[C | _] = S1, L} when C =/= $/, C =/= $;, C =/= $), C =/= $> ->
            {Var, S2} = variable(S1),
            {E, S3, L3} = prefix(S2, L),
            sequence(S3, L3, [{Var, E} | Acc]);
        {S1, L} ->
            case lists:reverse(Acc) of
                [] -> throw({L, ["expected an expression, found ", case S1 of [] -> "the end"; [C | _] -> [C] end]});
                [{none, E}] -> {E, S1, L};
                Items ->
                    [throw({L, [atom_to_list(V), " is not used: this alternative has no action"]}) || {V, _} <- Items, V =/= none],
                    {{seq, Items, none}, S1, L}
            end
    end.

%% => name/2: the function gets the parts that have a value, in their order.
applied(Items, Name, Count, L) ->
    Named = [case Var of none -> case has_value(E) of true -> {list_to_atom("Arg@" ++ integer_to_list(I)), E}; false -> {none, E} end; _ -> {Var, E} end
        || {I, {Var, E}} <- lists:enumerate(Items)],
    Args = [{var, L, V} || {V, _} <- Named, V =/= none],
    length(Args) =:= Count orelse throw({L, io_lib:format("~ts/~w: this alternative has ~w values", [Name, Count, length(Args)])}),
    {seq, Named, [{call, L, {atom, L, Name}, Args}]}.

%% Variable:expression
variable([C | _] = S) when C >= $A, C =< $Z ->
    case identifier(S) of
        {Name, [$: | T]} -> {list_to_atom(Name), T};
        _ -> {none, S}
    end;
variable(S) -> {none, S}.

prefix(S0, L0) ->
    case space(S0, L0) of
        {[$! | S], L} -> {E, S1, L1} = postfix(S, L), {{'not', E}, S1, L1};
        {[$& | S], L} -> {E, S1, L1} = postfix(S, L), {{'and', E}, S1, L1};
        {S, L} -> postfix(S, L)
    end.

postfix(S0, L0) ->
    {S1, L1} = space(S0, L0),
    {E, S2, L2} = primary(S1, L1),
    case S2 of
        [$* | S] -> {{star, E}, S, L2};
        [$+ | S] -> {{plus, E}, S, L2};
        [$? | S] -> {{opt, E}, S, L2};
        _ -> {E, S2, L2}
    end.

primary([$( | S], L) -> {E, S1, L1} = alternatives(S, L), {E, expect(")", S1, L1), L1};
primary([$< | S], L) -> {E, S1, L1} = alternatives(S, L), {{text, E}, expect(">", S1, L1), L1};
primary([Q | S], L) when Q =:= $"; Q =:= $' -> {Str, S1, L1} = string(S, Q, L, []), {{lit, text(Str)}, S1, L1};
primary([$. | S], L) -> {any, S, L};
primary([$@ | S], L) -> {mark, S, L};
primary([$[, $^ | S], L) -> {Items, S1} = class(S, L, []), {{class, true, Items, consumed([$[, $^ | S], S1)}, S1, L};
primary([$[ | S], L) -> {Items, S1} = class(S, L, []), {{class, false, Items, consumed([$[ | S], S1)}, S1, L};
primary(S, L) ->
    {Name, S1} = name(S, L, "an expression"),
    case space(S1, L) of
        {"<-" ++ _, _} -> throw({L, ["missing ; before the rule ", atom_to_list(Name)]});
        _ -> {{ref, Name, L}, S1, L}
    end.

consumed(S, Rest) -> lists:sublist(S, length(S) - length(Rest)).

class([], L, _) -> throw({L, "[ without ]"});
class([$\n | _], L, _) -> throw({L, "[ without ]"});
class([$] | S], L, Acc) -> Acc =/= [] orelse throw({L, "[] has no characters"}), {lists:reverse(Acc), S};
class(S, L, Acc) ->
    {A, S1} = char(S),
    case S1 of
        [$-, C | _] when C =/= $] ->
            {B, S2} = char(tl(S1)),
            A =< B orelse throw({L, ["the range ", [A], "-", [B], " is backwards"]}),
            class(S2, L, [{A, B} | Acc]);
        _ -> class(S1, L, [{A, A} | Acc])
    end.

string([], _, L, _) -> throw({L, "a string has no end"});
string([Q | S], Q, L, Acc) -> {lists:reverse(Acc), S, L};
string([$\n | _], _, L, _) -> throw({L, "a string has no end"});
string(S, Q, L, Acc) -> {C, S1} = char(S), string(S1, Q, L, [C | Acc]).

char("\\n" ++ S) -> {$\n, S};
char("\\r" ++ S) -> {$\r, S};
char("\\t" ++ S) -> {$\t, S};
char("\\0" ++ S) -> {0, S};
char([$\\, $x, A, B | S]) -> {list_to_integer([A, B], 16), S};
char([$\\, C | S]) -> {C, S};
char([C | S]) -> {C, S}.

%% Erlang expressions, up to the first ; / or ) where they are complete: a division needs parentheses.
action(S, L, Before) ->
    {Text, Rest} = lists:splitwith(fun(C) -> C =/= $; andalso C =/= $/ andalso C =/= $) end, S),
    Whole = Before ++ Text,
    Parsed = case Rest of
        "/=" ++ _ -> incomplete;
        _ -> case lists:suffix("$", Whole) of true -> incomplete; false -> read_expressions(Whole, L) end
    end,
    case {Parsed, Rest} of
        {{ok, Es}, [_ | _]} -> {Es, Rest, L + newlines(Whole)};
        {{error, At, Why}, _} -> throw({At, ["in the action: ", Why]});
        {_, [C | T]} -> action(T, L, Whole ++ [C]);
        _ -> throw({L, "the action that begins here has no end"})
    end.

%% {ok, Expressions} | incomplete | {error, Line, Message}
read_expressions(Text, L) ->
    case erl_scan:string(Text ++ "\n.", L) of
        {ok, Tokens, _} ->
            case erl_parse:parse_exprs(Tokens) of
                {ok, Es} -> {ok, Es};
                {error, {At, M, Why}} ->
                    Message = lists:flatten(M:format_error(Why)),
                    case lists:suffix("before: '.'", Message) of true -> incomplete; false -> {error, line(At), Message} end
            end;
        {error, _, _} -> incomplete
    end.

newlines(S) -> length([C || C <- S, C =:= $\n]).

space([$\n | S], L) -> space(S, L + 1);
space([C | S], L) when C =:= $\s; C =:= $\t; C =:= $\r -> space(S, L);
space([$% | S], L) -> space(lists:dropwhile(fun(C) -> C =/= $\n end, S), L);
space(S, L) -> {S, L}.

name([C | _] = S, _, _) when C >= $a, C =< $z; C =:= $_ -> {Name, S1} = identifier(S), {list_to_atom(Name), S1};
name([C | _] = S, L, _) when C >= $A, C =< $Z ->
    {Name, _} = identifier(S),
    throw({L, ["the name of a rule begins with a small letter: ", Name]});
name([], L, What) -> throw({L, ["expected ", What, ", found the end"]});
name([C | _], L, What) -> throw({L, ["expected ", What, ", found ", [C]]}).

identifier(S) ->
    lists:splitwith(fun(C) -> C >= $a andalso C =< $z orelse C >= $A andalso C =< $Z orelse C >= $0 andalso C =< $9 orelse C =:= $_ end, S).

expect(What, S, L) ->
    case lists:prefix(What, S) of
        true -> lists:nthtail(length(What), S);
        false -> throw({L, ["expected ", What, ", found ", case S of [] -> "the end"; [C | _] -> [C] end]})
    end.

%% ===================================================================
%% What can not work
%% ===================================================================

possible([]) -> throw({1, "the grammar has no rules"});
possible(Rules) ->
    Map = #{N => E || {N, _, _, E} <- Rules},
    [throw({L, ["the rule ", atom_to_list(N), " is there twice"]}) || {{N, L, _, _}, I} <- lists:zip(Rules, lists:seq(1, length(Rules))),
        lists:keymember(N, 1, lists:sublist(Rules, I - 1))],
    [throw({L, ["there is no rule ", atom_to_list(N)]}) || {_, _, _, E} <- Rules, {ref, N, L} <- parts(E), not is_map_key(N, Map)],
    Empty = empty_rules(Map, #{}),
    [throw({L, ["in ", atom_to_list(N), ", what repeats can match nothing, and would never end"]})
     || {N, L, _, E} <- Rules, {Op, X} <- parts(E), Op =:= star orelse Op =:= plus, is_empty(X, Empty)],
    First = #{N => first(E, Empty) || N := E <- Map},
    [left_recursion([N], L, First) || {N, L, _, _} <- Rules],
    ok.

parts(E) -> [E | case E of
    {seq, Items, _} -> [P || {_, X} <- Items, P <- parts(X)];
    {alt, Es} -> [P || X <- Es, P <- parts(X)];
    {Op, X} when Op =/= lit -> parts(X);
    _ -> []
end].

%% The rules that can match nothing.
empty_rules(Map, Known) ->
    case #{N => true || N := E <- Map, is_empty(E, Known)} of
        Known -> Known;
        More -> empty_rules(Map, More)
    end.

is_empty({lit, B}, _) -> B =:= <<>>;
is_empty({class, _, _, _}, _) -> false;
is_empty(any, _) -> false;
is_empty({ref, N, _}, Known) -> is_map_key(N, Known);
is_empty({seq, Items, _}, Known) -> lists:all(fun({_, E}) -> is_empty(E, Known) end, Items);
is_empty({alt, Es}, Known) -> lists:any(fun(E) -> is_empty(E, Known) end, Es);
is_empty({Op, E}, Known) when Op =:= text; Op =:= plus -> is_empty(E, Known);
is_empty(_, _) -> true.

%% The rules that an expression calls before consuming anything.
first({ref, N, _}, _) -> [N];
first({alt, Es}, Known) -> lists:flatmap(fun(E) -> first(E, Known) end, Es);
first({seq, [], _}, _) -> [];
first({seq, [{_, E} | T], A}, Known) ->
    first(E, Known) ++ case is_empty(E, Known) of true -> first({seq, T, A}, Known); false -> [] end;
first({Op, E}, Known) when Op =/= lit -> first(E, Known);
first(_, _) -> [].

left_recursion([N | _] = Path, L, First) ->
    [case lists:last(Path) of
        M -> throw({L, ["the rule ", atom_to_list(M), " calls itself before reading anything: ",
                        lists:join(" -> ", [atom_to_list(X) || X <- lists:reverse([M | Path])])]});
        _ -> lists:member(M, Path) orelse left_recursion([M | Path], L, First)
     end || M <- lists:usort(maps:get(N, First))].

%% ===================================================================
%% Generated code
%% ===================================================================
%% A function takes the rest of the text. When a value is wanted it gives {Value, Rest}, otherwise only Rest,
%% and false when it does not match. K makes the code that follows a match, once.

rules_of(Text, Line) ->
    Rules = rules(chars(to_binary(Text)), Line, []),
    possible(Rules),
    Rules.

generate(Rules, Line) ->
    put(kylix_grammar, {1, []}),
    try
        [begin rule(R, value), rule(R, skip) end || R <- Rules],
        {_, Functions} = get(kylix_grammar),
        Table = #{N => {Label, without_actions(E)} || {N, _, Label, E} <- Rules},
        [{First, _, _, _} | _] = Rules,
        entry(First, [N || {N, _, _, _} <- Rules], Table, Line) ++ used(Functions, [function(N, value) || {N, _, _, _} <- Rules])
    after
        erase(kylix_grammar)
    end.

exports() -> {attribute, 1, export, [{parse, 1}, {parse, 2}]}.

entry(First, Names, Table, L) ->
    V = fun(N) -> {var, L, N} end,
    Bin = call(L, unicode, characters_to_binary, [V('Text')]),
    [{function, L, parse, 1, [{clause, L, [V('Text')], [], [{call, L, {atom, L, parse}, [{atom, L, First}, V('Text')]}]}]},
     {function, L, parse, 2, [
        {clause, L, [V('Rule'), V('Text')], [[{call, L, {atom, L, is_list}, [V('Text')]}]], [{call, L, {atom, L, parse}, [V('Rule'), Bin]}]},
        {clause, L, [V('Rule'), V('Text')], [], [
            {'case', L, {'case', L, V('Rule'), [{clause, L, [{atom, L, N}], [], [{call, L, {atom, L, function(N, value)}, [V('Text')]}]} || N <- Names]}, [
                {clause, L, [{tuple, L, [V('Value'), {bin, L, []}]}], [], [{tuple, L, [{atom, L, ok}, V('Value')]}]},
                {clause, L, [V('_')], [], [{tuple, L, [{atom, L, error},
                    call(L, ?MODULE, explain, [erl_parse:abstract(Table, L), V('Rule'), V('Text')])]}]}]}]}]}].

%% Only the functions that something calls.
used(Functions, Start) ->
    Map = #{N => F || {function, _, N, _, _} = F <- Functions},
    Reach = fun Reach(N, Seen) when is_map_key(N, Seen); not is_map_key(N, Map) -> Seen;
                Reach(N, Seen) -> lists:foldl(Reach, Seen#{N => true}, called(maps:get(N, Map)))
            end,
    Seen = lists:foldl(Reach, #{}, Start),
    [F || {function, _, N, _, _} = F <- lists:reverse(Functions), is_map_key(N, Seen)].

called({call, _, {atom, _, N}, Args}) -> [N | called(Args)];
called(T) when is_tuple(T) -> called(tuple_to_list(T));
called([H | T]) -> called(H) ++ called(T);
called(_) -> [].

without_actions({seq, Items, _}) -> {seq, [{none, without_actions(E)} || {_, E} <- Items], none};
without_actions({alt, Es}) -> {alt, [without_actions(E) || E <- Es]};
without_actions({Op, E}) when Op =/= lit -> {Op, without_actions(E)};
without_actions(E) -> E.

rule({Name, L, _, E}, Mode) ->
    In = new(L),
    add({function, L, function(Name, Mode), 1, [{clause, L, [In], [], whole(E, Mode, In, L)}]}).

function(Name, value) -> list_to_atom(atom_to_list(Name) ++ "@");
function(Name, skip) -> list_to_atom(atom_to_list(Name) ++ "@skip").

new(L) -> {N, Fs} = get(kylix_grammar), put(kylix_grammar, {N + 1, Fs}), {var, L, list_to_atom("_@" ++ integer_to_list(N))}.
add(F) -> {N, Fs} = get(kylix_grammar), put(kylix_grammar, {N, [F | Fs]}), F.

%% A function of its own for an expression. Gives its name.
helper(E, Mode, L) ->
    In = {var, _, V} = new(L),
    Name = list_to_atom("part" ++ atom_to_list(V)),
    add({function, L, Name, 1, [{clause, L, [In], [], whole(E, Mode, In, L)}]}),
    Name.

%% The code for an expression that is all that remains to do.
whole({ref, N, _}, Mode, In, L) -> [{call, L, {atom, L, function(N, Mode)}, [In]}];
whole({alt, [E]}, Mode, In, L) -> whole(E, Mode, In, L);
whole({alt, [E | Es]}, Mode, In, L) ->
    Ok = new(L),
    [{'case', L, block(L, whole(own(E, Mode), Mode, In, L)), [
        {clause, L, [{atom, L, false}], [], whole({alt, Es}, Mode, In, L)},
        {clause, L, [Ok], [], [Ok]}]}];
whole({own, E}, Mode, In, L) -> [{call, L, {atom, L, helper(E, Mode, L)}, [In]}];
whole({star, E}, value, In, L) -> [{call, L, {atom, L, loop(E, value, L)}, [In, {nil, L}]}];
whole({star, E}, skip, In, L) -> [{call, L, {atom, L, loop(E, skip, L)}, [In]}];
whole({part, Name}, _, In, L) -> [{call, L, {atom, L, Name}, [In]}];
whole(E, value, In, L) -> code(E, value, In, L, fun(V, R) -> [{tuple, L, [V, R]}] end);
whole(E, skip, In, L) -> code(E, skip, In, L, fun(_, R) -> [R] end).

%% The variables of an action can not meet those of another.
own({seq, _, Action} = E, value) when Action =/= none -> {own, E};
own(E, _) -> E.

code({lit, <<>>}, _, In, L, K) -> K({bin, L, []}, In);
code({lit, B}, _, In, L, K) ->
    R = new(L),
    Bytes = [{bin_element, L, {integer, L, C}, default, default} || <<C>> <= B],
    match(In, {bin, L, Bytes ++ [rest(R)]}, [], K({bin, L, [{bin_element, L, {string, L, binary_to_list(B)}, default, default}]}, R), L);
code(any, _, In, L, K) -> one(false, [], In, L, K);
code({class, Neg, Items, _}, _, In, L, K) -> one(Neg, Items, In, L, K);
code(mark, _, In, L, K) -> K({call, L, {atom, L, byte_size}, [In]}, In);
code({text, E}, value, In, L, K) ->
    code(E, skip, In, L, fun(_, R) ->
        V = new(L),
        Size = {op, L, '-', {call, L, {atom, L, byte_size}, [In]}, {call, L, {atom, L, byte_size}, [R]}},
        [{match, L, V, {call, L, {atom, L, binary_part}, [In, {integer, L, 0}, Size]}} | K(V, R)]
    end);
code({text, E}, skip, In, L, K) -> code(E, skip, In, L, K);
code({'not', E}, _, In, L, K) ->
    [{'case', L, block(L, whole(E, skip, In, L)), [
        {clause, L, [{atom, L, false}], [], K({atom, L, undefined}, In)}, {clause, L, [{var, L, '_'}], [], [{atom, L, false}]}]}];
code({'and', E}, _, In, L, K) ->
    [{'case', L, block(L, whole(E, skip, In, L)), [
        {clause, L, [{atom, L, false}], [], [{atom, L, false}]}, {clause, L, [{var, L, '_'}], [], K({atom, L, undefined}, In)}]}];
code({opt, E}, Mode, In, L, K) ->
    {V, R, Ok} = {new(L), new(L), new(L)},
    {Pattern, None} = case Mode of value -> {{tuple, L, [V, R]}, {tuple, L, [{atom, L, undefined}, In]}}; skip -> {R, In} end,
    [{match, L, Pattern, {'case', L, block(L, whole(own(E, Mode), Mode, In, L)), [
        {clause, L, [{atom, L, false}], [], [None]}, {clause, L, [Ok], [], [Ok]}]}} | K(V, R)];
code({star, E}, value, In, L, K) ->
    {V, R} = {new(L), new(L)},
    [{match, L, {tuple, L, [V, R]}, hd(whole({star, E}, value, In, L))} | K(V, R)];
code({star, E}, skip, In, L, K) ->
    R = new(L),
    [{match, L, R, hd(whole({star, E}, skip, In, L))} | K(R, R)];
code({plus, E}, Mode, In, L, K) ->
    %% Written once if it is not short.
    E1 = case simple(E) of true -> E; false -> {part, helper(E, Mode, L)} end,
    code(E1, Mode, In, L, fun(V, R) ->
        {Vs, R1} = {new(L), new(L)},
        Loop = {atom, L, loop(E1, Mode, L)},
        case Mode of
            value -> [{match, L, {tuple, L, [Vs, R1]}, {call, L, Loop, [R, {cons, L, V, {nil, L}}]}} | K(Vs, R1)];
            skip -> [{match, L, R1, {call, L, Loop, [R]}} | K(Vs, R1)]
        end
    end);
code({seq, Items, none}, skip, In, L, K) -> skip_all(Items, In, L, K);
code({seq, Items, none}, value, In, L, K) -> collect(Items, In, L, [], K);
code({seq, Items, _}, skip, In, L, K) -> skip_all(Items, In, L, K);
code({seq, Items, Action}, value, In, L, K) -> bind(Items, Action, In, L, K);
code(E, Mode, In, L, K) ->
    {V, R} = {new(L), new(L)},
    Pattern = case Mode of value -> {tuple, L, [V, R]}; skip -> R end,
    [{'case', L, block(L, whole(E, Mode, In, L)), [{clause, L, [{atom, L, false}], [], [{atom, L, false}]}, {clause, L, [Pattern], [], K(V, R)}]}].

skip_all([], In, L, K) -> K({nil, L}, In);
skip_all([{_, E} | T], In, L, K) -> code(E, skip, In, L, fun(_, R) -> skip_all(T, R, L, K) end).

%% Without an action: the value of the only part that has one, or a list of them.
collect([], In, _, [V], K) -> K(V, In);
collect([], In, L, Vs, K) -> K(lists:foldl(fun(V, T) -> {cons, L, V, T} end, {nil, L}, Vs), In);
collect([{_, E} | T], In, L, Vs, K) ->
    case has_value(E) of
        true -> code(own(E, value), value, In, L, fun(V, R) -> collect(T, R, L, [V | Vs], K) end);
        false -> code(E, skip, In, L, fun(_, R) -> collect(T, R, L, Vs, K) end)
    end.

has_value({lit, _}) -> false;
has_value({'not', _}) -> false;
has_value({'and', _}) -> false;
has_value({ref, N, _}) -> not is_quiet(N);
has_value(_) -> true.

is_quiet(Name) -> hd(atom_to_list(Name)) =:= $_.

%% With an action: the parts that have a variable.
bind([], [Action], In, _, K) -> K(Action, In);
bind([], Actions, In, L, K) -> K({block, L, Actions}, In);
bind([{none, E} | T], Action, In, L, K) -> code(E, skip, In, L, fun(_, R) -> bind(T, Action, R, L, K) end);
bind([{Var, E} | T], Action, In, L, K) ->
    code(own(E, value), value, In, L, fun(V, R) -> [{match, L, {var, L, Var}, V} | bind(T, Action, R, L, K)] end).

simple({Kind, _}) -> Kind =:= lit orelse Kind =:= part;
simple({class, _, _, _}) -> true;
simple({ref, _, _}) -> true;
simple(E) -> E =:= any.

%% A function that repeats an expression.
loop(E, Mode, L) ->
    {In, Acc} = {new(L), new(L)},
    {var, _, V} = In,
    Name = {atom, L, F} = {atom, L, list_to_atom("loop" ++ atom_to_list(V))},
    Again = fun(X, R) -> [{call, L, Name, case Mode of value -> [R, {cons, L, X, Acc}]; skip -> [R] end}] end,
    End = case Mode of value -> [{tuple, L, [call(L, lists, reverse, [Acc]), In]}]; skip -> [In] end,
    Head = fun(P) -> case Mode of value -> [P, Acc]; skip -> [P] end end,
    Clauses = case E =/= {lit, <<>>} andalso (E =:= any orelse element(1, E) =:= class orelse element(1, E) =:= lit) of
        true ->
            %% One character, or a fixed text: match it in the head.
            [{'case', _, In, [{clause, _, [Pattern], Guard, Body}, _]}] = code(E, Mode, In, L, Again),
            [{clause, L, Head(Pattern), Guard, Body}, {clause, L, Head(In), [], End}];
        false ->
            {X, R} = {new(L), new(L)},
            Pattern = case Mode of value -> {tuple, L, [X, R]}; skip -> R end,
            [{clause, L, Head(In), [], [{'case', L, block(L, whole(own(E, Mode), Mode, In, L)), [
                {clause, L, [{atom, L, false}], [], End}, {clause, L, [Pattern], [], Again(X, R)}]}]}]
    end,
    add({function, L, F, length(Head(In)), Clauses}),
    F.

one(Neg, Items, In, L, K) ->
    {C, R} = {new(L), new(L)},
    Type = case is_wide(Items) of true -> [utf8]; false -> default end,
    match(In, {bin, L, [{bin_element, L, C, default, Type}, rest(R)]}, guard(Neg, Items, C, L), K(C, R), L).

is_wide(Items) -> lists:any(fun({_, B}) -> B > 127 end, Items).

guard(_, [], _, _) -> [];
guard(false, Items, C, L) -> [[T || T <- in_range(I, C, L)] || I <- Items];
guard(true, Items, C, L) -> [[outside(I, C, L) || I <- Items]].

in_range({A, A}, C, L) -> [{op, L, '=:=', C, {integer, L, A}}];
in_range({A, B}, C, L) -> [{op, L, '>=', C, {integer, L, A}}, {op, L, '=<', C, {integer, L, B}}].

outside({A, A}, C, L) -> {op, L, '=/=', C, {integer, L, A}};
outside({A, B}, C, L) -> {op, L, 'orelse', {op, L, '<', C, {integer, L, A}}, {op, L, '>', C, {integer, L, B}}}.

match(In, Pattern, Guard, Body, L) ->
    [{'case', L, In, [{clause, L, [Pattern], Guard, Body}, {clause, L, [{var, L, '_'}], [], [{atom, L, false}]}]}].

rest({var, L, _} = R) -> {bin_element, L, R, default, [binary]}.
call(L, M, F, Args) -> {call, L, {remote, L, {atom, L, M}, {atom, L, F}}, Args}.
block(_, [E]) -> E;
block(L, Es) -> {block, L, Es}.
