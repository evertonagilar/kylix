%% The libraries of lib/: grammars and templates. Runs on Kylix and on the official Erlang.
-module(kylix_grammar_test).
-export([run/0, speed/0]).
-compile({parse_transform, kylix_grammar}).
-compile(nowarn_deprecated_catch).

%% JSON, to compare with the json module; and a part of the configuration of nginx.
-grammar("""
json   <- _ V:value => V ;
value  <- object / array / string / number / "true" _ => true / "false" _ => false / "null" _ => null ;
object <- "{" _ P:pair Ps:("," _ pair)* "}" _ => maps:from_list(lists:reverse([P | Ps]))
        / "{" _ "}" _ => #{} ;
pair   <- K:string ":" _ V:value => {K, V} ;
array  <- "[" _ V:value Vs:("," _ value)* "]" _ => [V | Vs]
        / "[" _ "]" _ => [] ;
string "a string" <- "\"" Cs:(<[^\"\\\0-\x1f]+> / escape)* "\"" _ => iolist_to_binary(Cs) ;
escape <- "\\u" H:<hex hex hex hex> => text(binary_to_integer(H, 16))
        / "\\n" => "\n" / "\\t" => "\t" / "\\r" => "\r" / "\\b" => "\b" / "\\f" => "\f"
        / "\\" C:<[\"\\/]> => C ;
hex    <- [0-9a-fA-F] ;
number "a number" <- N:<"-"? int frac exp?> _ => binary_to_float(case binary:match(N, [<<"e">>, <<"E">>]) of _ -> N end)
        / I:<"-"? int> E:<exp> _ => binary_to_float(<<I/binary, ".0", E/binary>>)
        / I:<"-"? int> _ => binary_to_integer(I) ;
int    <- "0" / [1-9] [0-9]* ;
frac   <- "." [0-9]+ ;
exp    <- [eE] [+\-]? [0-9]+ ;

nginx     <- _ Ds:directive* => Ds ;
directive <- At:@ N:name As:arg* B:(";" _ => none / "{" _ Ds:directive* "}" _ => Ds) => node({At, N, As}, B) ;
name "the name of a directive" <- <[a-z_]+> !word _ ;
arg "an argument" <- quoted / <word+> _ ;
word      <- [^ \t\r\n;{}"'] ;
quoted    <- "\"" S:<[^"\n]*> "\"" _ => S / "'" S:<[^'\n]*> "'" _ => S ;
_         <- ([ \t\r\n] / "#" [^\n]*)* ;

level     <- "on" => 1 / off / "o" => 3 / ("debug" / "deb") C:[0-9]? => {4, C} / "info" => 5 / C:<.> => C ;
off       <- "off" => 2 / "of" => 6 ;
""").

node({_, N, As}, none) -> {N, As};
node({_, N, As}, B) -> {N, As, B}.

text(C) when C >= 16#D800, C =< 16#DFFF -> throw(surrogate);
text(C) -> <<C/utf8>>.

run() ->
    Tests = [json, broken_json, nginx, values, errors, bad_grammars, own_module, own_file, functions, loaded, templates, vars, alternatives],
    Failed = [T || T <- Tests, not try test(T), io:format("  ok ~p~n", [T]), true
                                   catch C:R:St -> io:format("  FAILED ~p: ~p~n", [T, {C, R, St}]), false end],
    io:format("grammar: ~p of ~p passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(length(Failed)).

sample() -> <<"{\"a\": [1, -2.5, 3e2, 1.5E-3, true, false, null, {}, []], \"b\\n\\u00e9\": {\"c\": \"d\\\\ \\\"x\\\" é\"}, \"n\": 0}"/utf8>>.

conf() -> <<"# proxy\nupstream api { server 127.0.0.1:8081 weight=2; }\nserver {\n    listen 8080;\n    location = /health { return 200 \"ok; {}\"; }\n    location / {\n        proxy_pass http://api; # here\n    }\n}\n">>.

theirs(B) -> try {ok, json:decode(B)} catch error:_ -> error end.
ours(B) -> try parse(json, B) of {error, #{line := _, column := _}} -> error; Ok -> Ok catch _:_ -> error end.

message(F) -> {error, #{line := L, column := C, message := M}} = F, {L, C, M}.

test(json) ->
    [begin T = theirs(B), T = ours(B) end || B <- [sample(), <<"1">>, <<" [ ] ">>, <<"\"\"">>, <<"[[[1],2],3]">>, <<"{\"a\":1,\"a\":2}">>]],
    ok;
test(broken_json) ->
    %% The same verdict and the same value as json:decode/1, for texts with random damage.
    rand:seed(exsss, {1, 2, 3}),
    S = sample(),
    Bad = [B || _ <- lists:seq(1, 4000), B <- [damage(S, rand:uniform(3))], is_list(unicode:characters_to_list(B)), ours(B) =/= theirs(B)],
    [io:format("    ~p~n    ours ~p~n    json ~p~n", [B, ours(B), theirs(B)]) || B <- lists:sublist(Bad, 2)],
    0 = length(Bad);
test(nginx) ->
    {ok, [{<<"upstream">>, [<<"api">>], [{<<"server">>, [<<"127.0.0.1:8081">>, <<"weight=2">>]}]},
          {<<"server">>, [], [{<<"listen">>, [<<"8080">>]},
             {<<"location">>, [<<"=">>, <<"/health">>], [{<<"return">>, [<<"200">>, <<"ok; {}">>]}]},
             {<<"location">>, [<<"/">>], [{<<"proxy_pass">>, [<<"http://api">>]}]}]}]} = parse(nginx, conf()),
    {3, 1, <<"expected an argument, \";\" or \"{\", found \"}\"">>} = message(parse(nginx, "server {\n  listen 80\n}")),
    {2, 14, <<"expected the name of a directive or \"}\", found end of input">>} = message(parse(nginx, "server {\n  listen 80; ")),
    {1, 11, <<"expected \"\\\"\", found end of line">>} = message(parse(nginx, "return \"ab\n\";")),
    {1, 1, <<"expected the name of a directive or end of input, found \"Listen\"">>} = message(parse(nginx, "Listen 80;"));
test(values) ->
    P = fun(G, T) -> ok = kylix_grammar:load(g_values, G), g_values:parse(T) end,
    {ok, <<"ab">>} = P("a <- \"ab\" ;", "ab"),
    {ok, $x} = P("a <- . ;", "x"),
    {ok, "xyz"} = P("a <- [a-z]* ;", "xyz"),
    {ok, <<"xyz">>} = P("a <- <[a-z]*> ;", "xyz"),
    {ok, undefined} = P("a <- \"x\"? ;", ""),
    {ok, [<<"k">>, 49]} = P("a <- <[a-z]> \"=\" [0-9] ;", "k=1"),
    {ok, []} = P("a <- \"x\" \"y\" ;", "xy"),
    {ok, [[$a, $b], $c]} = P("a <- ([a-z] \",\" [a-z]) \";\" [a-z] ;", "a,b;c"),
    {ok, [$a, $b, $c]} = P("a <- [a-z] [a-z] [a-z] ;", "abc"),
    {ok, 3} = P("a <- N:<[0-9]+> &\";\" \";\" => trunc(binary_to_integer(N) / 2) ;", "6;"),
    {ok, {[1, 2], 7}} = P("a <- As:(\"x\" => 1 / \"y\" => 2)+ B:(X:n => X + 1)? => {As, B} ; n <- \"6\" => 6 ;", "xy6"),
    %% An action with ; and / and ) inside.
    {ok, [";/)", 5, one]} = P("a <- C:. => [\";/)\", (fun erlang:abs/1)(-5), case C /= $2 of true -> one; _ -> other end] ;", "1"),
    {ok, "é€"} = P("a <- [é€]+ ;", "é€"),
    {ok, <<"é"/utf8>>} = P("a <- <[^x]+> ;", "é"),
    {ok, [[<<"a">>, <<"a">>], [<<"a">>]]} = P("a <- (\"a\"+ \";\")+ ;", "aa;a;"),
    {ok, 5} = P("a <- \"xx\" @ .* ;", "xxhello") =:= {ok, [5, "hello"]} andalso {ok, 5},
    {ok, {b, <<"1">>}} = begin ok = kylix_grammar:load(g_values, "a <- \"z\" ; b <- N:<[0-9]> => {b, N} ;"), g_values:parse(b, "1") end;
test(errors) ->
    {error, E} = parse(json, <<"{\n  \"a\": 1,\n\t\"é\": tru}"/utf8>>),
    #{line := 3, column := 7, expected := Expected, found := <<"\"tru\"">>} = E,
    true = lists:member(<<"a number">>, Expected),
    <<"x.json:3:7: expected ", _/binary>> = Text = kylix_grammar:format("x.json", E),
    [_, _, <<"    \t     ^">>, <<>>] = binary:split(Text, <<"\n">>, [global]),
    %% What a program finds later, at the place of a @.
    #{line := 2, column := 3, source := "  foo 1;"} = kylix_grammar:error_at("a;\n  foo 1;\nb;", 9, "unknown directive foo"),
    %% A text that is not UTF-8.
    {error, #{line := 1, column := 2}} = parse(json, <<"[", 255, "]">>);
test(bad_grammars) ->
    [{L, W} = {L, begin {error, [{L, M}]} = kylix_grammar:compile(g_bad, G), case string:find(M, W) of nomatch -> M; _ -> W end end} || {G, L, W} <- [
        {"", 1, "no rules"}, {"a <- b ;", 1, "no rule b"}, {"a <-\n b \"x\" ;\nb <- \"y\"? a ;", 1, "a -> b -> a"},
        {"b <- \"x\" ;\na <- (\"x\"?)* ;", 2, "never end"}, {"a <- \"x\"\nb <- \"y\" ;", 2, "missing ;"},
        {"a <- X:\"x\" ;", 1, "X is not used"}, {"a <- \"x\" ;\nb <- \"x\" => foo( ;", 2, "before: ';'"},
        {"a <- \"x\" => 1 1 ;", 1, "syntax error before: 1"}, {"a <- \"x\n\" ;", 1, "no end"},
        {"a <- \"x\" ;\na <- \"y\" ;", 2, "twice"}, {"a <- [z-a] ;", 1, "backwards"}, {"a <-\n X:\"x\" => {X, Y} ;", 2, "'Y' is unbound"},
        {"Ab <- \"x\" ;", 1, "small letter"}, {"a <- (\"x\" ;", 1, "expected )"}, {"a <- ", 1, "found the end"}]],
    ok;
test(own_module) ->
    %% The errors of a grammar inside a module have the lines of the module.
    File = "g_own.erl",
    ok = file:write_file(File, ["-module(g_own).\n-compile({parse_transform, kylix_grammar}).\n-grammar(\"\"\"\na <- \"x\" => up(1) ;\nb <- c ;\n\"\"\").\nup(N) -> N + 1.\n"]),
    {error, [{File, [{5, kylix_grammar, Why}]}], _} = compile:file(File, [return_errors, binary]),
    "there is no rule c" = lists:flatten(kylix_grammar:format_error(Why)),
    ok = file:write_file(File, ["-module(g_own).\n-compile({parse_transform, kylix_grammar}).\n-grammar(\"\"\"\na <- \"x\" => up(1) ;\n\"\"\").\nup(N) -> N + 1.\n"]),
    {ok, g_own, Beam} = compile:file(File, [binary]),
    {module, g_own} = code:load_binary(g_own, File, Beam),
    ok = file:delete(File),
    {ok, 2} = g_own:parse("x"), ok;
test(own_file) ->
    %% The grammar in a file next to the source. Its errors have its own name and lines.
    ok = filelib:ensure_dir("g/x"),
    ok = file:write_file("g/g_file.erl", "-module(g_file).\n-compile({parse_transform, kylix_grammar}).\n-grammar_file(\"some.kg\").\npair(K, V) -> {K, V}.\n"),
    Compile = fun(Grammar) -> ok = file:write_file("g/some.kg", Grammar), compile:file("g/g_file.erl", [return_errors, binary]) end,
    {ok, g_file, Beam} = Compile("% pairs\nall <- pair* ;\npair <- word \"=\" word _ => pair/2 ;\nword <- <[a-z]+> ;\n_ <- \";\"? ;\n"),
    {module, g_file} = code:load_binary(g_file, "g_file.erl", Beam),
    {ok, [{<<"a">>, <<"b">>}, {<<"c">>, <<"d">>}]} = g_file:parse("a=b;c=d"),
    {error, [{"g/some.kg", [{2, kylix_grammar, _}]}], _} = Compile("a <- \"x\" ;\nb <- c ;\n"),
    {error, [{"g/some.kg", [{2, _, {undefined_function, _}}]}], _} = Compile("a <- b ;\nb <- \"x\" => no(1) ;\n"),
    ok = file:delete("g/some.kg"),
    {error, [{"g/g_file.erl", [{3, kylix_grammar, _}]}], _} = compile:file("g/g_file.erl", [return_errors, binary]),
    ok = kylix_grammar:check("a <- [0-9] => nobody(1) ;"),
    {error, [{1, <<"there is no rule b">>}]} = kylix_grammar:check("a <- b ;"),
    {ok, [<<"1">>, <<"2">>]} = kylix_grammar:try_it("a <- A:n \"+\" B:n => A + B ; n <- <[0-9]> ;", first, "1+2"),
    {ok, <<"1">>} = kylix_grammar:try_it("a <- A:n \"+\" B:n => A + B ; n <- <[0-9]> ;", n, "1"),
    {error, #{column := 2}} = kylix_grammar:try_it("a <- \"x\" ;", first, "xy"), ok;
test(functions) ->
    %% => name/2: with the parts that have a value.
    M = fun(G) -> kylix_grammar:compile(g_functions, G) end,
    ok = kylix_grammar:load(g_functions, "a <- n \"-\" B:n !. => max/2 / n => abs/1 / \"x\" => date/0 ; n <- N:<[0-9]> => binary_to_integer(N) ;"),
    {{ok, 7}, {ok, 3}, {ok, {_, _, _}}} = {g_functions:parse("2-7"), g_functions:parse("3"), g_functions:parse("x")},
    {error, [{2, <<"max/3: this alternative has 2 values">>}]} = M("a <- n n\n => max/3 ; n <- [0-9] ;"), ok;
test(loaded) ->
    %% Loading again replaces it.
    [begin ok = kylix_grammar:load(g_loaded, ["a <- \"x\" => ", integer_to_list(N), " ;"]), {ok, N} = g_loaded:parse("x") end || N <- lists:seq(1, 10)], ok;
test(templates) ->
    V = #{name => "Ana", items => [1, 2], price => 1.5, ok => true},
    R = fun(T) -> case kylix_template:render(T, V) of {ok, I} -> iolist_to_binary(I); {error, E} -> element(3, message({error, E})) end end,
    Good = "{{Name}}: {{length(Items)}} {{Price}} {{Ok}} { {{[integer_to_list(X * 2) || X <- Items]}}",
    <<"Ana: 2 1.5 true { 24">> = R(Good),
    ok = kylix_template:load(g_template, Good),
    <<"Ana: 2 1.5 true { 24">> = iolist_to_binary(g_template:render(V)),
    <<>> = R(""),
    <<"1 } {}} 2 }">> = R("{{ maps:get(b, maps:get(a, #{a => #{b => 1}})) }} {{ \"}\" }} {{ [${, \"}}\"] }} {{element(2, {1, {2}}) =:= {2} andalso 2}} }"),
    <<"&lt;<b>&amp;<i>x">> = iolist_to_binary(kylix_template:html(["<", {safe, <<"<b>">>}, [$&, {safe, "<i>"} | <<"x">>]])),
    badarg = try kylix_template:html([$a, foo]) catch error:Bad -> Bad end,
    <<"there is no value for Foo">> = R("a {{Foo}}"),
    <<"the expression is not complete">> = R("a {{1 +}}"),
    {ok, F} = kylix_template:prepare("{{Name}}: {{length(Items)}}"),
    <<"Ana: 2">> = iolist_to_binary(element(2, F(V))),
    {error, #{message := _}} = F(#{name => 1}),
    {error, #{line := 2, column := 9}} = kylix_template:render("\nx {{Name", V);
test(alternatives) ->
    [1, 2, 6, 3, {4, undefined}, {4, $7}, 5, <<"d">>, <<"i">>, <<"x">>] =
        [begin {ok, V} = parse(level, T), V end || T <- ["on", "off", "of", "o", "debug", "deb7", "info", "d", "i", "x"]],
    [{error, _}, {error, _}, {error, _}] = [parse(level, T) || T <- ["", "ox", "inf"]];
test(vars) ->
    Names = [<<"host">>, <<"uri">>],
    {ok, F} = kylix_template:vars("http://${host}a$uri$$", Names),
    <<"http://ha/x$">> = iolist_to_binary(F(#{<<"host">> => "h", <<"uri">> => <<"/x">>})),
    {ok, G} = kylix_template:vars("$host", Names), "h" = G(#{<<"host">> => "h"}),
    {1, 4, <<"there is no $foo">>} = message(kylix_template:vars("a $foo", Names)),
    {1, 8, <<"expected \"}\", found end of input">>} = message(kylix_template:vars("a ${uri", Names)).

damage(B, 0) -> B;
damage(B, N) ->
    At = rand:uniform(byte_size(B)) - 1,
    <<X:At/binary, C, Y/binary>> = B,
    Any = lists:nth(rand:uniform(16), "{}[],:\"\\0-.eat 1"),
    damage(case rand:uniform(3) of 1 -> <<X/binary, Y/binary>>; 2 -> <<X/binary, Any, Y/binary>>; 3 -> <<X/binary, (case Any of $a -> C; _ -> Any end), Y/binary>> end, N - 1).

speed() ->
    Many = fun(B, N) -> iolist_to_binary(lists:duplicate(N, B)) end,
    Json = iolist_to_binary(["[", lists:join(",", lists:duplicate(20000, sample())), "]"]),
    Conf = Many(conf(), 10000),
    [begin
        T = lists:min([element(1, timer:tc(F)) || _ <- lists:seq(1, 3)]),
        io:format("  ~-12s ~.1f MB/s~n", [Name, byte_size(B) / T])
     end || {Name, B, F} <- [{"json", Json, fun() -> {ok, _} = parse(json, Json) end}, {"nginx", Conf, fun() -> {ok, _} = parse(nginx, Conf) end},
                             {"json:decode", Json, fun() -> json:decode(Json) end}]],
    halt().
