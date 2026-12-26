%% Texts with holes. Two kinds:
%%   "Hello {{Name}}, {{length(Items)}} items": Erlang expressions, with the variables of a map.
%%   "$scheme://${host}/": names, as in the configuration of nginx.
%% See docs/GRAMATICA.md.
-module(kylix_template).
-export_type([values/0, how/0, error/0]).
-export([render/2, render/3, prepare/1, prepare/2, compile/2, compile/3, load/2, load/3, vars/2, io/1, html/1]).

%% The values of a text, by the names of its variables: name for {{Name}}.
-type values() :: #{atom() => term()}.
%% What is done with each value: io puts it in the text as it is, and html escapes it, unless it is {safe, Value}.
-type how() :: io | html.
%% As in kylix_grammar:format/2
-type error() :: kylix_grammar:error().
-type render() :: fun((values()) -> {ok, iodata()} | {error, error()}).
-type part() :: binary() | {hole, kylix_grammar:mark(), [erl_parse:abstract_expr()]}.

grammar
template <- (hole / <(!"{{" .)+>)* ;
hole     <- "{{" At:@ Code:<(inner / !"}}" .)*> "}}" => {hole, At, Code} ;
inner    <- "{" (inner / !"}" .)* "}" / "\"" ("\\" . / [^"\\])* "\"" / "'" ("\\" . / [^'\\])* "'" / "$" "\\"? . ;

vars     <- (dollar / var / <[^$]+>)* ;
dollar   <- "$$" => ~"$" ;
var      <- "$" At:@ Name:("{" name "}" / name) => {var, At, Name} ;
name "a name" <- <[a-zA-Z_] [a-zA-Z0-9_]*> ;
end.

%% The text with the values of a map. For a text used only once.
-spec render(unicode:chardata(), values(), how()) -> {ok, iodata()} | {error, error()}.
render(Text, Values, How ?= io) ->
    maybe
        {ok, Render} ?= prepare(Text, How),
        Render(Values)
    end.

%% The text is read once, and there is no module nor need of the compiler. That of load/2 is faster.
-spec prepare(unicode:chardata(), how()) -> {ok, render()} | {error, error()}.
prepare(Text, How ?= io) ->
    maybe
        {ok, Parts0} ?= parts(Text),
        Parts = Parts0.map(fun
            ({hole, At, [{var, _, N}]}) -> {value, At, key(N)};
            ({hole, At, Es}) -> {hole, At, Es, names(Es).map(N -> key(N))};
            (P) -> P
        end),
        Needed = Parts.flatmap(fun
            ({value, At, K}) -> [{At, K}];
            ({hole, At, _, Ks}) -> [{At, K} || K <- Ks];
            (_) -> []
        end),
        {ok, fun(Values) ->
            case [Need || {_, K} = Need <- Needed, K not in Values] of
                [] -> {ok, [case P of
                    {value, _, K} -> ?MODULE:How(map_get(K, Values));
                    {hole, _, Es, Ks} -> {value, V, _} = erl_eval:exprs(Es, #{variable(K) => map_get(K, Values) || K <- Ks}), ?MODULE:How(V);
                    _ -> P
                end || P <- Parts]};
                [{At, K} | _] -> no_value(Text, At, variable(K))
            end
        end}
    end.

%% A module with render(Values) -> Iodata, for a text used many times.
-spec compile(module(), unicode:chardata(), how()) -> {ok, module(), Beam :: binary()} | {error, error()}.
compile(Module, Text, How ?= io) ->
    maybe
        {ok, Parts} ?= parts(Text),
        At = erl_anno:new(1),
        Names = [from {hole, _, Es} in Parts, N in names(Es) select N].lists:usort(),
        Pattern = {map, At, [{map_field_exact, At, {atom, At, key(N)}, {var, At, N}} || N <- Names]},
        Io = fun(Es) -> {call, At, {remote, At, {atom, At, ?MODULE}, {atom, At, How}}, [{block, At, Es}]} end,
        Body = lists:foldr((P, T) -> {cons, At, case P of {hole, _, Es} -> Io(Es); _ -> erl_parse:abstract(P, 1) end, T}, {nil, At}, Parts),
        {ok, Module, Beam} ?= compiled(compile:forms([{attribute, At, module, Module}, {attribute, At, export, [{render, 1}]},
            {function, At, render, 1, [{clause, At, [Pattern], [], [Body]}]}], [return_errors])),
        {ok, Module, Beam}
    end.

-spec compiled(tuple()) -> {ok, module(), binary()} | {error, error()}.
compiled({error, [{_, [{_, M, E} | _]} | _], _}) -> {error, #{line => 1, column => 1, source => "", message => unicode:characters_to_binary(M:format_error(E))}};
compiled(Ok) -> Ok.

-spec load(module(), unicode:chardata(), how()) -> ok | {error, error()}.
load(Module, Text, How ?= io) ->
    maybe
        {ok, Module, Beam} ?= compile(Module, Text, How),
        code:purge(Module),
        {module, Module} = code:load_binary(Module, atom_to_list(Module), Beam),
        ok
    end.

%% For a text with $names, all of them in Names.
-spec vars(unicode:chardata(), Names :: [binary()]) -> {ok, fun((#{binary() => iodata()}) -> iodata())} | {error, error()}.
vars(Text, Names) ->
    maybe
        {ok, Parts} ?= parse(vars, Text),
        [] ?= [kylix_grammar:error_at(Text, At, ["there is no $", N]) || {var, At, N} <- Parts, N not in Names],
        {ok, case Parts of
            [] -> fun(_) -> ~"" end;
            [{var, _, N}] -> fun(#{N := V}) -> V end;
            [P] -> fun(_) -> P end;
            _ -> fun(Values) -> [case P of {var, _, N} -> map_get(N, Values); _ -> P end || P <- Parts] end
        end}
    else
        [Error | _] -> {error, Error};
        Error -> Error
    end.

%% The parts of a text, with the expressions already read.
-spec parts(unicode:chardata()) -> {ok, [part()]} | {error, error()}.
parts(Text) ->
    maybe
        {ok, Parts} ?= parse(template, Text),
        Read = [case P of {hole, At, Code} -> {hole, At, expressions(Code)}; _ -> P end || P <- Parts],
        [] ?= [kylix_grammar:error_at(Text, At, Why) || {hole, At, {error, Why}} <- Read],
        {ok, Read}
    else
        [Error | _] -> {error, Error};
        Error -> Error
    end.

-spec expressions(binary()) -> [erl_parse:abstract_expr()] | {error, iodata()}.
expressions(Code) ->
    case kylix_grammar:read_expressions(unicode:characters_to_list(Code), 1) of
        {ok, Es} -> Es;
        incomplete -> {error, "the expression is not complete"};
        {error, _, Why} -> {error, Why}
    end.

-spec no_value(unicode:chardata(), kylix_grammar:mark(), atom()) -> {error, error()}.
no_value(Text, At, N) -> {error, kylix_grammar:error_at(Text, At, ["there is no value for ", atom_to_list(N)])}.

%% The variables that the expressions use and do not bind.
-spec names([erl_parse:abstract_expr()]) -> [atom()].
names(Es) ->
    variables(Es).lists:usort().filter(N -> N !== '_' andalso is_free(N, Es)).

-spec variables(term()) -> [atom()].
variables({var, _, N}) -> [N];
variables(T) when is_tuple(T) -> variables(tuple_to_list(T));
variables([H | T]) -> variables(H) ++ variables(T);
variables(_) -> [].

%% erl_lint knows the scopes: it says which ones are unbound.
-spec is_free(atom(), [erl_parse:abstract_expr()]) -> boolean().
is_free(N, Es) ->
    case erl_lint:exprs(Es, []) of
        {error, Errors, _} -> [E || {_, L} <- Errors, {_, _, E} <- L].any(E -> is_tuple(E) andalso element(1, E) === unbound_var andalso element(2, E) === N);
        _ -> false
    end.

%% The variable Name is the key name.
-spec key(atom()) -> atom().
key(N) -> [C | T] = atom_to_list(N), list_to_atom([string:to_lower(C) | T]).

-spec variable(atom()) -> atom().
variable(K) -> [C | T] = atom_to_list(K), list_to_atom([string:to_upper(C) | T]).

%% What a value becomes in the text.
-spec io(unicode:chardata() | number() | atom()) -> unicode:chardata().
io(V) when is_binary(V); is_list(V) -> V;
io(V) when is_integer(V) -> integer_to_binary(V);
io(V) when is_float(V) -> float_to_binary(V, [short]);
io(V) when is_atom(V) -> atom_to_binary(V).

%% The same, with the characters that mean something in HTML escaped.
-spec html({safe, term()} | [{safe, term()} | unicode:chardata()] | unicode:chardata() | number() | atom()) -> unicode:chardata().
html({safe, V}) -> io(V);
%% Parts already in HTML may be in a list with others that are not.
html(V) ->
    try text(V)
    catch error:badarg when is_list(V) -> has_safe(V) ? [html(X) || X <- pieces(V)] : error(badarg)
    end.

-spec has_safe(term()) -> boolean().
has_safe([H | T]) -> has_safe(H) orelse has_safe(T);
has_safe({safe, _}) -> true;
has_safe(_) -> false.

%% The elements of a list, where a character is a text.
-spec pieces(term()) -> [term()].
pieces([C | T]) when is_integer(C) -> [[C] | pieces(T)];
pieces([H | T]) -> [H | pieces(T)];
pieces([]) -> [];
pieces(Tail) -> [Tail].

-spec text(term()) -> binary().
text(V) ->
    B = case io(V) of T when is_binary(T) -> T; T -> case unicode:characters_to_binary(T) of U when is_binary(U) -> U; _ -> iolist_to_binary(T) end end,
    case binary:match(B, [~"&", ~"<", ~">", ~"\"", ~"'"]) of
        nomatch -> B;
        _ -> <<from <<C>> in B select <<(escape(C))/binary>>>>
    end.

-spec escape(byte()) -> binary().
escape($&) -> ~"&amp;";
escape($<) -> ~"&lt;";
escape($>) -> ~"&gt;";
escape($") -> ~"&quot;";
escape($') -> ~"&#39;";
escape(C) -> <<C>>.
