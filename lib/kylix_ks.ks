%%%-------------------------------------------------------------------
%%% The source of Kylix, .ks: Erlang with more ways of writing.
%%%
%%%   ~f"Olá, {{Name}}! {{Price:.2f}}"    a text, as a binary in UTF-8
%%%   ~h|<p class="x">{{Name}}</p>|       {safe, Html}, with the values escaped
%%%   ~i"{{Name}}: {{Body}}\n"            the same text as a list of its parts, for what is sent or written
%%%   User.city.name   Json."name"        map_get(name, map_get(city, User))
%%%   User?.city   Port ?? 8080           undefined instead of an error, and a value for it
%%%   A === B   A !== B   A != B          A =:= B   A =/= B   A =/= B
%%%   f(X -> X * 2)   f((X, Y) -> X + Y)  fun(X) -> X * 2 end
%%%   List.map(F).sum()                   functions by the type of the value: methods, below
%%%   [from X in L where X > 0 select X]  comprehensions in the order of reading, with orderby and more
%%%   X in 1..10   Role not in [a, b]      comparisons, in guards too; 1..10 alone is a list
%%%   Ok ? A : B   #{a, b}                case Ok of ... end; a set, #{a => [], b => []}
%%%   f(X, Y ?= 1) -> ...                 f(X) -> f(X, 1). before it
%%%   defer file:close(F), ...            try ... after file:close(F) end
%%%   f(X) safecall -> ...                {ok, Value} or {error, Reason}, and never an exception
%%%   index(Req) get "/" -> ...            -route({"/", [get], index}). and the function
%%%   <<#packet{id = Id}/proto, T/binary>>  the fields of a -proto(packet, {id :: u32(), ...})
%%%   grammar ... end.                    -grammar(...) of kylix_grammar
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
%% A token of erl_scan, or {group, Open, Inside, Close}.
-type element() :: tuple().
-type place() :: erl_anno:location().
%% The Erlang that comes out.
-type code() :: unicode:chardata().
%% See forms/2.
-type state() :: #{used := [term()], next := pos_integer(), params := [atom()], define := boolean(), functions := #{{atom(), arity()} => true}, helpers := [helper()]}.
%% L.map(X -> E).filter(Y -> C): the generators and filters, with a comma before each but the first, what goes to the list,
%% and the variables. Effects: whether one of the functions may have them.
-type chain() :: {chain, Parts :: code(), {var, atom()} | {value, code()}, Used :: [atom()], Effects :: boolean()}.
-type helper() :: {Type :: atom(), module() | self, [{atom(), arity()}]}.
%% What is around: in a macro there are fewer forms, and in an if the ; begins another guard.
-type where() :: code | define | 'if'.
%% Of a query: {Word, Place, Elements} or {source, Place, Pattern, List}.
-type part() :: {atom(), place(), [element()]} | {source, place(), [element()], [element()]}.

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
    case scan(grammar(Text)) of
        {ok, Tokens} ->
            try
                Trees = [tree(F) || F <- forms(Tokens, [])],
                Routed = routes(Trees),
                IsWeb = Routed !== Trees orelse Trees.any(F -> case attribute(F) of {route, _, _, _} -> true; _ -> false end),
                Forms = lists:append([[safecall(D) || D <- defaults(F)] || F <- protos(Routed, File)]),
                once(Forms),
                %% A module with routes has what the request and the answer of kylix_flash do.
                {Type, Exports} = own_type(Forms),
                S0 = #{used => [], next => 1, params => [], define => false, functions => maps:without(Exports, functions(Forms)),
                    helpers => [{T, self, Exports} || T <- Type] ++ lists:append([type_helpers(F, File) || F <- Forms]) ++ [type_helper(M, filename:dirname(File), {1, 1}) || IsWeb, M <- [kylix_request, kylix_response]]},
                {Code, #{used := Used}} = lists:mapfoldl(fun form/2, S0, [infix(F) || F <- grammar_transform(Forms)]),
                First = io_lib:format("~ts\n-file(~tp, 0).\n", [?MADE, File]),
                {ok, unicode:characters_to_binary([First, Code, "\n", helpers(Used)])}
            catch throw:{?MODULE, {L, C}, Why} -> {error, {L, C, lists:flatten(Why)}}
            end;
        {error, {{L, C}, M, Why}} -> {error, {L, C, lists:flatten(M:format_error(Why))}}
    end.

%% Whether a file was made here, and may be made again.
-spec is_made(file:filename()) -> boolean().
is_made(File) ->
    case file:read_file(File) of {ok, B} -> string:prefix(B, ?MADE) !== nomatch; _ -> false end.

-spec fail(place(), io:format(), [term()]) -> no_return().
fail(At, Format, Args) -> throw({?MODULE, At, io_lib:format(Format, Args)}).

%% -------------------------------------------------------------------
%% ~f, ~h and ~i with the escapes of ~b: \n, \", \x{E9}
%%
%% erl_scan reads the sigils that it does not know as they are written, and a
%% \" would end them. So it gets a ~b in their place, of the same length, and
%% the names come back after it, in the same order.
%% -------------------------------------------------------------------

-spec scan(string()) -> {ok, [element()]} | {error, {place(), module(), term()}}.
scan(Text) ->
    {Text1, Names} = hide(Text, [], []),
    case erl_scan:string(Text1, {1, 1}, [text, return]) of
        {ok, Tokens, _} -> {ok, show(Tokens, Names)};
        {error, Why, _} -> {error, Why}
    end.

-spec show([element()], Names :: [atom()]) -> [element()].
show([{sigil_prefix, A, b} | T], [Name | Names]) -> [{sigil_prefix, A, Name} | show(T, Names)];
show([H | T], Names) -> [H | show(T, Names)];
show([], _) -> [].

%% Goes over comments, texts and characters, where a ~f is no sigil.
-spec hide(string(), Acc :: string(), Names :: [atom()]) -> {string(), [atom()]}.
hide([$% | _] = Text, Acc, Names) ->
    {Comment, Rest} = lists:splitwith(C -> C !== $\n, Text),
    hide(Rest, lists:reverse(Comment, Acc), Names);
hide([$$, $\\, C | T], Acc, Names) -> hide(T, [C, $\\, $$ | Acc], Names);
hide([$$, C | T], Acc, Names) -> hide(T, [C, $$ | Acc], Names);
hide([$~ | T], Acc, Names) ->
    {Name, Rest} = lists:splitwith(C -> C in $a..$z orelse C in $A..$Z, T),
    New = Name in ["f", "h", "i"] ? "b" : Name,
    Names1 = New === "b" ? [list_to_atom(Name) | Names] : Names,
    hide_text(Rest, New in ["", "b", "s"], lists:reverse(New, [$~ | Acc]), Names1);
hide([C | _] = Text, Acc, Names) when C in [$", $'] -> hide_text(Text, true, Acc, Names);
hide([C | T], Acc, Names) -> hide(T, [C | Acc], Names);
hide([], Acc, Names) -> {Acc.reverse(), Names.reverse()}.

-spec hide_text(string(), Escapes :: boolean(), Acc :: string(), [atom()]) -> {string(), [atom()]}.
hide_text("\"\"\"" ++ _ = Text, _, Acc, Names) ->
    {Quotes, Rest} = lists:splitwith(C -> C === $", Text),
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

-spec inside(string(), End :: char(), Escapes :: boolean(), Acc :: string(), [atom()]) -> {string(), [atom()]}.
inside([$\\, C | T], End, true, Acc, Names) -> inside(T, End, true, [C, $\\ | Acc], Names);
inside([End | T], End, _, Acc, Names) -> hide(T, [End | Acc], Names);
inside([C | T], End, Escapes, Acc, Names) -> inside(T, End, Escapes, [C | Acc], Names);
inside([], _, _, Acc, Names) -> hide([], Acc, Names).

%% -------------------------------------------------------------------
%% A Tree of the Tokens: {group, Open, Inside, Close} is what is between ( ),
%% [ ], { }, << >>, and a word and its end. What has no pair, as in a part of
%% an expression in a macro, stays as a token.
%%
%% The state is a map. used: the functions that the module needs; next: the
%% number of the next variable; params: the arguments of the macro being
%% defined; functions: the ones of the module; helpers: {Type, Module,
%% Functions} of -use_helper.
%% -------------------------------------------------------------------

-spec forms([element()], [element()]) -> [[element()]].
forms([], []) -> [];
forms([], Acc) -> [Acc.reverse()];
forms([{dot, _} = D | T], Acc) -> [lists:reverse(Acc, [D]) | forms(T, [])];
forms([H | T], Acc) -> forms(T, [H | Acc]).

-spec tree([element()]) -> [element()].
tree(Tokens) -> tree(Tokens, [], []).

-spec tree([element()], Acc :: [element()], Stack :: [{element(), [element()]}]) -> [element()].
tree([{'.', _} = D, K | T], Acc, Stack) when element(1, K) !== '(' -> tree(T, [K, D | Acc], Stack);
%% Operators of two signs, as only one.
tree([{A, At}, {B, _} | T], Acc, Stack) when A === '!', B === '=='; A === '!', B === '=' -> tree(T, [token('=/=', erl_anno:location(At)) | Acc], Stack);
tree([{'==', At}, {'=', _} | T], Acc, Stack) -> tree(T, [token('=:=', erl_anno:location(At)) | Acc], Stack);
tree([{'..', At}, {'<', _} | T], Acc, Stack) -> tree(T, [token('..<', erl_anno:location(At)) | Acc], Stack);
tree([H | T], Acc, Stack) ->
    case kind(H, T) of
        open -> tree(T, [], [{H, Acc} | Stack]);
        {close, Openers} ->
            case close(Openers, Acc, Stack) of
                {Open, Inside, Acc1, Stack1} -> tree(T, [{group, Open, Inside.reverse(), H} | Acc1], Stack1);
                none -> tree(T, [H | Acc], Stack)
            end;
        other -> tree(T, [H | Acc], Stack)
    end;
tree([], Acc, [{Open, Before} | Stack]) -> tree([], unpaired(Acc, Open, Before), Stack);
tree([], Acc, []) -> Acc.reverse().

-spec close(Openers :: [atom()], [element()], [{element(), [element()]}]) -> none | {element(), [element()], [element()], [{element(), [element()]}]}.
close(_, _, []) -> none;
close(Openers, Acc, [{Open, Before} | Stack]) ->
    case word(Open) in Openers of
        true -> {Open, Acc, Before, Stack};
        false -> close(Openers, unpaired(Acc, Open, Before), Stack)
    end.

-spec unpaired([element()], element(), [element()]) -> [element()].
unpaired(Inside, Open, Before) -> Inside ++ [Open | Before].

-spec kind(element(), [element()]) -> open | {close, [atom()]} | other.
kind({O, _}, _) when O in ['(', '[', '{', '<<', 'begin', 'case', 'if', 'receive', 'try'] -> open;
kind({')', _}, _) -> {close, ['(']};
kind({']', _}, _) -> {close, ['[']};
kind({'}', _}, _) -> {close, ['{']};
kind({'>>', _}, _) -> {close, ['<<']};
kind({'end', _}, _) -> {close, ['begin', 'case', 'if', 'receive', 'try', 'fun', 'maybe']};
%% Not fun name/1 nor fun((A) -> B), a type: that one finds no end.
kind({'fun', _}, T) ->
    case skip(T) of
        [{'(', _} | _] -> open;
        [{var, _, _} | T1] -> case skip(T1) of [{'(', _} | _] -> open; _ -> other end;
        _ -> other
    end;
%% A word only in some versions of Erlang, and an atom in the others.
kind(H, T) ->
    case text(H) === "maybe" andalso skip(T) of
        [N | _] when element(1, N) === var; element(1, N) === atom; element(1, N) === '{'; element(1, N) === '['; element(1, N) === '?'; element(1, N) === '('; element(1, N) === '#' -> open;
        _ -> other
    end.

-spec word(element()) -> atom().
word(T) -> case text(T) of "maybe" -> 'maybe'; _ -> element(1, T) end.

-spec is_space(element()) -> boolean().
is_space(E) -> element(1, E) === white_space orelse element(1, E) === comment.

-spec skip([element()]) -> [element()].
skip(Es) -> lists:dropwhile(fun is_space/1, Es).

-spec strip([element()]) -> [element()].
strip(Es) -> skip(skip(Es).reverse()).reverse().

%% The end of a sigil without letters after it has none.
-spec text(element()) -> code().
text({group, Open, Inside, Close}) -> [text(Open), [text(E) || E <- Inside], text(Close)];
text({raw, Text}) -> Text;
text(Token) -> case erl_scan:text(Token) of undefined -> ""; Text -> Text end.

-spec place(element()) -> place().
place({group, Open, _, _}) -> erl_scan:location(Open);
place(Token) -> erl_scan:location(Token).

-spec use(Function :: term(), state()) -> state().
use(Function, S = #{used := Used}) -> S#{used := [Function | Used]}.

-spec variable(state()) -> {code(), state()}.
variable(S = #{next := N}) -> {["V@", integer_to_list(N)], S#{next := N + 1}}.

%% -------------------------------------------------------------------
%% Forms
%% -------------------------------------------------------------------

%% In the macro of a clause, -define(OTHER, _ -> none), the arrow is of Erlang; and ??X is the text of an argument X.
-spec form([element()], state()) -> {code(), state()}.
form(Form, S) ->
    case attribute(Form) of
        {define, Before, {group, Open, Inside, Close}, After} ->
            Params = case skip(Inside) of [_, {group, {'(', _}, Ps, _} | _] -> [N || {var, _, N} <- Ps]; _ -> [] end,
            {Code, S1} = walk(Inside, S#{params := Params, define := true}),
            {[[text(E) || E <- Before], text(Open), Code, text(Close), [text(E) || E <- After]], S1#{params := [], define := false}};
        _ -> walk(Form, S)
    end.

%% {Name, Before, Group, After} of -name(...).
-spec attribute([element()]) -> none | {Name :: atom(), Before :: [element()], Group :: element(), After :: [element()]}.
attribute(Form) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {atom, _, Name} = A, {group, {'(', _}, _, _} = G | After] -> {Name, Space ++ [M, A], G, After};
        _ -> none
    end.

%% The value of an attribute.
-spec value(element()) -> term().
value({group, _, Inside, _} = G) ->
    case erl_parse:parse_term(plain(Inside) ++ [{dot, place(G)}]) of
        {ok, V} -> V;
        {error, {_, M, Why}} -> fail(place(G), "~ts", [M:format_error(Why)])
    end.

-spec plain([element()]) -> [element()].
plain(Es) -> Es.flatmap(fun({group, O, I, C}) -> [O | plain(I)] ++ [C]; (E) -> [E || not is_space(E)] end).

-spec functions([[element()]]) -> #{{atom(), arity()} => true}.
functions(Forms) -> #{{N, count(Args)} => true || F <- Forms, [{atom, _, N}, {group, {'(', _}, Args, _} | _] <- [skip(F)]}.

%% How many expressions there are between commas.
-spec count([element()]) -> non_neg_integer().
count(Es) -> case skip(Es) of [] -> 0; _ -> 1 + length([1 || {',', _} <- Es]) end.

%% The text of a grammar needs three quotes. The lines are the same ones.
-spec grammar(string()) -> unicode:chardata().
grammar(Text) ->
    case re:run(Text, "^grammar[ \t]*\r?$", [multiline, unicode, {capture, none}]) of
        match -> re:replace(Text, "^grammar[ \t]*(\r?\n.*?\n)end\\.", "-grammar(\"\"\"\\1\"\"\").", [multiline, dotall, unicode, global, {return, list}]);
        nomatch -> Text
    end.

%% -grammar and -grammar_file need the module that compiles them.
-spec grammar_transform([[element()]]) -> [[element()]].
grammar_transform(Forms) ->
    Names = [N || F <- Forms, {N, _, _, _} <- [attribute(F)]],
    Has = [1 || F <- Forms, {compile, _, G, _} <- [attribute(F)], string:find(text(G), "kylix_grammar") !== nomatch],
    case Has === [] andalso (grammar in Names orelse grammar_file in Names) of
        true -> [case attribute(F) of {module, _, _, _} -> lists:droplast(F) ++ [{raw, ". -compile({parse_transform, kylix_grammar})"}, lists:last(F)]; _ -> F end || F <- Forms];
        false -> Forms
    end.

%% -------------------------------------------------------------------
%% The routes of kylix_flash, beside the function that answers them:
%%
%%   index(Req) get "/" -> ...;
%%   index(Req) post -> ...
%%   item(#{method := M}) get, delete "/item/<int:id>", "/old/<int:id>" -> ...
%%
%% It becomes -route([{"/", [get, post], index}]) after -module, and a
%% clause that is not for all the methods of its function gets its own in
%% the pattern. A clause without the word is for any of them, as in Erlang.
%%
%% index.before(Req) -> ... is the function 'index.before'/1, exported, that
%% kylix_flash looks for.
%% -------------------------------------------------------------------

-define(METHODS, [get, post, put, patch, delete, head, options, socket]).
-define(IS_METHOD(M), (M =:= get orelse M =:= post orelse M =:= put orelse M =:= patch orelse M =:= delete orelse M =:= head orelse M =:= options orelse M =:= socket)).

-define(EVENTS, [before, 'after', close, text, binary, info, timeout]).

-type directive() :: none | {place(), Methods :: [atom()], Paths :: [string()]}.
%% What is before the arguments, the arguments, the methods, the guard, and the rest from the arrow on.
-type route_clause() :: {[element()], element(), directive(), [element()], [element()]}.

-spec routes([[element()]]) -> [[element()]].
routes(Forms0) ->
    Forms = Forms0.map(F -> event_names(F)),
    Functions = functions(Forms),
    Events = lists:usort([{list_to_atom(N ++ "." ++ E), Arity} || {F, Arity} <- Functions.keys(), [N, E] <- [string:split(atom_to_list(F), ".")], N !== ""]),
    [event(E, At, Functions) || Forms !== Forms0, F <- Forms, [{atom, _, N} = Name, {group, {'(', _}, Args, _} | _] <- [skip(F)], E <- [{N, count(Args)}], E in Events, At <- [place(Name)]],
    Done = Forms.map(F -> route(F)),
    case [R || {_, {_, _, _, _} = R} <- Done] of
        [] when Events === []; Forms === Forms0 -> Forms;
        Routes ->
            Attributes = [{N, plain([G])} || F <- Forms, {N, _, G, _} <- [attribute(F)]],
            All = [1 || {compile, G} <- Attributes, {atom, _, export_all} <- G] !== [],
            Exports = lists:append([names(G) || {export, G} <- Attributes]),
            [All orelse {N, 1} in Exports orelse fail(At, "~ts/1 answers a route, and is not in -export", [atom(N)]) || {N, At, _, _} <- Routes],
            Types = [[". -type ", T, "() :: kylix_flash:", T, "()"] || T <- ["request", "response"], uses_type(Forms, list_to_atom(T))],
            Text = [[io_lib:format(". -route(~0tp)", [[{P, Ms, N} || {N, _, Ms, Ps} <- Routes, P <- Ps]]) || Routes !== []],
                [[". -export([", lists:join(", ", [[atom(N), "/", integer_to_list(A)] || {N, A} <- Events]), "])"] || Events !== []]],
            [case attribute(F) of {module, _, _, _} -> lists:droplast(F) ++ [{raw, [Text, Types]}, lists:last(F)]; _ -> F end || {F, _} <- Done]
    end.

%% index.before( at the beginning of a function, of its next clauses and of its -spec; and -after(f), that is a word of Erlang.
-spec event_names([element()]) -> [element()].
event_names(Form) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {'after', At}, {group, {'(', _}, _, _} = G | T] -> Space ++ [M, event_atom('after', erl_anno:location(At)), G | T];
        [{'-', _} = M, {atom, _, spec} = A | T] -> Space ++ [M, A | event_name(T)];
        _ -> event_name(Form)
    end.

-spec event_name([element()]) -> [element()].
event_name(Es) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Es),
    case Rest of
        [{atom, _, N} = E, {'.', _}, K, {group, {'(', _}, _, _} = G | T] when element(1, K) === atom; element(1, K) === 'after' ->
            Event = case K of {atom, _, A} -> A; _ -> 'after' end,
            Event in ?EVENTS orelse fail(place(K), "there is no event ~ts: it is one of ~ts", [atom(Event), lists:join(", ", [atom_to_list(X) || X <- ?EVENTS])]),
            Space ++ [event_atom(list_to_atom(atom_to_list(N) ++ "." ++ atom_to_list(Event)), place(E)), G | next_event_name(T)];
        _ -> Es
    end.

-spec next_event_name([element()]) -> [element()].
next_event_name(Es) ->
    case lists:splitwith(E -> element(1, E) !== ';', Es) of
        {Before, [Semi | T]} -> Before ++ [Semi | next_or_guard(T)];
        {Before, []} -> Before
    end.

%% The ; may be of a guard, and what follows is not a head.
-spec next_or_guard([element()]) -> [element()].
next_or_guard(T) -> case event_name(T) of T -> next_event_name(T); Named -> Named end.

-spec event_atom(atom(), place()) -> element().
event_atom(A, At) -> {atom, erl_anno:set_text("'" ++ atom_to_list(A) ++ "'", erl_anno:new(At)), A}.

-spec event({atom(), arity()}, place(), #{{atom(), arity()} => true}) -> ok.
event({F, Arity}, At, Functions) ->
    [Name, Event] = string:split(atom_to_list(F), "."),
    Args = case Event of "before" -> 1; "timeout" -> 1; _ -> 2 end,

    Arity === Args orelse fail(At, "~ts.~ts takes ~w argument~ts", [Name, Event, Args, [$s || Args !== 1]]),
    {list_to_atom(Name), 1} in Functions orelse fail(At, "~ts.~ts is an event of ~ts/1, that is not here", [Name, Event, Name]),
    ok.

%% Whether a -spec or a -type has T() without a module, and T is not declared there.
-spec uses_type([[element()]], atom()) -> boolean().
uses_type(Forms, T) ->
    Own = lists:append([own_types(F) || F <- Forms]),
    not lists:keymember({T, 0}, 1, Own) andalso Forms.any(F -> case skip(F) of
        [{'-', _}, {atom, _, K} | Es] when K in [spec, callback, type, opaque, record] -> has_type(plain(Es), T);
        _ -> false
    end).

-spec has_type([element()], atom()) -> boolean().
has_type([{':', _}, {atom, _, _} | Es], T) -> has_type(Es, T);
has_type([{atom, _, T}, {'(', _}, {')', _} | _], T) -> true;
has_type([_ | Es], T) -> has_type(Es, T);
has_type([], _) -> false.

-spec route([element()]) -> {[element()], none | {Function :: atom(), place(), Methods :: [atom()], Paths :: [string()]}}.
route(Form) ->
    case skip(Form) of
        [{atom, _, Name}, {group, {'(', _}, _, _} | _] ->
            Clauses = route_clauses(Form),
            case [D || {_, _, D, _, _} <- Clauses, D !== none] of
                [] -> {Form, none};
                [{At, _, Paths} | More] ->
                    element(3, hd(Clauses)) !== none andalso Paths !== [] orelse fail(At, "the first clause of ~ts needs the path: get \"/...\"", [atom(Name)]),
                    [Ps === [] orelse fail(A, "the path goes only in the first clause, and is for all of them", []) || {A, _, Ps} <- More],
                    Methods = lists:uniq(lists:append([Ms || {_, _, {_, Ms, _}, _, _} <- Clauses])),
                    socket in Methods andalso Methods !== [socket] andalso fail(At, "~ts is a socket, and answers no other method", [atom(Name)]),
                    {lists:append([route_clause(C, Methods) || C <- Clauses]), {Name, At, Methods, Paths}}
            end;
        _ -> {Form, none}
    end.

-spec route_clauses([element()]) -> [route_clause()].
route_clauses(Form) ->
    {Head, T} = lists:splitwith(E -> element(1, E) !== '->', Form),
    {Body, Rest} = lists:splitwith(E -> element(1, E) !== ';', T),
    case lists:splitwith(E -> element(1, E) !== group, Head) of
        {Before, [Args | After]} when T !== [] ->
            {Directive, Guard} = directive(After),
            [{Before, Args, Directive, Guard, Body} | route_clauses(Rest)];
        _ -> []
    end.

%% The methods and the paths that are after the arguments. Their lines stay.
-spec directive([element()]) -> {directive(), [element()]}.
directive(After) ->
    {Words, Guard} = lists:splitwith(E -> element(1, E) !== 'when' andalso not (element(1, E) === atom andalso element(3, E) === safecall), After),
    case plain(Words) of
        [{atom, _, W} = E, Next | _] when not ?IS_METHOD(W), element(1, Next) === string -> fail(place(E), "there is no method ~ts: it is one of ~ts", [atom(W), lists:join(", ", [atom(M) || M <- ?METHODS])]);
        [{atom, _, W} = E | _] = Es when ?IS_METHOD(W) ->
            {Methods, Paths} = directive(Es, [], []),
            {{place(E), Methods, Paths}, [newlines(Words), space() | Guard]};
        _ -> {none, After}
    end.

-spec directive([element()], [atom()], [string()]) -> {[atom()], [string()]}.
directive([{atom, _, M} | T], Ms, []) when ?IS_METHOD(M) ->
    case T of
        [{',', _}, {atom, _, _} | _] -> directive(tl(T), [M | Ms], []);
        [{string, _, _} | _] -> directive(T, [M | Ms], []);
        [] -> {lists:reverse(Ms, [M]), []};
        [E | _] -> fail(place(E), "after a method goes a comma and another one, or the path as a text", [])
    end;
directive([{string, _, "/" ++ _ = Path} | T], Ms, Ps) ->
    case T of
        [{',', _}, {string, _, _} | _] -> directive(tl(T), Ms, [Path | Ps]);
        [] -> {Ms.reverse(), lists:reverse(Ps, [Path])};
        [E | _] -> fail(place(E), "after a path goes a comma and another one, or ->", [])
    end;
directive([{string, _, _} = E | _], _, _) -> fail(place(E), "a path begins with /", []);
directive([E | _], _, _) -> fail(place(E), "there is no method ~ts: it is one of ~ts", [text(E), lists:join(", ", [atom(M) || M <- ?METHODS])]).

-spec route_clause(route_clause(), [atom()]) -> [element()].
route_clause({Before, Args, none, Guard, Body}, _) -> Before ++ [Args | Guard] ++ Body;
route_clause({Before, {group, Open, Inside, Close} = Args, {At, Mine, _}, Guard, Body}, Methods) ->
    count(Inside) === 1 orelse fail(place(Args), "a function of a route has one argument, the request", []),
    fixed_method(Inside, Mine),
    Names = Mine.map(M -> ["<<\"", atom_to_list(M).string:uppercase(), "\">>"]),
    With = fun(Pattern) -> Before ++ [{group, Open, Pattern, Close}] end,
    Guarded = fun(Var) ->
        Test = {raw, ["(", lists:join(" orelse ", [[Var, " =:= ", N] || N <- Names]), ")"]},
        case lists:splitwith(E -> element(1, E) !== 'when', Guard) of
            {Space, []} -> Space ++ tokens(['when', space], At) ++ [Test, space()];
            {Space, [When | T]} -> Space ++ [When, space(), Test, token(',', At)] ++ T.flatmap(fun({';', _} = E) -> [E, space(), Test, token(',', At)]; (E) -> [E] end)
        end
    end,
    case {length(Mine) === length(Methods), Names, method_field(Inside)} of
        {true, _, _} -> Before ++ [Args | Guard] ++ Body;
        {_, _, {var, Var}} -> With(Inside) ++ Guarded(Var) ++ Body;
        {_, [One], _} -> With(with_method(Inside, One)) ++ Guard ++ Body;
        _ -> With(with_method(Inside, "Method@")) ++ Guarded("Method@") ++ Body
    end.

%% The variable that has the method in the pattern of a map.
-spec method_field([element()]) -> none | {var, string()}.
method_field([{'#', _}, {group, {'{', _}, Fields, _} | T]) ->
    case [atom_to_list(V) || F <- commas(Fields, []), [{atom, _, method}, {':=', _}, {var, _, V}] <- [plain(F)], V !== '_'] of
        [V | _] -> {var, V};
        [] -> method_field(T)
    end;
method_field([_ | T]) -> method_field(T);
method_field([]) -> none.

%% In the map that is written there, or beside a variable.
-spec with_method([element()], code()) -> [element()].
with_method(Inside, Value) ->
    case lists:splitwith(E -> element(1, E) !== '#', Inside) of
        {Before, [Hash, {group, {'{', _} = Open, Fields, Close} | T]} ->
            Before ++ [Hash, {group, Open, [{raw, ["method := ", Value, [", " || skip(Fields) !== []]]} | Fields], Close} | T];
        _ -> [{raw, ["#{method := ", Value, "} = "]} | Inside]
    end.

%% In two places, the method could be two: such a clause would never run.
-spec fixed_method([element()], [atom()]) -> ok.
fixed_method([{'#', _}, {group, {'{', _}, Fields, _} | T], Methods) ->
    [case plain(F) of
        [{atom, _, method}, {':=', _}, {var, _, _}] -> ok;
        [{atom, _, method} = E, {':=', _} | _] -> fail(place(E), "the method is already given by ~ts, after the arguments: take it out of the pattern", [lists:join(", ", [atom(M) || M <- Methods])]);
        _ -> ok
    end || F <- commas(Fields, [])],
    fixed_method(T, Methods);
fixed_method([_ | T], Methods) -> fixed_method(T, Methods);
fixed_method([], _) -> ok.

%% -------------------------------------------------------------------
%% -proto(packet, {version :: u8(), id = 0 :: u32(), _ :: bits(3), ...}).
%%
%% It is a record, and a layout that only exists here: <<P:packet/proto>>
%% and <<#packet{id = Id}/proto>> become the bit syntax that one would write.
%% A pattern takes from the bytes only the fields that it names. This is
%% done in the Tree, before everything else, and only in a module with protos.
%% -------------------------------------------------------------------

-type endian() :: big | little | native.
-type layout() :: {uint | int | float, Bits :: pos_integer(), endian()} | {bits, pos_integer()} | {proto, atom()}.
%% The default is a text, as it is also in the attribute that other modules read.
-type protos() :: #{atom() => [{Field :: atom(), Default :: none | string(), layout()}]}.

-spec protos([[element()]], file:filename()) -> [[element()]].
protos(Forms, File) ->
    Attributes = [{N, G} || F <- Forms, {N, _, G, _} <- [attribute(F)]],
    Own = lists:append([own_types(F) || F <- Forms]),
    Names = [N || {{N, _}, _} <- Own],
    Typed = [concrete(F, Names) || F <- Forms],
    case lists:keymember(proto, 1, Attributes) orelse lists:keymember(use_proto, 1, Attributes) of
        false -> Typed;
        true ->
            Used = lists:append([used_protos(G, File) || {use_proto, G} <- Attributes]),
            Mine = [declared(G, Own) || {proto, G} <- Attributes],
            Known = maps:from_list(Used ++ Mine),
            [layout_bits({proto, N}, Known, [], place(G)) || {proto, G} <- Attributes, {N, _} <- [declared(G, Own)]],
            [case attribute(F) of
                {module, _, _, _} -> lists:droplast(F) ++ [{raw, [about(P) || P <- Used ++ Mine]}, lists:last(F)];
                {proto, _, G, _} -> lists:takewhile(fun is_space/1, F) ++ proto_record(G, Own) ++ [lists:last(F)];
                {use_proto, _, G, _} -> [{raw, lists:join(". ", [record_text(P) || P <- used_protos(G, File)])}, newlines(lists:droplast(F)), lists:last(F)];
                {define, Before, {group, Open, Inside, Close}, After} -> Before ++ [{group, Open, expression(Inside, Known), Close} | After];
                _ -> case skip(F) of [{'-', _} | _] -> F; _ -> section(F, head, Known) end
            end || F <- Typed]
    end.

%% -type port() :: u16(): {{Name, Arguments}, What it is}.
-spec own_types([element()]) -> [{{atom(), arity()}, [element()]}].
own_types(Form) ->
    case skip(Form) of
        [{'-', _}, {atom, _, K}, _ | T] when K in [type, opaque, nominal] ->
            case skip(T) of
                [{atom, _, N}, {group, _, Args, _} | T1] -> [{{N, count(Args)}, plain(lists:droplast(T1))}];
                _ -> []
            end;
        _ -> []
    end.

%% The type of the fields, in what is for the compiler: u8() is 0..255.
-spec concrete([element()], Own :: [atom()]) -> [element()].
concrete(Form, Own) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {atom, _, record} = A, {group, Open, Inside, Close} | T] -> Space ++ [M, A, {group, Open, concrete_fields(Inside, Own), Close} | T];
        [{'-', _} = M, {atom, _, K} = A | T] when K in [spec, callback, type, opaque, nominal] ->
            {Before, T1} = lists:splitwith(E -> element(1, E) !== group, T),
            Space ++ [M, A | Before] ++ concrete_types(T1, Own);
        _ -> Form
    end.

-spec concrete_fields([element()], [atom()]) -> [element()].
concrete_fields([{group, {'{', _} = Open, Inside, Close} | T], Own) ->
    [{group, Open, with_commas(Inside, fun(Field) ->
        {Name, Type} = lists:splitwith(E -> element(1, E) !== '::', Field),
        Name ++ concrete_types(Type, Own)
    end), Close} | T];
concrete_fields([E | T], Own) -> [E | concrete_fields(T, Own)];
concrete_fields([], _) -> [].

-spec concrete_types([element()], [atom()]) -> [element()].
concrete_types([{':', _} = C, {atom, _, _} = N | T], Own) -> [C, N | concrete_types(T, Own)];
concrete_types([{atom, _, N} = A, {group, {'(', _}, Args, _} = G | T], Own) ->
    Layout = N in Own orelse N in [byte, float] ? none : number_layout(N, plain(Args), big),
    case Layout of
        none -> [A | concrete_types([G | T], Own)];
        _ -> [{raw, ["(", type_text(Layout), ")"]} | concrete_types(T, Own)]
    end;
concrete_types([{group, O, Inside, C} | T], Own) -> [{group, O, concrete_types(Inside, Own), C} | concrete_types(T, Own)];
concrete_types([E | T], Own) -> [E | concrete_types(T, Own)];
concrete_types([], _) -> [].

-spec number_layout(atom(), Args :: [element()], endian()) -> none | layout().
number_layout(bits, [{integer, _, N}], E) when N > 0, N =< 65536 -> {uint, N, N rem 8 === 0 ? E : big};
number_layout(byte, [], _) -> {uint, 8, big};
number_layout(float, [], E) -> {float, 64, E};
number_layout(T, Args, E) ->
    case {lists:keyfind(T, 1, [{u8, uint, 8}, {u16, uint, 16}, {u32, uint, 32}, {u64, uint, 64}, {i8, int, 8}, {i16, int, 16}, {i32, int, 32}, {i64, int, 64}, {f32, float, 32}, {f64, float, 64}]), Args} of
        {{_, K, N}, []} -> {K, N, N === 8 ? big : E};
        {{_, K, N}, [{atom, _, E1}]} when N > 8, E1 in [big, little, native] -> {K, N, E1};
        _ -> none
    end.

-spec type_text(layout()) -> string().
type_text({uint, N, _}) -> "0.." ++ integer_to_list(1 bsl N - 1);
type_text({int, N, _}) -> lists:concat([-(1 bsl (N - 1)), "..", 1 bsl (N - 1) - 1]);
type_text({float, _, _}) -> "float()";
type_text({bits, N}) -> lists:concat(["<<_:", N, ">>"]);
type_text({proto, N}) -> lists:flatten(["#", atom(N), "{}"]).

%% {Name, Fields} of the value of a -proto.
-spec declared(element(), [{{atom(), arity()}, [element()]}]) -> {atom(), [{atom(), none | string(), layout()}]}.
declared({group, _, Inside, _} = G, Own) ->
    case [strip(P) || P <- commas(Inside, [])] of
        [[{atom, _, Name}], [{group, {'{', _}, Fields, _}] | Endian] ->
            E = case Endian of
                [] -> big;
                [[{atom, _, E0}]] when E0 in [big, little, native] -> E0;
                _ -> fail(place(G), "after the fields of a -proto there may be only big, little or native", [])
            end,
            skip(Fields) !== [] orelse fail(place(G), "a -proto needs a field", []),
            Made = [declared_field(F, E, Own, place(G)) || F <- commas(Fields, [])],
            Named = [N || {N, _, _} <- Made, N !== '_'],
            Named -- lists:usort(Named) === [] orelse fail(place(G), "the field ~ts is there twice", [atom(hd(Named -- lists:usort(Named)))]),
            {Name, Made};
        _ -> fail(place(G), "-proto is written as -proto(name, {field :: u8(), ...})", [])
    end.

-spec declared_field([element()], endian(), [{{atom(), arity()}, [element()]}], place()) -> {atom(), none | string(), layout()}.
declared_field(Field, E, Own, At0) ->
    At = case strip(Field) of [First | _] -> place(First); [] -> At0 end,
    {Left, Right} = lists:splitwith(X -> element(1, X) !== '::', Field),
    Right !== [] orelse fail(At, "a field of a -proto needs its type: field :: u8()", []),
    Layout = layout(plain(tl(Right)), E, Own, [], At),
    case strip(Left) of
        [{var, _, '_'}] -> {'_', none, Layout};
        [{atom, _, N}] -> {N, none, Layout};
        [{atom, _, N} | T] ->
            case skip(T) of
                [{'=', _} | V] when V !== [] -> {N, one_line(strip(V)), Layout};
                _ -> fail(At, "a field of a -proto is written as field = Default :: u8()", [])
            end;
        _ -> fail(At, "a field of a -proto is written as field = Default :: u8()", [])
    end.

%% The text without its comments and ends of line.
-spec one_line([element()]) -> string().
one_line(Es) ->
    Es.flatmap(fun
        ({group, Open, Inside, Close}) -> lists:flatten([text(Open), one_line(Inside), text(Close)]);
        (E) -> is_space(E) ? " " : lists:flatten(text(E))
    end).

-spec layout([element()], endian(), [{{atom(), arity()}, [element()]}], Seen :: [atom()], place()) -> layout().
layout([{'<<', _}, {var, _, '_'}, {':', _}, {integer, _, N}, {'>>', _}], _, _, _, _) when N > 0 -> {bits, N};
layout([{'#', _}, {atom, _, N}, {'{', _}, {'}', _}], _, _, _, _) -> {proto, N};
layout([{atom, _, N}, {'(', _} | Args] = Type, E, Own, Seen, At) ->
    case {lists:keyfind({N, 0}, 1, Own), number_layout(N, lists:droplast(Args), E)} of
        {{_, [{'::', _} | Same]}, _} when length(Args) === 1 -> N in Seen ? variable_size(Type, At) : layout(Same, E, Own, [N | Seen], At);
        {_, none} -> variable_size(Type, At);
        {_, Layout} -> Layout
    end;
layout(Type, _, _, _, At) -> variable_size(Type, At).

-spec variable_size([element()], place()) -> no_return().
variable_size(Type, At) -> fail(At, "~ts has no fixed size: a -proto has u8() to u64(), i8() to i64(), f32(), f64(), bits(N), <<_:N>> and #other_proto{}", [[text(T) || T <- Type]]).

-spec layout_bits(layout(), protos(), Seen :: [atom()], place()) -> pos_integer().
layout_bits({_, N, _}, _, _, _) -> N;
layout_bits({bits, N}, _, _, _) -> N;
layout_bits({proto, P}, Known, Seen, At) ->
    P in Seen andalso fail(At, "~ts has itself inside", [atom(P)]),
    lists:sum([layout_bits(L, Known, [P | Seen], At) || {_, _, L} <- fields(P, Known, At)]).

-spec fields(atom(), protos(), place()) -> [{atom(), none | string(), layout()}].
fields(P, Known, At) -> case Known of #{P := Fields} -> Fields; _ -> fail(At, "there is no -proto(~ts, ...)", [atom(P)]) end.

%% The record in the place of the proto. Each field stays in its line, for the errors of the compiler.
-spec proto_record(element(), [{{atom(), arity()}, [element()]}]) -> [element()].
proto_record({group, _, Inside, _} = G, Own) ->
    {_, Made} = declared(G, Own),
    [NamePart, FieldsPart | _] = commas(Inside, []),
    {Space, [{group, _, Fields, _} | _]} = lists:splitwith(fun is_space/1, FieldsPart),
    {Code, _} = lists:mapfoldl(fun
        ({Field, {'_', _, _}}, Comma) -> {[newlines(Field)], Comma};
        ({Field, {_, _, Layout}}, Comma) ->
            {Left, Right} = lists:splitwith(X -> element(1, X) !== '::', Field),
            {[{raw, Comma} | Left] ++ [{raw, [":: ", type_text(Layout)]}, newlines(Right)], ","}
    end, "", lists:zip(commas(Fields, []), Made)),
    Head = [{raw, "-record("} | NamePart] ++ [{raw, ","} | Space] ++ [{raw, "{"} | lists:append(Code)] ++ [{raw, "})"}],
    Lost = lines(lists:flatten(text(G))) - lines(lists:flatten([text(E) || E <- Head])),
    Head ++ [{raw, lists:duplicate(Lost, $\n)}].

-spec record_text({atom(), [{atom(), none | string(), layout()}]}) -> code().
record_text({Name, Fields}) ->
    ["-record(", atom(Name), ", {", lists:join(", ", [[atom(N), [[" = ", D] || D !== none], " :: ", type_text(L)] || {N, D, L} <- Fields, N !== '_']), "})"].

%% After -module: what other modules read; and a record that is only used in /proto is not one without use.
-spec about({atom(), term()}) -> code().
about({Name, _} = P) -> [". -compile({nowarn_unused_record, ", atom(Name), "}). -kylix_proto(", io_lib:format("~0tp", [P]), ")"].

-spec newlines([element()]) -> element().
newlines(Es) -> {white_space, erl_anno:set_text(lists:duplicate(lines(lists:flatten([text(E) || E <- Es])), $\n), erl_anno:new({1, 1})), ""}.

%% -use_proto([a, b]): the protos of a.ks, beside this file, or of an installed module.
-spec used_protos(element(), file:filename()) -> [{atom(), [{atom(), none | string(), layout()}]}].
used_protos(G, File) -> lists:append([module_protos(M, filename:dirname(File), place(G)) || M <- case value(G) of L when is_list(L) -> L; M -> [M] end]).

-spec module_protos(term(), file:filename(), place()) -> [{atom(), [{atom(), none | string(), layout()}]}].
module_protos(M, Dir, At) ->
    is_atom(M) orelse fail(At, "-use_proto takes names of modules: ~tp", [M]),
    Found = case file:read_file(filename:join(Dir, atom_to_list(M) ++ ".ks")) of
        {ok, B} ->
            Forms = case scan(grammar(unicode:characters_to_list(B))) of {ok, Tokens} -> [tree(F) || F <- forms(Tokens, [])]; _ -> [] end,
            Own = Forms.flatmap(fun own_types/1),
            [declared(G, Own) || F <- Forms, {proto, _, G, _} <- [attribute(F)]];
        _ ->
            case code:ensure_loaded(M) of
                {module, _} -> [P || {kylix_proto, Ps} <- M:module_info(attributes), P <- is_list(Ps) ? Ps : [Ps]];
                _ -> fail(At, "there is no ~ts.ks in ~ts, and no module with this name", [M, Dir])
            end
    end,
    Found !== [] orelse fail(At, "~ts has no -proto", [M]),
    Found.

%% A variable that is a whole proto, and its value. Used: in the pattern itself or in the guard, where the value goes in its place.
-type whole() :: {atom(), [element()], place(), Used :: boolean()}.

%% Each part between commas, with the commas that were there.
-spec with_commas([element()], fun(([element()]) -> [element()])) -> [element()].
with_commas(Es, F) ->
    case lists:splitwith(E -> element(1, E) !== ',', Es) of
        {L, [Comma | T]} -> F(L) ++ [Comma | with_commas(T, F)];
        {L, []} -> F(L)
    end.

%% Clauses and bodies. A whole proto in a pattern is made at the beginning of the body: P = {packet, P@@1, P@@2}.
%% In a guard its value is written there.
-spec section([element()], head | body, protos()) -> [element()].
section([], _, _) -> [];
section(Es, head, Known) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | T]} ->
            {Head1, Wholes} = head(Head, Known),
            [Arrow1 | Body] = [Arrow | section(T, body, Known)],
            Head1 ++ [Arrow1 | makes(Wholes, place(Arrow))] ++ Body;
        {_, []} -> expression(Es, Known)
    end;
section(Es, body, Known) ->
    {Body, Rest} = statements(Es, []),
    statement_list(Body, Known) ++ case Rest of
        [] -> [];
        [{dot, _} = Dot | T] -> [Dot | T];
        [E | T] ->
            IsBody = element(1, E) === 'after' andalso not lists:keymember('->', 1, T),
            [E | section(T, IsBody ? body : head, Known)]
    end.

-spec statements([element()], Acc :: [element()]) -> {[element()], [element()]}.
statements([{K, _} | _] = Es, Acc) when K in [';', dot, 'of', 'after', 'else'] -> {Acc.reverse(), Es};
statements([{atom, _, 'else'} | _] = Es, Acc) -> {Acc.reverse(), Es};
statements([{'catch', _} = E | T] = Es, Acc) ->
    case skip(Acc) of [Last | _] -> ends(Last) ? {Acc.reverse(), Es} : statements(T, [E | Acc]); [] -> statements(T, [E | Acc]) end;
statements([E | T], Acc) -> statements(T, [E | Acc]);
statements([], Acc) -> {Acc.reverse(), []}.

-spec statement_list([element()], protos()) -> [element()].
statement_list(Es, Known) ->
    case lists:splitwith(E -> element(1, E) !== ',', Es) of
        {L, [Comma | T]} ->
            {L1, Wholes} = statement(L, Known),
            L1 ++ [Comma] ++ makes(Wholes, place(Comma)) ++ statement_list(T, Known);
        {L, []} ->
            {L1, Wholes} = statement(L, Known),
            Wholes === [] orelse unplaced(Wholes),
            L1
    end.

-spec unplaced([whole()]) -> no_return().
unplaced([{V, _, At, _} | _]) -> fail(At, "~ts is made after this match: it has to be a step of a body, with something after it, or the head of a clause", [V]).

%% Pattern = Expression
-spec statement([element()], protos()) -> {[element()], [whole()]}.
statement(Es, Known) ->
    case lists:splitwith(E -> element(1, E) not in ['=', '?='], Es) of
        {Pattern, [Sign | T]} ->
            {P1, W1} = pattern(Pattern, Known),
            {T1, W2} = statement(T, Known),
            {P1 ++ [Sign | T1], W1 ++ W2};
        {_, []} -> {expression(Es, Known), []}
    end.

-spec makes([whole()], place()) -> [element()].
makes(Wholes, At) -> lists:append([[space(), token({var, V}, At), space(), token('=', At), space() | Value] ++ [token(',', At)] ++ (Used ? tokens([space, {var, '_'}, space, '=', space, {var, V}, ','], At) : []) || {V, Value, _, Used} <- Wholes]).

-spec head([element()], protos()) -> {[element()], [whole()]}.
head(Es, Known) ->
    {Pattern, Guard} = lists:splitwith(E -> element(1, E) !== 'when', Es),
    {P1, Wholes} = pattern(Pattern, Known),
    [others(V, plain(Pattern)) === 1 orelse fail(At, "~ts is there twice: compare it in a guard", [V]) || {V, _, At, _} <- Wholes],
    {P1 ++ in_guard(expression(Guard, Known), Wholes, Known), used(Guard, Wholes)}.

-spec used([element()], [whole()]) -> [whole()].
used(Es, Wholes) -> Vars = [V || {var, _, V} <- plain(Es)], [{V, Value, At, Used orelse V in Vars} || {V, Value, At, Used} <- Wholes].

%% How many times the variable is there by itself, and not as Variable#name.field.
-spec others(atom(), [element()]) -> non_neg_integer().
others(V, [{var, _, V}, {'#', _} | T]) -> others(V, T);
others(V, [{var, _, V} | T]) -> 1 + others(V, T);
others(V, [_ | T]) -> others(V, T);
others(_, []) -> 0.

%% Where the variable is not there yet: P#packet.id is the variable of the field.
-spec in_guard([element()], [whole()], protos()) -> [element()].
in_guard(Es, [], _) -> Es;
in_guard([{var, _, V} = E | T] = Es, Wholes, Known) ->
    case {lists:keyfind(V, 1, Wholes), T} of
        {false, _} -> [E | in_guard(T, Wholes, Known)];
        {{_, [{group, _, Values, _}], At, _}, [{'#', _}, {atom, _, P}, {'.', _}, {atom, _, N} | T1]} when is_map_key(P, Known) ->
            Names = [P | [F || {F, _, _} <- fields(P, Known, At), F !== '_']],
            case [X || {F, X} <- Names.zip(commas(Values, [])), F === N] of
                [Value] when N !== P -> Value ++ in_guard(T1, Wholes, Known);
                _ -> fail(place(hd(Es)), "~ts has no field ~ts", [atom(P), atom(N)])
            end;
        {{_, Value, _, _}, _} -> Value ++ in_guard(T, Wholes, Known)
    end;
in_guard([{group, O, Inside, C} | T], Wholes, Known) -> [{group, O, in_guard(Inside, Wholes, Known), C} | in_guard(T, Wholes, Known)];
in_guard([E | T], Wholes, Known) -> [E | in_guard(T, Wholes, Known)];
in_guard([], _, _) -> [].


-spec expression([element()], protos()) -> [element()].
expression([{atom, _, proto_info} = E, {group, {'(', _}, Args, _} = G | T], Known) ->
    case plain(Args) of
        [{atom, _, What}, {',', _}, {atom, _, P}] when What in [size, bits, fields] -> [info(What, P, Known, place(E)) | expression(T, Known)];
        _ -> [E | expression([G | T], Known)]
    end;
expression([{':', _} = C, {atom, _, N} = F | T], Known) when N !== proto_info -> [C, F | expression(T, Known)];
expression([{group, {O, _} = Open, Inside, Close} | T], Known) ->
    New = if
        O === 'begin'; O === 'case'; O === 'try'; O === 'maybe' -> section(Inside, body, Known);
        O === 'fun'; O === 'receive'; O === 'if' -> section(Inside, head, Known);
        true ->
            case {lists:keymember('||', 1, Inside), query(Inside)} of
                {true, _} -> comprehension_protos(Inside, Known);
                {_, true} -> query_protos(Inside, Known);
                _ when O === '<<' -> {New1, []} = segments(Inside, false, Known), New1;
                _ -> with_commas(Inside, fun(E) -> argument(E, Known) end)
            end
    end,
    %% A word that erl_scan gives as an atom in some versions.
    [{group, Open, element(1, Open) === atom ? section(Inside, body, Known) : New, Close} | expression(T, Known)];
expression([E | T], Known) -> [E | expression(T, Known)];
expression([], _) -> [].

%% X -> Expression, or a value.
-spec argument([element()], protos()) -> [element()].
argument(Es, Known) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | Body]} ->
            {Head1, Wholes} = head(Head, Known),
            Body1 = expression(Body, Known),
            At = place(Arrow),
            Head1 ++ [Arrow | Wholes === [] ? Body1 : [space(), {group, token('begin', At), makes(Wholes, At) ++ Body1 ++ [space()], token('end', At)}]];
        {_, []} ->
            {Es1, Wholes} = statement(Es, Known),
            Wholes === [] orelse unplaced(Wholes),
            Es1
    end.

%% [P || <<P:packet/proto>> <= B]: after the generator, P <- [{packet, ...}].
-spec comprehension_protos([element()], protos()) -> [element()].
comprehension_protos(Inside, Known) ->
    {Made, [Bars | Parts]} = lists:splitwith(E -> element(1, E) !== '||', Inside),
    with_commas(Made, fun(E) -> expression(E, Known) end) ++ [Bars | with_commas(Parts, fun(Part) ->
        {Part1, Wholes} = generators(Part, Known),
        At = place(Bars),
        Part1 ++ lists:append([tokens([',', space, {var, V}, space, '<-', space], At) ++ [{group, token('[', At), Value, token(']', At)}] ++ (Used ? tokens([',', space, {var, V}, space, '=:=', space, {var, V}], At) : []) || {V, Value, _, Used} <- Wholes])
    end)].

-spec generators([element()], protos()) -> {[element()], [whole()]}.
generators(Es, Known) ->
    case lists:splitwith(E -> element(1, E) not in ['<-', '<=', '<:-', '<:='], Es) of
        {Pattern, [Arrow | T]} ->
            {P1, W1} = pattern(Pattern, Known),
            {List, More} = lists:splitwith(E -> element(1, E) !== '&&', T),
            {More1, W2} = case More of [] -> {[], []}; [And | T1] -> {M, W} = generators(T1, Known), {[And | M], W} end,
            {P1 ++ [Arrow | expression(List, Known)] ++ More1, W1 ++ W2};
        {_, []} -> {expression(Es, Known), []}
    end.

%% from Pattern in List
-spec query_protos([element()], protos()) -> [element()].
query_protos(Es, Known) ->
    case lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === from), Es) of
        {Before, [From | T]} ->
            {Pattern, Rest} = lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === in), T),
            {P1, Wholes} = pattern(Pattern, Known),
            Wholes === [] orelse unplaced(Wholes),
            expression(Before, Known) ++ [From | P1] ++ query_protos(Rest, Known);
        {_, []} -> expression(Es, Known)
    end.

-spec pattern([element()], protos()) -> {[element()], [whole()]}.
pattern(Es, Known) ->
    {New, Wholes} = lists:unzip([case E of
        {group, {'<<', _} = Open, Inside, Close} -> {In, W} = segments(Inside, true, Known), {{group, Open, In, Close}, W};
        {group, Open, Inside, Close} -> {In, W} = pattern(Inside, Known), {{group, Open, In, Close}, W};
        _ -> {E, []}
    end || E <- Es]),
    {expression_info(New, Known), lists:append(Wholes)}.

%% proto_info(size, packet) is a number in a pattern too.
-spec expression_info([element()], protos()) -> [element()].
expression_info(Es, Known) -> lists:any(E -> element(1, E) === atom andalso element(3, E) === proto_info, Es) ? expression(Es, Known) : Es.

-spec info(size | bits | fields, atom(), protos(), place()) -> element().
info(What, P, Known, At) ->
    Bits = layout_bits({proto, P}, Known, [], At),
    case What of
        bits -> token({integer, Bits}, At);
        size ->
            Bits rem 8 === 0 orelse fail(At, "~ts has ~w bits, that are not whole bytes: use bits", [atom(P), Bits]),
            token({integer, Bits div 8}, At);
        fields ->
            {Fields, _} = lists:mapfoldl(({N, _, L}, Offset) -> {{N, Offset, layout_bits(L, Known, [], At)}, Offset + layout_bits(L, Known, [], At)}, 0, fields(P, Known, At)),
            Text = [["{", atom(N), ", ", integer_to_list(O), ", ", integer_to_list(B), "}"] || {N, O, B} <- Fields, N !== '_'],
            {group, token('[', At), code_tokens(lists:flatten(lists:join(", ", Text)), At), token(']', At)}
    end.

%% Of a text, all in one place.
-spec code_tokens(string(), place()) -> [element()].
code_tokens(Text, At) ->
    {ok, Tokens, _} = erl_scan:string(Text, At, [text, return]),
    tree([setelement(2, T, erl_anno:set_text(text(T), erl_anno:new(At))) || T <- Tokens]).

%% The parts of << >>. Many ignored bits together are one part.
-spec segments([element()], IsPattern :: boolean(), protos()) -> {[element()], [whole()]}.
segments(Inside, IsPattern, Known) ->
    Parts = [segment(P, IsPattern, Known) || P <- commas(Inside, [])],
    case Parts.any(P -> element(1, P) === proto) of
        false when IsPattern -> pattern_values(Inside, Known);
        false -> {with_commas(Inside, fun(E) -> expression(E, Known) end), []};
        true ->
            At = place(hd(Inside)),
            All = lists:append([case P of {proto, L, _} -> L; {other, Es} -> [Es] end || P <- Parts]),
            Text = lists:append(lists:join(tokens([',', space], At), one_skip(All, At))),
            Lost = lines(lists:flatten([text(E) || E <- Inside])) - lines(lists:flatten([text(E) || E <- Text])),
            Wholes = lists:append([W || {proto, _, W} <- Parts]),
            {in_guard(Text, Wholes, Known) ++ [newlines([{raw, lists:duplicate(Lost, $\n)}])], used(Text, Wholes)}
    end.

-spec pattern_values([element()], protos()) -> {[element()], [whole()]}.
pattern_values(Inside, Known) -> {with_commas(Inside, fun(E) -> expression_info(E, Known) end), []}.

-spec one_skip([{skip, pos_integer()} | [element()]], place()) -> [[element()]].
one_skip([{skip, A}, {skip, B} | T], At) -> one_skip([{skip, A + B} | T], At);
one_skip([{skip, N} | T], At) -> [tokens([{var, '_'}, ':', {integer, N}], At) | one_skip(T, At)];
one_skip([Es | T], At) -> [Es | one_skip(T, At)];
one_skip([], _) -> [].

-spec segment([element()], boolean(), protos()) -> {other, [element()]} | {proto, [{skip, pos_integer()} | [element()]], [whole()]}.
segment(Part, IsPattern, Known) ->
    case strip(Part).reverse() of
        [{atom, At0, proto}, {'/', _} | T] ->
            At = erl_scan:location({atom, At0, proto}),
            case strip(T.reverse()) of
                [{'#', _}, {atom, _, P}, {group, {'{', _}, Fields, _}] when IsPattern -> pattern_fields(P, given(Fields, P, Known, At), Known, At);
                [{'#', _}, {atom, _, P}, {group, {'{', _}, Fields, _}] -> {proto, made(P, given(Fields, P, Known, At), none, Known, At), []};
                [{var, _, _} = V, {'#', _}, {atom, _, P}, {group, {'{', _}, Fields, _}] when not IsPattern -> {proto, made(P, given(Fields, P, Known, At), [V], Known, At), []};
                [{var, _, '_'}, {':', _}, {atom, _, P}] when IsPattern -> {proto, [{skip, layout_bits({proto, P}, Known, [], At)}], []};
                [{var, _, V}, {':', _}, {atom, _, P}] when IsPattern ->
                    {Parts, Value} = whole(P, atom_to_list(V), Known, At),
                    {proto, Parts, [{V, Value, At, false}]};
                [{var, _, V} = E, {':', _}, {atom, _, P}] when V !== '_' -> {proto, made(P, #{}, [E], Known, At), []};
                _ -> fail(At, "/proto comes after Variable:name or #name{...}", [])
            end;
        _ -> {other, IsPattern ? expression_info(Part, Known) : expression(Part, Known)}
    end.

%% The fields that are written in #packet{...}
-spec given([element()], atom(), protos(), place()) -> #{atom() => [element()]}.
given(Es, P, Known, At) ->
    Fields = [N || {N, _, _} <- fields(P, Known, At)],
    lists:foldl(fun(E, Acc) ->
        {Left, Right} = lists:splitwith(X -> element(1, X) !== '=', E),
        case {strip(Left), Right} of
            {[{atom, _, N}], [_ | V]} ->
                N in Fields orelse fail(place(hd(strip(Left))), "~ts has no field ~ts", [atom(P), atom(N)]),
                is_map_key(N, Acc) andalso fail(place(hd(strip(Left))), "the field ~ts is there twice", [atom(N)]),
                strip(V) !== [] orelse fail(At, "the field ~ts has no value", [atom(N)]),
                Acc#{N => strip(V)};
            _ -> fail(At, "in /proto, the fields are written as #~ts{field = Value}", [atom(P)])
        end
    end, #{}, skip(Es) === [] ? [] : commas(Es, [])).

-spec pattern_fields(atom(), #{atom() => [element()]}, protos(), place()) -> {proto, [{skip, pos_integer()} | [element()]], [whole()]}.
pattern_fields(P, Given, Known, At) ->
    {Parts, Wholes} = lists:unzip([case {Given, L} of
        {#{N := [{var, _, '_'}]}, _} -> {[{skip, layout_bits(L, Known, [], At)}], []};
        {#{N := [{'#', _}, {atom, _, P1}, {group, {'{', _}, Fields, _}]}, {proto, P1}} -> {proto, Ps, Ws} = pattern_fields(P1, given(Fields, P1, Known, At), Known, At), {Ps, Ws};
        {#{N := [{var, _, V}]}, {proto, P1}} -> {Ps, Value} = whole(P1, atom_to_list(V), Known, At), {Ps, [{V, Value, At, false}]};
        {#{N := _}, {proto, P1}} -> fail(At, "~ts is a variable or #~ts{...}", [atom(N), atom(P1)]);
        {#{N := V}, _} -> literal(V, L, P, N, At), {[sized(expression(V, Known), L, At)], []};
        _ -> {[{skip, layout_bits(L, Known, [], At)}], []}
    end || {N, _, L} <- fields(P, Known, At)]),
    {proto, lists:append(Parts), lists:append(Wholes)}.

%% The parts with a variable for each field, and the record of them.
-spec whole(atom(), string(), protos(), place()) -> {[{skip, pos_integer()} | [element()]], [element()]}.
whole(P, Prefix, Known, At) ->
    {Parts, Values} = lists:unzip([case L of
        _ when N === '_' -> {[{skip, layout_bits(L, Known, [], At)}], []};
        {proto, P1} -> {Ps, V} = whole(P1, lists:concat([Prefix, "@@", I]), Known, At), {Ps, [V]};
        _ -> Var = token({var, list_to_atom(lists:concat([Prefix, "@@", I]))}, At), {[sized([Var], L, At)], [[Var]]}
    end || {I, {N, _, L}} <- lists:enumerate(fields(P, Known, At))]),
    {lists:append(Parts), [{group, token('{', At), lists:append(lists:join(tokens([',', space], At), [[token({atom, P}, At)] | lists:append(Values)])), token('}', At)}]}.

%% What is written: the values that are given, and then the ones of Base, a record, or the defaults.
-spec made(atom(), #{atom() => [element()]}, Base :: none | [element()], protos(), place()) -> [[element()]].
made(P, Given, Base, Known, At) ->
    lists:append([begin
        Value = case Given of
            #{N := V} -> V;
            _ when N === '_' -> [];
            _ when Base !== none -> Base ++ [token('#', At), token({atom, P}, At), token('.', At), token({atom, N}, At)];
            _ when D !== none -> case code_tokens(D, At) of [{'#', _} | _] = Es -> [E || E <- Es, not is_space(E)]; Es -> Es end;
            _ -> fail(At, "the field ~ts of ~ts has no value, and no default", [atom(N), atom(P)])
        end,
        case {Value, L} of
            {[], _} -> [tokens([{integer, 0}, ':', {integer, layout_bits(L, Known, [], At)}], At)];
            {[{'#', _}, {atom, _, P1}, {group, {'{', _}, Fields, _}], {proto, P1}} -> made(P1, given(Fields, P1, Known, At), none, Known, At);
            {_, {proto, P1}} ->
                case Value.reverse() of
                    [{group, {'{', _}, Fields, _}, {atom, _, P1}, {'#', _} | B] -> made(P1, given(Fields, P1, Known, At), simple(B.reverse(), N, At), Known, At);
                    _ -> made(P1, #{}, simple(Value, N, At), Known, At)
                end;
            _ ->
                literal(Value, L, P, N, At)
                    ? [sized(Value, L, At)]
                    : [sized(checked(expression(Value, Known), L, P, N, At), L, At)]
        end
    end || {N, D, L} <- fields(P, Known, At)]).

%% It is written once for each field, so it is a variable, or a field of one.
-spec simple([element()], atom(), place()) -> [element()].
simple([{var, _, _} = V], _, _) -> [V];
simple([{var, _, _} | T] = Es, N, At) ->
    lists:all(E -> element(1, E) in ['#', '.', atom], T) orelse simple([], N, At),
    [{group, token('(', At), Es, token(')', At)}];
simple([{group, {'(', _}, Inside, _} | T], N, At) -> simple(strip(Inside) ++ T, N, At);
simple(_, N, At) -> fail(At, "~ts is another proto: put its value in a variable, or write its fields", [atom(N)]).

%% A number that is written there is checked now.
-spec literal([element()], layout(), atom(), atom(), place()) -> boolean().
literal(Value, {K, Bits, _}, P, N, At) when K === uint; K === int ->
    Number = case Value of
        [{T, _, V}] when T === integer; T === char -> V;
        [{'-', _}, {integer, _, V}] -> -V;
        [{T, _, _}] when T in [float, atom, string] -> wrong;
        _ -> none
    end,
    {Min, Max} = K === uint ? {0, 1 bsl Bits - 1} : {-(1 bsl (Bits - 1)), 1 bsl (Bits - 1) - 1},
    Number === none orelse is_integer(Number) andalso Number >= Min andalso Number =< Max
        orelse fail(At, "~ts does not fit in ~ts of ~ts, that is ~w..~w", [[text(V) || V <- Value], atom(N), atom(P), Min, Max]),
    Number !== none;
literal(_, _, _, _, _) -> false.

%% The value, or an error: case Value of V when is_integer(V), V >= 0, V =< 255 -> V; V -> error(...) end. It is written in
%% its place, and not in a function: most of what is written to a socket is this. The name of the variable has the place.
-spec checked([element()], layout(), atom(), atom(), place()) -> [element()].
checked(Value, Layout, P, N, At = {Line, Column}) ->
    V = lists:concat(["Proto@", Line, "@", Column, "@"]) ++ [case C in $a..$z orelse C in $A..$Z orelse C in $0..$9 orelse C === $_ of true -> C; false -> $@ end || C <- lists:concat([P, "@", N])],
    Test = case Layout of
        {uint, Bits, _} -> ["is_integer(", V, "), ", V, " >= 0, ", V, " =< ", integer_to_list(1 bsl Bits - 1)];
        {int, Bits, _} -> ["is_integer(", V, "), ", V, " >= -", integer_to_list(1 bsl (Bits - 1)), ", ", V, " =< ", integer_to_list(1 bsl (Bits - 1) - 1)];
        {float, Bits, _} -> Max = Bits === 32 ? "3.4028235677973362e38" : "1.7976931348623157e308", ["is_number(", V, "), ", V, " >= -", Max, ", ", V, " =< ", Max];
        {bits, Bits} -> ["bit_size(", V, ") =:= ", integer_to_list(Bits)]
    end,
    Clauses = code_tokens(lists:flatten(["of ", V, " when ", Test, " -> ", V, "; ", V, " -> erlang:error({badproto, ", atom(P), ", ", atom(N), ", ", V, "})"]), At),
    [{group, token('case', At), [space() | Value] ++ [space() | Clauses] ++ [space()], token('end', At)}].

-spec sized([element()], layout(), place()) -> [element()].
sized(Value, Layout, At) ->
    Value1 = case Value of [_] -> Value; [{'-', _}, {integer, _, _}] -> Value; _ -> [{group, token('(', At), Value, token(')', At)}] end,
    {Bits, Types} = case Layout of
        {uint, N, E} -> {N, [E]};
        {int, N, E} -> {N, [signed, E]};
        {float, N, E} -> {N, [float, E]};
        {bits, N} -> {N, [bitstring]}
    end,
    Value1 ++ tokens([':', {integer, Bits}], At) ++ case Types -- [big] of
        [] -> [];
        Ts -> [token('/', At) | lists:join(token('-', At), [token({atom, T}, At) || T <- Ts])]
    end.

%% -------------------------------------------------------------------
%% X in 1..10   X not in [a, b]   Cond ? A : B   #{a, b}   f(X, Y ?= 1)
%%
%% These join more than the two values at their sides, so they become
%% Erlang in the Tree, before anything else. A level of the tree is cut where
%% an expression ends; then ? and :, that join least; then the comparisons,
%% in, and the ranges.
%% -------------------------------------------------------------------

-define(ENDS, [',', ';', '->', '=', '=>', ':=', '|', '||', '&&', '<-', '<=', '<:-', '<:=', 'when', 'of', 'after', 'catch', 'else', '!', '::', '?=', dot]).
-define(COMPARE, ['andalso', 'orelse', 'and', 'or', 'xor', 'not', '=:=', '=/=', '==', '/=', '<', '>', '=<', '>=']).

%% An attribute stays: there 1..10 is a type. In a macro it may be one too.
-spec infix([element()]) -> [element()].
infix(Form) ->
    case attribute(Form) of
        {define, Before, {group, Open, Inside, Close}, After} -> Before ++ [{group, Open, level(Inside, false, define), Close} | After];
        _ -> case skip(Form) of [{'-', _} | _] -> Form; _ -> level(defers(Form, []), false, code) end
    end.

%% Guard: whether it is in one, where only some of Erlang is allowed.
-spec level([element()], Guard :: boolean(), where()) -> [element()].
level(Es, Guard, Where) -> level(Es, [], Guard, Where).

-spec level([element()], Acc :: [element()], Guard :: boolean(), where()) -> [element()].
level([], Acc, Guard, Where) -> choice(Acc.reverse(), Guard, Where);
level([{K, _} = E | T], Acc, Guard, Where) ->
    case lists:member(K, ?ENDS) of
        true ->
            Next = case K of 'when' -> true; '->' -> false; ';' when Where === 'if' -> true; _ -> Guard end,
            choice(Acc.reverse(), Guard, Where) ++ [E | level(T, [], Next, Where)];
        false -> level(T, [E | Acc], Guard, Where)
    end;
%% The else of a maybe is an atom in some versions of Erlang.
level([{atom, _, 'else'} = E | T], [_ | _] = Acc, Guard, Where) -> choice(Acc.reverse(), Guard, Where) ++ [E | level(T, [], Guard, Where)];
level([E | T], Acc, Guard, Where) -> level(T, [E | Acc], Guard, Where).

-spec deep([element()], Guard :: boolean(), where()) -> [element()].
deep([{'#', _} = H, {group, {'{', _}, Inside, _} = G | T], Guard, Where) ->
    G1 = is_set(Inside) ? set(G) : G,
    [H | deep([G1 | T], Guard, Where)];
deep([{group, {O, _} = Open, Inside, Close} | T], Guard, Where) ->
    Where1 = case Where of define -> define; _ when O === 'if' -> 'if'; _ -> code end,
    New = case query(Inside) of
        true ->
            {Space, [From | Rest]} = lists:splitwith(fun is_space/1, Inside),
            [{_, _, First} | Clauses] = clauses(Rest, from, place(From), [], false),
            Space ++ [From | First] ++ lists:append([[token(W, At) | level(Es, false, Where1)] || {W, At, Es} <- Clauses]);
        false when Where1 !== define, O !== '(', O !== '[', O !== '{', O !== '<<' -> level(defers(Inside, []), Guard orelse O === 'if', Where1);
        false -> level(Inside, Guard, Where1)
    end,
    [{group, Open, New, Close} | deep(T, Guard, Where)];
deep([E | T], Guard, Where) -> [E | deep(T, Guard, Where)];
deep([], _, _) -> [].

%% With a space at each side: "a" ?B is a text and a macro, and a:b() a function of a module.
-spec choice([element()], Guard :: boolean(), where()) -> [element()].
choice(Es, Guard, Where) ->
    case mark('?', Es, 0) of
        none -> compare(Es, [], Guard, Where);
        {Cond, At, T} ->
            Guard andalso fail(At, "? is not for guards: use andalso and orelse", []),
            case mark(':', T, 0) of
                none -> fail(At, "? needs its :, with a space at each side: Condition ? A : B", []);
                {A, _, B} ->
                    [skip(X) !== [] orelse fail(At, "a value is missing: Condition ? A : B", []) || X <- [Cond, A, B]],
                    {Before, Cond1} = lists:splitwith(fun is_space/1, Cond),
                    {After, B1} = lists:splitwith(fun is_space/1, B.reverse()),
                    [C2, A2, B2] = [tight(choice(X, false, Where)) || X <- [Cond1, A, B1.reverse()]],
                    Inside = [space()] ++ C2 ++ tokens([space, 'of', space, true, space, '->', space], At) ++ A2 ++ tokens([';', space, false, space, '->', space], At) ++ B2 ++ [space()],
                    Before ++ [{group, token('case', At), Inside, token('end', At)} | After.reverse()]
            end
    end.

%% {Before, Place, After} of the first one, that is not of a ? : inside of this one.
-spec mark(atom(), [element()], Depth :: integer()) -> none | {[element()], place(), [element()]}.
mark(K, Es, Depth) -> mark(K, Es, Depth, []).

-spec mark(atom(), [element()], Depth :: integer(), Acc :: [element()]) -> none | {[element()], place(), [element()]}.
mark(K, [Sp, {M, _} = E, Sp1 | T], Depth, Acc) when M in ['?', ':'] ->
    case is_space(Sp) andalso is_space(Sp1) of
        true when M === K, Depth === 0 -> {lists:reverse(Acc, [Sp]), place(E), [Sp1 | T]};
        true -> mark(K, [Sp1 | T], case M of '?' -> Depth + 1; _ -> Depth - 1 end, [E, Sp | Acc]);
        false -> mark(K, [E, Sp1 | T], Depth, [Sp | Acc])
    end;
mark(K, [E | T], Depth, Acc) -> mark(K, T, Depth, [E | Acc]);
mark(_, [], _, _) -> none.

%% What is between comparisons, andalso and orelse.
-spec compare([element()], Acc :: [element()], Guard :: boolean(), where()) -> [element()].
compare([{K, _} = E | T], Acc, Guard, Where) ->
    case lists:member(K, ?COMPARE) of
        true when K === 'not' ->
            case {skip(Acc), skip(T)} of
                {[Last | _], [{atom, _, in} | T1]} -> case ends(Last) of true -> membership(Acc.reverse(), true, place(E), T1, Guard, Where); false -> range(Acc.reverse(), Guard, Where) ++ [E | compare(T, [], Guard, Where)] end;
                _ -> range(Acc.reverse(), Guard, Where) ++ [E | compare(T, [], Guard, Where)]
            end;
        true -> range(Acc.reverse(), Guard, Where) ++ [E | compare(T, [], Guard, Where)];
        false -> compare(T, [E | Acc], Guard, Where)
    end;
compare([{atom, _, in} = E | T], Acc, Guard, Where) ->
    case {skip(Acc), skip(T)} of
        {[Last | _], [_ | _]} -> ends(Last) ? membership(Acc.reverse(), false, place(E), T, Guard, Where) : compare(T, [E | Acc], Guard, Where);
        _ -> compare(T, [E | Acc], Guard, Where)
    end;
compare([E | T], Acc, Guard, Where) -> compare(T, [E | Acc], Guard, Where);
compare([], Acc, Guard, Where) -> range(Acc.reverse(), Guard, Where).

%% The whole list: there is nothing like it in a guard.
-spec range([element()], Guard :: boolean(), where()) -> [element()].
range(Es, Guard, Where) ->
    case bounds(Es) of
        {A, Op, B, At} when Where !== define ->
            Guard andalso fail(At, "a range in a guard needs in: X in A..B", []),
            {Before, A1} = lists:splitwith(fun is_space/1, A),
            Before ++ call(range, At, [tight(deep(A1, false, Where)), limit(Op, tight(deep(B, false, Where)), At)]);
        _ -> deep(Es, Guard, Where)
    end.

-spec limit('..' | '..<', [element()], place()) -> [element()].
limit('..', B, _) -> B;
limit('..<', B, At) -> [{group, token('(', At), B, token(')', At)} | tokens(['-', {integer, 1}], At)].

-spec bounds([element()]) -> none | {From :: [element()], '..' | '..<', To :: [element()], place()}.
bounds(Es) ->
    case lists:splitwith(E -> element(1, E) not in ['..', '..<', '...'], Es) of
        {A, [{'...', _} = E | B]} -> skip(A) === [] orelse skip(B) === [] orelse fail(place(E), "there is no ... : A..B has the last one, and A..<B does not", []), none;
        {A, [{Op, _} = E | B]} -> skip(A) !== [] andalso skip(B) !== [] orelse fail(place(E), "a range needs its two ends: A..B", []), {A, Op, B, place(E)};
        _ -> none
    end.

%% X in Y. The comparisons are written there when X may be written many times; if not, a function does them.
-spec membership([element()], Not :: boolean(), place(), [element()], Guard :: boolean(), where()) -> [element()].
membership(X, Not, At, T, Guard, Where) ->
    {Y, Rest} = lists:splitwith(E -> tuple_size(E) !== 2 orelse not lists:member(element(1, E), ?COMPARE), T),
    skip(Y) !== [] orelse fail(At, "there is nothing after in", []),
    {Before, X1} = lists:splitwith(fun is_space/1, X),
    {After, Y1} = lists:splitwith(fun is_space/1, Y.reverse()),
    Before ++ member(X1, Not, open(Y1.reverse()), At, Guard, Where) ++ After.reverse() ++ compare(Rest, [], Guard, Where).

%% Without the one space that is at a side.
-spec tight([element()]) -> [element()].
tight(Es) -> tight1(tight1(Es).reverse()).reverse().

-spec tight1([element()]) -> [element()].
tight1([{white_space, _, " "} | T]) -> T;
tight1(Es) -> Es.

%% (1..10) is 1..10.
-spec open([element()]) -> [element()].
open(Y) ->
    case strip(Y) of
        [{group, {'(', _}, Inside, _}] -> case bounds(Inside) of none -> Y; _ -> open(Inside) end;
        _ -> Y
    end.

%% With not, the comparisons are the opposite ones: it reads better, and a guard with not (... orelse ...)
%% takes twice the time.
-spec member([element()], Not :: boolean(), [element()], place(), Guard :: boolean(), where()) -> [element()].
member(X, Not, Y, At, Guard, Where) ->
    Short = is_simple(strip(X)),
    X1 = tight(deep(X, Guard, Where)),
    Again = [(is_space(E) ? space() : E) || E <- strip(X1)],
    Paren = fun(Es) -> [{group, token('(', At), Es, token(')', At)}] end,
    Negated = fun(Es) -> (Not ? Paren(tokens(['not', space], At) ++ Es) : Es) end,
    case bounds(Y) of
        {A, Op, B, _} ->
            [A1, B1] = [tight(deep(E, Guard, Where)) || E <- [A, B]],
            {From, And, To} = case {Not, Op} of
                {false, '..'} -> {'>=', 'andalso', '=<'};
                {false, '..<'} -> {'>=', 'andalso', '<'};
                {true, '..'} -> {'<', 'orelse', '>'};
                {true, '..<'} -> {'<', 'orelse', '>='}
            end,
            case Guard orelse Short of
                true -> Paren(X1 ++ tokens([space, From, space], At) ++ A1 ++ tokens([space, And, space], At) ++ Again ++ tokens([space, To, space], At) ++ B1);
                false -> Negated(call(case Op of '..' -> within; '..<' -> below end, At, [X1, A1, B1]))
            end;
        none ->
            case items(Y) of
                {ok, []} when Guard -> tokens([Not], At);
                {ok, [_ | _] = Items} ->
                    case Guard orelse Short andalso Items.all(I -> is_simple(strip(I))) of
                        true ->
                            {Same, Or} = Not ? {'=/=', 'andalso'} : {'=:=', 'orelse'},
                            Compare = fun(V, I) -> V ++ tokens([space, Same, space], At) ++ (is_simple(strip(I)) ? tight(I) : Paren(level(I, Guard, Where))) end,
                            [First | More] = Items,
                            Paren(Compare(X1, First) ++ lists:append([tokens([space, Or, space], At) ++ Compare(Again, I) || I <- More]));
                        false -> Negated(call(in, At, [X1, tight(level(Y, Guard, Where))]))
                    end;
                _ when Guard -> fail(At, "in a guard, in needs what is written there: X in A..B, or X in [a, b]", []);
                _ -> Negated(call(in, At, [X1, tight(level(Y, Guard, Where))]))
            end
    end.

%% The values of a list or set that is written there.
-spec items([element()]) -> none | {ok, [[element()]]}.
items(Y) ->
    case strip(Y) of
        [{group, {'[', _}, Inside, _}] -> items_of(Inside);
        [{'#', _}, {group, {'{', _}, Inside, _}] -> is_set(Inside) ? items_of(Inside) : none;
        [{string, _, Text} = E] -> {ok, [tokens([{char, C}], place(E)) || C <- Text]};
        _ -> none
    end.

-spec items_of([element()]) -> none | {ok, [[element()]]}.
items_of(Inside) ->
    case query(Inside) orelse Inside.any(E -> element(1, E) in ['|', '||']) of
        true -> none;
        false when Inside === [] -> {ok, []};
        false -> {ok, commas(Inside, [])}
    end.

%% #{a, b} is the set of the module sets: a map with [] in each key. #{?PAIRS} is of Erlang.
-spec set(element()) -> element().
set({group, Open, Inside, Close}) ->
    At = place(Open),
    {Items, Rest} = lists:splitwith(E -> element(1, E) !== '||', Inside),
    {group, Open, lists:append(lists:join([token(',', At)], [set_item(I, At) || I <- commas(Items, [])])) ++ Rest, Close}.

-spec set_item([element()], place()) -> [element()].
set_item(I, At) ->
    {After, I1} = lists:splitwith(fun is_space/1, I.reverse()),
    I1 !== [] orelse fail(At, "a value is missing in #{...}", []),
    lists:reverse(I1, tokens([space, '=>', space], At) ++ [{group, token('[', At), [], token(']', At)}] ++ After.reverse()).

-spec is_set([element()]) -> boolean().
is_set(Inside) ->
    skip(Inside) !== [] andalso not query(Inside)
        andalso not Inside.any(E -> element(1, E) in ['=>', ':=', raw])
        andalso not commas(Inside, []).any(I -> case skip(I) of [{'?', _} | _] -> true; _ -> case field(I) of {_, [_], _} -> true; _ -> false end end).

-spec call(Function :: atom(), place(), [[element()]]) -> [element()].
call(Function, At, Args) ->
    Name = {helper, erl_anno:set_text("'~" ++ atom_to_list(Function) ++ "'", erl_anno:new(At)), Function},
    [Name, {group, token('(', At), lists:append(lists:join(tokens([',', space], At), Args)), token(')', At)}].

-spec tokens([term()], place()) -> [element()].
tokens(Ts, At) -> [token(T, At) || T <- Ts].

-spec token(term(), place()) -> element().
token(space, _) -> space();
token({var, N}, At) -> {var, erl_anno:set_text(atom_to_list(N), erl_anno:new(At)), N};
token({K, V}, At) -> {K, erl_anno:set_text(case K of char -> io_lib:write_char(V); _ -> lists:flatten(io_lib:write(V)) end, erl_anno:new(At)), V};
token(K, At) ->
    Anno = erl_anno:set_text(atom_to_list(K), erl_anno:new(At)),
    erl_scan:reserved_word(K) orelse hd(atom_to_list(K)) not in lists:seq($a, $z) ? {K, Anno} : {atom, Anno, K}.

-spec space() -> element().
space() -> {white_space, erl_anno:set_text(" ", erl_anno:new({1, 1})), " "}.

%% f(X, Y ?= 1) -> ... has before it f(X) -> f(X, 1). It is in the first clause, and for all of them. Each one calls the next, so a default may use what is before it.
-spec defaults([element()]) -> [[element()]].
defaults(Form) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{atom, _, _} = Name, {group, {'(', _} = Open, Args, Close} | T] ->
            Later = [G || {{';', _}, Next} <- T.zip(tails(T)), [{atom, _, N}, {group, {'(', _}, Inside, _} = G | _] <- [skip(Next)], N === element(3, Name), lists:keymember('?=', 1, Inside)],
            Later === [] orelse fail(place(hd(Later)), "?= goes only in the first clause, and is for all of them", []),
            case lists:keymember('?=', 1, Args) of
                true ->
                    At = place(Open),
                    Params = [case lists:splitwith(E -> element(1, E) !== '?=', P) of {A, [_ | V]} -> {A, V}; {A, []} -> {A, none} end || P <- commas(Args, [])],
                    {Needed, Optional} = lists:splitwith(({_, V}) -> V === none, Params),
                    [V !== none andalso skip(V) !== [] andalso skip(A) !== [] orelse fail(At, "the arguments with ?= Value are the last ones", []) || {A, V} <- Optional],
                    Vars = [case strip(A) of [{var, _, N}] when N !== '_' -> tokens([{var, N}], At); _ -> tokens([{var, list_to_atom("A@" ++ integer_to_list(I))}], At) end || {I, {A, _}} <- lists:enumerate(Params)],
                    Paren = fun(Es) -> {group, token('(', At), lists:append(lists:join(tokens([',', space], At), Es)), token(')', At)} end,
                    %% With safecall, the value of a default is under it too.
                    Safe = case clause(Form) of {_, P, _, _, _} when P !== none -> tokens([space, {atom, safecall}], P); _ -> [] end,
                    Made = [begin
                        Given = Vars.take(N),
                        [Name, Paren(Given)] ++ Safe ++ tokens([space, '->', space], At) ++ [Name, Paren(Given ++ [strip(V)]), {dot, erl_anno:set_text(". ", erl_anno:new(At))}]
                    end || {N, {_, V}} <- lists:enumerate(length(Needed), Optional)],
                    Head = lists:append(lists:join([token(',', At)], [case V of none -> A; _ -> strip_end(A) ++ lists:takewhile(fun is_space/1, V.reverse()).reverse() end || {A, V} <- Params])),
                    [First | More] = Made ++ [[Name, {group, Open, Head, Close} | T]],
                    [Space ++ First | More];
                false -> [Form]
            end;
        _ -> [Form]
    end.

%% defer Close, Rest is Defer@ = fun() -> Close end, try Rest after Defer@() end, so that the lines stay. Rest goes to
%% the end of the body where it is: the one of a function, or of a clause of a case.
-spec defers([element()], Acc :: [element()]) -> [element()].
defers([{atom, _, defer} = E, Space | T] = Es, Acc) ->
    Starts = case skip(Acc) of [] -> true; [{K, _} | _] -> K === ',' orelse K === '->'; _ -> false end,
    HasValue = case skip(T) of
        [{group, {O, _}, _, _} | _] -> O !== '(';
        [{K1, _} | _] -> K1 in ['?', '#', 'fun', 'catch'];
        [{K1, _, _} | _] -> K1 in [var, atom];
        _ -> false
    end,
    case Starts andalso is_space(Space) andalso HasValue of
        true ->
            {L, C} = At = place(E),
            {Close, After} = lists:splitwith(X -> element(1, X) not in [',', ';', dot, 'of', 'after'], T),
            {Rest, Tail} = case After of [{',', _} | T1] -> body(T1, []); _ -> {[], []} end,
            {Spaces, Rest1} = lists:splitwith(fun is_space/1, Rest.reverse()),
            Rest1 !== [] orelse fail(At, "defer needs something after it: it is done when the rest ends", []),
            Var = {var, list_to_atom("Defer@" ++ integer_to_list(L) ++ "@" ++ integer_to_list(C))},
            Fun = {group, token('fun', At), [none(At)] ++ tokens([space, '->'], At) ++ [Space | Close] ++ [space()], token('end', At)},
            Try = {group, token('try', At), lists:reverse(Rest1, tokens([space, 'after', space, Var], At) ++ [none(At), space()]), token('end', At)},
            lists:reverse(Acc, tokens([Var, space, '='], At) ++ [space(), Fun, hd(After), space(), Try | Spaces.reverse()]) ++ defers(Tail, []);
        false -> defers(tl(Es), [E | Acc])
    end;
defers([E | T], Acc) -> defers(T, [E | Acc]);
defers([], Acc) -> Acc.reverse().

-spec none(place()) -> element().
none(At) -> {group, token('(', At), [], token(')', At)}.

%% What is left of a body, and what is after it. A catch after a comma is of an expression.
-spec body([element()], Acc :: [element()]) -> {[element()], [element()]}.
body([{K, _} | _] = Es, Acc) when K in [';', dot, 'of', 'after', 'else'] -> {Acc.reverse(), Es};
body([{'catch', _} = E | T] = Es, Acc) ->
    case skip(Acc) of
        [Last | _] -> ends(Last) ? {Acc.reverse(), Es} : body(T, [E | Acc]);
        [] -> body(T, [E | Acc])
    end;
body([E | T], Acc) -> body(T, [E | Acc]);
body([], Acc) -> {Acc.reverse(), []}.

%% f(X) safecall -> Body. It is for all the clauses, and is written in the first.
-spec safecall([element()]) -> [element()].
safecall(Form) ->
    case clause(Form) of
        {Head, At, Arrow, Body, Rest} when At !== none -> Head ++ [Arrow | safe(Body, At)] ++ safecall(Rest, At);
        {_, none, _, _, Rest} -> unsafe(Rest), Form;
        none -> Form
    end.

-spec safecall([element()], place()) -> [element()].
safecall([], _) -> [];
safecall(Rest, At) ->
    case clause(Rest) of
        {Head, _, Arrow, Body, Rest1} -> Head ++ [Arrow | safe(Body, At)] ++ safecall(Rest1, At);
        none -> Rest
    end.

-spec unsafe([element()]) -> ok.
unsafe(Rest) ->
    case clause(Rest) of
        {_, none, _, _, Rest1} -> unsafe(Rest1);
        {_, At, _, _, _} -> fail(At, "safecall is for all the clauses, and goes in the first one", []);
        none -> ok
    end.

%% {Head without the word, its place or none, ->, Body, Rest}
-spec clause([element()]) -> none | {Head :: [element()], place() | none, Arrow :: element(), Body :: [element()], Rest :: [element()]}.
clause(Form) ->
    case skip(Form) of
        [{'-', _} | _] -> none;
        _ ->
            case lists:splitwith(E -> element(1, E) !== '->', Form) of
                {Head, [Arrow | T]} ->
                    {Body, Rest} = lists:splitwith(E -> element(1, E) !== ';' andalso element(1, E) !== dot, T),
                    {Head1, At} = without(Head, []),
                    {Head1, At, Arrow, Body, Rest};
                _ -> none
            end
    end.

-spec without([element()], Acc :: [element()]) -> {[element()], place() | none}.
without([{atom, _, safecall} = E | T], [Space, Last | Acc] = All) ->
    case is_space(Space) andalso ends(Last) of
        true -> {lists:reverse(Acc, [Last | T]), place(E)};
        false -> without(T, [E | All])
    end;
without([E | T], Acc) -> without(T, [E | Acc]);
without([], Acc) -> {Acc.reverse(), none}.

-spec safe([element()], place()) -> [element()].
safe(Body, At) ->
    {Spaces, Body1} = lists:splitwith(fun is_space/1, Body.reverse()),
    Body1 !== [] orelse fail(At, "there is nothing after safecall ->", []),
    Name = {helper, erl_anno:set_text("'~safe'", erl_anno:new(At)), safe},
    Value = [Name, {group, token('(', At), [{group, token('begin', At), lists:reverse(Body1, [space()]), token('end', At)}], token(')', At)}],
    Reason = {var, 'Reason@'},
    Catch = tokens([space, 'catch', space, {var, '_'}, ':', Reason, space, '->', space], At)
        ++ [{group, token('{', At), tokens([{atom, error}, ',', space, Reason], At), token('}', At)}, space()],
    [space(), {group, token('try', At), [space() | Value] ++ Catch, token('end', At)} | Spaces.reverse()].

%% f(X ?= 1) makes f/0, that can not be there too. Of two equal functions without ?=, the compiler tells.
-spec once([[element()]]) -> [].
once(Forms) ->
    Heads = [{element(3, Name), count(Args), place(Name)} || F <- Forms, [{atom, _, _} = Name, {group, {'(', _}, Args, _} | _] <- [skip(F)]],
    Twice = [{F, N} || {F, N, At} <- Heads, Heads.any(({F1, N1, At1}) -> F1 === F andalso At1 === At andalso N1 !== N)],
    [fail(At, "~ts/~w is written here already, and one with ?= makes it too", [atom(F), N]) || {F, N, At} <- Heads, {F, N} in Twice, length([1 || {F1, N1, _} <- Heads, F1 === F, N1 === N]) > 1].

-spec tails([T]) -> [[T]].
tails([_ | T]) -> [T | tails(T)];
tails([]) -> [].

-spec strip_end([element()]) -> [element()].
strip_end(Es) -> skip(Es.reverse()).reverse().

%% -------------------------------------------------------------------
%% Expressions
%% -------------------------------------------------------------------

-spec walk([element()], state()) -> {code(), state()}.
walk(Es, S) -> walk(Es, false, [], S).

%% Start: here may begin a function, X -> Expression. That is only so for a part of ( ), [ ] or { }, where Erlang
%% has no arrows.
-spec walk([element()], Start :: boolean() | inside, Acc :: [code()], state()) -> {code(), state()}.
walk([], _, Acc, S) -> {Acc.reverse(), S};
walk([{raw, Text} | T], Start, Acc, S) -> walk(T, Start, [Text | Acc], S);
walk([E | T] = Es, Start, Acc, S) ->
    case is_space(E) of
        true -> walk(T, Start, [text(E) | Acc], S);
        false when Start === true ->
            case arrow(Es) of
                {Params, Body, Rest} -> {Code, S1} = lambda(Params, Body, S), walk(Rest, inside, [Code | Acc], S1);
                no -> walk(Es, inside, Acc, S)
            end;
        false ->
            case Es of
                [{'?', _}, {'?', _}, X | T1] -> walk(T1, Start, [["??", text(X)] | Acc], S);
                %% A type, or fun name/1.
                [{'fun', _} | _] ->
                    {Space, T1} = lists:splitwith(fun is_space/1, T),
                    case T1 of
                        [{group, {'(', _}, Inside, _} | T2] -> {Code, S1} = walk(Inside, S), walk(T2, Start, [["fun", [text(X) || X <- Space], "(", Code, ")"] | Acc], S1);
                        _ -> walk(T, Start, ["fun" | Acc], S)
                    end;
                _ ->
                    case operand(Es, S) of
                        {Code, T1, S1} -> walk(T1, Start, [Code | Acc], S1);
                        none -> walk(T, Start !== false andalso (starts(E) orelse inside), [text(E) | Acc], S)
                    end
            end
    end.

-spec starts(element()) -> boolean().
starts({O, _}) -> O === ',' orelse O === '=>' orelse O === '=';
starts(_) -> false.

-spec arrow([element()]) -> no | {Params :: code(), Body :: [element()], Rest :: [element()]}.
arrow([P | T]) ->
    IsParams = case P of
        {var, _, _} -> true;
        {group, {O, _}, _, _} -> O in ['(', '[', '{'];
        _ -> false
    end,
    case IsParams andalso skip(T) of
        [{'->', _} = A | T1] ->
            {Body, Rest} = lists:splitwith(E -> element(1, E) not in [',', '|', '||', '&&'], T1),
            skip(Body) !== [] orelse fail(place(A), "there is nothing after ->", []),
            Params = is_group(P, '(') ? text(P) : ["(", text(P), ")"],
            {[Params, [text(E) || E <- lists:takewhile(fun is_space/1, T)]], Body, Rest};
        _ -> no
    end.

%% The end goes before the spaces and comments after the body.
-spec lambda(Params :: code(), [element()], state()) -> {code(), state()}.
lambda(Params, Body, S) ->
    {After, Rest} = lists:splitwith(fun is_space/1, Body.reverse()),
    {Code, S1} = walk(Rest.reverse(), true, [], S),
    {["fun", Params, "->", Code, " end", [text(E) || E <- After.reverse()]], S1}.

-spec inside([element()], state()) -> {code(), state()}.
inside(Es, S) -> walk(Es, true, [], S).

%% A value, with everything that is after it as part of it: {Code, Rest, S}, or none.
-spec operand([element()], state()) -> none | {code(), [element()], state()}.
operand(Es, S) ->
    case base(Es, S) of
        {Code, Rest, S1} -> after_it(Code, plain, Rest, S1);
        none -> none
    end.

-spec base([element()], state()) -> none | {code(), [element()], state()}.
base([{sigil_prefix, _, X}, {string, _, Value} = Text, {sigil_suffix, _, Suffix} | T], S) when X in [f, h, i] ->
    At = place(Text),
    Suffix === [] orelse fail(At, "~~~s takes nothing after the text: ~ts", [X, Suffix]),
    {Code, S1} = interpolate(X, Value, lists:flatten(text(Text)), At, S),
    {Code, T, S1};
base([{sigil_prefix, _, _} = A, B, C | T], S) -> {[text(A), text(B), text(C)], T, S};
base([{'?', _}, N | T], S) when element(1, N) === var; element(1, N) === atom -> {["?", text(N)], T, S};
base([{helper, _, Function} = Name, G | T], S) -> {Code, S1} = group(G, S), {[text(Name), Code], T, use(Function, S1)};
base([{'#', _} | _] = Es, S) -> record(Es, S);
base([{group, _, _, _} = G | T], S) -> {Code, S1} = group(G, S), {Code, T, S1};
base([{K, _, _} = V | T], S) when K in [var, atom, integer, float, char, string] -> {text(V), T, S};
base(_, _) -> none.

%% #{...}, #name{...} and #name.field; the name may be a macro, and the one of another module.
-spec record([element()], state()) -> {code(), [element()], state()}.
record([{'#', _}, {group, {'{', _}, Inside, _} = G | T], S) ->
    case query(Inside) of
        true -> {Code, S1} = query(map, G, S), {Code, T, S1};
        false -> {Code, S1} = group(G, S), {["#", Code], T, S1}
    end;
record([{'#', _} = H | T], S) ->
    {Name, T1} = lists:splitwith(E -> element(1, E) in ['?', atom, var, ':', white_space] orelse is_group(E, '('), T),
    case T1 of
        [{group, {'{', _}, _, _} = G | T2] -> {Code, S1} = group(G, S), {[text(H), [text(E) || E <- Name], Code], T2, S1};
        [{'.', _}, K | T2] -> {[text(H), [text(E) || E <- Name], ".", text(K)], T2, S};
        _ -> {text(H), T, S}
    end.

-spec is_group(element(), Open :: atom()) -> boolean().
is_group({group, {O, _}, _, _}, O) -> true;
is_group(_, _) -> false.

-spec group(element(), state()) -> {code(), state()}.
group({group, Open, Inside, Close} = G, S) ->
    case {element(1, Open), query(Inside)} of
        {'[', true} -> query(list, G, S);
        {'<<', true} -> query(binary, G, S);
        {O, _} ->
            {Code, S1} = O in ['(', '[', '{'] ? inside(Inside, S) : walk(Inside, S),
            {[text(Open), Code, text(Close)], S1}
    end.

%% Kind: plain, sugar, or one that is a sugar too: {field, Key, Map}, or a chain of each/5.
-spec after_it(code(), plain | sugar | {field, Key :: code(), Map :: code()} | chain(), [element()], state()) -> {code(), [element()], state()}.
after_it(Code, Kind, Es, S = #{params := Params}) ->
    {Space, T} = lists:splitwith(fun is_space/1, Es),
    Value = [Code | [text(E) || E <- Space]],
    %% A call can not be followed by these without parentheses.
    Whole = if Kind === plain -> Value; true -> ["(", Code, ")" | [text(E) || E <- Space]] end,
    case T of
        [{'.', _}, {atom, _, M}, {':', _}, {atom, _, F}, {group, {'(', _}, Args, _} | T1] ->
            {Call, S1} = explicit(M, F, Value, Args, S), after_it(Call, sugar, T1, S1);
        [{'.', _}, {atom, _, F} = At, {group, {'(', _}, Args, _} | T1] ->
            case each(F, Kind, Value, Args, S) of
                none -> {Call, S1} = straight(F, Kind, Value, Args, place(At), S), after_it(Call, sugar, T1, S1);
                {Chain, S1} -> {All, S2} = comprehension(Chain, S1), after_it(All, Chain, T1, S2)
            end;
        [{'.', _}, K | T1] ->
            case key(K) of none -> {Code, Es, S}; Key -> after_it(["map_get(", Key, ", ", Value, ")"], {field, Key, Value}, T1, S) end;
        [{'?', _}, {'.', _}, K | T1] ->
            case {key(K), T1} of
                {none, _} -> {Code, Es, S};
                {_, [{group, {'(', _}, _, _} | _]} -> fail(place(K), "?. is for fields: a function needs a value", []);
                {Key, _} -> after_it(["'~get'(", Key, ", ", Value, ")"], sugar, T1, use(get, S))
            end;
        [{'?', _}, {'?', _}, {var, _, X} | _] when Params !== [] ->
            X in Params ? {Code, Es, S} : default(Kind, Value, tl(tl(T)), S);
        [{'?', _}, {'?', _} | T1] -> default(Kind, Value, T1, S);
        [{group, {'(', _}, _, _} = G | T1] -> {Args, S1} = group(G, S), after_it([Whole, Args], plain, T1, S1);
        [{'#', _} = H | T0] ->
            {Name, T1} = lists:splitwith(E -> not is_group(E, '{') andalso (is_space(E) orelse element(1, E) in ['?', atom, var, ':']), T0),
            case T1 of
                [{group, {'{', _}, Inside, _} = G | T2] ->
                    case changes(Inside) of
                        true -> {Code1, S1} = change(Value, skip(Name) === [] ? "#" : [text(H), [text(E) || E <- Name]], G, S), after_it(Code1, sugar, T2, S1);
                        false -> {Fields, T3, S1} = record(T, S), after_it([Whole, Fields], plain, T3, S1)
                    end;
                _ -> {Fields, T3, S1} = record(T, S), after_it([Whole, Fields], plain, T3, S1)
            end;
        [{':', _} | T1] ->
            {Space1, T2} = lists:splitwith(fun is_space/1, T1),
            case base(T2, S) of
                {Name, T3, S1} -> after_it([Whole, ":", [text(E) || E <- Space1], Name], plain, T3, S1);
                none -> {[Whole], T, S}
            end;
        _ -> {Code, Es, S}
    end.

%% -------------------------------------------------------------------
%% Map#{n += 1, address.city := X}
%%
%% As Map#{n := map_get(n, Map) + (1), address := (map_get(address, Map))#{city := X}}: the form that the VM changes in
%% place. The same with the fields of a record.
%% -------------------------------------------------------------------

%% {Key, Signs, Value}: the first := => or = that is there, and what is before = in += -= *= ++=.
-spec field([element()]) -> none | {[element()], Signs :: [atom()], [element()]}.
field(Es) ->
    case lists:splitwith(E -> element(1, E) not in ['=>', ':=', '='], Es) of
        {_, []} -> none;
        {Key, [{'=', _} | V]} ->
            case Key.reverse() of
                [{Sign, _} | K] when Sign in ['+', '-', '*', '++'] -> {K.reverse(), [Sign], V};
                _ -> {Key, [], V}
            end;
        {Key, [_ | V]} -> {Key, [], V}
    end.

%% address.city: only from an atom, for Var.id is a key as any other.
-spec path([element()]) -> none | {First :: element(), Rest :: [element()]}.
path(Key) ->
    case strip(Key) of
        [{atom, _, _} = K, {'.', _}, K1 | T] -> key(K1) === none orelse is_group_first(T) ? none : {K, [K1 | T]};
        _ -> none
    end.

-spec is_group_first([element()]) -> boolean().
is_group_first(Es) -> case skip(Es) of [{group, _, _, _} | _] -> true; _ -> false end.

-spec changes([element()]) -> boolean().
changes(Inside) -> commas(Inside, []).any(F -> case field(F) of {_, [_], _} -> true; {Key, _, _} -> path(Key) !== none; none -> false end).

%% Hash: # or #name. What is not a variable is only evaluated once.
-spec change(Value :: code(), Hash :: code(), element(), state()) -> {code(), state()}.
change(Value, Hash, G, S) ->
    Text = lists:flatten(Value),
    case re:run(Text, "^[A-Z_][A-Za-z0-9_@]*\\s*$", [{capture, none}]) of
        match -> change(string:trim(Text), Value, Hash, G, S);
        nomatch ->
            {V, S1} = variable(S),
            {Code, S2} = change(V, V, Hash, G, S1),
            %% A macro may be twice in a function.
            S.define ? {["(fun(", V, ") -> ", Code, " end)(", Value, ")"], S2} : {["case ", Value, " of ", V, " -> ", Code, " end"], S2}
    end.

-spec change(Map :: code(), Whole :: code(), Hash :: code(), element(), state()) -> {code(), state()}.
change(Map, Whole, Hash, {group, Open, Inside, Close}, S) ->
    Fields = together(commas(Inside, []), []),
    once_each(Fields),
    {Code, S1} = lists:mapfoldl((F, Acc) -> change_field(F, Map, Hash, Acc), S, Fields),
    {[Whole, Hash, text(Open), lists:join(",", Code), text(Close)], S1}.

%% The fields with the same start, that are one after the other, are one field: {First, [Field without it]}.
-spec together([[element()]], Acc) -> Acc when Acc :: [[element()] | {element(), [[element()]]}].
together([F | T], Acc) ->
    Path = case field(F) of {Key, _, _} -> path(Key); none -> none end,
    case {Path, Acc} of
        {none, _} -> together(T, [F | Acc]);
        {{{atom, _, A} = K, _}, [{{atom, _, A}, Fs} | Acc1]} -> together(T, [{K, Fs ++ [without_first(F)]} | Acc1]);
        {{K, _}, _} -> together(T, [{K, [without_first(F)]} | Acc])
    end;
together([], Acc) -> Acc.reverse().

-spec without_first([element()]) -> [element()].
without_first(F) -> {Space, [_, _ | T]} = lists:splitwith(fun is_space/1, F), Space ++ T.

%% Two changes of the same key would both start from the old value, and only the last one would stay.
-spec once_each([[element()] | {element(), [[element()]]}]) -> [].
once_each(Fields) ->
    Keys = [case F of
        {K, _} -> {true, place(K), text_of([K])};
        _ -> case field(F) of {Key, Signs, _} when Key !== [] -> {Signs !== [], place(hd(Key)), text_of(strip(Key))}; _ -> {false, none, none} end
    end || F <- Fields],
    [fail(At, "~ts is here twice: write its changes only once, and together", [K]) || {true, At, K} <- Keys, length([1 || {_, _, K1} <- Keys, K1 === K]) > 1].

-spec text_of([element()]) -> string().
text_of(Es) -> lists:flatten([text(E) || E <- Es]).

-spec change_field([element()] | {element(), [[element()]]}, Map :: code(), Hash :: code(), state()) -> {code(), state()}.
change_field({K, Fields}, Map, Hash, S) ->
    {Space, _} = lists:splitwith(fun is_space/1, hd(Fields)),
    Open = {'{', element(2, token('{', place(K)))},
    Inside = lists:append(lists:join([token(',', place(K))], [skip(hd(Fields)) | tl(Fields)])),
    {Code, S1} = change(value_of(text(K), Map, Hash), ["(", value_of(text(K), Map, Hash), ")"], "#", {group, Open, Inside, token('}', place(K))}, S),
    {[[text(E) || E <- Space], text(K), sign(Hash), Code], S1};
change_field(F, Map, Hash, S) ->
    case field(F) of
        {Key, [Sign], V} ->
            {Space, _} = lists:splitwith(fun is_space/1, Key),
            Key1 = strip(Key),
            Key1 !== [] andalso skip(V) !== [] orelse fail(place(hd(F)), "Key ~ts= Value has no ~ts", [Sign, Key1 === [] ? "key" : "value"]),
            is_pure(Key1, S) orelse fail(place(hd(Key1)), "the key of ~ts= is read and written: put it in a variable first", [Sign]),
            {K, S1} = inside(Key1, S),
            {End, V1} = lists:splitwith(fun is_space/1, V.reverse()),
            {Code, S2} = inside(V1.reverse(), S1),
            {[[text(E) || E <- Space], K, sign(Hash), value_of(K, Map, Hash), " ", atom_to_list(Sign), " (", Code, ")", [text(E) || E <- End.reverse()]], S2};
        _ -> inside(F, S)
    end.

-spec value_of(Key :: code(), Map :: code(), Hash :: code()) -> code().
value_of(Key, Map, "#") -> ["map_get(", Key, ", ", Map, ")"];
value_of(Key, Record, Hash) -> [Record, Hash, ".", Key].

-spec sign(Hash :: code()) -> code().
sign("#") -> " := ";
sign(_) -> " = ".

-spec key(element()) -> none | code().
key({atom, _, _} = K) -> text(K);
key({string, _, _} = K) -> ["<<", text(K), "/utf8>>"];
key({Word, _} = K) -> erl_scan:reserved_word(Word) ? ["'", text(K), "'"] : none;
key(_) -> none.

%% Value ?? Default, only with the values at its sides. What is not simple is only evaluated when it is needed.
-spec default(plain | sugar | {field, code(), code()} | chain(), code(), [element()], state()) -> {code(), [element()], state()}.
default(Kind, Value, Es, S) ->
    {Space, T} = lists:splitwith(fun is_space/1, Es),
    {Minus, T1} = case T of [{'-', _} | T0] -> {"-", T0}; _ -> {"", T} end,
    case operand(T1, S) of
        none -> fail(place(hd(T ++ Es ++ [{'??', {1, 1}}])), "there is no value after ??", []);
        {Code, Rest, S1} ->
            Value1 = case Kind of {field, Key, Map} -> ["maps:get(", Key, ", ", Map, ", undefined)" | tl(Value)]; _ -> Value end,
            Code1 = [[text(E) || E <- Space], Minus, Code],
            Used = T1.take(length(T1) - length(Rest)),
            %% A macro may be twice in a function, and the variables of the default are only its own.
            case is_simple(Used) ? simple : S.define orelse may_bind(Used) of
                simple -> {["'~or'(", Value1, ", ", Code1, ")"], Rest, use('or', S1)};
                true -> {["'~else'(", Value1, ", fun() -> ", Code1, " end)"], Rest, use('else', S1)};
                false ->
                    {V, S2} = variable(S1),
                    {["case ", Value1, " of ", V, " when ", V, " =/= undefined, ", V, " =/= null -> ", V, "; _ -> ", Code1, " end"], Rest, S2}
            end
    end.

%% Whether it may give a value to a variable. A text of ~f may have anything.
-spec may_bind([element()]) -> boolean().
may_bind(Es) ->
    Es.any(fun
        ({group, {O, _}, Inside, _}) -> O in ['case', 'if', 'receive', 'try', 'begin', 'maybe'] orelse may_bind(Inside);
        ({sigil_prefix, _, _}) -> true;
        ({K, _}) -> K === '=';
        (_) -> false
    end).

-spec is_simple([element()]) -> boolean().
is_simple([{K, _, _}]) -> K !== group;
is_simple([{sigil_prefix, _, X}, _, _]) -> X not in [f, h, i];
is_simple([{group, {O, _}, Inside, _}]) -> skip(Inside) === [] andalso (O === '[' orelse O === '{');
is_simple([{'#', _}, G]) -> is_group(G, '{') andalso skip(element(3, G)) === [];
is_simple(_) -> false.

%% -------------------------------------------------------------------
%% Value.function(Arguments)
%%
%% In order: a function of this module; one for the type of the value, of the
%% modules of -use_helper or of methods/2. The value is always the first
%% argument, so what is written is evaluated in the same order, and the lines
%% do not move.
%% -------------------------------------------------------------------

-spec method(atom(), Value :: code(), [element()], place(), state()) -> {code(), state()}.
method(F, Value, Args, At, S = #{functions := Functions, helpers := Helpers}) ->
    N = count(Args),
    {Code, S1} = inside(Args, S),
    Call = fun(Name) -> [Name, "(", Value, [", " || N > 0], Code, ")"] end,
    Ours = [{Type, M} || {Type, M, Fs} <- Helpers, {F, N + 1} in Fs],
    case {is_map_key({F, N + 1}, Functions), Ours, methods(F, N)} of
        {true, _, _} ->
            %% With a value that is not known here, no one would see that Req.session() calls something else.
            Hidden = [M || {_, M} <- Ours, M === kylix_request orelse M === kylix_response],
            {Call(atom(F)), Hidden === [] ? S1 : use({hidden, F, N, hd(Hidden), At}, S1)};
        {_, [], []} ->
            Known = [Ar || Ar <- lists:seq(0, 3), methods(F, Ar) !== [] orelse Helpers.any(({_, _, Fs}) -> {F, Ar + 1} in Fs)],
            case Known of
                [] -> fail(At, "no function ~ts/~w here, and no type has .~ts()", [atom(F), N + 1, atom(F)]);
                _ -> fail(At, ".~ts() does not take ~w argument~ts, but ~ts", [atom(F), N, [$s || N !== 1], lists:join(" or ", [integer_to_list(K) || K <- Known])])
            end;
        {_, [{_, M}], []} -> {Call(remote(M, F)), S1};
        {_, _, _} -> {Call(dispatch(F)), use({method, F, N, Ours}, S1)}
    end.

%% -------------------------------------------------------------------
%% L.filter(X -> C).map(Y -> E) is one loop, and makes one list:
%%
%%   [E || X <- L, begin C end]
%%
%% Each element goes through all the functions before the next one, so only one
%% of them may do more than compute. With begin, a filter that fails is an error.
%% -------------------------------------------------------------------

-spec each(atom(), Kind :: term(), Value :: code(), [element()], state()) -> none | {chain(), state()}.
each(F, Kind, Value, Args, S) when F === map; F === filter ->
    {Before, T} = lists:splitwith(fun is_space/1, Args),
    Ours = is_own(F, 2, S),
    Function = case T of [{group, {'(', _}, Inside, _} | T0] -> case strip(Inside) of [{var, _, _} = V] -> [V | T0]; _ -> [] end; _ -> T end,
    case Function of
        [{var, _, X} | T1] ->
            Named = hd(atom_to_list(X)) !== $_,
            case arrow(Function) of
                {_, Body, []} when Named, not Ours ->
                    {Parts, Var, Used, Effects, S1} = next(Kind, Value, X, Body, S),
                    {Code, S2} = walk(tight1(X === Var ? Body : rename(Body, X, Var)), true, [], S1),
                    Code1 = [text(E) || E <- Before ++ tight1(lists:takewhile(fun is_space/1, T1))] ++ Code,
                    case F of
                        map -> {{chain, Parts, {value, Code1}, Used, Effects}, S2};
                        filter -> {{chain, [Parts, ", begin ", Code1, " end"], {var, Var}, Used, Effects}, S2}
                    end;
                _ -> none
            end;
        _ -> none
    end;
each(_, _, _, _, _) -> none.

%% With a function written there, .then() and .tap() only call it; and a chain is a list, whose size the compiler counts.
-spec straight(atom(), Kind :: term(), Value :: code(), [element()], place(), state()) -> {code(), state()}.
straight(F, Kind, Value, Args, At, S) ->
    N = count(Args),
    IsHere = N === 1 andalso F in [then, tap] andalso is_function_here(Args) andalso lines(lists:flatten(Value)) === 0,
    IsSize = N === 0 andalso F in [size, length] andalso is_tuple(Kind) andalso element(1, Kind) === chain,
    case is_own(F, N + 1, S) of
        false when IsSize -> {["length(", Value, ")"], S};
        false when IsHere, F === then -> {Code, S1} = inside(Args, S), {["(", Code, ")(", Value, ")"], S1};
        false when IsHere -> {Code, S1} = inside(Args, S), {V, S2} = variable(S1), {["(fun(", V, ") -> (", Code, ")(", V, "), ", V, " end)(", Value, ")"], S2};
        _ -> method(F, Value, Args, At, S)
    end.

%% X -> Expression, alone.
-spec is_function_here([element()]) -> boolean().
is_function_here(Es) ->
    case strip(Es) of
        [] -> false;
        Es1 -> case arrow(Es1) of {_, _, []} -> true; _ -> false end
    end.

%% The chain with a variable that has the value for this body: the one that is there, or another. If the two may not be
%% one loop, a new chain from this value.
-spec next(Kind :: term(), Value :: code(), atom(), [element()], state()) -> {Parts :: code(), atom(), Used :: [atom()], Effects :: boolean(), state()}.
next(Kind, Value, X, Body, S) ->
    Pure = is_pure(Body, S),
    New = {[atom_to_list(X), " <- ", Value], X, [X], not Pure, S},
    case Kind of
        {chain, Parts, Last, Used, Effects} when Pure; not Effects ->
            Space = tl(Value),
            Bind = fun(V, E, S1) -> {[Parts, ", ", atom_to_list(V), " <- [", E, "]", Space], V, [V | Used], Effects orelse not Pure, S1} end,
            %% These names would be other variables for the body.
            Strange = Used.any(N -> N !== X andalso has_name(N, Body)),
            Free = X not in Used,
            case Last of
                _ when Strange -> New;
                {var, V} when V === X; Pure -> {[Parts, Space], V, Used, Effects orelse not Pure, S};
                {var, V} when Free -> Bind(X, atom_to_list(V), S);
                {value, E} when Free -> Bind(X, E, S);
                {value, E} when Pure -> {V, S1} = variable(S), Bind(list_to_atom(lists:flatten(V)), E, S1);
                _ -> New
            end;
        _ -> New
    end.

%% In more than one line, what goes to the list is at the end, where it was written.
-spec comprehension(chain(), state()) -> {code(), state()}.
comprehension({chain, Parts, {var, V}, _, _}, S) -> {["[", atom_to_list(V), " || ", Parts, "]"], S};
comprehension({chain, Parts, {value, E}, _, _}, S) ->
    case lines(lists:flatten([Parts, E])) of
        0 -> {["[", E, " || ", Parts, "]"], S};
        _ -> {V, S1} = variable(S), {["[", V, " || ", Parts, ", ", V, " <- [", E, "]]"], S1}
    end.

%% It only computes: it has no effects, and no variables of its own.
-spec is_pure([element()], state()) -> boolean().
is_pure(Es, S) -> only_computes(Es.filter(E -> not is_space(E)), S).

-spec only_computes([element()], state()) -> boolean().
only_computes([{'.', _}, {atom, _, F}, {group, {'(', _}, Args, _} | T], S) ->
    N = count(Args),
    methods(F, N) !== [] andalso F !== tap andalso F !== then andalso not is_own(F, N + 1, S) andalso is_pure(Args, S) andalso only_computes(T, S);
only_computes([{'.', _}, {K, _, _} | T], S) when K === atom; K === string -> only_computes(T, S);
only_computes([{atom, _, F}, {group, {'(', _}, Args, _} | T], S) ->
    N = count(Args),
    erl_internal:guard_bif(F, N) andalso not is_own(F, N, S) andalso is_pure(Args, S) andalso only_computes(T, S);
only_computes([{K, _, _}, {group, {'(', _}, _, _} | _], _) when K === var -> false;
only_computes([{group, _, _, _}, {group, _, _, _} | _], _) -> false;
only_computes([{helper, _, F}, {group, _, Args, _} | T], S) when F in [in, within, below, range] -> is_pure(Args, S) andalso only_computes(T, S);
only_computes([{group, {O, _}, Inside, _} | T], S) when O in ['(', '[', '{'] -> not query(Inside) andalso is_pure(Inside, S) andalso only_computes(T, S);
only_computes([{sigil_prefix, _, X}, {string, _, _}, {sigil_suffix, _, _} | T], S) when X not in [f, h, i] -> only_computes(T, S);
only_computes([{K, _, _} | T], S) when K in [var, atom, integer, float, char, string] -> only_computes(T, S);
only_computes([{K, _} | T], S) ->
    K in [',', '|', '+', '-', '*', '/', 'div', 'rem', 'band', 'bor', 'bxor', 'bnot', 'bsl', 'bsr', 'and', 'or', 'xor', 'not', 'andalso', 'orelse',
        '++', '--', '==', '/=', '!=', '<', '>', '=<', '<=', '>=', '=:=', '=/=', '===', '!=='] andalso only_computes(T, S);
only_computes(Es, _) -> Es === [].

-spec is_own(atom(), arity(), state()) -> boolean().
is_own(F, N, #{functions := Functions, helpers := Helpers}) -> is_map_key({F, N}, Functions) orelse Helpers.any(({_, _, Fs}) -> {F, N} in Fs).

%% A macro may have any name, and a text may be of ~f or ~h.
-spec has_name(atom(), [element()]) -> boolean().
has_name(N, Es) ->
    Es.any(fun
        ({var, _, V}) -> V === N;
        ({string, _, Text}) -> string:find(Text, atom_to_list(N)) !== nomatch;
        ({'?', _}) -> true;
        ({group, _, Inside, _}) -> has_name(N, Inside);
        (_) -> false
    end).

-spec rename([element()], atom(), atom()) -> [element()].
rename(Es, From, To) ->
    lists:map(fun
        ({var, _, V} = E) when V === From -> token({var, To}, place(E));
        ({group, Open, Inside, Close}) -> {group, Open, rename(Inside, From, To), Close};
        (E) -> E
    end, Es).

-spec remote(module(), atom()) -> code().
remote(self, F) -> atom(F);
remote(M, F) -> [atom(M), ":", atom(F)].

-spec atom(atom()) -> code().
atom(A) -> io_lib:write_atom(A).

-spec dispatch(atom()) -> code().
dispatch(F) -> ["'.", atom_to_list(F), "'"].

%% Value.module:function(Arguments). In these the value is the last argument, or the one in that place.
-spec explicit(module(), atom(), Value :: code(), [element()], state()) -> {code(), state()}.
explicit(M, F, Value, Args, S) ->
    N = count(Args),
    {Code, S1} = inside(Args, S),
    Sep = [", " || N > 0],
    %% These may be evaluated before the value: no one sees it.
    Early = commas(Args, []).all(A -> is_simple(strip(A)) orelse is_function_here(A)) andalso lines(lists:flatten([Value, Code])) === 0,
    case N > 0 andalso subject(M, F, N + 1) of
        false -> {[atom(M), ":", atom(F), "(", Value, Sep, Code, ")"], S1};
        true when Early -> {[atom(M), ":", atom(F), "(", Code, Sep, Value, ")"], S1};
        true -> {["'.", atom_to_list(M), ":", atom_to_list(F), "'(", Value, Sep, Code, ")"], use({explicit, M, F, N}, S1)}
    end.

-spec subject(module(), atom(), arity()) -> boolean().
subject(lists, F, _) -> F not in [append, nthtail, sublist, sum, zip, zip3, zipwith, subtract, duplicate, seq, max, min, last, reverse, merge, ukeymerge, umerge, prefix, suffix, concat, flatten];
subject(maps, F, 2) -> F in [filter, filtermap, find, foreach, get, groups_from_list, is_key, map, remove, take, with, without, fold];
subject(maps, F, N) -> N === 3 andalso F === fold;
subject(M, F, 2) when M in [sets, ordsets, gb_sets] -> F in [add_element, del_element, is_element, filter, map, add, delete, insert, is_member];
subject(proplists, F, 2) -> F in [get_value, get_all_values, get_bool, lookup, lookup_all, delete, is_defined];
subject(queue, F, 2) -> F in [in, in_r, member, filter];
subject(_, _, _) -> false.

%% The types and functions of the modules of -use_helper([a, b]), the last one first: it may change what others do.
-spec type_helpers([element()], file:filename()) -> [helper()].
type_helpers(Form, File) ->
    case attribute(Form) of
        {use_helper, _, G, _} ->
            Modules = case value(G) of L when is_list(L) -> L; M -> [M] end,
            [type_helper(M, filename:dirname(File), place(G)) || M <- Modules.reverse()];
        _ -> []
    end.

-spec type_helper(term(), file:filename(), place()) -> helper().
type_helper(M, Dir, At) ->
    is_atom(M) orelse fail(At, "-use_helper takes names of modules: ~tp", [M]),
    Sources = [F || E <- [".ks", ".erl"], F <- [filename:join(Dir, atom_to_list(M) ++ E)], filelib:is_regular(F)],
    {Types, Exports} = case Sources of
        [Source | _] ->
            {ok, B} = file:read_file(Source),
            Forms = case scan(grammar(unicode:characters_to_list(B))) of {ok, Tokens} -> [tree(F) || F <- forms(Tokens, [])]; _ -> [] end,
            own_type(Forms);
        [] ->
            case code:ensure_loaded(M) of
                {module, _} -> {lists:append([T || {type_helper, T} <- M:module_info(attributes)]), M:module_info(exports)};
                _ -> fail(At, "there is no ~ts.ks nor ~ts.erl in ~ts, and no module with this name", [M, M, Dir])
            end
    end,
    case Types of
        [Type] when is_atom(Type) -> {Type, M, Exports};
        _ -> fail(At, "~ts has no -type_helper(type)", [M])
    end.

%% In such a module, what it exports is for the values of its type, and not for any value.
-spec own_type([[element()]]) -> {[atom()], [{atom(), arity()}]}.
own_type(Forms) ->
    Groups = [{N, G} || F <- Forms, {N, _, G, _} <- [attribute(F)]],
    case [value(G) || {type_helper, G} <- Groups] of
        [] -> {[], []};
        Types -> {Types, lists:append([names(plain([G])) || {export, G} <- Groups])}
    end.

-spec names([element()]) -> [{atom(), arity()}].
names([{atom, _, F}, {'/', _}, {integer, _, N} | T]) -> [{F, N} | names(T)];
names([_ | T]) -> names(T);
names([]) -> [].

%% One clause for each type. The types of the program come first: they are maps or tuples too.
-spec method_function(atom(), arity(), [{atom(), module()}]) -> code().
method_function(F, N, Ours) ->
    Args = lists:sublist(["A", "B", "C"], N),
    Head = fun(P) -> [dispatch(F), "(", lists:join(", ", [P | Args]), ")"] end,
    Call = fun(M) -> [" -> ", remote(M, F), "(", lists:join(", ", ["S" | Args]), ")"] end,
    Own = lists:uniq(({T, _}) -> T, Ours),
    {Native, Tagged} = Own.partition(({T, _}) -> test(T) !== none),
    Clauses = lists:append([[[Head(["#{'__type__' := ", atom(T), "} = S"]), Call(M)], [Head("S"), " when element(1, S) =:= ", atom(T), Call(M)]] || {T, M} <- Tagged])
        ++ [[Head("S"), " when ", test(T), Call(M)] || {T, M} <- Native]
        ++ [[Head("S"), " when ", lists:join("; ", [test(T) || T <- Left]), " -> ", Body] || {Ts, Body} <- methods(F, N), Left <- [Ts -- [T || {T, _} <- Native]], Left !== []],
    [lists:join(";\n", Clauses), ".\n"].

-spec test(atom()) -> none | code().
test(any) -> "true";
test(T) ->
    case T in [list, binary, bitstring, integer, float, number, boolean, atom, map, tuple, pid, reference, port, function] of
        true -> ["is_", atom_to_list(T), "(S)"];
        false -> none
    end.

%% What the types of Erlang have, by name and number of arguments: S is the value, and A and B the arguments.
-spec methods(atom(), non_neg_integer()) -> [{Types :: [atom()], Body :: string()}].
methods(map, 1) -> [{[list], "lists:map(A, S)"}, {[map], "maps:map(A, S)"}];
methods(filter, 1) -> [{[list], "lists:filter(A, S)"}, {[map], "maps:filter(A, S)"}];
methods(foreach, 1) -> [{[list], "lists:foreach(A, S)"}, {[map], "maps:foreach(A, S)"}];
methods(fold, 2) -> [{[list], "lists:foldl(B, A, S)"}, {[map], "maps:fold(B, A, S)"}];
methods(flatmap, 1) -> [{[list], "lists:flatmap(A, S)"}];
methods(any, 1) -> [{[list], "lists:any(A, S)"}, {[binary], "'~any'(A, S)"}];
methods(all, 1) -> [{[list], "lists:all(A, S)"}, {[binary], "not '~any'(fun(C) -> not A(C) end, S)"}];
methods(find, 1) -> [{[list], "case lists:search(A, S) of {value, V} -> V; false -> undefined end"}];
methods(partition, 1) -> [{[list], "lists:partition(A, S)"}];
methods(sort, 0) -> [{[list], "lists:sort(S)"}];
methods(sort, 1) -> [{[list], "lists:sort(A, S)"}];
methods(sort_by, 1) -> [{[list], "[V || {_, V} <- lists:keysort(1, [{A(V), V} || V <- S])]"}];
methods(group_by, 1) -> [{[list], "'~group'([{A(V), V} || V <- S])"}];
methods(unique, 0) -> [{[list], "lists:uniq(S)"}];
methods(reverse, 0) -> [{[list], "lists:reverse(S)"}];
methods(min_by, 1) -> [{[list], "'~best'(S, A, min)"}];
methods(max_by, 1) -> [{[list], "'~best'(S, A, max)"}];
methods(count, 1) -> [{[list], "length([V || V <- S, A(V)])"}];
methods(sum, 0) -> [{[list], "lists:sum(S)"}];
methods(max, 0) -> [{[list], "lists:max(S)"}];
methods(min, 0) -> [{[list], "lists:min(S)"}];
methods(first, 0) -> [{[list], "case S of [V | _] -> V; [] -> undefined end"}];
methods(last, 0) -> [{[list], "case S of [] -> undefined; _ -> lists:last(S) end"}];
methods(nth, 1) -> [{[list], "lists:nth(A, S)"}];
methods(take, 1) -> [{[list], "lists:sublist(S, A)"}];
methods(drop, 1) -> [{[list], "'~drop'(A, S)"}];
methods(append, 1) -> [{[list], "S ++ A"}];
methods(zip, 1) -> [{[list], "lists:zip(S, A)"}];
methods(enumerate, 0) -> [{[list], "lists:enumerate(S)"}];
methods(join, 1) -> [{[list], "iolist_to_binary(lists:join('~f'(A), ['~f'(V) || V <- S]))"}];
methods(contains, 1) -> [{[list], "lists:member(A, S)"}, {[binary], "binary:match(S, A) =/= nomatch"}];
methods(size, 0) -> [{[list], "length(S)"}, {[map], "map_size(S)"}, {[binary], "byte_size(S)"}, {[tuple], "tuple_size(S)"}];
methods(length, 0) -> [{[list], "length(S)"}, {[binary], "string:length(S)"}];
methods(is_empty, 0) -> [{[list], "S =:= []"}, {[map], "map_size(S) =:= 0"}, {[binary], "S =:= <<>>"}];
methods(trim, 0) -> [{[binary, list], "string:trim(S)"}];
methods(compact, 0) -> [{[list], "[V || V <- S, V =/= undefined, V =/= null]"}];
methods(tally, 0) -> [{[list], "lists:foldl(fun(V, M) -> case M of #{V := N} -> M#{V := N + 1}; _ -> M#{V => 1} end end, #{}, S)"}];
methods(chunk, 1) -> [{[list], "'~chunk'(A, A, S, [])"}];
methods(tap, 1) -> [{[any], "A(S), S"}];
methods(then, 1) -> [{[any], "A(S)"}];
%% Not sets:union/2 and the like, whose type is opaque for Dialyzer.
methods(union, 1) -> [{[map], "maps:merge(S, A)"}];
methods(intersect, 1) -> [{[map], "maps:intersect(A, S)"}];
methods(diff, 1) -> [{[map], "maps:without(maps:keys(A), S)"}];
methods(add, 1) -> [{[map], "S#{A => []}"}];
methods(is_subset, 1) -> [{[map], "map_size(S) =< map_size(A) andalso '~subset'(maps:next(maps:iterator(S)), A)"}];
methods(uppercase, 0) -> [{[binary, list], "string:uppercase(S)"}];
methods(lowercase, 0) -> [{[binary, list], "string:lowercase(S)"}];
%% In a binary these look at the bytes, as binary:match/2 of `in` does: a text that came from outside may not be UTF-8.
methods(split, 1) -> [{[binary], "binary:split(S, '~f'(A), [global])"}, {[list], "string:split(S, A, all)"}];
methods(replace, 2) -> [{[binary], "binary:replace(S, '~f'(A), '~f'(B), [global])"}, {[list], "unicode:characters_to_list(string:replace(S, A, B, all))"}];
methods(starts_with, 1) -> [{[binary], "case '~f'(A) of P -> case S of <<P:(byte_size(P))/binary, _/binary>> -> true; _ -> false end end"}, {[list], "string:prefix(S, A) =/= nomatch"}];
methods(ends_with, 1) -> [{[binary], "case '~f'(A) of P -> binary:longest_common_suffix([S, P]) =:= byte_size(P) end"}, {[list], "lists:suffix(A, S)"}];
methods(slice, 1) -> [{[binary, list], "string:slice(S, A)"}];
methods(slice, 2) -> [{[binary, list], "string:slice(S, A, B)"}];
methods(to_integer, 0) -> [{[binary], "binary_to_integer(S)"}, {[list], "list_to_integer(S)"}];
methods(to_float, 0) -> [{[binary], "case string:to_integer(S) of {V, <<>>} -> float(V); _ -> binary_to_float(S) end"}, {[number], "float(S)"}];
methods(to_binary, 0) -> [{[binary, number, atom, list], "'~f'(S)"}];
methods(to_list, 0) -> [{[map], "maps:to_list(S)"}, {[binary], "unicode:characters_to_list(S)"}, {[tuple], "tuple_to_list(S)"}];
methods(to_map, 0) -> [{[list], "maps:from_list(S)"}];
methods(to_set, 0) -> [{[list], "#{V => [] || V <- S}"}];
methods(is_even, 0) -> [{[integer], "S rem 2 =:= 0"}];
methods(is_odd, 0) -> [{[integer], "S rem 2 =/= 0"}];
methods(abs, 0) -> [{[number], "abs(S)"}];
methods(round, 0) -> [{[number], "round(S)"}];
methods(clamp, 2) -> [{[number], "min(max(S, A), B)"}];
methods(times, 1) -> [{[integer], "[A(V) || V <- lists:seq(1, S)]"}];
methods(keys, 0) -> [{[map], "maps:keys(S)"}];
methods(values, 0) -> [{[map], "maps:values(S)"}];
methods(merge, 1) -> [{[map], "maps:merge(S, A)"}];
methods(with, 1) -> [{[map], "maps:with(A, S)"}];
methods(without, 1) -> [{[map], "maps:without(A, S)"}];
methods(has_key, 1) -> [{[map], "is_map_key(A, S)"}];
methods(get, 1) -> [{[map], "map_get(A, S)"}];
methods(get, 2) -> [{[map], "maps:get(A, S, B)"}];
methods(put, 2) -> [{[map], "S#{A => B}"}];
%% json is the one of OTP. The mark of a type of the program does not go to the text.
methods(to_json, 0) -> [{[any], "iolist_to_binary(json:encode(S, fun Encode(#{'__type__' := _} = M, E) -> Encode(maps:remove('__type__', M), E); Encode(V, E) -> json:encode_value(V, E) end))"}];
methods(from_json, 0) -> [{[binary], "json:decode(S)"}];
methods(remove, 1) -> [{[map], "maps:remove(A, S)"}];
methods(_, _) -> [].

%% -------------------------------------------------------------------
%% Queries: [from X in L where C let Y = E orderby K desc limit N select V]
%%
%%   [V@1 || X <- L, C, Y <- [E], V@1 <- [V]]
%%
%% The parts stay in the order in which they are written, and so in their
%% lines. In one line, V goes to the front, as anyone would write it.
%% -------------------------------------------------------------------

-define(WORDS, [from, in, where, 'let', orderby, groupby, limit, offset, select]).

%% Two values together mean nothing in Erlang.
-spec query([element()]) -> boolean().
query(Inside) ->
    case skip(Inside) of
        [{atom, _, from}, {white_space, _, _} | T] ->
            case skip(T) of
                [{O, _} | _] -> O === '#';
                [{K, _, _} | _] -> K === var orelse K === atom orelse K === integer;
                [{group, {O, _}, _, _} | _] -> O !== '(';
                _ -> false
            end;
        _ -> false
    end.

-spec query(list | binary | map, element(), state()) -> {code(), state()}.
query(Kind, {group, Open, Inside, _}, S0) ->
    At = place(Open),
    {Space, [_ | T]} = lists:splitwith(fun is_space/1, Inside),
    Clauses = sources(clauses(T, from, place(hd(skip(Inside))), [], false)),
    Lines = lines(lists:flatten([text(E) || E <- Inside])),
    {Parts, Q, S2} = qualifiers(Clauses, #{order => none, group => none, take => none, select => none}, [], S0),
    #{order := Order, group := Group, take := Take, select := Select} = Q,
    {SelectAt, Selected} = case Select of none -> fail(At, "the query has no select", []); _ -> Select end,
    Kind !== map andalso Group !== none andalso fail(At, "groupby makes a map: #{from ... groupby ... select ...}", []),
    Kind === binary andalso Group !== none andalso fail(At, "groupby makes a map", []),
    {Give, S20} = Order === none andalso Take !== none ? variable(S2) : {"", S2},
    {Wrap, S3} = lists:foldl(fun
        ({_, none}, Acc) -> Acc;
        ({group, _}, {W, X}) -> {["'~group'(" | W], use(group, X)};
        ({order, {_, Dirs}}, {W, X}) -> {["'~order'(", case lists:usort(Dirs) of [D] -> D; _ -> ["[", lists:join(", ", Dirs), "]"] end, ", " | W], use(order, X)};
        ({take, {Offset, Limit}}, {W, X}) when Order === none, Limit !== "infinity" ->
            {["'~limit'(", Offset, ", ", Limit, ", fun(", Give, ") -> " | W], use(limit, use(take, X))};
        ({take, {Offset, Limit}}, {W, X}) -> {["'~take'(", Offset, ", ", Limit, ", " | W], use(take, X)}
    end, {"", S20}, [{order, Order}, {take, Take}, {group, Group}]),
    %% With no order, the limit ends the search.
    Ends = Order === none andalso is_tuple(Take) andalso element(2, Take) !== "infinity",
    Closing = [[")" || Order !== none], [Ends ? " end)" : ")" || Take !== none], [")" || Group !== none]],
    Item = fun(V) -> (Ends ? [Give, "(", item(Order, Group, V), ")"] : item(Order, Group, V)) end,
    Short = Lines === 0 andalso Wrap === "",
    Pre = [text(E) || E <- Space],
    Quals = lists:join(",", Parts),
    case split_pair(Selected) of
        {Key, Value} when Kind === map, Group === none ->
            {K, Sa} = inside(Key, S3), {V, Sb} = inside(Value, Sa),
            case Short of
                true -> {["#{", lists:flatten(K).trim(), " => ", lists:flatten(V).trim(), " || ", Pre, Quals, "}"], Sb};
                false ->
                    {V1, Sc} = variable(Sb), {V2, Sd} = variable(Sc),
                    Last = [", ", V1, " <- [", K, "], ", V2, " <- [", V, "]"],
                    case Wrap of
                        "" -> {["#{", V1, " => ", V2, " || ", Pre, Quals, Last, "}"], Sd};
                        _ -> {["maps:from_list(", Wrap, "[", Item([${, V1, ", ", V2, $}]), " || ", Pre, Quals, Last, "]", Closing, ")"], Sd}
                    end
            end;
        {_, _} -> fail(SelectAt, "only #{from ...} without groupby selects Key => Value", []);
        none when Kind === map, Group === none -> fail(SelectAt, "a map needs select Key => Value, or a groupby", []);
        none ->
            {V, Sa} = inside(Selected, S3),
            Plain = lists:flatten(V).trim(),
            Bits = Kind === binary andalso Wrap === "",
            IsBits = case strip(Selected) of [G] -> is_group(G, '<<'); _ -> false end,
            if
                Short, Bits, IsBits -> {["<< ", Plain, " || ", Pre, Quals, " >>"], Sa};
                Short, not Bits, Kind !== binary -> {["[", Plain, " || ", Pre, Quals, "]"], Sa};
                true ->
                    {V1, Sb} = variable(Sa),
                    Last = [", ", V1, " <- [", V, "]"],
                    case Bits of
                        true -> {["<< <<", V1, "/bitstring>> || ", Pre, Quals, Last, " >>"], Sb};
                        false ->
                            List = [Wrap, "[", Item(V1), " || ", Pre, Quals, Last, "]", Closing],
                            {case Kind of binary -> ["list_to_bitstring(", List, ")"]; _ -> List end, Sb}
                    end
            end
    end.

-spec item(Order :: none | {code(), [string()]}, Group :: none | code(), code()) -> code().
item(Order, Group, V) ->
    V1 = case Group of none -> V; _ -> [${, Group, ", ", V, $}] end,
    case Order of none -> V1; {K, _} -> [${, K, ", ", V1, $}] end.

%% [{Word, Place, Elements}]. A word is one of the query only after a value: P.select and {select, 1} are not.
-spec clauses([element()], Word :: atom(), place(), Acc :: [element()], Ended :: boolean()) -> [part()].
clauses([E | T], Word, At, Acc, Ended) ->
    Name = case E of {atom, _, A} -> A; {'let', _} -> 'let'; _ -> none end,
    IsWord = Name !== in orelse Word === from orelse Word === in,
    case Ended andalso IsWord andalso lists:member(Name, ?WORDS) of
        true -> [{Word, At, Acc.reverse()} | clauses(T, Name, place(E), [], false)];
        false -> clauses(T, Word, At, [E | Acc], is_space(E) ? Ended : ends(E))
    end;
clauses([], Word, At, Acc, _) -> [{Word, At, Acc.reverse()}].

-spec ends(element()) -> boolean().
ends({group, _, _, _}) -> true;
ends({K, _, _}) -> K in [var, atom, integer, float, char, string, sigil_suffix];
ends({Word, _}) -> erl_scan:reserved_word(Word) andalso Word not in ['andalso', 'orelse', 'and', 'or', 'not', 'xor', 'div', 'rem', 'band', 'bor', 'bxor', 'bnot', 'bsl', 'bsr', 'catch', 'of', 'when', 'let', 'fun'];
ends(_) -> false.

%% from A in X, B in Y: a from and its in are {source, Place, Pattern, List}.
-spec sources([part()]) -> [part()].
sources([{from, At, Pattern}, {in, _, Es} | T]) ->
    case T of
        [{in, At1, _} | _] ->
            {After, Before} = lists:splitwith(E -> element(1, E) !== ',', Es.reverse()),
            Before !== [] orelse fail(At1, "there is an in without its from", []),
            Next = case lists:splitwith(fun is_space/1, After.reverse()) of {Sp, [{atom, _, from} | N]} -> Sp ++ N; {Sp, N} -> Sp ++ N end,
            [{source, At, Pattern, tl(Before).reverse()} | sources([{from, At1, Next} | T])];
        _ -> [{source, At, Pattern, Es} | sources(T)]
    end;
sources([{from, At, _} | _]) -> fail(At, "from needs its in: from X in List", []);
sources([{in, At, _} | _]) -> fail(At, "there is an in without its from", []);
sources([H | T]) -> [H | sources(T)];
sources([]) -> [].

-spec qualifiers([part()], map(), Acc :: [code()], state()) -> {[code()], map(), state()}.
qualifiers([], Q, Acc, S) -> {Acc.reverse(), Q, S};
qualifiers([{source, At, Pattern, From} | T], Q, Acc, S) ->
    (skip(Pattern) !== [] andalso skip(From) !== []) orelse fail(At, "from needs its in: from X in List", []),
    {Code, S1} = case split_pair(Pattern) of
        {K, V} -> {P1, Sa} = walk(K, S), {P2, Sb} = walk(V, Sa), {[P1, ":=", P2], Sb};
        none -> walk(Pattern, S)
    end,
    Arrow = case strip(Pattern) of [G] -> is_group(G, '<<') ? "<=" : "<-"; _ -> "<-" end,
    {Code1, S2} = case {strip(From), S} of
        {[{atom, _, ets}, {group, {'(', _}, Tab, _}], #{functions := Fs}} when not is_map_key({ets, 1}, Fs) ->
            {TabCode, Sc} = inside(Tab, S1),
            Before = [text(E) || E <- lists:takewhile(fun is_space/1, From)],
            After = [text(E) || E <- lists:takewhile(fun is_space/1, From.reverse()).reverse()],
            {[Before, "ets:select(", TabCode, ", ", match_spec(Pattern, T), ")", After], Sc};
        _ -> inside(From, S1)
    end,
    qualifiers(T, Q, [[Code, Arrow, Code1] | Acc], S2);
qualifiers([{where, At, Es} | T], Q, Acc, S) -> something(Es, where, At), {Code, S1} = walk(Es, S), qualifiers(T, Q, [Code | Acc], S1);
qualifiers([{'let', At, Es} | T], Q, Acc, S) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Es),
    case Rest of
        [{var, _, _} = V | T1] ->
            case lists:splitwith(fun is_space/1, T1) of
                {Space1, [{'=', _} | Value]} ->
                    something(Value, 'let', At),
                    {Code, S1} = walk(Value, S),
                    qualifiers(T, Q, [[[text(E) || E <- Space], text(V), [text(E) || E <- Space1], "<- [", Code, "]"] | Acc], S1);
                _ -> fail(At, "let is written as let Name = Value", [])
            end;
        _ -> fail(At, "let is written as let Name = Value", [])
    end;
qualifiers([{orderby, At, Es} | T], Q, Acc, S) ->
    once(order, orderby, At, Q),
    something(Es, orderby, At),
    {Keys, Dirs} = lists:unzip([direction(K) || K <- commas(Es, [])]),
    {Codes, S1} = lists:mapfoldl(fun walk/2, S, Keys),
    {V, S2} = variable(S1),
    %% Two or more are compared as a list.
    {Open, Close} = Dirs === [hd(Dirs)] ? {"[", "]"} : {"[[", "]]"},
    qualifiers(T, Q#{order := {V, Dirs}}, [[" ", V, " <- ", Open, lists:join(",", Codes), Close] | Acc], S2);
qualifiers([{groupby, At, Es} | T], Q, Acc, S) ->
    once(group, groupby, At, Q),
    something(Es, groupby, At),
    {Code, S1} = walk(Es, S),
    {V, S2} = variable(S1),
    qualifiers(T, Q#{group := V}, [[" ", V, " <- [", Code, "]"] | Acc], S2);
%% These are for the whole list, so they go before it. Their lines stay.
qualifiers([{Word, At, Es} | T], Q = #{take := Take}, Acc, S) when Word in [limit, offset] ->
    something(Es, Word, At),
    {Code, S1} = walk(strip(Es), S),
    Text = lists:flatten(Code),
    lines(Text) === 0 orelse fail(At, "~s has to be in one line", [Word]),
    {Offset, Limit} = case Take of none -> {"0", "infinity"}; _ -> Take end,
    Take1 = case Word of
        limit when Limit === "infinity" -> {Offset, Text};
        offset when Offset === "0" -> {Text, Limit};
        _ -> fail(At, "there are two ~s", [Word])
    end,
    [Last | Acc1] = Acc,
    qualifiers(T, Q#{take := Take1}, [[Last | [text(E) || E <- Es, is_space(E)]] | Acc1], S1);
qualifiers([{select, At, Es}], Q, Acc, S) -> something(Es, select, At), qualifiers([], Q#{select := {At, Es}}, Acc, S);
qualifiers([{select, _, _}, {_, At, _} | _], _, _, _) -> fail(At, "select is the last part of a query", []).

-spec something([element()], Word :: atom(), place()) -> true.
something(Es, Word, At) -> skip(Es) !== [] orelse fail(At, "there is nothing after ~s", [Word]).

-spec once(Field :: atom(), Word :: atom(), place(), map()) -> true.
once(Field, Word, At, Q) -> map_get(Field, Q) === none orelse fail(At, "there are two ~s", [Word]).

%% Key => Value
-spec split_pair([element()]) -> none | {[element()], [element()]}.
split_pair(Es) ->
    case lists:splitwith(E -> element(1, E) !== '=>', Es) of {K, [_ | V]} -> {K, V}; _ -> none end.

-spec commas([element()], Acc :: [[element()]]) -> [[element()]].
commas(Es, Acc) ->
    case lists:splitwith(E -> element(1, E) !== ',', Es) of
        {L, [_ | T]} -> commas(T, [L | Acc]);
        {L, []} -> lists:reverse([L | Acc])
    end.

-spec direction([element()]) -> {[element()], string()}.
direction(Es) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Es.reverse()),
    case Rest of
        [{atom, _, D}, B | T] when D in [asc, desc] ->
            is_space(B) ? {lists:reverse(T, Space.reverse()), atom_to_list(D)} : {Es, "asc"};
        _ -> {Es, "asc"}
    end.

%% -------------------------------------------------------------------
%% from {Id, P} in ets(Table) where Id === Key
%%
%% The table is asked only for the rows that the pattern and the simplest
%% conditions allow, by its key when it is known. The conditions stay in the
%% query too, so here it is enough never to leave out a row that serves.
%% -------------------------------------------------------------------

-spec match_spec([element()], [part()]) -> code().
match_spec(Pattern0, Next0) ->
    Pattern = sigils(Pattern0),
    Next = [case P of {where, At, Es} -> {where, At, sigils(Es)}; _ -> P end || P <- Next0],
    Bound = [N || {var, _, N} <- plain(Pattern)] ++ lists:append([bound(C) || C <- Next]),
    Conditions = lists:append([conditions(Es) || {where, _, Es} <- Next]),
    Known = [C || {N, _, V} = C <- Conditions, N in Bound, [] === [X || {var, _, X} <- plain([V]), X in ['_' | Bound]]],
    Equal = #{N => constant(V) || {N, '=:=', V} <- Known},
    Names = lists:uniq([N || {var, _, N} <- plain(Pattern), N !== '_', not is_map_key(N, Equal)]),
    Numbers = #{N => ["'$", integer_to_list(I), "'"] || {I, N} <- lists:enumerate(Names)},
    try pattern(strip(Pattern), Equal, Numbers) of
        Head -> ["[{", Head, ", [", lists:join(", ", [["{'", atom_to_list(Op), "', ", map_get(N, Numbers), ", {const, ", constant(V), "}}"] || {N, Op, V} <- Known, is_map_key(N, Numbers)]), "], ['$_']}]"]
    catch throw:any -> "[{'_', [], ['$_']}]"
    end.

%% A text with a sigil is one element: ~"a".
-spec sigils([element()]) -> [element()].
sigils([{sigil_prefix, _, X} = A, B, C | T]) when X !== f, X !== h, X !== i -> [{raw, lists:append([text(A), text(B), text(C)])} | sigils(T)];
sigils([{group, Open, Inside, Close} | T]) -> [{group, Open, sigils(Inside), Close} | sigils(T)];
sigils([E | T]) -> [E | sigils(T)];
sigils([]) -> [].

-spec bound(part()) -> [atom()].
bound({source, _, P, _}) -> [N || {var, _, N} <- plain(P)];
bound({'let', _, Es}) -> [N || {var, _, N} <- skip(Es).take(1)];
bound(_) -> [].

%% Variable Operator Value, of what is joined only by andalso.
-spec conditions([element()]) -> [{atom(), atom(), element()}].
conditions(Es) ->
    Flat = [E || E <- Es, not is_space(E)],
    case Flat.any(E -> element(1, E) in ['orelse', 'or', 'xor', 'not', '=', 'catch', '->']) of
        true -> [];
        false -> conditions(Flat, [], [])
    end.

-spec conditions([element()], Acc :: [element()], [{atom(), atom(), element()}]) -> [{atom(), atom(), element()}].
conditions([E | T], Acc, All) when element(1, E) === 'andalso'; element(1, E) === ',' -> conditions(T, [], condition(Acc.reverse()) ++ All);
conditions([E | T], Acc, All) -> conditions(T, [E | Acc], All);
conditions([], Acc, All) -> condition(Acc.reverse()) ++ All.

%% X in A..B is (X >= A andalso X =< B).
-spec condition([element()]) -> [{atom(), atom(), element()}].
condition([{group, {'(', _}, Inside, _}]) -> conditions(Inside);
condition([A, {Op, _}, B]) ->
    case lists:keyfind(Op, 1, [{'=:=', '=:='}, {'=/=', '=/='}, {'==', '=='}, {'/=', '/='}, {'<', '>'}, {'>', '<'}, {'>=', '=<'}, {'=<', '>='}]) of
        {_, Other} -> [{N, Op, B} || {var, _, N} <- [A], is_constant(B)] ++ [{N, Other, A} || {var, _, N} <- [B], is_constant(A)];
        false -> []
    end;
condition(_) -> [].

%% A variable, a literal, or a tuple or list of them. Of the binaries, those with only texts and numbers.
-spec is_constant(element()) -> boolean().
is_constant({raw, _}) -> true;
is_constant({group, {'<<', _}, Inside, _}) -> Inside.all(fun({K, _}) -> K in [',', '/']; ({atom, _, T}) -> T === utf8; ({K, _, _}) -> K in [integer, char, string, white_space]; (_) -> false end);
is_constant({group, {O, _}, Inside, _}) -> (O === '{' orelse O === '[') andalso Inside.all(E -> element(1, E) === ',' orelse is_space(E) orelse is_constant(E));
is_constant({K, _, _}) -> K in [var, atom, integer, float, char, string];
is_constant(_) -> false.

-spec constant(element()) -> code().
constant(V) -> lists:join(" ", [text(T) || T <- plain([V])]).

%% The pattern as a term. What a term can not say accepts everything.
-spec pattern([element()], Equal :: #{atom() => code()}, Numbers :: #{atom() => code()}) -> code().
pattern([], _, _) -> [];
pattern([E | T], Equal, Numbers) ->
    Code = case E of
        {var, _, N} -> case Equal of #{N := V} -> V; _ -> maps:get(N, Numbers, "'_'") end;
        {group, {O, _}, Inside, _} when O in ['{', '['] -> [atom_to_list(O), pattern(Inside, Equal, Numbers), case O of '{' -> "}"; _ -> "]" end];
        {K, _, _} when K in [atom, integer, float, char, string] -> text(E);
        {raw, Text} -> Text;
        {group, {'<<', _}, _, _} -> is_constant(E) ? constant(E) : throw(any);
        {white_space, _, _} -> " ";
        {comment, _, _} -> "";
        {':=', _} -> "=>";
        {O, _} when O in [',', '|'] -> text(E);
        {'#', _} -> case T of [G | _] -> is_group(G, '{') ? "#" : throw(any); _ -> throw(any) end;
        _ -> throw(any)
    end,
    [Code | pattern(T, Equal, Numbers)].

%% -------------------------------------------------------------------
%% Texts with Values
%% -------------------------------------------------------------------

%% One binary, made at once. Source is how the text is written, that may have more lines than Value: """.
-spec interpolate(f | h | i, string(), Source :: string(), place(), state()) -> {code(), state()}.
interpolate(Sigil, Value, Source, At, S) ->
    Lines = lines(Source),
    Before = case Source of "\"\"\"" ++ _ -> 1; _ -> 0 end,
    %% A new line of the value may also be \n, in the same line of the file.
    Same = Lines === lines(Value) + 2 * Before,
    {Parts, S1} = parts(Value, Sigil, Same, At, [], S),
    First = [$\n || Same, Before === 1],
    Code = case Parts of
        %% It is a binary already.
        [{value, Code0}] when Sigil !== i -> [First, Code0];
        _ when Sigil === i -> ["[", First, lists:join(", ", [K === text ? ["<<", P, ">>"] : P || {K, P} <- Parts]), "]"];
        _ -> ["<<", First, lists:join(", ", [K === text ? P : ["(", P, ")/binary"] || {K, P} <- Parts]), ">>"]
    end,
    Code1 = [Code, lists:duplicate(max(0, Lines - lines(lists:flatten(Code))), $\n)],
    case Sigil of h -> {["{safe, ", Code1, "}"], S1}; _ -> {Code1, S1} end.

-spec lines(string()) -> non_neg_integer().
lines(Text) -> length([1 || $\n <- Text]).

-spec parts(string(), f | h | i, Same :: boolean(), place(), Acc, state()) -> {Acc, state()} when Acc :: [{text | value, code()}].
parts(Text, Sigil, Same, At, Acc, S) ->
    case string:split(Text, "{{") of
        [Rest] -> {lists:reverse([{text, literal(Rest, Same)} || Rest !== ""] ++ Acc), S};
        [Before, Inside] ->
            {Code, Align, Format, Rest, S1} = expression(Inside, "", At, S),
            {Code1, S2} = format(Format, Code, S1),
            {Code2, S3} = align(Align, Code1, S2),
            %% What is formatted is a binary already, but may have what means something in HTML.
            {Code3, S4} = case Sigil of
                _ when Sigil !== h, Format !== ""; Sigil !== h, Align !== "" -> {Code2, S3};
                _ -> {["'~", atom_to_list(Sigil), "'(", Code2, ")"], use(Sigil, S3)}
            end,
            parts(Rest, Sigil, Same, At, [{value, Code3} | [{text, literal(Before, Same)} || Before !== ""] ++ Acc], S4)
    end.

-spec literal(string(), Same :: boolean()) -> code().
literal(Text, true) ->
    [lists:join("\n", [quote(L) || L <- keep_lines(Text)]), "/utf8"];
literal(Text, false) -> [quote(Text), "/utf8"].

-spec quote(string()) -> code().
quote(Text) -> [$", [case C of $" -> "\\\""; $\\ -> "\\\\"; $\n -> "\\n"; $\r -> "\\r"; _ when C < 32; C === 127 -> io_lib:format("\\x{~.16B}", [C]); _ -> C end || C <- Text], $"].

-spec keep_lines(string()) -> [string()].
keep_lines(Text) ->
    case string:split(Text, "\n") of [Last] -> [Last]; [L, Rest] -> [L ++ "\n" | keep_lines(Rest)] end.

%% It ends in the first "}}" with which it is complete: {{#{a => #{b => 1}}}}.
-spec expression(string(), Before :: string(), place(), state()) -> {code(), Align :: string(), Format :: string(), Rest :: string(), state()}.
expression(Text, Before, At, S) ->
    case string:split(Text, "}}") of
        [_] ->
            [Shown | _] = string:split(Before ++ Text, "}}"),
            fail(At, "\"{{\" without an expression and its \"}}\": ~ts~ts", [string:slice(Shown, 0, 60), why(Shown, At, S)]);
        [Part, Rest] ->
            All = Before ++ Part,
            Formats = case re:run(All, ?FORMAT, [dotall, unicode, {capture, all_but_first, list}]) of
                {match, [E, Align, Format]} -> [{E, Align, Format}];
                {match, [E, Align]} -> [{E, Align, ""}];
                _ -> []
            end,
            case [{Code, A, F, S1} || {E, A, F} <- [{All, "", ""} | Formats], {ok, Code, S1} <- [complete(E, At, S)]] of
                [{Code, A, F, S1} | _] -> {Code, A, F, Rest, S1};
                [] -> expression("}" ++ Rest, All ++ "}", At, S)
            end
    end.

%% a:b alone means nothing in Erlang: it is a value and its format.
-spec complete(string(), place(), state()) -> no | {ok, code(), state()}.
complete(Text, At, S) ->
    case parse(Text, At, S) of
        {ok, Code, [E], S1} -> is_format(E) ? no : {ok, Code, S1};
        _ -> no
    end.

-spec is_format(erl_parse:abstract_expr()) -> boolean().
is_format({remote, _, _, _}) -> true;
is_format({op, _, _, A}) -> is_format(A);
is_format({op, _, _, _, B}) -> is_format(B);
is_format({'case', _, _, Clauses}) -> Clauses.any(({clause, _, _, _, Body}) -> is_format(lists:last(Body)));
is_format(_) -> false.

-spec parse(string(), place(), state()) -> {ok, code(), [erl_parse:abstract_expr()], state()} | {error, code()}.
parse(Text, At, S) ->
    case scan(Text) of
        {ok, Tokens} ->
            Tree = tree(Tokens),
            %% With a { still open the text goes on, after this }}.
            Open = [1 || {O, _} <- Tree, O in ['(', '[', '{', '<<', 'begin', 'case', 'if', 'receive', 'try', 'fun']] !== [],
            {Code, S1} = try walk(Open ? Tree : level(Tree, false, code), S) catch throw:{?MODULE, _, Reason} -> throw({?MODULE, At, Reason}) end,
            {ok, Plain, End} = erl_scan:string(lists:flatten(io_lib:format("~ts", [Code])), 1),
            %% ?NAME is an expression as NAME is.
            case erl_parse:parse_exprs([T || T <- Plain, element(1, T) !== '?'] ++ [{dot, End}]) of
                {ok, Es} -> {ok, Code, Es, S1};
                {error, {_, M, Why}} -> {error, M:format_error(Why)}
            end;
        {error, {_, M, Why}} -> {error, M:format_error(Why)}
    end.

-spec why(string(), place(), state()) -> code().
why(Text, At, S) -> case parse(Text, At, S) of {error, Why} -> [" (", Why, ")"]; _ -> "" end.

%% -------------------------------------------------------------------
%% Formats: {{Value:Format}}
%% -------------------------------------------------------------------

-spec format(string(), code(), state()) -> {code(), state()}.
format("", Code, S) -> {Code, S};
format("p", Code, S) -> {["'~f'(io_lib:format(\"~tp\", [", Code, "]))"], use(f, S)};
format("." ++ Digits, Code, S) -> {["float_to_binary(float(", Code, "), [{decimals, ", lists:droplast(Digits), "}])"], S};
format(Format, Code, S) ->
    {Width, Base} = case Format of "0" ++ W -> {lists:droplast(W), lists:last(W)}; [B] -> {"0", B} end,
    case {Width, Base} of
        {"0", $d} -> {["integer_to_binary(", Code, ")"], S};
        {"0", $b} -> {["integer_to_binary(", Code, ", 2)"], S};
        {"0", $X} -> {["integer_to_binary(", Code, ", 16)"], S};
        _ -> number(Width, Base, Code, S)
    end.

-spec number(Width :: string(), char(), code(), state()) -> {code(), state()}.
number(Width, Base, Code, S) ->
    {["'~d'(", Code, ", ", case Base of $d -> "10"; $b -> "2"; $X -> "16"; $x -> "-16" end, ", ", Width, ")"], use(d, S)}.

-spec align(string(), code(), state()) -> {code(), state()}.
align("", Code, S) -> {Code, S};
align([Side | Width], Code, S) -> {["'~a'(", Code, ", ", case Side of $< -> "trailing"; $> -> "leading" end, ", ", Width, ")"], use(a, S)}.

%% The functions go inside the module: what is made needs nothing of Kylix. ~f is used by others.
-spec helpers([term()]) -> code().
helpers(Used) ->
    Others = [drop, subset, chunk, group, best, any],
    Text = lists:flatten([helper(U) || U <- lists:usort(Used), U !== f, U not in Others]),
    Needs = fun(H) -> H in Used orelse string:find(Text, "'~" ++ atom_to_list(H) ++ "'(") !== nomatch end,
    case lists:flatten([[helper(H) || H <- [f | Others], Needs(H)], Text]) of
        "" -> "";
        All -> [quiet(All), All]
    end.

%% They take every type: that a module uses one with lists only is not something for Dialyzer to tell.
-spec quiet(string()) -> code().
quiet(Text) ->
    {ok, Ts, _} = erl_scan:string(Text),
    Heads = lists:usort([io_lib:format("~tp/~p", [N, A]) || F <- forms(Ts, []), {ok, {function, _, N, A, _}} <- [erl_parse:parse_form(F)]]),
    ["-dialyzer({nowarn_function, [", lists:join(", ", Heads), "]}).\n"].


-spec helper(term()) -> code().
helper({method, F, N, Ours}) -> method_function(F, N, Ours);
helper({hidden, F, N, M, {L, _}}) ->
    io_lib:format("-warning(\"line ~w: .~ts() calls ~ts/~w of this module, and not the one of ~ts\").\n", [L, atom(F), atom(F), N + 1, M]);
helper({explicit, M, F, N}) ->
    Args = lists:sublist(["A", "B", "C"], N),
    ["'.", atom_to_list(M), ":", atom_to_list(F), "'(", lists:join(", ", ["S" | Args]), ") -> ", atom(M), ":", atom(F), "(", lists:join(", ", Args ++ ["S"]), ").\n"];
helper(in) ->
    "'~in'(X, L) when is_list(L) -> lists:member(X, L);\n"
    "'~in'(X, M) when is_map(M) -> is_map_key(X, M);\n"
    "'~in'(X, B) when is_binary(B) -> binary:match(B, X) =/= nomatch.\n";
helper(safe) ->
    "'~safe'({ok, _} = V) -> V;\n"
    "'~safe'({error, _} = V) -> V;\n"
    "'~safe'(V) -> {ok, V}.\n";
helper(within) -> "'~within'(X, A, B) -> X >= A andalso X =< B.\n";
helper(below) -> "'~below'(X, A, B) -> X >= A andalso X < B.\n";
helper(range) ->
    "'~range'(A, B) when A =< B -> lists:seq(A, B);\n"
    "'~range'(_, _) -> [].\n";
helper(any) ->
    "'~any'(F, <<C, T/binary>>) -> F(C) orelse '~any'(F, T);\n"
    "'~any'(_, <<>>) -> false.\n";
helper(chunk) ->
    "'~chunk'(N, _, _, _) when not is_integer(N); N < 1 -> error(badarg);\n"
    "'~chunk'(_, _, [], []) -> [];\n"
    "'~chunk'(_, _, [], Part) -> [lists:reverse(Part)];\n"
    "'~chunk'(N, 0, L, Part) -> [lists:reverse(Part) | '~chunk'(N, N, L, [])];\n"
    "'~chunk'(N, I, [H | T], Part) -> '~chunk'(N, I - 1, T, [H | Part]).\n";
helper(get) ->
    "'~get'(_, undefined) -> undefined;\n"
    "'~get'(_, null) -> undefined;\n"
    "'~get'(K, M) -> maps:get(K, M, undefined).\n";
helper('or') ->
    "'~or'(undefined, D) -> D;\n"
    "'~or'(null, D) -> D;\n"
    "'~or'(V, _) -> V.\n";
helper('else') ->
    "'~else'(undefined, F) -> F();\n"
    "'~else'(null, F) -> F();\n"
    "'~else'(V, _) -> V.\n";
helper(order) ->
    "'~order'(asc, L) -> [V || {_, V} <- lists:keysort(1, L)];\n"
    "'~order'(desc, L) -> '~order'(asc, lists:reverse(L), []);\n"
    "'~order'(Dirs, L) -> [V || {_, V} <- lists:sort(fun({A, _}, {B, _}) -> '~before'(Dirs, A, B) end, L)].\n"
    "'~order'(asc, L, Acc) -> lists:foldl(fun({_, V}, Vs) -> [V | Vs] end, Acc, lists:keysort(1, L)).\n"
    "'~before'([D | T], [A | As], [B | Bs]) -> if A == B -> '~before'(T, As, Bs); D =:= asc -> A < B; true -> A > B end;\n"
    "'~before'([], [], []) -> true.\n";
helper(take) ->
    "'~take'(0, infinity, L) -> L;\n"
    "'~take'(0, N, L) -> lists:sublist(L, N);\n"
    "'~take'(O, N, L) -> '~take'(0, N, '~drop'(O, L)).\n";
helper(drop) ->
    "'~drop'(0, L) -> L;\n"
    "'~drop'(N, []) when is_integer(N), N > 0 -> [];\n"
    "'~drop'(N, [_ | T]) when is_integer(N), N > 0 -> '~drop'(N - 1, T).\n";
helper(subset) ->
    "'~subset'({K, _, I}, A) -> is_map_key(K, A) andalso '~subset'(maps:next(I), A);\n"
    "'~subset'(none, _) -> true.\n";
helper(limit) ->
    %% F gives each value to a fun, that ends all when there are enough. What is not a number is for '~take' to tell.
    "'~limit'(O, N, F) when is_integer(O), O >= 0, is_integer(N), N > 0 ->\n"
    "    K = {'~limit', make_ref()},\n"
    "    put(K, {O + N, []}),\n"
    "    try\n"
    "        F(fun(V) -> case get(K) of {1, L} -> put(K, {0, [V | L]}), throw(K); {I, L} -> put(K, {I - 1, [V | L]}) end end),\n"
    "        '~drop'(O, lists:reverse(element(2, get(K))))\n"
    "    catch throw:K -> '~drop'(O, lists:reverse(element(2, get(K))))\n"
    "    after erase(K)\n"
    "    end;\n"
    "'~limit'(O, N, F) -> '~take'(O, N, F(fun(V) -> V end)).\n";
helper(group) ->
    "'~group'(L) -> '~group'(lists:reverse(L), #{}).\n"
    "'~group'([{K, V} | T], M) -> case M of #{K := Vs} -> '~group'(T, M#{K := [V | Vs]}); _ -> '~group'(T, M#{K => [V]}) end;\n"
    "'~group'([], M) -> M.\n";
helper(best) ->
    "'~best'([V | T], F, Op) -> '~best'(T, F, Op, F(V), V);\n"
    "'~best'([], _, _) -> undefined.\n"
    "'~best'([V | T], F, Op, K0, V0) ->\n"
    "    K = F(V),\n"
    "    case Op of\n"
    "        min when K < K0 -> '~best'(T, F, Op, K, V);\n"
    "        max when K > K0 -> '~best'(T, F, Op, K, V);\n"
    "        _ -> '~best'(T, F, Op, K0, V0)\n"
    "    end;\n"
    "'~best'([], _, _, _, V) -> V.\n";
helper(f) ->
    "'~f'(V) when is_binary(V) -> V;\n"
    "'~f'(V) when is_integer(V) -> integer_to_binary(V);\n"
    "'~f'(V) when is_float(V) -> float_to_binary(V, [short]);\n"
    "'~f'(V) when is_atom(V) -> atom_to_binary(V);\n"
    "'~f'(V) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> B; _ -> error(badarg, [V]) end.\n";
helper(h) ->
    "'~h'(V) when is_binary(V) ->\n"
    "    case binary:matches(V, [<<\"&\">>, <<\"<\">>, <<\">\">>, <<\"\\\"\">>, <<\"'\">>]) of\n"
    "        [] -> V;\n"
    "        Found -> iolist_to_binary('~h'(V, 0, Found))\n"
    "    end;\n"
    "'~h'({safe, V}) when is_binary(V) -> V;\n"
    "'~h'({safe, V}) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> B; _ -> error(badarg, [{safe, V}]) end;\n"
    "'~h'([{safe, _} | _] = L) -> << <<('~h'(V))/binary>> || V <- L >>;\n"
    "'~h'(V) when is_integer(V) -> integer_to_binary(V);\n"
    "'~h'(V) when is_float(V) -> float_to_binary(V, [short]);\n"
    "'~h'(V) when is_atom(V) -> '~h'(atom_to_binary(V));\n"
    "'~h'(V) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> '~h'(B); _ -> error(badarg, [V]) end.\n"
    "'~h'(V, At, [{P, _} | T]) ->\n"
    "    [binary_part(V, At, P - At), case binary:at(V, P) of $& -> <<\"&amp;\">>; $< -> <<\"&lt;\">>; $> -> <<\"&gt;\">>; $\" -> <<\"&quot;\">>; $' -> <<\"&#39;\">> end | '~h'(V, P + 1, T)];\n"
    "'~h'(V, At, []) -> [binary_part(V, At, byte_size(V) - At)].\n";
helper(i) ->
    "'~i'(V) when is_binary(V); is_list(V) -> V;\n"
    "'~i'(V) when is_integer(V) -> integer_to_binary(V);\n"
    "'~i'(V) when is_float(V) -> float_to_binary(V, [short]);\n"
    "'~i'(V) when is_atom(V) -> atom_to_binary(V).\n";
helper(d) ->
    "'~d'(V, Base, Width) when V < 0 -> <<\"-\", ('~d'(-V, Base, Width - 1))/binary>>;\n"
    "'~d'(V, -16, Width) -> string:lowercase('~d'(V, 16, Width));\n"
    "'~d'(V, Base, Width) ->\n"
    "    B = integer_to_binary(V, Base),\n"
    "    case Width - byte_size(B) of N when N > 0 -> <<(binary:copy(<<\"0\">>, N))/binary, B/binary>>; _ -> B end.\n";
helper(a) ->
    "'~a'(V, Side, Width) -> unicode:characters_to_binary(string:pad('~f'(V), Width, Side)).\n".
