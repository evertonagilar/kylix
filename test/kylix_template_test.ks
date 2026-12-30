%% Templates. The cases of test/jinja say what the original Jinja 3.1.6 gives, and each one runs twice here:
%% evaluated, as while a program is developed, and compiled, as in a program that is ready.
%%   kylix_template_test:run()          everything
%%   kylix_template_test:show("name")   what is different in the cases with that in the name
-module(kylix_template_test).
-export([run/0, show/1, speed/0, boxed/1, long/2]).

-spec run() -> no_return().
run() ->
    Failed = [F || F <- [cases() | [own(T) || T <- tests()]], F =/= ok],
    io:format("template: ~s~n", [Failed === [] ? "all passed" : "FAILED"]),
    halt(length(Failed)).

%% ------------------------------------------------------------------------------------------------
%% The same as the original

-spec cases() -> ok | failed.
cases() ->
    Known = known(),
    Results = [{File, Name, outcome(Case)} || {File, #{"name" := Name} = Case} <- all_cases()],
    Different = [{File, Name, Why} || {File, Name, {different, Why}} <- Results],
    New = [D || {File, Name, _} = D <- Different, not is_map_key({File, Name}, Known)],
    Gone = [N || N <- maps:keys(Known), not lists:any(({F, Name, _}) -> {F, Name} === N, Different)],
    [io:format("~n~ts: ~ts~n~ts~n", [F, N, W]) || {F, N, W} <- New],
    [io:format("~ts: ~ts is as the original now: take it out of known.json~n", [F, N]) || {F, N} <- Gone],
    [io:format("  ~-28ts ~w of ~w~n", [File, Total - length([1 || {F, _, _} <- Different, F === File]), Total])
        || {File, Total} <- lists:usort([{F, length([1 || {F1, _, _} <- Results, F1 === F])} || {F, _, _} <- Results])],
    io:format("jinja: ~w of ~w cases are as the original, and ~w are different for a reason~n", [length(Results) - length(Different), length(Results), map_size(Known)]),
    New === [] andalso Gone === [] ? ok : failed.

-spec show(binary()) -> iodata().
show(Part) ->
    [case outcome(Case) of
        same -> ok;
        {different, Why} -> io:format("~n~ts: ~ts~n~ts~n", [File, Name, Why])
    end || {File, #{"name" := Name} = Case} <- all_cases(), string:find(<<File/binary, ": ", Name/binary>>, Part) =/= nomatch],
    halt().

-spec folder() -> charlist().
folder() -> filename:join(os:getenv(~s"KYLIX_HOME", ~s"."), ~s"test/jinja").

-spec all_cases() -> [{binary(), map()}].
all_cases() -> [{unicode:characters_to_binary(filename:basename(File, ~s".json")), Case} || File <- filelib:wildcard(filename:join(folder(), ~s"cases/*.json")), Case <- json:decode(read(File))].

%% The cases that are different on purpose: [{"file", "name", "why"}]
-spec known() -> #{{binary(), binary()} => binary()}.
known() ->
    #{{F, N} => W || #{"file" := F, "name" := N, "why" := W} <- json:decode(read(filename:join(folder(), "known.json")))}.

-spec read(file:filename_all()) -> binary().
read(File) -> {ok, B} = file:read_file(File), B.

-spec outcome(map()) -> same | {different, iodata()}.
outcome(#{"template" := Text} = Case) ->
    Files = maps:put("main", Text, maps:get("files", Case, #{})),
    Options = #{binary_to_atom(K) => V || K := V <- maps:merge(#{"autoescape" => true}, maps:get("options", Case, #{}))},
    Data = given(maps:get("data", Case, #{})),
    Want = case Case of #{"result" := R} -> R; #{"error" := E} -> {error, E, maps:get("line", Case, none)} end,
    Evaluated = guarded(fun() -> maybe {ok, F} ?= kylix_template:prepare(Files, Options), F("main", Data) end end),
    Compiled = guarded(fun() -> maybe ok ?= kylix_template:load(kylix_template_made, Files, Options), kylix_template_made:render("main", Data) end end),
    case {agree(Want, Evaluated), agree(Want, Compiled)} of
        {true, true} -> same;
        _ -> {different, io_lib:format("  template  ~0tp~n  jinja     ~0tp~n  evaluated ~0tp~n  compiled  ~0tp", [Text, Want, Evaluated, Compiled === Evaluated ? same : Compiled])}
    end.

-spec guarded(fun(() -> iodata() | {error, map()})) -> binary() | {error, atom(), none | pos_integer(), binary()} | {crash, atom(), atom() | tuple(), [tuple()]}.
guarded(F) ->
    try F() of
        {error, #{line := Line, message := Why}} -> {error, syntax, Line, Why};
        Out -> unicode:characters_to_binary(Out)
    catch
        error:{template, Class, Why} -> {error, Class, none, Why};
        Class:Why:Stack -> {crash, Class, Why, lists:sublist(Stack, 3)}
    end.

-spec agree(binary() | tuple() | list() | map() | number() | boolean() | null, binary() | tuple()) -> boolean().
agree({error, Class, _}, {error, syntax, _, _}) -> Class in ["TemplateSyntaxError", "TemplateAssertionError"];
agree({error, Class, _}, {error, Mine, _, _}) -> Class === atom_to_binary(Mine);
agree(Want, Out) -> Want === Out.

%% What JSON does not have
-spec given(T) -> T | tuple() | map() | list() when T :: term().
given(#{"$tuple" := L}) -> list_to_tuple(given(L));
given(#{"$safe" := T}) -> {safe, T};
given(M) when is_map(M) -> #{K => given(V) || K := V <- M};
given(L) when is_list(L) -> [given(V) || V <- L];
given(V) -> V.

%% ------------------------------------------------------------------------------------------------
%% What only Kylix has

-spec own({charlist(), fun(() -> ok | binary() | integer() | boolean() | list() | map())}) -> ok | failed.
own({Name, F}) ->
    try F(), io:format("  ~ts: passed~n", [Name]), ok
    catch Class:Why:Stack -> io:format("  ~ts: FAILED ~p:~p~n    ~p~n", [Name, Class, Why, lists:sublist(Stack, 3)]), failed
    end.

-spec text(binary(), map(), map()) -> binary().
text(Text, Values, Options ?= #{}) -> {ok, Out} = kylix_template:render(Text, Values, Options), unicode:characters_to_binary(Out).

-spec tests() -> [{charlist(), fun(() -> ok | binary() | integer() | boolean() | list() | map())}].
tests() -> [
    {"the values of Kylix: atoms, keys of the two kinds, undefined, functions", fun() ->
        "Ana online None " = text("{{ name }} {{ state }} {{ a }} {{ b }}", #{name => "Ana", state => online, a => null, b => undefined}),
        "1 2" = text("{{ d.a }} {{ d['b'] }}", #{d => #{"a" => 1, b => 2}}),
        %% With the two keys the atom is the one
        "atom" = text("{{ d.a }}", #{d => #{"a" => "text", a => "atom"}}),
        "6 a=1" = text("{{ double(3) }} {{ show(a=1) }}", #{double => (X -> X * 2), show => {function, fun([], #{a := A}) -> ~f"a={{A}}" end}}),
        "yes" = text("{% if state == 'online' and state in ['online'] %}yes{% endif %}", #{state => online})
    end},
    {"a text does not escape and a page does", fun() ->
        "<" = text("{{ a }}", #{a => "<"}),
        {ok, F} = kylix_template:prepare(#{"a.html" => "{{ a }}{% include 'b.txt' %}", "b.txt" => "{{ a }}"}),
        "&lt;<" = unicode:characters_to_binary(F("a.html", #{a => "<"}))
    end},
    {"errors have the place", fun() ->
        {error, #{line := 2, column := 4, message := M}} = kylix_template:render("a\n{% fo %}", #{}),
        "there is no tag fo" = M,
        {error, #{file := "b", line := 1} = E} = kylix_template:prepare(#{"a" => "", "b" => "{{ a| }}"}),
        <<"b:1:7: expected a name", _/binary>> = kylix_template:format(E)
    end},
    {"an error in a page has the file and the line", fun() ->
        ok = kylix_template:load(kylix_template_made, #{"p/a.html" => "\n\n{{ a.b.c }}"}),
        {'UndefinedError', At} = try kylix_template_made:render("p/a.html", #{a => #{}}) catch error:{template, Class, _}:Stack -> {Class, [{proplists:get_value(file, I), proplists:get_value(line, I)} || {kylix_template_made, _, _, I} <- Stack]} end,
        true = {~s"p/a.html", 3} in At
    end},
    {"filters and tests of the program", fun() ->
        "[a] True" = text("{{ x|boxed }} {{ 'abc' is long(2) }}", #{x => "a"}, #{filters => #{"boxed" => {?MODULE, boxed}}, tests => #{"long" => {?MODULE, long}}})
    end},
    {"a page inside of a function of another, and what is left after an error", fun() ->
        Inside = (N -> text("{% set x = n %}{{ x }}", #{n => N})),
        "1 7 1" = text("{% set x = 1 %}{{ x }} {{ f(7) }} {{ x }}", #{f => Inside}),
        [] = [K || {K, _} <- get(), is_tuple(K), element(1, K) === '$jinja'],
        failed = try text("{% set x = 1 %}{{ 1/0 }}", #{}) catch error:_ -> failed end,
        [] = [K || {K, _} <- get(), is_tuple(K), element(1, K) === '$jinja']
    end},
    {"templates that never end", fun() ->
        ['RecursionError' = begin {ok, F} = kylix_template:prepare(Files), try F("a", #{}) catch error:{template, C, _} -> C end end || Files <- [
            #{"a" => "{% include 'a' %}"},
            #{"a" => "{% extends 'b' %}", "b" => "{% extends 'a' %}"},
            #{"a" => "{% import 'b' as b %}", "b" => "{% import 'a' as a %}"},
            #{"a" => "{% macro m() %}{{ m() }}{% endmacro %}{{ m() }}"},
            #{"a" => "{% block b %}{{ self.b() }}{% endblock %}"}]]
    end},
    {"lipsum", fun() ->
        2 = length(binary:matches(text("{{ lipsum(2) }}", #{}), "<p>")),
        true = byte_size(text("{{ lipsum(n=1, html=false, min=5, max=6) }}", #{})) > 10
    end},
    {"a folder: names, links and hidden files", fun() ->
        Dir = "template_test_files",
        _ = file:del_dir_r(Dir),
        ok = filelib:ensure_path(filename:join(Dir, "partials")),
        ok = file:write_file(filename:join(Dir, "a.html"), "a"),
        ok = file:write_file(filename:join(Dir, "partials/b.html"), "b"),
        ok = file:write_file(filename:join(Dir, ".a.html.swp"), "x"),
        ok = file:make_symlink("/etc", filename:join(Dir, "out")),
        #{"a.html" := "a", "partials/b.html" := "b"} = Files = kylix_template:files(Dir),
        2 = map_size(Files),
        ok = file:del_dir_r(Dir)
    end}
].

-spec boxed(binary() | integer() | atom()) -> binary().
boxed(V) -> ~f"[{{V}}]".
-spec long(binary(), non_neg_integer()) -> boolean().
long(V, N) -> byte_size(V) > N.

-spec speed() -> ok.
speed() ->
    Files = #{"base" => "<title>{% block title %}{% endblock %}</title><ul>{% block body %}{% endblock %}</ul>",
        "page" => "{% extends 'base' %}{% block title %}{{ title }}{% endblock %}{% block body %}{% for d in devices %}<li class=\"{{ loop.index }}\">{{ d.name|upper }} {% if d.online %}on{% else %}off{% endif %}</li>\n{% endfor %}{% endblock %}"},
    Values = #{title => "Devices", devices => [#{name => ~f"device <{{N}}>", online => N rem 2 === 0} || N <- lists:seq(1, 100)]},
    {ok, F} = kylix_template:prepare(Files, #{autoescape => true}),
    {Make, ok} = timer:tc(fun() -> kylix_template:load(kylix_template_made, Files, #{autoescape => true}) end),
    [begin
        {Us, _} = timer:tc(fun() -> [G() || _ <- lists:seq(1, N)] end),
        io:format("~-10s ~.1f us a page of 100 lines~n", [What, Us / N])
    end || {What, N, G} <- [{"evaluated", 100, fun() -> F("page", Values) end}, {"compiled", 2000, fun() -> kylix_template_made:render("page", Values) end}]],
    io:format("compiling  ~w ms~n", [Make div 1000]).
