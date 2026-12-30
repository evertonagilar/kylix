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
-export_type([rule/0, expr/0, table/0, mark/0, error/0]).
-export([parse_transform/2, compile/2, load/2, check/1, try_it/3, format/2, error_at/3, explain/3, read_expressions/2, format_error/1]).

%% The label is what errors call it, instead of naming its parts.
-type rule() :: {Name :: atom(), Line :: pos_integer(), Label :: none | charlist(), expr()}.
-type expr() :: {lit, binary()} | {class, Negated :: boolean(), [range()], Text :: charlist()} | any | mark | {text | 'not' | 'and' | opt | star | plus, expr()}
    | {repeat, Min :: non_neg_integer(), Max :: non_neg_integer() | infinity, expr()}
    | {ref, atom(), Line :: non_neg_integer()} | {alt, [expr()]} | {seq, [{Variable :: none | atom(), expr()}], Action :: none | [code()]}
    | {own, expr()} | {part, atom()}.                 % only while the code is made
-type range() :: {From :: char(), To :: char()}.
%% The rules, as explain/3 needs them.
-type table() :: #{atom() => {none | charlist(), expr()}}.
%% The value of a @ in a grammar: how many bytes there are from there to the end of the text.
-type mark() :: non_neg_integer().
%% An error of a parser: expected and found are only in those of parse/2.
-type error() :: #{line := pos_integer(), column := pos_integer(), message := binary(), source := charlist(), expected => [binary()], found => binary()}.
%% An error of a grammar.
-type wrong() :: {Line :: pos_integer(), Message :: binary()}.
%% Forms and expressions, as erl_parse gives them. With the types of that module Dialyzer takes minutes here.
-type form() :: tuple().
-type code() :: tuple().
-type line() :: erl_anno:anno() | non_neg_integer().
%% What was expected at the farthest place, with the bytes left there. quiet: failing is no news.
-type noted() :: quiet | {non_neg_integer(), [iodata()]}.
%% Whether the value of an expression is wanted.
-type mode() :: value | skip.
%% Makes the code that follows a match, from the value and the rest of the text.
-type next() :: (Value: code, Rest: code) -> [code].

%% ===================================================================
%% Interface
%% ===================================================================

-spec parse_transform([form()], [compile:option()]) -> [form()] | {error, list(), list()}.
parse_transform(Forms, _Opts) ->
    case grammars(Forms, ~s"nofile") of
        [] -> Forms;
        Found ->
            Named = [G || {_, _, _, {N, _}} = G <- Found, is_atom(N)],
            Anon = [G || G <- Found, not (is_tuple(element(4, G)) andalso tuple_size(element(4, G)) === 2 andalso is_atom(element(1, element(4, G))))],
            case {Named, Anon} of
                {[_ | _], [{File, L, _, _} | _]} ->
                    {error, [{File, [{erl_anno:line(L), ?MODULE, "cannot mix anonymous grammar with named -grammar(Name, {...}) in the same module"}]}], []};
                {[], [{File, L, Name, Given}]} ->
                    transform_legacy(Forms, File, L, Name, Given);
                {[], [_, {File, L, _, _} | _]} ->
                    {error, [{File, [{erl_anno:line(L), ?MODULE, "a module can have only one anonymous grammar; use -grammar(name, {...}) for multiple grammars"}]}], []};
                {[_ | _], []} ->
                    transform_named(Forms, Named)
            end
    end.

-type gval() :: atom() | number() | bitstring() | [gval()] | tuple() | map().
-spec transform_legacy([form()], file:filename(), erl_anno:anno(), grammar | grammar_file, gval()) -> [form()] | {error, list(), list()}.
transform_legacy(Forms, File, L, Name, Given) ->
    UserFuns = user_functions(Forms),
    case [FA || FA <- [{parse, 1}, {parse, 2}], lists:member(FA, UserFuns)] of
        [{F, A} | _] ->
            {error, [{File, [{erl_anno:line(L), ?MODULE, io_lib:format("grammar conflicts with existing function ~ts/~w", [F, A])}]}], []};
        [] ->
            HasMatch = not lists:member({match, 1}, UserFuns) andalso not lists:member({match, 2}, UserFuns),
            try
                {From, Text, Line} = case Name of
                    grammar -> {File, Given, erl_anno:line(L) + 1};
                    grammar_file -> {filename:join(filename:dirname(File), Given), none, 1}
                end,
                {From, generate_legacy(rules_of(case Text of none -> read(From); _ -> Text end, Line), Line, HasMatch)}
            of
                {Place, Functions} ->
                    Made = [{attribute, 1, file, {Place, 1}} || Place !== File] ++ Functions,
                    {Before, [Module | After]} = lists:splitwith(F -> element(3, F) !== module, Forms),
                    {Own, Eof} = lists:splitwith(F -> element(1, F) !== eof, After),
                    Exp = HasMatch ? {attribute, 1, export, [{parse, 1}, {parse, 2}, {match, 1}, {match, 2}]} : exports(),
                    Before ++ [Module, Exp | [F || F <- Own, element(3, F) !== Name]] ++ Made ++ Eof
            catch
                throw:{At, Why} when Name === grammar -> {error, [{File, [{At, ?MODULE, Why}]}], []};
                throw:{unread, Why} -> {error, [{File, [{erl_anno:line(L), ?MODULE, Why}]}], []};
                throw:{At, Why} -> {error, [{filename:join(filename:dirname(File), Given), [{At, ?MODULE, Why}]}], []}
            end
    end.

-spec transform_named([form()], [{file:filename(), erl_anno:anno(), grammar | grammar_file, {atom(), gval()}}]) -> [form()] | {error, list(), list()}.
transform_named(Forms, Named) ->
    UserFuns = user_functions(Forms),
    [{FirstFile, FirstL, _, _} | _] = Named,
    case [FA || FA <- [{parse, 2}, {parse, 3}, {match, 2}, {match, 3}], lists:member(FA, UserFuns)] of
        [{F, A} | _] ->
            {error, [{FirstFile, [{erl_anno:line(FirstL), ?MODULE, io_lib:format("named grammar conflicts with existing function ~ts/~w", [F, A])}]}], []};
        [] ->
            case check_dup_grammars(Named, []) of
                {error, Err} -> {error, Err, []};
                ok ->
                    case compile_named_grammars(Named, []) of
                        {error, Err} -> {error, Err, []};
                        {ok, Compiled} ->
                            Dispatch = named_entries(Compiled, erl_anno:line(FirstL)),
                            AllFuns = Dispatch ++ lists:append([Funs || {_, _, _, _, Funs} <- Compiled]),
                            {Before, [Module | After]} = lists:splitwith(F -> element(3, F) !== module, Forms),
                            {Own, Eof} = lists:splitwith(F -> element(1, F) !== eof, After),
                            Exp = {attribute, 1, export, [{parse, 2}, {parse, 3}, {match, 2}, {match, 3}]},
                            Before ++ [Module, Exp | [F || F <- Own, not (element(1, F) === attribute andalso element(3, F) in [grammar, grammar_file])]] ++ AllFuns ++ Eof
                    end
            end
    end.

-spec user_functions([form()]) -> [{atom(), arity()}].
user_functions(Forms) -> [{N, A} || {function, _, N, A, _} <- Forms].

-spec check_dup_grammars([{file:filename(), erl_anno:anno(), grammar | grammar_file, {atom(), gval()}}], [atom()]) -> ok | {error, list()}.
check_dup_grammars([], _) -> ok;
check_dup_grammars([{File, L, _, {GName, _}} | T], Seen) ->
    case lists:member(GName, Seen) of
        true -> {error, [{File, [{erl_anno:line(L), ?MODULE, io_lib:format("grammar ~ts is declared more than once", [GName])}]}]};
        false -> check_dup_grammars(T, [GName | Seen])
    end.

-spec compile_named_grammars([{file:filename(), erl_anno:anno(), grammar | grammar_file, {atom(), gval()}}], list()) -> {ok, list()} | {error, list()}.
compile_named_grammars([], Acc) -> {ok, Acc.reverse()};
compile_named_grammars([{File, L, AttrName, {GName, Given}} | T], Acc) ->
    try
        {Text, Line} = case AttrName of
            grammar -> {Given, erl_anno:line(L)};
            grammar_file -> {read(filename:join(filename:dirname(File), Given)), 1}
        end,
        Rules = rules_of(Text, Line),
        {First, Names, Table, Funs} = generate_ns(GName, Rules),
        compile_named_grammars(T, [{GName, First, Names, Table, Funs} | Acc])
    catch
        throw:{At, Why} when AttrName === grammar -> {error, [{File, [{At, ?MODULE, Why}]}]};
        throw:{unread, Why} -> {error, [{File, [{erl_anno:line(L), ?MODULE, Why}]}]};
        throw:{At, Why} -> {error, [{filename:join(filename:dirname(File), Given), [{At, ?MODULE, Why}]}]}
    end.

%% With the file where each one is: it changes with -include and -file.
-spec grammars([form()], file:filename()) -> [{file:filename(), erl_anno:anno(), grammar | grammar_file, Given :: charlist() | binary()}].
grammars([{attribute, _, file, {File, _}} | T], _) -> grammars(T, File);
grammars([{attribute, L, Name, Given} | T], File) when Name in [grammar, grammar_file] -> [{File, L, Name, Given} | grammars(T, File)];
grammars([_ | T], File) -> grammars(T, File);
grammars([], _) -> [].

-spec read(file:filename()) -> binary().
read(File) ->
    case file:read_file(File) of
        {ok, B} -> B;
        {error, E} -> throw({unread, [File, ": ", file:format_error(E)]})
    end.

%% Whether a grammar is well written, without the functions that it calls
-spec check(unicode:chardata()) -> ok | {error, [wrong()]}.
check(Text) ->
    try generate(rules_of(Text, 1), 1) of _ -> ok catch throw:{Line, Why} -> {error, [{Line, text(Why)}]} end.

%% What a grammar reads from a text, without its actions. Rule: where it begins, or first.
-spec try_it(unicode:chardata(), first | atom(), unicode:chardata()) -> {ok, gval()} | {error, [wrong()] | error()}.
try_it(Grammar, Rule, Text) ->
    try
        Rules = [{N, L, Label, without_actions(E)} || {N, L, Label, E} <- rules_of(Grammar, 1)],
        Start = Rule === first ? element(1, hd(Rules)) : Rule,
        lists:keymember(Start, 1, Rules) orelse throw({1, ["there is no rule ", atom_to_list(Start)]}),
        {ok, M, Beam} = compile:forms([{attribute, 1, module, kylix_grammar_try}, exports() | generate(Rules, 1)], []),
        {module, M} = code:load_binary(M, ~s"", Beam),
        M:parse(Start, Text)
    catch throw:{Line, Why} -> {error, [{Line, text(Why)}]}
    end.

-spec compile(module(), unicode:chardata()) -> {ok, module(), Beam :: binary()} | {error, [wrong()]}.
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

-spec load(module(), unicode:chardata()) -> ok | {error, [wrong()]}.
load(Module, Text) ->
    case compile(Module, Text) of
        {ok, Module, Beam} ->
            code:purge(Module),
            {module, Module} = code:load_binary(Module, atom_to_list(Module), Beam),
            ok;
        Error -> Error
    end.

%% An error of a parser, for people: file, line, column, and the line with a mark under the place.
-spec format(file:filename() | charlist(), error()) -> binary().
format(File, #{line := Line, column := Column, message := Message, source := Source}) ->
    Under = string:slice(Source, 0, Column - 1).map(C -> (C === $\t ? $\t : $\s)),
    ~f"{{File}}:{{Line}}:{{Column}}: {{Message}}\n    {{Source}}\n    {{Under}}^\n".

%% The same kind of error, for what a program finds later. Mark is the value of a @ in the grammar.
-spec error_at(unicode:chardata(), mark(), unicode:chardata()) -> error().
error_at(Text, Mark, Message) ->
    Bin = to_binary(Text),
    At = byte_size(Bin) - Mark,
    <<Before:At/binary, Rest/binary>> = Bin,
    LineStart = case binary:matches(Before, "\n") of [] -> 0; Ms -> element(1, lists:last(Ms)) + 1 end,
    <<_:LineStart/binary, Own/binary>> = Before,
    [Tail | _] = binary:split(Rest, ["\n", "\r"]),
    #{line => 1 + length(binary:matches(Before, "\n")), column => 1 + length(chars(Own)),
      message => text(Message), source => chars(<<Own/binary, Tail/binary>>)}.

-spec format_error(unicode:chardata()) -> charlist().
format_error(Why) -> unicode:characters_to_list(Why).

-spec line(erl_anno:location()) -> erl_anno:line().
line({L, _}) -> L;
line(L) -> L.

-spec text(unicode:chardata()) -> binary().
text(T) -> unicode:characters_to_binary(T).

-spec to_binary(unicode:chardata()) -> binary().
to_binary(T) when is_binary(T) -> T;
to_binary(T) -> text(T).

%% The characters of a text, or its bytes if it is not UTF-8.
-spec chars(binary()) -> charlist().
chars(Bin) -> case unicode:characters_to_list(Bin) of L when is_list(L) -> L; _ -> binary_to_list(Bin) end.

%% ===================================================================
%% Where a text is wrong
%% ===================================================================
%% The generated functions only say that it is. Here the grammar runs again over the text, noting what was
%% expected at the farthest place reached: that is almost always where the mistake is.

-spec explain(table(), Start :: atom(), binary()) -> error().
explain(Rules, Start, Bin) ->
    {Result, Noted} = follow({ref, Start, 0}, Bin, Rules, {byte_size(Bin), []}),
    {Left, Expected} = case Result of
        false -> Noted;
        Rest -> note(Rest, "end of input", Noted)
    end,
    Rest1 = binary:part(Bin, byte_size(Bin), -Left),
    Names = Expected.reverse().unique(),
    Found = found(Rest1),
    Message = Names === [] ? ["unexpected ", Found] : ["expected ", list(Names), ", found ", Found],
    (error_at(Bin, Left, Message))#{expected => [text(N) || N <- Names], found => text(Found)}.

%% {Rest | false, {Bytes left at the farthest failure, What was expected there}}. The latter is `quiet`
%% where failing is no news.
-spec follow(expr(), binary(), table(), noted()) -> {false | binary(), noted()}.
follow({lit, B}, In, _, N) ->
    Size = byte_size(B),
    case In of
        <<B:Size/binary, R/binary>> -> {R, N};
        _ -> {false, note(In, quote(B), N)}
    end;
follow({class, Neg, _, Text} = Class, In, _, N) ->
    case next(Class, In) of
        %% What goes on until something is not worth naming: that something is.
        false when Neg, N !== quiet -> {false, farthest({byte_size(In), []}, N)};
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
follow({repeat, Min, Max, E}, In, Rules, N) ->
    follow_repeat(E, 0, Min, Max, In, Rules, N);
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
        false when Label === none; N === quiet -> follow(E, In, Rules, N);
        false ->
            {R, {Left, _} = Inside} = follow(E, In, Rules, {byte_size(In), []}),
            {R, if
                %% It did not even begin: the name of the rule says more than its parts.
                R === false, Left === byte_size(In) -> note(In, Label, N);
                %% It ended. That it could go on is not interesting.
                R !== false, Left >= byte_size(R) -> N;
                true -> farthest(Inside, N)
            end}
    end.

-spec follow_repeat(expr(), non_neg_integer(), non_neg_integer(), non_neg_integer() | infinity, binary(), table(), noted()) -> {false | binary(), noted()}.
follow_repeat(_, Count, _, Max, In, _, N) when Max !== infinity, Count === Max -> {In, N};
follow_repeat(E, Count, Min, Max, In, Rules, N) ->
    case follow(E, In, Rules, N) of
        {false, N1} when Count >= Min -> {In, N1};
        {false, N1} -> {false, N1};
        {R, N1} -> follow_repeat(E, Count + 1, Min, Max, R, Rules, N1)
    end.

-spec note(binary(), iodata(), noted()) -> noted().
note(_, _, quiet) -> quiet;
note(In, What, N) -> farthest({byte_size(In), [What]}, N).

-spec farthest({non_neg_integer(), [iodata()]}, noted()) -> noted().
farthest({L, New}, {L, Old}) -> {L, New ++ Old};
farthest({L1, _} = New, {L2, _}) when L1 < L2 -> New;
farthest(_, Old) -> Old.

-spec next({class, boolean(), [range()], charlist()}, binary()) -> false | binary().
next({class, Neg, Items, _}, In) ->
    Char = case is_wide(Items) of
        true -> case In of <<C/utf8, R/binary>> -> {C, R}; _ -> false end;
        false -> case In of <<C, R/binary>> -> {C, R}; _ -> false end
    end,
    case Char of
        false -> false;
        {C1, R1} -> Items.any(({A, B}) -> C1 in A..B) !== Neg ? R1 : false
    end.

-spec list([iodata(), ...]) -> iolist().
list([A]) -> A;
list([A, B]) -> [A, " or ", B];
list([A | T]) -> [A, ", " | list(T)].

%% The word, or the character, where the mistake is.
-spec found(binary()) -> iodata().
found(<<>>) -> "end of input";
found(Bin) ->
    Chars = chars(case Bin of <<Some:60/binary, _/binary>> -> Some; _ -> Bin end),
    case lists:takewhile(C -> is_word(C), Chars) of
        [] when hd(Chars) in [$\n, $\r] -> "end of line";
        [] -> quote([hd(Chars)]);
        Word -> quote(lists:sublist(Word, 30))
    end.

-spec quote(binary() | charlist()) -> iolist().
quote(T) -> io_lib:format("~tp", [is_binary(T) ? chars(T) : T]).

-spec is_word(char()) -> boolean().
is_word(C) -> C in $a..$z orelse C in $A..$Z orelse C in $0..$9 orelse C === $_.

%% ===================================================================
%% The text of a grammar
%% ===================================================================
%% The functions of this part take the text that remains and its line, and give what they read, and what
%% remains after it.

-spec rules(charlist(), pos_integer(), [rule()]) -> [rule()].
rules(S0, L0, Acc ?= []) ->
    case space(S0, L0) of
        {[], _} -> Acc.reverse();
        {S1, L} ->
            {Name, S2} = name(S1, L, "the name of a rule"),
            {S3, L3} = space(S2, L),
            {Label, S4, L4} = case S3 of
                [$" | T] -> {Str, T1, _} = string(T, $", L3), {T2, L5} = space(T1, L3), {Str, T2, L5};
                _ -> {none, S3, L3}
            end,
            S5 = expect("<-", S4, L4),
            {E, S6, L6} = alternatives(S5, L4),
            rules(expect(";", S6, L6), L6, [{Name, L, Label, E} | Acc])
    end.

-spec alternatives(charlist(), pos_integer()) -> {expr(), charlist(), pos_integer()}.
alternatives(S0, L0) ->
    {E, S1, L1} = sequence(S0, L0),
    case S1 of
        [$/ | S2] ->
            {More, S3, L3} = alternatives(S2, L1),
            {{alt, [E | case More of {alt, Es} -> Es; _ -> [More] end]}, S3, L3};
        _ -> {E, S1, L1}
    end.

-spec sequence(charlist(), pos_integer(), [{none | atom(), expr()}]) -> {expr(), charlist(), pos_integer()}.
sequence(S0, L0, Acc ?= []) ->
    case space(S0, L0) of
        {[$=, $> | S1], L} ->
            Acc !== [] orelse throw({L, "there is nothing before =>"}),
            case re:run(S1, "^([ \t\r\n]*)([a-z][A-Za-z0-9_]*)/([0-9]+)(?=[ \t\r\n]*[;/)])", [{capture, all, list}, unicode]) of
                {match, [All, Space, Name, Count]} ->
                    L1 = L + newlines(Space),
                    {S2, L2} = space(lists:nthtail(length(All), S1), L1),
                    {applied(Acc.reverse(), list_to_atom(Name), list_to_integer(Count), L1), S2, L2};
                nomatch ->
                    {Action, S2, L2} = action(S1, L),
                    {{seq, Acc.reverse(), Action}, S2, L2}
            end;
        {[C | _] = S1, L} when C not in [$/, $;, $), $>] ->
            {Var, S2} = variable(S1),
            {E, S3, L3} = prefix(S2, L),
            sequence(S3, L3, [{Var, E} | Acc]);
        {S1, L} ->
            case Acc.reverse() of
                [] -> throw({L, ["expected an expression, found ", case S1 of [] -> "the end"; [C | _] -> [C] end]});
                [{none, E}] -> {E, S1, L};
                Items ->
                    [throw({L, [atom_to_list(V), " is not used: this alternative has no action"]}) || {V, _} <- Items, V !== none],
                    {{seq, Items, none}, S1, L}
            end
    end.

%% => name/2: the function gets the parts that have a value, in their order.
-spec applied([{none | atom(), expr()}], Function :: atom(), arity(), pos_integer()) -> expr().
applied(Items, Name, Count, L) ->
    Named = [case Var of none -> has_value(E) ? {list_to_atom(unicode:characters_to_list(["Arg@", integer_to_list(I)])), E} : {none, E}; _ -> {Var, E} end
        || {I, {Var, E}} <- lists:enumerate(Items)],
    Args = [{var, L, V} || {V, _} <- Named, V !== none],
    length(Args) === Count orelse throw({L, io_lib:format("~ts/~w: this alternative has ~w values", [Name, Count, length(Args)])}),
    {seq, Named, [{call, L, {atom, L, Name}, Args}]}.

%% Variable:expression
-spec variable(charlist()) -> {none | atom(), charlist()}.
variable([C | _] = S) when C in $A..$Z ->
    case identifier(S) of
        {Name, [$: | T]} -> {list_to_atom(Name), T};
        _ -> {none, S}
    end;
variable(S) -> {none, S}.

-spec prefix(charlist(), pos_integer()) -> {expr(), charlist(), pos_integer()}.
prefix(S0, L0) ->
    case space(S0, L0) of
        {[$! | S], L} -> {E, S1, L1} = postfix(S, L), {{'not', E}, S1, L1};
        {[$& | S], L} -> {E, S1, L1} = postfix(S, L), {{'and', E}, S1, L1};
        {S, L} -> postfix(S, L)
    end.

-spec postfix(charlist(), pos_integer()) -> {expr(), charlist(), pos_integer()}.
postfix(S0, L0) ->
    {S1, L1} = space(S0, L0),
    {E, S2, L2} = primary(S1, L1),
    case S2 of
        [$* | S] -> {{star, E}, S, L2};
        [$+ | S] -> {{plus, E}, S, L2};
        [$? | S] -> {{opt, E}, S, L2};
        [${ | S] -> parse_repeat(E, S, L2);
        _ -> {E, S2, L2}
    end.

-define(MAX_REPEAT, 1000000).

-spec parse_repeat(expr(), charlist(), pos_integer()) -> {expr(), charlist(), pos_integer()}.
parse_repeat(E, S0, L) ->
    {MinStr, S1} = lists:splitwith(C -> C in $0..$9, S0),
    MinStr !== [] orelse throw({L, "repeat count must be a non-negative integer: A{n}, A{min,max}, or A{min,}"}),
    Min = list_to_integer(MinStr),
    Min =< ?MAX_REPEAT orelse throw({L, io_lib:format("repeat lower bound ~w exceeds maximum ~w", [Min, ?MAX_REPEAT])}),
    case S1 of
        [$} | Rest] ->
            {{repeat, Min, Min, E}, Rest, L};
        [$, | S2] ->
            case S2 of
                [$} | Rest] ->
                    {{repeat, Min, infinity, E}, Rest, L};
                _ ->
                    {MaxStr, S3} = lists:splitwith(C -> C in $0..$9, S2),
                    MaxStr !== [] orelse throw({L, "repeat upper bound must be a non-negative integer"}),
                    Max = list_to_integer(MaxStr),
                    Max >= Min orelse throw({L, io_lib:format("repeat upper bound ~w is less than lower bound ~w", [Max, Min])}),
                    Max =< ?MAX_REPEAT orelse throw({L, io_lib:format("repeat upper bound ~w exceeds maximum ~w", [Max, ?MAX_REPEAT])}),
                    case S3 of
                        [$} | Rest] -> {{repeat, Min, Max, E}, Rest, L};
                        _ -> throw({L, "expected } to close repeat quantifier"})
                    end
            end;
        _ -> throw({L, "expected , or } in repeat quantifier"})
    end.

-spec primary(charlist(), pos_integer()) -> {expr(), charlist(), pos_integer()}.
primary([$( | S], L) -> {E, S1, L1} = alternatives(S, L), {E, expect(")", S1, L1), L1};
primary([$< | S], L) -> {E, S1, L1} = alternatives(S, L), {{text, E}, expect(">", S1, L1), L1};
primary([Q | S], L) when Q in [$", $'] -> {Str, S1, L1} = string(S, Q, L), {{lit, text(Str)}, S1, L1};
primary([$. | S], L) -> {any, S, L};
primary([$@ | S], L) -> {mark, S, L};
primary([$[, $^ | S], L) -> {Items, S1} = class(S, L), {{class, true, Items, consumed([$[, $^ | S], S1)}, S1, L};
primary([$[ | S], L) -> {Items, S1} = class(S, L), {{class, false, Items, consumed([$[ | S], S1)}, S1, L};
primary(S, L) ->
    {Name, S1} = name(S, L, "an expression"),
    case space(S1, L) of
        {[$<, $- | _], _} -> throw({L, ["missing ; before the rule ", atom_to_list(Name)]});
        _ -> {{ref, Name, L}, S1, L}
    end.

-spec consumed(charlist(), charlist()) -> charlist().
consumed(S, Rest) -> lists:sublist(S, length(S) - length(Rest)).

-spec class(charlist(), pos_integer(), [range()]) -> {[range()], charlist()}.
class([], L, _Acc ?= []) -> throw({L, "[ without ]"});
class([$\n | _], L, _) -> throw({L, "[ without ]"});
class([$] | S], L, Acc) -> Acc !== [] orelse throw({L, "[] has no characters"}), {Acc.reverse(), S};
class(S, L, Acc) ->
    {A, S1} = char(S),
    case S1 of
        [$-, C | _] when C !== $] ->
            {B, S2} = char(tl(S1)),
            A =< B orelse throw({L, ["the range ", [A], "-", [B], " is backwards"]}),
            class(S2, L, [{A, B} | Acc]);
        _ -> class(S1, L, [{A, A} | Acc])
    end.

-spec string(charlist(), Quote :: char(), pos_integer(), charlist()) -> {charlist(), charlist(), pos_integer()}.
string([Q | S], Q, L, Acc ?= []) -> {Acc.reverse(), S, L};
string([], _, L, _) -> throw({L, "a string has no end"});
string([$\n | _], _, L, _) -> throw({L, "a string has no end"});
string(S, Q, L, Acc) -> {C, S1} = char(S), string(S1, Q, L, [C | Acc]).

-spec char(charlist()) -> {char(), charlist()}.
char([$\\, $n | S]) -> {$\n, S};
char([$\\, $r | S]) -> {$\r, S};
char([$\\, $t | S]) -> {$\t, S};
char([$\\, $0 | S]) -> {0, S};
char([$\\, $x, A, B | S]) -> {list_to_integer([A, B], 16), S};
char([$\\, C | S]) -> {C, S};
char([C | S]) -> {C, S}.

%% Erlang expressions, up to the first ; / or ) where they are complete: a division needs parentheses.
-spec action(charlist(), pos_integer(), charlist()) -> {[code()], charlist(), pos_integer()}.
action(S, L, Before ?= []) ->
    {Text, Rest} = lists:splitwith(C -> C not in [$;, $/, $)], S),
    Whole = Before ++ Text,
    Parsed = case Rest of
        [$/, $= | _] -> incomplete;
        _ -> lists:suffix([$$], Whole) ? incomplete : read_expressions(Whole, L)
    end,
    case {Parsed, Rest} of
        {{ok, Es}, [_ | _]} -> {Es, Rest, L + newlines(Whole)};
        {{error, At, Why}, _} -> throw({At, ["in the action: ", Why]});
        {_, [C | T]} -> action(T, L, Whole ++ [C]);
        _ -> throw({L, "the action that begins here has no end"})
    end.

%% {ok, Expressions} | incomplete | {error, Line, Message}
-spec read_expressions(charlist(), pos_integer()) -> {ok, [code()]} | incomplete | {error, erl_anno:line(), charlist()}.
read_expressions(Text, L) ->
    case erl_scan:string(unicode:characters_to_list([Text, "\n."]), L) of
        {ok, Tokens, _} ->
            case erl_parse:parse_exprs(Tokens) of
                {ok, Es} -> {ok, Es};
                {error, {At, M, Why}} ->
                    Message = unicode:characters_to_list(M:format_error(Why)),
                    lists:suffix(binary_to_list("before: '.'"), Message) ? incomplete : {error, line(At), Message}
            end;
        {error, _, _} -> incomplete
    end.

-spec newlines(charlist()) -> non_neg_integer().
newlines(S) -> length([C || C <- S, C === $\n]).

-spec space(charlist(), pos_integer()) -> {charlist(), pos_integer()}.
space([$\n | S], L) -> space(S, L + 1);
space([C | S], L) when C in [$\s, $\t, $\r] -> space(S, L);
space([$% | S], L) -> space(lists:dropwhile(C -> C !== $\n, S), L);
space(S, L) -> {S, L}.

-spec name(charlist(), pos_integer(), What :: charlist()) -> {atom(), charlist()}.
name([C | _] = S, _, _) when C in $a..$z; C === $_ -> {Name, S1} = identifier(S), {list_to_atom(Name), S1};
name([C | _] = S, L, _) when C in $A..$Z ->
    {Name, _} = identifier(S),
    throw({L, ["the name of a rule begins with a small letter: ", Name]});
name([], L, What) -> throw({L, ["expected ", What, ", found the end"]});
name([C | _], L, What) -> throw({L, ["expected ", What, ", found ", [C]]}).

-spec identifier(charlist()) -> {charlist(), charlist()}.
identifier(S) ->
    lists:splitwith(C -> is_word(C), S).

-spec expect(charlist(), charlist(), pos_integer()) -> charlist().
expect(What, S, L) ->
    W = unicode:characters_to_list(What),
    lists:prefix(W, S) orelse throw({L, ["expected ", What, ", found ", S === [] ? "the end" : [hd(S)]]}),
    lists:nthtail(length(W), S).

%% ===================================================================
%% What can not work
%% ===================================================================

-spec possible([rule()]) -> ok.
possible([]) -> throw({1, "the grammar has no rules"});
possible(Rules) ->
    Map = #{N => E || {N, _, _, E} <- Rules},
    Rules.enumerate().foreach(({I, {N, L, _, _}}) ->
        lists:keymember(N, 1, Rules.take(I - 1)) andalso throw({L, ["the rule ", atom_to_list(N), " is there twice"]})),
    [throw({L, ["there is no rule ", atom_to_list(N)]}) || {_, _, _, E} <- Rules, {ref, N, L} <- parts(E), not is_map_key(N, Map)],
    Empty = empty_rules(Map, #{}),
    [throw({L, ["in ", atom_to_list(N), ", what repeats can match nothing, and would never end"]})
     || {N, L, _, E} <- Rules, {Op, X} <- parts(E), Op in [star, plus], is_empty(X, Empty)],
    [throw({L, ["in ", atom_to_list(N), ", bounded repetition of nullable expression with upper bound > 0 is not allowed"]})
     || {N, L, _, E} <- Rules, {repeat, _, Max, X} <- parts(E), Max === infinity orelse Max > 0, is_empty(X, Empty)],
    First = #{N => first(E, Empty) || N := E <- Map},
    [left_recursion([N], L, First) || {N, L, _, _} <- Rules],
    ok.

-spec parts(expr()) -> [expr()].
parts(E) -> [E | case E of
    {seq, Items, _} -> [P || {_, X} <- Items, P <- parts(X)];
    {alt, Es} -> [P || X <- Es, P <- parts(X)];
    {repeat, _, _, X} -> parts(X);
    {Op, X} when Op !== lit -> parts(X);
    _ -> []
end].

%% The rules that can match nothing.
-spec empty_rules(#{atom() => expr()}, #{atom() => true}) -> #{atom() => true}.
empty_rules(Map, Known) ->
    case #{N => true || N := E <- Map, is_empty(E, Known)} of
        Known -> Known;
        More -> empty_rules(Map, More)
    end.

-spec is_empty(expr(), #{atom() => true}) -> boolean().
is_empty({lit, B}, _) -> B === <<>>;
is_empty({class, _, _, _}, _) -> false;
is_empty(any, _) -> false;
is_empty({ref, N, _}, Known) -> is_map_key(N, Known);
is_empty({seq, Items, _}, Known) -> Items.all(({_, E}) -> is_empty(E, Known));
is_empty({alt, Es}, Known) -> Es.any(E -> is_empty(E, Known));
is_empty({Op, E}, Known) when Op in [text, plus] -> is_empty(E, Known);
is_empty({repeat, 0, _, _}, _) -> true;
is_empty({repeat, _, _, E}, Known) -> is_empty(E, Known);
is_empty(_, _) -> true.

%% The rules that an expression calls before consuming anything.
-spec first(expr(), #{atom() => true}) -> [atom()].
first({ref, N, _}, _) -> [N];
first({alt, Es}, Known) -> Es.flatmap(E -> first(E, Known));
first({seq, [], _}, _) -> [];
first({seq, [{_, E} | T], A}, Known) ->
    first(E, Known) ++ (is_empty(E, Known) ? first({seq, T, A}, Known) : []);
first({repeat, _, 0, _}, _) -> [];
first({repeat, _, _, E}, Known) -> first(E, Known);
first({Op, E}, Known) when Op !== lit -> first(E, Known);
first(_, _) -> [].

-spec left_recursion([atom(), ...], pos_integer(), #{atom() => [atom()]}) -> [atom()] | ok.
left_recursion([N | _] = Path, L, First) ->
    [case lists:last(Path) of
        M -> throw({L, ["the rule ", atom_to_list(M), " calls itself before reading anything: ",
                        lists:join(" -> ", [atom_to_list(X) || X <- lists:reverse([M | Path])])]});
        _ -> M in Path orelse left_recursion([M | Path], L, First)
     end || M <- lists:usort(maps:get(N, First))].

%% ===================================================================
%% Generated code
%% ===================================================================
%% A function takes the rest of the text. When a value is wanted it gives {Value, Rest}, otherwise only Rest,
%% and false when it does not match. K makes the code that follows a match, once.

-spec rules_of(unicode:chardata(), pos_integer()) -> [rule()].
rules_of(Text, Line) ->
    Rules = rules(chars(to_binary(Text)), Line),
    possible(Rules),
    Rules.

-spec generate([rule()], pos_integer()) -> [form()].
generate(Rules, Line) ->
    generate_legacy(Rules, Line, false).

-spec generate_legacy([rule()], pos_integer(), boolean()) -> [form()].
generate_legacy(Rules, Line, HasMatch) ->
    put(kylix_grammar_ns, none),
    put(kylix_grammar, {1, [], #{N => E || {N, _, _, E} <- Rules}}),
    put(kylix_grammar_sure, sure(Rules, #{})),
    try
        [begin rule(R, value), rule(R, skip) end || R <- Rules],
        {_, Functions, _} = get(kylix_grammar),
        Table = #{N => {Label, without_actions(E)} || {N, _, Label, E} <- Rules},
        [{First, _, _, _} | _] = Rules,
        Names = [N || {N, _, _, _} <- Rules],
        Roots = [function(N, value) || N <- Names] ++ [function(N, skip) || HasMatch, N <- Names],
        entry(First, Names, Table, Line)
            ++ (HasMatch ? legacy_match_entry(First, Names, Line) : [])
            ++ used(Functions, Roots)
    after
        erase(kylix_grammar), erase(kylix_grammar_sure), erase(kylix_grammar_ns)
    end.

-spec generate_ns(atom(), [rule()]) -> {atom(), [atom()], table(), [form()]}.
generate_ns(GName, Rules) ->
    put(kylix_grammar_ns, GName),
    put(kylix_grammar, {1, [], #{N => E || {N, _, _, E} <- Rules}}),
    put(kylix_grammar_sure, sure(Rules, #{})),
    try
        [begin rule(R, value), rule(R, skip) end || R <- Rules],
        {_, Functions, _} = get(kylix_grammar),
        Table = #{N => {Label, without_actions(E)} || {N, _, Label, E} <- Rules},
        [{First, _, _, _} | _] = Rules,
        Names = [N || {N, _, _, _} <- Rules],
        Roots = [function(N, value) || N <- Names] ++ [function(N, skip) || N <- Names],
        {First, Names, Table, used(Functions, Roots)}
    after
        erase(kylix_grammar), erase(kylix_grammar_sure), erase(kylix_grammar_ns)
    end.

-spec ns_prefix() -> charlist().
ns_prefix() ->
    case get(kylix_grammar_ns) of
        none -> [];
        undefined -> [];
        GName -> atom_to_list(GName) ++ [$@]
    end.

-spec ns_function(atom(), atom(), mode()) -> atom().
ns_function(GName, RuleName, Mode) ->
    list_to_atom(unicode:characters_to_list([atom_to_list(GName), "@", atom_to_list(RuleName), Mode === value ? "@" : "@skip"])).

-spec legacy_match_entry(atom(), [atom()], pos_integer()) -> [form()].
legacy_match_entry(First, Names, L) ->
    V = fun(N) -> {var, L, N} end,
    Bin = call(L, unicode, characters_to_binary, [V('Text')]),
    [{function, L, match, 1, [{clause, L, [V('Text')], [], [{call, L, {atom, L, match}, [{atom, L, First}, V('Text')]}]}]},
     {function, L, match, 2, [
        {clause, L, [V('Rule'), V('Text')], [[{call, L, {atom, L, is_list}, [V('Text')]}]], [{call, L, {atom, L, match}, [V('Rule'), Bin]}]},
        {clause, L, [V('Rule'), V('Text')], [[{call, L, {atom, L, is_binary}, [V('Text')]}]], [
            {'case', L, {'case', L, V('Rule'),
                [{clause, L, [{atom, L, N}], [], [{call, L, {atom, L, function(N, skip)}, [V('Text')]}]} || N <- Names]
                ++ [{clause, L, [V('Other')], [], [call(L, erlang, error, [{tuple, L, [{atom, L, unknown_rule}, V('Other')]}])]}]}, [
                {clause, L, [{bin, L, []}], [], [{atom, L, true}]},
                {clause, L, [V('_')], [], [{atom, L, false}]}]}]},
        {clause, L, [V('_'), V('_')], [], [call(L, erlang, error, [{atom, L, badarg}])]}]}].

%% Public API for named grammars: parse/2, parse/3, match/2, match/3 (#170).
-spec named_entries([{atom(), atom(), [atom()], table(), [form()]}], pos_integer()) -> [form()].
named_entries(Compiled, L) ->
    V = fun(N) -> {var, L, N} end,
    Bin = call(L, unicode, characters_to_binary, [V('Text')]),
    Parse2Clauses = [{clause, L, [{atom, L, GName}, V('Text')], [], [{call, L, {atom, L, parse}, [{atom, L, GName}, {atom, L, First}, V('Text')]}]}
                     || {GName, First, _, _, _} <- Compiled]
        ++ [{clause, L, [V('G'), V('_')], [], [call(L, erlang, error, [{tuple, L, [{atom, L, unknown_grammar}, V('G')]}])]}],
    Match2Clauses = [{clause, L, [{atom, L, GName}, V('Text')], [], [{call, L, {atom, L, match}, [{atom, L, GName}, {atom, L, First}, V('Text')]}]}
                     || {GName, First, _, _, _} <- Compiled]
        ++ [{clause, L, [V('G'), V('_')], [], [call(L, erlang, error, [{tuple, L, [{atom, L, unknown_grammar}, V('G')]}])]}],
    Parse3ListClause = {clause, L, [V('G'), V('Rule'), V('Text')], [[{call, L, {atom, L, is_list}, [V('Text')]}]],
                        [{call, L, {atom, L, parse}, [V('G'), V('Rule'), Bin]}]},
    Parse3Clauses = [Parse3ListClause]
        ++ [{clause, L, [{atom, L, GName}, V('Rule'), V('Text')], [[{call, L, {atom, L, is_binary}, [V('Text')]}]], [
            {'case', L, {'case', L, V('Rule'),
                [{clause, L, [{atom, L, N}], [], [{call, L, {atom, L, ns_function(GName, N, value)}, [V('Text')]}]} || N <- Names]
                ++ [{clause, L, [V('BadR')], [], [call(L, erlang, error, [{tuple, L, [{atom, L, unknown_rule}, {atom, L, GName}, V('BadR')]}])]}]}, [
                {clause, L, [{tuple, L, [V('Value'), {bin, L, []}]}], [], [{tuple, L, [{atom, L, ok}, V('Value')]}]},
                {clause, L, [V('_')], [], [{tuple, L, [{atom, L, error},
                    call(L, ?MODULE, explain, [erl_parse:abstract(Table, L), V('Rule'), V('Text')])]}]}]}]}
            || {GName, _, Names, Table, _} <- Compiled]
        ++ [{clause, L, [V('G'), V('_'), V('Text')], [[{call, L, {atom, L, is_binary}, [V('Text')]}]],
             [call(L, erlang, error, [{tuple, L, [{atom, L, unknown_grammar}, V('G')]}])]},
            {clause, L, [V('_'), V('_'), V('_')], [], [call(L, erlang, error, [{atom, L, badarg}])]}],
    Match3ListClause = {clause, L, [V('G'), V('Rule'), V('Text')], [[{call, L, {atom, L, is_list}, [V('Text')]}]],
                        [{call, L, {atom, L, match}, [V('G'), V('Rule'), Bin]}]},
    Match3Clauses = [Match3ListClause]
        ++ [{clause, L, [{atom, L, GName}, V('Rule'), V('Text')], [[{call, L, {atom, L, is_binary}, [V('Text')]}]], [
            {'case', L, {'case', L, V('Rule'),
                [{clause, L, [{atom, L, N}], [], [{call, L, {atom, L, ns_function(GName, N, skip)}, [V('Text')]}]} || N <- Names]
                ++ [{clause, L, [V('BadR')], [], [call(L, erlang, error, [{tuple, L, [{atom, L, unknown_rule}, {atom, L, GName}, V('BadR')]}])]}]}, [
                {clause, L, [{bin, L, []}], [], [{atom, L, true}]},
                {clause, L, [V('_')], [], [{atom, L, false}]}]}]}
            || {GName, _, Names, _, _} <- Compiled]
        ++ [{clause, L, [V('G'), V('_'), V('Text')], [[{call, L, {atom, L, is_binary}, [V('Text')]}]],
             [call(L, erlang, error, [{tuple, L, [{atom, L, unknown_grammar}, V('G')]}])]},
            {clause, L, [V('_'), V('_'), V('_')], [], [call(L, erlang, error, [{atom, L, badarg}])]}],
    [{function, L, parse, 2, Parse2Clauses},
     {function, L, parse, 3, Parse3Clauses},
     {function, L, match, 2, Match2Clauses},
     {function, L, match, 3, Match3Clauses}].

-spec exports() -> form().
exports() -> {attribute, 1, export, [{parse, 1}, {parse, 2}]}.

-spec entry(atom(), [atom()], table(), pos_integer()) -> [form()].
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
-spec used([form()], [atom()]) -> [form()].
used(Functions, Start) ->
    Map = #{N => F || {function, _, N, _, _} = F <- Functions},
    Reach = fun Reach(N, Seen) when is_map_key(N, Seen); not is_map_key(N, Map) -> Seen;
                Reach(N, Seen) -> lists:foldl(Reach, Seen#{N => true}, called(maps:get(N, Map)))
            end,
    Seen = Start.fold(#{}, Reach),
    [F || {function, _, N, _, _} = F <- Functions.reverse(), is_map_key(N, Seen)].

-spec called(gval()) -> [atom()].
called({call, _, {atom, _, N}, Args}) -> [N | called(Args)];
called(T) when is_tuple(T) -> called(tuple_to_list(T));
called([H | T]) -> called(H) ++ called(T);
called(_) -> [].

-spec without_actions(expr()) -> expr().
without_actions({seq, Items, _}) -> {seq, [{none, without_actions(E)} || {_, E} <- Items], none};
without_actions({alt, Es}) -> {alt, [without_actions(E) || E <- Es]};
without_actions({repeat, Min, Max, E}) -> {repeat, Min, Max, without_actions(E)};
without_actions({Op, E}) when Op !== lit -> {Op, without_actions(E)};
without_actions(E) -> E.

-spec rule(rule(), mode()) -> gval().
rule({Name, L, _, E}, Mode) ->
    In = new(L),
    add({function, L, function(Name, Mode), 1, [{clause, L, [In], [], whole(E, Mode, In, L)}]}).

-spec function(atom(), mode()) -> atom().
function(Name, Mode) -> list_to_atom(unicode:characters_to_list([ns_prefix(), atom_to_list(Name), Mode === value ? "@" : "@skip"])).

-spec new(line()) -> code().
new(L) -> {N, Fs, Rules} = get(kylix_grammar), put(kylix_grammar, {N + 1, Fs, Rules}), {var, L, list_to_atom(unicode:characters_to_list(["_@", integer_to_list(N)]))}.

-spec add(form()) -> form().
add(F) -> {N, Fs, Rules} = get(kylix_grammar), put(kylix_grammar, {N, [F | Fs], Rules}), F.

%% A function of its own for an expression. Gives its name.
-spec helper(expr(), mode(), line()) -> atom().
helper(E, Mode, L) ->
    In = {var, _, V} = new(L),
    Name = list_to_atom(unicode:characters_to_list([ns_prefix(), "part", atom_to_list(V)])),
    add({function, L, Name, 1, [{clause, L, [In], [], whole(E, Mode, In, L)}]}),
    Name.

%% The code for an expression that is all that remains to do.
-spec whole(expr(), mode(), code(), line()) -> [code()].
whole({ref, N, _}, Mode, In, L) -> [{call, L, {atom, L, function(N, Mode)}, [In]}];
whole({alt, [E]}, Mode, In, L) -> whole(E, Mode, In, L);
whole({alt, [E | Es] = All}, Mode, In, L) ->
    %% Those that begin with a byte that is known. With three bytes or more, only the ones with the byte that is there are tried.
    {Known, Rest} = lists:splitwith(X -> first_byte(X) !== none, All),
    Bytes = [first_byte(X) || X <- Known].unique(),
    length(Bytes) > 2 ? by_byte(Bytes, Known, Rest, Mode, In, L) : in_order(E, Es, Mode, In, L);
whole({own, E}, Mode, In, L) -> [{call, L, {atom, L, helper(E, Mode, L)}, [In]}];
whole({star, E}, value, In, L) -> [{call, L, {atom, L, loop(E, value, L)}, [In, {nil, L}]}];
whole({star, E}, skip, In, L) -> [{call, L, {atom, L, loop(E, skip, L)}, [In]}];
whole({repeat, 0, 0, _}, value, In, L) -> [{tuple, L, [{nil, L}, In]}];
whole({repeat, 0, 0, _}, skip, In, _) -> [In];
whole({repeat, Min, Max, E}, value, In, L) -> [{call, L, {atom, L, rep_loop(E, Min, Max, value, L)}, [In, {integer, L, 0}, {nil, L}]}];
whole({repeat, Min, Max, E}, skip, In, L) -> [{call, L, {atom, L, rep_loop(E, Min, Max, skip, L)}, [In, {integer, L, 0}]}];
whole({part, Name}, _, In, L) -> [{call, L, {atom, L, Name}, [In]}];
whole(E, value, In, L) -> code(E, value, In, L, (V, R) -> [{tuple, L, [V, R]}]);
whole(E, skip, In, L) -> code(E, skip, In, L, (_, R) -> [R]).

-spec in_order(expr(), [expr()], mode(), code(), line()) -> [code()].
in_order(E, Es, Mode, In, L) ->
    case can_fail(E) of
        false -> whole(own(E, Mode), Mode, In, L);
        true ->
            Ok = new(L),
            [{'case', L, block(L, whole(own(E, Mode), Mode, In, L)), [
                {clause, L, [{atom, L, false}], [], whole({alt, Es}, Mode, In, L)},
                {clause, L, [Ok], [], [Ok]}]}]
    end.

-spec by_byte([byte()], [expr()], [expr()], mode(), code(), line()) -> [code()].
by_byte(Bytes, Known, Rest, Mode, In, L) ->
    Last = Rest === [] ? [] : [{part, helper({alt, Rest}, Mode, L)}],
    Clauses = [{clause, L, [{bin, L, [{bin_element, L, {integer, L, C}, default, default}, rest({var, L, '_'})]}], [],
        whole({alt, [own(E, Mode) || E <- Known, first_byte(E) === C] ++ Last}, Mode, In, L)} || C <- Bytes],
    None = case Last of [] -> [{atom, L, false}]; [E] -> whole(E, Mode, In, L) end,
    [{'case', L, In, Clauses ++ [{clause, L, [{var, L, '_'}], [], None}]}].

-spec first_byte(expr()) -> byte() | none.
first_byte({lit, <<C, _/binary>>}) -> C;
first_byte({seq, [{_, E} | _], _}) -> first_byte(E);
first_byte({alt, [E | Es]}) -> C = first_byte(E), Es.all(X -> first_byte(X) === C) ? C : none;
first_byte({ref, N, _}) -> {_, _, Rules} = get(kylix_grammar), first_byte(Rules[N]);
first_byte({Op, E}) when Op === text; Op === plus -> first_byte(E);
first_byte({repeat, Min, _, E}) when Min > 0 -> first_byte(E);
first_byte(_) -> none.

%% The variables of an action can not meet those of another.
-spec own(expr(), mode()) -> expr().
own({seq, _, Action} = E, value) when Action !== none -> {own, E};
own(E, _) -> E.

-spec code(expr(), mode(), code(), line(), next()) -> [code()].
code({lit, <<>>}, _, In, L, K) -> K({bin, L, []}, In);
code({lit, B}, _, In, L, K) ->
    R = new(L),
    Text = {bin_element, L, {string, L, binary_to_list(B)}, default, default},
    match(In, {bin, L, [Text, rest(R)]}, [], K({bin, L, [Text]}, R), L);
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
    case can_fail(E) of
        false -> code(own(E, Mode), Mode, In, L, K);
        true ->
            {V, R, Ok} = {new(L), new(L), new(L)},
            {Pattern, None} = case Mode of value -> {{tuple, L, [V, R]}, {tuple, L, [{atom, L, undefined}, In]}}; skip -> {R, In} end,
            [{match, L, Pattern, {'case', L, block(L, whole(own(E, Mode), Mode, In, L)), [
                {clause, L, [{atom, L, false}], [], [None]}, {clause, L, [Ok], [], [Ok]}]}} | K(V, R)]
    end;
code({star, E}, value, In, L, K) ->
    {V, R} = {new(L), new(L)},
    [{match, L, {tuple, L, [V, R]}, hd(whole({star, E}, value, In, L))} | K(V, R)];
code({star, E}, skip, In, L, K) ->
    R = new(L),
    [{match, L, R, hd(whole({star, E}, skip, In, L))} | K(R, R)];
code({repeat, 0, 0, _}, value, In, L, K) -> K({nil, L}, In);
code({repeat, 0, 0, _}, skip, In, _, K) -> K(In, In);
code({repeat, 0, Max, E}, value, In, L, K) ->
    {V, R} = {new(L), new(L)},
    [{match, L, {tuple, L, [V, R]}, hd(whole({repeat, 0, Max, E}, value, In, L))} | K(V, R)];
code({repeat, 0, Max, E}, skip, In, L, K) ->
    R = new(L),
    [{match, L, R, hd(whole({repeat, 0, Max, E}, skip, In, L))} | K(R, R)];
code({plus, E}, Mode, In, L, K) ->
    %% Written once if it is not short.
    E1 = simple(E) ? E : {part, helper(E, Mode, L)},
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
    case can_fail(E) of
        false -> [{match, L, Pattern, block(L, whole(E, Mode, In, L))} | K(V, R)];
        true -> [{'case', L, block(L, whole(E, Mode, In, L)), [{clause, L, [{atom, L, false}], [], [{atom, L, false}]}, {clause, L, [Pattern], [], K(V, R)}]}]
    end.

%% The rules that always match: one is added when all that it needs is already here.
-spec sure([rule()], #{atom() => true}) -> #{atom() => true}.
sure(Rules, Sure) ->
    case #{N => true || {N, _, _, E} <- Rules, not can_fail(E, Sure)} of
        Sure -> Sure;
        More -> sure(Rules, More)
    end.

%% Whether an expression can give false. What always matches has no branch for it, that the compiler would say is never used.
-spec can_fail(expr()) -> boolean().
can_fail(E) -> can_fail(E, get(kylix_grammar_sure)).

-spec can_fail(expr(), #{atom() => true}) -> boolean().
can_fail({lit, <<>>}, _) -> false;
can_fail(mark, _) -> false;
can_fail({opt, _}, _) -> false;
can_fail({star, _}, _) -> false;
can_fail({repeat, 0, _, _}, _) -> false;
can_fail({repeat, _, _, E}, Sure) -> can_fail(E, Sure);
can_fail({text, E}, Sure) -> can_fail(E, Sure);
can_fail({own, E}, Sure) -> can_fail(E, Sure);
can_fail({ref, N, _}, Sure) -> not is_map_key(N, Sure);
can_fail({seq, Items, _}, Sure) -> lists:any(fun({_, E}) -> can_fail(E, Sure) end, Items);
can_fail({alt, Es}, Sure) -> lists:all(fun(E) -> can_fail(E, Sure) end, Es);
can_fail(_, _) -> true.

-spec skip_all([{none | atom(), expr()}], code(), line(), next()) -> [code()].
skip_all([], In, L, K) -> K({nil, L}, In);
skip_all([{_, E} | T], In, L, K) -> code(E, skip, In, L, (_, R) -> skip_all(T, R, L, K)).

%% Without an action: the value of the only part that has one, or a list of them.
-spec collect([{none | atom(), expr()}], code(), line(), [code()], next()) -> [code()].
collect([], In, _, [V], K) -> K(V, In);
collect([], In, L, Vs, K) -> K(Vs.fold({nil, L}, (V, T) -> {cons, L, V, T}), In);
collect([{_, E} | T], In, L, Vs, K) ->
    case has_value(E) of
        true -> code(own(E, value), value, In, L, (V, R) -> collect(T, R, L, [V | Vs], K));
        false -> code(E, skip, In, L, (_, R) -> collect(T, R, L, Vs, K))
    end.

-spec has_value(expr()) -> boolean().
has_value({lit, _}) -> false;
has_value({'not', _}) -> false;
has_value({'and', _}) -> false;
has_value({ref, N, _}) -> not is_quiet(N);
has_value(_) -> true.

-spec is_quiet(atom()) -> boolean().
is_quiet(Name) -> hd(atom_to_list(Name)) === $_.

%% With an action: the parts that have a variable.
-spec bind([{none | atom(), expr()}], [code()], code(), line(), next()) -> [code()].
bind([], [Action], In, _, K) -> K(Action, In);
bind([], Actions, In, L, K) -> K({block, L, Actions}, In);
bind([{none, E} | T], Action, In, L, K) -> code(E, skip, In, L, (_, R) -> bind(T, Action, R, L, K));
bind([{Var, E} | T], Action, In, L, K) ->
    code(own(E, value), value, In, L, (V, R) -> [{match, L, {var, L, Var}, V} | bind(T, Action, R, L, K)]).

-spec simple(expr()) -> boolean().
simple({Kind, _}) -> Kind in [lit, part];
simple({class, _, _, _}) -> true;
simple({ref, _, _}) -> true;
simple(E) -> E === any.

%% A function that repeats an expression.
-spec loop(expr(), mode(), line()) -> atom().
loop(E, Mode, L) ->
    {In, Acc} = {new(L), new(L)},
    {var, _, V} = In,
    Name = {atom, L, F} = {atom, L, list_to_atom(unicode:characters_to_list([ns_prefix(), "loop", atom_to_list(V)]))},
    Again = fun(X, R) -> [{call, L, Name, case Mode of value -> [R, {cons, L, X, Acc}]; skip -> [R] end}] end,
    End = case Mode of value -> [{tuple, L, [call(L, lists, reverse, [Acc]), In]}]; skip -> [In] end,
    Head = fun(P) -> case Mode of value -> [P, Acc]; skip -> [P] end end,
    Clauses = case E !== {lit, <<>>} andalso (E === any orelse element(1, E) === class orelse element(1, E) === lit) of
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

%% Compact bounded repetition loop for A{n}, A{min,max}, A{min,} (#170).
-spec rep_loop(expr(), non_neg_integer(), non_neg_integer() | infinity, mode(), line()) -> atom().
rep_loop(E, Min, Max, Mode, L) ->
    {In, Count, Acc} = {new(L), new(L), new(L)},
    {var, _, V} = In,
    Name = {atom, L, F} = {atom, L, list_to_atom(unicode:characters_to_list([ns_prefix(), "rep", atom_to_list(V)]))},
    NextCount = {op, L, '+', Count, {integer, L, 1}},
    Again = fun(X, R) -> [{call, L, Name, case Mode of value -> [R, NextCount, {cons, L, X, Acc}]; skip -> [R, NextCount] end}] end,
    Done = case Mode of value -> [{tuple, L, [call(L, lists, reverse, [Acc]), In]}]; skip -> [In] end,
    FailOrDone = case Min of
        0 -> Done;
        _ -> [{'case', L, {op, L, '>=', Count, {integer, L, Min}}, [
                {clause, L, [{atom, L, true}], [], Done},
                {clause, L, [{atom, L, false}], [], [{atom, L, false}]}]}]
    end,
    Head = fun(P, C) -> case Mode of value -> [P, C, Acc]; skip -> [P, C] end end,
    MaxClause = case Max of
        infinity -> [];
        _ -> [{clause, L, Head(In, {integer, L, Max}), [], Done}]
    end,
    {X, R} = {new(L), new(L)},
    Pattern = case Mode of value -> {tuple, L, [X, R]}; skip -> R end,
    StepClause = {clause, L, Head(In, Count), [], [
        {'case', L, block(L, whole(own(E, Mode), Mode, In, L)), [
            {clause, L, [{atom, L, false}], [], FailOrDone},
            {clause, L, [Pattern], [], Again(X, R)}]}]},
    add({function, L, F, length(Head(In, Count)), MaxClause ++ [StepClause]}),
    F.

-spec one(Negated :: boolean(), [range()], code(), line(), next()) -> [code()].
one(Neg, Items, In, L, K) ->
    {C, R} = {new(L), new(L)},
    Type = is_wide(Items) ? [utf8] : default,
    match(In, {bin, L, [{bin_element, L, C, default, Type}, rest(R)]}, guard(Neg, Items, C, L), K(C, R), L).

-spec is_wide([range()]) -> boolean().
is_wide(Items) -> Items.any(({_, B}) -> B > 127).

-spec guard(Negated :: boolean(), [range()], code(), line()) -> [[code()]].
guard(_, [], _, _) -> [];
guard(false, Items, C, L) -> [[T || T <- in_range(I, C, L)] || I <- Items];
guard(true, Items, C, L) -> [[outside(I, C, L) || I <- Items]].

-spec in_range(range(), code(), line()) -> [code()].
in_range({A, A}, C, L) -> [{op, L, '=:=', C, {integer, L, A}}];
in_range({A, B}, C, L) -> [{op, L, '>=', C, {integer, L, A}}, {op, L, '=<', C, {integer, L, B}}].

-spec outside(range(), code(), line()) -> code().
outside({A, A}, C, L) -> {op, L, '=/=', C, {integer, L, A}};
outside({A, B}, C, L) -> {op, L, 'orelse', {op, L, '<', C, {integer, L, A}}, {op, L, '>', C, {integer, L, B}}}.

-spec match(code(), Pattern :: code(), Guard :: [[code()]], Body :: [code()], line()) -> [code()].
match(In, Pattern, Guard, Body, L) ->
    [{'case', L, In, [{clause, L, [Pattern], Guard, Body}, {clause, L, [{var, L, '_'}], [], [{atom, L, false}]}]}].

-spec rest(code()) -> tuple().
rest({var, L, _} = R) -> {bin_element, L, R, default, [binary]}.

-spec call(line(), module(), atom(), [code()]) -> code().
call(L, M, F, Args) -> {call, L, {remote, L, {atom, L, M}, {atom, L, F}}, Args}.

-spec block(line(), [code()]) -> code().
block(_, [E]) -> E;
block(L, Es) -> {block, L, Es}.
