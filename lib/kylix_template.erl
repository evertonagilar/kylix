%% Texts with holes. Two kinds:
%%   "Hello {{Name}}, {{length(Items)}} items": Erlang expressions, with the variables of a map.
%%   "$scheme://${host}/": names, as in the configuration of nginx.
%% See docs/GRAMATICA.md.
-module(kylix_template).
-compile({parse_transform, kylix_grammar}).
-export([render/2, render/3, prepare/1, prepare/2, compile/2, compile/3, load/2, load/3, vars/2, io/1, html/1]).

-grammar("""
template <- (hole / <(!"{{" .)+>)* ;
hole     <- "{{" At:@ Code:<(!"}}" .)*> "}}" => {hole, At, Code} ;

vars     <- (dollar / var / <[^$]+>)* ;
dollar   <- "$$" => <<"$">> ;
var      <- "$" At:@ Name:("{" name "}" / name) => {var, At, Name} ;
name "a name" <- <[a-zA-Z_] [a-zA-Z0-9_]*> ;
""").

%% The text, as iodata, with the values of a map: {{Name}} is the value of the key name.
%% {ok, Iodata} | {error, Error}, with Error as in kylix_grammar:format/2. For a text used only once.
%%
%% The last argument of these functions says what is done with each value: io, the default, puts it in
%% the text as it is, and html escapes it, unless it is {safe, Value}.
render(Text, Values) -> render(Text, Values, io).
render(Text, Values, How) ->
    maybe
        {ok, Render} ?= prepare(Text, How),
        Render(Values)
    end.

%% {ok, fun(Values) -> {ok, Iodata} | {error, Error}}: the text is read once, and there is no module
%% nor need of the compiler. That of load/2 is faster.
prepare(Text) -> prepare(Text, io).
prepare(Text, How) ->
    maybe
        {ok, Parts0} ?= parts(Text),
        Parts = [case P of
            {hole, At, [{var, _, N}]} -> {value, At, key(N)};
            {hole, At, Es} -> {hole, At, Es, [key(N) || N <- names(Es)]};
            _ -> P
        end || P <- Parts0],
        {ok, fun(Values) ->
            case [{At, K} || P <- Parts, is_tuple(P), {At, K} <- case P of {value, At, K} -> [{At, K}]; {hole, At, _, Ks} -> [{At, K} || K <- Ks] end, not is_map_key(K, Values)] of
                [] -> {ok, [case P of
                    {value, _, K} -> ?MODULE:How(map_get(K, Values));
                    {hole, _, Es, Ks} -> {value, V, _} = erl_eval:exprs(Es, #{variable(K) => map_get(K, Values) || K <- Ks}), ?MODULE:How(V);
                    _ -> P
                end || P <- Parts]};
                [{At, K} | _] -> no_value(Text, At, variable(K))
            end
        end}
    end.

%% {ok, Module, Beam}: a module with render(Values) -> Iodata, for a text used many times.
compile(Module, Text) -> compile(Module, Text, io).
compile(Module, Text, How) ->
    maybe
        {ok, Parts} ?= parts(Text),
        Names = lists:usort([N || {hole, _, Es} <- Parts, N <- names(Es)]),
        Pattern = {map, 1, [{map_field_exact, 1, {atom, 1, key(N)}, {var, 1, N}} || N <- Names]},
        Io = fun(Es) -> {call, 1, {remote, 1, {atom, 1, ?MODULE}, {atom, 1, How}}, [{block, 1, Es}]} end,
        Body = lists:foldr(fun(P, T) -> {cons, 1, case P of {hole, _, Es} -> Io(Es); _ -> erl_parse:abstract(P, 1) end, T} end, {nil, 1}, Parts),
        {ok, Module, Beam} ?= compiled(compile:forms([{attribute, 1, module, Module}, {attribute, 1, export, [{render, 1}]},
            {function, 1, render, 1, [{clause, 1, [Pattern], [], [Body]}]}], [return_errors])),
        {ok, Module, Beam}
    end.

compiled({error, [{_, [{_, M, E} | _]} | _], _}) -> {error, #{line => 1, column => 1, source => "", message => unicode:characters_to_binary(M:format_error(E))}};
compiled(Ok) -> Ok.

%% ok | {error, Error}
load(Module, Text) -> load(Module, Text, io).
load(Module, Text, How) ->
    maybe
        {ok, Module, Beam} ?= compile(Module, Text, How),
        code:purge(Module),
        {module, Module} = code:load_binary(Module, atom_to_list(Module), Beam),
        ok
    end.

%% {ok, fun((#{Name => iodata()}) -> iodata())} for a text with $names, all of them in Names (binaries).
vars(Text, Names) ->
    maybe
        {ok, Parts} ?= parse(vars, Text),
        [] ?= [kylix_grammar:error_at(Text, At, ["there is no $", N]) || {var, At, N} <- Parts, not lists:member(N, Names)],
        {ok, case Parts of
            [] -> fun(_) -> <<>> end;
            [{var, _, N}] -> fun(#{N := V}) -> V end;
            [P] -> fun(_) -> P end;
            _ -> fun(Values) -> [case P of {var, _, N} -> map_get(N, Values); _ -> P end || P <- Parts] end
        end}
    else
        [Error | _] -> {error, Error};
        Error -> Error
    end.

%% The parts of a text, with the expressions already read.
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

expressions(Code) ->
    case kylix_grammar:read_expressions(unicode:characters_to_list(Code), 1) of
        {ok, Es} -> Es;
        incomplete -> {error, "the expression is not complete"};
        {error, _, Why} -> {error, Why}
    end.

no_value(Text, At, N) -> {error, kylix_grammar:error_at(Text, At, ["there is no value for ", atom_to_list(N)])}.

%% The variables that the expressions use and do not bind.
names(Es) ->
    Used = lists:usort(variables(Es)),
    [N || N <- Used, N =/= '_', is_free(N, Es)].

variables({var, _, N}) -> [N];
variables(T) when is_tuple(T) -> variables(tuple_to_list(T));
variables([H | T]) -> variables(H) ++ variables(T);
variables(_) -> [].

%% erl_lint knows the scopes: it says which ones are unbound.
is_free(N, Es) ->
    case erl_lint:exprs(Es, []) of
        {error, Errors, _} -> lists:any(fun({_, _, {unbound_var, V}}) -> V =:= N; ({_, _, {unbound_var, V, _}}) -> V =:= N; (_) -> false end, [E || {_, L} <- Errors, E <- L]);
        _ -> false
    end.

%% The variable Name is the key name.
key(N) -> [C | T] = atom_to_list(N), list_to_atom([string:to_lower(C) | T]).
variable(K) -> [C | T] = atom_to_list(K), list_to_atom([string:to_upper(C) | T]).

%% What a value becomes in the text.
io(V) when is_binary(V); is_list(V) -> V;
io(V) when is_integer(V) -> integer_to_binary(V);
io(V) when is_float(V) -> float_to_binary(V, [short]);
io(V) when is_atom(V) -> atom_to_binary(V).

%% The same, with the characters that mean something in HTML escaped.
html({safe, V}) -> io(V);
html(V) ->
    B = case io(V) of T when is_binary(T) -> T; T -> case unicode:characters_to_binary(T) of U when is_binary(U) -> U; _ -> iolist_to_binary(T) end end,
    case binary:match(B, [<<"&">>, <<"<">>, <<">">>, <<"\"">>, <<"'">>]) of
        nomatch -> B;
        _ -> << <<(case C of $& -> <<"&amp;">>; $< -> <<"&lt;">>; $> -> <<"&gt;">>; $" -> <<"&quot;">>; $' -> <<"&#39;">>; _ -> <<C>> end)/binary>> || <<C>> <= B >>
    end.
