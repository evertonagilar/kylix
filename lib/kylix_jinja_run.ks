%% What a template of kylix_jinja does while a page is made. The values are as in Jinja, that has the rules of
%% Python, and not of Erlang:
%%
%%   Kylix                      Jinja
%%   binary                     str; other atoms too: online is "online"
%%   integer, float, boolean    the same
%%   null, none                 None
%%   undefined                  a name that does not exist
%%   list, tuple                the same; "abc" is a list of numbers, so write ~"abc"
%%   map                        dict, in the order of the keys. d.name is the key name, or else <<"name">>
%%   {safe, Html}               Markup: it is not escaped
%%   fun, {function, F}         a function; F(Args, Names) also takes the arguments with names
%%
%% What changes while a page is made is in the process dictionary, and goes away at the end: the names of each
%% template, with a key {'$jinja', N}, the namespace(), cycler() and loop.changed().
-module(kylix_jinja_run).
-export([render/4, fail/2]).
%% For the code of the templates
-export([name/3, set/3, import_name/3, set_in/3, unpack/2, out/2, markup/2, for/6, macro/6, self/2, super/5, block/4, extends/2, has_parent/1, finish/2,
    include/4, import/3, member/2, undefined/1, dict/1, more_names/2, attr/2, item/2, slice/4, call/3, call/4, op/3, compare/3, join/2, negative/1, positive/1, is_true/1]).
%% For the filters
-export([value/1, is_undefined/1, no_value/1, is_string/1, str/1, repr/1, escape/1, items/1, pairs/1, key/1, equal/2, less/2, type/1]).

-type jval() :: atom() | number() | bitstring() | fun() | [jval()] | tuple() | map().
-type template() :: #{name := binary(), root := (page) -> iodata, blocks := #{atom() => (page, map, pos_integer) -> iodata}}.
%% The key of a template that is being used
-type page() :: {'$jinja', non_neg_integer()}.
%% Gives a template from its name
-type load() :: (binary) -> template | none.

%% vars: the names of the top. own: the ones that this template gave itself, and who imports it sees.
%% blocks: for each name, the block of the template that is the last one, and then the ones of its parents.
-record page { vars: map = #{}, own: #{atom() => []} = #{}, globals: map = #{}, blocks: map = #{}, parent: none | template = none, load: load }.
-record '$loop' { index0: non_neg_integer, size: non_neg_integer, previous: term, next: term, depth0: non_neg_integer, key: page,
    recur: none | ((term, non_neg_integer) -> iodata), auto: boolean }.
-record '$macro' { name: atom, params: [{atom(), none | ((map) -> term)}], body: (map) -> iodata, special: [atom],
    around: none | map, auto: boolean }.

%% Includes, macros and blocks one inside the other. More than this is a template that never ends.
-define(DEEPEST, 400).

-spec render(load(), binary(), map(), Globals :: map()) -> iodata().
render(Load, Name, Values, Globals) ->
    First = get('$jinja') ?? 0,
    put('$jinja', First),
    Deep = put('$jinja_deep', 0),
    try
        root(loaded(Load, Name), Load, Values, Globals)
    after
        [erase({'$jinja', N}) || N <- lists:seq(First, get('$jinja') - 1)],
        First === 0 ? erase('$jinja') : put('$jinja', First),
        Deep === undefined ? erase('$jinja_deep') : put('$jinja_deep', Deep)
    end.

%% The errors have the names of the ones of Jinja and Python.
-spec fail(atom(), unicode:chardata()) -> no_return().
fail(Class, Why) -> error({template, Class, unicode:characters_to_binary(Why)}).

%% ================================================================================================
%% Templates
%% ================================================================================================

-spec root(template(), load(), map(), map()) -> iodata().
root(Template, Load, Vars, Globals) ->
    {_, Out} = page(Template, Load, Vars, Globals),
    Out.

-spec page(template(), load(), map(), map()) -> {page(), iodata()}.
page(#{root := Root, blocks := Blocks}, Load, Vars, Globals) ->
    T = fresh(#page{vars = Vars, globals = Globals, load = Load, blocks = #{N => [B] || N := B <- Blocks}}),
    {T, deeper(fun() -> Root(T) end)}.

-spec fresh(#page{} | map() | tuple() | non_neg_integer() | atom()) -> page().
fresh(Value) ->
    N = get('$jinja'),
    put('$jinja', N + 1),
    put({'$jinja', N}, Value),
    {'$jinja', N}.

-spec deeper(fun(() -> R)) -> R when R :: term().
deeper(F) ->
    Deep = get('$jinja_deep'),
    Deep < ?DEEPEST orelse fail('RecursionError', "templates, macros or blocks call each other without end"),
    put('$jinja_deep', Deep + 1),
    Out = F(),
    put('$jinja_deep', Deep),
    Out.

-spec loaded(load(), binary()) -> template().
loaded(Load, Name) ->
    case Load(Name) of
        none -> fail('TemplateNotFound', Name);
        Template -> Template
    end.

%% Only {% include %} takes a list of names.
-spec one_template(load(), jval()) -> template().
one_template(Load, Given) ->
    type(Given) === list andalso fail('TypeError', "the name of a template is a text, not a list"),
    find_template(Load, Given).

%% A template, or the first that exists of a list.
-spec find_template(load(), jval()) -> template().
find_template(Load, Given) ->
    case type(Given) of
        string -> loaded(Load, str(Given));
        list ->
            case [Found || One <- Given, is_string(One), Found <- [Load(str(One))], Found !== none] of
                [First | _] -> First;
                [] when Given === [] -> fail('TemplatesNotFound', "Tried to select from an empty list of templates");
                [] -> fail('TemplatesNotFound', ["none of the templates given were found: ", lists:join(", ", [str(N) || N <- Given])])
            end;
        undefined -> no_value(Given);
        _ -> fail('TypeError', "the name of a template is a text")
    end.

-spec extends(reference(), jval()) -> #page{} | undefined.
extends(T, Name) ->
    #page{load = Load, blocks = Blocks, parent = Before} = P = get(T),
    Before === none orelse fail('TemplateRuntimeError', "extended multiple times"),
    #{blocks := More} = Parent = one_template(Load, Name),
    put(T, P#page{parent = Parent, blocks = maps:fold(fun(N, B, All) -> All#{N => maps:get(N, All, []) ++ [B]} end, Blocks, More)}).

-spec has_parent(page()) -> boolean().
has_parent(T) -> (get(T))#page.parent !== none.

%% The end of a template: with a parent, it is the page of the parent that comes now, with the same names.
-spec finish(page(), iodata()) -> iodata().
finish(T, Out) ->
    case get(T) of
        #page{parent = none} -> Out;
        #page{parent = #{root := Root}} = P -> put(T, P#page{parent = none}), [Out | deeper(fun() -> Root(T) end)]
    end.

-spec block(page(), atom(), map(), boolean()) -> iodata().
block(T, Name, Locals, Required) ->
    #page{blocks = #{Name := All}} = get(T),
    Required andalso tl(All) === [] andalso fail('TemplateRuntimeError', ["Required block '", atom_to_list(Name), "' not found"]),
    deeper(fun() -> (hd(All))(T, Locals, 1) end).

-spec self(page(), boolean()) -> {'$self', page(), boolean()}.
self(T, Auto) -> {'$self', T, Auto}.

%% The same block in the parent. It is a value: super() is its text, and super.super the one of the next.
-spec super(page(), atom(), non_neg_integer(), map(), boolean()) -> {'$super', page(), atom(), pos_integer(), map(), boolean()} | {'$undefined', binary()}.
super(T, Name, Level, Locals, Auto) ->
    #page{blocks = Blocks} = get(T),
    length(maps:get(Name, Blocks, [])) > Level ? {'$super', T, Name, Level + 1, Locals, Auto}
        : undefined(["there is no parent block called '", atom_to_list(Name), "'."]).

-spec include(page(), jval(), boolean(), none | map()) -> iodata().
include(T, Name, IfMissing, Locals) ->
    #page{load = Load, vars = Vars, globals = Globals} = get(T),
    try find_template(Load, Name) of
        Template -> root(Template, Load, Locals === none ? #{} : maps:merge(Vars, Locals), Globals)
    catch
        error:{template, Class, _} when IfMissing, Class in ['TemplateNotFound', 'TemplatesNotFound'] -> []
    end.

-spec import(page(), jval(), none | map()) -> {'$module', page(), iodata()}.
import(T, Name, Locals) ->
    #page{load = Load, vars = Vars, globals = Globals} = get(T),
    {T1, Out} = page(one_template(Load, Name), Load, Locals === none ? #{} : maps:merge(Vars, Locals), Globals),
    {'$module', T1, Out}.

%% A name that a template gives to who imports it.
-spec member({'$module', page(), iodata()}, atom()) -> jval().
member({'$module', T, _}, Name) ->
    case get(T) of
        #page{own = #{Name := _}, vars = #{Name := V}} -> V;
        _ -> undefined(["the template does not export the requested name '", atom_to_list(Name), "'"])
    end.

%% ------------------------------------------------------------------------------------------------
%% Names

%% In the scope, in the template, in the ones of the program, or in the ones of Jinja.
-spec name(atom(), map(), page()) -> jval().
name(Name, Locals, T) ->
    case Locals of
        #{Name := V} -> value(V);
        _ ->
            #page{vars = Vars, globals = Globals} = get(T),
            case find(Name, Vars) of
                {ok, V} -> value(V);
                error ->
                    case find(Name, Globals) of
                        {ok, V} -> value(V);
                        error -> kylix_jinja_filters:is_global(Name) ? {function, fun(As, Ns) -> global(Name, As, Ns) end} : undefined(["'", atom_to_list(Name), "' is undefined"])
                    end
            end
    end.

-spec find(atom() | binary(), map()) -> {ok, jval()} | error.
find(Name, Map) ->
    case Map of
        #{Name := V} -> {ok, V};
        _ -> maps:find(atom_to_binary(Name), Map)
    end.

-spec set(page(), atom(), jval()) -> jval().
set(T, Name, V) ->
    #page{vars = Vars, own = Own} = P = get(T),
    put(T, P#page{vars = Vars#{Name => V}, own = hd(atom_to_list(Name)) === $_ ? Own : Own#{Name => []}}).

-spec import_name(page(), atom(), jval()) -> jval().
import_name(T, Name, V) ->
    #page{vars = Vars, own = Own} = P = get(T),
    put(T, P#page{vars = Vars#{Name => V}, own = maps:remove(Name, Own)}).

%% {% set space.name = V %}
-spec set_in(jval(), atom(), jval()) -> jval().
set_in({'$namespace', Key}, Name, V) -> put(Key, (get(Key))#{Name => V});
set_in(_, _, _) -> fail('TemplateRuntimeError', "cannot assign attribute on non-namespace object").

-spec unpack(jval(), non_neg_integer()) -> [jval()].
unpack(V, N) ->
    Parts = items(V),
    case length(Parts) of
        N -> Parts;
        More when More > N -> fail('ValueError', ["too many values to unpack (expected ", integer_to_list(N), ")"]);
        Less -> fail('ValueError', ["not enough values to unpack (expected ", integer_to_list(N), ", got ", integer_to_list(Less), ")"])
    end.

%% The functions of Jinja that keep something for later. The other ones are in kylix_jinja_filters.
-spec global(atom(), [jval()], map()) -> jval().
global(namespace, As, Ns) -> {'$namespace', fresh(maps:merge(kylix_jinja_filters:global(dict, As, #{}), Ns))};
global(cycler, [_ | _] = Items, _) -> {'$cycler', list_to_tuple(Items), fresh(0)};
global(cycler, [], _) -> fail('RuntimeError', "at least one item has to be provided");
global(joiner, As, Ns) -> {'$joiner', case As of [Sep | _] -> Sep; [] -> maps:get(sep, Ns, ", ") end, fresh(first)};
global(Name, As, Ns) -> kylix_jinja_filters:global(Name, As, Ns).

%% ------------------------------------------------------------------------------------------------
%% Loops

%% Kind: plain if nobody looks at the variable loop, and recursive if it may be called.
-spec for(atom(), jval(), jval(), fun(), jval(), boolean()) -> iodata() | [jval()].
for(Kind, Given, Test, Turn, None, Auto) -> turns(Kind, Given, Test, Turn, None, Auto, 0).

-spec turns(atom(), jval(), none | fun(), fun(), fun(), boolean(), non_neg_integer()) -> iodata().
turns(Kind, Given, Test, Turn, None, Auto, Depth) ->
    All = items(Given),
    case Test === all ? All : [I || I <- All, Test(I)] of
        [] -> None();
        Items when Kind === plain -> [Turn(I, none) || I <- Items];
        Items ->
            Recur = Kind === recursive ? fun(Inside, D) -> deeper(fun() -> turns(Kind, Inside, Test, Turn, None, Auto, D) end) end : none,
            Loop = #'$loop'{index0 = 0, size = length(Items), previous = undefined("there is no previous item"), next = undefined("there is no next item"), depth0 = Depth, key = fresh(none), recur = Recur, auto = Auto},
            turn(Items, Loop, Turn)
    end.

-spec turn([jval()], #'$loop'{}, fun()) -> iodata().
turn([Item | Rest], #'$loop'{index0 = N} = Loop, Turn) ->
    Out = Turn(Item, case Rest of [Next | _] -> Loop#'$loop'{next = Next}; [] -> Loop end),
    [Out | turn(Rest, Loop#'$loop'{index0 = N + 1, previous = Item}, Turn)];
turn([], _, _) -> [].

-spec loop(#'$loop'{}, atom()) -> jval().
loop(#'$loop'{index0 = N, size = Size, depth0 = D} = L, Name) ->
    case Name of
        index -> N + 1;
        index0 -> N;
        revindex -> Size - N;
        revindex0 -> Size - N - 1;
        first -> N === 0;
        last -> N + 1 === Size;
        length -> Size;
        previtem -> L#'$loop'.previous;
        nextitem -> L#'$loop'.next;
        depth -> D + 1;
        depth0 -> D;
        _ -> undefined(["'loop' has no attribute '", atom_to_list(Name), "'"])
    end.

%% ------------------------------------------------------------------------------------------------
%% Macros

-spec macro(atom(), [{atom(), none | fun((map()) -> jval())}], fun((map()) -> iodata()), [atom()], none | map(), boolean()) -> #'$macro'{}.
macro(Name, Params, Body, Special, Around, Auto) -> #'$macro'{name = Name, params = Params, body = Body, special = Special, around = Around, auto = Auto}.

-spec call_macro(#'$macro'{}, [jval()], map()) -> iodata().
call_macro(#'$macro'{name = Name, params = Params, body = Body, special = Special, around = Around, auto = Auto} = Macro, As, Names) ->
    %% A macro sees the names of the scope where it is, and itself.
    Scope = case Around of
        none -> #{};
        _ when Name === caller -> Around;
        _ -> Around#{Name => Macro}
    end,
    {Given, More} = bind(Params, As, Names, Scope, Name),
    Known = [P || {P, _} <- Params],
    Extra = maps:without(Known, Names),
    TakesNames = kwargs in Special,
    More !== [] andalso varargs not in Special andalso
        fail('TypeError', ["macro '", atom_to_list(Name), "' takes not more than ", integer_to_list(length(Params)), " argument(s)"]),
    case maps:keys(maps:remove(caller, Extra)) of
        [First | _] when not TakesNames -> fail('TypeError', ["macro '", atom_to_list(Name), "' takes no keyword argument '", str(First), "'"]);
        _ -> ok
    end,
    Extra.has_key(caller) andalso caller not in Special andalso not TakesNames andalso
        fail('TypeError', ["macro '", atom_to_list(Name), "' takes no keyword argument 'caller'"]),
    All = Given#{varargs => list_to_tuple(More), kwargs => caller in Special ? maps:remove(caller, Extra) : Extra, caller => maps:get(caller, Extra, undefined("No caller defined"))},
    markup(deeper(fun() -> Body(maps:merge(Given, maps:with(Special, All))) end), Auto).

%% The parameters, in order: a default may use the ones before it.
-spec bind([{atom(), none | fun()}], [jval()], map(), map(), #'$macro'{}) -> {map(), [jval()]}.
bind([{P, Default} | Params], As, Names, Scope, Macro) ->
    {V, As1} = case {As, Names} of
        {[_ | _], #{P := _}} -> fail('TypeError', ["macro '", atom_to_list(Macro), "' got multiple values for argument '", atom_to_list(P), "'"]);
        {[A | Rest], _} -> {A, Rest};
        {[], #{P := A}} -> {A, []};
        {[], _} when Default === none -> {undefined(["parameter '", atom_to_list(P), "' was not provided"]), []};
        {[], _} -> {Default(Scope), []}
    end,
    bind(Params, As1, Names, Scope#{P => V}, Macro);
bind([], More, _, Scope, _) -> {Scope, More}.

%% ================================================================================================
%% Values
%% ================================================================================================

%% A value of the program, as the template sees it.
-spec value(jval()) -> jval().
value(V) when is_atom(V) ->
    case V of
        true -> true;
        false -> false;
        null -> null;
        none -> null;
        undefined -> undefined("the value is undefined");
        _ -> atom_to_binary(V)
    end;
value(V) -> V.

-spec undefined(unicode:chardata()) -> {'$undefined', binary()}.
undefined(Why) -> {'$undefined', unicode:characters_to_binary(Why)}.

-spec is_undefined(jval()) -> boolean().
is_undefined({'$undefined', _}) -> true;
is_undefined(V) -> V === undefined.

%% What does not exist may be written, tested and compared. The rest is an error.
-spec no_value(jval()) -> no_return().
no_value({'$undefined', Why}) -> fail('UndefinedError', Why);
no_value(_) -> fail('UndefinedError', "the value is undefined").

-spec type(jval()) -> atom().
type(V) when is_binary(V) -> string;
type(V) when is_integer(V) -> number;
type(V) when is_float(V) -> number;
type(V) when is_boolean(V) -> boolean;
type(V) when is_list(V) -> list;
type(V) when is_map(V) -> dict;
type(null) -> none;
type(none) -> none;
type(undefined) -> undefined;
type(V) when is_atom(V) -> string;
type({safe, _}) -> string;
type({function, _}) -> function;
type({'$undefined', _}) -> undefined;
type(V) when is_tuple(V), tuple_size(V) > 1, element(1, V) in ['$loop', '$macro', '$module', '$self', '$super', '$namespace', '$cycler', '$joiner'] -> object;
type(V) when is_tuple(V) -> tuple;
type(V) when is_function(V) -> function;
type(_) -> other.

%% The name of the type in the errors, as in Python
-spec python(jval()) -> binary().
python(V) when is_integer(V) -> "int";
python(V) when is_float(V) -> "float";
python({safe, _}) -> "Markup";
python(V) ->
    case type(V) of string -> "str"; boolean -> "bool"; none -> "NoneType"; undefined -> "Undefined"; T -> atom_to_list(T) end.

-spec is_string(jval()) -> boolean().
is_string(V) -> type(V) === string.

-spec is_true(jval()) -> boolean().
is_true(V) when is_boolean(V) -> V;
is_true(V) when V === null; V === none; V === undefined; V === <<>>; V === []; V === {}; V == 0 -> false;
is_true({'$undefined', _}) -> false;
is_true({safe, T}) -> iolist_size(flat(T)) > 0;
is_true({'$module', _, _}) -> true;
is_true(V) when is_map(V) -> map_size(V) > 0;
is_true(_) -> true.

%% The text of a value, as str() of Python
-type jval() :: atom() | number() | bitstring() | boolean() | null | undefined | fun() | [jval()] | tuple() | #{jval() => jval()}.
-spec str(jval()) -> binary().
str(V) when is_binary(V) -> V;
str(V) when is_integer(V) -> integer_to_binary(V);
str({safe, T}) -> flat(T);
str({'$undefined', _}) -> <<>>;
str(undefined) -> <<>>;
str(#'$loop'{index0 = N, size = Size}) -> ~f"<LoopContext {{N + 1}}/{{Size}}>";
str({'$namespace', Key}) -> <<"<Namespace ", (repr(get(Key)))/binary, ">">>;
str({'$module', _, Out}) -> flat(Out);
str({'$joiner', _, _} = J) -> str(call(J, [], #{}));
str(V) -> is_string(V) ? value(V) : repr(V).

-spec flat(iodata()) -> binary().
flat(T) when is_binary(T) -> T;
flat(T) ->
    case unicode:characters_to_binary(T) of
        B when is_binary(B) -> B;
        _ -> iolist_to_binary(T)
    end.

%% As repr() of Python: what is inside of a list or of a dict
-spec repr(jval()) -> binary().
repr(true) -> "True";
repr(false) -> "False";
repr(V) when V === null; V === none -> "None";
repr(V) when is_integer(V) -> integer_to_binary(V);
repr(V) when is_float(V) -> decimal(V);
repr({safe, T}) -> <<"Markup(", (quoted(flat(T)))/binary, ")">>;
repr(V) ->
    case type(V) of
        string -> quoted(value(V));
        undefined -> "Undefined";
        list -> iolist_to_binary(["[", lists:join(", ", [repr(E) || E <- proper(V)]), "]"]);
        tuple when tuple_size(V) === 1 -> iolist_to_binary(["(", repr(element(1, V)), ",)"]);
        tuple -> iolist_to_binary(["(", lists:join(", ", [repr(E) || E <- tuple_to_list(V)]), ")"]);
        dict -> iolist_to_binary(["{", lists:join(", ", [[repr(K), ": ", repr(E)] || {K, E} <- pairs(V)]), "}"]);
        _ -> unicode:characters_to_binary(io_lib:format("~0tp", [V]))
    end.

-spec quoted(binary()) -> binary().
quoted(T) ->
    Q = binary:match(T, "'") !== nomatch andalso binary:match(T, "\"") === nomatch ? $" : $',
    unicode:characters_to_binary([Q, [if
        C === Q; C === $\\ -> [$\\, C];
        C === $\n -> "\\n";
        C === $\r -> "\\r";
        C === $\t -> "\\t";
        C < 32; C === 127 -> io_lib:format("\\x~2.16.0b", [C]);
        C in 16#80..16#a0; C === 16#ad -> io_lib:format("\\x~2.16.0b", [C]);
        true -> C
    end || <<C/utf8>> <= T], Q]).

%% The shortest text that gives the same number. Python has an exponent before 0.0001 and from 1e16 on.
-spec decimal(float()) -> binary().
decimal(F) when F < 0; F === -0.0 -> <<"-", (decimal(-F))/binary>>;
decimal(F) when F == 0 -> "0.0";
decimal(F) ->
    {Digits, Point} = digits(float_to_binary(F, [short])),
    N = byte_size(Digits),
    if
        Point < -3; Point > 16 ->
            <<D, More/binary>> = Digits,
            E = Point - 1,
            iolist_to_binary([D, More === <<>> ? "" : [".", More], E < 0 ? "e-" : "e+", string:pad(integer_to_list(abs(E)), 2, leading, $0)]);
        Point =< 0 -> iolist_to_binary(["0.", lists:duplicate(-Point, $0), Digits]);
        Point >= N -> iolist_to_binary([Digits, lists:duplicate(Point - N, $0), ".0"]);
        true -> <<A:Point/binary, B/binary>> = Digits, <<A/binary, ".", B/binary>>
    end.

%% 0.00123 is 123, with the point 2 places before it
-spec digits(charlist()) -> charlist().
digits(Text) ->
    [Mantissa | E] = binary:split(Text, "e"),
    [Whole, Part] = binary:split(Mantissa, "."),
    All = <<Whole/binary, Part/binary>>,
    Left = string:trim(All, leading, ~s"0"),
    Point = byte_size(Whole) - (byte_size(All) - byte_size(Left)) + (case E of [X] -> binary_to_integer(X); [] -> 0 end),
    {string:trim(Left, trailing, ~s"0"), Point}.

%% ------------------------------------------------------------------------------------------------
%% What goes to the page

-spec out(jval(), boolean()) -> iodata().
out(V, Auto) when is_binary(V) -> Auto ? escape(V) : V;
out(V, _) when is_integer(V) -> integer_to_binary(V);
out({safe, T}, _) -> T;
out({'$module', _, T}, _) -> T;
out(V, Auto) -> Auto ? escape(str(V)) : str(V).

%% What a macro or a {% set %}...{% endset %} wrote. With autoescape it was escaped already.
-spec markup(iodata(), boolean()) -> {safe, iodata()} | binary().
markup(Out, true) -> {safe, Out};
markup(Out, false) -> flat(Out).

-spec escape(binary()) -> binary().
escape(T) -> escape(T, 0, 0, T, []).

%% Size bytes from At are as they were. What has nothing to change is not copied.
-spec escape(binary(), non_neg_integer(), non_neg_integer(), binary(), iodata()) -> binary().
escape(<<C, R/binary>>, At, Size, T, Done) ->
    New = case C of $& -> "&amp;"; $< -> "&lt;"; $> -> "&gt;"; $" -> "&#34;"; $' -> "&#39;"; _ -> none end,
    New === none ? escape(R, At, Size + 1, T, Done) : escape(R, At + Size + 1, 0, T, [Done, binary:part(T, At, Size), New]);
escape(<<>>, _, _, T, []) -> T;
escape(<<>>, At, Size, T, Done) -> iolist_to_binary([Done, binary:part(T, At, Size)]).

%% a ~ b: with something that is safe, the rest is escaped, and all of it is safe.
-spec join([jval()], boolean()) -> binary() | {safe, iodata()}.
join(Vs, Auto) ->
    case Auto andalso lists:any(fun({safe, _}) -> true; (_) -> false end, Vs) of
        true -> {safe, [out(V, true) || V <- Vs]};
        false -> iolist_to_binary([str(V) || V <- Vs])
    end.

%% ------------------------------------------------------------------------------------------------
%% Parts of a value

%% What a {% for %} goes through
-spec items(jval()) -> [jval()].
items(V) when is_list(V) -> [value(E) || E <- proper(V)];
items(V) when is_map(V) -> [K || {K, _} <- pairs(V)];
items(V) ->
    case type(V) of
        tuple -> [value(E) || E <- tuple_to_list(V)];
        string -> [<<C/utf8>> || <<C/utf8>> <= str(V)];
        undefined -> [];
        _ -> fail('TypeError', ["'", python(V), "' object is not iterable"])
    end.

-spec proper(jval()) -> [jval()].
proper(L) -> try length(L) of _ -> L catch error:badarg -> fail('TypeError', "the list has a tail that is not a list") end.

%% The keys are texts, also those that are atoms, and come in order: a map does not know the one in which it was made.
-spec pairs(map()) -> [{Key :: jval(), Value :: jval()}].
pairs(Map) -> lists:keysort(1, [{key(K), value(V)} || K := V <- Map]).

-spec key(jval()) -> jval().
key({safe, T}) -> flat(T);
key(K) -> value(K).

-spec dict([{jval(), jval()}]) -> #{jval() => jval()}.
dict(Pairs) -> #{key(K) => V || {K, V} <- Pairs}.

%% f(**names)
-spec more_names(map(), jval()) -> map().
more_names(Names, V) ->
    is_map(V) orelse fail('TypeError', "argument after ** must be a mapping"),
    More = #{name_atom(K) => X || {K, X} <- pairs(V)},
    case [N || N <- maps:keys(More), is_map_key(N, Names)] of
        [] -> maps:merge(Names, More);
        [N | _] -> fail('TypeError', ["got multiple values for keyword argument '", str(N), "'"])
    end.

%% A name that no template has can not be the one of a parameter: it stays a binary.
-spec name_atom(binary()) -> atom() | binary().
name_atom(K) -> try binary_to_existing_atom(K) catch error:badarg -> K end.

%% a.name
-spec attr(jval(), atom()) -> jval().
attr(V, Name) when is_map(V) ->
    case find(Name, V) of
        {ok, X} -> value(X);
        error -> no_attribute(V, atom_to_list(Name))
    end;
attr(#'$loop'{} = L, Name) -> loop(L, Name);
attr({'$undefined', _} = V, _) -> no_value(V);
attr({'$module', _, _} = V, Name) -> member(V, Name);
attr({'$namespace', Key}, Name) -> attr(get(Key), Name);
attr({'$cycler', Items, Key}, current) -> element(get(Key) + 1, Items);
attr({'$self', T, Auto}, Name) -> super(T, Name, 0, #{}, Auto);
attr({'$super', T, Block, Level, L, Auto}, super) -> super(T, Block, Level, L, Auto);
attr(#'$macro'{name = N, params = Ps, special = Special}, Name) ->
    case Name of
        name -> atom_to_binary(N);
        arguments -> list_to_tuple([atom_to_binary(P) || {P, _} <- Ps]);
        catch_varargs -> varargs in Special;
        catch_kwargs -> kwargs in Special;
        caller -> caller in Special;
        _ -> undefined("a macro has no such attribute")
    end;
%% What groupby gives
attr({Grouper, _}, grouper) when Grouper !== safe -> Grouper;
attr({Grouper, List}, list) when Grouper !== safe -> List;
attr(undefined, _) -> no_value(undefined);
attr(V, Name) -> no_attribute(V, atom_to_list(Name)).

-spec no_attribute(jval(), atom() | binary()) -> {'$undefined', binary()}.
no_attribute(V, Name) -> undefined(["'", python(V), " object' has no attribute '", Name, "'"]).

%% a[I]
-spec item(jval(), jval()) -> jval().
item(V, {safe, T}) -> item(V, flat(T));
item(V, I) when is_map(V), is_binary(I) ->
    Atom = name_atom(I),
    case V of
        #{Atom := X} -> value(X);
        #{I := X} -> value(X);
        _ -> no_attribute(V, I)
    end;
item(V, I) when is_boolean(I), not is_map(V) -> item(V, I ? 1 : 0);
item(V, I) when is_map(V) -> case V of #{I := X} -> value(X); _ -> no_attribute(V, repr(I)) end;
item(V, I) when is_integer(I) ->
    Parts = case type(V) of
        list -> V;
        tuple -> tuple_to_list(V);
        string -> items(V);
        undefined -> no_value(V);
        _ -> []
    end,
    Size = length(Parts),
    At = I < 0 ? Size + I : I,
    At >= 0 andalso At < Size ? value(lists:nth(At + 1, Parts)) : no_attribute(V, integer_to_list(I));
item(V, I) when is_binary(I) ->
    is_undefined(V) andalso no_value(V),
    case name_atom(I) of
        A when is_atom(A) -> attr(V, A);
        _ -> no_attribute(V, I)
    end;
item(V, I) -> is_undefined(V) ? no_value(V) : no_attribute(V, repr(I)).

%% a[From:To:Step]
-spec slice(jval(), jval(), jval(), jval()) -> jval().
slice(V, From0, To0, Step0) ->
    Type = type(V),
    Type === undefined andalso no_value(V),
    Type in [list, tuple, string] orelse fail('TypeError', ["'", python(V), "' object is not subscriptable"]),
    [From, To, Step] = [case X of null -> null; _ when is_integer(X) -> X; _ -> fail('TypeError', "slice indices must be integers or None") end || X <- [From0, To0, Step0]],
    Step === 0 andalso fail('ValueError', "slice step cannot be zero"),
    By = Step === null ? 1 : Step,
    Parts = list_to_tuple(case Type of list -> V; tuple -> tuple_to_list(V); string -> items(V) end),
    Size = tuple_size(Parts),
    {Low, High} = By > 0 ? {0, Size} : {-1, Size - 1},
    Place = ((X, Default) -> X === null ? Default : (X < 0 ? X + Size : X).clamp(Low, High)),
    {A, B} = By > 0 ? {Place(From, Low), Place(To, High)} : {Place(From, High), Place(To, Low)},
    Chosen = [element(N + 1, Parts) || N <- By > 0 ? lists:seq(A, B - 1, By) : lists:seq(A, B + 1, By)],
    case {Type, V} of
        {list, _} -> Chosen;
        {tuple, _} -> list_to_tuple(Chosen);
        {string, {safe, _}} -> {safe, iolist_to_binary(Chosen)};
        {string, _} -> iolist_to_binary(Chosen)
    end.

%% ------------------------------------------------------------------------------------------------
%% Calls

-spec call(jval(), [jval()], map()) -> jval().
call(#'$macro'{} = M, As, Names) -> call_macro(M, As, Names);
call({function, F}, As, Names) when is_function(F, 2) -> value(F(As, Names));
call(F, As, Names) when is_function(F, length(As)), map_size(Names) === 0 -> value(apply(F, As));
call(F, _, _) when is_function(F) -> fail('TypeError', "the function does not take these arguments");
call(#'$loop'{recur = none}, _, _) -> fail('TypeError', "The loop must have the 'recursive' marker to be called recursively.");
call(#'$loop'{recur = Recur, depth0 = D, auto = Auto}, [Items], _) -> markup(Recur(Items, D + 1), Auto);
call({'$super', T, Name, Level, Locals, Auto}, [], _) ->
    #page{blocks = #{Name := All}} = get(T),
    markup(deeper(fun() -> (lists:nth(Level, All))(T, Locals, Level) end), Auto);
call({'$joiner', Separator, Key}, [], _) -> put(Key, more) === first ? <<>> : Separator;
call(V, _, _) -> is_undefined(V) ? no_value(V) : fail('TypeError', ["'", python(V), "' object is not callable"]).

%% V.name(...)
-spec call(jval(), atom(), [jval()], map()) -> jval().
call(#'$loop'{index0 = N}, cycle, As, _) ->
    As === [] andalso fail('TypeError', "no items for cycling given"),
    lists:nth(N rem length(As) + 1, As);
call(#'$loop'{key = Key}, changed, As, _) -> put(Key, {last, As}) !== {last, As};
call({'$cycler', Items, Key}, next, [], _) ->
    N = get(Key),
    put(Key, (N + 1) rem tuple_size(Items)),
    element(N + 1, Items);
call({'$cycler', _, Key}, reset, [], _) -> put(Key, 0), null;
call(V, Name, As, Names) ->
    case kylix_jinja_filters:method(V, Name, As, Names) of
        {ok, Result} -> Result;
        none ->
            F = attr(V, Name),
            is_undefined(F) ? no_value(F) : call(F, As, Names)
    end.

%% ------------------------------------------------------------------------------------------------
%% Operators

%% There is no infinity in Erlang.
-spec finite(fun(() -> number())) -> number().
finite(F) -> try F() catch error:badarith -> fail('OverflowError', "the number is too large") end.

-spec op(atom(), jval(), jval()) -> jval().
op(Op, true, B) -> op(Op, 1, B);
op(Op, false, B) -> op(Op, 0, B);
op(Op, A, true) -> op(Op, A, 1);
op(Op, A, false) -> op(Op, A, 0);
op('+', A, B) when is_number(A), is_number(B) -> A + B;
op('-', A, B) when is_number(A), is_number(B) -> A - B;
op('*', A, B) when is_number(A), is_number(B) -> finite(fun() -> A * B end);
op(Op, A, B) when is_number(A), is_number(B), B == 0, Op in ['/', '//', '%'] -> fail('ZeroDivisionError', "division by zero");
op('/', A, B) when is_number(A), is_number(B) -> finite(fun() -> A / B end);
op('//', A, B) when is_integer(A), is_integer(B) -> floor_div(A, B);
op('//', A, B) when is_number(A), is_number(B) -> math:floor(A / B);
op('%', A, B) when is_integer(A), is_integer(B) -> A - B * floor_div(A, B);
op('%', A, B) when is_number(A), is_number(B) -> R = math:fmod(A, B), abs(R) > 0 andalso (R < 0) !== (B < 0) ? R + B : R;
op('**', A, B) when is_integer(A), is_integer(B), B >= 0 -> power(A, B);
op('**', A, B) when is_number(A), is_number(B) ->
    A == 0 andalso fail('ZeroDivisionError', "0.0 cannot be raised to a negative power"),
    finite(fun() -> math:pow(A, B) end);
op(Op, A, B) ->
    is_undefined(A) andalso no_value(A),
    case {Op, type(A), type(B)} of
        {'%', string, _} -> kylix_jinja_filters:format(A, B);
        {_, _, undefined} -> no_value(B);
        {'+', string, string} -> add_text(A, B);
        {'+', list, list} -> A ++ B;
        {'+', tuple, tuple} -> list_to_tuple(tuple_to_list(A) ++ tuple_to_list(B));
        {'*', string, number} when is_integer(B) -> times(A, B);
        {'*', number, string} when is_integer(A) -> times(B, A);
        {'*', list, number} when is_integer(B) -> lists:append(lists:duplicate(max(0, B), A));
        {'*', number, list} when is_integer(A) -> lists:append(lists:duplicate(max(0, A), B));
        {'*', tuple, number} when is_integer(B) -> list_to_tuple(op('*', tuple_to_list(A), B));
        _ -> fail('TypeError', ["unsupported operand type(s) for ", atom_to_list(Op), ": '", python(A), "' and '", python(B), "'"])
    end.

-spec add_text(jval(), jval()) -> {safe, iodata()} | binary().
add_text({safe, A}, B) -> {safe, [A, out(B, true)]};
add_text(A, {safe, B}) -> {safe, [out(A, true), B]};
add_text(A, B) -> <<(str(A))/binary, (str(B))/binary>>.

-spec times(jval(), integer()) -> {safe, binary()} | binary().
times({safe, T}, N) -> {safe, times(flat(T), N)};
times(T, N) -> binary:copy(str(T), max(0, N)).

-spec floor_div(integer(), integer()) -> integer().
floor_div(A, B) when A rem B !== 0, (A < 0) !== (B < 0) -> A div B - 1;
floor_div(A, B) -> A div B.

-spec power(integer(), non_neg_integer()) -> integer().
power(_, 0) -> 1;
power(A, N) when N rem 2 === 0 -> power(A * A, N div 2);
power(A, N) -> A * power(A, N - 1).

-spec negative(jval()) -> number().
negative(V) when is_number(V) -> -V;
negative(V) when is_boolean(V) -> V ? -1 : 0;
negative(V) -> is_undefined(V) ? no_value(V) : fail('TypeError', ["bad operand type for unary -: '", python(V), "'"]).

-spec positive(jval()) -> number().
positive(V) when is_number(V) -> V;
positive(V) when is_boolean(V) -> V ? 1 : 0;
positive(V) -> is_undefined(V) ? no_value(V) : fail('TypeError', ["bad operand type for unary +: '", python(V), "'"]).

-spec compare(atom(), jval(), jval()) -> boolean().
compare('==', A, B) -> equal(A, B);
compare('!=', A, B) -> not equal(A, B);
compare('<', A, B) -> less(A, B);
compare('>', A, B) -> less(B, A);
compare('<=', A, B) -> less(A, B) orelse equal(A, B);
compare('>=', A, B) -> less(B, A) orelse equal(A, B);
compare('not in', A, B) -> not compare(in, A, B);
compare(in, A, B) ->
    case type(B) of
        string ->
            is_string(A) orelse fail('TypeError', ["'in <string>' requires string as left operand, not ", python(A)]),
            Part = str(A),
            Part === <<>> orelse binary:match(str(B), Part) !== nomatch;
        dict when is_binary(A) -> is_map_key(A, B) orelse is_map_key(name_atom(A), B);
        dict -> is_map_key(key(A), B);
        _ -> lists:any(fun(E) -> equal(A, E) end, items(B))
    end.

%% Numbers and booleans are compared as numbers, and texts as texts. Others are equal only to their kind.
-spec equal(jval(), jval()) -> boolean().
equal(A, B) when is_number(A), is_number(B) -> A == B;
equal(A, B) when is_binary(A), is_binary(B) -> A === B;
equal(A, B) ->
    case {type(A), type(B)} of
        {string, string} -> str(A) === str(B);
        {list, list} -> same(A, B);
        {tuple, tuple} -> same(tuple_to_list(A), tuple_to_list(B));
        {dict, dict} -> same(pairs(A), pairs(B));
        {undefined, undefined} -> true;
        {none, none} -> true;
        {Ta, Tb} when Ta in [boolean, number], Tb in [boolean, number] -> number(A) == number(B);
        _ -> A === B
    end.

-spec same([jval()], [jval()]) -> boolean().
same([A | As], [B | Bs]) -> equal(A, B) andalso same(As, Bs);
same(As, Bs) -> As === Bs.

-spec number(boolean() | number()) -> number().
number(true) -> 1;
number(false) -> 0;
number(N) -> N.

-spec less(jval(), jval()) -> boolean().
less(A, B) when is_number(A), is_number(B) -> A < B;
less(A, B) when is_binary(A), is_binary(B) -> A < B;
less(A, B) ->
    case {type(A), type(B)} of
        {string, string} -> str(A) < str(B);
        {list, list} -> less_parts(A, B);
        {tuple, tuple} -> less_parts(tuple_to_list(A), tuple_to_list(B));
        {undefined, _} -> no_value(A);
        {_, undefined} -> no_value(B);
        {Ta, Tb} when Ta in [boolean, number], Tb in [boolean, number] -> number(A) < number(B);
        _ -> fail('TypeError', ["'<' not supported between instances of '", python(A), "' and '", python(B), "'"])
    end.

-spec less_parts([jval()], [jval()]) -> boolean().
less_parts([A | As], [B | Bs]) -> equal(A, B) ? less_parts(As, Bs) : less(A, B);
less_parts([], Bs) -> Bs !== [];
less_parts(_, []) -> false.
