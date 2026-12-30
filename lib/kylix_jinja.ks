%% Templates _in the language of Jinja 3.1, made into Erlang code. Three steps:
%%   1. the grammar reads a text as a flat list: pieces of text, {{ values }} and {% tags %};
%%   2. spaces/2 takes away the white space that the tags ask for, and tree/3 puts what is between
%%      {% if %} and {% endif %} inside it;
%%   3. code/3 gives an Erlang expression, that kylix_template compiles or evaluates.
%% The code calls kylix_jinja_run for everything that depends on the values.
%% See docs/TEMPLATES.md, and docs/ARQUITETURA.md for the design.
-module(kylix_jinja).
-export([code/3]).
-export_type([options/0, wrong/0]).

%% autoescape: values are escaped for HTML. The names of filters and tests of the program say who answers.
-type options() :: #{autoescape => boolean(), trim_blocks => boolean(), lstrip_blocks => boolean(), keep_trailing_newline => boolean(),
    filters => #{binary() => {module(), atom()}}, tests => #{binary() => {module(), atom()}}}.
%% What is wrong _in a template, and where: the bytes from there to the _end of the text.
-type wrong() :: {At :: non_neg_integer(), Why :: unicode:chardata()}.
%% Nodes are {Kind, At, ...}, and so are the parts of the flat list.
-type ast() :: tuple().
-type code() :: tuple().
%% What is known at a place of the template:
%%   locals: the code of the map with the names of this scope; at the top the names are _in the template itself
%%   auto:   the code of the boolean that says whether values are escaped
%%   parent: none, or whether there is an {% extends %}: known, or perhaps (it is inside of an {% if %})
%%   output: whether what is written here goes to the page, and so is lost when there is a parent
%%   block:  the name of the block that this is _in
-type scope() :: #{top := boolean(), locals := code(), auto := code(), parent := none | known | perhaps, output := boolean(),
    in_if => true, in_for => true, block := none | atom(), lines := [non_neg_integer()], options := options()}.

%% ================================================================================================
%% 1. The grammar
%% ================================================================================================

grammar
template <- (raw / comment / print / tag / text)* ;
text     <- At:@ T:<(!"{{" !"{%" !"{#" .)+> => {text, At, T} ;
print    <- At:@ "{{" O:<[-+]?> _ E:tuple _ C:<"-"?> "}}" => {print, At, O, C, E} ;
comment  <- At:@ "{#" O:<[-+]?> (!([-+]? "#}") .)* C:<[-+]?> "#}" => {comment, At, O, C} ;
raw      <- At:@ "{%" O:<[-+]?> _ "raw" _ C:<[-+]?> "%}" T:<(!endraw .)*> E:endraw => {raw, At, O, C, T, E} ;
endraw   <- "{%" O:<[-+]?> _ "endraw" _ C:<[-+]?> "%}" => {O, C} ;
tag      <- At:@ "{%" O:<[-+]?> _ S:statement _ C:<[-+]?> "%}" => {tag, At, O, C, S} ;

statement
    <- At:@ _if _ E:choices => {'if', At, E}
     / At:@ "elif" _end _ E:choices => {elif, At, E}
     / At:@ _else => {'else', At}
     / At:@ "for" _end _ T:target _ _in _ E:choices I:(_ _if _ or)? R:(_ "recursive" _end => true)? => {for, At, T, E, I, R}
     / At:@ "set" _end _ T:target _ "=" _ E:tuple => {set, At, T, E}
     / At:@ "set" _end _ T:target Fs:filter* => {set_block, At, T, Fs}
     / At:@ "with" _end As:(_ T:name_only _ "=" _ E:expr _ ","? => {T, E})* => {with, At, As}
     / At:@ "block" _end _ N:block_name S:(_ "scoped" _end => true)? R:(_ "required" _end => true)? => {block, At, N, S, R}
     / At:@ "endblock" _end N:(_ block_name)? => {endblock, At, N}
     / At:@ "extends" _end _ E:expr => {extends, At, E}
     / At:@ "include" _end _ E:expr M:(_ "ignore" _end _ "missing" _end => true)? C:context? => {include, At, E, M, C}
     / At:@ "import" _end _ E:expr _ "as" _end _ N:name C:context? => {import, At, E, N, C}
     / At:@ "from" _end _ E:expr _ "import" _end _ A:alias B:(_ "," _ alias)* C:context? => {from, At, E, [A | B], C}
     / At:@ "macro" _end _ N:name _ "(" _ Ps:params ")" => {macro, At, N, Ps}
     / At:@ "call" _end Ps:(_ "(" _ params ")")? _ E:expr => {call, At, Ps, E}
     / At:@ "filter" _end _ F:filter_call Fs:filter* => {filter, At, [F | Fs]}
     / At:@ "autoescape" _end _ E:expr => {autoescape, At, E}
     / At:@ "print" _end _ A:expr B:(_ "," _ expr)* => {print_tag, At, [A | B]}
     / At:@ W:<("end" ("if" / "for" / "set" / "with" / "macro" / "call" / "filter" / "autoescape"))> _end => {binary_to_atom(W), At}
     / At:@ !(known _end) W:word (!([-+]? "%}") .)* => {unknown, At, W} ;
known    <- "if" / "elif" / "else" / "for" / "set" / "with" / "block" / "endblock" / "extends" / "include" / "import" / "from" / "macro"
          / "call" / "filter" / "autoescape" / "print" / "raw" ;
context  <- _ W:(<("without" / "with")>) _end _ "context" _end => (W =:= <<"with">>) ;
alias    <- !(<("without" / "with")> _end _ "context" _end) At:@ N:name A:(_ "as" _end _ name)? => {At, N, A} ;
params   <- (P:param _ ","? _ => P)* ;
param    <- At:@ N:name D:(_ "=" _ expr)? => {At, N, D} ;
target   <- At:@ A:target1 B:(_ "," _ target1)* C:<(_ ",")?> => targets(At, A, B, C) ;
target1  <- "(" _ T:target _ ")" => T / At:@ N:name "." A:name => {attr, At, N, A} / name_only ;
name_only <- At:@ N:name => {name, At, N} ;

tuple    <- At:@ A:expr B:(_ "," _ expr)* C:<(_ ",")?> => tuple(At, A, B, C) ;
choices  <- At:@ A:or B:(_ "," _ or)* C:<(_ ",")?> => tuple(At, A, B, C) ;

expr "an expression" <- A:or Is:(_ At:@ _if _ C:or E:(_ _else _ expr)? => {At, C, E})* => conditions(A, Is) ;
or       <- A:and B:(_ At:@ "or" _end _ X:and => {'or', At, X})* => left(A, B) ;
and      <- A:not B:(_ At:@ "and" _end _ X:not => {'and', At, X})* => left(A, B) ;
not      <- At:@ "not" _end _ X:not => {'not', At, X} / compare ;
compare  <- At:@ A:sum Ops:(_ O:comparison _ X:sum => {O, X})* => compare(At, A, Ops) ;
comparison <- <"==" / "!=" / "<=" / ">=" / "<" / ">"> / _in => <<"in">> / "not" _end _ _in => <<"not in">> ;
sum      <- A:joined B:(_ At:@ O:<[-+]> _ X:joined => {O, At, X})* => left(A, B) ;
joined   <- At:@ A:product B:(_ "~" _ product)* => joined(At, A, B) ;
product  <- A:power B:(_ At:@ O:(<"//" / "/" / "%" / "*">) _ X:power => {O, At, X})* => left(A, B) ;
power    <- A:unary B:(_ At:@ O:<"**"> _ X:unary => {O, At, X})* => left(A, B) ;
unary    <- A:signed B:(filter / test / call)* => after_value(A, B) ;
signed   <- At:@ "-" _ X:signed => {negative, At, X} / At:@ "+" _ X:signed => {positive, At, X} / value ;
value    <- A:primary B:(attribute / item / call)* => after_value(A, B) ;

attribute <- _ "." _ At:@ N:name => {attr, At, N} / _ "." _ At:@ D:<[0-9]+> => {item, At, {const, At, binary_to_integer(D)}} ;
item     <- _ At:@ "[" _ A:subscript B:(_ "," _ subscript)* C:<(_ ",")?> _ "]" => {item, At, tuple(At, A, B, C)} ;
subscript <- At:@ A:expr? _ ":" _ B:expr? C:(_ ":" _ expr?)? => {slice, At, A, B, step(C)} / expr ;
call     <- _ At:@ "(" _ As:arguments ")" => {call, At, As} ;
arguments <- (A:argument _ ("," _ / &")") => A)* ;
argument <- "**" _ At:@ E:expr => {names, At, E} / "*" _ At:@ E:expr => {rest, At, E}
          / At:@ N:name _ "=" !"=" _ E:expr => {named, At, N, E} / At:@ E:expr => {place, At, E} ;
filter   <- _ "|" _ F:filter_call => F ;
filter_call <- At:@ N:dotted As:(_ "(" _ arguments ")")? => {filter, At, N, case As of undefined -> []; _ -> As end} ;
test     <- _ At:@ "is" _end _ No:("not" _end _ => true)? N:dotted As:test_arguments? !(_ "is" _end) => {test, At, No, N, case As of undefined -> []; _ -> As end} ;
test_arguments <- _ "(" _ As:arguments ")" => As / _ !(("else" / "or" / "and" / "not" / "is" / "in" / "if") _end) At:@ &[a-zA-Z_0-9"'(\[{] V:value => [{place, At, V}] ;
dotted   <- <word ("." word)*> ;

primary  <- number / strings / constant / At:@ N:name => {name, At, N} / parens / list / dict ;
constant <- At:@ ("true" / "True") _end => {const, At, true} / At:@ ("false" / "False") _end => {const, At, false} / At:@ ("none" / "None") _end => {const, At, null} ;
strings  <- At:@ A:string B:(_ string)* => {const, At, unicode:characters_to_binary([A | B])} ;
string "a string" <- "\"" T:<("\\" . / [^"\\])*> "\"" => unescape(T) / "'" T:<("\\" . / [^'\\])*> "'" => unescape(T) ;
number "a number" <- At:@ N:<digits (("." digits)? [eE] [-+]? digits / "." digits)> => {const, At, float_of(N)}
          / At:@ "0" [xX] N:<("_"? [0-9a-fA-F])+> => {const, At, integer_of(N, 16)} / At:@ "0" [oO] N:<("_"? [0-7])+> => {const, At, integer_of(N, 8)}
          / At:@ "0" [bB] N:<("_"? [01])+> => {const, At, integer_of(N, 2)} / At:@ N:digits => {const, At, integer_of(N, 10)} ;
digits   <- <[0-9] ("_"? [0-9])*> ;
parens   <- At:@ "(" _ ")" => {tuple, At, []} / "(" _ E:tuple _ ")" => E ;
list     <- At:@ "[" _ Es:(E:expr _ ("," _ / &"]") => E)* "]" => {list, At, Es} ;
dict     <- At:@ "{" _ Ps:(K:expr _ ":" _ V:expr _ ("," _ / &"}") => {K, V})* "}" => {dict, At, Ps} ;

block_name "a name" <- W:word => binary_to_atom(W) ;
name "a name" <- !(("and" / "or" / "not" / "if" / "else" / "in" / "is") _end) W:word => binary_to_atom(W) ;
word "a name" <- <[a-zA-Z_\x80-\xff] [a-zA-Z0-9_\x80-\xff]*> ;
_if      <- "if" _end ;
_else    <- "else" _end ;
_in       <- "in" _end ;
_end      <- ![a-zA-Z0-9_\x80-\xff] ;
_        <- [ \t\r\n\x0b\x0c]* ;
end.

%% One value, or many with a comma between them.
-spec tuple(non_neg_integer(), ast(), [ast()], binary()) -> ast().
tuple(_, A, [], <<>>) -> A;
tuple(At, A, B, _) -> {tuple, At, [A | B]}.

-spec targets(non_neg_integer(), ast(), [ast()], binary()) -> ast().
targets(_, A, [], <<>>) -> A;
targets(At, A, B, _) -> {tuple, At, [A | B]}.

-spec step(undefined | [] | ast()) -> undefined | ast().
step(undefined) -> undefined;
step([]) -> undefined;
step(E) -> E.

-spec left(ast(), [{atom(), non_neg_integer(), ast()}]) -> ast().
left(A, Rest) -> lists:foldl(fun({Op, At, X}, Left) -> {Op, At, Left, X} end, A, Rest).

-spec conditions(ast(), [{non_neg_integer(), ast(), ast()}]) -> ast().
conditions(A, Ifs) -> lists:foldl(fun({At, Cond, Else}, Then) -> {choice, At, Cond, Then, Else} end, A, Ifs).

-spec compare(non_neg_integer(), ast(), [{atom(), ast()}]) -> ast().
compare(_, A, []) -> A;
compare(At, A, Ops) -> {compare, At, A, Ops}.

-spec joined(non_neg_integer(), ast(), [ast()]) -> ast().
joined(_, A, []) -> A;
joined(At, A, Rest) -> {joined, At, [A | Rest]}.

%% What comes after a value: .name [item] (call) |filter is test
-spec after_value(ast(), [tuple()]) -> ast().
after_value(A, After) ->
    lists:foldl(fun
        ({attr, At, N}, X) -> {attr, At, X, N};
        ({item, At, I}, X) -> {item, At, X, I};
        ({call, At, As}, X) -> {call, At, X, As};
        ({filter, At, N, As}, X) -> {filter, At, X, N, As};
        ({test, At, No, N, As}, X) -> {test, At, X, No, N, As}
    end, A, After).

-spec integer_of(binary(), 2..16) -> integer().
integer_of(Digits, Base) -> binary_to_integer(binary:replace(Digits, "_", "", [global]), Base).

-spec float_of(binary()) -> float().
float_of(Text) ->
    [Mantissa | Exponent] = string:split(string:lowercase(binary:replace(Text, "_", "", [global])), "e"),
    Point = binary:match(Mantissa, ".") === nomatch ? <<Mantissa/binary, ".0">> : Mantissa,
    binary_to_float(iolist_to_binary([Point | [["e", E] || E <- Exponent]])).

%% The escapes of Python.
-spec unescape(binary()) -> unicode:chardata().
unescape(<<$\\, C, R/binary>>) when C === $\n -> unescape(R);
unescape(<<"\\x", H:2/binary, R/binary>>) -> [binary_to_integer(H, 16) | unescape(R)];
unescape(<<"\\u", H:4/binary, R/binary>>) -> [binary_to_integer(H, 16) | unescape(R)];
unescape(<<"\\U", H:8/binary, R/binary>>) -> [binary_to_integer(H, 16) | unescape(R)];
unescape(<<$\\, C, R/binary>>) when C in $0..$7 ->
    More = octal(R, 2),
    [binary_to_integer(<<C, (binary:part(R, 0, More))/binary>>, 8) | unescape(binary:part(R, More, byte_size(R) - More))];
unescape(<<$\\, C, R/binary>>) ->
    case lists:keyfind(C, 1, [{$n, $\n}, {$t, $\t}, {$r, $\r}, {$\\, $\\}, {$', $'}, {$", $"}, {$a, 7}, {$b, $\b}, {$f, $\f}, {$v, $\v}]) of
        {_, Real} -> [Real | unescape(R)];
        false -> [$\\, C | unescape(R)]
    end;
unescape(<<C/utf8, R/binary>>) -> [C | unescape(R)];
unescape(<<>>) -> [].

-spec octal(binary(), 0..3) -> 0..3.
octal(<<C, R/binary>>, N) when N > 0, C in $0..$7 -> 1 + octal(R, N - 1);
octal(_, _) -> 0.

%% ================================================================================================
%% 2. White space, and what is inside of what
%% ================================================================================================

%% The text before and after a tag depends on the signs of the tag, as in {%- if x +%}, and on the options.
%% Starts: whether the text begins in a new line. Before: the sign that ended the tag before it.
-spec spaces([ast()], options()) -> [ast()].
spaces(Parts, Options) -> spaces(Parts, <<>>, true, Options).

-spec spaces([ast()], binary(), boolean(), options()) -> [ast()].
spaces([{text, At, T} | Rest], Before, Starts, Options) ->
    {Left, Starts1} = after_tag(T, Before, Starts),
    [{text, At, before_tag(Left, Starts1, Rest, Options)} | spaces(Rest, <<>>, false, Options)];
spaces([{print, At, _, C, E} | Rest], _, _, Options) -> [{print, At, E} | spaces(Rest, C, false, Options)];
spaces([{comment, _, _, C} | Rest], _, _, Options) -> spaces(Rest, block_end(C, Options), false, Options);
spaces([{raw, At, _, C, T, {O2, C2}} | Rest], _, _, Options) ->
    {Left, Starts} = after_tag(T, C, false),
    [{text, At, before_tag(Left, Starts, [{comment, At, O2, C2}], Options)} | spaces(Rest, block_end(C2, Options), false, Options)];
spaces([{tag, _, _, C, S} | Rest], _, _, Options) -> [S | spaces(Rest, block_end(C, Options), false, Options)];
spaces([], _, _, _) -> [].

%% With trim_blocks a tag takes the end of its line.
-spec block_end(binary(), options()) -> binary().
block_end(<<>>, Options) -> Options?.trim_blocks === true ? <<"\n">> : <<>>;
block_end(Sign, _) -> Sign.

-spec after_tag(binary(), binary(), boolean()) -> {binary(), boolean()}.
after_tag(T, <<"-">>, _) ->
    Left = string:trim(T, leading, ~s" \t\r\n\f\v"),
    Taken = byte_size(T) - byte_size(Left),
    {Left, Taken > 0 andalso binary:at(T, Taken - 1) === $\n};
after_tag(<<"\n", T/binary>>, <<"\n">>, _) -> {T, true};
after_tag(T, _, Starts) -> {T, Starts}.

-spec before_tag(binary(), boolean(), [ast()], options()) -> binary().
before_tag(T, Starts, [Next | _], Options) when element(1, Next) =/= text ->
    case element(3, Next) of
        <<"-">> -> string:trim(T, trailing, ~s" \t\r\n\f\v");
        <<>> when element(1, Next) =/= print -> Options?.lstrip_blocks === true ? without_indent(T, Starts) : T;
        _ -> T
    end;
before_tag(T, _, _, _) -> T.

%% With lstrip_blocks, only spaces between the beginning of the line and the tag go away.
-spec without_indent(binary(), boolean()) -> binary().
without_indent(T, Starts) ->
    {Lines, Last} = case string:split(T, "\n", trailing) of
        [One] -> {<<>>, One};
        [Before, After] -> {<<Before/binary, "\n">>, After}
    end,
    (Lines !== <<>> orelse Starts) andalso string:trim(Last) === <<>> ? Lines : T.

%% The nodes up to one of the Ends, that is given too. Open: the tag that is waiting for its end.
-spec tree([ast()], Ends :: [atom()], Open :: none | ast()) -> {[ast()], End :: ast() | none, [ast()]}.
tree([], [], _) -> {[], none, []};
tree([], Ends, Open) -> throw({0, ["the end of the template came before {% ", one_of(Ends), " %}, for the ", tag_name(Open), " of line ", {line, element(2, Open)}]});
tree([{text, _, <<>>} | Rest], Ends, Open) -> tree(Rest, Ends, Open);
tree([Node | Rest], Ends, Open) ->
    Kind = element(1, Node),
    case Kind in Ends of
        true -> {[], Node, Rest};
        false ->
            {Whole, Rest1} = whole(Node, Rest, Ends),
            {Nodes, End, Rest2} = tree(Rest1, Ends, Open),
            {[Whole | Nodes], End, Rest2}
    end.

%% A node with what is inside of it.
-spec whole(ast(), [ast()], [atom()]) -> {ast(), [ast()]}.
whole({'if', At, Cond} = Node, Rest, _) ->
    {Then, End, Rest1} = tree(Rest, [elif, 'else', endif], Node),
    {Else, Rest2} = case End of
        {endif, _} -> {[], Rest1};
        {elif, At2, Cond2} -> {One, R} = whole({'if', At2, Cond2}, Rest1, []), {[One], R};
        {'else', _} -> inside(Rest1, endif, Node)
    end,
    {{'if', At, Cond, Then, Else}, Rest2};
whole({for, At, Target, Items, If, Recursive} = Node, Rest, _) ->
    {Body, End, Rest1} = tree(Rest, ['else', endfor], Node),
    {Else, Rest2} = case End of
        {endfor, _} -> {[], Rest1};
        {'else', _} -> inside(Rest1, endfor, Node)
    end,
    {{for, At, Target, Items, If, Recursive === true, Body, Else}, Rest2};
whole({set_block, At, Target, Filters} = Node, Rest, _) -> {Body, R} = inside(Rest, endset, Node), {{set_block, At, Target, Filters, Body}, R};
whole({with, At, Values} = Node, Rest, _) -> {Body, R} = inside(Rest, endwith, Node), {{with, At, Values, Body}, R};
whole({block, At, N, Scoped, Required} = Node, Rest, _) ->
    {Body, {endblock, At2, Same}, R} = tree(Rest, [endblock], Node),
    Same in [undefined, N] orelse throw({At2, ["this ends the block ", atom_to_list(N), ", not ", atom_to_list(Same)]}),
    Required === true andalso [throw({element(2, B), "a required block has only comments and white space"}) || B <- Body, not is_blank(B)],
    {{block, At, N, Scoped === true, Required === true, Body}, R};
whole({macro, At, N, Params} = Node, Rest, _) -> {Body, R} = inside(Rest, endmacro, Node), {{macro, At, N, Params, Body}, R};
whole({call, At, Params, E} = Node, Rest, _) ->
    element(1, E) === call orelse throw({At, "a call is expected, as in {% call card() %}"}),
    {Body, R} = inside(Rest, endcall, Node),
    {{call_block, At, case Params of undefined -> []; _ -> Params end, E, Body}, R};
whole({filter, At, Filters} = Node, Rest, _) -> {Body, R} = inside(Rest, endfilter, Node), {{filter_block, At, Filters, Body}, R};
whole({autoescape, At, E} = Node, Rest, _) -> {Body, R} = inside(Rest, endautoescape, Node), {{autoescape, At, E, Body}, R};
whole({unknown, At, Word}, _, Ends) -> throw({At, ["there is no tag ", Word | expected(Ends)]});
whole({endblock, At, _}, Rest, Ends) -> whole({endblock, At}, Rest, Ends);
whole({Kind, At} = End, _, Ends) when Kind =/= text -> throw({At, ["{% ", tag_name(End), " %} has nothing to end here" | expected(Ends)]});
whole({elif, At, _}, _, Ends) -> throw({At, ["{% elif %} is out of an {% if %}" | expected(Ends)]});
whole(Node, Rest, _) -> {Node, Rest}.

-spec inside([ast()], atom(), ast()) -> {[ast()], [ast()]}.
inside(Rest, End, Open) -> {Body, _, Rest1} = tree(Rest, [End], Open), {Body, Rest1}.

-spec expected([atom()]) -> iodata().
expected([]) -> [];
expected(Ends) -> [": {% ", one_of(Ends), " %} is expected"].

-spec one_of([atom()]) -> iodata().
one_of(Names) -> lists:join(" or ", [atom_to_list(N) || N <- Names]).
-spec tag_name(ast()) -> charlist().
tag_name(Node) -> atom_to_list(element(1, Node)).

-spec is_blank(ast()) -> boolean().
is_blank({text, _, T}) -> string:trim(T) === <<>>;
is_blank(_) -> false.

%% ================================================================================================
%% 3. The code
%% ================================================================================================

%% The Erlang code of a template: #{name, root => fun(T) -> Page end, blocks => #{title => fun(T, Locals, Level) -> Part end}}.
%% T is what kylix_jinja_run knows of the template while a page is made.
-spec code(Name :: binary(), unicode:chardata(), options()) -> {ok, code()} | {error, kylix_grammar:error()}.
code(Name, Given, Options) ->
    Text = source(Given, Options),
    case parse(template, Text) of
        {ok, Parts} ->
            Lines = [byte_size(Text) - At || {At, _} <- binary:matches(Text, "\n")],
            try
                {Nodes, _, _} = tree(spaces(Parts, Options), [], none),
                Top = #{top => true, locals => {map, 1, []}, auto => {atom, 1, Options?.autoescape ?? false}, parent => none, output => true, block => none,
                    lines => Lines, options => Options},
                Blocks = blocks(Nodes),
                Twice = [B || {block, _, N, _, _, _} = B <- Blocks -- lists:ukeysort(3, Blocks), N =/= none],
                Twice === [] orelse throw({element(2, hd(Twice)), ["the block ", atom_to_list(element(3, hd(Twice))), " is defined twice"]}),
                {Body, _} = body(Nodes, Top),
                T = {var, 1, 'T'},
                Root = {'fun', 1, {clauses, [{clause, 1, [T], [], in_page(Body, fun(Out) -> run(1, finish, [T, Out]) end)}]}},
                {ok, map(1, [{name, erl_parse:abstract(Name)}, {root, Root},
                    {blocks, map(1, [{N, block_code(B, Top)} || {block, _, N, _, _, _} = B <- Blocks])}])}
            catch
                throw:{At, Why} -> {error, kylix_grammar:error_at(Text, At, with_lines(Why, Lines))}
            end;
        Error -> Error
    end.

%% Lines end with \n, and the last one is not of the page.
-spec source(binary(), options()) -> binary().
source(Given, Options) ->
    Text = re:replace(unicode:characters_to_binary(Given), "\r\n?", "\n", [global, {return, binary}]),
    case Options?.keep_trailing_newline === true orelse Text === <<>> orelse binary:last(Text) =/= $\n of
        true -> Text;
        false -> binary:part(Text, 0, byte_size(Text) - 1)
    end.

-spec with_lines(iodata() | [atom() | tuple() | iodata()], [non_neg_integer()]) -> iodata().
with_lines(Why, Lines) -> [case W of {line, At} -> integer_to_list(line(At, Lines)); _ -> W end || W <- lists:flatten([Why])].

-spec line(non_neg_integer(), [non_neg_integer()]) -> pos_integer().
line(At, Lines) -> 1 + length([L || L <- Lines, L > At]).

%% All the blocks of a template, also those inside of others.
-spec blocks([ast()] | ast() | atom() | binary() | integer()) -> [ast()].
blocks(Nodes) when is_list(Nodes) -> lists:flatmap(fun blocks/1, Nodes);
blocks({block, _, _, _, _, Body} = B) -> [B | blocks(Body)];
blocks(Node) when is_tuple(Node) -> blocks(tuple_to_list(Node));
blocks(_) -> [].

-spec block_code(ast(), scope()) -> {atom(), code()}.
block_code({block, At, Name, _, _, Body}, Top) ->
    {Code, _} = body(Body, Top#{top := false, locals := {var, 1, 'L'}, output := false, block := Name}),
    {'fun', line(At, Top.lines), {clauses, [{clause, 1, [{var, 1, 'T'}, {var, 1, 'L'}, {var, 1, '_Level'}], [], in_page(Code, Out -> Out)}]}}.

%% The code of some nodes is a list of steps, and the code of what they write. The steps come first, because
%% a {% set %} changes the scope of what is after it.
-spec body([ast()], scope()) -> {{Steps :: [code()], Out :: code()}, scope()}.
body(Nodes, S0) ->
    {Written, S1} = lists:mapfoldl(fun(Node, S) ->
        {Steps, Out, S2} = node_code(Node, S),
        {{Steps, Out}, S2}
    end, S0, Nodes),
    {{[Step || {Steps, _} <- Written, Step <- Steps], lists:foldr(fun
        ({_, none}, Tail) -> Tail;
        ({_, Out}, Tail) -> {cons, 1, Out, Tail}
    end, {nil, 1}, Written)}, S1}.

-spec in_page({[code()], code()}, fun((code()) -> code())) -> [code()].
in_page({Steps, Out}, Last) -> Steps ++ [Last(Out)].

%% A value of the page in its own variable: things happen in the order of the template.
-spec written(non_neg_integer(), code(), scope()) -> code().
written(At, Code, S) ->
    V = {var, line(At, S.lines), variable('Out', At)},
    {[{match, 1, V, Code}], V}.

%% Whether the page takes what is written here. With an {% extends %} only the blocks matter.
-spec if_written(ast(), scope(), () -> code) -> {[code()], code() | none, scope()}.
if_written(_, #{output := true, parent := known} = S, _) -> {[], none, S};
if_written(Node, #{output := true, parent := perhaps} = S, Code) ->
    At = element(2, Node),
    {Steps, Out} = written(At, {'case', 1, run(1, has_parent, [t()]), [{clause, 1, [{atom, 1, true}], [], [{nil, 1}]}, {clause, 1, [{atom, 1, false}], [], [Code()]}]}, S),
    {Steps, Out, S};
if_written(Node, S, Code) ->
    {Steps, Out} = written(element(2, Node), Code(), S),
    {Steps, Out, S}.

-spec node_code(ast(), scope()) -> {[code()], code() | none, scope()}.
node_code({text, _, _}, #{output := true, parent := known} = S) -> {[], none, S};
node_code({text, _, T}, #{output := true, parent := perhaps} = S) -> {[], {'case', 1, run(1, has_parent, [t()]), [{clause, 1, [{atom, 1, true}], [], [{nil, 1}]}, {clause, 1, [{atom, 1, false}], [], [text(T)]}]}, S};
node_code({text, _, T}, S) -> {[], text(T), S};
node_code({print, At, E}, S) -> if_written({print, At}, S, fun() -> run(line(At, S.lines), out, [expr(E, S), S.auto]) end);
node_code({print_tag, _, Es}, S) ->
    {{Steps, Out}, S1} = body([{print, element(2, E), E} || E <- Es], S),
    {Steps, Out, S1};

node_code({'if', At, Cond, Then, Else}, S) ->
    {ThenCode, S1} = body(Then, inside_if(S)),
    {ElseCode, S2} = body(Else, inside_if(S)),
    Parent = S1.parent === S.parent andalso S2.parent === S.parent ? S.parent : perhaps,
    case not S.top andalso (S1.locals =/= S.locals orelse S2.locals =/= S.locals) of
        true ->
            L = {var, 1, variable('L', At)},
            Out = {var, 1, variable('Out', At)},
            Both = ((Code, Locals) -> in_page(Code, O -> {tuple, 1, [O, Locals]})),
            {[{match, 1, {tuple, 1, [Out, L]}, choice(At, Cond, Both(ThenCode, S1.locals), Both(ElseCode, S2.locals), S)}], Out, S#{locals := L}};
        false ->
            {Steps, Out} = written(At, choice(At, Cond, in_page(ThenCode, O -> O), in_page(ElseCode, O -> O), S), S),
            {Steps, Out, S#{parent := Parent}}
    end;

%% The names of a loop are gone after each turn, so a turn is a function of the item and of the loop.
node_code({for, At, Target, Items, If, Recursive, Body, Else}, S) ->
    Line = line(At, S.lines),
    Inner = (inner(S))#{in_for => true},
    UsesLoop = Recursive orelse uses(loop, Body) orelse has_scoped(Body),
    Item = {var, 1, variable('Item', At)},
    Loop = {var, 1, UsesLoop ? variable('Loop', At) : '_'},
    {Bind, S1} = assign(Target, Item, Inner),
    {TurnCode, _} = body(Body, UsesLoop ? S1#{locals := put_name(loop, Loop, S1.locals)} : S1),
    Turn = {'fun', Line, {clauses, [{clause, 1, [Item, Loop], [], Bind ++ in_page(TurnCode, O -> O)}]}},
    Test = case If of
        undefined -> {atom, 1, all};
        _ -> {'fun', Line, {clauses, [{clause, 1, [Item], [], Bind ++ [run(Line, is_true, [expr(If, S1)])]}]}}
    end,
    {ElseCode, _} = body(Else, Inner),
    None = {'fun', 1, {clauses, [{clause, 1, [], [], in_page(ElseCode, O -> O)}]}},
    Kind = {atom, 1, Recursive ? recursive : UsesLoop ? loop : plain},
    {Steps, Out} = written(At, run(Line, for, [Kind, expr(Items, S), Test, Turn, None, S.auto]), S),
    {Steps, Out, S};

node_code({set, _, Target, E}, S) ->
    At = element(2, Target),
    Value = {var, 1, variable('Set', At)},
    {Steps, S1} = assign(Target, Value, S),
    {[{match, 1, Value, expr(E, S)} | Steps], none, S1};
node_code({set_block, At, Target, Filters, Body}, S) ->
    Value = {var, 1, variable('Set', At)},
    {Steps, S1} = assign(Target, Value, S),
    {[{match, 1, Value, filters(Filters, captured(At, Body, S), S)} | Steps], none, S1};

node_code({with, At, Values, Body}, S) ->
    {Binds, S1} = lists:mapfoldl(fun({Target, E}, Scope) ->
        Value = {var, 1, variable('With', element(2, Target))},
        {More, Scope1} = assign(Target, Value, Scope),
        {[{match, 1, Value, expr(E, S)} | More], Scope1}
    end, inner(S), Values),
    {Code, _} = body(Body, S1),
    {Steps, Out} = written(At, {block, 1, lists:append(Binds) ++ in_page(Code, O -> O)}, S),
    {Steps, Out, S};

node_code({block, At, Name, Scoped, Required, _}, S) ->
    if_written({block, At}, S, fun() ->
        run(line(At, S.lines), block, [t(), {atom, 1, Name}, Scoped ? S.locals : {map, 1, []}, {atom, 1, Required}])
    end);
node_code({extends, At, E}, S) ->
    S.top orelse throw({At, "{% extends %} goes at the top of a template, and not inside of something else"}),
    {[run(line(At, S.lines), extends, [t(), expr(E, S)])], none, S#{parent := S?.in_if === true ? perhaps : known}};

node_code({include, At, E, Missing, Context}, S) ->
    {Steps, Out} = written(At, run(line(At, S.lines), include, [t(), expr(E, S), {atom, 1, Missing === true}, Context === false ? {atom, 1, none} : S.locals]), S),
    {Steps, Out, S};
node_code({import, At, E, Name, Context}, S) ->
    import(At, Name, run(line(At, S.lines), import, [t(), expr(E, S), Context === true ? S.locals : {atom, 1, none}]), S);
node_code({from, At, E, Names, Context}, S) ->
    Module = {var, 1, variable('From', At)},
    Load = {match, 1, Module, run(line(At, S.lines), import, [t(), expr(E, S), Context === true ? S.locals : {atom, 1, none}])},
    {Steps, S1} = lists:mapfoldl(fun({At1, Name, As}, Scope) ->
        hd(atom_to_list(Name)) === $_ andalso throw({At1, "names that begin with an underline can not be imported"}),
        {More, _, Scope1} = import(At1, As ?? Name, run(line(At1, S.lines), member, [Module, {atom, 1, Name}]), Scope),
        {More, Scope1}
    end, S, Names),
    {[Load | lists:append(Steps)], none, S1};

node_code({macro, At, Name, Params, Body}, S) ->
    {Steps, S1} = assign({name, At, Name}, macro(At, Name, Params, Body, S), S),
    {Steps, none, S1};
node_code({call_block, At, Params, {call, CallAt, F, Arguments}, Body}, S) ->
    Caller = {caller_macro, macro(At, caller, Params, Body, S)},
    node_code({print, At, {call, CallAt, F, Arguments ++ [{named, At, caller, Caller}]}}, S);
node_code({filter_block, At, Filters, Body}, S) ->
    if_written({filter, At}, S, fun() -> run(line(At, S.lines), out, [filters(Filters, captured(At, Body, S), S), S.auto]) end);

node_code({autoescape, At, E, Body}, S) ->
    {Before, Auto} = case E of
        {const, _, Value} -> {[], {atom, 1, Value === true}};
        _ -> V = {var, 1, variable('Auto', At)}, {[{match, 1, V, run(line(At, S.lines), is_true, [expr(E, S)])}], V}
    end,
    {{Steps, Out}, S1} = body(Body, (inner(S))#{auto := Auto}),
    {Before ++ Steps, Out, S#{parent := S1.parent}}.

-spec inside_if(scope()) -> scope().
inside_if(S) -> S#{in_if => true}.

%% A scope whose new names nobody sees from out of it.
-spec inner(scope()) -> scope().
inner(S) -> (maps:remove(in_if, S))#{top := false}.

%% What some nodes write, as a value.
-spec captured(non_neg_integer(), [ast()], scope()) -> code().
captured(At, Body, S) ->
    {Code, _} = body(Body, (inner(S))#{output := false}),
    run(line(At, S.lines), markup, [{block, 1, in_page(Code, O -> O)}, S.auto]).

-spec import(non_neg_integer(), atom(), code(), scope()) -> {[code()], none, scope()}.
import(_, Name, Value, #{top := true} = S) -> {[run(1, import_name, [t(), {atom, 1, Name}, Value])], none, S};
import(At, Name, Value, S) -> {Steps, S1} = assign({name, At, Name}, Value, S), {Steps, none, S1}.

%% The steps that give a value to a name, or to many. At the top names belong to the template, and the ones
%% that extend it, its blocks and macros see them. In other places they are in a map.
-spec assign(ast(), code(), scope()) -> {[code()], scope()}.
assign({name, _, Name}, Value, #{top := true} = S) -> {[run(1, set, [t(), {atom, 1, Name}, Value])], S};
assign({name, At, loop}, _, #{in_for := true}) -> throw({At, "the name loop is taken inside of a {% for %}"});
assign({name, At, Name}, Value, S) ->
    L = {var, 1, variable('L', At)},
    {[{match, 1, L, put_name(Name, Value, S.locals)}], S#{locals := L}};
assign({attr, At, Space, Name}, Value, S) -> {[run(line(At, S.lines), set_in, [expr({name, At, Space}, S), {atom, 1, Name}, Value])], S};
assign({tuple, At, Targets}, Value, S) ->
    Parts = [{var, 1, variable('Part', element(2, T) * 2 + (element(1, T) === tuple ? 1 : 0))} || T <- Targets],
    Unpack = {match, 1, lists:foldr((P, Tail) -> {cons, 1, P, Tail}, {nil, 1}, Parts), run(line(At, S.lines), unpack, [Value, {integer, 1, length(Targets)}])},
    {Steps, S1} = lists:mapfoldl(({T, P}, Scope) -> assign(T, P, Scope), S, lists:zip(Targets, Parts)),
    {[Unpack | lists:append(Steps)], S1}.

-spec put_name(atom(), code(), code()) -> code().
put_name(Name, Value, Locals) -> {map, 1, Locals, [{map_field_assoc, 1, {atom, 1, Name}, Value}]}.

%% A macro is {name, its parameters with their defaults, its body, the special names that it uses}. The body is
%% a function of the map with the arguments.
-spec macro(non_neg_integer(), atom(), [{non_neg_integer(), atom(), undefined | ast()}], [ast()], scope()) -> {[code()], none, scope()}.
macro(At, Name, Params, Body, S) ->
    Line = line(At, S.lines),
    Special = [N || N <- [varargs, kwargs, caller], uses(N, Body), not lists:keymember(N, 2, Params)],
    In = (inner(S))#{locals := {var, 1, variable('M', At)}, output := false},
    Defaults = [{tuple, 1, [{atom, 1, P}, case Default of
        undefined -> {atom, 1, none};
        _ -> {'fun', Line, {clauses, [{clause, 1, [{var, 1, uses_names(Default) ? variable('M', At) : '_'}], [], [expr(Default, In)]}]}}
    end]} || {_, P, Default} <- Params],
    in_order(Params),
    {Code, _} = body(Body, In),
    Function = {'fun', Line, {clauses, [{clause, 1, [In.locals], [], [{match, 1, {var, 1, '_'}, In.locals} | in_page(Code, O -> O)]}]}},
    Around = S.top ? {atom, 1, none} : S.locals,
    run(Line, macro, [{atom, 1, Name}, list(Defaults), Function, list([{atom, 1, N} || N <- Special]), Around, S.auto]).

-spec in_order([{non_neg_integer(), atom(), undefined | ast()}]) -> ok.
in_order([{_, _, D}, {At, _, undefined} | _]) when D =/= undefined -> throw({At, "a parameter without a value comes after one that has it"});
in_order([_ | Rest]) -> in_order(Rest);
in_order([]) -> ok.

%% Whether a name is in some nodes.
-spec uses(atom(), ast() | [ast()] | atom() | binary() | integer() | float() | boolean()) -> boolean().
uses(Name, {name, _, Name}) -> true;
uses(_, {block, _, _, _, _, _}) -> false;
uses(Name, T) when is_tuple(T) -> uses(Name, tuple_to_list(T));
uses(Name, [H | T]) -> uses(Name, H) orelse uses(Name, T);
uses(_, _) -> false.

-spec uses_names(ast() | [ast()] | atom() | binary() | integer() | float() | boolean()) -> boolean().
uses_names({name, _, _}) -> true;
uses_names(T) when is_tuple(T) -> uses_names(tuple_to_list(T));
uses_names([H | T]) -> uses_names(H) orelse uses_names(T);
uses_names(_) -> false.

%% Whether there is something that gives all the names to others.
-spec has_scoped(ast() | [ast()] | atom() | binary() | integer() | float() | boolean()) -> boolean().
has_scoped({block, _, _, Scoped, _, Body}) -> Scoped orelse has_scoped(Body);
has_scoped(T) when is_tuple(T) -> has_scoped(tuple_to_list(T));
has_scoped([H | T]) -> has_scoped(H) orelse has_scoped(T);
has_scoped(_) -> false.

%% ------------------------------------------------------------------------------------------------
%% Expressions

-spec expr(ast(), scope()) -> code().
expr({const, At, V}, S) when is_binary(V) -> setelement(2, text(V), line(At, S.lines));
expr({const, _, V}, _) -> erl_parse:abstract(V);
expr({caller_macro, Code}, _) -> Code;
expr({name, _, self}, S) -> run(1, self, [t(), S.auto]);
expr({name, At, super}, #{block := Block} = S) when Block =/= none ->
    run(line(At, S.lines), super, [t(), {atom, 1, Block}, {var, 1, '_Level'}, {var, 1, 'L'}, S.auto]);
expr({name, At, N}, S) -> run(line(At, S.lines), name, [{atom, 1, N}, S.locals, t()]);
expr({tuple, _, Es}, S) -> {tuple, 1, [expr(E, S) || E <- Es]};
expr({list, _, Es}, S) -> list([expr(E, S) || E <- Es]);
expr({dict, At, Pairs}, S) -> run(line(At, S.lines), dict, [list([{tuple, 1, [expr(K, S), expr(V, S)]} || {K, V} <- Pairs])]);
expr({attr, At, E, N}, S) -> run(line(At, S.lines), attr, [expr(E, S), {atom, 1, N}]);
expr({item, At, E, {slice, _, From, To, Step}}, S) -> run(line(At, S.lines), slice, [expr(E, S) | [optional(X, S) || X <- [From, To, Step]]]);
expr({item, At, E, I}, S) -> run(line(At, S.lines), item, [expr(E, S), expr(I, S)]);
expr({call, At, {attr, _, E, N}, As}, S) -> {Places, Names} = arguments(As, S), run(line(At, S.lines), call, [expr(E, S), {atom, 1, N}, Places, Names]);
expr({call, At, F, As}, S) -> {Places, Names} = arguments(As, S), run(line(At, S.lines), call, [expr(F, S), Places, Names]);
expr({filter, At, E, Name, As}, S) -> filter(At, Name, As, expr(E, S), S);
expr({test, At, E, No, Name, As}, S) ->
    {Places, Names} = arguments(As, S),
    Test = case of_program(tests, Name, S) of
        {M, F} -> {call, line(At, S.lines), {remote, 1, {atom, 1, M}, {atom, 1, F}}, [expr(E, S) | [expr(A, S) || {place, _, A} <- As]]};
        undefined ->
            kylix_jinja_filters:is_test(Name) ? {call, line(At, S.lines), {remote, 1, {atom, 1, kylix_jinja_filters}, {atom, 1, test}}, [{atom, 1, binary_to_atom(Name)}, expr(E, S), Places, Names]} : missing(At, "test", Name, S)
    end,
    No === true ? {op, 1, 'not', Test} : Test;
expr({choice, At, Cond, Then, Else}, S0) ->
    S = inside_if(S0),
    choice(At, Cond, [expr(Then, S)], [Else === undefined ? run(line(At, S.lines), undefined, [text("the inline if-expression evaluated to false and no else section was defined.")]) : expr(Else, S)], S);
expr({'and', At, A, B}, S) -> V = {var, 1, variable('And', At)}, {'case', 1, run(line(At, S.lines), is_true, [{match, 1, V, expr(A, S)}]), [{clause, 1, [{atom, 1, true}], [], [expr(B, S)]}, {clause, 1, [{atom, 1, false}], [], [V]}]};
expr({'or', At, A, B}, S) -> V = {var, 1, variable('Or', At)}, {'case', 1, run(line(At, S.lines), is_true, [{match, 1, V, expr(A, S)}]), [{clause, 1, [{atom, 1, true}], [], [V]}, {clause, 1, [{atom, 1, false}], [], [expr(B, S)]}]};
expr({'not', At, E}, S) -> {op, 1, 'not', run(line(At, S.lines), is_true, [expr(E, S)])};
expr({compare, At, A, [{Op, B}]}, S) -> run(line(At, S.lines), compare, [{atom, 1, binary_to_atom(Op)}, expr(A, S), expr(B, S)]);
%% a < b < c is a < b and b < c, and b is calculated once.
expr({compare, At, A, Ops}, S) ->
    Vs = [{var, 1, variable('Cmp', At * 100 + N)} || N <- lists:seq(0, length(Ops))],
    Chain = lists:foldr(fun({{Op, B}, Left, Right}, Rest) ->
        One = run(line(At, S.lines), compare, [{atom, 1, binary_to_atom(Op)}, Left, {match, 1, Right, expr(B, S)}]),
        Rest === last ? One : {op, 1, 'andalso', One, Rest}
    end, last, lists:zip3(Ops, lists:droplast(Vs), tl(Vs))),
    {block, 1, [{match, 1, hd(Vs), expr(A, S)}, Chain]};
expr({joined, At, Es}, S) -> run(line(At, S.lines), join, [list([expr(E, S) || E <- Es]), S.auto]);
expr({negative, At, E}, S) -> run(line(At, S.lines), negative, [expr(E, S)]);
expr({positive, At, E}, S) -> run(line(At, S.lines), positive, [expr(E, S)]);
expr({slice, At, _, _, _}, _) -> throw({At, "a slice is only for one dimension"});
expr({Op, At, A, B}, S) -> run(line(At, S.lines), op, [{atom, 1, binary_to_atom(Op)}, expr(A, S), expr(B, S)]).

-spec optional(undefined | ast(), scope()) -> code().
optional(undefined, _) -> {atom, 1, null};
optional(E, S) -> expr(E, S).

-spec choice(non_neg_integer(), ast(), ast(), ast(), scope()) -> code().
choice(At, Cond, Then, Else, S) ->
    {'case', 1, run(line(At, S.lines), is_true, [expr(Cond, S)]), [{clause, 1, [{atom, 1, true}], [], Then}, {clause, 1, [{atom, 1, false}], [], Else}]}.

%% The filter or test of the program with this name
-spec of_program(filters | tests, binary(), scope()) -> undefined | {module(), atom()}.
of_program(Kind, Name, S) -> maps:get(Name, maps:get(Kind, S.options, #{}), undefined).

-spec filters([ast()], code(), scope()) -> code().
filters(Filters, Value, S) -> lists:foldl(({filter, At, Name, As}, V) -> filter(At, Name, As, V, S), Value, Filters).

-spec filter(non_neg_integer(), binary(), [ast()], code(), scope()) -> code().
filter(At, Name, As, Value, S) ->
    Line = line(At, S.lines),
    case of_program(filters, Name, S) of
        {M, F} -> {call, Line, {remote, 1, {atom, 1, M}, {atom, 1, F}}, [Value | [expr(A, S) || {place, _, A} <- As]]};
        undefined ->
            case kylix_jinja_filters:is_filter(Name) of
                true ->
                    {Places, Names} = arguments(As, S),
                    {call, Line, {remote, 1, {atom, 1, kylix_jinja_filters}, {atom, 1, filter}}, [{atom, 1, binary_to_atom(Name)}, Value, Places, Names, S.auto]};
                false -> missing(At, "filter", Name, S)
            end
    end.

%% Inside of an {% if %} it is wrong only when the page comes there: {% if "money" is filter %}{{ x|money }}{% endif %}
-spec missing(non_neg_integer(), filter | test, binary(), scope()) -> no_return().
missing(At, Kind, Name, S) ->
    Why = iolist_to_binary(["there is no ", Kind, " ", Name]),
    S?.in_if === true orelse throw({At, Why}),
    run(line(At, S.lines), fail, [{atom, 1, 'TemplateRuntimeError'}, text(Why)]).

%% The arguments of a call: a list, and a map with the ones that have names.
-spec arguments([ast()], scope()) -> {code(), code()}.
arguments(As, S) ->
    _ = lists:foldl(fun
        ({place, At, _}, Seen) when Seen =/= [] -> throw({At, "an argument without a name comes after one that has it"});
        ({place, _, _}, Seen) -> Seen;
        ({rest, _, _}, Seen) -> Seen;
        ({named, At, N, _}, Seen) -> N in Seen andalso throw({At, ["the argument ", atom_to_list(N), " is repeated"]}), [N | Seen];
        ({names, _, _}, Seen) -> ['**' | Seen]
    end, [], As),
    Places = case [A || {rest, _, _} = A <- As] of
        [] -> list([expr(E, S) || {place, _, E} <- As]);
        _ -> {call, 1, {remote, 1, {atom, 1, lists}, {atom, 1, append}}, [list([case A of {place, _, E} -> list([expr(E, S)]); {rest, At, E} -> run(line(At, S.lines), items, [expr(E, S)]) end || A <- As, element(1, A) in [place, rest]])]}
    end,
    Named = {map, 1, [{map_field_assoc, 1, {atom, 1, N}, expr(E, S)} || {named, _, N, E} <- As]},
    {Places, lists:foldl(({names, At, E}, M) -> run(line(At, S.lines), more_names, [M, expr(E, S)]), Named, [A || {names, _, _} = A <- As])}.

%% ------------------------------------------------------------------------------------------------
%% Pieces of code

-spec run(pos_integer(), atom(), [code()]) -> code().
run(Line, F, As) -> {call, Line, {remote, Line, {atom, Line, kylix_jinja_run}, {atom, Line, F}}, As}.
-spec t() -> code().
t() -> {var, 1, 'T'}.
-spec text(binary() | atom() | integer() | float() | boolean() | [ast()]) -> code().
text(T) -> erl_parse:abstract(T).
-spec list([code()]) -> code().
list(Es) -> lists:foldr((E, T) -> {cons, 1, E, T}, {nil, 1}, Es).
-spec map(pos_integer(), [{atom(), code()}]) -> code().
map(Line, Pairs) -> {map, Line, [{map_field_assoc, Line, {atom, Line, K}, V} || {K, V} <- Pairs]}.
%% Each place of the template has its own variables.
-spec variable(atom(), non_neg_integer()) -> atom().
variable(Kind, At) -> list_to_atom(unicode:characters_to_list([atom_to_list(Kind), "@", integer_to_list(At)])).
