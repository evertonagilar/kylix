%%%-------------------------------------------------------------------
%%% The source of Kylix, .ks: Erlang with three more ways of writing.
%%%
%%%   ~f"Olá, {{Name}}! {{Price:.2f}}"    a text, as a binary in UTF-8
%%%   ~h|<p class="x">{{Name}}</p>|       {safe, Html}, with the values escaped
%%%   User.city.name                      map_get(name, map_get(city, User))
%%%
%%% It becomes Erlang, that any Erlang/OTP 27 or later compiles. Only these
%%% places change: the rest of the text is the same, comments and macros
%%% too, and each line stays in its place. See docs/ARQUITETURA.md, 4.4.
%%%-------------------------------------------------------------------
-module(kylix_ks).
-export([file/1, string/2, is_made/1]).

-define(MADE, "%% Made by kylix erl. Change the .ks instead.").
-define(FORMAT, "^(.*):([<>]\\d+)?(p|\\.\\d+f|0\\d+[dxXb]|[dxXb])?$").

-type result() :: {ok, Erlang :: binary()} | {error, {Line :: pos_integer(), Column :: pos_integer(), string()}}.

-spec file(file:filename()) -> result().
file(File) ->
    case file:read_file(File) of
        {ok, B} ->
            case unicode:characters_to_list(B) of
                Text when is_list(Text) -> string(Text, File);
                _ -> {error, {1, 1, "the file is not UTF-8"}}
            end;
        {error, E} -> {error, {1, 1, file:format_error(E)}}
    end.

-spec string(string(), file:filename()) -> result().
string(Text, File) ->
    case scan(Text) of
        {ok, Tokens} ->
            try tokens(Tokens, []) of
                {Code, Used} ->
                    First = io_lib:format("~ts\n-file(~tp, 0).\n", [?MADE, File]),
                    {ok, unicode:characters_to_binary([First, Code, "\n", helpers(Used)])}
            catch throw:{?MODULE, {L, C}, Why} -> {error, {L, C, lists:flatten(Why)}}
            end;
        {error, {{L, C}, M, Why}} -> {error, {L, C, lists:flatten(M:format_error(Why))}}
    end.

%% Whether a file was made here, and may be made again.
-spec is_made(file:filename()) -> boolean().
is_made(File) ->
    case file:read_file(File) of {ok, B} -> string:prefix(B, ?MADE) =/= nomatch; _ -> false end.

fail(At, Format, Args) -> throw({?MODULE, At, io_lib:format(Format, Args)}).

%% -------------------------------------------------------------------
%% ~f and ~h with the escapes of ~b: \n, \", \x{E9}
%%
%% erl_scan reads the sigils that it does not know as they are written, and a
%% \" would end them. So it gets a ~b in their place, of the same length, and
%% the names come back after it, in the same order.
%% -------------------------------------------------------------------

scan(Text) ->
    {Text1, Names} = hide(Text, [], []),
    case erl_scan:string(Text1, {1, 1}, [text, return]) of
        {ok, Tokens, _} -> {ok, show(Tokens, Names)};
        {error, Why, _} -> {error, Why}
    end.

show([{sigil_prefix, A, b} | T], [Name | Names]) -> [{sigil_prefix, A, Name} | show(T, Names)];
show([H | T], Names) -> [H | show(T, Names)];
show([], _) -> [].

%% Goes over comments, texts and characters, where a ~f is no sigil.
hide([$% | _] = Text, Acc, Names) ->
    {Comment, Rest} = lists:splitwith(fun(C) -> C =/= $\n end, Text),
    hide(Rest, lists:reverse(Comment, Acc), Names);
hide([$$, $\\, C | T], Acc, Names) -> hide(T, [C, $\\, $$ | Acc], Names);
hide([$$, C | T], Acc, Names) -> hide(T, [C, $$ | Acc], Names);
hide([$~ | T], Acc, Names) ->
    {Name, Rest} = lists:splitwith(fun(C) -> C >= $a andalso C =< $z orelse C >= $A andalso C =< $Z end, T),
    New = case Name of "f" -> "b"; "h" -> "b"; _ -> Name end,
    Names1 = case Name of "f" -> [f | Names]; "h" -> [h | Names]; "b" -> [b | Names]; _ -> Names end,
    hide_text(Rest, lists:member(New, ["", "b", "s"]), lists:reverse(New, [$~ | Acc]), Names1);
hide([C | _] = Text, Acc, Names) when C =:= $"; C =:= $' -> hide_text(Text, true, Acc, Names);
hide([C | T], Acc, Names) -> hide(T, [C | Acc], Names);
hide([], Acc, Names) -> {lists:reverse(Acc), lists:reverse(Names)}.

hide_text("\"\"\"" ++ _ = Text, _, Acc, Names) ->
    {Quotes, Rest} = lists:splitwith(fun(C) -> C =:= $" end, Text),
    {Inside, Rest1} = case re:run(Rest, ["^.*?\n[ \t]*", Quotes], [dotall, unicode, {capture, first, list}]) of
        {match, [M]} -> {M, lists:nthtail(length(M), Rest)};
        nomatch -> {Rest, ""}
    end,
    hide(Rest1, lists:reverse(Inside, Quotes ++ Acc), Names);
hide_text([D | T], Escapes, Acc, Names) ->
    case lists:keyfind(D, 1, [{$(, $)}, {$[, $]}, {${, $}}, {$<, $>}, {$/, $/}, {$|, $|}, {$', $'}, {$", $"}, {$`, $`}, {$#, $#}]) of
        {_, End} -> inside(T, End, Escapes, [D | Acc], Names);
        false -> hide([D | T], Acc, Names)
    end;
hide_text([], _, Acc, Names) -> hide([], Acc, Names).

inside([$\\, C | T], End, true, Acc, Names) -> inside(T, End, true, [C, $\\ | Acc], Names);
inside([End | T], End, _, Acc, Names) -> hide(T, [End | Acc], Names);
inside([C | T], End, Escapes, Acc, Names) -> inside(T, End, Escapes, [C | Acc], Names);
inside([], _, _, Acc, Names) -> hide([], Acc, Names).

%% -------------------------------------------------------------------
%% The Tokens, with Their Text. Used: the functions that the module needs
%% -------------------------------------------------------------------

tokens(Tokens, Used) -> tokens(Tokens, [], Used).

tokens([{sigil_prefix, _, S}, {string, _, Value} = Text, {sigil_suffix, _, Suffix} | T], Acc, Used) when S =:= f; S =:= h ->
    At = erl_scan:location(Text),
    Suffix =:= [] orelse fail(At, "~~~s takes nothing after the text: ~ts", [S, Suffix]),
    {Code, Used1} = interpolate(S, Value, erl_scan:text(Text), At, Used),
    tokens(T, [Code | Acc], Used1);
%% R#?NAME.field and R#Name.field, in a macro, are fields of records.
tokens([{'#', _} = H, {'?', _} = Q, N, {'.', _} = Dot | T], Acc, Used) -> tokens(T, [text(X) || X <- [Dot, N, Q, H]] ++ Acc, Used);
tokens([{'#', _} = H, {var, _, _} = N, {'.', _} = Dot | T], Acc, Used) -> tokens(T, [text(X) || X <- [Dot, N, H]] ++ Acc, Used);
tokens([{'?', _}, N, {'.', _}, K | T], Acc, Used) when element(1, N) =:= var; element(1, N) =:= atom ->
    case key(K) of none -> tokens([N, {'.', element(2, K)}, K | T], ["?" | Acc], Used); Key -> fields(["?", text(N)], Key, T, Acc, Used) end;
tokens([{var, _, _} = V, {'.', _} = Dot, K | T], Acc, Used) ->
    case key(K) of none -> tokens([K | T], [text(Dot), text(V) | Acc], Used); Key -> fields(text(V), Key, T, Acc, Used) end;
tokens([H | T], Acc, Used) -> tokens(T, [text(H) | Acc], Used);
tokens([], Acc, Used) -> {lists:reverse(Acc), Used}.

%% The end of a sigil without letters after it has none.
text(Token) -> case erl_scan:text(Token) of undefined -> ""; Text -> Text end.

%% M.a.b
fields(Map, Key, T, Acc, Used) ->
    Code = ["map_get(", Key, ", ", Map, ")"],
    case T of
        [{'.', _}, K | T1] ->
            case key(K) of none -> tokens(T, [Code | Acc], Used); Key1 -> fields(Code, Key1, T1, Acc, Used) end;
        %% A call can not be followed by these without parentheses.
        [{P, _} | _] when P =:= '('; P =:= '#'; P =:= ':' -> tokens(T, [["(", Code, ")"] | Acc], Used);
        _ -> tokens(T, [Code | Acc], Used)
    end.

key({atom, _, _} = K) -> text(K);
key({Word, _} = K) -> case erl_scan:reserved_word(Word) of true -> ["'", text(K), "'"]; false -> none end;
key(_) -> none.

%% -------------------------------------------------------------------
%% Texts with Values
%% -------------------------------------------------------------------

%% One binary, made at once. Source is how the text is written, that may have more lines than Value: """.
interpolate(Sigil, Value, Source, At, Used) ->
    Lines = lines(Source),
    Before = case Source of "\"\"\"" ++ _ -> 1; _ -> 0 end,
    %% A new line of the value may also be \n, in the same line of the file.
    Same = Lines =:= lines(Value) + 2 * Before,
    {Parts, Used1} = parts(Value, Sigil, Same, At, [], Used),
    Code = ["<<", [$\n || Same, Before =:= 1], lists:join(", ", Parts), ">>"],
    Code1 = [Code, lists:duplicate(max(0, Lines - lines(lists:flatten(Code))), $\n)],
    case Sigil of f -> {Code1, Used1}; h -> {["{safe, ", Code1, "}"], Used1} end.

lines(Text) -> length([1 || $\n <- Text]).

parts(Text, Sigil, Same, At, Acc, Used) ->
    case string:split(Text, "{{") of
        [Rest] -> {lists:reverse([literal(Rest, Same) || Rest =/= ""] ++ Acc), Used};
        [Before, Inside] ->
            {Tokens, Align, Format, Rest} = expression(Inside, "", At),
            {Code, Used1} = tokens(Tokens, Used),
            {Code1, Used2} = format(Format, Code, Used1),
            {Code2, Used3} = align(Align, Code1, Used2),
            %% What is formatted is a binary already, but may have what means something in HTML.
            {Code3, Used4} = if
                Sigil =:= f, Format =:= "", Align =/= "" -> {Code2, Used3};
                Sigil =:= f, Format =/= "" -> {Code2, Used3};
                Sigil =:= f -> {["'~f'(", Code2, ")"], [f | Used3]};
                true -> {["'~h'(", Code2, ")"], [h | Used3]}
            end,
            parts(Rest, Sigil, Same, At, [["(", Code3, ")/binary"] | [literal(Before, Same) || Before =/= ""] ++ Acc], Used4)
    end.

literal(Text, true) ->
    [lists:join("\n", [quote(L) || L <- keep_lines(Text)]), "/utf8"];
literal(Text, false) -> [quote(Text), "/utf8"].

quote(Text) -> [$", [case C of $" -> "\\\""; $\\ -> "\\\\"; $\n -> "\\n"; $\r -> "\\r"; _ when C < 32; C =:= 127 -> io_lib:format("\\x{~.16B}", [C]); _ -> C end || C <- Text], $"].

keep_lines(Text) ->
    case string:split(Text, "\n") of [Last] -> [Last]; [L, Rest] -> [L ++ "\n" | keep_lines(Rest)] end.

%% It ends in the first "}}" with which it is complete: {{#{a => #{b => 1}}}}.
expression(Text, Before, At) ->
    case string:split(Text, "}}") of
        [_] ->
            [Shown | _] = string:split(Before ++ Text, "}}"),
            fail(At, "\"{{\" without an expression and its \"}}\": ~ts~ts", [string:slice(Shown, 0, 60), why(Shown)]);
        [Part, Rest] ->
            All = Before ++ Part,
            case complete(All) of
                {ok, Tokens} -> {Tokens, "", "", Rest};
                no ->
                    case re:run(All, ?FORMAT, [dotall, unicode, {capture, all_but_first, list}]) of
                        {match, [E | Formats]} when hd(Formats) =/= "" ->
                            [Align | Format] = Formats,
                            case complete(E) of
                                {ok, Tokens} -> {Tokens, Align, lists:append(Format), Rest};
                                no -> expression("}" ++ Rest, All ++ "}", At)
                            end;
                        {match, [E, "", Format]} ->
                            case complete(E) of
                                {ok, Tokens} -> {Tokens, "", Format, Rest};
                                no -> expression("}" ++ Rest, All ++ "}", At)
                            end;
                        _ -> expression("}" ++ Rest, All ++ "}", At)
                    end
            end
    end.

%% a:b alone means nothing in Erlang: it is a value and its format.
complete(Text) ->
    case parse(Text) of
        {ok, _, [{remote, _, _, _}]} -> no;
        {ok, Tokens, [_]} -> {ok, Tokens};
        _ -> no
    end.

parse(Text) ->
    case scan(Text) of
        {ok, Tokens} ->
            {Code, _} = tokens(Tokens, []),
            {ok, Plain, End} = erl_scan:string(lists:flatten(io_lib:format("~ts", [Code])), 1),
            %% ?NAME is an expression as NAME is.
            case erl_parse:parse_exprs([T || T <- Plain, element(1, T) =/= '?'] ++ [{dot, End}]) of
                {ok, Es} -> {ok, Tokens, Es};
                {error, {_, M, Why}} -> {error, M:format_error(Why)}
            end;
        {error, {_, M, Why}} -> {error, M:format_error(Why)}
    end.

why(Text) -> case parse(Text) of {error, Why} -> [" (", Why, ")"]; _ -> "" end.

%% -------------------------------------------------------------------
%% Formats: {{Value:Format}}
%% -------------------------------------------------------------------

format("", Code, Used) -> {Code, Used};
format("p", Code, Used) -> {["'~f'(io_lib:format(\"~tp\", [", Code, "]))"], [f | Used]};
format("." ++ Digits, Code, Used) -> {["float_to_binary(float(", Code, "), [{decimals, ", lists:droplast(Digits), "}])"], Used};
format(Format, Code, Used) ->
    {Width, Base} = case Format of "0" ++ W -> {lists:droplast(W), lists:last(W)}; [B] -> {"0", B} end,
    {["'~d'(", Code, ", ", case Base of $d -> "10"; $b -> "2"; $X -> "16"; $x -> "-16" end, ", ", Width, ")"], [d | Used]}.

align("", Code, Used) -> {Code, Used};
align([Side | Width], Code, Used) ->
    {["'~a'(", Code, ", ", case Side of $< -> "trailing"; $> -> "leading" end, ", ", Width, ")"], [a, f | Used]}.

%% The functions go inside the module: what is made needs nothing of Kylix.
helpers(Used) -> [helper(U) || U <- [f, h, d, a], lists:member(U, Used)].

helper(f) ->
    "'~f'(V) when is_binary(V) -> V;\n"
    "'~f'(V) when is_integer(V) -> integer_to_binary(V);\n"
    "'~f'(V) when is_float(V) -> float_to_binary(V, [short]);\n"
    "'~f'(V) when is_atom(V) -> atom_to_binary(V);\n"
    "'~f'(V) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> B; _ -> error(badarg, [V]) end.\n";
helper(h) ->
    "'~h'(V) when is_binary(V) ->\n"
    "    case binary:match(V, [<<\"&\">>, <<\"<\">>, <<\">\">>, <<\"\\\"\">>, <<\"'\">>]) of\n"
    "        nomatch -> V;\n"
    "        _ -> << <<(case C of $& -> <<\"&amp;\">>; $< -> <<\"&lt;\">>; $> -> <<\"&gt;\">>; $\" -> <<\"&quot;\">>; $' -> <<\"&#39;\">>; _ -> <<C>> end)/binary>> || <<C>> <= V >>\n"
    "    end;\n"
    "'~h'({safe, V}) when is_binary(V) -> V;\n"
    "'~h'({safe, V}) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> B; _ -> error(badarg, [{safe, V}]) end;\n"
    "'~h'([{safe, _} | _] = L) -> << <<('~h'(V))/binary>> || V <- L >>;\n"
    "'~h'(V) when is_integer(V) -> integer_to_binary(V);\n"
    "'~h'(V) when is_float(V) -> float_to_binary(V, [short]);\n"
    "'~h'(V) when is_atom(V) -> '~h'(atom_to_binary(V));\n"
    "'~h'(V) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> '~h'(B); _ -> error(badarg, [V]) end.\n";
helper(d) ->
    "'~d'(V, Base, Width) when V < 0 -> <<\"-\", ('~d'(-V, Base, Width - 1))/binary>>;\n"
    "'~d'(V, -16, Width) -> string:lowercase('~d'(V, 16, Width));\n"
    "'~d'(V, Base, Width) -> B = integer_to_binary(V, Base), <<(binary:copy(<<\"0\">>, max(0, Width - byte_size(B))))/binary, B/binary>>.\n";
helper(a) ->
    "'~a'(V, Side, Width) -> unicode:characters_to_binary(string:pad('~f'(V), Width, Side)).\n".
