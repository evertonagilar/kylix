%%%-------------------------------------------------------------------
%%% The sources of Kylix, .ks (lib/kylix_ks.ks). Runs on Kylix and on the
%%% official Erlang, with the same results: what is made is common Erlang.
%%%-------------------------------------------------------------------
-module(kylix_ks_test).
-export([run/1]).

%% Root: the folder of Kylix, with files of Erlang that have to stay as they are.
run(Root) ->
    ok = filelib:ensure_dir("ks/x"),
    Tests = [value(E, V) || {E, V} <- values()] ++ [{S, E, mistake(S)} || {S, E} <- mistakes()] ++ whole() ++ lines() ++ native_ast() ++ unchanged(Root),
    [io:format("FAIL ~ts~n  expected ~tp~n  got      ~tp~n", [N, E, G]) || {N, E, G} <- Tests, E =/= G],
    Failed = length([N || {N, E, G} <- Tests, E =/= G]),
    io:format("ks: ~w of ~w passed~n", [length(Tests) - Failed, length(Tests)]),
    halt(min(1, Failed)).

%% The expression has these variables: Name, Age, Price, User (a map), Bad and Html.
values() -> [
    %% Texts
    {"~f\"a {{Name}} b\"", <<"a Zé <b> b"/utf8>>},
    {"~f\"\"", <<>>}, {"~f\"{{Age}}\"", <<"41">>}, {"~f\"{{Age}}{{Age}}\"", <<"4141">>},
    {"~f\"{{Price}} {{ok}} {{\\\"é\\\"}} {{[]}} {{[\\\"a\\\", <<\\\"b\\\">>, $c]}}\"", <<"19.9 ok é  abc"/utf8>>},
    {"~f\"á\\n\\t\\\\ \\\" \\x{E9} } }} { %\"", <<"á\n\t\\ \" é } }} { %"/utf8>>},
    {"~f(a \"{{Age}}\")", <<"a \"41\"">>}, {"~f|{{maps:get(name, User)}}|", <<"Ana">>}, {"~f'{{Age}}'", <<"41">>},
    {"~f\"\"\"\n  a {{Age}}\n    \"b\"\n  \"\"\"", <<"a 41\n  \"b\"">>},
    %% Interpolated multiline strings for scripts, YAML, SQL, HTML (#177)
    {"~f\"\"\"\n    #!/usr/bin/env {{ok}}\n    %%! -noinput -pa /tmp/{{Age}}\n    main(Args) -> kutils:start(Args).\n\n    \"\"\"", <<"#!/usr/bin/env ok\n%%! -noinput -pa /tmp/41\nmain(Args) -> kutils:start(Args).\n">>},
    {"~f\"\"\"\n  name: {{User.name}}\n  city: \"{{User.city.name}}\"\n  age: {{Age}}\n  \"\"\"", <<"name: Ana\ncity: \"Rio\"\nage: 41">>},
    {"~f\"\"\"\n  SELECT id, \"{{User.name}}\"\n  FROM users\n  WHERE age >= {{Age}}\n  \"\"\"", <<"SELECT id, \"Ana\"\nFROM users\nWHERE age >= 41">>},
    {"~h\"\"\"\n  <div class=\"card\">\n    <h1>{{Name}}</h1>\n  </div>\n  \"\"\"", {safe, <<"<div class=\"card\">\n  <h1>Zé &lt;b&gt;</h1>\n</div>"/utf8>>}},
    {"~f\"a\n{{Age}}\n\"", <<"a\n41\n">>},
    %% Where an expression ends
    {"~f\"{{map_size(#{a => #{b => 1}})}}\"", <<"1">>}, {"~f\"{{ element(1, {a, {b}}) }}\"", <<"a">>}, {"~f\"{{\\\"}}\\\"}}\"", <<"}}">>}, {"~f\"{{\\\"{{\\\"}}\"", <<"{{">>},
    {"~f\"{{case Age of 41 -> ~f|n {{Age}}|; _ -> no end}}\"", <<"n 41">>}, {"~f\"{{begin X1 = Age, X1 end}}\"", <<"41">>},
    {"~f\"{{?NUM + 1}} {{?NAMED(Age)}}\"", <<"8 <41>">>}, {"~f\"{\\\"a\\\":{\\\"b\\\":{{Age}}}}\"", <<"{\"a\":{\"b\":41}}">>},
    %% Formats
    {"~f\"{{Price:.2f}} {{Age:.1f}} {{-Price:.0f}}\"", <<"19.90 41.0 -20">>}, {"~f\"{{Age:05d}} {{-Age:05d}} {{Age:01d}}\"", <<"00041 -0041 41">>},
    {"~f\"{{255:X}} {{255:x}} {{255:04X}} {{-255:06x}} {{5:b}} {{5:08b}}\"", <<"FF ff 00FF -000ff 101 00000101">>},
    {"~f\"[{{Name:<9}}] [{{Name:>9}}] [{{Name:<2}}] [{{Price:>8.2f}}] [{{Age:<4X}}]\"", <<"[Zé <b>   ] [   Zé <b>] [Zé <b>] [   19.90] [29  ]"/utf8>>},
    {"~f\"{{ {a, \\\"b\\\", <<1>>}:p}} {{User.city:p}}\"", iolist_to_binary(io_lib:format("~tp ~tp", [{a, <<"b">>, <<1>>}, #{name => <<"Rio">>}]))}, {"~f\"{{maps:size(User):03d}} {{lists:max([1, 2])}}\"", <<"005 2">>},
    %% What has no text
    {"~f\"{{#{}}}\"", error}, {"~f\"{{{a, 1}}}\"", error}, {"~f\"{{self()}}\"", error}, {"~f\"{{Html}}\"", error}, {"~f\"{{[16#D800]}}\"", badarg}, {"~f\"{{[[<<255>>]]}}\"", badarg},
    %% HTML
    {"~h|<p class=\"x\">{{Name}}</p>|", {safe, <<"<p class=\"x\">Zé &lt;b&gt;</p>"/utf8>>}}, {"~h|{{Html}}{{Age}} {{Price}}|", {safe, <<"<i>41 19.9">>}},
    {"~h|{{Bad}}|", {safe, <<"&lt;script&gt;&quot;&#39;&amp;">>}}, {"~h|{{binary_to_list(Bad)}}{{'<'}}|", {safe, <<"&lt;script&gt;&quot;&#39;&amp;&lt;">>}},
    {"~h|<ul>{{[~h(<li>{{I}}</li>) \\|\\| I <- [1, \"<\"]]}}</ul>{{[]}}|", {safe, <<"<ul><li>1</li><li>&lt;</li></ul>">>}},
    {"~h|{{Bad:<20}}{{ {'<'}:p}}{{Price:.2f}}|", {safe, <<"&lt;script&gt;&quot;&#39;&amp;         {&#39;&lt;&#39;}19.90">>}},
    {"~h|{{ {safe, [\"<\", <<\"b\">>]} }}|", {safe, <<"<b">>}}, {"~h|{{#{}}}|", error},
    %% Fields
    {"User.name", <<"Ana">>}, {"User.city.name", <<"Rio">>}, {"User.'end'", 1}, {"User.end", 1}, {"User.name =:= \"Ana\"", true}, {"{User.end, User.city.name}", {1, <<"Rio">>}},
    {"User.city#{name := 1}", #{name => 1}}, {"(User.f)(User.end)", 2}, {"(User.m):to_list(a)", error}, {"(User.m):max([1, 2])", 2},
    {"User.nothing", {badkey, nothing}}, {"?USER.name", <<"Ana">>}, {"if User.end =:= 1 -> yes; true -> no end", yes},
    {"(fun(R) -> {R#?REC.b, R#rec.b} end)({rec, 1, 2})", {2, 2}},
    {"[X.a || X <- [#{a => 1}, #{a => 2}]]", [1, 2]},
    %% Operators
    {"{Age === 41, Age !== 41.0, Age != 41, 1 != 1.0, Age===41, Age!=1}", {true, true, false, true, true, true}},
    %% Keys that are texts, and what may not be there
    {"Json.\"nome\"", <<"Zé"/utf8>>}, {"Json.\"end\".\"cep é\"", 70}, {"Json.\"x\"", {badkey, <<"x">>}},
    {"User.port ?? 8080", 8080}, {"User.end ?? 8080", 1}, {"Json.\"nada\" ?? \"d\"", <<"d">>}, {"undefined ?? a ?? b", a}, {"{undefined ?? undefined ?? -1, null ?? []}", {-1, []}},
    {"User.x ?? 2 + User.end ?? 5 * 10", 12}, {"User.end ?? error(no)", 1}, {"catch User.x ?? throw(no)", no}, {"User.x ?? User.end", 1}, {"User.x ?? fun() -> 1 end =:= 1", false}, {"{(User.x ?? fun erlang:abs/1)(-3), (User.x ?? fun twice/1)(4), length([User.x ?? fun ?MODULE:f/0, 1])}", {3, 8, 2}},
    {"User?.city?.name", <<"Rio">>}, {"User?.town?.name", undefined}, {"User?.town?.name ?? ~f\"{{Age}}\"", <<"41">>}, {"Json?.\"nada\"?.\"x\"", undefined}, {"User?.end?.x", {badmap, 1}}, {"(User.city).name", <<"Rio">>},
    {"maps:get(city, User).name", <<"Rio">>}, {"#{a => #{b => 3}}.a.b", 3}, {"User.city.name?.x ?? 1", {badmap, <<"Rio">>}},
    %% Indexed access (#172)
    {"User[name]", <<"Ana">>}, {"User[city][name]", <<"Rio">>}, {"Json[\"nome\"]", <<"Zé"/utf8>>},
    {"[10, 20, 30][2]", 20}, {"[[1, 2], [3, 4]][2][1]", 3}, {"{a, b, c}[2]", b}, {"\"abc\"[1]", $b},
    {"User[missing] ?? 0", 0}, {"User['end'] ?? 0", 1}, {"[10, 20][5] ?? 99", 99}, {"[10, 20][0] ?? 99", 99},
    {"{a, b}[5] ?? none", none}, {"\"ab\"[5] ?? -1", -1},
    {"User?[city]?[name]", <<"Rio">>}, {"User?[town]?[name]", undefined}, {"User?[town]?[name] ?? \"none\"", <<"none">>},
    {"[10, 20]?[2]", 20}, {"[10, 20]?[9]", undefined}, {"undefined?[1] ?? ok", ok},
    {"User[missing]", {badkey, missing}}, {"\"ab\"[9]", badarg},
    {"begin K = name, User[K] end", <<"Ana">>},
    {"begin put(ix, 0), F = fun() -> put(ix, get(ix) + 1), [10, 20] end, {F()[2], get(ix)} end", {20, 1}},
    {"begin put(ix2, 0), F = fun() -> put(ix2, get(ix2) + 1), #{a => 1} end, {F()[b] ?? 7, get(ix2)} end", {7, 1}},
    {"if #{a => 5}[a] =:= 5 -> yes; true -> no end", yes},
    {"if {10, 20}[2] =:= 20 -> yes; true -> no end", yes},
    %% Match with else (#173)
    {"begin {ok, V} = {ok, 42} else {error, _} -> 0, V + 1 end", 43},
    {"begin {ok, V} = {error, boom} else {error, Why} -> {failed, Why}, V + 1 end", {failed, boom}},
    {"begin {ok, V} = {ok, 7} else _ -> 0 end", {ok, 7}},
    {"begin {ok, V} = {error, no} else {error, R} -> R end", no},
    {"begin {ok, V} = {error, enoent} else { {error, enoent} -> missing; {error, R} -> R }, V end", missing},
    {"begin {ok, V} = {error, eacces} else { {error, enoent} -> missing; {error, R} -> {other, R} }, V end", {other, eacces}},
    {"begin {ok, V} = {error, 5} else {error, N} when N > 3 -> big, V end", big},
    {"begin {ok, V} = unexpected else {error, R} -> R, V end", error},
    {"begin put(me_n, 0), F = fun() -> put(me_n, get(me_n) + 1), {ok, 9} end, {ok, V} = F() else _ -> 0, {V, get(me_n)} end", {9, 1}},
    {"begin put(me_d, []), R = (fun() -> defer put(me_d, [outer | get(me_d)]), {ok, X} = {error, stop} else {error, W} -> W, defer put(me_d, [inner | get(me_d)]), X end)(), {R, get(me_d)} end", {stop, [outer]}},
    {"begin put(me_d2, []), R = (fun() -> defer put(me_d2, [outer | get(me_d2)]), {ok, X} = {ok, 10} else _ -> 0, defer put(me_d2, [inner | get(me_d2)]), X * 2 end)(), {R, get(me_d2)} end", {20, [outer, inner]}},
    {"maybe {ok, X} ?= {ok, 5}, Y = X + 1 else {error, E} -> E end", 6},
    {"maybe {ok, X} ?= {error, bad}, Y = X + 1 else {error, E} -> {caught, E} end", {caught, bad}},
    %% Implicit field bindings in map & record patterns (#176)
    {"begin #{City} = User, City.name end", <<"Rio">>},
    {"case #{first_name => \"Ada\", years => 36, user_id => 7} of #{FirstName, Years, UserID} when Years >= 18 -> {FirstName, UserID} end", {<<"Ada">>, 7}},
    {"begin #{City, name := N} = User, {N, City.name} end", {<<"Ana">>, <<"Rio">>}},
    {"begin #{Name, Age} = #{name => Name, age => Age}, {Name, Age} end", {<<"Zé <b>"/utf8>>, 41}},
    {"[from #{Title, Score} in [#{title => a, score => 1}, #{title => b, score => 2}] where Score > 1 select Title]", [b]},
    {"#{a, b} =:= #{a => [], b => []}", true},
    %% Native generators (for/yield) and lazy queries integrated with kylix_stream (#178)
    {"begin {ok, L} = kylix_stream:to_list((for N in 1..1000000 do yield N * 2 end) ++ [{take, 4}]), L end", [2, 4, 6, 8]},
    {"begin {ok, L} = kylix_stream:to_list(for N in 1..<5 do yield N end), L end", [1, 2, 3, 4]},
    {"begin {ok, L} = kylix_stream:to_list(for X in [1, 2, 3] do case X > 1 of true -> yield X, yield X * 10; false -> ok end end), L end", [2, 20, 3, 30]},
    {"begin {ok, L} = kylix_stream:to_list(lazy from N in 1..1000000 where N rem 2 === 0 offset 1 limit 3 select N * 10), L end", [40, 60, 80]},
    {"begin {ok, L} = kylix_stream:to_list(lazy from X in 1..2 from Y in [a, b] select {X, Y}), L end", [{1, a}, {1, b}, {2, a}, {2, b}]},
    {"begin {ok, L} = kylix_stream:to_list([lazy from X in 1..2, Y in [a, b] select {X, Y}]), L end", [{1, a}, {1, b}, {2, a}, {2, b}]},
    {"begin Inf = {unfold, N -> {N, N + 1}, 10}, {ok, L} = kylix_stream:to_list(lazy from X in Inf where X rem 3 === 0 limit 3 select X), L end", [12, 15, 18]},
    {"begin {ok, L} = kylix_stream:to_list([lazy from X in [1, 2, 3, 4] let Y = X * X where Y > 4 select Y]), L end", [9, 16]},
    {"begin P = \"/tmp/kylix_lazy_178.txt\", ok = file:write_file(P, \"ok 1\\nERROR a\\nok 2\\nERROR b\\n\"), {ok, L} = kylix_stream:to_list(lazy from Line in file:lines(P) where Line.contains(\"ERROR\") select Line), file:delete(P), L end", [<<"ERROR a">>, <<"ERROR b">>]},
    {"{for, yield, lazy}", {for, yield, lazy}},
    %% Simplified binary construction & binary query projections (#179)
    {"binary {}", <<>>},
    {"binary { \"hi\", $\s, 65, [66, <<\"!\">>] }", <<"hi AB!">>},
    {"binary { from C in \"ab\\tc\".bytes() select C === $\\t ? \"^I\" : <<C>> }", <<"ab^Ic">>},
    {"binary { from C in <<>>.bytes() select <<C>> }", <<>>},
    {"binary { from X in [65, \"bc\", [68, <<\"ef\">>]] select X }", <<"AbcDef">>},
    {"\"AB\".bytes()", [65, 66]},
    {"binary { 256 }", error},
    {"binary { -1 }", error},
    {"binary { atom }", error},
    {"byte_size(binary { from C in binary:copy(<<\"x\">>, 10000).bytes() select <<(C - 32)>> })", 10000},
    %% Functions
    {"lists:map(X -> X * 2, [1, 2])", [2, 4]}, {"lists:foldl((X, Acc) -> X + Acc, 0, [1, 2])", 3}, {"lists:map({K, V} -> {V, K}, [{a, 1}])", [{1, a}]}, {"(() -> 7)()", 7},
    {"(X -> Y -> X + Y)", function}, {"((X -> Y -> X + Y)(1))(2)", 3}, {"(#{f => X -> X + 1}.f)(1)", 2}, {"[X -> X, 2].size()", 2},
    {"lists:map(X -> case X of 1 -> one; Y when Y > 1, X > 1 -> many end, [1, 2])", [one, many]}, {"lists:map(fun(X) -> X end, [1])", [1]}, {"lists:map(_ -> 0, [1, 2])", [0, 0]},
    {"element(1, case Age of Z when Z > 1, Age -> {1, Z}; _ -> {2, 2} end)", 2}, {"?CLAUSE(Age)", ok},
    %% Value.function()
    {"[3, 1, 2].sort().reverse().map(X -> X * 10)", [30, 20, 10]}, {"[1, 2, 3, 4].filter(X -> X rem 2 === 0).sum()", 6}, {"\"  Ana@X.com \".trim().lower()", <<"ana@x.com">>},
    {"#{a => 1, b => 2}.map((_, V) -> V + 1).values().sort()", [2, 3]}, {"[1, 2].fold(10, (X, Acc) -> X + Acc)", 13}, {"(fun(F, G, H) -> F(1) + G(2, 3) + H({4}) end)(X -> X, (X, Y) -> X * Y, {X} -> X)", 11}, {"[a, 1, \"é\", \"x\"].join(\", \")", <<"a, 1, é, x"/utf8>>},
    {"Age.twice().twice()", 164}, {"Age.plus(1)", 42}, {"Age.m:max(1)", error}, {"[1, 2].lists:map(X -> X + 1)", [2, 3]}, {"\" a \".string:trim()", <<"a">>}, {"User.maps:get('end', 0)", {badmap, 'end'}},
    {"(120).clamp(0, 100).to_binary()", <<"100">>}, {"User.city.name.upper()", <<"RIO">>}, {"(1 + 2).is_odd()", true}, {"{[1, 2].contains(2), \"abc\".contains(\"d\")}", {true, false}},
    {"{[1].size(), #{}.size(), \"é\".size(), \"é\".length(), {a}.size()}", {1, 0, 2, 1, 1}}, {"[].first() ?? none", none}, {"[1, 2, 3].take(2).last()", 2}, {"[1, 2, 3].drop(5)", []}, {"[{1, b}, {2, a}].sort_by({_, X} -> X)", [{2, a}, {1, b}]},
    {"[1, 2, 3].group_by(X -> X.is_odd())", #{true => [1, 3], false => [2]}}, {"[1, 2, 3].find(X -> X > 1)", 2}, {"\"a,b\".split(\",\")", [<<"a">>, <<"b">>]}, {"[1, #{'__type__' => x, a => null}].to_json().from_json()", [1, #{<<"a">> => null}]}, {"\"a.b.c\".replace(\".\", \"/\")", <<"a/b/c">>},
    {"{\"a, b\".split(\", \"), \"a.b\".replace(\".\", \"/\"), \"abc\".starts_with(\"ab\"), \"abc\".ends_with(\"bc\"), \"ab\".starts_with(\"abc\")}", {[<<"a">>, <<"b">>], <<"a/b">>, true, true, false}},
    %% Chains, that are one loop
    {"(1..6).filter(X -> X rem 2 === 0).map(X -> X * 2).sum()", 24}, {"(1..3).map(X -> X + 1).map(X -> X * X).map(Z -> {Z, Age})", [{4, 41}, {9, 41}, {16, 41}]},
    {"(1..4).filter(X -> X > 1).map(Y -> Y * Age).filter(X -> X < 160)", [82, 123]}, {"(1..3).map(X -> [X, X].map(Y -> Y * X)).map(P -> P.sum())", [2, 8, 18]},
    {"(1..4).filter(X -> X > 1).map(Y -> ~f\"{{Y}}\").map(S -> S.size()).sum()", 3}, {"(1..3).filter(I -> I > 1).map(J -> ~f\"I{{J}}\")", [<<"I2">>, <<"I3">>]},
    %% In each one the effects are done for all the elements, as they are written.
    {"begin put(l, []), P = fun(X) -> put(l, [X | get(l)]), X end, (1..2).map(X -> P(X)).map(X -> P(X * 10)), lists:reverse(get(l)) end", [1, 2, 10, 20]},
    {"begin put(l, []), P = fun(X) -> put(l, [X | get(l)]), X end, (1..2).map(X -> P(X)).map(X -> X * 10).filter(Y -> P(Y) > 10), lists:reverse(get(l)) end", [1, 2, 10, 20]},
    %% A filter that fails is no false, and one of another type is an error.
    {"[a].filter(X -> X + 1 > 2)", badarith}, {"[1].filter(X -> X + 1).map(X -> X)", error}, {"[1, 2, 3].map(X -> X > 1 ? a : b).filter(X -> X === a).size()", 2},
    {"(1..5)\n  .filter(X -> X > 2) % one\n  .map(X ->\n     X * 3)\n  .map(Y -> Y - 1)\n  .sum()", 33}, {"(1..3).map(_ -> 0).map(X -> X + 1)", [1, 1, 1]},
    {"[from B in [<<255, \"a,b\">>] select {B.split(\",\"), B.replace(\",\", \";\"), B.starts_with(<<255>>), B.ends_with(\"b\")}]", [{[<<255, "a">>, <<"b">>], <<255, "a;b">>, true, true}]},
    {"{\"12\".to_integer(), \"1\".to_float(), \"1.5\".to_float(), Age.to_binary()}", {12, 1.0, 1.5, <<"41">>}}, {"{\"abc\".starts_with(\"ab\"), \"abc\".ends_with(\"bc\"), \"abc\".ends_with(\"xabc\")}", {true, true, false}},
    {"User.city.put(name, 1).merge(#{b => 2}).without([name])", #{b => 2}}, {"(3).times(I -> I * I)", [1, 4, 9]}, {"Age.trim()", error}, {"~f\"{{[1, 2].map(X -> X * 2).sum():03d}} {{User.x ?? 5}}\"", <<"006 5">>},
    {"[1, 2]\n        .map(X -> X + 1) % one\n        .sum()", 5}, {"{User.city.name, User.end}.size()", 2}, {"if Age.is_odd() =:= true -> 1 end", {error, "ks/ks_case.ks", {30, 8}}},
    %% Queries
    {"[from X in [1, 2, 3] where X > 1 select X * 2]", [4, 6]}, {"[from X in [1, 2], Y in [a, b] select {X, Y}]", [{1, a}, {1, b}, {2, a}, {2, b}]}, {"[from X in [1, 2] from Y in [a] select {X, Y}]", [{1, a}, {2, a}]},
    {"[from P in People\n      where P.age > 1\n      let N = P.name\n      orderby P.age desc, N\n      limit 2\n      select N]", [<<"c">>, <<"a">>]},
    {"[from P in People orderby P.age desc, P.name desc select P.name]", [<<"c">>, <<"b">>, <<"a">>, <<"d">>]}, {"[from X in [3, 1, 2] orderby X offset 1 limit 1 select X]", [2]}, {"[from X in [1, 2, 3] offset 5 select X]", []},
    {"#{from P in People\n      groupby P.age\n      select P.name}", #{1 => [<<"d">>], 2 => [<<"a">>, <<"b">>], 3 => [<<"c">>]}}, {"#{from P in People orderby P.name desc groupby P.age select P.name}", #{1 => [<<"d">>], 2 => [<<"b">>, <<"a">>], 3 => [<<"c">>]}},
    {"#{from K => V in #{a => 1, b => 2} where V > 1 select K => V * 2}", #{b => 4}}, {"#{from X in [1, 2]\n select X => X.is_odd()}", #{1 => true, 2 => false}}, {"#{from X in [1, 2, 3] orderby X desc limit 2 select X => ok}", #{2 => ok, 3 => ok}}, {"[from K => _ in #{a => 1} select K]", [a]},
    {"<<from <<C>> in \"abC\" where C >= $a select <<(C - 32)>>>>", <<"AB">>}, {"<<from X in [1, 2]\n select <<X:16>>>>", <<0, 1, 0, 2>>}, {"[from <<C:4>> in <<16#12>> select C]", [1, 2]}, {"<<from X in [3, 1, 2] orderby X limit 2 select <<X>>>>", <<1, 2>>},
    {"[from X in [1, 2] select [from Y in [X, X + 1] select Y].sum()]", [3, 5]}, {"[from, bar]", [from, bar]}, {"[from {select, limit} in [{select, limit}] select limit]", [limit]}, {"[from X in [#{select => 1}] select X.select]", [1]},
    {"[from {K, V} in ets(Table) where K === b select V]", [2]}, {"[from {K, V} in ets(Table) where V >= 2 andalso K !== c select K]", [b]}, {"[from {K, _} in ets(Table) orderby K desc select K]", [c, b, a]}, {"[from {a, V} in ets(Table) select V]", [1]},
    {"[from N in [3, 1], {K, V} in ets(Table) where V === N select K]", [c, a]}, {"[from {K, V} in ets(Table) where K === a orelse V === 3 orderby K select K]", [a, c]}, {"[from {K, V} in ets(Table) where V === K select V]", []}, {"[from Row in ets(Table) where Row === {a, 1} select Row]", [{a, 1}]},
    {"[from {K, V} in ets(Table) where not K === a andalso V < 3 select K]", []}, {"[from {_, <<_, R/binary>>} in ets(Table) select R]", []},
    {"begin ets:insert(Table, {{x, 1}, 9}), [from {K, V} in ets(Table) where K === {x, 1} select V] end", [9]}, {"[from {K, V} in ets(Table) where {K, V} === {a, 1}, K !== {V, [1]} select V]", [1]},
    %% Ranges and in
    {"{1..4, 1..<4, 4..1, 1..1, 1..<1, 0..Age - 38, -1..1}", {[1, 2, 3, 4], [1, 2, 3], [], [1], [], [0, 1, 2, 3], [-1, 0, 1]}},
    {"(1..3).map(X -> X * 2)", [2, 4, 6]}, {"[N * N || N <- 1..3]", [1, 4, 9]}, {"[from N in 1..10 where N.is_even() select N * N]", [4, 16, 36, 64, 100]},
    {"{Age in 1..41, Age in 1..<41, 40.5 in 40..41, a in 1..2, Age not in 1..2, Age not in (40..50), Age in(40..50)}", {true, false, true, false, true, false, true}},
    {"[from X in [1, 2, 2.5, 3, 4] where X not in 2..3, X not in 4..<5 select X]", [1]}, {"case Age of N when N not in 1..9, N not in 60..<70, N not in [40, 42], N not in [] -> yes; _ -> no end", yes},
    {"{twice(2) in 1..4, twice(2) in 1..<4, twice(2) not in 1..4, Age + 1 in 42..42, not Age in 1..2}", {true, false, false, true, true}},
    {"{b in [a, b], c in [a, b], c not in [a, b], twice(2) in [4], Age in [twice(1), 41], Age in [], 1.0 in [1], -1 in [-1, 1]}", {true, false, true, true, true, false, false, true}},
    {"{name in User, x in User, x not in User, \"scr\" in Bad, \"x\" not in Bad, 2 in [1, 2] ++ [3], \"b\" in \"abc\", \"z\" in \"abc\"}", {true, false, true, true, true, true, true, false}},
    {"{is_function(fun in/1), [from F in [fun select/1] select F(1)]}", {true, [1]}}, {"{(in), in, User.x ?? in, #{in => 1}.in, [in, out]}", {in, in, in, 1, [in, out]}},
    {"b in [a, b] andalso Age in 1..50 orelse error(no)", true}, {"b in [a] or c in [c]", true}, {"case Age in [41] of true -> 1; false -> 2 end", 1},
    {"if Age in 1..2 -> a; Age in [7, 41] -> b; true -> c end", b}, {"case Name of _ when User.'end' in 1..2, a not in [b, c] -> yes; _ -> no end", yes},
    {"(fun(C) when C in [$a, $e, $i, $o, $u]; C in #{$x, $y} -> true; (_) -> false end)($y)", true}, {"case 3 of X when X + 1 in [2, 4] -> X end", 3}, {"case 3 of X when X in [] -> X; _ -> no end", no},
    {"{?NEAR(2), ?NEAR(9), ?SIGN(-2)}", {true, false, minus}},
    {"[from P in People where P.age in 2..3 orderby P.name select P.name]", [<<"a">>, <<"b">>, <<"c">>]}, {"[from X in [a, b], Y in 1..2 where X not in [b] let Z = {X, Y} select Z]", [{a, 1}, {a, 2}]},
    {"begin ets:insert(Table, {<<\"k\">>, 7}), [from {K, V} in ets(Table) where K === \"k\" select V] end", [7]},
    {"[from {K, V} in ets(Table) where K in [a, c] andalso V in 1..2 select K]", [a]}, {"[from {K, V} in ets(Table) where K === a ? true : V === 3 select K]", [a, c]},
    %% Cond ? A : B
    {"Age > 40 ? old : young", old}, {"{Age > 50 ? a : Age > 40 ? b : c, true ? false ? 1 : 2 : 3}", {b, 2}}, {"X = Age === 41 ? 1 : 2, X", 1}, {"twice(Age != 41 ? 1 : 2)", 4},
    {"User?.x ?? 0 > 1 ? a : b", b}, {"Age in [41] ? error : ok", error}, {"false ? error(no) : length([1])", 1}, {"true ? erlang:abs(-1) : lists:max([2])", 1}, {"1 ? a : b", error},
    {"lists:map(X -> X > 1 ? big : small, [1, 2])", [small, big]}, {"#{a => true ? 1 : 2, b => [false ? 1 : 2]}", #{a => 1, b => [2]}}, {"true ? ?NUM : ?NUM + 1", 7}, {"iolist_to_binary([\"a\", ?TEXT])", <<"ab">>},
    {"Age > 1\n ? {a,\n 1}\n : b", {a, 1}}, {"~f|{{Age > 1 ? \"s\" : \"\"}} {{(Age > 1 ? 1 : 2):.1f}} {{Age > 1 ? #{a => #{}}.size() : 0}}|", <<"s 1.0 1">>}, {"~f\"{{Age > 1 ? 1.5 : 2:.2f}} {{Age > 1 ? a : Name:p}} {{Age in [41]}}\"", <<"1.50 a true">>},
    %% Sets
    {"#{a, b}", #{a => [], b => []}}, {"{#{a, twice(1)} =:= sets:from_list([a, 2]), #{X || X <- [1, 1]}, #{ {a, b} }, #{#{a}}}", {true, #{1 => []}, #{{a, b} => []}, #{#{a => []} => []}}},
    {"{a in #{a, b}, twice(1) in #{a, 2}, #{a, b}.size(), #{a, b}.keys().sort()}", {true, true, 2, [a, b]}}, {"{#{a, b}.union(#{c}), #{a, b}.intersect(#{b, c}), #{a, b}.diff(#{b}), #{a}.add(b), #{a, b}.remove(a)}", {#{a => [], b => [], c => []}, #{b => []}, #{a => []}, #{a => [], b => []}, #{b => []}}},
    {"{#{a}.is_subset(#{a, b}), #{a, c}.is_subset(#{a, b}), #{}}", {true, false, #{}}}, {"#{?PAIRS}", #{a => 1, b => 2}},
    %% More functions
    {"{[1, undefined, 2, null].compact(), [a, b, a].tally(), [1, 2, 3, 4, 5].chunk(2), [1, 2].chunk(2), [].chunk(3)}", {[1, 2], #{a => 2, b => 1}, [[1, 2], [3, 4], [5]], [[1, 2]], []}}, {"[1].chunk(0)", badarg},
    {"{[1, 2].tap(L -> put(tap, L)).sum(), get(tap), (3).then(X -> X + 1), User.then(U -> U.end)}", {3, [1, 2], 4, 1}},
    {"{[3, 1, 2].min_by(X -> -X), [{a, 2}, {b, 2}, {c, 1}].max_by({_, V} -> V), [].min_by(X -> X), [1, 2, 3].count(X -> X > 1), [b, a, b].to_set()}", {3, {a, 2}, undefined, 2, #{a => [], b => []}}},
    {"{\"abc\".any(C -> C === $b), \"abc\".all(C -> C > $a), <<>>.any(_ -> true), <<>>.all(_ -> false), (<<1:3>>).any(_ -> true)}", error}, {"{\"abc\".any(C -> C === $b), \"abc\".all(C -> C > $a), \"\".any(_ -> true), \"\".all(_ -> false)}", {true, false, false, true}},
    {"{[1, 2, 3].drop(1), [1].drop(0), [].drop(2), #{}.is_subset(#{}), #{a}.is_subset(#{}), #{a, b}.is_subset(#{a, c, d}), (1..5).filter(X -> X > 3).size()}", {[2, 3], [1], [], true, false, false, 2}}, {"[1].drop(-1)", error}, {"[1].drop(a)", error},
    {"{[a, b, c].lists:keysort(1).size(), [{2, a}, {1, b}].lists:keysort(1), #{a => 1}.maps:get(a), [1].lists:foldl((X, A) -> X + A, 2)}", badarg}, {"{[{2, a}, {1, b}].lists:keysort(1), #{a => 1}.maps:get(a), [1].lists:foldl((X, A) -> X + A, 2)}", {[{1, b}, {2, a}], 1, 3}},
    %% A function that is written there has names of its own
    {"begin X = 5, {(3).then(X -> X + 1), X, (3).tap(X -> put(tap, X)), get(tap)} end", {4, 5, 3, 3}}, {"(3).then({A, _} -> A)", error}, {"[1, 2]\n  .then(L -> L.sum())", 3},
    {"{User.x ?? Age + 1, User.x ?? twice(4), (User.x ?? twice(4)).size() ?? 1}", error}, {"{User.x ?? twice(4), User.end ?? twice(4), Json.\"nada\" ?? twice(1), User.x ?? User.y ?? twice(3), twice(User.x ?? twice(2)) + 1}", {8, 1, 2, 6, 9}},
    {"{User.x ?? begin Y1 = 2, Y1 end, User.x ?? begin Y2 = 3, Y2 end}", {2, 3}}, {"{?PORT(User), ?PORT(Json)}", {82, 82}}, {"lists:map(U -> U.x ?? twice(1), [User, #{x => 9}])", [2, 9]},
    %% UTF-8 strings by default, adjacent strings, triple quotes, bitstrings, and ~r regex (#153 Stage 1)
    {"{\"\", \"Olá\", \"a\" \"b\", \"x\"\n  \"y\", \"\"\"\n  hi\n  é\n  \"\"\"}", {<<>>, <<"Olá"/utf8>>, <<"ab">>, <<"xy">>, <<"hi\né"/utf8>>}},
    {"{<<\"abc\">>, <<\"FOR1\", 1:8, \"BEAM\">>, <<(byte_size(\"abc\")):8>>, << <<C>> || <<C>> <= \"ab\" >>}", {<<"abc">>, <<"FOR1", 1, "BEAM">>, <<3>>, <<"ab">>}},
    {"{~r\"^\\d+$\", ~r\"abc\"im, ~r|\"hi\"|}", {{regex, <<"^\\d+$">>, [unicode, ucp]}, {regex, <<"abc">>, [unicode, ucp, caseless, multiline]}, {regex, <<"\"hi\"">>, [unicode, ucp]}}},
    {"begin {regex, Pat, Opts} = ~r\"^[a-z]+$\"i, re:run(\"AbC\", Pat, [{capture, none} | Opts]) end", match},
    {"~f\"{{Name}}\".size()", 7}, {"{~f\"{{Age:X}}\", ~f\"{{-Age:b}}\", ~f\"{{Age:02d}}\", ~f\"{{Age + 1:x}}\"}", {<<"29">>, <<"-101001">>, <<"41">>, <<"2a">>}}, {"~f\"{{Name:X}}\"", badarg},
    %% The limit ends the search, and sorts are stable
    {"begin put(n, 0), {[from X in 1..100 where put(n, X) !== a, X.is_even() offset 1 limit 2 select X], get(n), length([K || {{T, _}, _} = K <- get(), T =:= element(1, {'~limit'})])} end", {[4, 6], 6, 0}},
    {"{[from X in [1, 2, 3] limit 0 select X], [from X in [1, 2, 3] limit 9 select X], [from X in 1..3, Y in 1..3 limit 4 select {X, Y}], [from X in [1, 2] limit 1 select [from Y in [X, 7] limit 1 select Y]]}", {[], [1, 2, 3], [{1, 1}, {1, 2}, {1, 3}, {2, 1}], [[1]]}},
    {"[from X in [1, 2, 3] limit -1 select X]", error}, {"[from X in [1, a] limit 1 select X + 1]", [2]}, {"#{from X in 1..10 limit 3 groupby X.is_odd() select X}", #{true => [1, 3], false => [2]}}, {"#{from X in 1..9 limit 2 select X => 0}", #{1 => 0, 2 => 0}},
    {"[from X in [1, 2]\n where X > 0\n limit 1\n select error(a)]", a}, {"catch [from X in [1, 2] limit 1 select throw(X)]", 1},
    {"[from {K, V} in [{b, 1}, {a, 1}, {c, 2}, {a, 2}] orderby V desc select K]", [c, a, b, a]}, {"[from {K, V} in [{b, 1}, {a, 1}, {c, 2}, {a, 2}] orderby K desc, V desc select {K, V}]", [{c, 2}, {b, 1}, {a, 2}, {a, 1}]},
    {"[from {K, V} in [{b, 1}, {a, 1}, {c, 2}, {a, 2}] orderby K, V select {K, V}]", [{a, 1}, {a, 2}, {b, 1}, {c, 2}]}, {"[from {K, V} in [{b, 1}, {a, 1}, {c, 2}, {a, 2}] orderby V desc, K select {K, V}]", [{a, 2}, {c, 2}, {a, 1}, {b, 1}]},
    %% Keys that are texts, in any place of the pattern and of the condition
    {"begin ets:insert(Table, [{<<\"k\">>, 7}, {{x, <<\"é\"/utf8>>}, 8}]), {[from {<<\"k\">>, V} in ets(Table) select V], [from {\"k\", V} in ets(Table) select V], [from {{x, \"é\"}, V} in ets(Table) select V], [from {K, V} in ets(Table) where <<\"k\">> === K select V], [from {K, V} in ets(Table) where {x, \"é\"} === K select V], [from {K, V} in ets(Table) where 2 > V select K]} end", {[7], [7], [8], [7], [8], [a]}},
    %% Changes in a map or record
    {"#{n => 1, s => #{t => 5}}#{n += 2 * 3, s.t -= 1}", #{n => 7, s => #{t => 4}}}, {"begin M = #{a => 2, l => [1], \"k\" => 1, {x, 1} => 3}, M#{a *= M.a + 1, l ++= [2], \"k\" += 1, {x, 1} += 1, z => 0} end", #{a => 6, l => [1, 2], <<"k">> => 2, {x, 1} => 4, z => 0}},
    {"begin M = #{a => #{b => #{c => 1, d => 1}, e => 1}}, M#{a.b.c += 1, a.b.d := 5, a.e := 2, a.f => 3} end", #{a => #{b => #{c => 2, d => 5}, e => 2, f => 3}}},
    {"User#{x += 1}", {badkey, x}}, {"User#{city.name := a, f := 1}.city", #{name => a}}, {"User#{x.y := 1}", {badkey, x}}, {"Age#{x += 1}", {badmap, 41}}, {"begin P = #{id => k}, #{k => 1}#{P.id := 2} end", #{k => 2}},
    {"begin R = #rec{a = 1, b = #{c => 1}}, {R#rec{a += 1}, R#rec{b.c := 7, a = 3}, (R#rec{a -= 1})#rec.a} end", {{rec, 2, #{c => 1}}, {rec, 3, #{c => 7}}, 0}}, {"(User#{city.name := a}).city.name", a},
    {"[{?INC(X), ?INC(X)} || X <- [#{n => 1}]]", [{#{n => 2}, #{n => 2}}]}, {"{?INC(#{n => 1}), ?INC(#{n => 5})}", {#{n => 2}, #{n => 6}}},
    {"User#{'end' += User.city.name === \"Rio\" ? 10 : 20}.'end'", 11}, {"#{n => 3}#{n += 1}.n", 4}, {"[#{n => N}#{n += N} || N <- [1, 2]]", [#{n => 2}, #{n => 4}]},
    {"Json#{\"end\".\"cep é\" := 99}.\"end\".\"cep é\"", 99}, {"Json#{\"end\".\"cep é\" += 1}.\"end\".\"cep é\"", 71}, {"#{a => #{'end' => 2}}#{a.end := 5}.a.end", 5},
    {"#{a => #{b => 1, c => 2}}#{\"k\".\"x\" := 1}", {badkey, <<"k">>}},
    %% Map pattern matching by property paths (#150)
    {"begin #{city.name := C} = User, C end", <<"Rio">>},
    {"begin #{\"end\".\"cep é\" := Cep} = Json, Cep end", 70},
    {"begin #{a.b.c := V} = #{a => #{b => #{c => 9}}}, V end", 9},
    {"begin #{environ.\"kaptain.secure\" := true, environ.\"PATH_INFO\" := P} = #{environ => #{\"kaptain.secure\" => true, \"PATH_INFO\" => \"/v1\"}}, P end", <<"/v1">>},
    {"begin #{\"metadata\".name := N, a.end.after := A} = #{\"metadata\" => #{name => ok}, a => #{'end' => #{'after' => 7}}}, {N, A} end", {ok, 7}},
    {"begin #{a.x := X, b := B, a.y := Y} = #{a => #{x => 1, y => 2}, b => 3}, {X, B, Y} end", {1, 3, 2}},
    {"begin #{a.b.c := C, a.b.d := D, a.e := E} = #{a => #{b => #{c => 1, d => 2}, e => 3}}, {C, D, E} end", {1, 2, 3}},
    {"begin #{city := Whole, city.name := N} = User, {Whole, N} end", {#{name => <<"Rio">>}, <<"Rio">>}},
    {"begin #{city.name := N, city := Whole} = User, {Whole, N} end", {#{name => <<"Rio">>}, <<"Rio">>}},
    {"begin #{\"end\" := EndMap, \"end\".\"cep é\" := Cep} = Json, {EndMap, Cep} end", {#{<<"cep é"/utf8>> => 70}, 70}},
    {"begin #{<<\"end\">> := EndMap, \"end\".\"cep é\" := Cep} = Json, {EndMap, Cep} end", {#{<<"cep é"/utf8>> => 70}, 70}},
    {"begin #{a := #{id := Id} = Sub, a.name := N} = #{a => #{id => 1, name => \"x\"}}, {Id, N, maps:size(Sub)} end", {1, <<"x">>, 2}},
    {"begin #{a.b := \"Ana\", a.b := N} = #{a => #{b => \"Ana\"}}, N end", <<"Ana">>},
    {"begin #{a.b := {X, Y}, a.b := Pair} = #{a => #{b => {1, 2}}}, {X, Y, Pair} end", {1, 2, {1, 2}}},
    {"begin #{a.b := #{}} = #{a => #{b => #{x => 1}}}, ok end", ok},
    {"begin #{a := #{}, a.b := X} = #{a => #{b => 5}}, X end", 5},
    {"begin Expected = \"Rio\", #{city.name := Expected} = User, Expected end", <<"Rio">>},
    {"begin #{city.name := _} = User, ok end", ok},
    {"begin #{city.missing := _} = User, ok end", error},
    {"begin #{name.sub := _} = User, ok end", error},
    {"begin #{city.name := \"SP\"} = User, ok end", error},
    {"case User of #{city.missing := X} -> X; #{name.sub := X} -> X; #{city.name := \"SP\"} -> sp; #{city.name := N} -> N end", <<"Rio">>},
    {"(fun(#{city.name := \"SP\"}) -> sp; (#{city.name := N}) -> N end)(User)", <<"Rio">>},
    {"[#{city => #{name => \"SP\"}}, User].map(#{city.name := N} -> N)", [<<"SP">>, <<"Rio">>]},
    {"[#{city => #{name => \"SP\"}}, User].map((#{city.name := N}) -> N)", [<<"SP">>, <<"Rio">>]},
    {"[{#{a => #{b => 1}}, ok}, {#{a => #{b => 2}}, no}].map({#{a.b := N}, T} -> {N, T})", [{1, ok}, {2, no}]},
    {"begin Nodes = [#{\"metadata\" => #{\"name\" => \"n1\"}, \"status\" => #{\"capacity\" => #{\"cpu\" => \"4\"}}}, #{\"metadata\" => #{\"name\" => \"n2\"}}, #{\"metadata\" => 123, \"status\" => #{\"capacity\" => #{}}}, not_a_map], #{Name => All || #{\"metadata\".\"name\" := Name, \"status\".\"capacity\" := All} <- Nodes} end", #{<<"n1">> => #{<<"cpu">> => <<"4">>}}},
    {"[from #{\"metadata\".\"name\" := Name} in [#{\"metadata\" => #{\"name\" => \"a\"}}, #{\"metadata\" => 1}, #{}, #{\"metadata\" => #{\"name\" => \"b\"}}] select Name]", [<<"a">>, <<"b">>]},
    {"begin Key = #{id => name}, #{Key.id := V} = User, V end", <<"Ana">>},
    {"begin maybe {ok, #{city.name := C}} ?= {ok, User}, C end end", <<"Rio">>},
    %% Semantic string() vs binary() vs charlist() vs erlang:string() (#153 Stage 2)
    {"{\"\" is string(), \"Olá 🚀\" is string(), <<255>> is string(), <<255>> is binary(), <<16#C0, 16#AF>> is string(), <<16#ED, 16#A0, 16#80>> is string(), <<16#C3>> is string(), <<16#F4, 16#90, 16#80, 16#80>> is string(), ~s\"abc\" is string(), ~s\"abc\" is charlist(), ~s\"abc\" is erlang:string()}",
        {true, true, false, true, false, false, false, false, false, true, true}},
    %% The format of OTP is characters (#261)
    {"{lists:flatten(io_lib:format(\"n\x{e3}o ~ts\" \" \x{1F680}~n\", [\"\x{e9}\"])), lists:flatten(io_lib:format(\"ok ~ts\", [\"\x{e9}\"]))}",
        {[$n, 227, $o, 32, 233, 32, 128640, $\n], "ok " ++ [233]}},
    {"{\"abc\" as string(), 42 as string(), ~s\"café\" as string(), \"café\" as charlist(), <<255>> as binary()}",
        {<<"abc">>, <<"42">>, <<"café"/utf8>>, "café", <<255>>}},
    {"<<255>> as string()", error},
    {"<<16#ED, 16#A0, 16#80>> as string()", error},
    %% Sequence patterns, ++, in, and queries on string() (#153 Stage 3: Head & C are 1-codepoint strings!)
    {"begin [H | T] = \"café\", [H2 | T2] = T, {H, H2, T2} end", {<<"c">>, <<"a">>, <<"fé"/utf8>>}},
    {"begin [A, B | Rest] = \"Olá 🚀\", {A, B, Rest} end", {<<"O">>, <<"l">>, <<"á 🚀"/utf8>>}},
    {"begin [A, B] = \"é!\", {A, B} end", {<<"é"/utf8>>, <<"!">>}},
    {"begin H = \"c\", [H | T] = \"café\", T end", <<"afé"/utf8>>},
    {"begin H = \"x\", [H | _] = \"café\", ok end", error},
    {"begin \"Bearer \" ++ Tok = \"Bearer secret\", Tok end", <<"secret">>},
    {"begin {ok, \"http://\" ++ Host} = {ok, \"http://kylix.dev\"}, Host end", <<"kylix.dev">>},
    {"begin S = \"Olá, \" ++ Name ++ \"!\", [H | _] = S, {S, H} end", {<<"Olá, Zé <b>!"/utf8>>, <<"O">>}},
    {"{\"a\" ++ \"b\" ++ \"c\", \"\" ++ Name, Name ++ \"\", [1, 2] ++ [3], [\"a\"] ++ [\"b\"], ~s\"a\" ++ ~s\"b\"}",
        {<<"abc">>, <<"Zé <b>"/utf8>>, <<"Zé <b>"/utf8>>, [1, 2, 3], [<<"a">>, <<"b">>], "ab"}},
    {"{\"é\" in \"café\", $é in \"café\", \"x\" in \"café\", \"x\" not in \"café\", \"🚀\" in \"Olá 🚀\", \"fé\" in \"café\", \"\" in \"café\", \"\" in \"\"}",
        {true, true, false, true, true, true, true, true}},
    {"(fun(C) when C in \"aeiou\" -> vowel; (C) when C not in \"xyz\" -> other; (_) -> xyz end)(\"e\")", vowel},
    {"(fun(C) when C in \"aeiou\" -> vowel; (C) when C not in \"xyz\" -> other; (_) -> xyz end)(\"z\")", xyz},
    {"[from C in \"café 🚀\" select C]", [<<"c">>, <<"a">>, <<"f">>, <<"é"/utf8>>, <<" ">>, <<"🚀"/utf8>>]},
    {"[from C in \"banana\" where C in \"ab\" select C]", [<<"b">>, <<"a">>, <<"a">>, <<"a">>]},
    {"<<from C in \"a b ç\" where C =/= \" \" select <<C/binary>>>>", <<"abç"/utf8>>},
    {"(fun F(\"\") -> 0; F([_ | T]) -> 1 + F(T) end)(\"café 🚀\")", 6},
    {"case \"café\" of \"\" -> empty; [\"c\", \"a\" | R] -> R; _ -> no end", <<"fé"/utf8>>},
    {"[case X of [$.] -> charlist_dot; \".\" -> str_dot end || X <- [[$.], \".\"]]", [charlist_dot, str_dot]},
    %% String API methods & chained inference (#153 Stage 4)
    {"\"  Everton Agilar  \".trim().lower().replace(\" \", \"_\")", <<"everton_agilar">>},
    {"{\"12345\".matches(~r\"^[0-9]+$\"), \"abc\".matches(~r\"^[0-9]+$\"), \"HELLO\".matches(~r\"hello\"i)}", {true, false, true}},
    {"[from N in \" a , , b , c \".split(\",\") where not N.is_blank() select N.trim().upper()]", [<<"A">>, <<"B">>, <<"C">>]},
    {"begin Clean = \"  Olá  \".trim().lower(), [H | T] = Clean, {H, T} end", {<<"o">>, <<"lá"/utf8>>}},
    {"{\"😀\".length(), \"😀\".byte_size(), \"café\".substring(1, 3), \"café\".char_at(3), \"café\".char_at(9), \"café\".to_charlist()}",
        {1, 4, <<"af">>, <<"é"/utf8>>, undefined, "café"}},
    %% Declarative map & set queries (#151)
    {"#{from N in [1, 2, 2, 3] select N}", #{1 => [], 2 => [], 3 => []}},
    {"#{from N in [] select N}", #{}},
    {"#{from N in [] select N => N}", #{}},
    {"#{from N in [1, 2, 3, 4]\n      where N > 1\n      select N rem 2}", #{0 => [], 1 => []}},
    {"#{from {K, V} in [{a, 1}, {b, 2}, {a, 3}] select K => V}", #{a => 3, b => 2}},
    {"#{from {K, V} in [{a, 1}, {b, 2}, {a, 3}]\n      where V > 1\n      select K => V * 10}", #{a => 30, b => 20}},
    {"#{from N in [1, 2] select #{n => N}}", #{#{n => 1} => [], #{n => 2} => []}},
    {"#{from X in 1..10 limit 3 select X rem 2}", #{0 => [], 1 => []}},
    {"#{from X in [1, 2], Y in [1, 2] where X =< Y select X + Y}", #{2 => [], 3 => [], 4 => []}},
    {"#{from C in \"banana\" select C}", #{<<"b">> => [], <<"a">> => [], <<"n">> => []}},
    {"{#{from => 1}, #{from, to}, #{from X in [from, to] select X}, #{from X in [from] select X => 1}}",
        {#{from => 1}, #{from => [], to => []}, #{from => [], to => []}, #{from => 1}}},
    %% KCenter real-world fixture (#151 + #150): nested path patterns, incompatible discard, direct missing field raises badkey
    {"begin Nodes = [#{\"metadata\" => #{\"name\" => \"n1\"}, \"status\" => #{\"capacity\" => #{\"cpu\" => \"8\"}}}, #{\"metadata\" => #{\"name\" => \"n2\"}, \"status\" => #{\"capacity\" => #{\"cpu\" => \"2\"}}}, #{\"other\" => true}], "
     "{#{from #{\"metadata\".\"name\" := N, \"status\".\"capacity\" := All} in Nodes select N => All}, "
     "#{from Node in [hd(Nodes), lists:nth(2, Nodes)] where binary_to_integer(Node.\"status\".\"capacity\".\"cpu\") > 4 select Node.\"metadata\".\"name\" => Node.\"status\".\"capacity\"}, "
     "#{from #{\"metadata\".\"name\" := N} in Nodes select N}} end",
        {#{<<"n1">> => #{<<"cpu">> => <<"8">>}, <<"n2">> => #{<<"cpu">> => <<"2">>}},
         #{<<"n1">> => #{<<"cpu">> => <<"8">>}},
         #{<<"n1">> => [], <<"n2">> => []}}},
    {"#{from Node in [#{}] select Node.\"metadata\".\"name\"}", {badkey, <<"metadata">>}},
    {"begin put(q151, []), Res = #{from X in [1, 2, 1] where begin put(q151, [X | get(q151)]), true end select X}, {Res, lists:reverse(get(q151))} end",
        {#{1 => [], 2 => []}, [1, 2, 1]}},
    %% Map composition, projection, exclusion, and select/exclude (#154)
    {"begin D = #{port => 8080, timeout => 5000, debug => false}, T = #{tls => true, port => 8443}, #{D, T, port => 443} end",
        #{port => 443, timeout => 5000, debug => false, tls => true}},
    {"begin A = #{x => 1, y => 2, z => 3}, B = #{z => 9, w => 4}, {#{A[x, y]}, #{A[~y]}, #{A[]}, #{A[x, y], B[z]}, #{A[~x], B, z => 10}} end",
        {#{x => 1, y => 2}, #{x => 1, z => 3}, #{}, #{x => 1, y => 2, z => 9}, #{y => 2, z => 10, w => 4}}},
    {"begin A = #{x => 1, y => 2, [k] => 99}, Fields = [x], {A.select(Fields), A.exclude(Fields), #{A[Fields]}, #{A.select([x]), y => 20}} end",
        {#{x => 1}, #{y => 2, [k] => 99}, #{}, #{x => 1, y => 20}}},
    {"begin A = #{[a, b] => 7, x => 1}, Fields = [a, b], #{A[Fields]} end", #{[a, b] => 7}},
    {"begin Options = #{port => 80, host => \"a\"}, Tls = #{tls => true, port => 443}, Config = #{ip => \"1.2.3.4\", prefix => \"/v1\", extra => 1}, "
     "#{Options, Tls, Config[ip, prefix]} =:= maps:merge(maps:merge(Options, Tls), maps:with([ip, prefix], Config)) end", true},
    {"begin A = #{\"x\" => 1, \"y\" => 2}, #{A[~\"y\"]} end", #{<<"x">> => 1}},
    {"begin put(c154, []), A = #{x => 1}, R = #{x => begin put(c154, [first | get(c154)]), 0 end, A, x => begin put(c154, [last | get(c154)]), 2 end}, {R, lists:reverse(get(c154))} end",
        {#{x => 2}, [first, last]}},
    {"begin NotMap = 42, #{NotMap[]} end", {badmap, 42}},
    %% Kylix Query Stage 1 (#155): order by, group by, by indexing, select distinct
    {"#{from P in People by P.name}", #{<<"a">> => #{name => <<"a">>, age => 2}, <<"b">> => #{name => <<"b">>, age => 2}, <<"c">> => #{name => <<"c">>, age => 3}, <<"d">> => #{name => <<"d">>, age => 1}}},
    {"#{from P in People select P.age by P.name}", #{<<"a">> => 2, <<"b">> => 2, <<"c">> => 3, <<"d">> => 1}},
    {"#{from P in People where P.age >= 2 select P.name by P.age}", #{2 => <<"b">>, 3 => <<"c">>}},
    {"[from P in People order by P.age desc, P.name asc select P.name]", [<<"c">>, <<"a">>, <<"b">>, <<"d">>]},
    {"#{from P in People group by P.age select P.name}", #{1 => [<<"d">>], 2 => [<<"a">>, <<"b">>], 3 => [<<"c">>]}},
    {"[from X in [1, 1.0, 2, 1, 3, 2] select distinct X]", [1, 1.0, 2, 3]},
    {"[from X in [1, 1, 2, 2, 3, 4] offset 1 limit 2 select distinct X]", [2, 3]},
    %% Kylix Query Stage 2 (#155): JOINs (inner, left, right, full, cross) and EXISTS / NOT EXISTS
    {"begin Pods = [#{name => \"p1\", node => \"n1\"}, #{name => \"p2\", node => \"n2\"}, #{name => \"p3\", node => \"n9\"}], "
     "Nodes = [#{name => \"n1\", cpu => 4}, #{name => \"n2\", cpu => 8}, #{name => \"n3\", cpu => 2}], "
     "{[from P in Pods join N in Nodes on P.node == N.name select {P.name, N.cpu}], "
     "[from P in Pods inner join N in Nodes on P.node === N.name select {P.name, N.cpu}], "
     "[from P in Pods left join N in Nodes on P.node == N.name select {P.name, N?.cpu ?? 0}], "
     "[from P in Pods right join N in Nodes on P.node == N.name select {P?.name ?? \"none\", N.name}], "
     "[from P in Pods full join N in Nodes on P.node == N.name select {P?.name ?? \"none\", N?.name ?? \"none\"}]} end",
        {[{<<"p1">>, 4}, {<<"p2">>, 8}],
         [{<<"p1">>, 4}, {<<"p2">>, 8}],
         [{<<"p1">>, 4}, {<<"p2">>, 8}, {<<"p3">>, 0}],
         [{<<"p1">>, <<"n1">>}, {<<"p2">>, <<"n2">>}, {<<"none">>, <<"n3">>}],
         [{<<"p1">>, <<"n1">>}, {<<"p2">>, <<"n2">>}, {<<"p3">>, <<"none">>}, {<<"none">>, <<"n3">>}]}},
    {"[from C in [red, blue] cross join S in [s, m] select {C, S}]", [{red, s}, {red, m}, {blue, s}, {blue, m}]},
    {"[from A in [1, 1] join B in [1, 1, 1] on A == B select {A, B}]", [{1, 1}, {1, 1}, {1, 1}, {1, 1}, {1, 1}, {1, 1}]},
    {"{[from A in [1] join B in [1.0] on A == B select {A, B}], [from A in [1] join B in [1.0] on A === B select {A, B}]}",
        {[{1, 1.0}], []}},
    {"begin Pods = [#{node => \"n1\"}], Nodes = [#{name => \"n1\"}, #{name => \"n2\"}], "
     "{[from N in Nodes where exists (from P in Pods where P.node == N.name) select N.name], "
     "[from N in Nodes where not exists (from P in Pods where P.node == N.name) select N.name]} end",
        {[<<"n1">>], [<<"n2">>]}},
    {"begin put(ex155, 0), R = exists (from X in [1, 2, 3, 4] where begin put(ex155, get(ex155) + 1), X === 2 end), {R, get(ex155)} end",
        {true, 2}},
    %% Kylix Query Stage 3 (#155): GROUP BY ... INTO, HAVING, and Group aggregation API
    {"#{from P in People group by P.age}", #{1 => [#{name => <<"d">>, age => 1}], 2 => [#{name => <<"a">>, age => 2}, #{name => <<"b">>, age => 2}], 3 => [#{name => <<"c">>, age => 3}]}},
    {"#{from P in People group by P.age into G select G.count()}", #{1 => 1, 2 => 2, 3 => 1}},
    {"#{from P in People group by P.age into G having G.count() > 1 select G.count()}", #{2 => 2}},
    {"begin Cs = [#{node => \"n1\", cpu => 2}, #{node => \"n1\", cpu => 5}, #{node => \"n2\", cpu => 10}, #{node => \"n3\", cpu => 1}], "
     "[from C in Cs group by C.node into G having G.sum(X -> X.cpu) >= 7 order by G.sum(X -> X.cpu) desc select #{node => G.key(), cpu => G.sum(X -> X.cpu), cnt => G.count(), avg => G.avg(X -> X.cpu), min => G.min(X -> X.cpu), max => G.max(X -> X.cpu), first => G.first().cpu, last => G.last().cpu, any5 => G.any(X -> X.cpu === 5), all_pos => G.all(X -> X.cpu > 0)}] end",
        [#{node => <<"n2">>, cpu => 10, cnt => 1, avg => 10.0, min => 10, max => 10, first => 10, last => 10, any5 => false, all_pos => true},
         #{node => <<"n1">>, cpu => 7, cnt => 2, avg => 3.5, min => 2, max => 5, first => 2, last => 5, any5 => true, all_pos => true}]},
    {"#{from P in People group by P.age, P.name into G select G.count()}", #{{1, <<"d">>} => 1, {2, <<"a">>} => 1, {2, <<"b">>} => 1, {3, <<"c">>} => 1}},
    %% Kylix Query Stage 4 (#155): UNION, INTERSECT, EXCEPT and ALL (compound queries & direct operators)
    {"begin A = [1, 1, 2, 3], B = [1, 2, 2, 4], "
     "{A union B, A union all B, A intersect B, A intersect all B, A except B, A except all B} end",
        {[1, 2, 3, 4], [1, 1, 2, 3, 1, 2, 2, 4], [1, 2], [1, 2], [3], [1, 3]}},
    {"{[1, 1.0] union [1], [1, 1.0] intersect [1.0], [1, 1.0] except [1]}", {[1, 1.0], [1.0], [1.0]}},
    {"[1, 2] union [2, 3] intersect [3, 4]", [1, 2, 3]},
    {"([1, 2] union [2, 3]) intersect [3, 4]", [3]},
    {"{#{a, b} union #{b, c}, #{a, b} intersect #{b, c}, #{a, b} except #{b, c}}",
        {#{a => [], b => [], c => []}, #{b => []}, #{a => []}}},
    {"[from X in [1, 2, 2] select X union from Y in [2, 3] select Y]", [1, 2, 3]},
    {"[from X in [1, 2] select X union all from Y in [2, 3] select Y]", [1, 2, 2, 3]},
    {"#{from X in [a, b, c] where X !== c select X except from Y in [b, d] select Y}", #{a => []}},
    {"#{from X in [a, b, c] select X intersect from Y in [b, c, d] select Y}", #{b => [], c => []}},
    {"{<<\"a\" \"b\">>, <<\"a\"\n \"é\"/utf8>>, <<1, \"x\" \"y\", 2>>}", {<<"ab">>, <<"aé"/utf8>>, <<1, "xy", 2>>}},
    %% What is not a sugar
    {"{\"~f{{a}}\", $~, '~f\"', \"{{a}}\", ~b\"\\\"~f\", ~B\"\\\", ~S(~h|), \"User.name\"} % ~f\" User.name", {<<"~f{{a}}">>, $~, '~f"', <<"{{a}}">>, <<"\"~f">>, <<"\\">>, "~h|", <<"User.name">>}},
    {"\"\"\"\n  ~f\"{{x}}\"\n  \"\"\"", <<"~f\"{{x}}\"">>}, {"{1.5, #{a => 1}, $\\\", ~f\"a\"}", {1.5, #{a => 1}, $", <<"a">>}}
].

value(Text, Expected) ->
    Source = ["-module(ks_case).\n-export([f/0]).\n-define(NUM, 7). -define(INC(M), M#{n += 1}).\n-define(PORT(M), (M.port ?? twice(41))). -define(NAMED(X), ~f\"<{{X}}>\").\n-define(USER, User).\n-record(rec, {a, b}).\n-define(REC, rec).\n-define(SMALL, _ -> ok).\n-define(NEAR(X), X in 1..3).\n-define(SIGN(X), (X < 0 ? minus : plus)).\n-define(TEXT, \"b\").\n-define(PAIRS, a => 1, b => 2).\n-define(CLAUSE(X), case X of ?SMALL end).\n",
        "-spec twice(number()) -> number().\ntwice(X) -> X * 2.\n-spec in(T) -> T when T :: term().\nin(X) -> X.\n-spec select(T) -> T when T :: term().\nselect(X) -> X.\n-spec plus(number(), number()) -> number().\nplus(A, B) -> A + B.\n",
        "-spec f() -> R when R :: term().\nf() ->\n    Name = \"Zé <b>\", Age = 41, Price = 19.9, Html = {safe, <<\"<i>\">>}, Bad = <<\"<script>\\\"'&\">>,\n",
        "    User = #{name => <<\"Ana\">>, city => #{name => <<\"Rio\">>}, 'end' => 1, f => fun(X) -> X + 1 end, m => lists},\n",
        "    Json = #{<<\"nome\">> => \"Zé\", <<\"end\">> => #{\"cep é\" => 70}, <<\"nada\">> => null},\n",
        "    People = [#{name => N, age => A} || {N, A} <- [{\"a\", 2}, {\"b\", 2}, {\"c\", 3}, {\"d\", 1}]],\n",
        "    Table = ets:new(t, [ordered_set]), ets:insert(Table, [{a, 1}, {b, 2}, {c, 3}]),\n",
        "    _ = {Name, Age, Price, Html, Bad, User, Json, People, Table},\n    ", Text, "\n    ."],
    Got = case load(Source, "ks_case") of
        ok -> try ks_case:f() of F when is_function(F) -> function; V -> V catch error:E -> case is_atom(E) orelse element(1, E) =:= badkey orelse element(1, E) =:= badmap of true when E =/= function_clause, E =/= undef -> E; _ -> error end end;
        Other -> Other
    end,
    {Text, Expected, Got}.

load(Source, Name) ->
    case kylix_ks:string(lists:flatten(Source), "ks/" ++ Name ++ ".ks") of
        {ok, Erlang} ->
            ok = file:write_file("ks/" ++ Name ++ ".erl", Erlang),
            case compile:file("ks/" ++ Name ++ ".erl", [binary, return, {i, "ks"}, nowarn_unused_vars, nowarn_unused_function, nowarn_types]) of
                {ok, M, Beam, _} -> code:purge(M), {module, M} = code:load_binary(M, Name, Beam), ok;
                {error, [{File, [{At, _, _} | _]} | _], _} -> {error, File, At}
            end;
        Error -> Error
    end.

%% {Source, the place and the beginning of the message}
mistakes() -> [
    {"a() -> ~f\"x {{A\".", {1, 10, "\"{{\" without an expression"}}, {"a() ->\n  ~h|{{1 +}}|.", {2, 5, "\"{{\" without an expression"}},
    {"a() -> ~f\"{{}}\".", {1, 10, "\"{{\" without an expression"}}, {"a() -> ~f\"a\"x.", {1, 10, "~f takes nothing after the text"}},
    {"a() -> \"b.", {1, 9, "unterminated string"}}, {"a() -> ~f\"{{X:9q}}\".", {1, 10, "\"{{\" without an expression"}},
    {"a(X) ->\n  X.trin().", {2, 5, "no function trin/1 here, and no type has .trin()"}}, {"a(X) -> X.lower(1).", {1, 11, ".lower() does not take 1 argument, but 0"}}, {"a(X) -> ~f\"{{X.trin()}}\".", {1, 11, "no function trin/1 here"}},
    {"a(X) -> X?.trim().", {1, 12, "?. is for fields"}}, {"a(X) -> X.y ??.", {1, 15, "there is no value after ??"}}, {"a() -> b(X -> ).", {1, 12, "there is nothing after ->"}},
    {"a(L) -> [from X in L where X].", {1, 9, "the query has no select"}}, {"a(L) -> [from X select X].", {1, 10, "from needs its in"}}, {"a(L) -> [from X in L groupby X select X].", {1, 9, "groupby makes a map"}},
    {"a(L) -> [from X in L select X => 1].", {1, 22, "only #{from ...} without groupby selects Key => Value"}},
    {"a(L) -> #{from X in L groupby X select X => 1}.", {1, 33, "only #{from ...} without groupby selects Key => Value"}},
    {"a(L) -> #{from X in L select}.", {1, 23, "there is nothing after select"}},
    {"a(L) -> #{from X in L select => 1}.", {1, 23, "select Key => Value needs both key and value"}},
    {"a(L) -> #{from X in L select X =>}.", {1, 23, "select Key => Value needs both key and value"}},
    {"a(A) -> #{A[x, ~y]}.", {1, 12, "cannot mix inclusion and exclusion"}},
    {"a(A) -> ~x.", {1, 9, "~ is only for map exclusion"}},
    {"-spec f(map(), map()) -> sets:set(map()).\nf(A, B) -> #{A[x], B}.", {2, 13, "map composition/projection cannot be used where a set is expected"}},
    {"a() -> M = #{a => 1}, #{M, 2}.", {1, 24, "ambiguous #{...}: mixes map and non-map values"}},
    {"a(A, B) -> [from X in A cross join Y in B on X == Y select X].", {1, 43, "cross join does not take an on condition"}},
    {"a(A, B) -> [from X in A join Y in B select X].", {1, 25, "join needs in and on"}},
    {"a(A, B) -> #{from X in A select X union all from Y in B select Y}.", {1, 35, "union_all is not valid for a set query"}},
    {"a(L) -> [from X in L limit 1 limit 2 select X].", {1, 30, "there are two limit"}}, {"a(L) -> [from X in L let {A} = X select A].", {1, 22, "let is written as"}},
    {"a(L) -> [from X in L select X where X].", {1, 31, "select is the last part"}}, {"a(L) -> [from X in L orderby , select X].", {1, 9, "the query has no select"}},
    {"a(X) when X in B -> 1.", {1, 13, "in a guard, in needs"}}, {"a(X) when X === 1..2 -> 1.", {1, 18, "a range in a guard needs in"}}, {"a(X) when X ? true : false -> 1.", {1, 13, "? is not for guards"}},
    {"a(X) -> X ? 1.", {1, 11, "? needs its :"}}, {"a(X) -> X ? : 1.", {1, 11, "a value is missing"}}, {"a(X) -> defer b(X).", {1, 9, "defer needs something after it"}}, {"a(1) -> 1; a(X) safecall -> X.", {1, 17, "safecall is for all the clauses"}}, {"a(X) safecall -> .", {1, 6, "there is nothing after safecall"}},
    {"a() -> 1...3.", {1, 9, "there is no ..."}}, {"a() -> (1..).", {1, 10, "a range needs its two ends"}}, {"a(X) -> #{X, }.", {1, 10, "a value is missing"}},
    {"a(X ?= 1, Y) -> X.", {1, 2, "the arguments with ?= Value are the last"}}, {"a(1) -> 1; a(X ?= 1) -> X.", {1, 13, "?= goes only in the first"}}, {"a(X ?= 1) -> X; a(Y ?= 2) -> Y.", {1, 18, "?= goes only in the first"}}, {"a() -> 2. a(X ?= 1) -> X.", {1, 1, "a/0 is written here already"}},
    %% Routes: inline syntax removed (#187) & -route attribute validation
    {"-export([a/1]).\na(R) get \"/\" -> 1.", {2, 6, "inline route syntax on a/1 was removed"}},
    {"-export([a/1]).\na(R) pots \"/\" -> 1.", {2, 6, "inline route syntax on a/1 was removed"}},
    {"-export([a/1]).\na(R) -> 1.\n-route({\"/\", [get], a}).", {3, 1, "-route must be declared in the module header"}},
    {"-route(bad).\n-export([a/1]).\na(R) -> 1.", {1, 1, "malformed -route attribute"}},
    {"-route({\"/\", [], a}).\n-export([a/1]).\na(R) -> 1.", {1, 8, "-route methods list cannot be empty"}},
    {"-route({\"/\", [pots], a}).\n-export([a/1]).\na(R) -> 1.", {1, 8, "there is no method pots"}},
    {"-route({\"/\", [get, socket], a}).\n-export([a/1]).\na(R) -> 1.", {1, 8, "a is a socket, and answers no other method"}},
    {"-route({\"x\", [get], a}).\n-export([a/1]).\na(R) -> 1.", {1, 8, "a -route path must begin with /"}},
    {"-route({\"/\", [get], missing}).\n-export([a/1]).\na(R) -> 1.", {1, 8, "-route handler missing/1 is not defined"}},
    {"-route({\"/\", [get], a}).\na(R) -> 1.", {1, 8, "a/1 answers a route, and is not in -export"}},
    {"-route({\"/items/<int:id>\", [get], a}).\n-route({\"/items/<int:other>\", [get], a}).\n-export([a/1]).\na(R) -> 1.", {2, 8, "duplicate -route for get /items/<int:other>"}},
    {"a(R) -> 1.\na.befor(R) -> 1.", {2, 3, "there is no event befor"}}, {"a(R) -> 1.\na.after(R) -> 1.", {2, 1, "a.after takes 2 arguments"}}, {"a.close(W, R) -> 1.", {1, 1, "a.close is an event of a/1, that is not here"}},
    {"-use_helper([ks_none]).", {1, 12, "there is no ks_none.ks"}}, {"-use_helper([lists]).", {1, 12, "lists has no -type_helper"}},
    %% Map pattern path conflicts and invalid paths (#150)
    {"a(#{cliente := 42, cliente.nome := N}) -> N.", {1, 5, "cliente cannot match both a map and 42"}},
    {"a(#{cliente := [], cliente.nome := N}) -> N.", {1, 5, "cliente cannot match both a map and []"}},
    {"a(#{cliente := {1, 2}, cliente.nome := N}) -> N.", {1, 5, "cliente cannot match both a map and {1, 2}"}},
    {"a(#{\"metadata\" := \"bad\", \"metadata\".\"name\" := N}) -> N.", {1, 5, "\"metadata\" cannot match both a map and \"bad\""}},
    {"a(#{a.b := 1, a.b := 2}) -> ok.", {1, 7, "conflicting patterns for b: 1 and 2"}},
    {"a(#{a.b := 1, a.b := 1.0}) -> ok.", {1, 7, "conflicting patterns for b: 1 and 1.0"}},
    {"a(#{a.b := [H | _], a.b := {X}}) -> {H, X}.", {1, 7, "conflicting patterns for b: [H | _] and {X}"}},
    {"a(#{a := #{id := 1}, a.id := 2}) -> ok.", {1, 12, "conflicting patterns for id: 1 and 2"}},
    {"a(#{a.:= X}) -> X.", {1, 6, "invalid map pattern path"}},
    {"a(#{.a := X}) -> X.", {1, 5, "invalid map pattern path"}},
    {"a(#{a.b.:= X}) -> X.", {1, 8, "invalid map pattern path"}},
    {"a(#{a.123 := X}) -> X.", {1, 6, "invalid map pattern path"}},
    %% Removed sigils & ~r diagnostics (#153 Stage 1)
    {"a() -> ~\"abc\".", {1, 8, "~\"...\" was removed"}},
    {"a() -> ~i\"abc\".", {1, 8, "~i\"...\" was removed"}},
    {"a() -> ~r\"[unclosed\".", {1, 8, "invalid regex"}},
    {"a() -> ~r\"abc\"z.", {1, 8, "unknown regex flag z in ~r"}}].

mistake(Source) ->
    case kylix_ks:string(Source, "x.ks") of
        {error, {L, C, Text}} -> {_, {_, _, E}} = lists:keyfind(Source, 1, mistakes()), {L, C, lists:sublist(Text, length(E))};
        Other -> Other
    end.

%% A module with guards, records, macros and a text of many lines.
whole() ->
    {ok, Asked} = kylix_ks:string("-spec a(ets:tid(), K) -> [V] when K :: term(), V :: term().\na(T, X) -> [from {{K, I}, V} in ets(T) where K === X andalso V > 1, I !== V select V].", "x.ks"),
    ok = load("%% A comment: ~f\"{{x}}\n-module(ks_whole).\n-export([adult/1, page/1]).\n-record(r, {a :: integer()}).\n-spec adult(map()) -> boolean().\n"
        "adult(P) when P.age >= 18, P.address.city =/= none -> true;\nadult(_) -> false.\n"
        "-spec page(#r{}) -> {integer(), {safe, binary()}}.\n"
        "page(R) -> {R#r.a, ~h\"\"\"\n    <a href=\"/\">\n      {{R#r.a}}\n    </a>\n    \"\"\"}.\n", "ks_whole"),
    ok = load("-module(ks_defer).\n-export([a/1, b/1, c/1, n/1, m/1, m/2, l/1, defer/1]).\n-spec defer(X) -> [atom() | X] when X :: term().\ndefer(X) -> defer (X), [defer, X].\n-spec log(X) -> X when X :: term().\nlog(X) -> put(log, [X | get(log)]), X.\n-spec run(fun(() -> R)) -> {R2, list()} when R :: term(), R2 :: term().\nrun(F) -> put(log, []), R = (catch F()), {case R of {'EXIT', {E, _}} -> E; _ -> R end, lists:reverse(get(log))}.\n"
        "-spec a(integer()) -> {R, list()} when R :: term().\na(X) -> run(fun() -> a1(X) end).\n-spec a1(integer()) -> atom().\na1(X) ->\n    log(open1),\n    defer log(close1), % first\n    log(open2),\n    defer log(X in [2] ? two : close2),\n    catch log(work),\n    X = 1,\n    log(done)\n    % the end\n    .\n"
        "-spec b(integer()) -> {atom(), list()}.\nb(X) -> run(fun() -> case X of 1 when X in 1..2 -> defer log(one), log(in), y; _ -> defer log(other), z end, log(after_case) end).\n"
        "-spec c(integer()) -> {integer() | atom(), list()}.\nc(X) -> run(fun() -> try defer log(c), log(d), X = 1 of V -> log(V) catch _:_ -> log(e) after log(f) end end).\n"
        "-spec n(X) -> {ok, R} | {error, E} when X :: term(), R :: term(), E :: term().\nn(B) when is_binary(B) safecall -> binary_to_integer(B);\nn({A, B}) -> A / B;\nn(X) when X in [ok, error] -> {X, X};\nn(X) -> throw(X).\n"
        "-spec m(number(), number()) -> {ok, float()} | {error, atom()}.\nm(X, Y ?= 2) safecall ->\n    defer put(n, closed),\n    X / Y.\n-spec l(number()) -> {ok, number()} | {error, atom()}.\nl(X) safecall when X > 1 -> X.\n", "ks_defer"),
    ok = load("-module(ks_defaults).\n-export([open/1, open/2, open/3, b/0, c/0, d/1, e/0]).\n-type day() :: 1..7.\n-type l() :: [a, ...].\n-spec d(day()) -> l().\nd(_) -> [a].\n"
        "%% One\n-spec open(H, integer(), L) -> {H, integer(), L} when H :: term(), L :: term().\nopen(Host, Port ?= 5432, % the port\n     Limit ?= Port * 2) when Port in 1..9999 ->\n    {Host, Port, Limit}.\n"
        "-spec b() -> tuple().\nb() -> {open(a), open(a, 1), open(a, 1, 1), a.open()}.\n-spec c() -> integer().\nc() -> pair().\n-spec pair({A, B}, C) -> A when A :: term(), B :: term(), C :: term().\npair({A, _} ?= {1, 2}, _ ?= 1 > 2 ? x : y) -> A.\n-spec len(list(), non_neg_integer()) -> non_neg_integer().\nlen([], N ?= 0) -> N;\nlen([_ | T], N) when is_list(T); T =:= x -> len(T, N + 1).\n-spec e() -> {non_neg_integer(), non_neg_integer(), non_neg_integer()}.\ne() -> {len([]), len([a, b]), len([a], 5)}.\n", "ks_defaults"),
    {ok, ByText} = kylix_ks:string("-spec a(ets:tid()) -> [V] when V :: term().\na(T) -> [from {K, V} in ets(T) where K === \"ana\" select V].", "x.ks"),
    true = string:find(ByText, "{<<\"ana\"/utf8>>, ") =/= nomatch,
    {ok, Ranged} = kylix_ks:string("-spec a(ets:tid()) -> [V] when V :: term().\na(T) -> [from {K, V} in ets(T) where K in 1..9, V not in [a] select V].", "x.ks"),
    {ok, MapPathCode} = kylix_ks:string("-spec a(map()) -> {C, N} when C :: term(), N :: term().\na(#{cliente.endereco.cidade := C, \"metadata\".\"name\" := N}) -> {C, N}.", "x.ks"),
    ok = load("-module(ks_mappath).\n-export([head/1, kcenter_old/1, kcenter_new/1]).\n"
        "-spec head(map()) -> {city, C} | {other_client, C} | none when C :: term().\n"
        "head(#{cliente.endereco.cidade := C}) -> {city, C};\n"
        "head(#{cliente := C}) -> {other_client, C};\n"
        "head(_) -> none.\n"
        "-spec kcenter_old([R]) -> map() when R :: term().\n"
        "kcenter_old(Nodes) -> #{Name => All || #{\"metadata\" := #{\"name\" := Name}, \"status\" := #{\"capacity\" := All}} <- Nodes}.\n"
        "-spec kcenter_new([R]) -> map() when R :: term().\n"
        "kcenter_new(Nodes) -> #{Name => All || #{\"metadata\".\"name\" := Name, \"status\".\"capacity\" := All} <- Nodes}.\n", "ks_mappath"),
    %% A type of a library that is not here takes anything, alone, in a union and by another name: no clause is left without use
    {ok, Unknown} = kylix_ks:string("-module(ks_unknown).\n-export([a/2, b/1]).\n-type other() :: port() | no_such_module:thing() | {x, integer()}.\n-type named() :: other().\n"
        "-spec a({named(), 1..9}, {no_such_module:thing(), atom()}) -> #{k := named()}.\na({X, _}, _) -> #{k => X}.\n-spec b([named()]) -> {ok, named()}.\nb([X | _]) -> {ok, X}.\n", "ks_unknown.ks"),
    ok = file:write_file("ks/ks_unknown.erl", Unknown),
    {ok, ks_unknown, _, []} = compile:file("ks/ks_unknown.erl", [binary, return_warnings]),
    ok = load("-module(ks_str_type).\n-export([greet/1, nonempty/1, raw/1, legacy/1, otp_path/1]).\n"
        "-type non_empty_str() :: string() where byte_size(Value) > 0.\n"
        "-spec greet(string()) -> string().\ngreet(S) -> S.\n"
        "-spec nonempty(non_empty_str()) -> non_empty_str().\nnonempty(S) -> S.\n"
        "-spec raw(binary()) -> binary().\nraw(B) -> B.\n"
        "-spec legacy(charlist()) -> erlang:string().\nlegacy(L) -> L.\n"
        "-spec otp_path(file:filename()) -> ok.\notp_path(_) -> ok.\n", "ks_str_type"),
    ok = load("-module(ks_str_seq).\n-export([count_spec/1, count_infer/1, count_tail/1, list_len/1, both_ambig/1, prefix_match/1, join_spec/2, vowels/1, case_infer/1]).\n"
        "-spec count_spec(string()) -> non_neg_integer().\n"
        "count_spec(\"\") -> 0;\ncount_spec([_ | T]) -> 1 + count_spec(T).\n"
        "-spec count_infer(string()) -> non_neg_integer().\n"
        "count_infer(\"\") -> 0;\ncount_infer([_ | T]) -> 1 + count_infer(T).\n"
        "-spec count_tail(string()) -> non_neg_integer().\n"
        "count_tail(S) -> count_tail(S, 0).\n"
        "-spec count_tail(string(), non_neg_integer()) -> non_neg_integer().\n"
        "count_tail(\"\", N) -> N;\ncount_tail([_ | T], N) -> count_tail(T, N + 1).\n"
        "-spec list_len(list()) -> non_neg_integer().\n"
        "list_len([]) -> 0;\nlist_len([_ | T]) -> 1 + list_len(T).\n"
        "-spec both_ambig(string() | [H]) -> str | nil | {list, H} when H :: term().\n"
        "both_ambig(\"\") -> str;\nboth_ambig([]) -> nil;\nboth_ambig([H | _]) -> {list, H}.\n"
        "-spec prefix_match(string() | map()) -> {http | https | ws, string()} | other.\n"
        "prefix_match(\"http://\" ++ Rest) -> {http, Rest};\n"
        "prefix_match(\"https://\" ++ Rest) -> {https, Rest};\n"
        "prefix_match(#{url := \"ws://\" ++ Rest}) -> {ws, Rest};\n"
        "prefix_match(_) -> other.\n"
        "-spec join_spec(string(), string()) -> string().\n"
        "join_spec(A, B) -> A ++ \"-\" ++ B.\n"
        "-spec vowels(string()) -> [string()].\n"
        "vowels(S) -> [from C in S where C in \"aeiouáéíóú\" select C].\n"
        "-spec case_infer(string()) -> empty | {a, string()} | {accent, string(), string()} | {string(), string()}.\n"
        "case_infer(X) -> case X of \"\" -> empty; [\"a\" | R] -> {a, R}; [C | R] when C in \"é\" -> {accent, C, R}; [C | R] -> {C, R} end.\n", "ks_str_seq"),
    {ok, SeqCode} = kylix_ks:string("-module(m).\n-export([f/1, g/2, q/1]).\n-spec f(string()) -> integer().\nf(\"\") -> 0;\nf([_ | T]) -> 1 + f(T).\n-spec g(string(), string()) -> string().\ng(A, B) -> A ++ \"-\" ++ B.\n-spec q(string()) -> [string()].\nq(S) -> [from C in S select C].\n", "m.ks"),
    {ok, StrSpecErl} = kylix_ks:string("-module(ks_str_spec).\n-export([f/2]).\n-spec f(string(), charlist()) -> erlang:string().\nf(_, L) -> L.\n", "ks_str_spec.ks"),
    ok = load("-module(ks_json_props).\n-checks(off).\n"
        "-export([capacities/1, extract/1, extract_nested/1, kcenter/1, opt_name/1, rename/2, bump/1, alias_node/1, ambig_union/1, untyped_read/1, both_keys/1, native_atom/1, from_fn/1]).\n"
        "-type json() :: #{string() => json()} | [json()] | string() | number() | boolean() | null.\n"
        "-type k8s_node() :: #{string() => json()}.\n"
        "-spec capacities(Nodes :: [json()]) -> map().\n"
        "capacities(Nodes) -> #{from Node in Nodes select Node.metadata.name => Node.status.capacity}.\n"
        "-spec extract(Node :: json()) -> tuple().\n"
        "extract(Node) -> #{metadata.name := Name, status.capacity := Resources} = Node, {Name, Resources}.\n"
        "-spec extract_nested(Node :: json()) -> R when R :: term().\n"
        "extract_nested(Node) -> #{metadata := #{name := Name}} = Node, Name.\n"
        "-spec kcenter(Nodes :: [json()]) -> map().\n"
        "kcenter(Nodes) -> #{from #{metadata.name := Name, status.capacity := All} in Nodes select Name => All}.\n"
        "-spec opt_name(Node :: json()) -> R when R :: term().\n"
        "opt_name(Node) -> Node?.metadata?.name ?? \"unknown\".\n"
        "-spec rename(Node :: json(), string()) -> json().\n"
        "rename(Node, NewName) -> Node#{metadata.name := NewName, updated => true}.\n"
        "-spec bump(Obj :: json()) -> json().\n"
        "bump(Obj) -> Obj#{count += 1}.\n"
        "-spec alias_node(N :: k8s_node()) -> R when R :: term().\n"
        "alias_node(N) -> N.metadata.name.\n"
        "-spec ambig_union(X :: json() | map()) -> R when R :: term().\n"
        "ambig_union(X) -> X.name.\n"
        "-spec untyped_read(map()) -> R when R :: term().\n"
        "untyped_read(M) -> M.name.\n"
        "-spec both_keys(N :: json()) -> {A, B} when A :: term(), B :: term().\n"
        "both_keys(N) -> {N.name, maps:get(name, N)}.\n"
        "-spec native_atom(N :: json()) -> R when R :: term().\n"
        "native_atom(N) -> maps:get(name, N).\n"
        "-spec get_meta(N :: json()) -> json().\n"
        "get_meta(N) -> N.metadata.\n"
        "-spec from_fn(N :: json()) -> R when R :: term().\n"
        "from_fn(N) -> get_meta(N).name.\n", "ks_json_props"),
    {ok, JsonPropsErl} = file:read_file("ks/ks_json_props.erl"),
    ok = load("-module(ks_map_compose).\n-checks(off).\n"
        "-export([merge_maps/2, collect_maps/2, clone/2]).\n"
        "-type json() :: #{string() => json()} | [json()] | string() | number() | boolean() | null.\n"
        "-spec merge_maps(map(), map()) -> map().\nmerge_maps(A, B) -> #{A, B}.\n"
        "-spec collect_maps(map(), map()) -> sets:set(map()).\ncollect_maps(A, B) -> #{A, B}.\n"
        "-spec clone(Deployment :: json(), Name :: string()) -> json().\n"
        "clone(Deployment, Name) ->\n"
        "    #{Deployment[~status], \"metadata\" => #{Deployment.metadata[name, namespace, labels], \"name\" => Name}}.\n", "ks_map_compose"),
    BadType = fun(F) -> try F() of V -> {ok, V} catch error:{badtype, #{type := T}} -> {badtype, T} end end,
    RouteTests = case code:which(kylix_request) of
        non_existing -> [];
        _ ->
            ok = load("-module(ks_mappath_route).\n-route({\"/items/<name>\", [get, post], route_ok}).\n-export([route_ok/1]).\n"
                "-spec route_ok(map()) -> {get | post, binary()}.\n"
                "route_ok(#{method := \"GET\", args.name := N}) -> {get, N};\n"
                "route_ok(#{method := \"POST\", args.name := N}) -> {post, N}.\n", "ks_mappath_route"),
            [{"map path in route clauses", [{get, <<"a">>}, {post, <<"b">>}],
              [ks_mappath_route:route_ok(#{method => <<"GET">>, args => #{name => <<"a">>}}),
               ks_mappath_route:route_ok(#{method => <<"POST">>, args => #{name => <<"b">>}})]}]
    end,
    KCenterNodes = [
        #{<<"metadata">> => #{<<"name">> => <<"node-1">>}, <<"status">> => #{<<"capacity">> => #{<<"cpu">> => <<"4">>}}},
        #{<<"metadata">> => #{<<"name">> => <<"node-2">>}, <<"status">> => #{}},
        #{<<"metadata">> => <<"not_a_map">>, <<"status">> => #{<<"capacity">> => #{}}},
        #{<<"status">> => #{<<"capacity">> => #{<<"cpu">> => <<"2">>}}},
        #{<<"metadata">> => #{<<"name">> => <<"node-3">>}, <<"status">> => #{<<"capacity">> => #{<<"cpu">> => <<"8">>}}},
        not_a_map
    ],
    [{"defer", [{done, [open1, open2, work, done, close2, close1]}, {{badmatch, 1}, [open1, open2, work, two, close1]}], [ks_defer:a(X) || X <- [1, 2]]},
     {"map path generated Erlang has no map_get", {true, true, nomatch},
      {string:find(MapPathCode, "#{cliente := #{endereco := #{cidade := C}}") =/= nomatch,
       string:find(MapPathCode, "<<\"metadata\"/utf8>> := #{<<\"name\"/utf8>> := N}") =/= nomatch,
       string:find(MapPathCode, "map_get")}},
     {"map path function heads", [{city, <<"Rio">>}, {other_client, #{}}, {other_client, 1}, none],
      [ks_mappath:head(X) || X <- [#{cliente => #{endereco => #{cidade => <<"Rio">>}}}, #{cliente => #{}}, #{cliente => 1}, #{}]]},
     {"map path KCenter measure/2 equivalence", ks_mappath:kcenter_old(KCenterNodes), ks_mappath:kcenter_new(KCenterNodes)},
     {"json static property resolution (#152)",
      {#{<<"node-1">> => #{<<"cpu">> => <<"4">>}, <<"node-3">> => #{<<"cpu">> => <<"8">>}},
       {<<"node-1">>, #{<<"cpu">> => <<"4">>}},
       <<"node-1">>,
       ks_mappath:kcenter_old(KCenterNodes),
       {<<"node-1">>, <<"unknown">>, <<"unknown">>},
       #{<<"metadata">> => #{<<"name">> => <<"n9">>}, <<"status">> => #{<<"capacity">> => #{<<"cpu">> => <<"4">>}}, <<"updated">> => true},
       #{<<"count">> => 2},
       <<"node-1">>,
       atom_val,
       atom_val,
       {bin_val, atom_val},
       <<"node-1">>,
       true,
       true},
      {ks_json_props:capacities([hd(KCenterNodes), lists:nth(5, KCenterNodes)]),
       ks_json_props:extract(hd(KCenterNodes)),
       ks_json_props:extract_nested(hd(KCenterNodes)),
       ks_json_props:kcenter(KCenterNodes),
       {ks_json_props:opt_name(hd(KCenterNodes)), ks_json_props:opt_name(#{}), ks_json_props:opt_name(undefined)},
       ks_json_props:rename(hd(KCenterNodes), <<"n9">>),
       ks_json_props:bump(#{<<"count">> => 1}),
       ks_json_props:alias_node(hd(KCenterNodes)),
       ks_json_props:ambig_union(#{name => atom_val, <<"name">> => bin_val}),
       ks_json_props:untyped_read(#{name => atom_val, <<"name">> => bin_val}),
       ks_json_props:both_keys(#{name => atom_val, <<"name">> => bin_val}),
       ks_json_props:from_fn(hd(KCenterNodes)),
       string:find(JsonPropsErl, "map_get(<<\"name\"/utf8>>, map_get(<<\"metadata\"/utf8>>, Node))") =/= nomatch,
       string:find(JsonPropsErl, "#{<<\"metadata\"/utf8>> := #{<<\"name\"/utf8>> := Name}, <<\"status\"/utf8>> := #{<<\"capacity\"/utf8>> := Resources}}") =/= nomatch}},
     {"json static property errors (badkey / badmap / badmatch)",
      {badkey, badmap, badmatch},
      {try ks_json_props:alias_node(#{}) of _ -> ok catch error:{badkey, <<"metadata">>} -> badkey end,
       try ks_json_props:alias_node(42) of _ -> ok catch error:{badmap, 42} -> badmap end,
       try ks_json_props:extract(42) of _ -> ok catch error:{badmatch, 42} -> badmatch end}},
     {"map composition vs set contextual resolution and JSON clone (#154)",
      {#{a => 1, b => 2},
       #{#{a => 1} => [], #{b => 2} => []},
       #{<<"kind">> => <<"Deployment">>, <<"metadata">> => #{<<"name">> => <<"app-v2">>, <<"namespace">> => <<"prod">>, <<"labels">> => #{<<"tier">> => <<"web">>}}}},
      {ks_map_compose:merge_maps(#{a => 1}, #{b => 2}),
       ks_map_compose:collect_maps(#{a => 1}, #{b => 2}),
       ks_map_compose:clone(#{<<"kind">> => <<"Deployment">>, <<"status">> => #{<<"ready">> => 1},
           <<"metadata">> => #{<<"name">> => <<"app-v1">>, <<"namespace">> => <<"prod">>, <<"labels">> => #{<<"tier">> => <<"web">>}, <<"uid">> => <<"123">>}}, <<"app-v2">>)}},
     {"defer in a case", [{after_case, [in, one, after_case]}, {after_case, [other, after_case]}], [ks_defer:b(X) || X <- [1, 3]]},
     {"defer in a try", [{1, [d, c, 1, f]}, {e, [d, c, e, f]}], [ks_defer:c(X) || X <- [1, 2]]},
     {"safecall", [{ok, 12}, {error, badarg}, {ok, 2.0}, {error, badarith}, {ok, ok}, {error, error}, {error, x}], [ks_defer:n(X) || X <- [<<"12">>, <<"a">>, {4, 2}, {1, 0}, ok, error, x]]},
     {"safecall and defer", {{ok, 2.0}, {error, badarith}, closed, {ok, 2}}, {ks_defer:m(4), ks_defer:m(4, 0), get(n), ks_defer:l(2)}},
     {"defaults", {{a, 5432, 10864}, {a, 1, 2}, {a, 1, 1}, {a, 5432, 10864}}, ks_defaults:b()},
     {"defaults of many clauses", {0, 2, 6}, ks_defaults:e()},
     {"a range of a table", [], [C || C <- ["{'>=', '$1', {const, 1}}", "{'=<', '$1', {const, 9}}", "{'=/=', '$2', {const, a}}"], string:find(Ranged, C) =:= nomatch]},
     {"what a table is asked for", match, re:run(Asked, "\\[\\{\\{\\{X, '\\$1'\\}, '\\$2'\\}, \\[\\{'>', '\\$2', \\{const, 1\\}\\}\\], \\['\\$_'\\]\\}\\]", [{capture, none}])},
     {"guards", [true, false, false], [ks_whole:adult(P) || P <- [#{age => 18, address => #{city => x}}, #{age => 3, address => #{city => x}}, #{}]]},
     {"string() spec UTF-8 boundary and OTP compatibility",
      [{ok, <<"Olá 🚀"/utf8>>}, {badtype, <<"string()">>}, {badtype, <<"string()">>}, {badtype, <<"string()">>},
       {ok, <<"a">>}, {badtype, <<"non_empty_str() where byte_size(Value) > 0">>}, {badtype, <<"string()">>},
       {ok, <<255>>}, {ok, "abc"}, {ok, ok}],
      [BadType(fun() -> ks_str_type:greet(<<"Olá 🚀"/utf8>>) end),
       BadType(fun() -> ks_str_type:greet(<<255>>) end),
       BadType(fun() -> ks_str_type:greet(<<16#ED, 16#A0, 16#80>>) end),
       BadType(fun() -> ks_str_type:greet("abc") end),
       BadType(fun() -> ks_str_type:nonempty(<<"a">>) end),
       BadType(fun() -> ks_str_type:nonempty(<<>>) end),
       BadType(fun() -> ks_str_type:nonempty(<<255>>) end),
       BadType(fun() -> ks_str_type:raw(<<255>>) end),
       BadType(fun() -> ks_str_type:legacy("abc") end),
       BadType(fun() -> ks_str_type:otp_path("foo/bar") end)]},
     {"string() sequence patterns, ++, in, and query codegen",
      {true, true, true, nomatch},
      {string:find(SeqCode, "<<_/utf8, T/binary>>") =/= nomatch,
       string:find(SeqCode, "<<(A)/binary, \"-\"/utf8, (B)/binary>>") =/= nomatch,
       string:find(SeqCode, "/utf8>><=S") =/= nomatch orelse string:find(SeqCode, "/utf8>> <= S") =/= nomatch,
       string:find(SeqCode, "characters_to_list")}},
     {"string() sequence functions (spec, inferred, tail-recursive 10k, prefix, query)",
      {0, 4, 5, 0, 5, 10000, 3, {str, nil, {list, 1}},
       [{http, <<"a.com">>}, {https, <<"b.com">>}, {ws, <<"c.com">>}, other],
       <<"olá-mundo"/utf8>>, [<<"a">>, <<"é"/utf8>>, <<"o">>], [empty, {a, <<"bc">>}, {accent, <<"é"/utf8>>, <<"!">>}, {<<"z">>, <<"!">>}]},
      {ks_str_seq:count_spec(<<>>),
       ks_str_seq:count_spec(<<"café"/utf8>>),
       ks_str_seq:count_spec(<<"Olá 🚀"/utf8>>),
       ks_str_seq:count_infer(<<>>),
       ks_str_seq:count_infer(<<"Olá 🚀"/utf8>>),
       ks_str_seq:count_tail(binary:copy(<<"é"/utf8>>, 10000)),
       ks_str_seq:list_len([1, 2, 3]),
       {ks_str_seq:both_ambig(<<>>), ks_str_seq:both_ambig([]), ks_str_seq:both_ambig([1, 2])},
       [ks_str_seq:prefix_match(X) || X <- [<<"http://a.com">>, <<"https://b.com">>, #{url => <<"ws://c.com">>}, <<"ftp://x">>]],
       ks_str_seq:join_spec(<<"olá"/utf8>>, <<"mundo">>),
       ks_str_seq:vowels(<<"café-bom"/utf8>>),
       [ks_str_seq:case_infer(X) || X <- [<<>>, <<"abc">>, <<"é!"/utf8>>, <<"z!">>]]}},
     {"string()/charlist() concrete Erlang spec emission", {true, true},
      {string:find(StrSpecErl, "unicode:unicode_binary()") =/= nomatch,
       string:find(StrSpecErl, "erlang:string()") =/= nomatch}},
     {"many lines", {5, {safe, <<"<a href=\"/\">\n  5\n</a>">>}}, ks_whole:page({r, 5})} | RouteTests ++ type_helpers() ++ grammars()].

%% Types of the program, in other modules, and the same function for some of them.
type_helpers() ->
    Order = "-module(ks_order).\n-type_helper(order).\n-type order() :: #{'__type__' := order, client := atom(), items := [number()]}.\n-export([new/1, add/2, total/1, twice/1, size/1]).\n-spec new(atom()) -> order().\nnew(C) -> #{'__type__' => order, client => C, items => []}.\n"
        "-spec add(order(), number()) -> order().\nadd(Self, P) -> Self#{items := [P | Self.items]}.\n-spec total(order()) -> number().\ntotal(Self) -> Self.items.sum().\n-spec twice(order()) -> number().\ntwice(Self) -> Self.total() * 2.\n-spec size(order()) -> non_neg_integer().\nsize(Self) -> Self.items.size().\n",
    Point = "-module(ks_point).\n-type_helper(point).\n-export([total/1]).\n-record(point, {x, y}).\n-spec total(#point{}) -> number().\ntotal(Self) -> Self#point.x + Self#point.y.\n",
    Ints = "-module(ks_ints).\n-type_helper(integer).\n-export([total/1, trim/1]).\n-spec total(integer()) -> integer().\ntotal(Self) -> Self.\n-spec trim(integer()) -> integer().\ntrim(Self) -> Self rem 10.\n",
    [ok = file:write_file("ks/" ++ N ++ ".ks", unicode:characters_to_binary(T)) || {N, T} <- [{"ks_order", Order}, {"ks_point", Point}, {"ks_ints", Ints}]],
    [ok = load(T, N) || {N, T} <- [{"ks_order", Order}, {"ks_point", Point}, {"ks_ints", Ints}]],
    ok = load("-module(ks_shop).\n-export([a/0, b/0, c/0]).\n-use_helper([ks_order, ks_point]).\n-use_helper(ks_ints).\n"
        "-spec a() -> {atom(), number(), number(), non_neg_integer(), non_neg_integer()}.\na() -> O = ks_order:new(ana)\n    .add(10)\n    .add(5),\n  {O.client, O.total(), O.twice(), O.size(), [1].size()}.\n"
        "-spec b() -> [number()].\nb() -> [ks_order:new(x).add(2), {point, 1, 2}, 7].map(X -> X.total()).\n"
        "-spec c() -> {integer(), string()}.\nc() -> {(123).trim(), \" a \".trim()}.\n", "ks_shop"),
    [{"helpers", {ana, 15, 30, 2, 1}, ks_shop:a()}, {"one function of many types", [2, 3, 7], ks_shop:b()}, {"a function that a type already had", {3, <<"a">>}, ks_shop:c()}].

grammars() ->
    ok = load("-module(ks_grammar).\n-export([sum/2]).\n\ngrammar\n    add <- A:num \"+\" B:num => sum(A, B) ;\n    num <- N:<[0-9]+> => binary_to_integer(N) ;\nend.\n\n-spec sum(integer(), integer()) -> integer().\nsum(A, B) -> A + B.\n", "ks_grammar"),
    Bad = load("-module(ks_grammar).\n\ngrammar\n  a <- b ;\nend.\n", "ks_grammar"),
    [{"grammar", {ok, 5}, ks_grammar:parse("2+3")}, {"an error in the line of the grammar", {error, "ks/ks_grammar.ks", 4}, Bad}].

%% The errors of the compiler are in the lines of the .ks.
lines() ->
    Head = "-module(ks_lines).\n-export([a/1]).\n-spec a(X) -> R when X :: term(), R :: term(). %% ~f\n",
    Line = fun(Text) ->
        Spec = case string:find(Text, "W ?= 3") of nomatch -> ""; _ -> "-spec a(X, Y, W) -> R when X :: term(), Y :: term(), W :: term(), R :: term(). " end,
        case load(Head ++ Spec ++ Text, "ks_lines") of {error, File, {L, _}} -> {File, L}; Other -> Other end
    end,
    [{T, {"ks/ks_lines.ks", L}, Line(T)} || {T, L} <- [
        {"a(X) -> X + Y.", 4}, {"a(X) ->\n  ~f\"{{X}} {{Y}}\".", 5}, {"a(X) ->\n  ~h\"\"\"\n  a\n  {{X}}\n  {{Y}}\n  \"\"\".", 8},
        {"a(X) ->\n  _ = ~f\"\"\"\n  a\n  b\\\\n\n  \"\"\",\n  {X, Y}.", 9}, {"a(X) ->\n  _ = ~f\"a\n b {{X}}\n\",\n  Y.", 8}, {"a(X) -> _ = ~f\"\\n\\n{{X}}\",\n  Y.", 5},
        {"a(X) ->\n  X.lists:map(Y -> Y)\n    .map(Y ->\n      Z).", 7}, {"a(X) ->\n  [from Y in X\n   where Z\n   select Y].", 6}, {"a(X) ->\n  [from Y in X\n   let W = Y\n   orderby W limit 1\n   select Z].", 8},
        {"a(X) ->\n  #{from Y in X\n   groupby Y\n   select 1},\n  Z.", 8}, {"a(X) ->\n  _ = X.b\n   ?? {X},\n  Z.", 7},
        {"a(X) ->\n  _ = X > 1\n   ? a\n   : b,\n  Z.", 8}, {"a(X) ->\n  _ = X in [1,\n   2], _ = #{a, % x\n   b\n  },\n  Z.", 9}, {"a(X,\n  Y ?= {1,\n  2},\n  W ?= 3 % x\n  ) ->\n  {X, Y, W, Z}.", 9}, {"a(X) ->\n  defer\n   b(Y),\n  X.", 6}, {"a(X) ->\n  defer ok,\n  X,\n  Z.", 7}, {"a(X) safecall ->\n  defer ok,\n  X; %a\na(_) ->\n  Z.", 8}, {"a(X) when X\n  in 1..\n  2 ->\n  Z.", 7},
        {"a(X) ->\n  #{\n    a.x := One,\n    b := Two,\n    a.y := Three\n  } = X,\n  {One, Two, Three, Z}.", 10},
        {"a(X) ->\n  #{\n    a.x := One,\n    a := Whole\n  } = X,\n  {One, Whole, Z}.", 9},
        {"a(X) ->\n  _ = \"a\"\n    \"b\",\n  _ = ~r\"\"\"\n  ^\\d+$\n  \"\"\",\n  {X, Z}.", 10}]].

%% Only the sugars (and UTF-8 string literals in .ks) change. One of each eight files of OTP, or all of them with KS_ALL.
native_ast() ->
    ErlOps = ['?=', '=', '!', 'orelse', 'andalso', '==', '/=', '=<', '<', '>=', '>', '=:=', '=/=',
              '++', '--', '+', '-', 'bor', 'bxor', 'bsl', 'bsr', 'or', 'xor', '*', '/', 'div', 'rem', 'band', 'and'],
    FrontCheck = case code:ensure_loaded(kylix_front) of
        {module, kylix_front} ->
            case erlang:function_exported(kylix_front, infix_info, 1) of
                true -> [{Op, kylix_front:infix_info(Op), kylix_ks:infix_info(Op)} || Op <- ErlOps, kylix_front:infix_info(Op) =/= kylix_ks:infix_info(Op)];
                false -> []
            end;
        _ -> []
    end,
    {ok, {ks_ternary, {1, 3}, _, _, _, {ks_ternary, {1, 11}, _, _, _, _, _}, _}} = kylix_ks:parse_expr("A ? B : C ? D : E"),
    {ok, {ks_setop, {1, 3}, union, {ks_tokens, {1, 1}, _}, {ks_setop, {1, 11}, intersect, {ks_tokens, {1, 9}, _}, {ks_tokens, {1, 21}, _}}}} = kylix_ks:parse_expr("A union B intersect C"),
    {ok, {ks_ternary, {1, 35}, _, {ks_compare_chain, {1, 1}, {ks_in, {1, 3}, false, _, _, _, _}, [{{'andalso', _}, {ks_is, {1, 22}, false, false, code, _, _, _, _}}]}, {ks_setop, _, union, _, {ks_setop, _, intersect, _, _}}, {ks_range, _, '..<', _, _, _}, _}} =
        kylix_ks:parse_expr("A in 1..10 andalso B is integer() ? L1 union L2 intersect L3 : 1..<5"),
    %% Grammar ambiguity: remote call a:b() inside ternary, macro ?B after string, not X vs X not in L
    {ok, {ks_tokens, {1, 1}, _}} = kylix_ks:parse_expr("\"a\" ?B"),
    {ok, {ks_ternary, _, _, _, _, _, _}} = kylix_ks:parse_expr("Ok ? a:b() : c:d()"),
    {ok, {ks_compare_chain, _, {ks_tokens, _, _}, [{{'not', _}, {ks_tokens, _, _}}]}} = kylix_ks:parse_expr("not X"),
    {ok, {ks_in, {1, 3}, true, _, _, _, _}} = kylix_ks:parse_expr("X not in [1, 2]"),
    %% Negative diagnostics with exact {Line, Col}
    {error, {1, 3, _}} = kylix_ks:parse_expr("A ? B"),
    {error, {1, 3, _}} = kylix_ks:parse_expr("A ? B : C", #{guard => true}),
    {error, {1, 2, _}} = kylix_ks:parse_expr("1..10", #{guard => true}),
    {error, {1, 2, _}} = kylix_ks:parse_expr("1...10"),
    {error, {1, 3, _}} = kylix_ks:parse_expr("X in andalso true"),
    %% Negative diagnostics for indexed access (#172)
    {error, {2, 10, _}} = kylix_ks:string("-spec f(list()) -> ok.\nf(X) -> X[].\n", "ix1.ks"),
    {error, {2, 10, _}} = kylix_ks:string("-spec f(list()) -> ok.\nf(X) -> X[1, 2].\n", "ix2.ks"),
    {error, {2, 10, _}} = kylix_ks:string("-spec f(list()) -> ok.\nf(X) -> X[A || A <- [1]].\n", "ix3.ks"),
    %% Static dispatch verification for #172
    {ok, IxMapCode} = kylix_ks:string("-module(ix_m).\n-spec f(#{atom() => integer()}, atom()) -> integer().\nf(M, K) -> M[K].\n", "ix_m.ks"),
    true = string:find(IxMapCode, <<"map_get(K, M)">>) =/= nomatch,
    {ok, IxListCode} = kylix_ks:string("-module(ix_l).\n-spec f([[integer()]]) -> integer().\nf(Mat) -> Mat[2][3].\n", "ix_l.ks"),
    true = string:find(IxListCode, <<"lists:nth(3, lists:nth(2, Mat))">>) =/= nomatch,
    {ok, IxOptMapCode} = kylix_ks:string("-module(ix_om).\n-spec f(#{atom() => integer()}, atom()) -> integer().\nf(M, K) -> M[K] ?? 0.\n", "ix_om.ks"),
    true = string:find(IxOptMapCode, <<"maps:get(K, M, undefined)">>) =/= nomatch,
    %% Negative diagnostics for match-else (#173)
    {error, {2, 21, _}} = kylix_ks:string("-spec f(tuple()) -> ok.\nf(X) -> {ok, V} = X else bad.\n", "me1.ks"),
    {error, {2, 21, _}} = kylix_ks:string("-spec f(tuple()) -> ok.\nf(X) -> {ok, V} = X else {}.\n", "me2.ks"),
    %% Simplified function type declarations (#174)
    {ok, Ft1} = kylix_ks:string("-module(ft1).\n-type where() :: {non_neg_integer(), non_neg_integer()}.\n-type find() :: (Data: binary, From: non_neg_integer) -> where | nomatch.\n", "ft1.ks"),
    true = string:find(Ft1, <<"fun((Data :: binary(), From :: non_neg_integer()) -> where() | nomatch)">>) =/= nomatch,
    {ok, Ft2} = kylix_ks:string("-module(ft2).\n-type path() :: string().\n-type cb() :: (path, json) -> ok.\n", "ft2.ks"),
    true = string:find(Ft2, <<"fun((path(), (binary())) -> ok)">>) =/= nomatch,
    {ok, Ft3} = kylix_ks:string("-module(ft3).\n-type curried() :: (integer) -> (binary) -> ok.\n-type maybe_fn() :: ((integer) -> ok) | none.\n", "ft3.ks"),
    true = string:find(Ft3, <<"fun((integer()) -> fun((binary()) -> ok))">>) =/= nomatch,
    true = string:find(Ft3, <<"(fun((integer()) -> ok)) | none">>) =/= nomatch,
    {ok, Ft4} = kylix_ks:string("-module(ft4).\n-export([apply_fn/2]).\n-spec apply_fn((integer) -> binary, integer()) -> binary().\napply_fn(F, X) -> F(X).\n", "ft4.ks"),
    true = string:find(Ft4, <<"-spec apply_fn(fun((integer()) -> binary()), integer()) -> binary().">>) =/= nomatch,
    {ok, FtOld} = kylix_ks:string("-module(ft5).\n-type old() :: fun((integer()) -> ok).\n", "ft5.ks"),
    true = string:find(FtOld, <<"fun((integer()) -> ok)">>) =/= nomatch,
    %% Negative diagnostics for #174
    {error, {3, _, _}} = kylix_ks:string("-module(ft_err1).\n-type box(T) :: {T}.\n-type bad() :: (box) -> ok.\n", "ft_err1.ks"),
    {error, {2, _, _}} = kylix_ks:string("-module(ft_err2).\n-type bad() :: (X: ) -> ok.\n", "ft_err2.ks"),
    %% Modern records: declaration, typed field access, immutable update (#175)
    {ok, Rec1} = kylix_ks:string(
        "-module(rec1).\n"
        "-export([run/0, check/1]).\n"
        "-record state { next: pos_integer = 1, blanks: non_neg_integer = 0, start: boolean = true }.\n"
        "-spec check(#state{}) -> boolean().\n"
        "check(S) when S.start =:= true -> S.next > 0;\n"
        "check(_) -> false.\n"
        "-spec run() -> {pos_integer(), non_neg_integer(), boolean(), boolean()}.\n"
        "run() ->\n"
        "    S0 = #state{},\n"
        "    S1 = S0{next = 5, blanks = 2},\n"
        "    S2 = S1{next += 1},\n"
        "    {S2.next, S2.blanks, S2.start, check(S2)}.\n", "rec1.ks"),
    true = string:find(Rec1, <<"-record(state,">>) =/= nomatch,
    true = string:find(Rec1, <<"S#state.start">>) =/= nomatch,
    true = string:find(Rec1, <<"S0#state{next = 5, blanks = 2}">>) =/= nomatch,
    %% Reject ambiguous record update when type is not statically known (#175)
    {error, {3, 10, _}} = kylix_ks:string("-module(rec_err).\n-spec f(map()) -> map().\nf(X) -> X{a = 1}.\n", "rec_err.ks"),
    %% Implicit field bindings in record & JSON map patterns (#176)
    {ok, Sh1} = kylix_ks:string(
        "-module(sh1).\n"
        "-record how { visible: boolean, tabs: boolean }.\n"
        "-spec f(#how{}) -> {boolean(), boolean()}.\n"
        "f(#how{Visible, Tabs}) -> {Visible, Tabs}.\n"
        "-spec g(json()) -> {json(), json()}.\n"
        "g(#{FirstName, Age}) -> {FirstName, Age}.\n", "sh1.ks"),
    true = string:find(Sh1, <<"#how{visible = Visible, tabs = Tabs}">>) =/= nomatch,
    true = string:find(Sh1, <<"\"first_name\"/utf8>> := FirstName">>) =/= nomatch,
    %% Reject underscore shorthand (#176)
    {error, {3, _, _}} = kylix_ks:string("-module(sh_err).\n-spec f(map()) -> ok.\nf(#{_Name}) -> ok.\n", "sh_err.ks"),
    %% Source spans preserved across multiline ~f"""...""" (#177)
    {error, {4, _, _}} = kylix_ks:string("-module(ml_err).\n-spec f(integer()) -> binary().\nf(X) ->\n    ~f\"\"\"\n    line1\n    {{X + }}\n    \"\"\".\n", "ml_err.ks"),
    %% Negative diagnostics for lazy queries (#178)
    {error, {2, _, _}} = kylix_ks:string("-spec f(list()) -> list().\nf(L) -> lazy from X in L orderby X select X.\n", "lazy_err1.ks"),
    {error, {2, _, _}} = kylix_ks:string("-spec f(list()) -> list().\nf(L) -> lazy from X in L groupby X select X.\n", "lazy_err2.ks"),
    %% Declared enums (-enum) and strict parenthesis-free -type (#180)
    {ok, En1} = kylix_ks:string(
        "-module(en1).\n"
        "-enum part_kind { string, int, path }.\n"
        "-type part :: binary | {part_kind, atom}.\n"
        "-type res :: {ok, part} | {error, 'custom_tag'} | none.\n"
        "-type port_num :: integer where Value > 0.\n", "en1.ks"),
    true = string:find(En1, <<"-type part_kind() :: string | int | path.">>) =/= nomatch,
    true = string:find(En1, <<"-type part() :: binary() | {part_kind(), atom()}.">>) =/= nomatch,
    true = string:find(En1, <<"-type res() :: {ok, part()} | {error, 'custom_tag'} | none.">>) =/= nomatch,
    true = string:find(En1, <<"-type port_num() :: pos_integer().">>) =/= nomatch,
    %% Negative diagnostics for #180: typo / undeclared atom, duplicate enum member, empty enum
    {error, {2, _, _}} = kylix_ks:string("-module(en_err1).\n-type bad :: strng.\n", "en_err1.ks"),
    {error, {2, _, _}} = kylix_ks:string("-module(en_err2).\n-enum dup { a, b, a }.\n", "en_err2.ks"),
    {error, {2, _, _}} = kylix_ks:string("-module(en_err3).\n-enum empty {}.\n", "en_err3.ks"),
    %% OTP string() vs charlist() boundary checks (#165)
    {error, {3, _, _}} = kylix_ks:string("-module(b1).\n-spec f() -> charlist().\nf() -> os:cmd(\"echo hi\").\n", "b1.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b2).\n-spec f() -> {ok, tuple()} | {error, einval}.\nf() -> inet:parse_ipv4_address(\"127.0.0.1\").\n", "b2.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b3).\n-spec f() -> {ok, tuple()} | {error, einval}.\nf() -> inet:parse_address(\"127.0.0.1\").\n", "b3.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b3b).\n-spec f() -> {ok, tuple()} | {error, einval}.\nf() -> inet:parse_ipv4strict_address(\"127.0.0.1\").\n", "b3b.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b3c).\n-spec f() -> {ok, tuple()} | {error, einval}.\nf() -> inet:parse_ipv6strict_address(\"::1\").\n", "b3c.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b3d).\n-spec f() -> {ok, tuple()} | {error, einval}.\nf() -> inet:getaddr(\"127.0.0.1\", inet).\n", "b3d.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b3e).\n-spec f() -> [charlist()].\nf() -> filelib:wildcard(\"*.yaml\").\n", "b3e.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b4).\n-spec f() -> integer().\nf() -> list_to_integer(\"42\").\n", "b4.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b5).\n-spec f() -> atom().\nf() -> erlang:list_to_atom(<<\"abc\">>).\n", "b5.ks"),
    {error, {3, _, _}} = kylix_ks:string("-module(b6).\n-spec f(string()) -> R when R :: term().\nf(S) -> os:cmd(S).\n", "b6.ks"),
    {ok, _} = kylix_ks:string("-module(b_ok1).\n-spec f(string()) -> charlist().\nf(S) -> os:cmd(S.to_charlist()).\n", "b_ok1.ks"),
    {ok, _} = kylix_ks:string("-module(b_ok2).\n-spec list_to_integer(string()) -> integer().\nlist_to_integer(S) -> binary_to_integer(S).\n-spec f() -> integer().\nf() -> list_to_integer(\"42\").\n", "b_ok2.ks"),
    %% Structured map field, record field, and optional union field inference across OTP boundary (#165)
    {error, {4, _, _}} = kylix_ks:string(
        "-module(b_map_bad).\n"
        "-type endpoint() :: #{host := string(), port := 1..65535}.\n"
        "-spec parse(endpoint()) -> R when R :: term().\n"
        "parse(Cfg) -> inet:parse_address(Cfg.host).\n", "b_map_bad.ks"),
    {ok, MapTrim} = kylix_ks:string(
        "-module(b_map_ok).\n"
        "-type endpoint() :: #{host := string(), port := 1..65535}.\n"
        "-spec parse(endpoint()) -> R when R :: term().\n"
        "parse(Cfg) -> inet:parse_address(Cfg.host.trim().to_charlist()).\n", "b_map_ok.ks"),
    true = string:find(MapTrim, <<"kylix_string:trim">>) =/= nomatch,
    {error, {4, _, _}} = kylix_ks:string(
        "-module(b_rec_bad).\n"
        "-record ep { host: string, port: integer }.\n"
        "-spec parse(#ep{}) -> R when R :: term().\n"
        "parse(R) -> inet:parse_address(R.host).\n", "b_rec_bad.ks"),
    %% Binary pattern inside list query emits `<-` when source is a list
    {ok, BinQ} = kylix_ks:string("-module(binq).\n-spec f([binary()]) -> [binary()].\nf(Ds) -> [from <<\"sha256:\", H/binary>> in Ds select H].\n", "binq.ks"),
    true = string:find(BinQ, <<"<- Ds">>) =/= nomatch,
    %% Value-parameterized refined type (#130): -type fixed_binary(N) :: binary() where byte_size(Value) === N.
    {ok, Fb} = kylix_ks:string(
        "-module(fb).\n"
        "-type fixed_binary(N) :: binary() where byte_size(Value) === N.\n"
        "-spec check(binary()) -> boolean().\n"
        "check(X) -> X is fixed_binary(4).\n"
        "-spec hash(fixed_binary(32)) -> ok.\n"
        "hash(_) -> ok.\n", "fb.ks"),
    true = string:find(Fb, <<"is_binary(V) andalso byte_size(V) =:= 4">>) =/= nomatch,
    true = string:find(Fb, <<"byte_size(V@1) =/= 32">>) =/= nomatch,
    true = string:find(Fb, <<"is_binary(V) andalso byte_size(V) =:= 32">>) =/= nomatch,
    %% Unbound variable inside where (not Value and not a type value param) is still rejected
    {error, {2, _, _}} = kylix_ks:string(
        "-module(fb_err).\n"
        "-type bad_t(N) :: binary() where byte_size(Value) === M.\n"
        "f(X) -> X is bad_t(4).\n", "fb_err.ks"),
    %% Exact guard check for maps with 4 optional keys (#130, previously capped at 3)
    {ok, OptMap} = kylix_ks:string(
        "-module(optm).\n"
        "-type cfg() :: #{a => integer(), b => integer(), c => integer(), d => integer()}.\n"
        "-spec ok_cfg(cfg()) -> boolean().\n"
        "ok_cfg(X) -> X is cfg().\n", "optm.ks"),
    true = string:find(OptMap, <<"map_size(V) =:= 4">>) =/= nomatch,
    [
        {"native AST precedence matches kylix_front", [], FrontCheck},
        {"native AST kylix precedence lattice",
            {{25, right}, {50, left}, {55, left}, {57, left}, {62, left}, {65, right}},
            {kylix_ks:infix_info('?'), kylix_ks:infix_info('in'), kylix_ks:infix_info('union'),
             kylix_ks:infix_info('intersect'), kylix_ks:infix_info('..'), kylix_ks:infix_info('??')}}
    ].

unchanged(Root) ->
    Every = case os:getenv("KS_ALL") of false -> 8; _ -> 1 end,
    Files = [F || {N, F} <- lists:enumerate(erl_files(Root)), N rem Every =:= 0],
    Changed = [F || F <- Files, {ok, B} <- [file:read_file(F)], is_list(unicode:characters_to_list(B)),
        string:find(B, <<"~\"">>) =:= nomatch,
        string:find(B, <<"string()">>) =:= nomatch,
        string:find(B, <<"++">>) =:= nomatch,
        string:find(B, <<"\"\"">>) =:= nomatch,
        case kylix_ks:file(F) of
            {ok, Made} ->
                [_, First] = binary:split(Made, <<"\n">>),
                [_, Rest] = binary:split(First, <<"\n">>),
                case {erl_scan:string(unicode:characters_to_list(B)), erl_scan:string(unicode:characters_to_list(Rest))} of
                    {{ok, T1, _}, {ok, T2, _}} -> norm_tokens(T1) =/= norm_tokens(T2);
                    _ -> true
                end;
            _ -> true
        end],
    [{"files of Erlang", {true, []}, {length(Files) > 50, Changed}}].

norm_tokens([]) -> [];
norm_tokens([{'<<', _}, {'>>', _} | T]) -> [{str_lit, ""} | norm_tokens(T)];
norm_tokens([{'<<', _}, {string, _, S}, {'/', _}, {atom, _, utf8} | T]) ->
    {Str, Rest} = norm_utf8_bin(T, [S]),
    [{str_lit, Str} | norm_tokens(Rest)];
norm_tokens([{string, _, S} | T]) ->
    {Str, Rest} = norm_adj_str(T, [S]),
    [{str_lit, Str} | norm_tokens(Rest)];
norm_tokens([{K, _, V} | T]) -> [{K, V} | norm_tokens(T)];
norm_tokens([{K, _} | T]) -> [K | norm_tokens(T)].

norm_utf8_bin([{',', _}, {string, _, S}, {'/', _}, {atom, _, utf8} | T], Acc) -> norm_utf8_bin(T, [S | Acc]);
norm_utf8_bin([{'>>', _} | T], Acc) -> {lists:append(lists:reverse(Acc)), T};
norm_utf8_bin(T, Acc) -> {lists:append(lists:reverse(Acc)), T}.

norm_adj_str([{string, _, S} | T], Acc) -> norm_adj_str(T, [S | Acc]);
norm_adj_str(T, Acc) -> {lists:append(lists:reverse(Acc)), T}.

erl_files(Root) -> [F || D <- ["boot", "test", "build/otp/lib/*/src"], F <- filelib:wildcard(filename:join([Root, D, "*.erl"])),
    string:find(F, "/lib/kylix-") =:= nomatch].
