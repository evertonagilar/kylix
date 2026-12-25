%%%-------------------------------------------------------------------
%%% The sources of Kylix, .ks (lib/kylix_ks.erl). Runs on Kylix and on the
%%% official Erlang, with the same results: what is made is common Erlang.
%%%-------------------------------------------------------------------
-module(kylix_ks_test).
-export([run/1]).

%% Root: the folder of Kylix, with files of Erlang that have to stay as they are.
run(Root) ->
    ok = filelib:ensure_dir("ks/x"),
    Tests = [value(E, V) || {E, V} <- values()] ++ [{S, E, mistake(S)} || {S, E} <- mistakes()] ++ whole() ++ lines() ++ unchanged(Root),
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
    {"~f\"a\n{{Age}}\n\"", <<"a\n41\n">>},
    %% Where an expression ends
    {"~f\"{{map_size(#{a => #{b => 1}})}}\"", <<"1">>}, {"~f\"{{ element(1, {a, {b}}) }}\"", <<"a">>}, {"~f\"{{\\\"}}\\\"}}\"", <<"}}">>}, {"~f\"{{\\\"{{\\\"}}\"", <<"{{">>},
    {"~f\"{{case Age of 41 -> ~f|n {{Age}}|; _ -> no end}}\"", <<"n 41">>}, {"~f\"{{begin X1 = Age, X1 end}}\"", <<"41">>},
    {"~f\"{{?NUM + 1}} {{?NAMED(Age)}}\"", <<"8 <41>">>}, {"~f\"{\\\"a\\\":{\\\"b\\\":{{Age}}}}\"", <<"{\"a\":{\"b\":41}}">>},
    %% Formats
    {"~f\"{{Price:.2f}} {{Age:.1f}} {{-Price:.0f}}\"", <<"19.90 41.0 -20">>}, {"~f\"{{Age:05d}} {{-Age:05d}} {{Age:01d}}\"", <<"00041 -0041 41">>},
    {"~f\"{{255:X}} {{255:x}} {{255:04X}} {{-255:06x}} {{5:b}} {{5:08b}}\"", <<"FF ff 00FF -000ff 101 00000101">>},
    {"~f\"[{{Name:<9}}] [{{Name:>9}}] [{{Name:<2}}] [{{Price:>8.2f}}] [{{Age:<4X}}]\"", <<"[Zé <b>   ] [   Zé <b>] [Zé <b>] [   19.90] [29  ]"/utf8>>},
    {"~f\"{{ {a, \\\"b\\\", <<1>>}:p}} {{User.city:p}}\"", <<"{a,\"b\",<<1>>} #{name => <<\"Rio\">>}">>}, {"~f\"{{maps:size(User):03d}} {{lists:max([1, 2])}}\"", <<"005 2">>},
    %% What has no text
    {"~f\"{{#{}}}\"", error}, {"~f\"{{{a, 1}}}\"", error}, {"~f\"{{self()}}\"", error}, {"~f\"{{Html}}\"", error}, {"~f\"{{[16#D800]}}\"", badarg}, {"~f\"{{[[<<255>>]]}}\"", badarg},
    %% HTML
    {"~h|<p class=\"x\">{{Name}}</p>|", {safe, <<"<p class=\"x\">Zé &lt;b&gt;</p>"/utf8>>}}, {"~h|{{Html}}{{Age}} {{Price}}|", {safe, <<"<i>41 19.9">>}},
    {"~h|{{Bad}}|", {safe, <<"&lt;script&gt;&quot;&#39;&amp;">>}}, {"~h|{{binary_to_list(Bad)}}{{'<'}}|", {safe, <<"&lt;script&gt;&quot;&#39;&amp;&lt;">>}},
    {"~h|<ul>{{[~h(<li>{{I}}</li>) \\|\\| I <- [1, \"<\"]]}}</ul>{{[]}}|", {safe, <<"<ul><li>1</li><li>&lt;</li></ul>">>}},
    {"~h|{{Bad:<20}}{{ {'<'}:p}}{{Price:.2f}}|", {safe, <<"&lt;script&gt;&quot;&#39;&amp;         {&#39;&lt;&#39;}19.90">>}},
    {"~h|{{ {safe, [\"<\", <<\"b\">>]} }}|", {safe, <<"<b">>}}, {"~h|{{#{}}}|", error},
    %% Fields
    {"User.name", <<"Ana">>}, {"User.city.name", <<"Rio">>}, {"User.'end'", 1}, {"User.end", 1}, {"User.name =:= ~\"Ana\"", true}, {"{User.end, User.city.name}", {1, <<"Rio">>}},
    {"User.city#{name := 1}", #{name => 1}}, {"User.f(User.end)", 2}, {"User.m:to_list(a)", error}, {"(User.m):max([1, 2])", 2}, {"User.m:max([1, 2])", 2},
    {"User.nothing", {badkey, nothing}}, {"?USER.name", <<"Ana">>}, {"if User.end =:= 1 -> yes; true -> no end", yes},
    {"(fun(R) -> {R#?REC.b, R#rec.b} end)({rec, 1, 2})", {2, 2}},
    {"[X.a || X <- [#{a => 1}, #{a => 2}]]", [1, 2]},
    %% What is not a sugar
    {"{\"~f{{a}}\", $~, '~f\"', ~\"{{a}}\", ~b\"\\\"~f\", ~B\"\\\", ~S(~h|), \"User.name\"} % ~f\" User.name", {"~f{{a}}", $~, '~f"', <<"{{a}}">>, <<"\"~f">>, <<"\\">>, "~h|", "User.name"}},
    {"\"\"\"\n  ~f\"{{x}}\"\n  \"\"\"", "~f\"{{x}}\""}, {"{1.5, #{a => 1}, $\\\", ~f\"a\"}", {1.5, #{a => 1}, $", <<"a">>}}
].

value(Text, Expected) ->
    Source = ["-module(ks_case).\n-export([f/0]).\n-define(NUM, 7).\n-define(NAMED(X), ~f\"<{{X}}>\").\n-define(USER, User).\n-record(rec, {a, b}).\n-define(REC, rec).\n",
        "f() ->\n    Name = ~\"Zé <b>\", Age = 41, Price = 19.9, Html = {safe, <<\"<i>\">>}, Bad = <<\"<script>\\\"'&\">>,\n",
        "    User = #{name => <<\"Ana\">>, city => #{name => <<\"Rio\">>}, 'end' => 1, f => fun(X) -> X + 1 end, m => lists},\n",
        "    _ = {Name, Age, Price, Html, Bad, User},\n    ", Text, "\n    ."],
    Got = case load(Source, "ks_case") of
        ok -> try ks_case:f() catch error:E -> case is_atom(E) orelse element(1, E) =:= badkey of true when E =/= function_clause, E =/= undef -> E; _ -> error end end;
        Other -> Other
    end,
    {Text, Expected, Got}.

load(Source, Name) ->
    case kylix_ks:string(lists:flatten(Source), Name ++ ".ks") of
        {ok, Erlang} ->
            ok = file:write_file("ks/" ++ Name ++ ".erl", Erlang),
            case compile:file("ks/" ++ Name ++ ".erl", [binary, return, nowarn_unused_vars, nowarn_unused_function]) of
                {ok, M, Beam, _} -> code:purge(M), {module, M} = code:load_binary(M, Name, Beam), ok;
                {error, [{File, [{At, _, _} | _]} | _], _} -> {error, File, At}
            end;
        Error -> Error
    end.

%% {Source, the place and the beginning of the message}
mistakes() -> [
    {"a() -> ~f\"x {{A\".", {1, 10, "\"{{\" without an expression"}}, {"a() ->\n  ~h|{{1 +}}|.", {2, 5, "\"{{\" without an expression"}},
    {"a() -> ~f\"{{}}\".", {1, 10, "\"{{\" without an expression"}}, {"a() -> ~f\"a\"x.", {1, 10, "~f takes nothing after the text"}},
    {"a() -> \"b.", {1, 9, "unterminated string"}}, {"a() -> ~f\"{{X:9q}}\".", {1, 10, "\"{{\" without an expression"}}].

mistake(Source) ->
    case kylix_ks:string(Source, "x.ks") of
        {error, {L, C, Text}} -> {_, {_, _, E}} = lists:keyfind(Source, 1, mistakes()), {L, C, lists:sublist(Text, length(E))};
        Other -> Other
    end.

%% A module with guards, records, macros and a text of many lines.
whole() ->
    ok = load("%% A comment: ~f\"{{x}}\n-module(ks_whole).\n-export([adult/1, page/1]).\n-record(r, {a :: integer()}).\n-spec adult(map()) -> boolean().\n"
        "adult(P) when P.age >= 18, P.address.city =/= none -> true;\nadult(_) -> false.\n"
        "page(R) -> {R#r.a, ~h\"\"\"\n    <a href=\"/\">\n      {{R#r.a}}\n    </a>\n    \"\"\"}.\n", "ks_whole"),
    [{"guards", [true, false, false], [ks_whole:adult(P) || P <- [#{age => 18, address => #{city => x}}, #{age => 3, address => #{city => x}}, #{}]]},
     {"many lines", {5, {safe, <<"<a href=\"/\">\n  5\n</a>">>}}, ks_whole:page({r, 5})}].

%% The errors of the compiler are in the lines of the .ks.
lines() ->
    Head = "-module(ks_lines).\n-export([a/1]).\n%% ~f\n",
    Line = fun(Text) -> case load(Head ++ Text, "ks_lines") of {error, File, {L, _}} -> {File, L}; Other -> Other end end,
    [{T, {"ks_lines.ks", L}, Line(T)} || {T, L} <- [
        {"a(X) -> X + Y.", 4}, {"a(X) ->\n  ~f\"{{X}} {{Y}}\".", 5}, {"a(X) ->\n  ~h\"\"\"\n  a\n  {{X}}\n  {{Y}}\n  \"\"\".", 8},
        {"a(X) ->\n  _ = ~f\"\"\"\n  a\n  b\\\\n\n  \"\"\",\n  {X, Y}.", 9}, {"a(X) ->\n  _ = ~f\"a\n b {{X}}\n\",\n  Y.", 8}, {"a(X) -> _ = ~f\"\\n\\n{{X}}\",\n  Y.", 5}]].

%% Only the sugars change. One of each eight files of OTP, or all of them with KS_ALL.
unchanged(Root) ->
    Every = case os:getenv("KS_ALL") of false -> 8; _ -> 1 end,
    Files = [F || {N, F} <- lists:enumerate(erl_files(Root)), N rem Every =:= 0],
    Changed = [F || F <- Files, {ok, B} <- [file:read_file(F)], is_list(unicode:characters_to_list(B)),
        case kylix_ks:file(F) of
            {ok, Made} -> [_, First] = binary:split(Made, <<"\n">>), [_, Rest] = binary:split(First, <<"\n">>), Rest =/= <<B/binary, "\n">>;
            _ -> true
        end],
    [{"files of Erlang", {true, []}, {length(Files) > 50, Changed}}].

erl_files(Root) -> [F || D <- ["src", "lib", "test", "build/otp/lib/*/src"], F <- filelib:wildcard(filename:join([Root, D, "*.erl"]))].
