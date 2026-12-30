%% The filters, tests and functions of Jinja 3.1, and the methods of texts, lists and maps that templates use.
%% Each filter has its parameters in filters/1, and what it does in a clause of do/4.
%% What is not here, and what is different: docs/TEMPLATES.md.
-module(kylix_jinja_filters).
-export([filter/5, is_filter/1, test/4, is_test/1, global/3, is_global/1, method/4, format/2, all/0]).
-import(kylix_jinja_run, [fail/2, value/1, is_undefined/1, is_string/1, is_true/1, str/1, repr/1, escape/1, items/1, pairs/1, equal/2, less/2, type/1, undefined/1, item/2, op/3, compare/3]).

-type jval() :: atom() | number() | bitstring() | boolean() | null | undefined | fun() | [jval()] | tuple() | #{jval() => jval()}.
-type names() :: #{atom() | binary() => jval()}.

%% ================================================================================================
%% Filters
%% ================================================================================================

%% The parameters of each one, with their defaults. needed: there is no default. many: any arguments.
-spec filters() -> #{atom() => many | [{atom(), jval()}]}.
filters() -> #{
    abs => [], attr => [{name, needed}], batch => [{linecount, needed}, {fill_with, null}], capitalize => [], center => [{width, 80}], count => [],
    d => [{default_value, ""}, {boolean, false}], default => [{default_value, ""}, {boolean, false}],
    dictsort => [{case_sensitive, false}, {by, "key"}, {reverse, false}], e => [], escape => [], filesizeformat => [{binary, false}], first => [],
    float => [{default, 0.0}], forceescape => [], format => many, groupby => [{attribute, needed}, {default, null}, {case_sensitive, false}],
    indent => [{width, 4}, {first, false}, {blank, false}], int => [{default, 0}, {base, 10}], items => [], join => [{d, ""}, {attribute, null}],
    last => [], length => [], list => [], lower => [], map => many, max => [{case_sensitive, false}, {attribute, null}],
    min => [{case_sensitive, false}, {attribute, null}], pprint => [], random => [], reject => many, rejectattr => many,
    replace => [{old, needed}, {new, needed}, {count, null}], reverse => [], round => [{precision, 0}, {method, "common"}], safe => [],
    select => many, selectattr => many, slice => [{slices, needed}, {fill_with, null}],
    sort => [{reverse, false}, {case_sensitive, false}, {attribute, null}], string => [], striptags => [], sum => [{attribute, null}, {start, 0}],
    title => [], tojson => [{indent, null}], trim => [{chars, null}], truncate => [{length, 255}, {killwords, false}, {'end', "..."}, {leeway, null}],
    unique => [{case_sensitive, false}, {attribute, null}], upper => [], urlencode => [],
    urlize => [{trim_url_limit, null}, {nofollow, false}, {target, null}, {rel, null}, {extra_schemes, null}], wordcount => [],
    wordwrap => [{width, 79}, {break_long_words, true}, {wrapstring, null}, {break_on_hyphens, true}], xmlattr => [{autospace, true}]
}.

-spec tests() -> #{atom() => [atom()]}.
tests() -> #{
    boolean => [], callable => [], defined => [], divisibleby => [num], eq => [b], equalto => [b], '==' => [b], ne => [b], '!=' => [b], escaped => [], even => [],
    false => [], filter => [], float => [], ge => [b], '>=' => [b], gt => [b], greaterthan => [b], '>' => [b], in => [seq], integer => [], iterable => [],
    le => [b], '<=' => [b], lt => [b], lessthan => [b], '<' => [b], lower => [], mapping => [], none => [], number => [], odd => [], sameas => [other],
    sequence => [], string => [], test => [], true => [], undefined => [], upper => []
}.

-spec globals() -> [atom()].
globals() -> [range, dict, namespace, cycler, joiner, lipsum].

%% For the documentation and the tests
-spec all() -> #{filters := [atom()], tests := [atom()], globals := [atom()]}.
all() -> #{filters => maps:keys(filters()), tests => maps:keys(tests()), globals => globals()}.

-spec is_filter(binary()) -> boolean().
is_filter(Name) -> known(Name, filters()).
-spec is_test(binary()) -> boolean().
is_test(Name) -> known(Name, tests()).
-spec is_global(atom()) -> boolean().
is_global(Name) -> Name in globals().

-spec known(binary(), map()) -> boolean().
known(Name, Table) -> try is_map_key(binary_to_existing_atom(Name), Table) catch error:badarg -> false end.

-spec filter(atom(), jval(), [jval()], names(), Auto :: boolean()) -> jval().
filter(Name, V, As, Names, Auto) ->
    case filters() of
        #{Name := []} when As === [], map_size(Names) === 0 -> do(Name, V, [], Auto);
        #{Name := many} -> many(Name, V, As, Names, Auto);
        #{Name := Params} -> do(Name, V, bind(Name, Params, As, Names), Auto)
    end.

-spec bind(atom(), [{atom(), jval()}], [jval()], names()) -> [jval()].
bind(Name, Params, As, Names) ->
    length(As) > length(Params) andalso wrong(Name, "too many arguments"),
    {Places, Others} = lists:split(length(As), Params),
    [wrong(Name, ["multiple values for argument '", atom_to_list(P), "'"]) || {P, _} <- Places, is_map_key(P, Names)],
    [wrong(Name, ["an unexpected keyword argument '", str(N), "'"]) || N <- maps:keys(Names), not lists:keymember(N, 1, Params)],
    As ++ [case Names of
        #{P := V} -> V;
        _ when Default === needed -> wrong(Name, ["missing argument '", atom_to_list(P), "'"]);
        _ -> Default
    end || {P, Default} <- Others].

-spec wrong(atom(), iodata()) -> no_return().
wrong(Name, Why) -> fail('TypeError', [atom_to_list(Name), ": ", Why]).

%% A text that was safe is still safe.
-spec keep(jval(), fun((binary()) -> jval())) -> jval().
keep({safe, _} = V, F) -> {safe, F(str(V))};
keep(V, F) -> F(str(V)).

%% For the filters that are for texts only
-spec text(atom(), jval()) -> binary().
text(Name, V) ->
    is_undefined(V) andalso kylix_jinja_run:no_value(V),
    is_string(V) orelse fail('TypeError', [atom_to_list(Name), ": a text is expected, not ", type_name(V)]), V.
-spec type_name(jval()) -> charlist().
type_name(V) -> atom_to_list(type(V)).

-spec do(atom(), jval(), [jval()], boolean()) -> jval().
do(upper, V, [], _) -> keep(V, fun string:uppercase/1);
do(lower, V, [], _) -> keep(V, fun lower/1);
do(capitalize, V, [], _) -> keep(V, fun capital/1);
do(title, V, [], _) ->
    %% The parts of a safe text are not safe any more, and so it is not here either.
    iolist_to_binary([capital(Part) || Part <- re:split(str(V), "([-\\s({\\[<]+)", [unicode, ucp]), Part !== <<>>]);
do(trim, V, [Chars], _) -> keep(V, T -> strip(T, Chars, both));
do(center, V, [Width], _) -> keep(V, T -> center(T, Width, $\s));
do(string, V, [], _) -> case V of {safe, _} -> V; _ -> str(V) end;
do(safe, V, [], _) -> case V of {safe, _} -> V; _ -> {safe, str(V)} end;
do(e, V, [], Auto) -> do(escape, V, [], Auto);
do(escape, V, [], _) -> case V of {safe, _} -> V; _ -> {safe, escape(str(V))} end;
do(forceescape, V, [], _) -> {safe, escape(str(V))};
do(striptags, V, [], _) -> striptags(str(V));
do(wordcount, V, [], _) -> case re:run(str(V), "\\w+", [global, unicode, ucp, {capture, first, index}]) of {match, L} -> length(L); nomatch -> 0 end;
do(replace, S, [Old, New, Count], Auto) ->
    N = Count === null ? -1 : Count,
    case Auto andalso (is_safe(Old) orelse is_safe(New) orelse is_safe(S)) of
        true -> {safe, replace(html(S), str(Old), html(New), N)};
        false -> replace(str(S), str(Old), str(New), N)
    end;
do(indent, S, [Width, First, Blank], _) ->
    text(indent, S),
    keep(S, fun(T) ->
        Indent = is_integer(Width) ? binary:copy(" ", max(0, Width)) : str(Width),
        Lines = lines(<<T/binary, "\n">>),
        Out = case is_true(Blank) of
            true -> lists:join(["\n", Indent], Lines);
            false -> [hd(Lines) | [["\n", L === <<>> ? <<>> : [Indent, L]] || L <- tl(Lines)]]
        end,
        iolist_to_binary([is_true(First) ? Indent : <<>>, Out])
    end);
do(truncate, S, [Length, KillWords, End, Leeway0], _) ->
    text(truncate, S),
    Leeway = Leeway0 === null ? 5 : Leeway0,
    Room = Length - size_of(End),
    Room >= 0 orelse fail('AssertionError', "truncate: the length is less than the one of the end"),
    case size_of(S) =< Length + Leeway of
        true -> S;
        false ->
            Cut = first_chars(str(S), Room),
            Kept = is_true(KillWords) ? Cut : hd(string:split(Cut, " ", trailing)),
            op('+', is_safe(S) ? {safe, Kept} : Kept, End)
    end;
do(wordwrap, S, [Width, Long, Between0, Hyphens], _) ->
    text(wordwrap, S),
    Between = Between0 === null ? "\n" : str(Between0),
    iolist_to_binary(lists:join(Between, [lists:join(Between, wrap(L, Width, is_true(Long), is_true(Hyphens))) || L <- lines(str(S))]));
do(urlencode, V, [], _) ->
    case is_string(V) orelse type(V) in [number, boolean, none] of
        true -> quote(str(V), "/");
        false ->
            Pairs = is_map(V) ? pairs(V) : [list_to_tuple(items(P)) || P <- items(V)],
            iolist_to_binary(lists:join("&", [[query(str(K)), "=", query(str(X))] || {K, X} <- Pairs]))
    end;
do(xmlattr, V, [Space], Auto) ->
    is_map(V) orelse fail('TypeError', "xmlattr: a mapping is expected"),
    Pairs = [begin
        re:run(str(K), "[\\s/>=]") === nomatch orelse fail('ValueError', ["Invalid character in attribute name: ", repr(K)]),
        [html(K), "=\"", html(X), "\""]
    end || {K, X} <- pairs(V), X !== null, not is_undefined(X)],
    Out = iolist_to_binary([Pairs !== [] andalso is_true(Space) ? " " : "", lists:join(" ", Pairs)]),
    Auto ? {safe, Out} : Out;
do(urlize, V, [Limit, NoFollow, Target, Rel, Schemes], Auto) ->
    Out = urlize(html(V), Limit, is_true(NoFollow), Target, Rel === null ? <<>> : str(Rel), Schemes === null ? [] : [str(X) || X <- items(Schemes)]),
    Auto ? {safe, Out} : Out;
do(tojson, V, [Indent], _) ->
    Json = iolist_to_binary(json(V, Indent === null ? none : is_integer(Indent) ? binary:copy(" ", Indent) : str(Indent), <<"\n">>)),
    {safe, <<from <<C>> in Json select <<(case C of $< -> "\\u003c"; $> -> "\\u003e"; $& -> "\\u0026"; $' -> "\\u0027"; _ -> <<C>> end)/binary>>>>};
do(pprint, V, [], _) -> repr(V);

do(count, V, [], Auto) -> do(length, V, [], Auto);
do(length, V, [], _) -> size_of(V);
do(list, V, [], _) -> items(V);
do(items, V, [], _) ->
    case is_undefined(V) of
        true -> [];
        false -> is_map(V) ? pairs(V) : fail('TypeError', "Can only get item pairs from a mapping.")
    end;
do(first, V, [], _) -> case items(V) of [X | _] -> X; [] -> undefined("No first item, sequence was empty.") end;
do(last, V, [], _) -> case items(V) of [] -> undefined("No last item, sequence was empty."); L -> lists:last(L) end;
do(random, V, [], _) -> case items(V) of [] -> undefined("No random item, sequence was empty."); L -> lists:nth(rand:uniform(length(L)), L) end;
do(reverse, V, [], _) ->
    case is_string(V) of
        true -> keep(V, T -> unicode:characters_to_binary(lists:reverse(unicode:characters_to_list(T))));
        false -> lists:reverse(items(V))
    end;
do(join, V, [D, Attribute], Auto) ->
    Items = Attribute === null ? items(V) : [part(X, Attribute) || X <- items(V)],
    case Auto andalso (is_safe(D) orelse lists:any(fun is_safe/1, Items)) of
        true -> {safe, lists:join(html(D), [html(X) || X <- Items])};
        false -> iolist_to_binary(lists:join(str(D), [str(X) || X <- Items]))
    end;
do(batch, V, [N, Fill], _) ->
    N > 0 orelse fail('ValueError', "batch: the size is at least 1"),
    batch(items(V), N, Fill);
do(slice, V, [N, Fill], _) ->
    N > 0 orelse fail('ValueError', "slice: there is at least 1"),
    Items = items(V),
    slices(Items, 0, N, length(Items) div N, length(Items) rem N, Fill);
do(dictsort, V, [Case, By, Reverse], _) ->
    Place = case str(By) of "key" -> 1; "value" -> 2; _ -> fail('FilterArgumentError', "You can only sort by either \"key\" or \"value\"") end,
    sorted(pairs(V), P -> without_case(element(Place, P), Case), Reverse);
do(sort, V, [Reverse, Case, Attribute], _) ->
    Of = case Attribute of
        null -> [];
        _ when is_binary(Attribute) -> string:split(Attribute, ",", all);
        _ -> [Attribute]
    end,
    sorted(items(V), Of === [] ? (X -> without_case(X, Case)) : (X -> [without_case(part(X, A), Case) || A <- Of]), Reverse);
do(groupby, V, [Attribute, Default, Case], _) ->
    Of = (X -> with_default(part(X, Attribute), Default)),
    groups([{without_case(Of(X), Case), X} || X <- sorted(items(V), X -> without_case(Of(X), Case), false)], Of, is_true(Case));
do(unique, V, [Case, Attribute], _) -> unique(items(V), X -> without_case(part(X, Attribute), Case), []);
do(min, V, [Case, Attribute], _) -> best(items(V), X -> without_case(part(X, Attribute), Case), fun(A, B) -> less(A, B) end);
do(max, V, [Case, Attribute], _) -> best(items(V), X -> without_case(part(X, Attribute), Case), fun(A, B) -> less(B, A) end);
do(sum, V, [Attribute, Start], _) ->
    is_string(Start) andalso fail('TypeError', "sum() can't sum strings [use ''.join(seq) instead]"),
    lists:foldl(fun(X, Sum) -> op('+', Sum, part(X, Attribute)) end, Start, items(V));

do(attr, V, [Name], _) -> is_undefined(V) ? undefined("the value is undefined") : is_map(V) ? undefined(["'dict object' has no attribute '", str(Name), "'"]) : item(V, str(Name));
do(d, V, As, Auto) -> do(default, V, As, Auto);
do(default, V, [Default, Boolean], _) -> is_undefined(V) orelse (is_true(Boolean) andalso not is_true(V)) ? Default : V;
do(abs, V, [], _) -> abs(number(abs, V));
do(int, V, [Default, Base], _) -> int(V, Default, Base);
do(float, V, [Default], _) -> to_float(V, Default);
do(round, V, [Precision, Method], _) -> rounded(number(round, V), Precision, str(Method));
do(filesizeformat, V, [Binary], _) -> file_size(to_float(V, fail), is_true(Binary)).

%% The filters that take the name of another one, of a test or of an attribute
-spec many(atom(), jval(), [jval()], names(), boolean()) -> jval().
many(format, V, As, Names, _) ->
    As !== [] andalso map_size(Names) > 0 andalso fail('FilterArgumentError', "can't handle positional and keyword arguments at the same time"),
    format(V, map_size(Names) > 0 ? Names : list_to_tuple(As));
many(map, V, [], #{attribute := Attribute} = Names, _) ->
    [wrong(map, ["an unexpected keyword argument '", str(N), "'"]) || N <- maps:keys(Names), N not in [attribute, default]],
    [with_default(part(X, Attribute), maps:get(default, Names, null)) || X <- items(V)];
many(map, _, [], _, _) -> fail('FilterArgumentError', "map requires a filter argument");
many(map, V, [Name | As], Names, Auto) ->
    is_filter(str(Name)) orelse fail('TemplateRuntimeError', ["No filter named ", repr(Name), "."]),
    [filter(binary_to_existing_atom(str(Name)), X, As, Names, Auto) || X <- items(V)];
many(select, V, As, Names, _) -> [X || X <- items(V), passes(X, As, Names)];
many(reject, V, As, Names, _) -> [X || X <- items(V), not passes(X, As, Names)];
many(_, _, [], _, _) -> fail('FilterArgumentError', "Missing parameter for attribute name");
many(selectattr, V, [Attribute | As], Names, _) -> [X || X <- items(V), passes(part(X, Attribute), As, Names)];
many(rejectattr, V, [Attribute | As], Names, _) -> [X || X <- items(V), not passes(part(X, Attribute), As, Names)].

-spec passes(jval(), [jval()], names()) -> boolean().
passes(X, [], _) -> is_true(X);
passes(X, [Test | As], Names) ->
    is_test(str(Test)) orelse fail('TemplateRuntimeError', ["No test named ", repr(Test), "."]),
    test(binary_to_existing_atom(str(Test)), X, As, Names).

%% ------------------------------------------------------------------------------------------------
%% What the filters use

-spec is_safe(jval()) -> boolean().
is_safe({safe, _}) -> true;
is_safe(_) -> false.

-spec html(jval()) -> iodata().
html({safe, _} = V) -> str(V);
html(V) -> escape(str(V)).

-spec lower(binary()) -> binary().
lower(T) -> string:lowercase(T).

%% The first letter is a capital one, and the others are not.
-spec capital(binary()) -> binary().
capital(<<>>) -> <<>>;
capital(T) -> <<C/utf8, R/binary>> = T, iolist_to_binary([string:titlecase(<<C/utf8>>), lower(R)]).

-spec strip(binary(), jval(), both | leading | trailing) -> binary().
strip(T, null, Side) -> string:trim(T, Side, [$\s, $\t, $\n, $\r, $\f, $\v, 16#1c, 16#1d, 16#1e, 16#1f, 16#85, 16#a0, 16#1680, 16#2028, 16#2029, 16#202f, 16#205f, 16#3000 | lists:seq(16#2000, 16#200a)]);
strip(T, Chars, Side) -> string:trim(T, Side, unicode:characters_to_list(str(Chars))).

-spec size_of(jval()) -> non_neg_integer().
size_of(V) ->
    case type(V) of
        string -> length(unicode:characters_to_list(str(V)));
        list -> length(V);
        dict -> map_size(V);
        tuple -> tuple_size(V);
        undefined -> 0;
        _ -> fail('TypeError', ["object of type '", type_name(V), "' has no len()"])
    end.

-spec first_chars(binary(), integer()) -> binary().
first_chars(T, N) -> unicode:characters_to_binary(lists:sublist(unicode:characters_to_list(T), max(0, N))).

-spec pad(binary(), integer(), left | right, char()) -> binary().
pad(T, Width, Side, Char) ->
    N = max(0, Width - size_of(T)),
    Fill = (K -> unicode:characters_to_binary(lists:duplicate(K, Char))),
    case Side of
        left -> <<T/binary, (Fill(N))/binary>>;
        right -> <<(Fill(N))/binary, T/binary>>
    end.

%% When it does not divide, Python puts the odd one by this rule.
-spec center(binary(), integer(), char()) -> binary().
center(T, Width, Char) ->
    N = max(0, Width - size_of(T)),
    Left = N div 2 + (N band Width band 1),
    pad(pad(T, size_of(T) + Left, right, Char), Width, left, Char).

-spec replace(binary(), binary(), iodata(), integer()) -> binary().
replace(T, _, _, 0) -> T;
replace(T, <<>>, New, N) ->
    Cs = [<<C/utf8>> || <<C/utf8>> <= T],
    iolist_to_binary(before_each(Cs, New, N));
replace(T, Old, New, N) when N < 0 -> iolist_to_binary(string:replace(T, Old, New, all));
replace(T, Old, New, N) ->
    case binary:split(T, Old) of
        [One] -> One;
        [A, B] -> iolist_to_binary([A, New, replace(B, Old, New, N - 1)])
    end.

-spec before_each([char()], iodata(), integer()) -> iodata().
before_each(Cs, _, 0) -> Cs;
before_each([C | Cs], New, N) -> [New, C | before_each(Cs, New, N - 1)];
before_each([], New, _) -> [New].

%% The lines of a text, without what ends them
-spec lines(binary()) -> [binary()].
lines(<<>>) -> [];
lines(T) ->
    All = re:split(T, "\r\n|[\n\r\\x0b\\x0c\\x1c-\\x1e\\x{85}\\x{2028}\\x{2029}]", [unicode]),
    lists:last(All) === <<>> ? lists:droplast(All) : All.

%% With its comments and tags out, and one space between words
-spec striptags(binary()) -> binary().
striptags(T) ->
    Text = re:replace(re:replace(T, "<!--.*?-->", "", [global, dotall, unicode, {return, binary}]), "<.*?>", "", [global, dotall, unicode, {return, binary}]),
    unescape(iolist_to_binary(lists:join(" ", [W || W <- re:split(Text, "\\s+", [unicode, ucp]), W !== <<>>]))).

%% The characters of &amp; and of the others that are common
-spec unescape(binary()) -> binary().
unescape(T) ->
    case re:run(T, "&(#[0-9]+|#[xX][0-9a-fA-F]+|[a-zA-Z]+);", [{capture, all, binary}]) of
        nomatch -> T;
        {match, [Whole, Name]} ->
            [Before, After] = binary:split(T, Whole),
            One = case Name of
                <<"#", X, Hex/binary>> when X in [$x, $X] -> <<(binary_to_integer(Hex, 16))/utf8>>;
                <<"#", N/binary>> -> <<(binary_to_integer(N))/utf8>>;
                _ -> maps:get(Name, #{"amp" => "&", "lt" => "<", "gt" => ">", "quot" => "\"", "apos" => "'", "nbsp" => "\x{a0}", "copy" => "\x{a9}"}, Whole)
            end,
            <<Before/binary, One/binary, (unescape(After))/binary>>
    end.

%% As the module textwrap of Python: words, and the parts of a word with hyphens, in lines of Width.
-spec wrap(binary(), pos_integer(), boolean(), boolean()) -> [binary()].
wrap(Line, Width, Long, Hyphens) ->
    Width > 0 orelse fail('ValueError', "invalid width (must be > 0)"),
    Pattern = Hyphens ? "(\\s+|[^\\s\\w]*\\w+[^0-9\\W]-(?=\\w+[^0-9\\W]))" : "(\\s+)",
    wrap_line([P || P <- re:split(Line, Pattern, [unicode, ucp]), P !== <<>>], [], 0, Width, Long, first).

%% The parts of the line that is being made are in the opposite order.
-spec wrap_line([binary()], [binary()], non_neg_integer(), pos_integer(), boolean(), first | more) -> [binary()].
wrap_line([], Made, _, _, _, _) -> wrapped(Made);
wrap_line([P | Rest], [], 0, Width, Long, Place) when Place !== first ->
    string:trim(P) === <<>> ? wrap_line(Rest, [], 0, Width, Long, Place) : wrap_line([P | Rest], [], 0, Width, Long, first);
wrap_line([P | Rest], Made, Used, Width, Long, _) ->
    Size = size_of(P),
    if
        Used + Size =< Width -> wrap_line(Rest, [P | Made], Used + Size, Width, Long, first);
        Size > Width, Long ->
            Fits = max(Width - Used, Made === [] ? 1 : 0),
            Head = first_chars(P, Fits),
            Tail = binary:part(P, byte_size(Head), byte_size(P) - byte_size(Head)),
            wrapped([Head | Made]) ++ wrap_line([Tail | Rest], [], 0, Width, Long, next);
        Made === [] -> wrapped([P]) ++ wrap_line(Rest, [], 0, Width, Long, next);
        true -> wrapped(Made) ++ wrap_line([P | Rest], [], 0, Width, Long, next)
    end.

-spec wrapped([binary()]) -> [binary()].
wrapped(Made) ->
    Kept = case Made of [P | More] -> string:trim(P) === <<>> ? More : Made; [] -> [] end,
    Kept === [] ? [] : [iolist_to_binary(lists:reverse(Kept))].

-spec quote(binary(), binary()) -> binary().
quote(T, Safe) -> uri_string:quote(T, unicode:characters_to_list(Safe)).
-spec query(binary()) -> binary().
query(T) -> binary:replace(quote(T, ""), "%20", "+", [global]).

%% a.b.0 of an item; null is the item
-spec part(jval(), jval()) -> jval().
part(X, null) -> X;
part(X, Attribute) when is_integer(Attribute) -> item(X, Attribute);
part(X, Attribute) ->
    lists:foldl(fun(P, V) -> item(V, try binary_to_integer(P) catch error:badarg -> P end) end, X, string:split(str(Attribute), ".", all)).

-spec with_default(jval(), jval()) -> jval().
with_default(V, null) -> V;
with_default(V, Default) -> is_undefined(V) ? Default : V.

-spec without_case(jval(), jval()) -> jval().
without_case(V, Case) -> is_string(V) andalso not is_true(Case) ? lower(str(V)) : V.

%% Those that are equal stay in the order that they had, also when it is reversed.
-spec sorted([jval()], fun((jval()) -> jval()), boolean()) -> [jval()].
sorted(Items, Of, Reverse) ->
    Keyed = [{Of(X), X} || X <- Items],
    Sort = fun(L) -> lists:sort(fun({A, _}, {B, _}) -> not less(B, A) end, L) end,
    [X || {_, X} <- is_true(Reverse) ? lists:reverse(Sort(lists:reverse(Keyed))) : Sort(Keyed)].

-spec groups([{jval(), jval()}], fun((jval()) -> jval()), boolean()) -> [{jval(), [jval()]}].
groups([], _, _) -> [];
groups([{K, X} | Rest], Of, Case) ->
    {Same, Others} = lists:splitwith(fun({K1, _}) -> equal(K, K1) end, Rest),
    [{Case ? K : Of(X), [X | [Y || {_, Y} <- Same]]} | groups(Others, Of, Case)].

-spec unique([jval()], fun((jval()) -> jval()), [jval()]) -> [jval()].
unique([X | Rest], Of, Seen) ->
    K = Of(X),
    lists:any(fun(S) -> equal(S, K) end, Seen) ? unique(Rest, Of, Seen) : [X | unique(Rest, Of, [K | Seen])];
unique([], _, _) -> [].

-spec best([jval()], fun((jval()) -> jval()), fun((jval(), jval()) -> boolean())) -> jval().
best([], _, _) -> undefined("No aggregated item, sequence was empty.");
best([First | Rest], Of, Better) ->
    {_, Best} = lists:foldl(fun(X, {K, _} = Now) -> K1 = Of(X), Better(K1, K) ? {K1, X} : Now end, {Of(First), First}, Rest),
    Best.

-spec batch([jval()], pos_integer(), jval()) -> [[jval()]].
batch([], _, _) -> [];
batch(Items, N, Fill) ->
    {Some, Rest} = lists:split(min(N, length(Items)), Items),
    [Fill === null ? Some : Some ++ lists:duplicate(N - length(Some), Fill) | batch(Rest, N, Fill)].

-spec slices([jval()], non_neg_integer(), pos_integer(), non_neg_integer(), non_neg_integer(), jval()) -> [[jval()]].
slices(_, N, N, _, _, _) -> [];
slices(Items, I, N, Each, Extra, Fill) ->
    {Some, Rest} = lists:split(I < Extra ? Each + 1 : Each, Items),
    [Fill !== null andalso I >= Extra ? Some ++ [Fill] : Some | slices(Rest, I + 1, N, Each, Extra, Fill)].

-spec number(atom(), jval()) -> number().
number(Name, V) ->
    case type(V) of
        number -> V;
        boolean -> V ? 1 : 0;
        undefined -> op('+', V, 0);
        _ -> fail('TypeError', [atom_to_list(Name), ": a number is expected, not ", type_name(V)])
    end.

-spec int(jval(), jval(), integer()) -> jval().
int(V, _, _) when is_integer(V) -> V;
int(V, _, _) when is_float(V) -> trunc(V);
int(V, _, _) when is_boolean(V) -> V ? 1 : 0;
int(V, Default, Base) ->
    case is_string(V) of
        false -> is_undefined(V) ? op('+', V, 0) : Default;
        true ->
            case whole(strip(str(V), null, both), Base) of
                error -> case to_float(V, none) of none -> Default; F -> trunc(F) end;
                N -> N
            end
    end.

%% A text as int() of Python reads it: 0x1f in base 16, and 1_000
-spec whole(binary(), integer()) -> integer() | error.
whole(<<"-", R/binary>>, Base) -> case whole(R, Base) of error -> error; N -> -N end;
whole(<<"+", R/binary>>, Base) -> whole(R, Base);
whole(T, Base) ->
    Prefix = maps:get(Base, #{16 => "0x", 8 => "0o", 2 => "0b"}, "-"),
    Digits = case lower(T) of <<Prefix:2/binary, R/binary>> -> R; Other -> Other end,
    case re:run(Digits, "^[0-9a-z]+(_[0-9a-z]+)*$") of
        nomatch -> error;
        _ -> try binary_to_integer(binary:replace(Digits, "_", "", [global]), Base) catch error:badarg -> error end
    end.

-spec to_float(jval(), jval()) -> jval().
to_float(V, _) when is_number(V) -> float(V);
to_float(V, _) when is_boolean(V) -> V ? 1.0 : 0.0;
to_float(V, Default) ->
    is_undefined(V) andalso op('+', V, 0),
    case is_string(V) andalso re:run(strip(str(V), null, both), "^([-+]?)([0-9][0-9_]*)?(?:\\.([0-9_]*))?(?:[eE]([-+]?[0-9]+))?$", [{capture, all_but_first, binary}]) of
        {match, [Sign | Parts0]} ->
            [Whole, Part, E] = lists:sublist([binary:replace(P, "_", "", [global]) || P <- Parts0] ++ [<<>>, <<>>, <<>>], 3),
            Whole === <<>> andalso Part === <<>> ? no_float(Default)
                : binary_to_float(iolist_to_binary([Sign, Whole === <<>> ? "0" : Whole, ".", Part === <<>> ? "0" : Part, "e", E === <<>> ? "0" : E]));
        _ -> no_float(Default)
    end.

-spec no_float(jval()) -> jval().
no_float(fail) -> fail('ValueError', "could not convert string to float");
no_float(Default) -> Default.

-spec rounded(number(), integer(), binary()) -> number().
rounded(V, Precision, "common") when is_integer(V) ->
    case Precision >= 0 of
        true -> V;
        false ->
            Unit = op('**', 10, -Precision),
            Down = op('//', V, Unit) * Unit,
            Over = V - Down,
            2 * Over > Unit orelse (2 * Over === Unit andalso (Down div Unit) rem 2 !== 0) ? Down + Unit : Down
    end;
rounded(V, Precision, "common") when Precision >= 0 -> binary_to_float(iolist_to_binary([fixed(V, Precision), Precision === 0 ? ".0" : ""]));
rounded(V, Precision, "common") -> float(rounded(trunc(V), Precision, "common"));
rounded(V, Precision, Method) ->
    Unit = op('**', 10, Precision),
    case Method of
        "ceil" -> op('/', ceil(V * Unit), Unit);
        "floor" -> op('/', floor(V * Unit), Unit);
        _ -> fail('FilterArgumentError', "method must be common, ceil or floor")
    end.

%% With so many digits after the point. Half goes to the even one, and the number is the exact one of the float.
-spec fixed(number(), non_neg_integer()) -> binary().
fixed(V, Precision) -> exact(V, Precision).

-spec exact(number(), non_neg_integer()) -> binary().
exact(V, Precision) when V < 0 -> <<"-", (exact(-V, Precision))/binary>>;
exact(V, Precision) ->
    {N, D} = ratio(V),
    Scaled = N * op('**', 10, Precision),
    Q = Scaled div D,
    R = Scaled rem D,
    Whole = 2 * R > D orelse (2 * R === D andalso Q rem 2 === 1) ? Q + 1 : Q,
    Digits = string:pad(integer_to_list(Whole), Precision + 1, leading, $0),
    {A, B} = lists:split(length(lists:flatten(Digits)) - Precision, lists:flatten(Digits)),
    iolist_to_binary([A, Precision === 0 ? "" : [".", B]]).

%% The integers whose division is exactly the number
-spec ratio(number()) -> {integer(), pos_integer()}.
ratio(V) when is_integer(V) -> {V, 1};
ratio(V) ->
    <<_:1, E:11, M:52>> = <<V/float>>,
    {Mantissa, Power} = E === 0 ? {M, -1074} : {M + (1 bsl 52), E - 1075},
    Power >= 0 ? {Mantissa bsl Power, 1} : {Mantissa, 1 bsl -Power}.

-spec file_size(number(), boolean()) -> binary().
file_size(Bytes, _) when Bytes == 1 -> "1 Byte";
file_size(Bytes, Binary) ->
    Base = Binary ? 1024 : 1000,
    case Bytes < Base of
        true -> <<(integer_to_binary(trunc(Bytes)))/binary, " Bytes">>;
        false -> file_size(Bytes, Base * Base, Base, [<<P, (Binary ? "iB" : "B")/binary>> || P <- Binary ? ~s"KMGTPEZY" : ~s"kMGTPEZY"])
    end.

-spec file_size(number(), number(), pos_integer(), [binary()]) -> binary().
file_size(Bytes, Unit, Base, [Name | More]) when Bytes < Unit; More === [] -> <<(fixed(Base * Bytes / Unit, 1))/binary, " ", Name/binary>>;
file_size(Bytes, Unit, Base, [_ | More]) -> file_size(Bytes, Unit * Base, Base, More).

%% ------------------------------------------------------------------------------------------------
%% JSON, as json.dumps of Python with the keys in order. Break is the new line of this depth.

-spec json(jval(), none | binary(), binary()) -> iodata().
json(V, _, _) when is_integer(V); is_float(V) -> repr(V);
json(true, _, _) -> "true";
json(false, _, _) -> "false";
json(V, Indent, Break) ->
    Inside = Indent === none ? <<>> : <<Break/binary, Indent/binary>>,
    Comma = Indent === none ? ", " : <<",", Inside/binary>>,
    End = Indent === none ? <<>> : Break,
    case type(V) of
        none -> "null";
        string -> json_text(str(V));
        dict when map_size(V) === 0 -> "{}";
        dict -> ["{", Inside, lists:join(Comma, [[json_text(json_key(K)), ": ", json(X, Indent, Inside)] || {K, X} <- pairs(V)]), End, "}"];
        T when T === list; T === tuple ->
            case items(V) of
                [] -> "[]";
                Items -> ["[", Inside, lists:join(Comma, [json(X, Indent, Inside) || X <- Items]), End, "]"]
            end;
        T -> fail('TypeError', ["Object of type ", atom_to_list(T), " is not JSON serializable"])
    end.

-spec json_key(jval()) -> binary().
json_key(true) -> "true";
json_key(false) -> "false";
json_key(null) -> "null";
json_key(K) -> str(K).

-spec json_text(binary()) -> iodata().
json_text(T) ->
    [$", [case C of
        $" -> "\\\"";
        $\\ -> "\\\\";
        $\n -> "\\n";
        $\r -> "\\r";
        $\t -> "\\t";
        $\b -> "\\b";
        $\f -> "\\f";
        _ when C >= 16#10000 -> <<H:16, L:16>> = <<C/utf16>>, io_lib:format("\\u~4.16.0b\\u~4.16.0b", [H, L]);
        _ when C < 32; C > 126 -> io_lib:format("\\u~4.16.0b", [C]);
        _ -> C
    end || <<C/utf8>> <= T], $"].

%% ------------------------------------------------------------------------------------------------
%% Addresses in a text, as links

-define(ADDRESS, "^((https?://|www\\.)(([\\w%-]+\\.)+)?([a-z]{2,63}|xn--[\\w%]{2,59})|([\\w%-]{2,63}\\.)+(com|net|int|edu|gov|org|info|mil)|(https?://)((([\\d]{1,3})(\\.[\\d]{1,3}){3})|(\\[([\\da-f]{0,4}:){2}([\\da-f]{0,4}:?){1,6}\\])))(?::[\\d]{1,5})?(?:[/?#]\\S*)?$").
-define(EMAIL, "^\\S+@\\w[\\w.-]*\\.\\w+$").

-spec urlize(binary(), null | non_neg_integer(), boolean(), null | binary(), binary(), [binary()]) -> binary().
urlize(Text, Limit, NoFollow, Target, Rel, Schemes) ->
    [re:run(X, "^([\\w.+-]{2,}:(/){0,2})$") === nomatch andalso fail('FilterArgumentError', [repr(X), " is not a valid URI scheme prefix."]) || X <- Schemes],
    Rels = lists:usort(["noopener" | ["nofollow" || NoFollow]] ++ [R || R <- string:lexemes(Rel, ~s" ")]),
    More = iolist_to_binary([" rel=\"", escape(iolist_to_binary(lists:join(" ", Rels))), "\"", Target === null ? "" : [" target=\"", escape(str(Target)), "\""]]),
    iolist_to_binary([link(W, Limit, More, Schemes) || W <- re:split(Text, "(\\s+)", [unicode, ucp])]).

-spec link(binary(), null | non_neg_integer(), binary(), [binary()]) -> iodata().
link(Word, Limit, More, Schemes) ->
    {Head, Rest} = case re:run(Word, "^([(<]|&lt;)+") of {match, [{0, N} | _]} -> split_binary(Word, N); _ -> {<<>>, Word} end,
    {Middle0, Tail0} = case re:run(Rest, "([)>.,\\n]|&gt;)+$") of {match, [{At, _} | _]} -> split_binary(Rest, At); _ -> {Rest, <<>>} end,
    {Middle, Tail} = lists:foldl(fun balanced/2, {Middle0, Tail0}, [{"(", ")"}, {"<", ">"}, {"&lt;", "&gt;"}]),
    Short = Limit !== null andalso size_of(Middle) > Limit ? <<(first_chars(Middle, Limit))/binary, "...">> : Middle,
    Is = (Pattern -> re:run(Middle, Pattern, [caseless, unicode, ucp]) !== nomatch),
    IsMail = (Address -> re:run(Address, ?EMAIL, [unicode, ucp]) !== nomatch),
    New = case Middle of
        <<"mailto:", Mail/binary>> -> IsMail(Mail) ? ["<a href=\"", Middle, "\">", Mail, "</a>"] : Middle;
        _ ->
            case Is(?ADDRESS) of
                true -> ["<a href=\"", re:run(Middle, "^https?://") === nomatch ? "https://" : "", Middle, "\"", More, ">", Short, "</a>"];
                false ->
                    case binary:match(Middle, ":") === nomatch andalso re:run(Middle, "^(@|www\\.)") === nomatch andalso IsMail(Middle) of
                        true -> ["<a href=\"mailto:", Middle, "\">", Middle, "</a>"];
                        false -> lists:any(X -> Middle !== X andalso string:prefix(Middle, X) !== nomatch, Schemes) ? ["<a href=\"", Middle, "\"", More, ">", Middle, "</a>"] : Middle
                    end
            end
    end,
    [Head, New, Tail].

%% A ) at the end is of the address, if there is a ( in it.
-spec balanced({binary(), binary()}, {binary(), binary()}) -> {binary(), binary()}.
balanced({Open, Close}, {Middle, Tail}) ->
    Count = ((T, X) -> length(binary:matches(T, X))),
    Count(Middle, Open) > Count(Middle, Close) ? move(min(Count(Middle, Open), Count(Tail, Close)), Close, Middle, Tail) : {Middle, Tail}.

-spec move(non_neg_integer(), binary(), binary(), binary()) -> {binary(), binary()}.
move(0, _, Middle, Tail) -> {Middle, Tail};
move(N, Close, Middle, Tail) -> [A, B] = binary:split(Tail, Close), move(N - 1, Close, <<Middle/binary, A/binary, Close/binary>>, B).

%% ================================================================================================
%% Tests
%% ================================================================================================

-spec test(atom(), jval(), [jval()], names()) -> boolean().
test(Name, V, As, Names) ->
    #{Name := Params} = tests(),
    is(Name, V, bind(Name, [{P, needed} || P <- Params], As, Names)).

-spec is(atom(), jval(), [jval()]) -> boolean().
is(defined, V, []) -> not is_undefined(V);
is(undefined, V, []) -> is_undefined(V);
is(none, V, []) -> type(V) === none;
is(boolean, V, []) -> is_boolean(V);
is(true, V, []) -> V === true;
is(false, V, []) -> V === false;
is(integer, V, []) -> is_integer(V);
is(float, V, []) -> is_float(V);
is(number, V, []) -> type(V) in [number, boolean];
is(string, V, []) -> is_string(V);
is(mapping, V, []) -> is_map(V);
is(sequence, V, []) -> type(V) in [undefined, string, list, tuple, dict];
is(iterable, V, []) -> type(V) in [string, list, tuple, dict, undefined];
is(callable, V, []) -> type(V) === function orelse (is_tuple(V) andalso element(1, V) in ['$macro', '$super', '$joiner', '$loop']) orelse is_undefined(V);
is(escaped, V, []) -> is_safe(V);
is(odd, V, []) -> op('%', V, 2) == 1;
is(even, V, []) -> op('%', V, 2) == 0;
is(divisibleby, V, [N]) -> op('%', V, N) == 0;
is(lower, V, []) -> T = str(V), T === string:lowercase(T) andalso T !== string:uppercase(T);
is(upper, V, []) -> T = str(V), T === string:uppercase(T) andalso T !== string:lowercase(T);
is(filter, V, []) -> is_filter(str(V));
is(test, V, []) -> is_test(str(V));
is(sameas, V, [X]) -> V === X;
is(in, V, [X]) -> compare(in, V, X);
is(Name, V, [X]) ->
    compare(case Name of
        eq -> '=='; equalto -> '=='; ne -> '!='; gt -> '>'; greaterthan -> '>'; ge -> '>='; lt -> '<'; lessthan -> '<'; le -> '<='; _ -> Name
    end, V, X).

%% ================================================================================================
%% Functions
%% ================================================================================================

-spec global(atom(), [jval()], names()) -> jval().
global(range, As, _) ->
    lists:all(fun is_integer/1, As) orelse fail('TypeError', "range: integers are expected"),
    case As of
        [To] -> lists:seq(0, max(0, To) - 1);
        [From, To] -> global(range, [From, To, 1], #{});
        [_, _, 0] -> fail('ValueError', "range() arg 3 must not be zero");
        [From, To, Step] when Step > 0 -> From < To ? lists:seq(From, To - 1, Step) : [];
        [From, To, Step] -> From > To ? lists:seq(From, To + 1, Step) : [];
        _ -> fail('TypeError', "range expects from 1 to 3 arguments")
    end;
%% Text to fill a page that is being drawn: other words each time
global(lipsum, As, Names) ->
    [N, Html, Min, Max] = bind(lipsum, [{n, 5}, {html, true}, {min, 20}, {max, 100}], As, Names),
    Words = list_to_tuple(string:lexemes("lorem ipsum dolor sit amet consectetur adipiscing elit sed do eiusmod tempor incididunt ut labore et dolore magna aliqua", ~s" ")),
    Word = (() -> element(rand:uniform(tuple_size(Words)), Words)),
    Sentence = (Size -> [capital(Word()), [[" ", Word()] || _ <- lists:seq(2, Size)], "."]),
    Paragraph = (Size -> lists:join(" ", [Sentence(min(10, Size - Done)) || Done <- lists:seq(0, Size - 1, 10)])),
    Texts = [Paragraph(Min + rand:uniform(max(1, Max - Min)) - 1) || _ <- lists:seq(1, N)],
    is_true(Html) ? {safe, lists:join("\n", [["<p>", T, "</p>"] || T <- Texts])} : iolist_to_binary(lists:join("\n\n", Texts));
global(dict, [], Names) -> Names;
global(dict, [V], Names) when is_map(V) -> maps:merge(V, Names);
global(dict, [V], Names) -> maps:merge(#{kylix_jinja_run:key(K) => X || [K, X] <- [items(P) || P <- items(V)]}, Names);
global(dict, _, _) -> fail('TypeError', "dict expected at most 1 argument").

%% ================================================================================================
%% Methods
%% ================================================================================================

%% The ones of str, dict and list of Python that do not change the value: none if there is no such method.
-spec method(jval(), atom(), [jval()], names()) -> {ok, jval()} | none.
method(V, Name, As, Names) ->
    Result = case type(V) of
        dict -> of_dict(Name, V, As);
        string -> of_text(Name, V, As, Names);
        T when T === list; T === tuple -> of_list(Name, V, As);
        _ -> none
    end,
    Result === none ? none : {ok, Result}.

-spec of_dict(atom(), map(), [jval()]) -> jval().
of_dict(items, V, []) -> pairs(V);
of_dict(keys, V, []) -> items(V);
of_dict(values, V, []) -> [X || {_, X} <- pairs(V)];
of_dict(copy, V, []) -> V;
of_dict(get, V, [K]) -> of_dict(get, V, [K, null]);
of_dict(get, V, [K, Default]) -> X = item(V, K), is_undefined(X) ? Default : X;
of_dict(Name, _, _) when Name in [items, keys, values, copy, get] -> fail('TypeError', [atom_to_list(Name), "() does not take these arguments"]);
of_dict(_, _, _) -> none.

-spec of_list(atom(), jval(), [jval()]) -> jval().
of_list(count, V, [X]) -> length([Y || Y <- items(V), equal(X, Y)]);
of_list(index, V, [X]) -> index([equal(X, Y) || Y <- items(V)], 0);
of_list(copy, V, []) -> V;
of_list(Name, _, _) when Name in [append, extend, insert, pop, remove, sort, reverse, clear] ->
    fail('TypeError', ["a list does not change: ", atom_to_list(Name), "() is not supported. Make another one, as in {% set all = all + [x] %}"]);
of_list(_, _, _) -> none.

-spec index([boolean()], non_neg_integer()) -> non_neg_integer().
index([true | _], N) -> N;
index([_ | T], N) -> index(T, N + 1);
index([], _) -> fail('ValueError', "the value is not in the list").

-spec of_text(atom(), jval(), [jval()], names()) -> jval().
of_text(Name, V, As, _) when Name in [upper, lower, capitalize], As === [] -> do(Name, V, [], false);
of_text(title, V, [], _) -> keep(V, T -> words(T, false));
of_text(swapcase, V, [], _) -> keep(V, T -> unicode:characters_to_binary([case string:uppercase([C]) of [C] -> string:lowercase([C]); Up -> Up end || <<C/utf8>> <= T]));
of_text(Name, V, As, _) when Name in [strip, lstrip, rstrip], length(As) < 2 ->
    Side = case Name of strip -> both; lstrip -> leading; rstrip -> trailing end,
    keep(V, T -> strip(T, case As of [] -> null; [Chars] -> Chars end, Side));
of_text(startswith, V, [P], _) -> lists:any(X -> string:prefix(str(V), str(X)) !== nomatch, is_tuple(P) andalso not is_safe(P) ? tuple_to_list(P) : [P]);
of_text(endswith, V, [P], _) -> lists:any(X -> ends(str(V), str(X)), is_tuple(P) andalso not is_safe(P) ? tuple_to_list(P) : [P]);
of_text(removeprefix, V, [P], _) -> keep(V, T -> case string:prefix(T, str(P)) of nomatch -> T; R -> R end);
of_text(removesuffix, V, [P], _) -> keep(V, T -> ends(T, str(P)) ? binary:part(T, 0, byte_size(T) - byte_size(str(P))) : T);
of_text(replace, V, [Old, New], Names) -> of_text(replace, V, [Old, New, maps:get(count, Names, -1)], #{});
of_text(replace, V, [Old, New, N], _) -> is_safe(V) ? {safe, replace(str(V), str(Old), html(New), N)} : replace(str(V), str(Old), str(New), N);
of_text(split, V, As, Names) -> [keep(V, _ -> P) || P <- split(str(V), optional(As, 1, sep, Names, null), optional(As, 2, maxsplit, Names, -1))];
of_text(rsplit, V, As, Names) ->
    Turned = (T -> iolist_to_binary(string:reverse(T))),
    Sep = optional(As, 1, sep, Names, null),
    [keep(V, _ -> Turned(P)) || P <- lists:reverse(split(Turned(str(V)), Sep === null ? null : Turned(str(Sep)), optional(As, 2, maxsplit, Names, -1)))];
of_text(splitlines, V, [], _) -> [keep(V, _ -> L) || L <- lines(str(V))];
of_text(join, V, [Items], _) -> is_safe(V) ? {safe, lists:join(str(V), [html(X) || X <- items(Items)])} : iolist_to_binary(lists:join(str(V), [str(X) || X <- items(Items)]));
of_text(find, V, [P], _) -> case binary:match(str(V), str(P)) of {At, _} -> size_of(binary:part(str(V), 0, At)); nomatch -> str(P) === <<>> ? 0 : -1 end;
of_text(index, V, [P], _) -> case of_text(find, V, [P], #{}) of -1 -> fail('ValueError', "substring not found"); N -> N end;
of_text(count, V, [P], _) -> str(P) === <<>> ? size_of(V) + 1 : length(binary:matches(str(V), str(P)));
of_text(center, V, [Width | Fill], _) -> keep(V, T -> center(T, Width, fill(Fill)));
of_text(ljust, V, [Width | Fill], _) -> keep(V, T -> pad(T, Width, left, fill(Fill)));
of_text(rjust, V, [Width | Fill], _) -> keep(V, T -> pad(T, Width, right, fill(Fill)));
of_text(zfill, V, [Width], _) ->
    keep(V, fun
        (<<Sign, R/binary>>) when Sign in [$+, $-] -> <<Sign, (pad(R, Width - 1, right, $0))/binary>>;
        (T) -> pad(T, Width, right, $0)
    end);
of_text(isdigit, V, [], _) -> all_of(V, "^\\p{Nd}+$");
of_text(isdecimal, V, [], _) -> all_of(V, "^\\p{Nd}+$");
of_text(isnumeric, V, [], _) -> all_of(V, "^\\p{N}+$");
of_text(isalpha, V, [], _) -> all_of(V, "^\\p{L}+$");
of_text(isalnum, V, [], _) -> all_of(V, "^[\\p{L}\\p{N}]+$");
of_text(isspace, V, [], _) -> all_of(V, "^\\s+$");
of_text(islower, V, [], _) -> is(lower, V, []);
of_text(isupper, V, [], _) -> is(upper, V, []);
of_text(format, V, As, Names) -> keep(V, T -> fields(T, list_to_tuple(As), Names, 0, is_safe(V)));
of_text(_, _, _, _) -> none.

-spec optional([jval()], pos_integer(), atom(), names(), jval()) -> jval().
optional(As, N, Name, Names, Default) -> length(As) >= N ? lists:nth(N, As) : maps:get(Name, Names, Default).
-spec fill([jval()]) -> char().
fill([]) -> $\s;
fill([C]) -> hd(unicode:characters_to_list(str(C))).
-spec ends(binary(), binary()) -> boolean().
ends(T, P) -> byte_size(P) =< byte_size(T) andalso binary:part(T, byte_size(T), -byte_size(P)) === P.
-spec all_of(jval(), binary()) -> boolean().
all_of(V, Pattern) -> re:run(str(V), Pattern, [unicode, ucp, dollar_endonly]) !== nomatch.

%% title() of Python: what comes after something that is not a letter is a capital.
-spec words(binary(), boolean()) -> binary().
words(<<C/utf8, R/binary>>, Inside) ->
    IsLetter = re:run(<<C/utf8>>, "\\p{L}", [unicode]) !== nomatch,
    <<(iolist_to_binary(Inside ? lower(<<C/utf8>>) : string:titlecase(<<C/utf8>>)))/binary, (words(R, IsLetter))/binary>>;
words(<<>>, _) -> <<>>.

-spec split(binary(), jval(), integer()) -> [binary()].
split(T, null, N) ->
    Clean = strip(T, null, N < 0 ? both : leading),
    Clean === <<>> ? [] : re:split(Clean, "\\s+", [unicode, ucp | [{parts, N + 1} || N >= 0]]);
split(T, Sep, N) ->
    str(Sep) === <<>> andalso fail('ValueError', "empty separator"),
    re:split(T, <<"\\Q", (str(Sep))/binary, "\\E">>, [{parts, N < 0 ? infinity : N + 1}]).

%% ================================================================================================
%% Values in a text
%% ================================================================================================

%% "%s has %d" % (Name, N), and with names: "%(n).2f" % {"n": 1.5}. In a text that is safe the values are escaped.
-spec format(jval(), jval()) -> jval().
format(V, Given) ->
    Values = is_map(Given) ? Given : is_tuple(Given) andalso type(Given) === tuple ? tuple_to_list(Given) : [Given],
    keep(V, T -> percents(T, Values, is_safe(V))).

-spec percents(binary(), jval(), boolean()) -> binary().
percents(T, Values, Safe) ->
    case binary:split(T, "%") of
        [T] ->
            is_list(Values) andalso Values !== [] andalso fail('TypeError', "not all arguments converted during string formatting"),
            T;
        [Before, <<"%", R/binary>>] -> <<Before/binary, "%", (percents(R, Values, Safe))/binary>>;
        [Before, R] ->
            case re:run(R, "^(?:\\(([^)]*)\\))?([-+ #0]*)([0-9]*|\\*)(?:\\.([0-9]*))?([a-zA-Z])", [{capture, all, binary}]) of
                nomatch -> fail('ValueError', "incomplete format");
                {match, [All, Name, Flags, Width, Precision, Kind]} ->
                    {V, Left} = case {Name, Values} of
                        {<<>>, [X | Rest]} -> {X, Rest};
                        {<<>>, []} -> fail('TypeError', "not enough arguments for format string");
                        {<<>>, _} -> {Values, #{}};
                        {_, _} when is_map(Values) -> {in_map(Name, Values), Values};
                        _ -> fail('TypeError', "format requires a mapping")
                    end,
                    HasPrecision = binary:match(All, ".") !== nomatch andalso Kind !== <<>> andalso binary:match(binary:part(All, byte_size(Name), byte_size(All) - byte_size(Name)), ".") !== nomatch,
                    Spec = #{fill => $\s, align => binary:match(Flags, "-") !== nomatch ? $< : $>, zero => binary:match(Flags, "0") !== nomatch, width => number_or(Width, 0),
                        sign => binary:match(Flags, "+") !== nomatch ? $+ : binary:match(Flags, " ") !== nomatch ? $\s : $-, comma => false, alternate => binary:match(Flags, "#") !== nomatch,
                        precision => HasPrecision ? number_or(Precision, 0) : none},
                    One = in_percent(Kind, V, Spec, Safe),
                    <<Before/binary, One/binary, (percents(binary:part(R, byte_size(All), byte_size(R) - byte_size(All)), Left, Safe))/binary>>
            end
    end.

-spec in_map(binary(), map()) -> jval().
in_map(Name, Map) ->
    V = item(Map, Name),
    is_undefined(V) ? fail('KeyError', repr(Name)) : V.

-spec number_or(binary(), integer()) -> integer().
number_or(<<>>, Default) -> Default;
number_or(T, _) -> binary_to_integer(T).

-spec in_percent(binary(), jval(), map(), boolean()) -> binary().
in_percent(Kind, V, Spec, Safe) ->
    case Kind of
        "s" -> as_text(Safe ? html(V) : str(V), Spec);
        "r" -> as_text(Safe ? escape(repr(V)) : repr(V), Spec);
        "c" -> as_text(is_integer(V) ? <<V/utf8>> : str(V), Spec);
        _ when Kind in ["d", "i", "u"] -> as_number("d", trunc(real(Kind, V)), Spec);
        _ when Kind in ["x", "X", "o", "e", "E", "f", "F", "g", "G"] -> as_number(Kind, real(Kind, V), Spec);
        _ -> fail('ValueError', ["unsupported format character '", Kind, "'"])
    end.

-spec real(binary(), jval()) -> number().
real(Kind, V) -> type(V) in [number, boolean] ? op('+', V, 0) : is_undefined(V) ? op('+', V, 0) : fail('TypeError', ["%", Kind, " format: a real number is required, not ", type_name(V)]).

-spec as_text(binary(), map()) -> binary().
as_text(T, #{precision := P, width := Width, align := Align, fill := Fill}) ->
    aligned(P === none ? T : first_chars(T, P), Width, Align, Fill).

-spec aligned(binary(), integer(), char(), char()) -> binary().
aligned(T, Width, $<, Fill) -> pad(T, Width, left, Fill);
aligned(T, Width, $>, Fill) -> pad(T, Width, right, Fill);
aligned(T, Width, $^, Fill) -> N = max(0, Width - size_of(T)), pad(pad(T, size_of(T) + N div 2, right, Fill), Width, left, Fill).

-spec as_number(binary(), number(), map()) -> binary().
as_number(Kind, V, #{precision := P, width := Width, align := Align, fill := Fill, zero := Zero, sign := Sign, comma := Comma} = Spec) ->
    Abs = abs(V),
    Digits = case Kind of
        "d" -> string:pad(integer_to_list(trunc(Abs)), P === none ? 0 : P, leading, $0);
        "x" -> [Spec?.alternate === true ? "0x" : "", string:lowercase(integer_to_list(trunc(Abs), 16))];
        "X" -> [Spec?.alternate === true ? "0X" : "", integer_to_list(trunc(Abs), 16)];
        "o" -> [Spec?.alternate === true ? "0o" : "", integer_to_list(trunc(Abs), 8)];
        "b" -> [Spec?.alternate === true ? "0b" : "", integer_to_list(trunc(Abs), 2)];
        _ when Kind in ["f", "F"] -> fixed(Abs, P === none ? 6 : P);
        "%" -> [fixed(Abs * 100, P === none ? 6 : P), "%"];
        "e" -> exponent(Abs, P === none ? 6 : P);
        "E" -> string:uppercase(exponent(Abs, P === none ? 6 : P));
        "g" -> general(Abs, P === none ? 6 : max(1, P));
        "G" -> string:uppercase(general(Abs, P === none ? 6 : max(1, P)))
    end,
    Text0 = iolist_to_binary(Digits),
    Text = Comma === false ? Text0 : thousands(Text0, Comma),
    Before = V < 0 ? "-" : Sign === $- ? <<>> : <<Sign>>,
    Zero andalso Align !== $< ? <<Before/binary, (pad(Text, Width - byte_size(Before), right, $0))/binary>> : aligned(<<Before/binary, Text/binary>>, Width, Align, Fill).

%% 12345 with P digits after the point is 1.2345e+04
-spec exponent(number(), non_neg_integer()) -> binary().
exponent(V, P) when V == 0 -> iolist_to_binary([fixed(0, P), "e+00"]);
exponent(V, P) ->
    E0 = floor(math:log10(V)),
    Of = (E -> scaled(V, E, P)),
    {E, Digits} = case Of(E0) of
        D when byte_size(D) > P + 1 -> {E0 + 1, Of(E0 + 1)};
        D when byte_size(D) < P + 1 -> {E0 - 1, Of(E0 - 1)};
        D -> {E0, D}
    end,
    <<First, More/binary>> = Digits,
    iolist_to_binary([First, P === 0 ? "" : [".", More], E < 0 ? "e-" : "e+", string:pad(integer_to_list(abs(E)), 2, leading, $0)]).

%% The digits of V / 10^(E - P), rounded
-spec scaled(number(), integer(), non_neg_integer()) -> {binary(), integer()}.
scaled(V, E, P) ->
    {N, D} = ratio(V),
    {N1, D1} = E >= P ? {N, D * op('**', 10, E - P)} : {N * op('**', 10, P - E), D},
    Q = N1 div D1,
    R = N1 rem D1,
    integer_to_binary(2 * R > D1 orelse (2 * R === D1 andalso Q rem 2 === 1) ? Q + 1 : Q).

-spec general(number(), pos_integer()) -> binary().
general(V, _) when V == 0 -> "0";
general(V, P) ->
    Text = exponent(V, P - 1),
    [_, E] = binary:split(Text, "e"),
    N = binary_to_integer(E),
    case N < -4 orelse N >= P of
        true -> [M, _] = binary:split(Text, "e"), <<(short(M))/binary, "e", E/binary>>;
        false -> short(fixed(V, P - 1 - N))
    end.

-spec short(binary()) -> binary().
short(T) -> binary:match(T, ".") === nomatch ? T : string:trim(string:trim(T, trailing, ~s"0"), trailing, ~s".").

-spec thousands(binary(), boolean()) -> binary().
thousands(T, Comma) ->
    [Whole | Part] = binary:split(T, "."),
    Grouped = lists:join(Comma, thirds(Whole)),
    iolist_to_binary([Grouped, [[".", P] || P <- Part]]).

-spec thirds(binary()) -> [binary()].
thirds(T) when byte_size(T) =< 3 -> [T];
thirds(T) -> N = byte_size(T) - 3, thirds(binary:part(T, 0, N)) ++ [binary:part(T, N, 3)].

%% "{} is {0:>8} {name:.2f}".format(...)
-spec fields(binary(), tuple(), names(), non_neg_integer() | manual, boolean()) -> binary().
fields(T, As, Names, Next, Safe) ->
    case re:run(T, "\\{\\{|\\}\\}|\\{([^{}!:]*)(?:!([rs]))?(?::([^{}]*))?\\}", [{capture, all, binary}, unicode]) of
        nomatch -> T;
        {match, [Whole | Parts]} ->
            [Before, After] = binary:split(T, Whole),
            case Parts of
                [] -> <<Before/binary, (binary:first(Whole)), (fields(After, As, Names, Next, Safe))/binary>>;
                [Name | More] ->
                    [How, Spec] = lists:sublist(More ++ [<<>>, <<>>], 2),
                    {V0, Next1} = field(Name, As, Names, Next),
                    V = How === "r" ? repr(V0) : V0,
                    One = in_field(V, Spec),
                    <<Before/binary, (Safe andalso not is_safe(V) ? escape(One) : One)/binary, (fields(After, As, Names, Next1, Safe))/binary>>
            end
    end.

-spec field(binary(), tuple(), names(), non_neg_integer() | manual) -> {jval(), non_neg_integer() | manual}.
field(<<>>, As, _, Next) -> is_integer(Next) ? {place(As, Next), Next + 1} : numbers();
field(Name, As, Names, Next) ->
    [First | Path] = [P || P <- re:split(Name, "[.\\[\\]]+"), P !== <<>>],
    {V, Next1} = case string:to_integer(First) of
        {N, <<>>} -> Next === 0 orelse Next === given orelse numbers(), {place(As, N), given};
        _ -> {in_map(First, Names), Next}
    end,
    {part(V, Path === [] ? null : iolist_to_binary(lists:join(".", Path))), Next1}.

-spec numbers() -> no_return().
numbers() -> fail('ValueError', "{} and {0} can not be in the same text").

-spec place(tuple(), non_neg_integer()) -> jval().
place(As, N) -> N < tuple_size(As) ? element(N + 1, As) : fail('IndexError', "Replacement index out of range for positional args tuple").

-spec in_field(jval(), binary()) -> binary().
in_field(V, <<>>) -> str(V);
in_field(V, Text) ->
    {match, [_, Fill, Align, Sign, Alternate, Zero, Width, Comma, Precision, Kind]} =
        case re:run(Text, "^(?:(.)?([<>^=]))?([-+ ]?)(#?)(0?)([0-9]*)([,_]?)(?:\\.([0-9]+))?([a-zA-Z%]?)$", [{capture, all, binary}, unicode]) of
            nomatch -> fail('ValueError', "Invalid format specifier");
            Found -> Found
        end,
    IsNumber = type(V) in [number, boolean] andalso Kind !== "s",
    Spec = #{fill => Fill === <<>> ? $\s : hd(unicode:characters_to_list(Fill)), align => Align === <<>> ? (IsNumber ? $> : $<) : Align === "=" ? $> : binary:first(Align),
        zero => Zero === "0", width => number_or(Width, 0), sign => Sign === <<>> ? $- : binary:first(Sign), comma => Comma === <<>> ? false : Comma,
        alternate => Alternate === "#", precision => Precision === <<>> ? none : binary_to_integer(Precision)},
    case IsNumber of
        false when Kind === <<>>; Kind === "s" -> as_text(str(V), Spec);
        false -> fail('ValueError', ["Unknown format code '", Kind, "' for object of type '", type_name(V), "'"]);
        true ->
            N = op('+', V, 0),
            case Kind of
                <<>> when is_integer(N) -> as_number("d", N, Spec#{precision := none});
                <<>> when Precision === <<>> -> as_text(str(N), Spec);
                <<>> -> as_number("g", N, Spec);
                _ -> as_number(Kind, N, Spec)
            end
    end.
