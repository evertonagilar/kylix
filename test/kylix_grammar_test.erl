%% The libraries of lib/: grammars, and the names of kylix_template:vars/2. The templates have their own test. Runs on Kylix and on the official Erlang.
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
    Tests = [json, broken_json, nginx, values, errors, bad_grammars, own_module, own_file, functions, loaded, vars, alternatives,
             named_grammars, match_isolation, bounded_repeat, calc_dsl, named_errors],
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
    [begin ok = kylix_grammar:load(g_loaded, ["a <- \"x\" => ", integer_to_list(N), " ;"]), {ok, N} = g_loaded:parse("x") end || N <- lists:seq(1, 10)],
    %% A rule that cannot fail emits no unreachable-clause warnings.
    Forms = kylix_grammar:parse_transform([
        {attribute, 1, file, {"g_nowarn.erl", 1}},
        {attribute, 1, module, g_nowarn},
        {attribute, 2, grammar, "a <- _ \"x\" _ => ok ; _ <- [ \\t]* ;"},
        {eof, 3}
    ], []),
    {ok, g_nowarn, _, []} = compile:forms(Forms, [binary, return_warnings]),
    %% Each rule is looked at once, however many times the others name it.
    Levels = [io_lib:format("r~w <- r~w r~w ;\n", [N, N + 1, N + 1]) || N <- lists:seq(1, 30)],
    ok = kylix_grammar:load(g_deep, [Levels, "r31 <- \"x\"? ;"]), ok;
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
    {1, 8, <<"expected \"}\", found end of input">>} = message(kylix_template:vars("a ${uri", Names));
test(named_grammars) ->
    ok = filelib:ensure_dir("g/x"),
    Src =
        "-module(g_validators).\n"
        "-grammar(email, {\n"
        "    address <- User:user \"@\" Domain:domain => #{user => User, domain => Domain} ;\n"
        "    user    <- <[a-zA-Z0-9._+-]+> ;\n"
        "    domain  <- <label (\".\" label)+> ;\n"
        "    label   <- [a-zA-Z0-9-]+ ;\n"
        "}).\n"
        "-grammar(ipv4, {\n"
        "    address <- A:octet \".\" B:octet \".\" C:octet \".\" D:octet => {A, B, C, D} ;\n"
        "    octet   <- N:<[0-9]{1,3}> => binary_to_integer(N) ;\n"
        "}).\n"
        "-grammar(braces, {\n"
        "    object <- \"{\" K:key \":\" V:value \"}\" => #{K => {value, V}} ;\n"
        "    key    <- <[a-z]{1,8}> ;\n"
        "    value  <- <[^}]+> ;\n"
        "}).\n",
    {ok, Erl} = kylix_ks:string(Src, "g/g_validators.ks"),
    ok = file:write_file("g/g_validators.erl", Erl),
    {ok, g_validators, Beam} = compile:file("g/g_validators.erl", [binary, return_errors]),
    {module, g_validators} = code:load_binary(g_validators, "g_validators", Beam),
    {ok, #{user := <<"everton">>, domain := <<"unb.br">>}} = g_validators:parse(email, "everton@unb.br"),
    {ok, {192, 168, 1, 10}} = g_validators:parse(ipv4, "192.168.1.10"),
    {ok, <<"unb.br">>} = g_validators:parse(email, domain, "unb.br"),
    {ok, 123} = g_validators:parse(ipv4, octet, "123"),
    true = g_validators:match(email, "everton@unb.br"),
    false = g_validators:match(email, "everton@"),
    false = g_validators:match(email, "everton@unb.br extra"),
    true = g_validators:match(email, domain, "unb.br"),
    true = g_validators:match(ipv4, "192.168.1.10"),
    {ok, #{<<"a">> := {value, <<"b">>}}} = g_validators:parse(braces, "{a:b}"),
    true = g_validators:match(braces, "{abc:123}"),
    %% Named external -grammar_file(name, "path.kg").
    ok = file:write_file("g/ext_num.kg", <<"num <- N:<[0-9]{2,4}> => binary_to_integer(N) ;\n">>),
    ExtSrc = "-module(g_ext_named).\n-grammar_file(nums, \"ext_num.kg\").\n",
    {ok, ExtErl} = kylix_ks:string(ExtSrc, "g/g_ext_named.ks"),
    ok = file:write_file("g/g_ext_named.erl", ExtErl),
    {ok, g_ext_named, ExtBeam} = compile:file("g/g_ext_named.erl", [binary, return_errors]),
    {module, g_ext_named} = code:load_binary(g_ext_named, "g_ext_named", ExtBeam),
    {ok, 42} = g_ext_named:parse(nums, "42"),
    true = g_ext_named:match(nums, "1234"),
    false = g_ext_named:match(nums, "12345"),
    %% Unknown grammar / rule / badarg raise exceptions distinct from false
    {'EXIT', {{unknown_grammar, nope}, _}} = (catch g_validators:match(nope, "x")),
    {'EXIT', {{unknown_rule, email, nope}, _}} = (catch g_validators:match(email, nope, "x")),
    {'EXIT', {badarg, _}} = (catch g_validators:match(email, 123)), ok;
test(match_isolation) ->
    %% match/2,3 must NEVER execute semantic actions (even ones that throw or send messages)
    Src =
        "-module(g_iso).\n"
        "-grammar(boom, {\n"
        "    top <- A:part+ => begin self() ! ran_top, error(should_not_run) end ;\n"
        "    part <- N:<[0-9]+> => begin self() ! ran_part, binary_to_integer(N) end ;\n"
        "}).\n",
    {ok, Erl} = kylix_ks:string(Src, "g/g_iso.ks"),
    ok = file:write_file("g/g_iso.erl", Erl),
    {ok, g_iso, Beam} = compile:file("g/g_iso.erl", [binary, return_errors]),
    {module, g_iso} = code:load_binary(g_iso, "g_iso", Beam),
    true = g_iso:match(boom, "12345"),
    false = g_iso:match(boom, "123x"),
    receive Msg -> error({action_executed_in_match, Msg}) after 0 -> ok end,
    {'EXIT', {should_not_run, _}} = (catch g_iso:parse(boom, "123")),
    receive ran_part -> ok after 100 -> error(missing_part_msg) end,
    receive ran_top -> ok after 100 -> error(missing_top_msg) end, ok;
test(bounded_repeat) ->
    ok = kylix_grammar:load(g_rep,
        "exact0 <- \"a\"{0} ;\n"
        "exact2 <- <[a-z]{2}> ;\n"
        "range  <- <\"a\"{1,3}> ;\n"
        "atleast <- <\"x\"{2,}> ;\n"
        "greedy <- \"a\"{1,3} \"a\" ;\n"
        "date   <- Y:year \"-\" M:month \"-\" D:day => {Y, M, D} ;\n"
        "year   <- N:<[0-9]{4}> => binary_to_integer(N) ;\n"
        "month  <- N:<[0-9]{2}> => binary_to_integer(N) ;\n"
        "day    <- N:<[0-9]{2}> => binary_to_integer(N) ;\n"),
    {ok, []} = g_rep:parse(exact0, ""),
    {error, _} = g_rep:parse(exact0, "a"),
    {ok, <<"ab">>} = g_rep:parse(exact2, "ab"),
    {error, _} = g_rep:parse(exact2, "a"),
    {error, _} = g_rep:parse(exact2, "abc"),
    {ok, <<"a">>} = g_rep:parse(range, "a"),
    {ok, <<"aaa">>} = g_rep:parse(range, "aaa"),
    {error, _} = g_rep:parse(range, "aaaa"),
    {ok, <<"xxxx">>} = g_rep:parse(atleast, "xxxx"),
    {error, _} = g_rep:parse(atleast, "x"),
    %% Greedy possessive: "a"{1,3} "a" rejects "aaa" and accepts "aaaa"
    {error, _} = g_rep:parse(greedy, "aaa"),
    {ok, _} = g_rep:parse(greedy, "aaaa"),
    {ok, {2026, 12, 30}} = g_rep:parse(date, "2026-12-30"),
    {error, _} = g_rep:parse(date, "26-12-30"),
    %% Invalid repeat bounds
    {error, _} = kylix_grammar:check("a <- \"x\"{3,2} ;"),
    {error, _} = kylix_grammar:check("a <- \"x\"{-1} ;"),
    {error, _} = kylix_grammar:check("a <- (\"x\"?){1,} ;"),
    {error, _} = kylix_grammar:check("a <- (\"x\"?){1,3} ;"),
    ok = kylix_grammar:check("a <- (\"x\"?){0} ;"), ok;
test(calc_dsl) ->
    Src =
        "-module(g_calc).\n"
        "-export([eval/1]).\n"
        "-grammar(arithmetic, {\n"
        "    expr   <- First:term Rest:((Op:addop R:term => {Op, R})*) => fold_ops(First, Rest) ;\n"
        "    term   <- First:factor Rest:((Op:mulop R:factor => {Op, R})*) => fold_ops(First, Rest) ;\n"
        "    factor <- number / \"(\" E:expr \")\" => E ;\n"
        "    number <- N:<[0-9]+> => {number, binary_to_integer(N)} ;\n"
        "    addop  <- <\"+\" / \"-\"> ;\n"
        "    mulop  <- <\"*\" / \"/\"> ;\n"
        "}).\n"
        "-type ast() :: {number, integer()} | {binary(), ast(), ast()}.\n"
        "-spec fold_ops(ast(), [{binary(), ast()}]) -> ast().\n"
        "fold_ops(First, Rest) -> lists:foldl(fun({Op, Right}, Left) -> {Op, Left, Right} end, First, Rest).\n"
        "-spec eval(ast()) -> number().\n"
        "eval({number, N}) -> N;\n"
        "eval({\"+\", A, B}) -> eval(A) + eval(B);\n"
        "eval({\"-\", A, B}) -> eval(A) - eval(B);\n"
        "eval({\"*\", A, B}) -> eval(A) * eval(B);\n"
        "eval({\"/\", A, B}) -> eval(A) / eval(B).\n",
    {ok, Erl} = kylix_ks:string(Src, "g/g_calc.ks"),
    ok = file:write_file("g/g_calc.erl", Erl),
    {ok, g_calc, Beam} = compile:file("g/g_calc.erl", [binary, return_errors]),
    {module, g_calc} = code:load_binary(g_calc, "g_calc", Beam),
    {ok, Ast1} = g_calc:parse(arithmetic, "2+3*4"), 14 = g_calc:eval(Ast1),
    {ok, Ast2} = g_calc:parse(arithmetic, "8-3-2"), 3 = g_calc:eval(Ast2),
    {ok, Ast3} = g_calc:parse(arithmetic, "(2+3)*4"), 20 = g_calc:eval(Ast3),
    false = g_calc:match(arithmetic, "2+"),
    true = g_calc:match(arithmetic, "1/0"), ok;
test(named_errors) ->
    CheckFail = fun(Name, Src) ->
        {ok, Erl} = kylix_ks:string(Src, "g/" ++ Name ++ ".ks"),
        ok = file:write_file("g/" ++ Name ++ ".erl", Erl),
        {error, _, _} = compile:file("g/" ++ Name ++ ".erl", [binary, return_errors])
    end,
    %% Duplicate grammar name
    CheckFail("g_dup", "-module(g_dup).\n-grammar(a, { r <- \"x\" ; }).\n-grammar(a, { r <- \"y\" ; }).\n"),
    %% Cross-grammar rule reference without local declaration
    CheckFail("g_cross", "-module(g_cross).\n-grammar(a, { r1 <- \"x\" ; }).\n-grammar(b, { r2 <- r1 ; }).\n"),
    %% Mixing legacy anonymous and named grammar
    CheckFail("g_mix", "-module(g_mix).\n-grammar(\"r <- \\\"x\\\" ;\").\n-grammar(a, { r <- \"y\" ; }).\n"),
    %% Function name collision
    CheckFail("g_col", "-module(g_col).\n-grammar(a, { r <- \"x\" ; }).\n-spec match(atom(), binary()) -> ok.\nmatch(_, _) -> ok.\n"), ok.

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
