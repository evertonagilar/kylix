%%%-------------------------------------------------------------------
%%% The source of Kylix, .ks: Erlang with more ways of writing.
%%%
%%%   ~f"Olá, {{Name}}! {{Price:.2f}}"    a text, as a binary in UTF-8
%%%   ~h|<p class="x">{{Name}}</p>|       {safe, Html}, with the values escaped
%%%   ~i"{{Name}}: {{Body}}\n"            the same text as a list of its parts, for what is sent or written
%%%   User.city.name   Json."name"        map_get(name, map_get(city, User))
%%%   User?.city   Port ?? 8080           undefined instead of an error, and a value for it
%%%   A === B   A !== B   A != B          A =:= B   A =/= B   A =/= B
%%%   f(X -> X * 2)   f((X, Y) -> X + Y)  fun(X) -> X * 2 end
%%%   List.map(F).sum()                   functions by the type of the value: methods, below
%%%   [from X in L where X > 0 select X]  comprehensions in the order of reading, with orderby and more
%%%   X in 1..10   Role not in [a, b]      comparisons, in guards too; 1..10 alone is a list
%%%   Ok ? A : B   #{a, b}                case Ok of ... end; a set, #{a => [], b => []}
%%%   f(X, Y ?= 1) -> ...                 f(X) -> f(X, 1). before it; or in a -spec, Y :: t() ?= 1
%%%   connect(Host, Secure := true)       an argument by its name, in any order
%%%   defer file:close(F), ...            try ... after file:close(F) end
%%%   f(X) safecall -> ...                {ok, Value} or {error, Reason}, and never an exception
%%%   -route({"/", [get], index}).         validated at compile time (header-only)
%%%   <<#packet{id = Id}/proto, T/binary>>  the fields of a -proto(packet, {id :: u32(), ...})
%%%   -type t() :: T where Value > 0.      a type with a test, that a -spec asks of the arguments
%%%   X is port()   X is not port()       whether a value is of a type
%%%   grammar ... end.                    -grammar(...) of kylix_grammar
%%%   -configfile(config, app_config).    config.server.port in all the modules of the application
%%%   -kv(products, string, product).     kylix_kv:get(products, "P-1") in all the modules of the application
%%%   -session(user_session).             session.data.theme, and kylix_session:update(#{theme => "dark"}), in the same functions as principal
%%%   principal.subject.id                who asks, in a function that a request of a -policy runs
%%%
%%% It becomes Erlang, that any Erlang/OTP 27 or later compiles. Only these
%%% places change: the rest of the text is the same, comments and macros
%%% too, and each line stays in its place. See docs/ARQUITETURA.md, 4.4.
%%%-------------------------------------------------------------------
-module(kylix_ks).
-export([file/1, file/2, string/2, string/3, translate/3, facts/1, facts/2, facts_string/2, facts_string/3, is_made/1, parse_expr/1, parse_expr/2, infix_info/1, infix_operators/0]).
-export_type([checks/0, ks_expr/0, module_facts/0]).

-define(MADE, "%% Made by kylix erl. Change the .ks instead.").
-define(FORMAT, "^(.*):([<>]\\d+)?(p|\\.\\d+f|0\\d+[dxXb]|[dxXb])?$").

-type result() :: {ok, Erlang :: binary()} | {error, {Line :: pos_integer(), Column :: pos_integer(), erlang:string()}}.
%% A token of erl_scan, or {group, Open, Inside, Close}.
-type element() :: tuple().
-type place() :: erl_anno:location().
%% The Erlang that comes out.
-type code() :: unicode:chardata().
%% Static type tracked by the compile-time propagation engine (used by #153, #152, #154).
%% json has texts as keys in all its levels. {dict, V} only in the first one: its values are V, with their own keys.
-type static_type() :: string | binary | json | {dict, static_type()} | {list, static_type()} | list | {map, #{atom() | binary() => static_type()}} | {typed_map, module() | self, atom()} | map | set | integer | float | atom | boolean | {tuple, [static_type()]} | tuple | regex | {record, atom()} | {fun_ref, atom()} | {remote_ref, module(), atom()} | {typevar, atom()} | any.
-type ks_val() :: atom() | number() | bitstring() | [ks_val()] | tuple() | #{ks_val() => ks_val()}.
-type helper_key() :: atom() | tuple().
-type prop_owner() :: {type | record, atom()}.
-type prop_key() :: atom() | binary().
-type prop_map() :: #{prop_key() => map()}.
-type prop_table() :: #{prop_owner() => prop_map()}.
%% See forms/2.
-type state() :: #{used := [helper_key()], next := pos_integer(), params := [atom()], define := boolean(), functions := #{{atom(), arity()} => true}, helpers := [helper()],
    specs := #{{atom(), arity()} => {[static_type()], static_type()}}, env := #{atom() => static_type()}, expect := static_type()}.
%% L.map(X -> E).filter(Y -> C): the generators and filters, with a comma before each but the first, what goes to the list,
%% and the variables. Effects: whether one of the functions may have them.
-type chain() :: {chain, Parts :: code(), {var, atom()} | {value, code()}, Used :: [atom()], Effects :: boolean()}.
-type helper() :: {Type :: atom(), module() | self, [{atom(), arity()}]}.
%% What is around: in a macro there are fewer forms, and in an if the ; begins another guard.
-type where() :: code | define | 'if'.
%% Structured Kylix expression AST produced by the native Pratt/recursive-descent parser (#171).
-type ks_expr() ::
    {ks_tokens, place(), [element()]}
  | {ks_ternary, place(), [element()], ks_expr(), ks_expr(), ks_expr(), [element()]}
  | {ks_compare_chain, place(), ks_expr(), [{element(), ks_expr()}]}
  | {ks_in, place(), boolean(), [element()], ks_expr(), ks_expr(), [element()]}
  | {ks_is, place(), boolean() | as, boolean(), where(), [element()], ks_expr(), [element()], [element()]}
  | {ks_setop, place(), atom(), ks_expr(), ks_expr()}
  | {ks_range, place(), '..' | '..<', [element()], ks_expr(), ks_expr()}.
%% Of a query: {Word, Place, Elements} or {source, Place, Pattern, List}.
-type part() :: {atom(), place(), [element()]} | {source, place(), [element()], [element()]}
    | {join, cross | inner | left | right | full, place(), [element()], [element()], none | [element()]}.

%% What a running program checks of a -spec whose types have where: the arguments and the results, the arguments, or nothing.
%% The -checks(...) of a module is for it alone, and comes before the option.
-type checks() :: full | on | off.
-type pos_map() :: #{line := pos_integer(), column := pos_integer()}.
-type call_fact() :: #{kind := local | remote | dynamic | fun_ref | remote_fun_ref,
    module := atom() | self | none, name := atom() | none, arity := non_neg_integer() | none,
    line := pos_integer(), column := pos_integer(),
    certainty := resolved | unknown, reason := none | dynamic_apply | dynamic_callee}.
-type type_fact() :: #{name := atom(), arity := non_neg_integer(), kind := type | opaque | nominal | enum,
    line := pos_integer(), column := pos_integer(), exported := boolean(), text := erlang:string()}.
-type route_fact() :: #{path := erlang:string(), methods := [atom()], handler := atom(),
    line := pos_integer(), column := pos_integer(), policy => atom()}.
-type func_fact() :: #{name := atom(), arity := non_neg_integer(), visibility := public | private,
    origin := authored | generated, line := pos_integer(), column := pos_integer(),
    spec_status := declared | missing, spec_params := [erlang:string()], spec_returns := erlang:string(),
    calls := [call_fact()]}.
%% The code is stable, and is of the catalog of kylix_diag.
-type error_fact() :: #{line := pos_integer(), column := pos_integer(), code := binary(), message := erlang:string()}.
-type sql_fact() :: #{
    name := atom(),
    kind := sql_kind(),
    effect := sql_effect(),
    result_mode := sql_mode(),
    target_record := atom(),
    has_returning := boolean(),
    projections := [sql_proj()],
    params := [atom()],
    tables := [binary()],
    line := pos_integer(),
    column := pos_integer()
}.
%% What a -policy asks for. A callback of this module has no module here.
-type policy_fact() :: #{name := atom(), authenticated := boolean(), principals := [atom()], roles := [binary()], permissions := [binary()],
    authorizer := atom(), authorize := none | atom() | {module(), atom()}, line := pos_integer(), column := pos_integer()}.
%% A -configfile (#252): what it declares, and never what the file has. Hook: the module has Name.loaded/1.
-type context_fact() :: #{name := atom(), type := atom(), resource := erlang:string(), hook := boolean(), line := pos_integer(), column := pos_integer()}.
%% A -kv (#253): the store and its types. Where the entries are is of the configuration.
-type store_fact() :: #{name := atom(), key := binary(), value := binary(), line := pos_integer(), column := pos_integer()}.
%% A -session (#255): the type of what the application keeps, and never what is kept.
-type session_fact() :: #{type := atom(), line := pos_integer(), column := pos_integer()}.
-type module_facts() :: #{module := atom() | none, file := erlang:string(), language := ks | erl,
    exports := all | [{atom(), arity()}], export_types := [{atom(), arity()}],
    includes := [erlang:string()], attributes := [{atom(), pos_map()}],
    routes := [route_fact()], types := [type_fact()], functions := [func_fact()],
    sqls => [sql_fact()], policies => [policy_fact()], protected => boolean(), behaviours => [atom()], contexts => [context_fact()], stores => [store_fact()], sessions => [session_fact()],
    errors := [error_fact()], completeness := complete | partial}.

-spec file(file:filename()) -> result().
file(File) -> file(File, #{}).

-spec file(file:filename(), #{checks => checks()}) -> result().
file(File, Options) ->
    case file:read_file(File) of
        {ok, B} ->
            case unicode:characters_to_list(B) of
                Text when is_list(Text) -> string(Text, File, Options);
                _ -> {error, {1, 1, "the file is not UTF-8"}}
            end;
        {error, E} -> {error, {1, 1, file:format_error(E)}}
    end.

-spec string(unicode:chardata(), unicode:chardata()) -> result().
string(Text, File) -> string(Text, File, #{}).

-spec string(unicode:chardata(), unicode:chardata(), #{checks => checks()}) -> result().
string(Text, File, Options) ->
    case translate(Text, File, Options) of
        {error, #{line := L, column := C, message := Why}} -> {error, {L, C, Why}};
        Made -> Made
    end.

%% As string/3, and the error has its code too.
-spec translate(unicode:chardata(), unicode:chardata(), #{checks => checks()}) -> {ok, binary()} | {error, error_fact()}.
translate(Text, File, Options) ->
    forget(),
    try translated(Text, File, Options) after forget() end.

-spec translated(unicode:chardata(), unicode:chardata(), #{checks => checks()}) -> {ok, binary()} | {error, error_fact()}.
translated(Text, File, Options) ->
    case scan(sql_preprocess(grammar(Text))) of
        {ok, Tokens} ->
            try
                Trees = contexts([tree(F) || F <- forms(Tokens, [])], File),
                RoutesTrees = routes(Trees),
                IsWeb = RoutesTrees !== Trees orelse Trees.any(F -> case attribute(F) of {route, _, _, _} -> true; _ -> false end),
                {TreesNoProps, PropForms, OwnProps} = extract_properties(RoutesTrees),
                {TreesWithSql, SqlFunForms} = expand_sql_forms(TreesNoProps, OwnProps, File),
                memory(own_props, fun() -> OwnProps end),
                Routed = fun_types(TreesWithSql ++ SqlFunForms ++ PropForms),
                Dir = filename:dirname(File),
                memory(dir, fun() -> Dir end),
                memory(own, fun() -> Routed end),
                {Named, ByName, AboutNames} = named([erlang_type(F) || F <- protos(Routed, File)]),
                {Plain, Signed} = signatures(Named),
                %% The last one is the function, and the others are of its ?=.
                Made = [{I > 1, is_safe(D), safecall(D)} || F <- into_json(Plain), {I, D} <- lists:reverse(lists:enumerate(lists:reverse(defaults(F, Signed, ByName))))],
                Forms = [F || {_, _, F} <- Made],
                once(Forms),
                IsKs = reject_strict_types_flag(Trees, File, Options),
                {Checked, Asked} = checked(Made, Plain, IsKs ? checks_of(Trees, Options) : off),
                %% A module with routes has what the request and the answer of kylix_flash do.
                {Type, Exports} = own_type(Forms),
                Specs = module_specs(Plain),
                S0 = #{used => Asked, next => 1, params => [], define => false, functions => maps:without(Exports, functions(Forms)),
                    helpers => [{T, self, Exports} || T <- Type] ++ lists:append([type_helpers(F, File) || F <- Forms]) ++ [type_helper(M, filename:dirname(File), {1, 1}) || IsWeb, M <- [kylix_request, kylix_response]],
                    specs => Specs, env => #{}, expect => any},
                memory(helpers, fun() -> map_get(helpers, S0) end),
                OwnTypes = [N || F <- TreesWithSql, {N, _} <- own_types(F)],
                HasJson = {json, 0} not in OwnTypes,
                HasString = {string, 0} not in OwnTypes,
                HasCharlist = {charlist, 0} not in OwnTypes,
                %% For the Erlang compiler: json() -> binary(), string() -> unicode:unicode_binary(), charlist() -> erlang:string().
                Last = [concrete(F, fun
                    (json, []) when HasJson -> "binary()";
                    (string, []) when HasString -> "unicode:unicode_binary()";
                    (charlist, []) when HasCharlist -> "erlang:string()";
                    (_, _) -> none
                end) || F <- grammar_transform(Checked)],
                PropUsed = [{prop_setter, Owner, K} || {Owner, Fields} <- maps:to_list(OwnProps), {K, #{has_setter := true}} <- maps:to_list(Fields)],
                {Code0, #{used := Used0}} = lists:mapfoldl(fun form/2, S0, [infix(F) || F <- Last]),
                IsKs andalso check_strict_contracts(TreesWithSql, Made, Specs, File),
                Used = PropUsed ++ Used0,
                About = [about_types(TreesWithSql, Used, OwnProps), AboutNames, IsKs ? ". -compile(type_errors)" : ""],
                Code = [case attribute(F) of {module, _, _, _} -> [Before, After] = string:split(C, ".", trailing), [Before, About, ".", After]; _ -> C end || {F, C} <- lists:zip(Last, Code0)],
                First = io_lib:format("~ts\n-file(~tp, 0).\n", [?MADE, str(File)]),
                {ok, unicode:characters_to_binary([First, Code, "\n", helpers(Used)])}
            catch throw:{?MODULE, {L, C}, ErrorCode, Why} -> {error, error_fact(L, C, ErrorCode, str(Why))}
            end;
        {error, {{L, C}, M, Why}} -> {error, error_fact(L, C, "KYLIX-PARSE-ERROR", str(M:format_error(Why)))}
    end.

-spec error_fact(pos_integer(), pos_integer(), binary(), erlang:string()) -> error_fact().
error_fact(L, C, Code, Message) -> #{line => L, column => C, code => Code, message => Message}.

-spec str(unicode:chardata()) -> erlang:string().
str(X) -> unicode:characters_to_list(X).

-spec atom_join(unicode:chardata()) -> atom().
atom_join(X) -> list_to_atom(str(X)).

%% Whether a file was made here, and may be made again.
-spec is_made(file:filename()) -> boolean().
is_made(File) ->
    case file:read_file(File) of {ok, B} -> string:prefix(B, ?MADE) !== nomatch; _ -> false end.

-spec fail(place(), io:format(), [ks_val()]) -> no_return().
fail(At, Format, Args) -> throw({?MODULE, At, error_code(Format), io_lib:format(Format, Args)}).

%% The code of an error is of its format, that only this file writes: a name of the program cannot change it.
%% The first text that the format has decides.
-spec error_code(io:format()) -> binary().
error_code(Format) ->
    Text = unicode:characters_to_binary(Format),
    [Code | _] = [C || {C, Words} <- families(), lists:any(W -> binary:match(Text, W) !== nomatch, Words)] ++ ["KYLIX-SYNTAX"],
    Code.

-spec families() -> [{Code :: binary(), [binary()]}].
families() ->
    [{"KYLIX-SQL-REMOVED-API", ["_sql/3 was removed"]},
     {"KYLIX-SPEC-MISSING", ["must have a -spec"]},
     {"KYLIX-TYPE-FORBIDDEN", ["() is not allowed in .ks", "strict_types was removed"]},
     {"KYLIX-TYPE-STRING-BOUNDARY", ["expects a charlist()"]},
     {"KYLIX-ROUTE-INLINE", ["inline route syntax"]},
     {"KYLIX-SEC-MISSING-POLICY", ["requires an explicit policy"]},
     {"KYLIX-SEC-UNKNOWN-POLICY", ["references unknown -policy"]},
     {"KYLIX-SEC-INVALID-PRINCIPAL", ["invalid principal_kind"]},
     {"KYLIX-ROUTE-INVALID", ["-route", "answers a route"]},
     {"KYLIX-SEC-INVALID-ATTR", ["-auth", "-policy"]},
     {"KYLIX-SQL-INVALID", ["SQL", "-sql", "SELECT", "INSERT", "UPDATE", "DDL", "DML", "CREATE", "DROP"]},
     {"KYLIX-TYPE-REFINED", ["predicate", "no value is a "]},
     {"KYLIX-KV-INVALID", ["-kv", "the store ~ts", "is the name of a store"]},
     {"KYLIX-SESSION-INVALID", ["-session", "session: "]},
     {"KYLIX-CONTEXT-INVALID", ["-configfile", "is the name of a context", "context ~ts", "a hook of "]},
     {"KYLIX-ENUM-INVALID", ["enum "]},
     {"KYLIX-PROPERTY-INVALID", ["property", "getter", "setter"]},
     {"KYLIX-TYPE-UNKNOWN", ["unknown type", "there is no type", "expects ~w type argument"]}].

%% -------------------------------------------------------------------
%% ~f and ~h with the escapes of ~b: \n, \", \x{E9}; ~r verbatim as ~B.
%%
%% erl_scan reads the sigils that it does not know as they are written, and a
%% \" would end them. So ~f/~h get a ~b in their place, ~r gets a ~B, and
%% the names come back after it, in the same order.
%% -------------------------------------------------------------------

-spec scan(erlang:string()) -> {ok, [element()]} | {error, {place(), module(), ks_val()}}.
scan(Text) ->
    {Text1, {NamesB, NamesBigB}} = hide(str(Text), [], {[], []}),
    case erl_scan:string(Text1, {1, 1}, [text, return]) of
        {ok, Tokens, _} -> {ok, show(Tokens, NamesB, NamesBigB)};
        {error, Why, _} -> {error, Why}
    end.

-spec show([element()], [atom()], [atom()]) -> [element()].
show([{sigil_prefix, A, b} | T], [Name | Bs], BigBs) -> [{sigil_prefix, A, Name} | show(T, Bs, BigBs)];
show([{sigil_prefix, A, 'B'} | T], Bs, [Name | BigBs]) -> [{sigil_prefix, A, Name} | show(T, Bs, BigBs)];
show([{atom, A, Name} = H | T], Bs, BigBs) ->
    case atom_to_binary(Name, utf8) of
        <<"$ktilde">> -> [{'~', erl_anno:set_text([$~], A)} | show(T, Bs, BigBs)];
        _ -> [H | show(T, Bs, BigBs)]
    end;
show([H | T], Bs, BigBs) -> [H | show(T, Bs, BigBs)];
show([], _, _) -> [].

%% Goes over comments, texts and characters, where a ~f is no sigil.
-spec hide(erlang:string(), Acc :: erlang:string(), {[atom()], [atom()]}) -> {erlang:string(), {[atom()], [atom()]}}.
hide([$% | _] = Text, Acc, Names) ->
    {Comment, Rest} = lists:splitwith(C -> C !== $\n, Text),
    hide(Rest, lists:reverse(Comment, Acc), Names);
hide([$$, $\\, C | T], Acc, Names) -> hide(T, [C, $\\, $$ | Acc], Names);
hide([$$, C | T], Acc, Names) -> hide(T, [C, $$ | Acc], Names);
hide([$~ | T], Acc, {Bs, BigBs}) ->
    {Name, Rest} = lists:splitwith(C -> C in $a..$z orelse C in $A..$Z, T),
    IsSigilDelim = case Rest of
        [D | _] -> lists:member(D, [$(, $[, ${, $<, $/, $|, $', $", $`, $#]);
        [] -> false
    end,
    case IsSigilDelim of
        false ->
            hide(T, lists:reverse([$', $$, $k, $t, $i, $l, $d, $e, $', $\s], Acc), {Bs, BigBs});
        true ->
            {New, Names1} = case unicode:characters_to_binary(Name) of
                <<"f">> -> {[$b], {[f | Bs], BigBs}};
                <<"h">> -> {[$b], {[h | Bs], BigBs}};
                <<"i">> -> {[$b], {[i | Bs], BigBs}};
                <<"b">> -> {[$b], {[b | Bs], BigBs}};
                <<"r">> -> {[$B], {Bs, [r | BigBs]}};
                <<"B">> -> {[$B], {Bs, ['B' | BigBs]}};
                _ -> {Name, {Bs, BigBs}}
            end,
            Escapes = New === [] orelse New === [$b] orelse New === [$s],
            hide_text(Rest, Escapes, lists:reverse(New, [$~ | Acc]), Names1)
    end;
hide([C | _] = Text, Acc, Names) when C in [$", $'] -> hide_text(Text, true, Acc, Names);
hide([C | T], Acc, Names) -> hide(T, [C | Acc], Names);
hide([], Acc, {Bs, BigBs}) -> {Acc.reverse(), {Bs.reverse(), BigBs.reverse()}}.

-spec hide_text(erlang:string(), Escapes :: boolean(), Acc :: erlang:string(), {[atom()], [atom()]}) -> {erlang:string(), {[atom()], [atom()]}}.
hide_text([$", $", $" | _] = Text, _, Acc, Names) ->
    {Quotes, Rest} = lists:splitwith(C -> C === $", Text),
    {Inside, Rest1} = case re:run(Rest, ["^.*?\n[ \t]*", Quotes], [dotall, unicode, {capture, first, list}]) of
        {match, [M]} -> {M, lists:nthtail(length(M), Rest)};
        nomatch -> {Rest, []}
    end,
    hide(Rest1, lists:reverse(Inside, Quotes ++ Acc), Names);
hide_text([D | T], Escapes, Acc, Names) ->
    case lists:keyfind(D, 1, [{$(, $)}, {$[, $]}, {${, $}}, {$<, $>}, {$/, $/}, {$|, $|}, {$', $'}, {$", $"}, {$`, $`}, {$#, $#}]) of
        {_, End} -> inside(T, End, Escapes, [D | Acc], Names);
        false -> hide([D | T], Acc, Names)
    end;
hide_text([], _, Acc, Names) -> hide([], Acc, Names).

-spec inside(erlang:string(), End :: char(), Escapes :: boolean(), Acc :: erlang:string(), {[atom()], [atom()]}) -> {erlang:string(), {[atom()], [atom()]}}.
inside([$\\, C | T], End, true, Acc, Names) -> inside(T, End, true, [C, $\\ | Acc], Names);
inside([End | T], End, _, Acc, Names) -> hide(T, [End | Acc], Names);
inside([C | T], End, Escapes, Acc, Names) -> inside(T, End, Escapes, [C | Acc], Names);
inside([], _, _, Acc, Names) -> hide([], Acc, Names).

%% -------------------------------------------------------------------
%% A Tree of the Tokens: {group, Open, Inside, Close} is what is between ( ),
%% [ ], { }, << >>, and a word and its end. What has no pair, as in a part of
%% an expression in a macro, stays as a token.
%%
%% The state is a map. used: the functions that the module needs; next: the
%% number of the next variable; params: the arguments of the macro being
%% defined; functions: the ones of the module; helpers: {Type, Module,
%% Functions} of -use_helper.
%% -------------------------------------------------------------------

-spec forms([element()], [element()]) -> [[element()]].
forms([], []) -> [];
forms([], Acc) -> [Acc.reverse()];
forms([{dot, _} = D | T], Acc) -> [lists:reverse(Acc, [D]) | forms(T, [])];
forms([H | T], Acc) -> forms(T, [H | Acc]).

-spec tree([element()]) -> [element()].
tree(Tokens) -> tree(Tokens, [], []).

-spec tree([element()], Acc :: [element()], Stack :: [{element(), [element()]}]) -> [element()].
tree([{'.', _} = D, K | T], Acc, Stack) when element(1, K) !== '(' -> tree(T, [K, D | Acc], Stack);
%% Operators of two signs, as only one.
tree([{A, At}, {B, _} | T], Acc, Stack) when A === '!', B === '=='; A === '!', B === '=' -> tree(T, [token('=/=', erl_anno:location(At)) | Acc], Stack);
tree([{'==', At}, {'=', _} | T], Acc, Stack) -> tree(T, [token('=:=', erl_anno:location(At)) | Acc], Stack);
tree([{'..', At}, {'<', _} | T], Acc, Stack) -> tree(T, [token('..<', erl_anno:location(At)) | Acc], Stack);
%% X is fun(() -> any()): a type, and the end after it is of another fun.
tree([{'fun', _} = H, Open | T], [{white_space, _, _}, {atom, _, is} | _] = Acc, Stack) -> tree([Open | T], [H | Acc], Stack);
tree([{'fun', _} = H, Open | T], [{white_space, _, _}, {'not', _}, {white_space, _, _}, {atom, _, is} | _] = Acc, Stack) -> tree([Open | T], [H | Acc], Stack);
tree([H | T], Acc, Stack) ->
    case kind(H, T) of
        open -> tree(T, [], [{H, Acc} | Stack]);
        {close, Openers} ->
            case close(Openers, Acc, Stack) of
                {Open, Inside, Acc1, Stack1} -> tree(T, [{group, Open, Inside.reverse(), H} | Acc1], Stack1);
                none -> tree(T, [H | Acc], Stack)
            end;
        other -> tree(T, [H | Acc], Stack)
    end;
tree([], Acc, [{Open, Before} | Stack]) -> tree([], unpaired(Acc, Open, Before), Stack);
tree([], Acc, []) -> Acc.reverse().

-spec close(Openers :: [atom()], [element()], [{element(), [element()]}]) -> none | {element(), [element()], [element()], [{element(), [element()]}]}.
close(_, _, []) -> none;
close(Openers, Acc, [{Open, Before} | Stack]) ->
    case word(Open) in Openers of
        true -> {Open, Acc, Before, Stack};
        false -> close(Openers, unpaired(Acc, Open, Before), Stack)
    end.

-spec unpaired([element()], element(), [element()]) -> [element()].
unpaired(Inside, Open, Before) -> Inside ++ [Open | Before].

-spec kind(element(), [element()]) -> open | {close, [atom()]} | other.
kind({O, _}, _) when O in ['(', '[', '{', '<<', 'begin', 'case', 'if', 'receive', 'try'] -> open;
kind({')', _}, _) -> {close, ['(']};
kind({']', _}, _) -> {close, ['[']};
kind({'}', _}, _) -> {close, ['{']};
kind({'>>', _}, _) -> {close, ['<<']};
kind({'end', _}, _) -> {close, ['begin', 'case', 'if', 'receive', 'try', 'fun', 'maybe', 'for']};
kind({atom, _, 'for'}, T) -> is_for_opener(T) ? open : other;
%% Not fun name/1 nor fun((A) -> B), a type: that one finds no end.
kind({'fun', _}, T) ->
    case skip(T) of
        [{'(', _} | _] -> open;
        [{var, _, _} | T1] -> case skip(T1) of [{'(', _} | _] -> open; _ -> other end;
        _ -> other
    end;
%% A word only in some versions of Erlang, and an atom in the others.
kind(H, T) ->
    case str(text(H)) === [$m, $a, $y, $b, $e] andalso skip(T) of
        [N | _] when element(1, N) === var; element(1, N) === atom; element(1, N) === '{'; element(1, N) === '['; element(1, N) === '?'; element(1, N) === '('; element(1, N) === '#' -> open;
        _ -> other
    end.

-spec word(element()) -> atom().
word(T) ->
    case T of
        {atom, _, 'for'} -> 'for';
        _ -> case str(text(T)) of [$m, $a, $y, $b, $e] -> 'maybe'; _ -> element(1, T) end
    end.

%% True only for generator syntax: for Pat in Source do ... end (not atom 'for' or for(X)).
-spec is_for_opener([element()]) -> boolean().
is_for_opener(T) ->
    case T of
        [Sp | Rest] -> is_space(Sp) andalso has_in_do(Rest, false, 0);
        _ -> false
    end.

-spec has_in_do([element()], SeenIn :: boolean(), Depth :: non_neg_integer()) -> boolean().
has_in_do([], _, _) -> false;
has_in_do([{atom, _, in} | T], false, 0) -> has_in_do(T, true, 0);
has_in_do([{atom, _, do} | _], true, 0) -> true;
has_in_do([{K, _} | _], _, 0) when K in [';', dot, 'end'] -> false;
has_in_do([{O, _} | T], SeenIn, D) when O in ['(', '[', '{', '<<', 'begin', 'case', 'if', 'receive', 'try', 'maybe'] ->
    has_in_do(T, SeenIn, D + 1);
has_in_do([{C, _} | T], SeenIn, D) when C in [')', ']', '}', '>>', 'end'], D > 0 ->
    has_in_do(T, SeenIn, D - 1);
has_in_do([_ | T], SeenIn, D) -> has_in_do(T, SeenIn, D).

-spec is_space(element()) -> boolean().
is_space(E) -> element(1, E) === white_space orelse element(1, E) === comment.

-spec skip([element()]) -> [element()].
skip(Es) -> lists:dropwhile(fun is_space/1, Es).

-spec strip([element()]) -> [element()].
strip(Es) -> skip(skip(Es).reverse()).reverse().

%% The end of a sigil without letters after it has none.
-spec text(element()) -> code().
text({group, Open, Inside, Close}) -> [text(Open), [text(E) || E <- Inside], text(Close)];
text({raw, Text}) -> Text;
text({is, _, Not, _, _, X, Type}) -> [[text(E) || E <- X], Not === as ? " as " : " is ", [["not "] || Not === true], [text(E) || E <- Type]];
text(Token) -> case erl_scan:text(Token) of undefined -> ""; Text -> Text end.

-spec place(element()) -> place().
place({group, Open, _, _}) -> erl_scan:location(Open);
place({is, At, _, _, _, _, _}) -> At;
place(Token) -> erl_scan:location(Token).

-spec use(Function :: helper_key(), state()) -> state().
use(Function, S = #{used := Used}) -> S#{used := [Function | Used]}.

-spec variable(state()) -> {code(), state()}.
variable(S = #{next := N}) -> {["V@", integer_to_list(N)], S#{next := N + 1}}.

%% -------------------------------------------------------------------
%% Forms
%% -------------------------------------------------------------------

%% In the macro of a clause, -define(OTHER, _ -> none), the arrow is of Erlang; and ??X is the text of an argument X.
-spec form([element()], state()) -> {code(), state()}.
form(Form, S) ->
    case attribute(Form) of
        {define, Before, {group, Open, Inside, Close}, After} ->
            Params = case skip(Inside) of [_, {group, {'(', _}, Ps, _} | _] -> [N || {var, _, N} <- Ps]; _ -> [] end,
            {Code, S1} = walk(Inside, S#{params := Params, define := true}),
            {[[text(E) || E <- Before], text(Open), Code, text(Close), [text(E) || E <- After]], S1#{params := [], define := false}};
        {Name, _, _, _} when Name in [include, include_lib, file, deprecated, compile, vsn, grammar, grammar_file, templates, static, route, auth, policy, depends, feature, module, export, export_type, import, behaviour, behavior, dialyzer, on_load, nifs, type_helper, use_helper, checks, strict_types, optional_callbacks] ->
            {[text(E) || E <- Form], S};
        none -> walk_function(Form, S);
        _ -> walk(Form, S)
    end.

%% {Name, Before, Group, After} of -name(...).
-spec attribute([element()]) -> none | {Name :: atom(), Before :: [element()], Group :: element(), After :: [element()]}.
attribute(Form) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {atom, _, Name} = A, {group, {'(', _}, _, _} = G | After] -> {Name, Space ++ [M, A], G, After};
        _ -> none
    end.

%% The value of an attribute.
-spec value(element()) -> ks_val().
value({group, _, Inside, _} = G) ->
    case erl_parse:parse_term(plain(Inside) ++ [{dot, place(G)}]) of
        {ok, V} -> V;
        {error, {_, M, Why}} -> fail(place(G), "~ts", [M:format_error(Why)])
    end.

-spec plain([element()]) -> [element()].
plain(Es) -> Es.flatmap(fun({group, O, I, C}) -> [O | plain(I)] ++ [C]; (E) -> [E || not is_space(E)] end).

-spec functions([[element()]]) -> #{{atom(), arity()} => true}.
functions(Forms) -> #{{N, count(Args)} => true || F <- Forms, [{atom, _, N}, {group, {'(', _}, Args, _} | _] <- [skip(F)]}.

%% How many expressions there are between commas.
-spec count([element()]) -> non_neg_integer().
count(Es) -> case skip(Es) of [] -> 0; _ -> 1 + length([1 || {',', _} <- Es]) end.

%% The text of a grammar needs three quotes. The lines are the same ones.
%% Supports both legacy `grammar ... end.` and named `-grammar(name, { ... }).` / `-grammar_file(name, "path.kg").` (#170).
-spec grammar(unicode:chardata()) -> unicode:chardata().
grammar(Text0) ->
    Text1 = extract_named_grammars(str(Text0), true, []),
    case re:run(Text1, "^grammar[ \t]*\r?$", [multiline, unicode, {capture, none}]) of
        match -> re:replace(Text1, "^grammar[ \t]*(\r?\n.*?\n)end\\.", fun(_, [Body]) -> ["-grammar(\"\"\"", Body, "\"\"\")."] end, [multiline, dotall, unicode, global, {return, list}]);
        nomatch -> Text1
    end.

-spec extract_named_grammars(erlang:string(), AtLineStart :: boolean(), Acc :: erlang:string()) -> erlang:string().
extract_named_grammars([], _, Acc) -> Acc.reverse();
extract_named_grammars([$% | _] = S, _, Acc) ->
    {Comment, Rest} = lists:splitwith(C -> C !== $\n, S),
    extract_named_grammars(Rest, false, lists:reverse(Comment, Acc));
extract_named_grammars([$\n | T], _, Acc) ->
    extract_named_grammars(T, true, [$\n | Acc]);
extract_named_grammars([C | T], true, Acc) when C === $\s; C === $\t ->
    extract_named_grammars(T, true, [C | Acc]);
extract_named_grammars([$-, $g, $r, $a, $m, $m, $a, $r, $( | T] = All, true, Acc) ->
    case try_named_grammar(T) of
        {ok, Replacement, Rest} ->
            extract_named_grammars(Rest, false, lists:reverse(Replacement, Acc));
        no ->
            extract_named_grammars(tl(All), false, [$- | Acc])
    end;
extract_named_grammars([$-, $g, $r, $a, $m, $m, $a, $r, $_, $f, $i, $l, $e, $( | T] = All, true, Acc) ->
    case try_named_grammar_file(T) of
        {ok, Replacement, Rest} ->
            extract_named_grammars(Rest, false, lists:reverse(Replacement, Acc));
        no ->
            extract_named_grammars(tl(All), false, [$- | Acc])
    end;
extract_named_grammars([C | T], _, Acc) ->
    extract_named_grammars(T, false, [C | Acc]).

-spec try_named_grammar(erlang:string()) -> {ok, erlang:string(), erlang:string()} | no.
try_named_grammar(S0) ->
    S1 = lists:dropwhile(C -> C in [$\s, $\t], S0),
    case take_grammar_atom(S1) of
        {ok, NameStr, S2} ->
            S3 = lists:dropwhile(C -> C in [$\s, $\t], S2),
            case S3 of
                [$, | S4] ->
                    S5 = lists:dropwhile(C -> C in [$\s, $\t], S4),
                    case S5 of
                        [${ | BodyStart] ->
                            case scan_peg_body(BodyStart, 0, []) of
                                {ok, Body, AfterBrace} ->
                                    S6 = lists:dropwhile(C -> C in [$\s, $\t, $\r], AfterBrace),
                                    case S6 of
                                        [$), $. | Rest] ->
                                            Quoted = encode_grammar_body(Body),
                                            Repl = str(["-grammar({", NameStr, ", ", Quoted, "})."]),
                                            {ok, Repl, Rest};
                                        _ -> no
                                    end;
                                no -> no
                            end;
                        _ -> no
                    end;
                _ -> no
            end;
        no -> no
    end.

-spec try_named_grammar_file(erlang:string()) -> {ok, erlang:string(), erlang:string()} | no.
try_named_grammar_file(S0) ->
    S1 = lists:dropwhile(C -> C in [$\s, $\t], S0),
    case take_grammar_atom(S1) of
        {ok, NameStr, S2} ->
            S3 = lists:dropwhile(C -> C in [$\s, $\t], S2),
            case S3 of
                [$, | S4] ->
                    S5 = lists:dropwhile(C -> C in [$\s, $\t], S4),
                    case S5 of
                        [$" | StrRest] ->
                            case take_simple_str(StrRest, $", [$"]) of
                                {ok, PathLit, AfterStr} ->
                                    S6 = lists:dropwhile(C -> C in [$\s, $\t], AfterStr),
                                    case S6 of
                                        [$), $. | Rest] ->
                                            Repl = str(["-grammar_file({", NameStr, ", ", PathLit, "})."]),
                                            {ok, Repl, Rest};
                                        _ -> no
                                    end;
                                no -> no
                            end;
                        _ -> no
                    end;
                _ -> no
            end;
        no -> no
    end.

-spec take_grammar_atom(erlang:string()) -> {ok, erlang:string(), erlang:string()} | no.
take_grammar_atom([C | _] = S) when C >= $a, C =< $z ->
    {Word, Rest} = lists:splitwith(X -> (X >= $a andalso X =< $z) orelse (X >= $A andalso X =< $Z) orelse (X >= $0 andalso X =< $9) orelse X === $_, S),
    {ok, Word, Rest};
take_grammar_atom([$' | T]) ->
    take_simple_str(T, $', [$']);
take_grammar_atom(_) -> no.

-spec take_simple_str(erlang:string(), char(), erlang:string()) -> {ok, erlang:string(), erlang:string()} | no.
take_simple_str([], _, _) -> no;
take_simple_str([$\\, C | T], End, Acc) -> take_simple_str(T, End, [C, $\\ | Acc]);
take_simple_str([Q | T], End, Acc) ->
    case Q === End of
        true -> {ok, lists:reverse([Q | Acc]), T};
        false -> take_simple_str(T, End, [Q | Acc])
    end.

%% Structured PEG body scanner: tracks PEG strings "...", '...', char classes [...],
%% comments %..., and nested { ... } (in repetitions and Erlang actions).
-spec scan_peg_body(erlang:string(), Depth :: non_neg_integer(), Acc :: erlang:string()) -> {ok, erlang:string(), erlang:string()} | no.
scan_peg_body([], _, _) -> no;
scan_peg_body([$} | T], 0, Acc) -> {ok, Acc.reverse(), T};
scan_peg_body([$} | T], D, Acc) -> scan_peg_body(T, D - 1, [$} | Acc]);
scan_peg_body([${ | T], D, Acc) -> scan_peg_body(T, D + 1, [${ | Acc]);
scan_peg_body([$% | _] = S, D, Acc) ->
    {Comment, Rest} = lists:splitwith(C -> C !== $\n, S),
    scan_peg_body(Rest, D, lists:reverse(Comment, Acc));
scan_peg_body([Q | T], D, Acc) when Q === $"; Q === $' ->
    case scan_peg_quoted(T, Q, [Q | Acc]) of
        {ok, Acc1, Rest} -> scan_peg_body(Rest, D, Acc1);
        no -> no
    end;
scan_peg_body([$[ | T], D, Acc) ->
    case scan_peg_class(T, [$[ | Acc]) of
        {ok, Acc1, Rest} -> scan_peg_body(Rest, D, Acc1);
        no -> no
    end;
scan_peg_body([C | T], D, Acc) -> scan_peg_body(T, D, [C | Acc]).

-spec scan_peg_quoted(erlang:string(), char(), erlang:string()) -> {ok, erlang:string(), erlang:string()} | no.
scan_peg_quoted([], _, _) -> no;
scan_peg_quoted([$\\, C | T], Q, Acc) -> scan_peg_quoted(T, Q, [C, $\\ | Acc]);
scan_peg_quoted([Q | T], Q, Acc) -> {ok, [Q | Acc], T};
scan_peg_quoted([C | T], Q, Acc) -> scan_peg_quoted(T, Q, [C | Acc]).

-spec scan_peg_class(erlang:string(), erlang:string()) -> {ok, erlang:string(), erlang:string()} | no.
scan_peg_class([], _) -> no;
scan_peg_class([$\\, C | T], Acc) -> scan_peg_class(T, [C, $\\ | Acc]);
scan_peg_class([$] | T], Acc) -> {ok, [$] | Acc], T};
scan_peg_class([$\n | _] = S, Acc) -> {ok, Acc, S};
scan_peg_class([C | T], Acc) -> scan_peg_class(T, [C | Acc]).

%% Preserve exact line count: single-line uses string literal, multiline uses string + preserved newlines.
-spec encode_grammar_body(erlang:string()) -> erlang:string().
encode_grammar_body(Body) ->
    N = length([1 || $\n <- Body]),
    str([io_lib:write_string(Body), lists:duplicate(N, $\n)]).

%% -grammar and -grammar_file need the module that compiles them.
-spec grammar_transform([[element()]]) -> [[element()]].
grammar_transform(Forms) ->
    Names = [N || F <- Forms, {N, _, _, _} <- [attribute(F)]],
    Has = [1 || F <- Forms, {compile, _, G, _} <- [attribute(F)], string:find(text(G), "kylix_grammar") !== nomatch],
    case Has === [] andalso (grammar in Names orelse grammar_file in Names) of
        true -> [case attribute(F) of {module, _, _, _} -> lists:droplast(F) ++ [{raw, ". -compile({parse_transform, kylix_grammar})"}, lists:last(F)]; _ -> F end || F <- Forms];
        false -> Forms
    end.

%% -------------------------------------------------------------------
%% -configfile(config, app_config, "application.yaml").                                                         (#251, #252)
%%
%% The name is of a context: config.server.port, in any function of any module of the application, is the value that was read,
%% converted to the type and published before main/1 or start/2 began. The name becomes a call of 'config.value'/0, that is made
%% in each module that uses it, with the type in its -spec: so all that is known of the types is known here too.
%% principal.subject.id is who asks, while a request that a -policy let in is answered.
%%
%% An application is what there is in src/main/kylix, or in src, and one of its modules has all of its -configfile. A module that
%% is in none of these folders is an application by itself.
%%
%% -kv(products, string, product).                                                                                       (#253)
%%
%% The name is of a store, that any module of the application may declare: kylix_kv:get(products, Key), and from P in products.
%% It becomes a call of 'products.store'/0, that says which store it is and has the types of the key and of the value. The module
%% with the -configfile opens all of the stores, or the one with main/1 or start/2 when there is no -configfile.
%%
%% -session(user_session).                                                                                               (#255)
%%
%% What the application keeps of who came in: a map whose keys are all optional, because a session begins empty. session is a
%% record of Kylix, #session{id, subject, created_at, expires_at, last_accessed, data}, that the modules that use it get with the
%% type of data. It is a value where principal is, and kylix_session:update(#{theme => "dark"}) becomes 'session.update'/1.
%% -------------------------------------------------------------------

%% app: the module that declares it
-type context() :: #{app := module() | self, type := atom(), file := erlang:string(), at := place()}.
%% A type with a name: of the module that declares the store, of another one, or of Erlang.
-type kv_type() :: {self | basic | module(), atom()}.
-type kv_store() :: #{store := true, app := module() | self, key := kv_type(), value := kv_type(), at := place()}.
%% app: none when no module has a -session. Then there are only the fields that every session has.
-type session() :: #{session := true, app := module() | self | none, type := atom(), at := place()}.
%% Where no context can be read
-type places() :: #{Name :: atom() => {pattern | guard, context | store}}.
-type contexts() :: #{Name :: atom() => context() | kv_store() | session() | principal}.

-spec contexts([[element()]], file:filename()) -> [[element()]].
contexts(Forms, File) ->
    Own = own_contexts(Forms),
    OwnStores = own_stores(Forms),
    IsTest = is_of_tests(File),
    OwnSession = own_session(Forms),
    {Shared, SharedStores, SharedSession} = shared(File),
    %% A module of src/test reads the ones of the application, or has its own.
    Others = map_size(Own) > 0 andalso IsTest ? #{} : Shared,
    OtherStores = map_size(OwnStores) > 0 andalso IsTest ? #{} : SharedStores,
    case {maps:keys(Own), maps:values(Others)} of
        {[N | _], [#{app := Other} | _]} -> fail(map_get(at, map_get(N, Own)), "-configfile ~ts: the ones of this application are in ~ts", [atom(N), atom(Other)]);
        _ -> ok
    end,
    [is_map_key(N, OtherStores) andalso fail(C.at, "-kv ~ts: the one of this application is in ~ts", [atom(N), atom((map_get(N, OtherStores)).app)]) || N := C <- OwnStores],
    Stores = maps:merge(OwnStores, OtherStores),
    Known = maps:merge(Own, Others),
    [is_map_key(N, Known) andalso fail(C.app === self ? C.at : {1, 1}, "-kv ~ts: there is a -configfile with this name", [atom(N)]) || N := C <- Stores],
    Session = case {OwnSession, SharedSession} of
        {#{app := none}, _} -> SharedSession;
        {_, #{app := none}} -> OwnSession;
        _ when IsTest -> OwnSession;
        {#{at := SessionAt}, #{app := Declared}} -> fail(SessionAt, "-session: the one of this application is in ~ts", [atom(Declared)])
    end,
    IsOwnSession = map_get(app, Session) === self,
    %% The library of Kylix reads the principal by its functions.
    All = (maps:merge(Known, Stores))#{principal => principal, session => Session},
    Dir = filename:dirname(File),
    memory(dir, fun() -> Dir end),
    case map_size(Own) > 0 orelse IsOwnSession of
        false -> ok;
        true ->
            {Stripped, _, Props} = extract_properties([F || F <- Forms, element(1, hd(skip(F))) === '-']),
            memory(own_props, fun() -> Props end),
            Typed = fun_types(Stripped),
            memory(own, fun() -> Typed end)
    end,
    New = [case attribute(F) of
        {K, _, _, _} when K === configfile; K === kv; K === session -> only_lines(F, K);
        _ -> case skip(F) of [{'-', _} | T] -> hook_spec(F, T, Own); _ -> in_clauses(hook(F, Own), head, head, All) end
    end || F <- Forms],
    IsOwnSession andalso begins_empty(Session),
    Uses = [N || N <- maps:keys(All), lists:any(F -> uses_context(F, N), New)],
    Record = str(session_record(Session, session in Uses, New, Dir)),
    %% Who opens the stores: the one with the -configfile, or the ones where the program begins.
    Starts = map_size(Own) > 0
        orelse map_size(Stores) > 0 andalso map_size(Known) === 0 andalso (not IsTest orelse map_size(OwnStores) > 0) andalso beginnings(New) !== [],
    Made = [accessor(N, map_get(N, All), Forms) || N <- Uses] ++ [startup(Own, Stores, New) || Starts],
    forget(),
    memory(contexts, fun() -> All end),
    case Made =:= [] andalso map_size(OwnStores) =:= 0 andalso Record =:= [] andalso not IsOwnSession of
        true -> New;
        false ->
            Begun = Starts ? started(New) : New,
            [F || F <- told(Begun, Own, OwnStores, IsOwnSession ? [map_get(type, Session)] : [], Record), F !== []] ++ Made.flatmap(T -> parse_synth_form(str(T), {1, 1}))
    end.

%% A declaration that was read already. The lines after it are still the ones of the source.
-spec only_lines([element()], configfile | kv | session) -> [element()].
only_lines(Form, What) ->
    {Space, [{'-', _} = Dash | Rest]} = lists:splitwith(fun is_space/1, Form),
    At = place(Dash),
    Lines = [$\n || E <- lists:droplast(Rest), $\n <- str(text(E))],
    Space ++ [Dash, event_atom(kylix_declares, At), {group, token('(', At), [event_atom(What, At)], token(')', At)}, {raw, Lines}, lists:last(Form)].

%% The -kv(name, Key, Value) of a module.
-spec own_stores([[element()]]) -> #{atom() => kv_store()}.
own_stores(Forms) ->
    case [{G, Es} || F <- Forms, {kv, _, {group, _, Es, _} = G, _} <- [attribute(F)]] of
        [] -> #{};
        Found ->
            Types = [N || F <- Forms, {{N, 0}, _} <- own_types(expand_enum_form(F))],
            lists:foldl(fun({G, Es}, Acc) ->
                At = place(G),
                case [strip(E) || E <- commas(Es, [])] of
                    [[{atom, _, Name}], Key, Value] ->
                        Name in [principal, session] andalso fail(At, "-kv ~ts: this name is of Kylix", [atom(Name)]),
                        is_map_key(Name, Acc) andalso fail(At, "-kv ~ts is there twice", [atom(Name)]),
                        Acc#{Name => #{store => true, app => self, key => kv_type(Key, Types, At), value => kv_type(Value, Types, At), at => At}};
                    _ -> fail(At, "-kv takes a name, the type of the key and the type of the value: -kv(products, string, product)", [])
                end
            end, #{}, Found)
    end.

%% The -session(type) of a module.
-spec own_session([[element()]]) -> session().
own_session(Forms) ->
    case [{place(G), strip(Es)} || F <- Forms, {session, _, {group, _, Es, _} = G, _} <- [attribute(F)]] of
        [] -> #{session => true, app => none, type => none, at => {1, 1}};
        [{At, [{atom, _, Type} | Rest]}] ->
            case Rest of
                [] -> ok;
                [{group, {'(', _}, Args, _}] -> skip(Args) === [] orelse fail(At, "-session takes a type without arguments", []);
                _ -> fail(At, "-session takes the name of a type of this module: -session(user_session)", [])
            end,
            #{session => true, app => self, type => Type, at => At};
        [{At, _}] -> fail(At, "-session takes the name of a type of this module: -session(user_session)", []);
        [_, {At, _} | _] -> fail(At, "-session is there twice", [])
    end.

%% Nobody writes in a session before it is there, and an older one does not have the new keys.
-spec begins_empty(session()) -> ok.
begins_empty(#{type := Type, at := At}) ->
    case real({named, self, Type, []}) of
        {unknown, _} -> fail(At, "-session: there is no type ~ts in this module", [atom(Type)]);
        {map, Ps} ->
            [case P of
                {may, {value, K}, _} when is_atom(K) -> ok;
                {must, {value, K}, _} -> fail(At, "-session: a session begins empty, so ~ts of ~ts is optional: write ~ts => and not :=", [show({value, K}), atom(Type), show({value, K})]);
                _ -> fail(At, "-session: ~ts takes any key: write the ones that there are", [atom(Type)])
            end || P <- Ps],
            ok;
        _ -> fail(At, "-session: ~ts is not a map with the keys that there are", [atom(Type)])
    end.

%% As kylix_session.hrl has it, with the type of this application in data. A module of the library includes that one.
-spec session_record(session(), IsUsed :: boolean(), [[element()]], file:filename()) -> code().
session_record(#{app := App, type := Type}, IsUsed, Forms, Dir) ->
    HasOwn = has_session_record(Forms) orelse has_session_record(included(Forms, Dir)),
    if
        IsUsed, HasOwn -> fail({1, 1}, "session: this module has a record session of its own, that is the name of the one of Kylix: give it another name", []);
        HasOwn -> "";
        true ->
            case IsUsed orelse lists:any(F -> makes_session(F), Forms) of
                false -> "";
                true ->
                    Data = case App of none -> "#{}"; self -> [atom(Type), "()"]; _ -> [atom(App), ":", atom(Type), "()"] end,
                    ["-record(session, {id :: binary(), subject :: kylix_security:subject(), created_at :: non_neg_integer(), ",
                        "expires_at :: non_neg_integer(), last_accessed :: non_neg_integer(), data = #{} :: ", Data, "}). "]
            end
    end.

-spec has_session_record([[element()]]) -> boolean().
has_session_record(Forms) ->
    lists:any(F -> case attribute(F) of {record, _, {group, _, Es, _}, _} -> case skip(Es) of [{atom, _, session} | _] -> true; _ -> false end; _ -> false end, Forms).

%% #session{...}
-spec makes_session([element()]) -> boolean().
makes_session([{'#', _}, {atom, _, session} | _]) -> true;
makes_session([{group, _, Inside, _} | T]) -> makes_session(Inside) orelse makes_session(T);
makes_session([_ | T]) -> makes_session(T);
makes_session([]) -> false.

-spec session_shape(session()) -> shape().
session_shape(#{app := App, type := Type}) ->
    Time = {basic, non_neg_integer},
    {map, [{must, {value, id}, {basic, binary}}, {must, {value, subject}, {named, kylix_security, subject, []}}, {must, {value, created_at}, Time},
        {must, {value, expires_at}, Time}, {must, {value, last_accessed}, Time}, {must, {value, data}, App === none ? {map, []} : {named, App, Type, []}}]}.

-spec kv_type([element()], Own :: [atom()], place()) -> kv_type().
kv_type(Es, Own, At) ->
    {Type, Rest} = case Es of
        [{atom, _, Of}, {':', _}, {atom, _, Its} | T] -> {{Of, Its}, T};
        [{atom, _, Bare} | T] -> {{Bare in Own ? self : basic, Bare}, T};
        _ -> {none, []}
    end,
    HasNone = case Rest of [] -> true; [{group, {'(', _}, Args, _}] -> skip(Args) === []; _ -> false end,
    case Type of
        {basic, N} when HasNone ->
            N in [any, term, dynamic, none, no_return] andalso fail(At, "-kv takes a type that says what there is, and ~ts says nothing", [atom(N)]),
            N in [string, json, charlist] orelse erl_internal:is_type(N, 0) orelse fail(At, "-kv: there is no type ~ts in this module", [atom(N)]);
        {_, _} when HasNone -> ok;
        _ -> fail(At, "-kv takes types with a name and without arguments: declare a -type for the others", [])
    end,
    Type.

%% The ones that the other modules of the application declare. Each file is read once.
-spec shared(file:filename()) -> {contexts(), #{atom() => kv_store()}, session()}.
shared(File) ->
    Me = filename:absname(str(File)),
    Found = [{list_to_atom(filename:basename(F, ~s".ks")), own_contexts(Forms), own_stores(Forms), own_session(Forms)} || F <- application_sources(Me), F !== Me, not is_of_tests(F),
        {ok, Text} <- [file:read_file(F)], binary:match(Text, [<<"-configfile(">>, <<"-kv(">>, <<"-session(">>]) !== nomatch, Forms <- [source(F)]],
    Contexts = case [{A, C} || {A, C, _, _} <- Found, map_size(C) > 0] of
        [] -> #{};
        [{App, Cs}] -> #{N => C#{app := App} || N := C <- Cs};
        More -> fail({1, 1}, "-configfile is in more than one module of this application: ~ts", [lists:join(", ", [atom(A) || {A, _} <- More])])
    end,
    Session = case [C#{app := A} || {A, _, _, #{app := self} = C} <- Found] of
        [] -> own_session([]);
        [Only] -> Only;
        Many -> fail({1, 1}, "-session is in more than one module of this application: ~ts", [lists:join(", ", [atom(C.app) || C <- Many])])
    end,
    {Contexts, lists:foldl(({App, _, Stores, _}, Acc) -> maps:fold((N, C, Acc1) -> with_store(N, C, App, Acc1), Acc, Stores), #{}, Found), Session}.

-spec with_store(atom(), kv_store(), module(), #{atom() => kv_store()}) -> #{atom() => kv_store()}.
with_store(Name, Store, App, Acc) ->
    is_map_key(Name, Acc) andalso fail({1, 1}, "-kv ~ts is in more than one module of this application: ~ts, ~ts", [atom(Name), atom((map_get(Name, Acc)).app), atom(App)]),
    Acc#{Name => Store#{app := App}}.

-spec own_contexts([[element()]]) -> contexts().
own_contexts(Forms) ->
    lists:foldl(fun({G, Es}, Acc) ->
        At = place(G),
        {Name, Type, Resource} = case [strip(E) || E <- commas(Es, [])] of
            [[{atom, _, N}], T | Rest] when length(Rest) < 2 ->
                {N, case T of
                    [{atom, _, T1}] -> T1;
                    [{atom, _, T1}, {group, {'(', _}, Args, _}] -> skip(Args) === [] orelse fail(At, "-configfile takes a type without arguments", []), T1;
                    _ -> fail(At, "-configfile takes the name of a type of this module", [])
                end, case Rest of [] -> ~s"application.yaml"; [[{string, _, R}]] -> R; _ -> fail(At, "-configfile takes the name of the file as a text", []) end};
            _ -> fail(At, "-configfile takes a name, a type and, optionally, a file: -configfile(config, app_config, \"application.yaml\")", [])
        end,
        Name in [principal, session] andalso fail(At, "-configfile ~ts: this name is of Kylix", [atom(Name)]),
        is_map_key(Name, Acc) andalso fail(At, "-configfile ~ts is there twice", [atom(Name)]),
        filename:pathtype(Resource) === relative andalso ~s".." not in filename:split(Resource)
            orelse fail(At, "-configfile takes a file of the folder of resources: ~ts", [Resource]),
        filename:extension(Resource) in [~s".yaml", ~s".yml", ~s".json"] orelse fail(At, "-configfile reads .yaml, .yml and .json: ~ts", [Resource]),
        Acc#{Name => #{app => self, type => Type, file => Resource, at => At}}
    end, #{}, [{G, Es} || F <- Forms, {configfile, _, {group, _, Es, _} = G, _} <- [attribute(F)]]).

-spec application_sources(file:filename()) -> [file:filename()].
application_sources(File) ->
    case application_folder(filename:split(filename:dirname(str(File))).reverse()) of
        none -> [];
        {Root, Masks} -> [filename:join(Root, F) || F <- lists:usort(lists:append([filelib:wildcard(M, Root) || M <- Masks]))]
    end.

-spec is_of_tests(file:filename()) -> boolean().
is_of_tests(File) -> lists:prefix([~s"test", ~s"src"], lists:dropwhile(P -> P !== ~s"test", filename:split(filename:absname(str(File))).reverse())).

%% From the last folder to the first. What is in src/test reads the application, and is not looked at; below another src it goes one folder deep.
-spec application_folder([file:filename()]) -> none | {file:filename(), Masks :: [erlang:string()]}.
application_folder(Parts) ->
    case Parts of
        [~s"kylix", ~s"main", ~s"src" | _] -> {filename:join(Parts.reverse()), [~s"*.ks", ~s"**/*.ks"]};
        [~s"src" | _] -> {filename:join(Parts.reverse()), [~s"*.ks", ~s"*/*.ks"]};
        [~s"test", ~s"src" | T] -> {filename:join([~s"kylix", ~s"main", ~s"src" | T].reverse()), [~s"*.ks", ~s"**/*.ks"]};
        [_ | T] -> application_folder(T);
        [] -> none
    end.

%% config.loaded(Value) -> ok, that runs once, before the value is there for the others.
-spec hook([element()], contexts()) -> [element()].
hook(Form, Own) ->
    case skip(Form) of
        [{atom, _, N}, {'.', _}, {atom, _, loaded} | _] when is_map_key(N, Own) -> hook_clauses(Form, N);
        [{atom, _, N} = E, {'.', _}, {atom, _, loaded}, {group, {'(', _}, _, _} | _] -> fail(place(E), "a hook of ~ts, that is not in a -configfile of this module", [atom(N)]);
        _ -> Form
    end.

-spec hook_spec([element()], [element()], contexts()) -> [element()].
hook_spec(Form, T, Own) ->
    case skip(T) of
        [{atom, _, spec} = S | T1] ->
            case skip(T1) of
                [{atom, _, N}, {'.', _}, {atom, _, loaded} | _] = T2 when is_map_key(N, Own) -> [hd(skip(Form)), S, space() | hook_clauses(T2, N)];
                _ -> Form
            end;
        _ -> Form
    end.

-spec hook_clauses([element()], atom()) -> [element()].
hook_clauses(Es, N) ->
    case Es of
        [{atom, _, N} = E, {'.', _}, {atom, _, loaded}, {group, {'(', _}, Args, _} = G | T] ->
            count(Args) === 1 orelse fail(place(E), "a hook of ~ts takes one argument, that is its value", [atom(N)]),
            [event_atom(atom_join([atom_to_list(N), ".loaded"]), place(E)), G | hook_clauses(T, N)];
        [E | T] -> [E | hook_clauses(T, N)];
        [] -> []
    end.

%% Its name, or an interpolation that may have it.
-spec uses_context([element()], atom()) -> boolean().
uses_context(Es, session) ->
    lists:any(E -> case E of
        %% Not as atoms here: this module would use a session too.
        {atom, _, A} -> A === atom_join(["session", ".value"]) orelse A === atom_join(["session", ".update"]);
        {string, _, Text} -> string:find(Text, "{{") !== nomatch andalso (string:find(Text, "session.") !== nomatch orelse string:find(Text, "session?.") !== nomatch);
        {group, _, Inside, _} -> uses_context(Inside, session);
        _ -> false
    end, Es);
uses_context(Es, N) ->
    lists:any(E -> case E of
        {atom, _, A} -> A === atom_join([atom_to_list(N), ".value"]) orelse A === atom_join([atom_to_list(N), ".store"]);
        {string, _, Text} -> string:find(Text, "{{") !== nomatch andalso string:find(Text, atom_to_list(N)) !== nomatch;
        {group, _, Inside, _} -> uses_context(Inside, N);
        _ -> false
    end, Es).

-spec accessor(atom(), context() | kv_store() | session() | principal, [[element()]]) -> code().
accessor(session, #{app := App, type := Type}, _) ->
    Data = [App === self ? "" : [atom(App), ":"], atom(Type), "()"],
    Is = App === none ? "fun(V) -> V =:= #{} end" : ["fun(V) -> V is ", Data, " end"],
    ["-compile({nowarn_unused_function, [{'session.value', 0}, {'session.update', 1}]}).\n-spec 'session.value'() -> #session{}.\n",
        "'session.value'() -> kylix_session:seen(", Is, ", kylix_context:session()).\n",
        [["-spec 'session.update'(", Data, ") -> ok | {error, kylix_session:session_error()}.\n'session.update'(Patch) -> kylix_session:change(", Is, ", Patch).\n"] || App !== none]];
accessor(principal, _, _) ->
    ["-compile({nowarn_unused_function, [{'principal.value', 0}]}).\n-spec 'principal.value'() -> kylix_security:principal().\n'principal.value'() -> kylix_context:principal().\n"];
accessor(Name, #{store := true, app := App, key := Key, value := Value}, Forms) ->
    F = atom(atom_join([atom_to_list(Name), ".store"])),
    Type = fun({M, N}) -> [case M of basic -> ""; self when App === self -> ""; self -> [atom(App), ":"]; _ -> [atom(M), ":"] end, atom(N), "()"] end,
    ["-compile({nowarn_unused_function, [{", F, ", 0}]}).\n-spec ", F, "() -> kylix_kv:store(", Type(Key), ", ", Type(Value), ").\n",
        F, "() -> kylix_kv:store(", atom(App === self ? module_name(Forms) : App), ", ", atom(Name),
        ", fun(V) -> V is ", Type(Key), " end, fun(V) -> V is ", Type(Value), " end).\n"];
accessor(Name, #{app := App, type := Type}, Forms) ->
    F = atom(atom_join([atom_to_list(Name), ".value"])),
    {Of, Owner} = case App of self -> {"", module_name(Forms)}; _ -> {[atom(App), ":"], App} end,
    ["-compile({nowarn_unused_function, [{", F, ", 0}]}).\n-spec ", F, "() -> ", Of, atom(Type), "().\n", F, "() -> kylix_context:value(", atom(Owner), ", ", atom(Name), ").\n"].

-spec module_name([[element()]]) -> atom().
module_name(Forms) -> case [M || F <- Forms, {module, _, {group, _, Es, _}, _} <- [attribute(F)], [{atom, _, M} | _] <- [skip(Es)]] of [M | _] -> M; [] -> fail({1, 1}, "-configfile and -kv need a -module", []) end.

%% What kylix_config reads, opens and publishes, and the main/1 or start/2 that asks it to.
-spec startup(contexts(), #{atom() => kv_store()}, [[element()]]) -> code().
startup(Own, Stores, Forms) ->
    App = module_name(Forms),
    Functions = functions(Forms),
    Names = maps:keys(Own).sort((A, B) -> (map_get(A, Own)).at =< (map_get(B, Own)).at),
    Resources = [begin
        #{type := T, file := File, at := At} = map_get(N, Own),
        Loaded = atom_join([atom_to_list(N), ".loaded"]),
        Shape = closed(T, At),
        Kv = map_size(Stores) === 0 ? none : kv_section(Shape, At),
        {N, Kv, ["#{name => ", atom(N), ", file => ~s", io_lib:write_string(File), ", keys => ", dashes(Shape, 20), ", convert => fun(V) -> V as ", atom(T), "() end, loaded => ",
            is_map_key({Loaded, 1}, Functions) ? ["fun(V) -> ", atom(Loaded), "(V) end"] : "none", ", stores => ", Kv === none ? "none" : Kv, "}"]}
    end || N <- Names],
    case [N || {N, Kv, _} <- Resources, Kv !== none] of
        [_, Second | _] -> fail((map_get(Second, Own)).at, "-configfile ~ts: another one has the kv of the stores already", [atom(Second)]);
        _ -> ok
    end,
    Places = [["{", atom(M === self ? App : M), ", ", atom(N), "}"] || N := #{app := M} <- maps:iterator(Stores, ordered)],
    Given = [atom(App), ", '~resources'(), '~stores'()"],
    ["-spec '~resources'() -> [kylix_config:resource()].\n'~resources'() -> [", lists:join(",\n    ", [R || {_, _, R} <- Resources]), "].\n",
        "-spec '~stores'() -> [{module(), atom()}].\n'~stores'() -> [", lists:join(", ", Places), "].\n"]
        ++ [["-spec main([erlang:string()]) -> dynamic().\nmain(Args) -> '~main'(kylix_config:start(", Given, ", Args)).\n"] || is_map_key({main, 1}, Functions)]
        ++ [["start(Type, Args) -> _ = kylix_config:restart(", Given, "), '~start'(Type, Args).\n"] || is_map_key({start, 2}, Functions), is_application(Forms)].

%% The field kv := kylix_kv:config() of a configuration, that says where each store is.
-spec kv_section(shape(), place()) -> code() | none.
kv_section(Shape, At) ->
    {Fields, Head} = case real(Shape) of
        {map, Ps} -> {[{K, V} || {_, {value, K}, V} <- Ps, is_atom(K)], "#{kv := X}"};
        {record, _, N, _} = R -> {case fields_of(R) of none -> []; Fs -> Fs end, ["#", atom(N), "{kv = X}"]};
        _ -> {[], ""}
    end,
    case lists:keyfind(kv, 1, Fields) of
        false -> none;
        {_, V} ->
            Config = {named, kylix_kv, config, []},
            V === Config orelse (case V of {union, Ts} -> Config in Ts; _ -> false end)
                orelse fail(At, "-kv: the field kv of the configuration is of the type kylix_kv:config()", []),
            ["fun(", Head, ") when is_map(X) -> X; (_) -> none end"]
    end.

%% The other modules have the types of the contexts, of the stores and of the session in their -spec, and kylix build looks for the files.
-spec told([[element()]], contexts(), #{atom() => kv_store()}, OfSession :: [atom()], Record :: erlang:string()) -> [[element()]].
told(Forms, Own, Stores, OfSession, Record) ->
    Public = lists:append([names(plain([G])) || F <- Forms, {export_type, _, G, _} <- [attribute(F)]]),
    OfStores = [N || C <- maps:values(Stores), {self, N} <- [C.key, C.value]],
    Types = [T || T <- lists:usort([C.type || C <- maps:values(Own)] ++ OfStores ++ OfSession), {T, 0} not in Public],
    Files = [["{", atom(N), ", ", io_lib:write_string(C.file), "}"] || N := C <- maps:iterator(Own, ordered)],
    About = [[[". -export_type([", lists:join(", ", [[atom(T), "/0"] || T <- Types]), "])"] || Types !== []],
        [[". -kylix_configfile([", lists:join(", ", Files), "])"] || Files !== []],
        [[". -kylix_kv([", lists:join(", ", [atom(N) || N <- lists:sort(maps:keys(Stores))]), "])"] || map_size(Stores) > 0]],
    %% The record is a form, for the types to know it.
    Forms.flatmap(F -> case attribute(F) of {module, _, _, _} -> [lists:droplast(F) ++ [{raw, About}, lists:last(F)] | parse_synth_form(Record, {1, 1})]; _ -> [F] end).

-spec is_application([[element()]]) -> boolean().
is_application(Forms) -> [1 || F <- Forms, {K, _, {group, _, Es, _}, _} <- [attribute(F)], K === behaviour orelse K === behavior, [{atom, _, application}] <- [strip(Es)]] !== [].

%% The main/1 and start/2 of the source have another name, in their -spec too.
-spec started([[element()]]) -> [[element()]].
started(Forms) ->
    Names = beginnings(Forms),
    Names === [] andalso fail({1, 1}, "-configfile is for the module with main/1, or with start/2 and -behaviour(application)", []),
    Forms.flatmap(F -> renamed(F, Names)).

-spec beginnings([[element()]]) -> [{atom(), arity()}].
beginnings(Forms) ->
    Functions = functions(Forms),
    [{main, 1} || is_map_key({main, 1}, Functions)] ++ [{start, 2} || is_map_key({start, 2}, Functions), is_application(Forms)].

-spec renamed([element()], [{atom(), arity()}]) -> [[element()]].
renamed(Form, Names) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{atom, _, N}, {group, {'(', _}, Args, _} | _] ->
            case {N, count(Args)} in Names of true -> [Space ++ renamed_clauses(Rest, N)]; false -> [Form] end;
        [{'-', _} = M, {atom, _, spec} = S | T] ->
            case skip(T) of
                [{atom, _, N}, {group, {'(', _}, Args, _} | _] = T1 ->
                    case {N, count(Args)} in Names of
                        %% The one of start/2 is for the function that calls it too.
                        true -> [Space ++ [M, S, space() | renamed_clauses(T1, N)] | [[M, S, space() | T1] || N === start]];
                        false -> [Form]
                    end;
                _ -> [Form]
            end;
        _ -> [Form]
    end.

-spec renamed_clauses([element()], atom()) -> [element()].
renamed_clauses([{atom, _, N} = E, {group, {'(', _}, _, _} = G | T], N) -> [event_atom(atom_join(["~", atom_to_list(N)]), place(E)), G | renamed_next(T, N)];
renamed_clauses(Es, _) -> Es.

-spec renamed_next([element()], atom()) -> [element()].
renamed_next(Es, N) ->
    case lists:splitwith(E -> element(1, E) !== ';', Es) of
        {L, [Semi | T]} -> {Space, T1} = lists:splitwith(fun is_space/1, T), L ++ [Semi | Space] ++ (case T1 of [{atom, _, N}, {group, {'(', _}, _, _} | _] -> renamed_clauses(T1, N); _ -> renamed_next(T1, N) end);
        {L, []} -> L
    end.

%% A type for a file is a map or a record with all of its keys, or a list of them.
-spec closed(atom(), place()) -> shape().
closed(Type, At) ->
    Shape = {named, self, Type, []},
    case real(Shape) of
        {unknown, _} -> fail(At, "-configfile: there is no type ~ts in this module", [atom(Type)]);
        Map when Map === {basic, map}; Map === {map, [{may, any, any}]} -> fail(At, "-configfile: ~ts takes any key: write the ones of the file", [atom(Type)]);
        {map, _} -> ok;
        {record, _, _, _} -> ok;
        {list, _} -> ok;
        _ -> fail(At, "-configfile: ~ts is not a map, a record or a list", [atom(Type)])
    end,
    case open_field(Shape, [], 20) of
        [] -> Shape;
        Path -> fail(At, "-configfile: ~ts of ~ts takes any key: write the ones of the file, or the type of the keys and of the values", [lists:join(".", Path), atom(Type)])
    end.

%% The path of a field that is map(): what is wrong in it would never be told.
-spec open_field(shape(), [erlang:string()], Left :: integer()) -> [erlang:string()].
open_field(_, _, 0) -> [];
open_field(T, Path, Left) ->
    case conversions(T) === [] ? real(T) : any of
        Map when Map === {basic, map}; Map === {map, [{may, any, any}]} -> lists:reverse(Path);
        {map, Ps} -> open_fields([{K, V} || {_, {value, K}, V} <- Ps, is_atom(K)], Path, Left);
        {record, _, _, _} = R -> open_fields(case fields_of(R) of none -> []; Fs -> Fs end, Path, Left);
        {K, E} when K === list; K === nonempty -> is_text({K, E}) ? [] : open_field(E, Path, Left - 1);
        {union, Ts} -> lists:append([open_field(U, Path, Left - 1) || U <- Ts]);
        _ -> []
    end.

-spec open_fields([{atom(), shape()}], [erlang:string()], integer()) -> [erlang:string()].
open_fields(Fields, Path, Left) ->
    case [P || {K, V} <- Fields, P <- [open_field(V, [atom_to_list(K) | Path], Left - 1)], P !== []] of
        [] -> [];
        [First | _] -> First
    end.

%% The keys as they are in the file, idle-timeout, and as they are in the type, idle_timeout; and what they have inside.
-spec dashes(shape(), Left :: integer()) -> code().
dashes(_, 0) -> "none";
dashes(T, Left) ->
    %% A type with its own conversion has the map as it is.
    case conversions(T) === [] ? real(T) : any of
        {map, [{_, K, V}]} when not is_tuple(K); element(1, K) =/= value -> case dashes(V, Left - 1) of "none" -> "none"; D -> ["{every, ", D, "}"] end;
        {map, Ps} -> dashed([{K, V} || {_, {value, K}, V} <- Ps, is_atom(K)], Left);
        {record, _, _, _} = R -> dashed(case fields_of(R) of none -> []; Fs -> Fs end, Left);
        {K, E} when K === list; K === nonempty -> case is_text({K, E}) ? "none" : dashes(E, Left - 1) of "none" -> "none"; D -> ["{list, ", D, "}"] end;
        {union, Ts} -> case [D || U <- Ts, D <- [dashes(U, Left - 1)], D !== "none"] of [D | _] -> D; [] -> "none" end;
        _ -> "none"
    end.

-spec dashed([{atom(), shape()}], integer()) -> code().
dashed(Fields, Left) ->
    case [[$", string:replace(atom_to_list(K), "_", "-", all), "\" => {\"", atom_to_list(K), "\", ", D, "}"]
            || {K, V} <- Fields, D <- [dashes(V, Left - 1)], D !== "none" orelse lists:member($_, atom_to_list(K))] of
        [] -> "none";
        Keys -> ["#{", lists:join(", ", Keys), "}"]
    end.

%% ---- Where the name is a value: not in a pattern, nor as a key, nor as the name of a function or of a type

%% As: what comes now, the head of a clause, a guard, as in an if and in the after of a receive, or a body. Next: the clauses after it.
-spec in_clauses([element()], As :: head | guard | timeout | body, Next :: head | guard, contexts()) -> [element()].
in_clauses([], _, _, _) -> [];
in_clauses(Es, body, Next, Cs) ->
    {Body, Rest} = statements(Es, []),
    with_commas(Body, S -> in_statement(S, Cs)) ++ case Rest of
        [] -> [];
        [{dot, _} | _] -> Rest;
        [{'after', _} = E | T] -> [E | in_clauses(T, lists:keymember('->', 1, T) ? timeout : body, Next, Cs)];
        [E | T] -> [E | in_clauses(T, Next, Next, Cs)]
    end;
in_clauses(Es, As, Next, Cs) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | T]} ->
            {Pattern, Guard} = As !== head ? {[], Head} : lists:splitwith(E -> element(1, E) !== 'when', Head),
            in_pattern(Pattern, Cs) ++ in_guards(Guard, As, Cs) ++ [Arrow | in_clauses(T, body, Next, Cs)];
        {_, []} -> in_expression(Es, Cs)
    end.

-spec in_statement([element()], contexts()) -> [element()].
in_statement(Es, Cs) ->
    case lists:splitwith(E -> element(1, E) not in ['=', '?='], Es) of
        {Pattern, [Sign | T]} -> in_pattern(Pattern, Cs) ++ [Sign | in_statement(T, Cs)];
        {_, []} -> in_expression(Es, Cs)
    end.

%% X -> Expression, or a value
-spec in_argument([element()], contexts()) -> [element()].
in_argument(Es, Cs) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | Body]} -> in_pattern(Head, Cs) ++ [Arrow | in_expression(Body, Cs)];
        {_, []} -> in_statement(Es, Cs)
    end.

%% The atom would be taken for the value, or the value for the atom: who writes says which.
-spec in_pattern([element()], contexts()) -> [element()].
in_pattern(Es, Cs) ->
    in_expression(Es, #{N => {pattern, kind_of_name(C)} || N := C <- Cs, not is_only_read(C)}).

%% Its name alone is the atom: only what comes after the dot says that it is the value.
-spec is_only_read(context() | kv_store() | session() | principal | {pattern | guard, context | store}) -> boolean().
is_only_read(#{session := true, app := none}) -> true;
is_only_read(C) -> C === principal.

-spec kind_of_name(context() | kv_store() | session() | {pattern | guard, context | store}) -> context | store.
kind_of_name({_, Kind}) -> Kind;
kind_of_name(C) -> is_map_key(store, C) ? store : context.

-spec in_expression([element()], contexts() | places()) -> [element()].
in_expression(Es, Cs) when map_size(Cs) === 0 -> Es;
in_expression(Es, Cs) -> in_expression(Es, none, Cs).

%% Before: the element before this one, and none when it does not matter.
-spec in_expression([element()], Before :: element() | none, contexts() | places()) -> [element()].
in_expression([{'#', _} = H | T], _, Cs) ->
    {Name, T1} = lists:splitwith(E -> element(1, E) in ['?', atom, var, ':'], T),
    case T1 of
        [{group, {'{', _} = O, Inside, C} | T2] -> [H | Name] ++ [{group, O, in_fields(Inside, Cs), C} | in_expression(T2, none, Cs)];
        %% #name.field
        [{'.', _} = D, K | T2] -> [H | Name] ++ [D, K | in_expression(T2, none, Cs)];
        _ -> [H | Name] ++ in_expression(T1, none, Cs)
    end;
in_expression([{atom, _, kylix_session} = A, {':', _}, {atom, _, update}, {group, {'(', _}, _, _} = G | T], _, #{session := #{app := App}} = Cs) ->
    At = place(A),
    App === none andalso fail(At, "session: no module of this application says what a session keeps: write -session(user_session)", []),
    [event_atom(atom_join(["session", ".update"]), At) | in_expression([G | T], none, Cs)];
in_expression([{atom, _, N} = A | T], Before, Cs) when is_map_key(N, Cs) ->
    case is_quoted_atom(A) orelse is_name(Before, T, map_get(N, Cs)) of
        true -> [A | in_expression(T, A, Cs)];
        false ->
            At = place(A),
            Suffix = case map_get(N, Cs) of
                {pattern, store} -> fail(At, "~ts is the name of a store, that is not a pattern: for the atom, write '~ts'", [atom(N), atom_to_list(N)]);
                {guard, store} -> fail(At, "the store ~ts cannot be read in a guard: put what it has in a variable before", [atom(N)]);
                #{store := true} ->
                    case T of [{'.', _} | _] -> fail(At, "the store ~ts has no fields: read it with kylix_kv:get(~ts, Key)", [atom(N), atom(N)]); _ -> ".store" end;
                {pattern, _} -> fail(At, "~ts is the name of a context, that is not a pattern: for the atom, write '~ts'", [atom(N), atom_to_list(N)]);
                {guard, _} -> fail(At, "the context ~ts cannot be read in a guard: put what it has in a variable before", [atom(N)]);
                principal -> ".value";
                #{session := true} = Session -> known_path(T, session_shape(Session), ~s"session"), ".value";
                #{app := App, type := Type} -> known_path(T, {named, App, Type, []}, atom_to_list(N)), ".value"
            end,
            [event_atom(atom_join([atom_to_list(N), Suffix]), At), {group, token('(', At), [], token(')', At)} | in_expression(T, none, Cs)]
    end;
in_expression([{group, {O, _} = Open, Inside, Close} = G | T], _, Cs) ->
    New = if
        O === 'begin'; O === 'case'; O === 'try'; O === 'maybe'; element(1, Open) === atom -> in_clauses(Inside, body, head, Cs);
        O === 'fun'; O === 'receive' -> in_clauses(Inside, head, head, Cs);
        O === 'if' -> in_clauses(Inside, guard, guard, Cs);
        true ->
            case {lists:keymember('||', 1, Inside), query(Inside)} of
                {true, _} -> in_comprehension(Inside, Cs);
                {_, true} -> in_query(Inside, Cs);
                _ -> with_commas(Inside, E -> in_argument(E, Cs))
            end
    end,
    [{group, Open, New, Close} | in_expression(T, G, Cs)];
in_expression([E | T], Before, Cs) ->
    case is_space(E) andalso Before !== none andalso element(1, Before) === atom of
        %% X is config
        true -> [E | in_expression(T, Before, Cs)];
        false -> [E | in_expression(T, E, Cs)]
    end;
in_expression([], _, _) -> [].

%% The after of a receive takes any expression.
-spec in_guards([element()], head | guard | timeout, contexts()) -> [element()].
in_guards(Es, As, Cs) -> in_expression(Es, As === timeout ? Cs : #{N => {guard, kind_of_name(C)} || N := C <- Cs, not is_only_read(C)}).

%% config(X), config:f(), M:config(), fun config/1, #{config => 1}, X.config, ?config, X as config() and f(config := 1)
-spec is_name(element() | none, After :: [element()], context() | kv_store() | session() | principal | {pattern | guard, context | store}) -> boolean().
is_name(Before, T, C) ->
    IsAfter = Before !== none andalso (element(1, Before) in ['.', '?', 'fun'] orelse element(1, Before) === atom andalso element(3, Before) in [is, as]),
    IsAfter orelse case {T, skip(T)} of
        {[{'.', _}, K | _], _} when element(1, K) === atom -> false;
        {[{'.', _}, K | _], _} -> not erl_scan:reserved_word(element(1, K));
        {[{group, {'(', _}, _, _} | _], _} -> true;
        {[{':', _}, {K, _, _} | _], _} when K === atom; K === var -> true;
        {[{'/', _}, {integer, _, _} | _], _} -> true;
        {_, [{K, _} | _]} when K === '=>'; K === ':=' -> true;
        %% Alone, it is the atom.
        _ -> is_only_read(C)
    end.

-spec in_fields([element()], contexts() | places()) -> [element()].
in_fields(Inside, Cs) ->
    case {lists:keymember('||', 1, Inside), query(Inside)} of
        {true, _} -> in_comprehension(Inside, Cs);
        {_, true} -> in_query(Inside, Cs);
        _ -> with_commas(Inside, fun(F) ->
            case lists:splitwith(E -> element(1, E) not in ['=>', ':=', '='], F) of
                {Key, [Sign | V]} -> in_key(Key, Cs) ++ [Sign | in_statement(V, Cs)];
                {Key, []} -> in_key(Key, Cs)
            end
        end)
    end.

%% config and config.server are the names of keys.
-spec in_key([element()], contexts() | places()) -> [element()].
in_key(Es, Cs) -> case skip(Es) of [{atom, _, _} | _] -> Es; _ -> in_expression(Es, Cs) end.

-spec in_comprehension([element()], contexts() | places()) -> [element()].
in_comprehension(Inside, Cs) ->
    {Made, [Bars | Parts]} = lists:splitwith(E -> element(1, E) !== '||', Inside),
    with_commas(Made, E -> in_argument(E, Cs)) ++ [Bars | with_commas(Parts, E -> in_generator(E, Cs))].

-spec in_generator([element()], contexts() | places()) -> [element()].
in_generator(Es, Cs) ->
    case lists:splitwith(E -> element(1, E) not in ['<-', '<=', '<:-', '<:='], Es) of
        {Pattern, [Arrow | T]} ->
            {List, More} = lists:splitwith(E -> element(1, E) !== '&&', T),
            in_pattern(Pattern, Cs) ++ [Arrow | in_expression(List, Cs)] ++ (case More of [] -> []; [And | T1] -> [And | in_generator(T1, Cs)] end);
        {_, []} -> in_statement(Es, Cs)
    end.

%% from Pattern in List, and join Pattern in List
-spec in_query([element()], contexts() | places()) -> [element()].
in_query(Es, Cs) ->
    case lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) in [from, join]), Es) of
        {Before, [From | T]} ->
            {Pattern, Rest} = lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === in), T),
            with_commas(Before, E -> in_statement(E, Cs)) ++ [From | in_pattern(Pattern, Cs)] ++ in_query(from_store(Rest, Cs), Cs);
        {_, []} -> with_commas(Es, E -> in_statement(E, Cs))
    end.

%% from P in products reads all of the values of the store.
-spec from_store([element()], contexts() | places()) -> [element()].
from_store([In | T] = Es, Cs) ->
    case lists:splitwith(fun is_space/1, T) of
        {Space, [{atom, _, N} = A | After]} when is_map_key(N, Cs) ->
            case is_quoted_atom(A) orelse is_name(none, After, map_get(N, Cs)) orelse (case {map_get(N, Cs), After} of {#{store := true}, [{'.', _} | _]} -> true; {#{store := true}, _} -> false; _ -> true end) of
                true -> Es;
                false ->
                    At = place(A),
                    [In | Space] ++ [token(kylix_kv, At), token(':', At), token(rows, At), {group, token('(', At), [A], token(')', At)} | After]
            end;
        _ -> Es
    end;
from_store([], _) -> [].

%% config.server.prot: the type says all the keys that there are.
-spec known_path([element()], shape(), Path :: erlang:string()) -> ok.
known_path([{'.', _}, {_, _, K} = E | T], Shape, Path) when is_atom(K) ->
    Fields = case is_group_first(T) ? none : real(Shape) of
        {map, Ps} -> lists:all(({_, S, _}) -> element(1, S) === value, Ps) ? [{F, V} || {_, {value, F}, V} <- Ps] : none;
        {record, _, _, _} = R -> fields_of(R);
        _ -> none
    end,
    case Fields === none orelse lists:keyfind(K, 1, Fields) of
        true -> ok;
        {_, Next} -> known_path(T, Next, str([Path, ".", atom_to_list(K)]));
        false when Path === ~s"session.data", Fields === [] ->
            fail(place(E), "session: no module of this application says what a session keeps: write -session(user_session)", []);
        false ->
            Has = lists:join(", ", [atom(F) || {F, _} <- Fields, is_atom(F)]),
            case hd(string:split(Path, ~s".")) of
                ~s"session" -> fail(place(E), "session: ~ts has no ~ts: it has ~ts", [Path, atom(K), Has]);
                _ -> fail(place(E), "the context ~ts has no ~ts: it has ~ts", [Path, atom(K), Has])
            end
    end;
%% config.server?.port
known_path([{'?', _} | [{'.', _} | _] = T], Shape, Path) -> known_path(T, Shape, Path);
known_path(_, _, _) -> ok.

%% -------------------------------------------------------------------
%% The routes of kylix_flash, beside the function that answers them:
%%
%%   index(Req) get "/" -> ...;
%%   index(Req) post -> ...
%% -route({"/", [get, post], index}). (or -route([...])) is the only way
%% to declare Flash routes in .ks modules (#187). Routes must appear in
%% the module header before any function definitions and are validated at
%% compile time (path syntax, methods, exported arity-1 handler, conflicts).
%%
%% index.before(Req) -> ... is the function 'index.before'/1, exported, that
%% kylix_flash looks for.
%% -------------------------------------------------------------------

-define(METHODS, [get, post, put, patch, delete, head, options, socket]).
-define(IS_METHOD(M), (M =:= get orelse M =:= post orelse M =:= put orelse M =:= patch orelse M =:= delete orelse M =:= head orelse M =:= options orelse M =:= socket)).

-define(EVENTS, [before, 'after', close, text, binary, info, timeout]).

-spec routes([[element()]]) -> [[element()]].
routes(Forms0) ->
    Forms = Forms0.map(F -> event_names(F)),
    Functions = functions(Forms),
    Events = lists:usort([{atom_join([N, ".", E]), Arity} || {F, Arity} <- Functions.keys(), [N, E] <- [string:split(atom_to_list(F), ".")], N !== []]),
    [event(E, At, Functions) || Forms !== Forms0, F <- Forms, [{atom, _, N} = Name, {group, {'(', _}, Args, _} | _] <- [skip(F)], E <- [{N, count(Args)}], E in Events, At <- [place(Name)]],
    [reject_inline_routes(F) || F <- Forms],
    ExplicitRoutes = validate_route_attrs(Forms, Functions),
    case {ExplicitRoutes, Events} of
        {[], []} -> Forms;
        _ ->
            Types = [[". -type ", T, "() :: kylix_flash:", T, "()"] || T <- ["request", "response"], uses_type(Forms, atom_join(T))],
            ExportEvents = [[". -export([", lists:join(", ", [[atom(N), "/", integer_to_list(A)] || {N, A} <- Events]), "])"] || Events !== []],
            case {Types, ExportEvents} of
                {[], []} -> Forms;
                _ ->
                    [case attribute(F) of {module, _, _, _} -> lists:droplast(F) ++ [{raw, [ExportEvents, Types]}, lists:last(F)]; _ -> F end || F <- Forms]
            end
    end.

%% index.before( at the beginning of a function, of its next clauses and of its -spec; and -after(f), that is a word of Erlang.
-spec event_names([element()]) -> [element()].
event_names(Form) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {'after', At}, {group, {'(', _}, _, _} = G | T] -> Space ++ [M, event_atom('after', erl_anno:location(At)), G | T];
        [{'-', _} = M, {atom, _, spec} = A | T] -> Space ++ [M, A | event_name(T)];
        _ -> event_name(Form)
    end.

-spec event_name([element()]) -> [element()].
event_name(Es) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Es),
    case Rest of
        [{atom, _, N} = E, {'.', _}, K, {group, {'(', _}, _, _} = G | T] when element(1, K) === atom; element(1, K) === 'after' ->
            Event = case K of {atom, _, A} -> A; _ -> 'after' end,
            Event in ?EVENTS orelse fail(place(K), "there is no event ~ts: it is one of ~ts", [atom(Event), lists:join(", ", [atom_to_list(X) || X <- ?EVENTS])]),
            Space ++ [event_atom(atom_join([atom_to_list(N), ".", atom_to_list(Event)]), place(E)), G | next_event_name(T)];
        _ -> Es
    end.

-spec next_event_name([element()]) -> [element()].
next_event_name(Es) ->
    case lists:splitwith(E -> element(1, E) !== ';', Es) of
        {Before, [Semi | T]} -> Before ++ [Semi | next_or_guard(T)];
        {Before, []} -> Before
    end.

%% The ; may be of a guard, and what follows is not a head.
-spec next_or_guard([element()]) -> [element()].
next_or_guard(T) -> case event_name(T) of T -> next_event_name(T); Named -> Named end.

-spec event_atom(atom(), place()) -> element().
event_atom(A, At) -> {atom, erl_anno:set_text(str(["'", atom_to_list(A), "'"]), erl_anno:new(At)), A}.

-spec event({atom(), arity()}, place(), #{{atom(), arity()} => true}) -> ok.
event({F, Arity}, At, Functions) ->
    [Name, Event] = string:split(atom_to_list(F), "."),
    Args = case unicode:characters_to_binary(Event) of <<"before">> -> 1; <<"timeout">> -> 1; _ -> 2 end,

    Arity === Args orelse fail(At, "~ts.~ts takes ~w argument~ts", [Name, Event, Args, [$s || Args !== 1]]),
    {list_to_atom(Name), 1} in Functions orelse fail(At, "~ts.~ts is an event of ~ts/1, that is not here", [Name, Event, Name]),
    ok.

%% Whether a -spec or a -type has T() without a module, and T is not declared there.
-spec uses_type([[element()]], atom()) -> boolean().
uses_type(Forms, T) ->
    Own = lists:append([own_types(F) || F <- Forms]),
    not lists:keymember({T, 0}, 1, Own) andalso Forms.any(F -> case skip(F) of
        [{'-', _}, {atom, _, K} | Es] when K in [spec, callback, type, opaque, record] -> has_type(plain(Es), T);
        _ -> false
    end).

-spec has_type([element()], atom()) -> boolean().
has_type([{':', _}, {atom, _, _} | Es], T) -> has_type(Es, T);
has_type([{atom, _, T}, {'(', _}, {')', _} | _], T) -> true;
has_type([_ | Es], T) -> has_type(Es, T);
has_type([], _) -> false.

%% Reject the removed inline route syntax (e.g. `index(Req) get "/" -> ...`) with actionable guidance (#187).
-spec reject_inline_routes([element()]) -> ok.
reject_inline_routes(Form) ->
    case skip(Form) of
        [{atom, _, Name}, {group, {'(', _}, _, _} | _] ->
            check_inline_clauses(Form, Name);
        _ -> ok
    end.

-spec check_inline_clauses([element()], atom()) -> ok.
check_inline_clauses(Form, Name) ->
    {Head, T} = lists:splitwith(E -> element(1, E) !== '->', Form),
    {_Body, Rest} = lists:splitwith(E -> element(1, E) !== ';', T),
    case lists:splitwith(E -> element(1, E) !== group, Head) of
        {_Before, [_Args | After]} when T !== [] ->
            {Words, _Guard} = lists:splitwith(E -> element(1, E) !== 'when' andalso not (element(1, E) === atom andalso element(3, E) === safecall), After),
            case plain(Words) of
                [{atom, _, W} = E | _] when ?IS_METHOD(W) ->
                    fail(place(E), "inline route syntax on ~ts/1 was removed; declare -route({Path, Methods, ~ts}). in the module header and write a normal function with -spec", [atom(Name), atom(Name)]);
                [{atom, _, _} = E, Next | _] when element(1, Next) === string ->
                    fail(place(E), "inline route syntax on ~ts/1 was removed; declare -route({Path, Methods, ~ts}). in the module header and write a normal function with -spec", [atom(Name), atom(Name)]);
                _ ->
                    case Rest of
                        [] -> ok;
                        [_Semi | More] -> check_inline_clauses(More, Name)
                    end
            end;
        _ -> ok
    end.

%% Validate all explicit -auth(...), -policy(...), and -route(...) attributes (#187, #200):
%% 1. Must appear in the module header before any function definitions.
%% 2. -route accepts {Path, Methods, Handler}, #{path => ..., methods => [...], handler => ..., policy => ...}, or lists thereof.
%% 3. In protected modules (-auth, -policy, or any route with policy), every route must declare an explicit valid policy.
-spec validate_route_attrs([[element()]], #{{atom(), arity()} => true}) -> [{erlang:string(), [atom()], atom()}].
validate_route_attrs(Forms, Functions) ->
    Attributes = [{N, plain([G])} || F <- Forms, {N, _, G, _} <- [attribute(F)]],
    All = [1 || {compile, G} <- Attributes, {atom, _, export_all} <- G] !== [],
    Exports = lists:append([names(G) || {export, G} <- Attributes]),
    {Routes, Policies, HasAuth, _SeenFun, _SeenKeys} = lists:foldl(fun(Form, {Acc, Pols, Auth0, SeenFun, SeenKeys}) ->
        case attribute(Form) of
            {auth, AttrHead, {group, {'(', _}, Inner, _}, _} ->
                At = place(hd(skip(AttrHead))),
                SeenFun andalso fail(At, "-auth must be declared in the module header before function definitions", []),
                Auth0 andalso fail(At, "duplicate -auth declaration in this module", []),
                validate_auth_attr(skip(Inner), At),
                {Acc, Pols, true, SeenFun, SeenKeys};
            {policy, AttrHead, {group, {'(', _}, Inner, _}, _} ->
                At = place(hd(skip(AttrHead))),
                SeenFun andalso fail(At, "-policy must be declared in the module header before function definitions", []),
                PolName = validate_policy_attr(skip(Inner), Functions, At),
                maps:is_key(PolName, Pols) andalso fail(At, "duplicate -policy ~ts in this module", [atom(PolName)]),
                {Acc, Pols#{PolName => At}, Auth0, SeenFun, SeenKeys};
            {route, AttrHead, {group, {'(', _}, Inner, _}, _} ->
                At = place(hd(skip(AttrHead))),
                SeenFun andalso fail(At, "-route must be declared in the module header before function definitions", []),
                Entries = parse_route_attr(skip(Inner), At),
                {Acc1, SeenKeys1} = lists:foldl(fun({EntryAt, Path, Methods, Handler, Policy}, {A0, SK0}) ->
                    validate_route_path(Path, EntryAt),
                    validate_route_methods(Methods, Handler, EntryAt),
                    {Handler, 1} in Functions orelse fail(EntryAt, "-route handler ~ts/1 is not defined in this module", [atom(Handler)]),
                    (All orelse {Handler, 1} in Exports) orelse fail(EntryAt, "~ts/1 answers a route, and is not in -export", [atom(Handler)]),
                    NormPath = normalize_route_path(Path),
                    SK1 = lists:foldl(fun(M, SK) ->
                        Key = {NormPath, M},
                        case maps:is_key(Key, SK) of
                            true -> fail(EntryAt, "duplicate -route for ~ts ~ts in this module", [atom(M), Path]);
                            false -> SK#{Key => true}
                        end
                    end, SK0, Methods),
                    {[{EntryAt, Path, Methods, Handler, Policy} | A0], SK1}
                end, {Acc, SeenKeys}, Entries),
                {Acc1, Pols, Auth0, SeenFun, SeenKeys1};
            none ->
                IsFun = case skip(Form) of
                    [{atom, _, _}, {group, {'(', _}, _, _} | _] -> true;
                    _ -> false
                end,
                {Acc, Pols, Auth0, SeenFun orelse IsFun, SeenKeys};
            _ ->
                {Acc, Pols, Auth0, SeenFun, SeenKeys}
        end
    end, {[], #{}, false, false, #{}}, Forms),
    Ordered = lists:reverse(Routes),
    Protected = HasAuth orelse map_size(Policies) > 0 orelse lists:any(fun({_, _, _, _, Pol}) -> Pol !== none end, Ordered),
    [case Pol of
        none when Protected ->
            fail(EAt, "-route ~ts in protected module requires an explicit policy (public, deny, or a declared -policy)", [Path]);
        none ->
            ok;
        public ->
            ok;
        deny ->
            ok;
        Name ->
            maps:is_key(Name, Policies) orelse fail(EAt, "-route references unknown -policy ~ts", [atom(Name)])
    end || {EAt, Path, _, _, Pol} <- Ordered],
    [{Path, Methods, Handler} || {_, Path, Methods, Handler, _} <- Ordered].

-spec validate_auth_attr([element()], place()) -> ok.
validate_auth_attr([{'#', _}, {group, {'{', _}, Inside, _}], At) ->
    Entries = parse_attr_map(Inside, At, "-auth"),
    Entries !== [] orelse fail(At, "-auth map cannot be empty; expected -auth(#{default => deny}).", []),
    [case K of
        default ->
            case V of
                [{atom, _, deny}] -> ok;
                _ -> fail(At, "-auth default must be deny", [])
            end;
        _ ->
            fail(At, "unknown key ~ts in -auth; allowed keys: default", [atom(K)])
    end || {K, V} <- Entries],
    ok;
validate_auth_attr(_, At) ->
    fail(At, "malformed -auth attribute; expected -auth(#{default => deny}).", []).

-spec validate_policy_attr([element()], #{{atom(), arity()} => true}, place()) -> atom().
validate_policy_attr([{group, {'{', _}, Inside, _}], Functions, At) ->
    case commas(Inside, []) of
        [NamePart, SpecPart] ->
            Name = case skip(NamePart) of
                [{atom, _, N}] -> N;
                _ -> fail(At, "-policy name must be an atom", [])
            end,
            Name in [public, deny] andalso fail(At, "-policy name ~ts is reserved", [atom(Name)]),
            case skip(SpecPart) of
                [{'#', _}, {group, {'{', _}, MapInside, _}] ->
                    Entries = parse_attr_map(MapInside, At, "-policy"),
                    Entries !== [] orelse fail(At, "-policy ~ts specification map cannot be empty", [atom(Name)]),
                    [validate_policy_entry(K, V, Functions, At) || {K, V} <- Entries],
                    Name;
                _ ->
                    fail(At, "-policy ~ts specification must be a map #{...}", [atom(Name)])
            end;
        _ ->
            fail(At, "malformed -policy attribute; expected -policy({name, #{...}}).", [])
    end;
validate_policy_attr(_, _Functions, At) ->
    fail(At, "malformed -policy attribute; expected -policy({name, #{...}}).", []).

-spec validate_policy_entry(atom(), [element()], #{{atom(), arity()} => true}, place()) -> ok.
validate_policy_entry(authenticated, [{atom, _, B}], _Functions, _At) when B === true; B === false ->
    ok;
validate_policy_entry(authenticated, _, _Functions, At) ->
    fail(At, "-policy authenticated must be true or false", []);
validate_policy_entry(principals, [{group, {'[', _}, Inside, _}], _Functions, At) ->
    Items = commas(Inside, []),
    Items !== [] orelse fail(At, "-policy principals cannot be empty", []),
    [case skip(Item) of
        [{atom, _, PK}] when PK in [user, service, agent, service_account] -> ok;
        [{atom, _, Bad}] -> fail(At, "invalid principal_kind ~ts in -policy principals; expected user, service, agent, or service_account", [atom(Bad)]);
        _ -> fail(At, "-policy principals must be a list of principal_kind atoms", [])
    end || Item <- Items],
    ok;
validate_policy_entry(principals, _, _Functions, At) ->
    fail(At, "-policy principals must be a list of principal_kind atoms", []);
validate_policy_entry(K, [{group, {'[', _}, Inside, _}], _Functions, At) when K === roles; K === permissions ->
    Items = commas(Inside, []),
    [case skip(Item) of
        [{string, _, _}] -> ok;
        _ -> fail(At, "-policy ~ts must be a list of string literals", [atom(K)])
    end || Item <- Items],
    ok;
validate_policy_entry(K, _, _Functions, At) when K === roles; K === permissions ->
    fail(At, "-policy ~ts must be a list of string literals", [atom(K)]);
validate_policy_entry(authorizer, [{atom, _, _}], _Functions, _At) ->
    ok;
validate_policy_entry(authorizer, _, _Functions, At) ->
    fail(At, "-policy authorizer must be a provider atom", []);
validate_policy_entry(authorize, [{group, {'{', _}, Inside, _}], _Functions, At) ->
    case commas(Inside, []) of
        [ModPart, FunPart] ->
            case {skip(ModPart), skip(FunPart)} of
                {[{atom, _, _}], [{atom, _, _}]} -> ok;
                _ -> fail(At, "-policy authorize must be {Module, Function} or a local function atom", [])
            end;
        _ ->
            fail(At, "-policy authorize must be {Module, Function} or a local function atom", [])
    end;
validate_policy_entry(authorize, [{atom, _, Fun}], Functions, At) ->
    {Fun, 1} in Functions orelse fail(At, "-policy authorize callback ~ts/1 is not defined in this module", [atom(Fun)]),
    ok;
validate_policy_entry(authorize, _, _Functions, At) ->
    fail(At, "-policy authorize must be {Module, Function} or a local function atom", []);
validate_policy_entry(K, _, _Functions, At) ->
    fail(At, "unknown key ~ts in -policy; allowed keys: authenticated, principals, roles, permissions, authorizer, authorize", [atom(K)]).

-spec parse_attr_map([element()], place(), erlang:string()) -> [{atom(), [element()]}].
parse_attr_map(Inside, At, Label) ->
    case skip(Inside) of
        [] -> [];
        _ ->
            Items = commas(Inside, []),
            {Pairs, _Seen} = lists:foldl(fun(Item, {Acc, Seen}) ->
                Clean = [E || E <- Item, not is_space(E)],
                case Clean of
                    [{atom, _, K}, {'=>', _} | ValToks] ->
                        maps:is_key(K, Seen) andalso fail(At, "duplicate key ~ts in ~ts map", [atom(K), Label]),
                        {[{K, ValToks} | Acc], Seen#{K => true}};
                    _ ->
                        fail(At, "malformed map entry in ~ts; expected key => value", [Label])
                end
            end, {[], #{}}, Items),
            lists:reverse(Pairs)
    end.

-spec parse_route_attr([element()], place()) -> [{place(), erlang:string(), [atom()], atom(), atom() | none}].
parse_route_attr([{group, {'{', _}, _, _} = Tuple], _At) ->
    [parse_route_tuple(Tuple)];
parse_route_attr([{'#', _}, {group, {'{', _}, _, _} = Map], At) ->
    [parse_route_map(Map, At)];
parse_route_attr([{group, {'[', _}, Inside, _}], At) ->
    Items = commas(Inside, []),
    Items !== [] orelse fail(At, "-route list cannot be empty", []),
    [case skip(Item) of
        [{group, {'{', _}, _, _} = T] -> parse_route_tuple(T);
        [{'#', _}, {group, {'{', _}, _, _} = M] -> parse_route_map(M, At);
        _ -> fail(At, "malformed -route entry; expected {Path, [Methods], Handler} or #{path => ..., methods => [...], handler => ..., policy => ...}", [])
    end || Item <- Items];
parse_route_attr(_, At) ->
    fail(At, "malformed -route attribute; expected -route({Path, [Methods], Handler}). or -route(#{path => ..., methods => [...], handler => ..., policy => ...}).", []).

-spec parse_route_map(element(), place()) -> {place(), erlang:string(), [atom()], atom(), atom() | none}.
parse_route_map({group, {'{', _} = Open, Inside, _}, _OuterAt) ->
    At = place(Open),
    Entries = parse_attr_map(Inside, At, "-route"),
    [K in [path, methods, handler, policy] orelse fail(At, "unknown key ~ts in -route; allowed keys: path, methods, handler, policy", [atom(K)]) || {K, _} <- Entries],
    Map = maps:from_list(Entries),
    Path = case maps:find(path, Map) of
        {ok, [{string, _, P}]} -> P;
        {ok, _} -> fail(At, "-route path must be a string literal starting with '/'", []);
        error -> fail(At, "-route map missing required key path", [])
    end,
    Methods = case maps:find(methods, Map) of
        {ok, [{group, {'[', _}, MInside, _}]} ->
            case skip(MInside) of
                [] -> [];
                _ ->
                    [case skip(M) of
                        [{atom, _, MA}] -> MA;
                        _ -> fail(At, "-route methods must be a list of method atoms", [])
                    end || M <- commas(MInside, [])]
            end;
        {ok, _} -> fail(At, "-route methods must be a non-empty list such as [get]", []);
        error -> fail(At, "-route map missing required key methods", [])
    end,
    Handler = case maps:find(handler, Map) of
        {ok, [{atom, _, H}]} -> H;
        {ok, _} -> fail(At, "-route handler must be a function name atom", []);
        error -> fail(At, "-route map missing required key handler", [])
    end,
    Policy = case maps:find(policy, Map) of
        {ok, [{atom, _, Pol}]} -> Pol;
        {ok, _} -> fail(At, "-route policy must be an atom (public, deny, or a declared -policy name)", []);
        error -> none
    end,
    {At, Path, Methods, Handler, Policy}.

-spec parse_route_tuple(element()) -> {place(), erlang:string(), [atom()], atom(), none}.
parse_route_tuple({group, {'{', _} = Open, Inside, _}) ->
    At = place(Open),
    case commas(Inside, []) of
        [PathPart, MethodsPart, HandlerPart] ->
            Path = case skip(PathPart) of
                [{string, _, P}] -> P;
                _ -> fail(At, "-route path must be a string literal starting with '/'", [])
            end,
            Methods = case skip(MethodsPart) of
                [{group, {'[', _}, MInside, _}] ->
                    case skip(MInside) of
                        [] -> [];
                        _ ->
                            [case skip(M) of
                                [{atom, _, MA}] -> MA;
                                _ -> fail(At, "-route methods must be a list of method atoms", [])
                            end || M <- commas(MInside, [])]
                    end;
                _ -> fail(At, "-route methods must be a non-empty list such as [get]", [])
            end,
            Handler = case skip(HandlerPart) of
                [{atom, _, H}] -> H;
                _ -> fail(At, "-route handler must be a function name atom", [])
            end,
            {At, Path, Methods, Handler, none};
        _ ->
            fail(At, "malformed -route tuple; expected {Path, [Methods], Handler}", [])
    end.

-spec validate_route_path(erlang:string(), place()) -> ok.
validate_route_path([$/ | _] = Path, At) ->
    [_ | Parts] = string:split(Path, ~s"/", all),
    [validate_route_part(P, Path, At) || P <- Parts],
    ok;
validate_route_path(_, At) ->
    fail(At, "a -route path must begin with /", []).

-spec validate_route_part(erlang:string(), erlang:string(), place()) -> ok.
validate_route_part([$< | T], Path, At) ->
    case lists:reverse(T) of
        [$> | RevInner] when RevInner !== [] ->
            Inner = lists:reverse(RevInner),
            case string:split(Inner, ~s":") of
                [Name] when Name !== [] -> ok;
                [Kind, Name] when Name !== [], Kind in [~s"string", ~s"int", ~s"path"] -> ok;
                _ -> fail(At, "invalid -route parameter in path ~ts", [Path])
            end;
        _ -> fail(At, "unclosed parameter in -route path ~ts", [Path])
    end;
validate_route_part(Part, Path, At) ->
    (lists:member($<, Part) orelse lists:member($>, Part)) andalso fail(At, "invalid -route path segment in ~ts", [Path]),
    ok.

-spec validate_route_methods([atom()], atom(), place()) -> ok.
validate_route_methods([], _Handler, At) ->
    fail(At, "-route methods list cannot be empty", []);
validate_route_methods(Methods, Handler, At) ->
    [?IS_METHOD(M) orelse fail(At, "there is no method ~ts: it is one of ~ts", [atom(M), lists:join(", ", [atom(X) || X <- ?METHODS])]) || M <- Methods],
    (socket in Methods andalso Methods !== [socket]) andalso fail(At, "~ts is a socket, and answers no other method", [atom(Handler)]),
    ok.

-spec normalize_route_path(erlang:string()) -> [erlang:string()].
normalize_route_path(Path) ->
    [_ | Parts] = string:split(Path, ~s"/", all),
    [case P of
        [$< | T] ->
            Inner = string:trim(T, trailing, ~s">"),
            case string:split(Inner, ~s":") of
                [_] -> ~s"<string>";
                [Kind, _] -> ~s"<" ++ Kind ++ ~s">"
            end;
        _ -> P
    end || P <- Parts].

%% -------------------------------------------------------------------
%% -proto(packet, {version :: u8(), id = 0 :: u32(), _ :: bits(3), ...}).
%%
%% It is a record, and a layout that only exists here: <<P:packet/proto>>
%% and <<#packet{id = Id}/proto>> become the bit syntax that one would write.
%% A pattern takes from the bytes only the fields that it names. This is
%% done in the Tree, before everything else, and only in a module with protos.
%% -------------------------------------------------------------------

-type endian() :: big | little | native.
-type layout() :: {uint | int | float, Bits :: pos_integer(), endian()} | {bits, pos_integer()} | {proto, atom()}.
%% The default is a text, as it is also in the attribute that other modules read.
-type protos() :: #{atom() => [{Field :: atom(), Default :: none | erlang:string(), layout()}]}.

-spec protos([[element()]], file:filename()) -> [[element()]].
protos(Forms, File) ->
    Attributes = [{N, G} || F <- Forms, {N, _, G, _} <- [attribute(F)]],
    Own = lists:append([own_types(F) || F <- Forms]),
    Names = [N || {{N, _}, _} <- Own],
    Typed = [concrete(F, (N, Args) -> N in Names orelse N in [byte, float] ? none : case number_layout(N, plain(Args), big) of none -> none; L -> type_text(L) end) || F <- Forms],
    case lists:keymember(proto, 1, Attributes) orelse lists:keymember(use_proto, 1, Attributes) of
        false -> Typed;
        true ->
            Used = lists:append([used_protos(G, File) || {use_proto, G} <- Attributes]),
            Mine = [declared(G, Own) || {proto, G} <- Attributes],
            Known = maps:from_list(Used ++ Mine),
            [layout_bits({proto, N}, Known, [], place(G)) || {proto, G} <- Attributes, {N, _} <- [declared(G, Own)]],
            [case attribute(F) of
                {module, _, _, _} -> lists:droplast(F) ++ [{raw, [about(P) || P <- Used ++ Mine]}, lists:last(F)];
                {proto, _, G, _} -> lists:takewhile(fun is_space/1, F) ++ proto_record(G, Own) ++ [lists:last(F)];
                {use_proto, _, G, _} -> [{raw, lists:join(". ", [record_text(P) || P <- used_protos(G, File)])}, newlines(lists:droplast(F)), lists:last(F)];
                {define, Before, {group, Open, Inside, Close}, After} -> Before ++ [{group, Open, expression(Inside, Known), Close} | After];
                _ -> case skip(F) of [{'-', _} | _] -> F; _ -> section(F, head, Known) end
            end || F <- Typed]
    end.

%% -type port() :: u16(): {{Name, Arguments}, What it is}.
-spec own_types([element()]) -> [{{atom(), arity()}, [element()]}].
own_types(Form) ->
    case skip(Form) of
        [{'-', _}, {atom, _, K}, _ | T] when K in [type, opaque, nominal] ->
            case skip(T) of
                [{atom, _, N}, {group, _, Args, _} | T1] -> [{{N, count(Args)}, plain(element(1, where(lists:droplast(T1), [])))}];
                [{atom, _, N} | T1] ->
                    case skip(T1) of
                        [{'::', _} | T2] -> [{{N, 0}, plain(element(1, where(lists:droplast(T2), [])))}];
                        _ -> []
                    end;
                _ -> []
            end;
        _ -> []
    end.

%% The type of the fields, in what is for the compiler: u8() is 0..255.
-type concrete_type() :: fun((Name :: atom(), Args :: [element()]) -> none | erlang:string()).
-spec concrete([element()], concrete_type()) -> [element()].
concrete(Form, Text) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {atom, _, record} = A, {group, Open, Inside, Close} | T] -> Space ++ [M, A, {group, Open, concrete_fields(Inside, Text), Close} | T];
        [{'-', _} = M, {atom, _, K} = A | T] when K in [spec, callback, type, opaque, nominal] ->
            {Before, T1} = lists:splitwith(E -> element(1, E) !== group, T),
            Space ++ [M, A | Before] ++ concrete_types(T1, Text);
        _ -> Form
    end.

-spec concrete_fields([element()], concrete_type()) -> [element()].
concrete_fields([{group, {'{', _} = Open, Inside, Close} | T], Text) ->
    [{group, Open, with_commas(Inside, fun(Field) ->
        {Name, Type} = lists:splitwith(E -> element(1, E) !== '::', Field),
        Name ++ concrete_types(Type, Text)
    end), Close} | T];
concrete_fields([E | T], Text) -> [E | concrete_fields(T, Text)];
concrete_fields([], _) -> [].

-spec concrete_types([element()], concrete_type()) -> [element()].
concrete_types([{':', _} = C, {atom, _, _} = N | T], Text) -> [C, N | concrete_types(T, Text)];
concrete_types([{atom, _, N} = A, {group, {'(', _}, Args, _} = G | T], Text) ->
    case Text(N, Args) of
        none -> [A | concrete_types([G | T], Text)];
        New -> [{raw, ["(", New, ")"]} | concrete_types(T, Text)]
    end;
concrete_types([{group, O, Inside, C} | T], Text) -> [{group, O, concrete_types(Inside, Text), C} | concrete_types(T, Text)];
concrete_types([E | T], Text) -> [E | concrete_types(T, Text)];
concrete_types([], _) -> [].

-spec number_layout(atom(), Args :: [element()], endian()) -> none | layout().
number_layout(bits, [{integer, _, N}], E) when N > 0, N =< 65536 -> {uint, N, N rem 8 === 0 ? E : big};
number_layout(byte, [], _) -> {uint, 8, big};
number_layout(float, [], E) -> {float, 64, E};
number_layout(T, Args, E) ->
    case {lists:keyfind(T, 1, [{u8, uint, 8}, {u16, uint, 16}, {u32, uint, 32}, {u64, uint, 64}, {i8, int, 8}, {i16, int, 16}, {i32, int, 32}, {i64, int, 64}, {f32, float, 32}, {f64, float, 64}]), Args} of
        {{_, K, N}, []} -> {K, N, N === 8 ? big : E};
        {{_, K, N}, [{atom, _, E1}]} when N > 8, E1 in [big, little, native] -> {K, N, E1};
        _ -> none
    end.

-spec type_text(layout()) -> erlang:string().
type_text({uint, N, _}) -> str(["0..", integer_to_list(1 bsl N - 1)]);
type_text({int, N, _}) -> str([integer_to_list(-(1 bsl (N - 1))), "..", integer_to_list(1 bsl (N - 1) - 1)]);
type_text({float, _, _}) -> str("float()");
type_text({bits, N}) -> str(["<<_:", integer_to_list(N), ">>"]);
type_text({proto, N}) -> str(["#", atom(N), "{}"]).

%% {Name, Fields} of the value of a -proto.
-spec declared(element(), [{{atom(), arity()}, [element()]}]) -> {atom(), [{atom(), none | erlang:string(), layout()}]}.
declared({group, _, Inside, _} = G, Own) ->
    case [strip(P) || P <- commas(Inside, [])] of
        [[{atom, _, Name}], [{group, {'{', _}, Fields, _}] | Endian] ->
            E = case Endian of
                [] -> big;
                [[{atom, _, E0}]] when E0 in [big, little, native] -> E0;
                _ -> fail(place(G), "after the fields of a -proto there may be only big, little or native", [])
            end,
            skip(Fields) !== [] orelse fail(place(G), "a -proto needs a field", []),
            Made = [declared_field(F, E, Own, place(G)) || F <- commas(Fields, [])],
            Named = [N || {N, _, _} <- Made, N !== '_'],
            Named -- lists:usort(Named) === [] orelse fail(place(G), "the field ~ts is there twice", [atom(hd(Named -- lists:usort(Named)))]),
            {Name, Made};
        _ -> fail(place(G), "-proto is written as -proto(name, {field :: u8(), ...})", [])
    end.

-spec declared_field([element()], endian(), [{{atom(), arity()}, [element()]}], place()) -> {atom(), none | erlang:string(), layout()}.
declared_field(Field, E, Own, At0) ->
    At = case strip(Field) of [First | _] -> place(First); [] -> At0 end,
    {Left, Right} = lists:splitwith(X -> element(1, X) !== '::', Field),
    Right !== [] orelse fail(At, "a field of a -proto needs its type: field :: u8()", []),
    Layout = layout(plain(tl(Right)), E, Own, [], At),
    case strip(Left) of
        [{var, _, '_'}] -> {'_', none, Layout};
        [{atom, _, N}] -> {N, none, Layout};
        [{atom, _, N} | T] ->
            case skip(T) of
                [{'=', _} | V] when V !== [] -> {N, one_line(strip(V)), Layout};
                _ -> fail(At, "a field of a -proto is written as field = Default :: u8()", [])
            end;
        _ -> fail(At, "a field of a -proto is written as field = Default :: u8()", [])
    end.

%% The text without its comments and ends of line.
-spec one_line([element()]) -> erlang:string().
one_line(Es) ->
    str(Es.map(fun
        ({group, Open, Inside, Close}) -> [text(Open), one_line(Inside), text(Close)];
        (E) -> is_space(E) ? " " : text(E)
    end)).

-spec layout([element()], endian(), [{{atom(), arity()}, [element()]}], Seen :: [atom()], place()) -> layout().
layout([{'<<', _}, {var, _, '_'}, {':', _}, {integer, _, N}, {'>>', _}], _, _, _, _) when N > 0 -> {bits, N};
layout([{'#', _}, {atom, _, N}, {'{', _}, {'}', _}], _, _, _, _) -> {proto, N};
layout([{atom, _, N}, {'(', _} | Args] = Type, E, Own, Seen, At) ->
    case {lists:keyfind({N, 0}, 1, Own), number_layout(N, lists:droplast(Args), E)} of
        {{_, [{'::', _} | Same]}, _} when length(Args) === 1 -> N in Seen ? variable_size(Type, At) : layout(Same, E, Own, [N | Seen], At);
        {_, none} -> variable_size(Type, At);
        {_, Layout} -> Layout
    end;
layout(Type, _, _, _, At) -> variable_size(Type, At).

-spec variable_size([element()], place()) -> no_return().
variable_size(Type, At) -> fail(At, "~ts has no fixed size: a -proto has u8() to u64(), i8() to i64(), f32(), f64(), bits(N), <<_:N>> and #other_proto{}", [[text(T) || T <- Type]]).

-spec layout_bits(layout(), protos(), Seen :: [atom()], place()) -> pos_integer().
layout_bits({_, N, _}, _, _, _) -> N;
layout_bits({bits, N}, _, _, _) -> N;
layout_bits({proto, P}, Known, Seen, At) ->
    P in Seen andalso fail(At, "~ts has itself inside", [atom(P)]),
    lists:sum([layout_bits(L, Known, [P | Seen], At) || {_, _, L} <- fields(P, Known, At)]).

-spec fields(atom(), protos(), place()) -> [{atom(), none | erlang:string(), layout()}].
fields(P, Known, At) -> case Known of #{P := Fields} -> Fields; _ -> fail(At, "there is no -proto(~ts, ...)", [atom(P)]) end.

%% The record in the place of the proto. Each field stays in its line, for the errors of the compiler.
-spec proto_record(element(), [{{atom(), arity()}, [element()]}]) -> [element()].
proto_record({group, _, Inside, _} = G, Own) ->
    {_, Made} = declared(G, Own),
    #{types := Types} = types_in(self),
    Refined = #{K => true || K := {_, _, Where} <- Types, Where !== none},
    [NamePart, FieldsPart | _] = commas(Inside, []),
    {Space, [{group, _, Fields, _} | _]} = lists:splitwith(fun is_space/1, FieldsPart),
    {Code, _} = lists:mapfoldl(fun
        ({Field, {'_', _, _}}, Comma) -> {[newlines(Field)], Comma};
        ({Field, {_, _, Layout}}, Comma) ->
            {Left, Right} = lists:splitwith(X -> element(1, X) !== '::', Field),
            Type = case plain(Right) of
                [_, {atom, _, N}, {'(', _}, {')', _}] when is_map_key({N, 0}, Refined) -> text_of(Right);
                _ -> [":: ", type_text(Layout), newline_text(Right)]
            end,
            {[{raw, Comma} | Left] ++ [{raw, Type}], ","}
    end, "", lists:zip(commas(Fields, []), Made)),
    Head = [{raw, "-record("} | NamePart] ++ [{raw, ","} | Space] ++ [{raw, "{"} | lists:append(Code)] ++ [{raw, "})"}],
    Lost = lines(text(G)) - lines([text(E) || E <- Head]),
    Head ++ [{raw, lists:duplicate(Lost, $\n)}].

-spec record_text({atom(), [{atom(), none | erlang:string(), layout()}]}) -> code().
record_text({Name, Fields}) ->
    ["-record(", atom(Name), ", {", lists:join(", ", [[atom(N), [[" = ", D] || D !== none], " :: ", type_text(L)] || {N, D, L} <- Fields, N !== '_']), "})"].

%% After -module: what other modules read; and a record that is only used in /proto is not one without use.
-spec about({atom(), ks_val()}) -> code().
about({Name, _} = P) -> [". -compile({nowarn_unused_record, ", atom(Name), "}). -kylix_proto(", io_lib:format("~0tp", [P]), ")"].

-spec newlines([element()]) -> element().
newlines(Es) -> {white_space, erl_anno:set_text(newline_text(Es), erl_anno:new({1, 1})), ""}.

-spec newline_text([element()]) -> erlang:string().
newline_text(Es) -> lists:duplicate(lines(text_of(Es)), $\n).

%% -use_proto([a, b]): the protos of a.ks, beside this file, or of an installed module.
-spec used_protos(element(), file:filename()) -> [{atom(), [{atom(), none | erlang:string(), layout()}]}].
used_protos(G, File) -> lists:append([module_protos(M, filename:dirname(File), place(G)) || M <- case value(G) of L when is_list(L) -> L; M -> [M] end]).

-spec module_protos(atom() | ks_val(), file:filename(), place()) -> [{atom(), [{atom(), none | erlang:string(), layout()}]}].
module_protos(M, Dir, At) ->
    is_atom(M) orelse fail(At, "-use_proto takes names of modules: ~tp", [M]),
    Found = case only_ks(files_of(M, Dir)) of
        [File | _] ->
            {ok, B} = file:read_file(File),
            Forms = case scan(grammar(unicode:characters_to_list(B))) of {ok, Tokens} -> [tree(F) || F <- forms(Tokens, [])]; _ -> [] end,
            Own = Forms.flatmap(fun own_types/1),
            [declared(G, Own) || F <- Forms, {proto, _, G, _} <- [attribute(F)]];
        _ ->
            case code:ensure_loaded(M) of
                {module, _} -> [P || {kylix_proto, Ps} <- M:module_info(attributes), P <- is_list(Ps) ? Ps : [Ps]];
                _ -> fail(At, "there is no ~ts.ks in ~ts, and no module with this name", [M, Dir])
            end
    end,
    Found !== [] orelse fail(At, "~ts has no -proto", [M]),
    Found.

%% A variable that is a whole proto, and its value. Used: in the pattern itself or in the guard, where the value goes in its place.
-type whole() :: {atom(), [element()], place(), Used :: boolean()}.

%% Each part between commas, with the commas that were there.
-spec with_commas([element()], fun(([element()]) -> [element()])) -> [element()].
with_commas(Es, F) ->
    case lists:splitwith(E -> element(1, E) !== ',', Es) of
        {L, [Comma | T]} -> F(L) ++ [Comma | with_commas(T, F)];
        {L, []} -> F(L)
    end.

%% Clauses and bodies. A whole proto in a pattern is made at the beginning of the body: P = {packet, P@@1, P@@2}.
%% In a guard its value is written there.
-spec section([element()], head | body, protos()) -> [element()].
section([], _, _) -> [];
section(Es, head, Known) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | T]} ->
            {Head1, Wholes} = head(Head, Known),
            [Arrow1 | Body] = [Arrow | section(T, body, Known)],
            Head1 ++ [Arrow1 | makes(Wholes, place(Arrow))] ++ Body;
        {_, []} -> expression(Es, Known)
    end;
section(Es, body, Known) ->
    {Body, Rest} = statements(Es, []),
    statement_list(Body, Known) ++ case Rest of
        [] -> [];
        [{dot, _} = Dot | T] -> [Dot | T];
        [E | T] ->
            IsBody = element(1, E) === 'after' andalso not lists:keymember('->', 1, T),
            [E | section(T, IsBody ? body : head, Known)]
    end.

-spec statements([element()], Acc :: [element()]) -> {[element()], [element()]}.
statements([{K, _} | _] = Es, Acc) when K in [';', dot, 'of', 'after', 'else'] -> {Acc.reverse(), Es};
statements([{atom, _, 'else'} | _] = Es, Acc) -> {Acc.reverse(), Es};
statements([{'catch', _} = E | T] = Es, Acc) ->
    case skip(Acc) of [Last | _] -> ends(Last) ? {Acc.reverse(), Es} : statements(T, [E | Acc]); [] -> statements(T, [E | Acc]) end;
statements([E | T], Acc) -> statements(T, [E | Acc]);
statements([], Acc) -> {Acc.reverse(), []}.

-spec statement_list([element()], protos()) -> [element()].
statement_list(Es, Known) ->
    case lists:splitwith(E -> element(1, E) !== ',', Es) of
        {L, [Comma | T]} ->
            {L1, Wholes} = statement(L, Known),
            L1 ++ [Comma] ++ makes(Wholes, place(Comma)) ++ statement_list(T, Known);
        {L, []} ->
            {L1, Wholes} = statement(L, Known),
            Wholes === [] orelse unplaced(Wholes),
            L1
    end.

-spec unplaced([whole()]) -> no_return().
unplaced([{V, _, At, _} | _]) -> fail(At, "~ts is made after this match: it has to be a step of a body, with something after it, or the head of a clause", [V]).

%% Pattern = Expression
-spec statement([element()], protos()) -> {[element()], [whole()]}.
statement(Es, Known) ->
    case lists:splitwith(E -> element(1, E) not in ['=', '?='], Es) of
        {Pattern, [Sign | T]} ->
            {P1, W1} = pattern(Pattern, Known),
            {T1, W2} = statement(T, Known),
            {P1 ++ [Sign | T1], W1 ++ W2};
        {_, []} -> {expression(Es, Known), []}
    end.

-spec makes([whole()], place()) -> [element()].
makes(Wholes, At) -> lists:append([[space(), token({var, V}, At), space(), token('=', At), space() | Value] ++ [token(',', At)] ++ (Used ? tokens([space, {var, '_'}, space, '=', space, {var, V}, ','], At) : []) || {V, Value, _, Used} <- Wholes]).

-spec head([element()], protos()) -> {[element()], [whole()]}.
head(Es, Known) ->
    {Pattern, Guard} = lists:splitwith(E -> element(1, E) !== 'when', Es),
    {P1, Wholes} = pattern(Pattern, Known),
    [others(V, plain(Pattern)) === 1 orelse fail(At, "~ts is there twice: compare it in a guard", [V]) || {V, _, At, _} <- Wholes],
    {P1 ++ in_guard(expression(Guard, Known), Wholes, Known), used(Guard, Wholes)}.

-spec used([element()], [whole()]) -> [whole()].
used(Es, Wholes) -> Vars = [V || {var, _, V} <- plain(Es)], [{V, Value, At, Used orelse V in Vars} || {V, Value, At, Used} <- Wholes].

%% How many times the variable is there by itself, and not as Variable#name.field.
-spec others(atom(), [element()]) -> non_neg_integer().
others(V, [{var, _, V}, {'#', _} | T]) -> others(V, T);
others(V, [{var, _, V} | T]) -> 1 + others(V, T);
others(V, [_ | T]) -> others(V, T);
others(_, []) -> 0.

%% Where the variable is not there yet: P#packet.id is the variable of the field.
-spec in_guard([element()], [whole()], protos()) -> [element()].
in_guard(Es, [], _) -> Es;
in_guard([{var, _, V} = E | T] = Es, Wholes, Known) ->
    case {lists:keyfind(V, 1, Wholes), T} of
        {false, _} -> [E | in_guard(T, Wholes, Known)];
        {{_, [{group, _, Values, _}], At, _}, [{'#', _}, {atom, _, P}, {'.', _}, {atom, _, N} | T1]} when is_map_key(P, Known) ->
            Names = [P | [F || {F, _, _} <- fields(P, Known, At), F !== '_']],
            case [X || {F, X} <- Names.zip(commas(Values, [])), F === N] of
                [Value] when N !== P -> Value ++ in_guard(T1, Wholes, Known);
                _ -> fail(place(hd(Es)), "~ts has no field ~ts", [atom(P), atom(N)])
            end;
        {{_, Value, _, _}, _} -> Value ++ in_guard(T, Wholes, Known)
    end;
in_guard([{group, O, Inside, C} | T], Wholes, Known) -> [{group, O, in_guard(Inside, Wholes, Known), C} | in_guard(T, Wholes, Known)];
in_guard([E | T], Wholes, Known) -> [E | in_guard(T, Wholes, Known)];
in_guard([], _, _) -> [].


-spec expression([element()], protos()) -> [element()].
expression([{atom, _, proto_info} = E, {group, {'(', _}, Args, _} = G | T], Known) ->
    case plain(Args) of
        [{atom, _, What}, {',', _}, {atom, _, P}] when What in [size, bits, fields] -> [info(What, P, Known, place(E)) | expression(T, Known)];
        _ -> [E | expression([G | T], Known)]
    end;
expression([{':', _} = C, {atom, _, N} = F | T], Known) when N !== proto_info -> [C, F | expression(T, Known)];
expression([{group, {O, _} = Open, Inside, Close} | T], Known) ->
    New = if
        O === 'begin'; O === 'case'; O === 'try'; O === 'maybe' -> section(Inside, body, Known);
        O === 'fun'; O === 'receive'; O === 'if' -> section(Inside, head, Known);
        true ->
            case {lists:keymember('||', 1, Inside), query(Inside)} of
                {true, _} -> comprehension_protos(Inside, Known);
                {_, true} -> query_protos(Inside, Known);
                _ when O === '<<' -> {New1, []} = segments(Inside, false, Known), New1;
                _ -> with_commas(Inside, fun(E) -> argument(E, Known) end)
            end
    end,
    %% A word that erl_scan gives as an atom in some versions.
    [{group, Open, element(1, Open) === atom ? section(Inside, body, Known) : New, Close} | expression(T, Known)];
expression([E | T], Known) -> [E | expression(T, Known)];
expression([], _) -> [].

%% X -> Expression, or a value.
-spec argument([element()], protos()) -> [element()].
argument(Es, Known) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | Body]} ->
            {Head1, Wholes} = head(Head, Known),
            Body1 = expression(Body, Known),
            At = place(Arrow),
            Head1 ++ [Arrow | Wholes === [] ? Body1 : [space(), {group, token('begin', At), makes(Wholes, At) ++ Body1 ++ [space()], token('end', At)}]];
        {_, []} ->
            {Es1, Wholes} = statement(Es, Known),
            Wholes === [] orelse unplaced(Wholes),
            Es1
    end.

%% [P || <<P:packet/proto>> <= B]: after the generator, P <- [{packet, ...}].
-spec comprehension_protos([element()], protos()) -> [element()].
comprehension_protos(Inside, Known) ->
    {Made, [Bars | Parts]} = lists:splitwith(E -> element(1, E) !== '||', Inside),
    with_commas(Made, fun(E) -> expression(E, Known) end) ++ [Bars | with_commas(Parts, fun(Part) ->
        {Part1, Wholes} = generators(Part, Known),
        At = place(Bars),
        Part1 ++ lists:append([tokens([',', space, {var, V}, space, '<-', space], At) ++ [{group, token('[', At), Value, token(']', At)}] ++ (Used ? tokens([',', space, {var, V}, space, '=:=', space, {var, V}], At) : []) || {V, Value, _, Used} <- Wholes])
    end)].

-spec generators([element()], protos()) -> {[element()], [whole()]}.
generators(Es, Known) ->
    case lists:splitwith(E -> element(1, E) not in ['<-', '<=', '<:-', '<:='], Es) of
        {Pattern, [Arrow | T]} ->
            {P1, W1} = pattern(Pattern, Known),
            {List, More} = lists:splitwith(E -> element(1, E) !== '&&', T),
            {More1, W2} = case More of [] -> {[], []}; [And | T1] -> {M, W} = generators(T1, Known), {[And | M], W} end,
            {P1 ++ [Arrow | expression(List, Known)] ++ More1, W1 ++ W2};
        {_, []} -> {expression(Es, Known), []}
    end.

%% from Pattern in List
-spec query_protos([element()], protos()) -> [element()].
query_protos(Es, Known) ->
    case lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === from), Es) of
        {Before, [From | T]} ->
            {Pattern, Rest} = lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === in), T),
            {P1, Wholes} = pattern(Pattern, Known),
            Wholes === [] orelse unplaced(Wholes),
            expression(Before, Known) ++ [From | P1] ++ query_protos(Rest, Known);
        {_, []} -> expression(Es, Known)
    end.

-spec pattern([element()], protos()) -> {[element()], [whole()]}.
pattern(Es, Known) ->
    {New, Wholes} = lists:unzip([case E of
        {group, {'<<', _} = Open, Inside, Close} -> {In, W} = segments(Inside, true, Known), {{group, Open, In, Close}, W};
        {group, Open, Inside, Close} -> {In, W} = pattern(Inside, Known), {{group, Open, In, Close}, W};
        _ -> {E, []}
    end || E <- Es]),
    {expression_info(New, Known), lists:append(Wholes)}.

%% proto_info(size, packet) is a number in a pattern too.
-spec expression_info([element()], protos()) -> [element()].
expression_info(Es, Known) -> lists:any(E -> element(1, E) === atom andalso element(3, E) === proto_info, Es) ? expression(Es, Known) : Es.

-spec info(size | bits | fields, atom(), protos(), place()) -> element().
info(What, P, Known, At) ->
    Bits = layout_bits({proto, P}, Known, [], At),
    case What of
        bits -> token({integer, Bits}, At);
        size ->
            Bits rem 8 === 0 orelse fail(At, "~ts has ~w bits, that are not whole bytes: use bits", [atom(P), Bits]),
            token({integer, Bits div 8}, At);
        fields ->
            {Fields, _} = lists:mapfoldl(({N, _, L}, Offset) -> {{N, Offset, layout_bits(L, Known, [], At)}, Offset + layout_bits(L, Known, [], At)}, 0, fields(P, Known, At)),
            Text = [["{", atom(N), ", ", integer_to_list(O), ", ", integer_to_list(B), "}"] || {N, O, B} <- Fields, N !== '_'],
            {group, token('[', At), code_tokens(str(lists:join(", ", Text)), At), token(']', At)}
    end.

%% Of a text, all in one place.
-spec code_tokens(erlang:string(), place()) -> [element()].
code_tokens(Text, At) ->
    {ok, Tokens, _} = erl_scan:string(str(Text), At, [text, return]),
    tree([setelement(2, T, erl_anno:set_text(str(text(T)), erl_anno:new(At))) || T <- Tokens]).

%% The parts of << >>. Many ignored bits together are one part.
-spec segments([element()], IsPattern :: boolean(), protos()) -> {[element()], [whole()]}.
segments(Inside, IsPattern, Known) ->
    Parts = [segment(P, IsPattern, Known) || P <- commas(Inside, [])],
    case Parts.any(P -> element(1, P) === proto) of
        false when IsPattern -> pattern_values(Inside, Known);
        false -> {with_commas(Inside, fun(E) -> expression(E, Known) end), []};
        true ->
            At = place(hd(Inside)),
            All = lists:append([case P of {proto, L, _} -> L; {other, Es} -> [Es] end || P <- Parts]),
            Text = lists:append(lists:join(tokens([',', space], At), one_skip(All, At))),
            Lost = lines([text(E) || E <- Inside]) - lines([text(E) || E <- Text]),
            Wholes = lists:append([W || {proto, _, W} <- Parts]),
            {in_guard(Text, Wholes, Known) ++ [newlines([{raw, lists:duplicate(Lost, $\n)}])], used(Text, Wholes)}
    end.

-spec pattern_values([element()], protos()) -> {[element()], [whole()]}.
pattern_values(Inside, Known) -> {with_commas(Inside, fun(E) -> expression_info(E, Known) end), []}.

-spec one_skip([{skip, pos_integer()} | [element()]], place()) -> [[element()]].
one_skip([{skip, A}, {skip, B} | T], At) -> one_skip([{skip, A + B} | T], At);
one_skip([{skip, N} | T], At) -> [tokens([{var, '_'}, ':', {integer, N}], At) | one_skip(T, At)];
one_skip([Es | T], At) -> [Es | one_skip(T, At)];
one_skip([], _) -> [].

-spec segment([element()], boolean(), protos()) -> {other, [element()]} | {proto, [{skip, pos_integer()} | [element()]], [whole()]}.
segment(Part, IsPattern, Known) ->
    case strip(Part).reverse() of
        [{atom, At0, proto}, {'/', _} | T] ->
            At = erl_scan:location({atom, At0, proto}),
            case strip(T.reverse()) of
                [{'#', _}, {atom, _, P}, {group, {'{', _}, Fields, _}] when IsPattern -> pattern_fields(P, given(Fields, P, Known, At), Known, At);
                [{'#', _}, {atom, _, P}, {group, {'{', _}, Fields, _}] -> {proto, made(P, given(Fields, P, Known, At), none, Known, At), []};
                [{var, _, _} = V, {'#', _}, {atom, _, P}, {group, {'{', _}, Fields, _}] when not IsPattern -> {proto, made(P, given(Fields, P, Known, At), [V], Known, At), []};
                [{var, _, '_'}, {':', _}, {atom, _, P}] when IsPattern -> {proto, [{skip, layout_bits({proto, P}, Known, [], At)}], []};
                [{var, _, V}, {':', _}, {atom, _, P}] when IsPattern ->
                    {Parts, Value} = whole(P, atom_to_list(V), Known, At),
                    {proto, Parts, [{V, Value, At, false}]};
                [{var, _, V} = E, {':', _}, {atom, _, P}] when V !== '_' -> {proto, made(P, #{}, [E], Known, At), []};
                _ -> fail(At, "/proto comes after Variable:name or #name{...}", [])
            end;
        _ -> {other, IsPattern ? expression_info(Part, Known) : expression(Part, Known)}
    end.

%% The fields that are written in #packet{...}
-spec given([element()], atom(), protos(), place()) -> #{atom() => [element()]}.
given(Es, P, Known, At) ->
    Fields = [N || {N, _, _} <- fields(P, Known, At)],
    lists:foldl(fun(E, Acc) ->
        {Left, Right} = lists:splitwith(X -> element(1, X) !== '=', E),
        case {strip(Left), Right} of
            {[{atom, _, N}], [_ | V]} ->
                N in Fields orelse fail(place(hd(strip(Left))), "~ts has no field ~ts", [atom(P), atom(N)]),
                is_map_key(N, Acc) andalso fail(place(hd(strip(Left))), "the field ~ts is there twice", [atom(N)]),
                strip(V) !== [] orelse fail(At, "the field ~ts has no value", [atom(N)]),
                Acc#{N => strip(V)};
            _ -> fail(At, "in /proto, the fields are written as #~ts{field = Value}", [atom(P)])
        end
    end, #{}, skip(Es) === [] ? [] : commas(Es, [])).

-spec pattern_fields(atom(), #{atom() => [element()]}, protos(), place()) -> {proto, [{skip, pos_integer()} | [element()]], [whole()]}.
pattern_fields(P, Given, Known, At) ->
    {Parts, Wholes} = lists:unzip([case {Given, L} of
        {#{N := [{var, _, '_'}]}, _} -> {[{skip, layout_bits(L, Known, [], At)}], []};
        {#{N := [{'#', _}, {atom, _, P1}, {group, {'{', _}, Fields, _}]}, {proto, P1}} -> {proto, Ps, Ws} = pattern_fields(P1, given(Fields, P1, Known, At), Known, At), {Ps, Ws};
        {#{N := [{var, _, V}]}, {proto, P1}} -> {Ps, Value} = whole(P1, atom_to_list(V), Known, At), {Ps, [{V, Value, At, false}]};
        {#{N := _}, {proto, P1}} -> fail(At, "~ts is a variable or #~ts{...}", [atom(N), atom(P1)]);
        {#{N := V}, _} -> literal(V, L, P, N, At), {[sized(expression(V, Known), L, At)], []};
        _ -> {[{skip, layout_bits(L, Known, [], At)}], []}
    end || {N, _, L} <- fields(P, Known, At)]),
    {proto, lists:append(Parts), lists:append(Wholes)}.

%% The parts with a variable for each field, and the record of them.
-spec whole(atom(), erlang:string(), protos(), place()) -> {[{skip, pos_integer()} | [element()]], [element()]}.
whole(P, Prefix, Known, At) ->
    {Parts, Values} = lists:unzip([case L of
        _ when N === '_' -> {[{skip, layout_bits(L, Known, [], At)}], []};
        {proto, P1} -> {Ps, V} = whole(P1, str([Prefix, "@@", integer_to_list(I)]), Known, At), {Ps, [V]};
        _ -> Var = token({var, atom_join([Prefix, "@@", integer_to_list(I)])}, At), {[sized([Var], L, At)], [[Var]]}
    end || {I, {N, _, L}} <- lists:enumerate(fields(P, Known, At))]),
    {lists:append(Parts), [{group, token('{', At), lists:append(lists:join(tokens([',', space], At), [[token({atom, P}, At)] | lists:append(Values)])), token('}', At)}]}.

%% What is written: the values that are given, and then the ones of Base, a record, or the defaults.
-spec made(atom(), #{atom() => [element()]}, Base :: none | [element()], protos(), place()) -> [[element()]].
made(P, Given, Base, Known, At) ->
    lists:append([begin
        Value = case Given of
            #{N := V} -> V;
            _ when N === '_' -> [];
            _ when Base !== none -> Base ++ [token('#', At), token({atom, P}, At), token('.', At), token({atom, N}, At)];
            _ when D !== none -> case code_tokens(D, At) of [{'#', _} | _] = Es -> [E || E <- Es, not is_space(E)]; Es -> Es end;
            _ -> fail(At, "the field ~ts of ~ts has no value, and no default", [atom(N), atom(P)])
        end,
        case {Value, L} of
            {[], _} -> [tokens([{integer, 0}, ':', {integer, layout_bits(L, Known, [], At)}], At)];
            {[{'#', _}, {atom, _, P1}, {group, {'{', _}, Fields, _}], {proto, P1}} -> made(P1, given(Fields, P1, Known, At), none, Known, At);
            {_, {proto, P1}} ->
                case Value.reverse() of
                    [{group, {'{', _}, Fields, _}, {atom, _, P1}, {'#', _} | B] -> made(P1, given(Fields, P1, Known, At), simple(B.reverse(), N, At), Known, At);
                    _ -> made(P1, #{}, simple(Value, N, At), Known, At)
                end;
            _ ->
                literal(Value, L, P, N, At)
                    ? [sized(Value, L, At)]
                    : [sized(checked(expression(Value, Known), L, P, N, At), L, At)]
        end
    end || {N, D, L} <- fields(P, Known, At)]).

%% It is written once for each field, so it is a variable, or a field of one.
-spec simple([element()], atom(), place()) -> [element()].
simple([{var, _, _} = V], _, _) -> [V];
simple([{var, _, _} | T] = Es, N, At) ->
    lists:all(E -> element(1, E) in ['#', '.', atom], T) orelse simple([], N, At),
    [{group, token('(', At), Es, token(')', At)}];
simple([{group, {'(', _}, Inside, _} | T], N, At) -> simple(strip(Inside) ++ T, N, At);
simple(_, N, At) -> fail(At, "~ts is another proto: put its value in a variable, or write its fields", [atom(N)]).

%% A number that is written there is checked now.
-spec literal([element()], layout(), atom(), atom(), place()) -> boolean().
literal(Value, {K, Bits, _}, P, N, At) when K === uint; K === int ->
    Number = case Value of
        [{T, _, V}] when T === integer; T === char -> V;
        [{'-', _}, {integer, _, V}] -> -V;
        [{T, _, _}] when T in [float, atom, string] -> wrong;
        _ -> none
    end,
    {Min, Max} = K === uint ? {0, 1 bsl Bits - 1} : {-(1 bsl (Bits - 1)), 1 bsl (Bits - 1) - 1},
    Number === none orelse is_integer(Number) andalso Number >= Min andalso Number =< Max
        orelse fail(At, "~ts does not fit in ~ts of ~ts, that is ~w..~w", [[text(V) || V <- Value], atom(N), atom(P), Min, Max]),
    Number !== none;
literal(_, _, _, _, _) -> false.

%% The value, or an error: case Value of V when is_integer(V), V >= 0, V =< 255 -> V; V -> error(...) end. It is written in
%% its place, and not in a function: most of what is written to a socket is this. The name of the variable has the place.
-spec checked([element()], layout(), atom(), atom(), place()) -> [element()].
checked(Value, Layout, P, N, At = {Line, Column}) ->
    V = str(["Proto@", integer_to_list(Line), "@", integer_to_list(Column), "@"]) ++ [case C in $a..$z orelse C in $A..$Z orelse C in $0..$9 orelse C === $_ of true -> C; false -> $@ end || C <- str([atom_to_list(P), "@", atom_to_list(N)])],
    Test = case Layout of
        {uint, Bits, _} -> ["is_integer(", V, "), ", V, " >= 0, ", V, " =< ", integer_to_list(1 bsl Bits - 1)];
        {int, Bits, _} -> ["is_integer(", V, "), ", V, " >= -", integer_to_list(1 bsl (Bits - 1)), ", ", V, " =< ", integer_to_list(1 bsl (Bits - 1) - 1)];
        {float, Bits, _} -> Max = Bits === 32 ? "3.4028235677973362e38" : "1.7976931348623157e308", ["is_number(", V, "), ", V, " >= -", Max, ", ", V, " =< ", Max];
        {bits, Bits} -> ["bit_size(", V, ") =:= ", integer_to_list(Bits)]
    end,
    Clauses = code_tokens(str(["of ", V, " when ", Test, " -> ", V, "; ", V, " -> erlang:error({badproto, ", atom(P), ", ", atom(N), ", ", V, "})"]), At),
    [{group, token('case', At), [space() | Value] ++ [space() | Clauses] ++ [space()], token('end', At)}].

-spec sized([element()], layout(), place()) -> [element()].
sized(Value, Layout, At) ->
    Value1 = case Value of [_] -> Value; [{'-', _}, {integer, _, _}] -> Value; _ -> [{group, token('(', At), Value, token(')', At)}] end,
    {Bits, Types} = case Layout of
        {uint, N, E} -> {N, [E]};
        {int, N, E} -> {N, [signed, E]};
        {float, N, E} -> {N, [float, E]};
        {bits, N} -> {N, [bitstring]}
    end,
    Value1 ++ tokens([':', {integer, Bits}], At) ++ case Types -- [big] of
        [] -> [];
        Ts -> [token('/', At) | lists:join(token('-', At), [token({atom, T}, At) || T <- Ts])]
    end.

%% -------------------------------------------------------------------
%% -type port() :: u16() where Value in 1..65535.   X is port()   X is not port()
%%
%% A type becomes a shape: what is written, without variables, and with the
%% module of each name. From it come the Erlang of -type, the test of a guard,
%% '~is T', and '~type T', that says where the value is wrong. The names have
%% the type inside, so each function is made once, and a type that contains
%% itself is a function that calls itself.
%%
%% What is known of the modules stays in the process dictionary while a file
%% is translated: it is only a memory of what was read.
%% -------------------------------------------------------------------

-type shape() :: any | none | {value, atom() | integer()} | {range, integer(), integer()} | {basic, atom()} | {bits, non_neg_integer(), non_neg_integer()}
    | {list | nonempty, shape()} | {tuple, [shape()]} | {map, [{must | may, shape(), shape()}]} | {record, module() | self, atom(), [{atom(), shape()}]}
    | {'fun', arity()} | {union, [shape()]} | {named, module() | self, atom(), [shape()]} | {typevar, atom()} | {unknown, erlang:string()}.
%% An expression of a guard, as erl_parse gives it, or a boolean.
-type expr() :: tuple() | boolean().
%% The types of a module. The text has no macros. Where: the predicate as it is in the .ks, or made already.
-type about_types() :: #{types := #{{atom(), arity()} => {[atom()], Base :: erlang:string() | tuple(), Where :: none | {erlang:string(), [element()] | made, place()}}},
    records := #{atom() => [{atom(), erlang:string() | tuple()}]},
    props := prop_table(),
    specs := #{{atom(), arity()} => {[static_type()], static_type()}}, helper := none | {atom(), [{atom(), arity()}]}, public := [{atom(), arity()}],
    is_ks := boolean(), interface_hash := none | binary()}.
%% Of a type with where: what it adds to its base, whether it never fails in a guard, and what was written.
-type predicate() :: none | {expr(), Total :: boolean(), erlang:string()}.

-define(VALUE, {var, 0, 'Value'}).
-define(OPPOSITE, #{'=:=' => '=/=', '=/=' => '=:=', '==' => '/=', '/=' => '==', '<' => '>=', '>=' => '<', '>' => '=<', '=<' => '>'}).
%% More tests than this are left to a function.
-define(GUARD_SIZE, 300).

-spec memory(ks_val(), fun(() -> T)) -> T when T :: term().
memory(Key, F) ->
    case get({?MODULE, Key}) of
        {value, V} -> V;
        undefined -> V = F(), put({?MODULE, Key}, {value, V}), V
    end.

-spec forget() -> ok.
forget() -> [erase(K) || {{?MODULE, _} = K, _} <- get()], ok.

%% -type name(Vars) :: Base where Predicate.
-spec type_form([element()]) -> none | {Head :: [element()], Name :: atom(), Vars :: [atom()], Base :: [element()], none | {place(), [element()]}, Dot :: element()}.
type_form(Form) ->
    case skip(Form) of
        [{'-', _}, {atom, _, K}, _ | H] when K in [type, opaque, nominal] ->
            case {skip(H), lists:splitwith(E -> element(1, E) !== '::', Form)} of
                {[{atom, _, N}, {group, {'(', _}, Args, _} | _], {Head, [Sign | T1]}} ->
                    {Base, Where} = where(lists:droplast(T1), []),
                    {Head ++ [Sign], N, [V || {var, _, V} <- Args], Base, Where, lists:last(T1)};
                _ -> none
            end;
        _ -> none
    end.

-spec where([element()], Acc :: [element()]) -> {[element()], none | {place(), [element()]}}.
where([{atom, _, where} = E | T], Acc) ->
    case skip(Acc) of
        [Last | _] -> ends(Last) ? {Acc.reverse(), {place(E), T}} : where(T, [E | Acc]);
        [] -> where(T, [E | Acc])
    end;
where([E | T], Acc) -> where(T, [E | Acc]);
where([], Acc) -> {Acc.reverse(), none}.

%% What the source of a module says about its types.
-spec types_of([[element()]], file:filename(), boolean(), module() | self) -> about_types().
types_of(Forms0, Dir, IsKs, M) ->
    {FormsClean, Props0} = case M of
        self -> {Forms0, memory(own_props, fun() -> #{} end)};
        _ ->
            {Stripped, _, Extracted} = extract_properties(Forms0),
            {fun_types(Stripped), Extracted}
    end,
    Forms = FormsClean ++ included(FormsClean, Dir),
    Macros = #{N => V || F <- Forms, {define, _, {group, _, Inside, _}, _} <- [attribute(F)], [{K, _, N}, {',', _} | V] <- [skip(Inside)], K === var orelse K === atom},
    Text = fun(Es) -> text_of(expand_macros(Es, Macros, 9)) end,
    Types = [{{N, length(Vars)}, {Vars, string:trim(Text(Base)), case Where of none -> none; {At, P} -> {string:trim(one_line(P)), expand_macros(P, Macros, 9), At} end}} || F <- Forms, {_, N, Vars, Base, Where, _} <- [type_form(F)]],
    Records = [{N, [typed_field(Field, Text) || Field <- commas(Fields, []), Es <- [strip(Field)], Es !== [], element(1, hd(Es)) !== var]}
        || F <- Forms, {K, _, {group, _, Inside, _}, _} <- [attribute(F)], K === record orelse K === proto,
           [{atom, _, N} | T] <- [skip(Inside)], [{',', _} | T1] <- [skip(T)], [{group, {'{', _}, Fields, _} | _] <- [skip(T1)]],
    Base = #{types => maps:from_list(Types.reverse()), records => maps:from_list(Records), props => Props0, specs => #{},
        helper => case own_type(Forms) of {[N | _], Fs} -> {N, Fs}; _ -> none end,
        public => lists:append([names(plain([G])) || F <- Forms, {export_type, _, G, _} <- [attribute(F)]]) ++ told_types(Forms), is_ks => IsKs, interface_hash => none},
    with_partial_types(M, Base, fun() -> Base#{specs := exported_specs(Forms, module_specs(Forms, M))} end).

%% The ones of a -configfile, of a -kv and of a -session are for the other modules, as told/3 writes.
-spec told_types([[element()]]) -> [{atom(), arity()}].
told_types(Forms) ->
    [{N, 0} || F <- Forms, {session, _, {group, _, Inside, _}, _} <- [attribute(F)], [{atom, _, N} | _] <- [strip(Inside)]] ++
    [{N, 0} || F <- Forms, {K, _, {group, _, Inside, _}, _} <- [attribute(F)], K === configfile orelse K === kv, [_ | Args] <- [commas(Inside, [])],
        A <- lists:sublist(Args, K === kv ? 2 : 1), {atom, _, N} <- [hd(strip(A) ++ [none])]].

-spec with_partial_types(module() | self, about_types(), fun(() -> T)) -> T.
with_partial_types(M, Partial, F) ->
    put({?MODULE, {types_partial, M}}, Partial),
    try F() after erase({?MODULE, {types_partial, M}}) end.

-spec exported_specs([[element()]], #{{atom(), arity()} => {[static_type()], static_type()}}) -> #{{atom(), arity()} => {[static_type()], static_type()}}.
exported_specs(Forms, Specs) ->
    case exports(Forms) of
        all -> Specs;
        Exports -> maps:filter(fun(FA, _) -> is_exported(FA, Exports) end, Specs)
    end.

-spec typed_field([element()], fun(([element()]) -> erlang:string())) -> {atom(), erlang:string()}.
typed_field(Field, Text) ->
    {[{atom, _, N} | _], Type} = lists:splitwith(E -> element(1, E) !== '::', strip(Field)),
    {N, case Type of [] -> "any()"; [_ | T] -> Text(T) end}.

-spec expand_macros([element()], #{atom() => [element()]}, Levels :: integer()) -> [element()].
expand_macros([{'?', _}, {_, _, N} | T], Macros, Levels) when is_map_key(N, Macros), Levels > 0 ->
    [{raw, "("} | expand_macros(map_get(N, Macros), Macros, Levels - 1)] ++ [{raw, ")"} | expand_macros(T, Macros, Levels)];
expand_macros([{group, O, Inside, C} | T], Macros, Levels) -> [{group, O, expand_macros(Inside, Macros, Levels), C} | expand_macros(T, Macros, Levels)];
expand_macros([E | T], Macros, Levels) -> [E | expand_macros(T, Macros, Levels)];
expand_macros([], _, _) -> [].

%% The forms of the .hrl: only what they have for types is used.
-spec included([[element()]], file:filename()) -> [[element()]].
included(Forms, Dir) ->
    lists:append([begin
        Library = case {K, filename:split(Name)} of
            {include_lib, [App | Rest]} -> case code:lib_dir(list_to_atom(App)) of L when is_list(L) -> [filename:join([L | Rest])]; _ -> [] end;
            _ -> []
        end,
        case [P1 || P1 <- [filename:join([Dir | P]) || P <- [[Name], ["..", "include", Name], ["include", Name]]] ++ Library, filelib:is_regular(P1)] of
            [Found | _] -> Inner = source(Found), Inner ++ included(Inner, filename:dirname(Found));
            [] -> []
        end
    end || Form <- Forms, {K, _, {group, _, Inside, _}, _} <- [attribute(Form)], K === include orelse K === include_lib, [{string, _, Name}] <- [strip(Inside)]]).

-spec source(file:filename()) -> [[element()]].
source(File) ->
    maybe
        {ok, B} ?= file:read_file(File),
        Text = unicode:characters_to_list(B),
        true ?= is_list(Text),
        {ok, Tokens} ?= scan(grammar(Text)),
        [tree(F) || F <- forms(Tokens, [])]
    else
        _ -> []
    end.

%% The source of a module: beside this file or, in the standard layout, in another folder of the application.
-spec files_of(module() | self, file:filename()) -> [file:filename()].
files_of(M, Dir) ->
    case [F || E <- [".ks", ".erl"], F <- [filename:join(Dir, str([atom_to_list(M), E]))], filelib:is_regular(F)] of
        [] ->
            Name = str([atom_to_list(M), ".ks"]),
            [F || F <- memory({application, Dir}, fun() -> application_sources(filename:join(filename:absname(str(Dir)), ~s"x.ks")) end), filename:basename(F) =:= Name];
        Beside -> Beside
    end.

-spec only_ks([file:filename()]) -> [file:filename()].
only_ks(Files) -> [F || F <- Files, lists:suffix(~s".ks", str(F))].

%% A module of the program: its source, or the .beam that is there.
-spec types_in(module() | self) -> about_types() | none.
types_in(M) ->
    case get({?MODULE, {types_partial, M}}) of
        undefined -> memory({types, M}, fun() ->
            Dir = memory(dir, fun() -> "." end),
            case M !== self andalso files_of(M, Dir) of
                false -> types_of(memory(own, fun() -> [] end), Dir, true, M);
                [File | _] ->
                    IsKs = lists:suffix([$., $k, $s], str(File)),
                    case not IsKs andalso beam_up_to_date(M, File) of
                        true -> try types_of_beam(M) catch error:_ -> types_of(source(File), filename:dirname(File), false, M) end;
                        false -> types_of(source(File), filename:dirname(File), IsKs, M)
                    end;
                [] -> try types_of_beam(M) catch error:_ -> none end
            end
        end);
        Partial -> Partial
    end.

-spec beam_up_to_date(module(), file:filename()) -> boolean().
beam_up_to_date(M, File) ->
    case beam_path(M) of
        none -> false;
        Path ->
            case lists:prefix(code:root_dir(), str(Path)) of
                true -> true;
                false ->
                    case {filelib:last_modified(Path), filelib:last_modified(File)} of
                        {BT, FT} when is_tuple(BT), is_tuple(FT) -> BT >= FT;
                        _ -> false
                    end
            end
    end.

-spec beam_path(module()) -> none | file:filename().
beam_path(M) ->
    case code:which(M) of
        preloaded -> filename:join([code:lib_dir(erts), "ebin", str([atom_to_list(M), ".beam"])]);
        P when is_list(P) -> P;
        _ -> none
    end.

%% The specifications and types that a .beam has, and its attributes.
-spec beam_forms(module()) -> {[tuple()], [{atom(), [ks_val()]}], boolean()}.
beam_forms(M) ->
    Path = beam_path(M),
    KSpc = [$K, $S, $p, $c],
    {ok, {M, [{KSpc, Kept}, {abstract_code, Code}, {attributes, As}]}} = beam_lib:chunks(Path, [KSpc, abstract_code, attributes], [allow_missing_chunks]),
    case {Kept, Code} of
        {B, _} when is_binary(B) -> {binary_to_term(B), As, true};
        {_, {_, Fs}} -> {Fs, As, false};
        _ -> {[], As, false}
    end.

-spec types_of_beam(module()) -> about_types().
types_of_beam(M) ->
    {Forms, As, FromKSpc} = beam_forms(M),
    Types = #{{N, length(Vars)} => {[V || {var, _, V} <- Vars], T, none} || {attribute, _, K, {N, T, Vars}} <- Forms, K === type orelse K === opaque orelse K === nominal},
    Refined = #{{N, length(Vars)} => {Vars, Base, str(P) === [$t, $r, $u, $e] ? none : {Text, made, P}} || {kylix_type, L} <- As, {N, Vars, Base, P, Text} <- L},
    Interface = [Info || {attribute, _, kylix_interface, Info} <- Forms],
    {IsKs, Hash} = case Interface of
        [{Flag, Digest} | _] when is_boolean(Flag), is_binary(Digest) -> {Flag, Digest};
        _ -> {lists:keymember(kylix_type, 1, As) orelse has_ks_file(Forms), none}
    end,
    Records = #{N => [case F of {typed_record_field, F1, T} -> {element(3, element(3, F1)), T}; _ -> {element(3, element(3, F)), "any()"} end || F <- Fields] || {attribute, _, record, {N, Fields}} <- Forms},
    Props = maps:from_list([{Owner, #{K => #{kind => Kind, field_type => FT, has_getter => HG, has_setter => HS, getter_fun => GF, setter_fun => SF, setter_raw_fun => SRF} || {K, {Kind, FT, HG, HS, GF, SF, SRF}} <- maps:to_list(FMap)}} || {kylix_props, L} <- As, {Owner, FMap} <- L]),
    Helper = case [N || {type_helper, [N]} <- As] of [N | _] -> {N, M:module_info(exports)}; [] -> none end,
    Public = lists:append([L || {attribute, _, export_type, L} <- Forms]),
    Base = #{types => maps:merge(Types, Refined), specs => #{}, helper => Helper, public => Public, records => Records, props => Props, is_ks => IsKs, interface_hash => Hash},
    Specs = with_partial_types(M, Base, fun() -> abstract_specs(Forms, M, FromKSpc) end),
    Base#{specs := Specs}.

-spec abstract_specs([tuple()], module(), boolean()) -> #{{atom(), arity()} => {[static_type()], static_type()}}.
abstract_specs(Forms, M, FromKSpc) ->
    Exports = lists:append([L || {attribute, _, export, L} <- Forms]),
    ExportAll = FromKSpc orelse lists:any(fun({attribute, _, compile, Options}) -> lists:member(export_all, case is_list(Options) of true -> Options; false -> [Options] end); (_) -> false end, Forms),
    maps:from_list([Entry || {attribute, _, spec, {FA, Clauses}} <- Forms, Entry <- abstract_spec(FA, Clauses, M),
        ExportAll orelse lists:member(element(1, Entry), Exports)]).

-spec abstract_spec({atom(), atom(), arity()} | {atom(), arity()}, [tuple()], module()) -> [{{atom(), arity()}, {[static_type()], static_type()}}].
abstract_spec({M, F, A}, Clauses, M) -> abstract_spec({F, A}, Clauses, M);
abstract_spec({F, A}, Clauses, M) ->
    Shapes = [clause_shapes(C, M) || C <- Clauses],
    Args = [join_static([shape_static(T) || T <- Column]) || Column <- columns([As || {As, _} <- Shapes])],
    Ret = join_static([shape_static(R) || {_, R} <- Shapes]),
    [{{F, A}, {Args, Ret}}];
abstract_spec(_, _, _) -> [].

-spec has_ks_file([tuple()]) -> boolean().
has_ks_file([{attribute, _, file, {File, _}} | _]) when is_list(File) -> lists:suffix([$., $k, $s], File);
has_ks_file([_ | T]) -> has_ks_file(T);
has_ks_file([]) -> false.

%% The text of a type as a shape. What is not known is one, and so a specification with it is only not checked there.
-spec shape(erlang:string() | tuple(), {module() | self, #{atom() => shape()}}) -> shape().
shape(T, C) when is_tuple(T) -> shaped(T, C);
shape(Text, C) ->
    maybe
        {ok, Tokens, _} ?= erl_scan:string(str(["-type t() :: ", Text, "."])),
        {ok, {attribute, _, type, {_, T, _}}} ?= erl_parse:parse_form(Tokens),
        shaped(T, C)
    else
        _ -> {unknown, str(string:trim(Text))}
    end.

-spec shaped(tuple(), {module() | self, #{atom() => shape()}}) -> shape().
shaped({ann_type, _, [_, T]}, C) -> shaped(T, C);
shaped({paren_type, _, [T]}, C) -> shaped(T, C);
shaped({var, _, V}, {_, Vars}) -> maps:get(V, Vars, any);
shaped({K, _, V}, _) when K in [atom, integer, char] -> {value, V};
shaped({op, _, _, _} = E, _) -> {value, integer_of(E)};
shaped({op, _, _, _, _} = E, _) -> {value, integer_of(E)};
shaped({type, _, union, Ts}, C) -> {union, Ts.flatmap(T -> case shaped(T, C) of {union, L} -> L; S -> [S] end)};
shaped({type, _, tuple, any}, _) -> {basic, tuple};
shaped({type, _, tuple, Ts}, C) -> {tuple, [shaped(T, C) || T <- Ts]};
shaped({type, _, record, [{atom, _, N} | Given]}, {M, _} = C) -> {record, M, N, [{F, shaped(T, C)} || {type, _, field_type, [{atom, _, F}, T]} <- Given]};
shaped({type, _, map, any}, _) -> {basic, map};
shaped({type, _, map, Ps}, C) -> {map, [{K === map_field_exact ? must : may, shaped(A, C), shaped(B, C)} || {type, _, K, [A, B]} <- Ps]};
shaped({type, _, 'fun', [{type, _, product, As}, _]}, _) -> {'fun', length(As)};
shaped({type, _, F, _}, _) when F === 'fun'; F === function -> {basic, function};
shaped({type, _, binary, [B, U]}, _) -> {bits, integer_of(B), integer_of(U)};
shaped({type, _, range, [A, B]}, _) -> {range, integer_of(A), integer_of(B)};
shaped({remote_type, _, [{atom, _, erlang}, {atom, _, N}, As]}, C) ->
    builtin(N, [shaped(A, C) || A <- As]);
shaped({remote_type, _, [{atom, _, M}, {atom, _, N}, As]}, {From, _} = C) ->
    T = {named, M, N, [shaped(A, C) || A <- As]},
    case From !== M andalso types_in(M) of
        #{types := Types, public := Public} when is_map_key({N, length(As)}, Types) ->
            {N, length(As)} in Public ? T : {unknown, str([show(T), ", that is not in -export_type"])};
        _ -> T
    end;
shaped({K, _, N, As}, {M, _} = C) when K === type; K === user_type ->
    Args = [shaped(A, C) || A <- As],
    Key = {N, length(As)},
    case M !== erlang andalso types_in(M) of
        #{types := #{Key := _}} -> {named, M, N, Args};
        #{is_ks := true} when K === type, Key === {string, 0} -> {basic, string};
        _ when K === type -> builtin(N, Args);
        _ when Key === {json, 0} -> {basic, json};
        _ when Key === {charlist, 0} -> {list, {range, 0, 16#10FFFF}};
        _ ->
            case number_layout(N, As, big) of
                {uint, Bits, _} -> {range, 0, 1 bsl Bits - 1};
                {int, Bits, _} -> {range, -(1 bsl (Bits - 1)), 1 bsl (Bits - 1) - 1};
                {float, _, _} -> {basic, float};
                none -> {unknown, str(io_lib:format("~ts/~w", [atom(N), length(As)]))}
            end
    end;
shaped(_, _) -> any.

-spec integer_of(tuple()) -> integer().
integer_of(E) -> {_, _, N} = erl_eval:partial_eval(E), N.

-spec builtin(atom(), [shape()]) -> shape().
builtin(list, [T]) -> {list, T};
builtin(nonempty_list, [T]) -> {nonempty, T};
builtin(N, [_, _]) when N === maybe_improper_list -> {basic, list};
builtin(_, [_, _]) -> {nonempty, any};
builtin(N, []) ->
    case N of
        _ when N in [any, term, dynamic] -> any;
        _ when N in [none, no_return] -> none;
        _ when N in [module, node] -> {basic, atom};
        _ when N in [byte, arity] -> {range, 0, 255};
        char -> {range, 0, 16#10FFFF};
        nil -> {value, []};
        maybe_improper_list -> {basic, list};
        nonempty_list -> {nonempty, any};
        nonempty_maybe_improper_list -> {nonempty, any};
        string -> {list, {range, 0, 16#10FFFF}};
        charlist -> {list, {range, 0, 16#10FFFF}};
        nonempty_string -> {nonempty, {range, 0, 16#10FFFF}};
        iodata -> {union, [{basic, binary}, {basic, iolist}]};
        timeout -> {union, [{value, infinity}, {basic, non_neg_integer}]};
        mfa -> {tuple, [{basic, atom}, {basic, atom}, {range, 0, 255}]};
        _ -> {basic, N}
    end;
builtin(N, _) -> {unknown, atom_to_list(N)}.

%% What a name stands for.
-spec meaning(shape()) -> {shape(), predicate()}.
meaning({named, M, N, Args} = T) ->
    memory({meaning, T}, fun() ->
        Key = {N, length(Args)},
        case types_in(M) of
            #{types := #{Key := {Vars, Base, Where}}} ->
                VarMap = maps:from_list(lists:zip(Vars, Args)),
                S = shape(Base, {M, VarMap}),
                {S, Where === none ? none : predicate(Where, M, S, T, VarMap)};
            _ -> {{unknown, show(T)}, none}
        end
    end).

%% The names inside, with what they stand for.
-spec reach([shape()], #{shape() => ks_val()}) -> #{shape() => {shape(), predicate()}}.
reach([{named, _, _, _} = T | Ts], Seen) when is_map_key(T, Seen) -> reach(Ts, Seen);
reach([{named, _, _, Args} = T | Ts], Seen) ->
    map_size(Seen) < 1000 orelse fail({1, 1}, "the type ~ts never ends: each time it has another one inside", [show(T)]),
    {Base, _} = Meaning = meaning(T),
    reach([Base | Args ++ Ts], Seen#{T => Meaning});
reach([{basic, json} = T | Ts], Seen) -> reach(Ts, Seen#{T => {T, json}});
reach([{basic, string} = T | Ts], Seen) -> reach(Ts, Seen#{T => {T, string}});
reach([{unknown, _} = T | Ts], Seen) -> reach(Ts, Seen#{T => {T, none}});
reach([{record, _, _, _} = T | Ts], Seen) when not is_map_key(T, Seen) ->
    case fields_of(T) of
        none -> reach(Ts, Seen#{T => {{unknown, str(["the record ", show(T)])}, none}});
        Fields -> reach([S || {_, S} <- Fields] ++ Ts, Seen#{T => {T, none}})
    end;
reach([{K, T} | Ts], Seen) when K === list; K === nonempty -> reach([T | Ts], Seen);
reach([{K, L} | Ts], Seen) when K === tuple; K === union -> reach(L ++ Ts, Seen);
reach([{map, Ps} | Ts], Seen) -> reach([S || {_, A, B} <- Ps, S <- [A, B]] ++ Ts, Seen);
reach([_ | Ts], Seen) -> reach(Ts, Seen);
reach([], Seen) -> Seen.

-spec is_refined(shape()) -> boolean().
is_refined(T) -> [P || {_, P} <- maps:values(reach([T], #{})), P !== none] !== [].

-spec fields_of(shape()) -> none | [{atom(), shape()}].
fields_of({record, M, N, Given}) ->
    case types_in(M) of
        #{records := #{N := Fields}} -> [{F, case lists:keyfind(F, 1, Given) of {_, S} -> S; false -> shape(T, {M, #{}}) end} || {F, T} <- Fields];
        _ -> none
    end.

%% As it is written, and in one line.
-spec show(shape()) -> erlang:string().
show(T) -> str(shown(T)).

-spec shown(shape()) -> code().
shown(any) -> "any()";
shown(none) -> "none()";
shown({value, V}) -> io_lib:format("~0tp", [V]);
shown({range, 0, 16#10FFFF}) -> "char()";
shown({range, A, B}) -> io_lib:format("~w..~w", [A, B]);
shown({basic, N}) -> [atom(N), "()"];
shown({bits, B, U}) -> io_lib:format("<<_:~w, _:_*~w>>", [B, U]);
shown({list, T}) -> ["[", shown(T), "]"];
shown({nonempty, T}) -> ["[", shown(T), ", ...]"];
shown({tuple, Ts}) -> ["{", lists:join(", ", [shown(T) || T <- Ts]), "}"];
shown({map, Ps}) -> ["#{", lists:join(", ", [[shown(A), K === must ? " := " : " => ", shown(B)] || {K, A, B} <- Ps]), "}"];
shown({record, M, N, Given}) -> [[[atom(M), ":"] || M !== self], "#", atom(N), "{", lists:join(", ", [[atom(F), " :: ", shown(T)] || {F, T} <- Given]), "}"];
shown({'fun', N}) -> ["fun((", lists:join(", ", lists:duplicate(N, "_")), ") -> any())"];
shown({union, Ts}) -> lists:join(" | ", [shown(T) || T <- Ts]);
shown({named, M, N, Args}) -> [[[atom(M), ":"] || M !== self], atom(N), "(", lists:join(", ", [shown(T) || T <- Args]), ")"];
shown({typevar, N}) -> atom(N);
shown({unknown, Text}) -> Text.

%% -------------------------------------------------------------------
%% The predicate of a type
%%
%% In a guard, what fails makes all of it fail; and not (...) of a guard that
%% failed is no guard that passed. So each part that may fail has before it
%% what it needs: byte_size(V) =:= 6 is is_bitstring(V) andalso ..., and a
%% part that can not be evaluated is false. What has no such test, as the
%% length of a list with another end, is told as not total.
%% -------------------------------------------------------------------

-spec predicate({erlang:string(), [element()] | made, place() | erlang:string()}, module() | self, shape(), shape(), #{atom() => shape()}) -> predicate().
predicate({Text, made, Code}, M, Base, T, VarMap) ->
    {E, Total} = total(owned(expression_of(Code, {1, 1}, VarMap), M, made, T, {1, 1}), true, Base, {1, 1}),
    {E, Total, Text};
predicate({Text, Tokens, At}, M, Base, T, VarMap) ->
    get({?MODULE, {making, T}}) === undefined orelse fail(At, "the predicate of ~ts asks for ~ts itself", [show(T), show(T)]),
    put({?MODULE, {making, T}}, true),
    skip(Tokens) !== [] orelse fail(At, "there is nothing after where", []),
    [1 || {var, _, _} <- plain(Tokens)] !== [] orelse fail(At, "the predicate of ~ts does not look at the value, that is a variable: where Value > 0", [show(T)]),
    {E, Total} = total(owned(written(Tokens, Base, At, VarMap), M, source, T, At), true, Base, At),
    erase({?MODULE, {making, T}}),
    {E, Total, Text}.

%% A function of the predicate is one of the module of the type, and has to be exported for the others. Of a .beam, it was
%% verified when that was made.
-spec owned(T, module() | self, made | source, shape(), place()) -> T when T :: term().
owned(E, self, _, _, _) -> E;
owned({call, L, {atom, _, F}, Args}, M, From, Type, At) ->
    Arity = length(Args),
    Args1 = owned(Args, M, From, Type, At),
    case erl_internal:guard_bif(F, Arity) orelse erl_internal:type_test(F, Arity) of
        true -> {call, L, {atom, L, F}, Args1};
        false ->
            is_exported(M, F, Arity, From) orelse fail(At, "the predicate of ~ts calls ~ts/~w, that ~ts does not export", [show(Type), atom(F), Arity, atom(M)]),
            From === made andalso put({?MODULE, {verified, {M, F, Arity}}}, true),
            {call, L, {remote, L, {atom, L, M}, {atom, L, F}}, Args1}
    end;
owned(E, M, From, Type, At) when is_tuple(E) -> list_to_tuple(owned(tuple_to_list(E), M, From, Type, At));
owned([E | Es], M, From, Type, At) -> [owned(E, M, From, Type, At) | owned(Es, M, From, Type, At)];
owned(E, _, _, _, _) -> E.

-spec is_exported(module(), atom(), arity(), made | source) -> boolean().
is_exported(M, F, Arity, made) ->
    case beam_lib:chunks(beam_path(M), [exports]) of
        {ok, {_, [{exports, L}]}} -> {F, Arity} in L;
        _ -> false
    end;
is_exported(M, F, Arity, source) ->
    case exports(source(hd(files_of(M, memory(dir, fun() -> "." end))))) of
        all -> true;
        L -> {F, Arity} in L
    end.

%% The Erlang of a predicate, with its variable Value (and bound value params from -type name(N)).
-spec written([element()], shape(), place(), #{atom() => shape()}) -> expr().
written(Tokens, Base, At, VarMap) ->
    Env0 = #{'Value' => shape_static(Base)},
    {Code, _} = walk(level(Tokens, true, code), #{used => [], next => 1, params => [], define => false, functions => #{}, helpers => [], specs => #{}, env => Env0, expect => any}),
    expression_of(Code, At, VarMap).

-spec expression_of(code(), place(), #{atom() => shape()}) -> expr().
expression_of(Code, At, VarMap) ->
    maybe
        {ok, Tokens, _} ?= erl_scan:string(unicode:characters_to_list([Code, "."])),
        {ok, [E]} ?= erl_parse:parse_exprs(Tokens),
        [case maps:find(V, VarMap) of
            {ok, {value, _}} -> ok;
            _ -> fail(At, "the predicate of a type has only the variable Value, and not ~ts", [V])
         end || {var, _, V} <- Tokens, V !== 'Value'],
        subst_value_vars(E, VarMap)
    else
        _ -> fail(At, "the predicate of a type is one expression, of those that a guard has: Value in 1..100", [])
    end.

-spec subst_value_vars(T, #{atom() => shape()}) -> T when T :: term().
subst_value_vars({var, L, V} = Node, VarMap) when V !== 'Value' ->
    case maps:find(V, VarMap) of
        {ok, {value, Val}} -> erl_parse:map_anno(fun(_) -> L end, erl_parse:abstract(Val));
        _ -> Node
    end;
subst_value_vars(T, VarMap) when is_tuple(T) ->
    list_to_tuple([subst_value_vars(X, VarMap) || X <- tuple_to_list(T)]);
subst_value_vars(L, VarMap) when is_list(L) ->
    [subst_value_vars(X, VarMap) || X <- L];
subst_value_vars(Other, _) -> Other.

-spec where_uses_vars([atom()], none | {place(), [element()]}) -> boolean().
where_uses_vars([], _) -> false;
where_uses_vars(_, none) -> false;
where_uses_vars(Vars, {_, Tokens}) -> tokens_use_vars(Tokens, Vars).

-spec tokens_use_vars([element()], [atom()]) -> boolean().
tokens_use_vars([], _) -> false;
tokens_use_vars([{var, _, V} | T], Vars) -> lists:member(V, Vars) orelse tokens_use_vars(T, Vars);
tokens_use_vars([{group, _, Inside, _} | T], Vars) -> tokens_use_vars(Inside, Vars) orelse tokens_use_vars(T, Vars);
tokens_use_vars([_ | T], Vars) -> tokens_use_vars(T, Vars).

-spec underscore_type_vars([element()], [atom()]) -> [element()].
underscore_type_vars([], _) -> [];
underscore_type_vars([{group, {'(', _} = O, Inside, C} | T], Vars) ->
    Inside1 = [case E of
        {var, At, V} -> lists:member(V, Vars) ? {var, erl_anno:set_text([$_ | atom_to_list(V)], At), list_to_atom([$_ | atom_to_list(V)])} : E;
        _ -> E
    end || E <- Inside],
    [{group, O, Inside1, C} | T];
underscore_type_vars([E | T], Vars) -> [E | underscore_type_vars(T, Vars)].

-spec also(expr(), expr()) -> expr().
also(true, E) -> E;
also(E, true) -> E;
also(false, _) -> false;
also(_, false) -> false;
also({op, _, 'andalso', A, B}, C) -> {op, 0, 'andalso', A, also(B, C)};
also(A, B) -> {op, 0, 'andalso', A, B}.

-spec either(expr(), expr()) -> expr().
either(false, E) -> E;
either(E, false) -> E;
either(true, _) -> true;
either(_, true) -> true;
either(A, B) -> {op, 0, 'orelse', A, B}.

%% The opposite of an expression that never fails. A guard with not (... andalso ...) takes twice the time.
-spec opposite(expr()) -> expr().
opposite(E) when is_boolean(E) -> not E;
opposite({op, _, 'andalso', A, B}) -> either(opposite(A), opposite(B));
opposite({op, _, 'orelse', A, B}) -> also(opposite(A), opposite(B));
opposite({op, _, 'not', E}) -> E;
opposite({op, L, Op, A, B}) when is_map_key(Op, ?OPPOSITE) -> {op, L, map_get(Op, ?OPPOSITE), A, B};
opposite(E) -> {op, 0, 'not', E}.

-spec bif(atom(), [expr()]) -> expr().
bif(F, Args) -> {call, 0, {atom, 0, F}, Args}.

-spec op(atom(), expr(), expr()) -> expr().
op(Op, A, B) -> {op, 0, Op, A, B}.

-spec int(integer()) -> expr().
int(N) -> N < 0 ? {op, 0, '-', {integer, 0, -N}} : {integer, 0, N}.

%% The expression, or its opposite, that is false where it can not be evaluated.
-spec total(expr(), Wanted :: boolean(), shape(), place()) -> {expr(), Total :: boolean()}.
total({op, _, 'not', E}, Wanted, Base, At) -> total(E, not Wanted, Base, At);
total({op, _, Op, A, B}, Wanted, Base, At) when Op in ['andalso', 'orelse', 'and', 'or'] ->
    {A1, T1} = total(A, Wanted, Base, At),
    {B1, T2} = total(B, Wanted, Base, At),
    Both = (Op === 'andalso' orelse Op === 'and') === Wanted,
    {Both ? also(A1, B1) : either(A1, B1), T1 andalso T2};
total({atom, _, V}, Wanted, _, _) when is_boolean(V) -> {V === Wanted, true};
total({op, L, Op, A, B}, Wanted, Base, At) when Op in ['=:=', '=/=', '==', '/=', '<', '>', '=<', '>='] ->
    {A1, _, Needs1, T1} = part(A, Base, At),
    {B1, _, Needs2, T2} = part(B, Base, At),
    Op1 = case Wanted of
        true -> Op;
        false -> map_get(Op, ?OPPOSITE)
    end,
    {also(Needs1, also(Needs2, {op, L, Op1, A1, B1})), T1 andalso T2};
total(E, Wanted, Base, At) ->
    {E1, Shape, Needs, T} = part(E, Base, At),
    {also(Needs, case {Shape, Wanted} of {{basic, boolean}, true} -> E1; {{basic, boolean}, false} -> {op, 0, 'not', E1}; _ -> op('=:=', E1, {atom, 0, Wanted}) end), T}.

%% {Expression, what it gives, what must be true before it, whether this is enough}
-spec part(expr(), shape(), place()) -> {expr(), shape(), Needs :: expr(), Total :: boolean()}.
part({var, _, 'Value'} = E, Base, _) -> {E, Base, true, true};
part({K, _, V} = E, _, _) when K === integer; K === char; K === atom -> {E, {value, V}, true, true};
part({float, _, _} = E, _, _) -> {E, {basic, float}, true, true};
part({string, L, Str} = E, _, _) ->
    Bin = Str === [] ? {bin, L, []} : {bin, L, [{bin_element, L, E, default, [utf8]}]},
    {Bin, {basic, binary}, true, true};
part({nil, _} = E, _, _) -> {E, {value, []}, true, true};
part({bin, _, _} = E, _, At) ->
    try erl_parse:normalise(E) of _ -> {E, {basic, binary}, true, true} catch _:_ -> fail(At, "a binary in a predicate has only what is constant", []) end;
part({cons, L, H, T}, Base, At) -> {[H1, T1], Needs, Total} = parts([H, T], Base, At), {{cons, L, H1, T1}, {basic, list}, Needs, Total};
part({tuple, L, Es}, Base, At) -> {Es1, Needs, Total} = parts(Es, Base, At), {{tuple, L, Es1}, {basic, tuple}, Needs, Total};
part({record_field, _, E, N, {atom, _, F}}, Base, At) ->
    {E1, Shape, Needs, Total} = part(E, Base, At),
    Record = case real(Shape) of {record, _, N, _} = R -> R; _ -> {record, self, N, []} end,
    Fields = fields_of(Record),
    is_list(Fields) orelse fail(At, "there is no record ~ts here", [atom(N)]),
    case [{I, S} || {I, {F1, S}} <- lists:enumerate(2, Fields), F1 === F] of
        [{I, S}] ->
            {Is, _, _} = real(Shape) === Record ? {true, true, true} : tag(Record, E1),
            {bif(element, [int(I), E1]), S, also(Needs, Is), Total};
        [] -> fail(At, "the record ~ts has no field ~ts", [atom(N), atom(F)])
    end;
part({call, L, {remote, _, {atom, _, erlang}, {atom, _, F}}, Args}, Base, At) -> part({call, L, {atom, L, F}, Args}, Base, At);
part({call, L, {remote, _, {atom, _, M}, {atom, _, F}}, Args}, Base, At) ->
    Arity = length(Args),
    check_pure_predicate_call(M, F, Arity, At),
    {Args1, _Shapes, Needs, _Total} = parts_of(Args, Base, At),
    {{call, L, {remote, L, {atom, L, M}, {atom, L, F}}, Args1}, {basic, boolean}, Needs, false};
part({call, L, {atom, _, F}, Args}, Base, At) ->
    Arity = length(Args),
    case erl_internal:guard_bif(F, Arity) orelse erl_internal:type_test(F, Arity) of
        true ->
            {Args1, Shapes, Needs, Total} = parts_of(Args, Base, At),
            E = bif(F, Args1),
            Given = [kind_of(S) || S <- Shapes],
            {Shape, Needs1, Total1} = asks(F, Args1, Given, Shapes),
            {E, Shape, also(Needs, Needs1), Total andalso Total1};
        false ->
            check_pure_predicate_call(self, F, Arity, At),
            {Args1, _Shapes, Needs, _Total} = parts_of(Args, Base, At),
            {{call, L, {atom, L, F}, Args1}, {basic, boolean}, Needs, false}
    end;
part({op, L, Op, A}, Base, At) ->
    {A1, S, Needs, Total} = part(A, Base, At),
    Is = is_integer_kind(kind_of(S)),
    case Op of
        'bnot' -> {{op, L, Op, A1}, {basic, integer}, also(Needs, Is ? true : bif(is_integer, [A1])), Total};
        'not' -> {{op, L, Op, A1}, {basic, boolean}, also(Needs, kind_of(S) === boolean ? true : bif(is_boolean, [A1])), Total};
        _ -> {{op, L, Op, A1}, Is ? {basic, integer} : {basic, number}, also(Needs, Is ? true : bif(is_number, [A1])), Total}
    end;
part({op, L, Op, A, B}, Base, At) ->
    case Op in ['+', '-', '*', '/', 'div', 'rem', 'band', 'bor', 'bxor', 'bsl', 'bsr'] of
        true ->
            {[A1, B1], [SA, SB], Needs, Total} = parts_of([A, B], Base, At),
            Whole = is_integer_kind(kind_of(SA)) andalso is_integer_kind(kind_of(SB)),
            Ints = lists:foldr(fun also/2, true, [bif(is_integer, [E]) || {E, S} <- [{A1, SA}, {B1, SB}], not is_integer_kind(kind_of(S))]),
            E = {op, L, Op, A1, B1},
            NotZero = case SB of {value, N} when N !== 0 -> true; _ -> op('=/=', B1, int(0)) end,
            case Op of
                _ when Op === 'div'; Op === 'rem' -> {E, {basic, integer}, also(Needs, also(Ints, NotZero)), Total};
                _ when Op === 'band'; Op === 'bor'; Op === 'bxor' -> {E, {basic, integer}, also(Needs, Ints), Total};
                %% A shift of a huge number of bits, and a float that is too large, fail.
                _ when Op === 'bsl'; Op === 'bsr' -> {E, {basic, integer}, also(Needs, Ints), Total andalso case SB of {value, Bits} -> Bits in 0..64; _ -> false end};
                _ when Whole, Op !== '/' -> {E, {basic, integer}, Needs, Total};
                _ -> {E, {basic, number}, Needs, false}
            end;
        false ->
            {E, Total} = total({op, L, Op, A, B}, true, Base, At),
            {E, {basic, boolean}, true, Total}
    end;
part({map, _, _} = E, _, _) -> {E, {basic, map}, true, true};
part(E, _, At) -> fail(At, "~ts is not for a guard, and the predicate of a type has only what a guard has", [code_of(E)]).

%% -------------------------------------------------------------------
%% Conservative purity and termination check for common functions in `where` (#130 §3).
%% Allows:
%%   1. Verified pure stdlib functions (kylix_string, lists:member/prefix/suffix, binary:match, maps:is_key/size, string:is_empty/length, re:run)
%%   2. Local or sibling-module non-recursive pure functions (including -grammar match/2,3 validators)
%% Rejects: I/O, network, process dictionary, message passing, clocks, randomness, recursion, unknown calls.
%% -------------------------------------------------------------------

-spec is_guard_safe(expr()) -> boolean().
is_guard_safe({call, _, {remote, _, {atom, _, erlang}, {atom, _, F}}, Args}) ->
    (erl_internal:guard_bif(F, length(Args)) orelse erl_internal:type_test(F, length(Args)))
        andalso lists:all(fun is_guard_safe/1, Args);
is_guard_safe({call, _, {remote, _, _, _}, _}) -> false;
is_guard_safe({call, _, {atom, _, F}, Args}) ->
    (erl_internal:guard_bif(F, length(Args)) orelse erl_internal:type_test(F, length(Args)))
        andalso lists:all(fun is_guard_safe/1, Args);
is_guard_safe({call, _, _, _}) -> false;
is_guard_safe(T) when is_tuple(T) -> lists:all(fun is_guard_safe/1, tuple_to_list(T));
is_guard_safe(L) when is_list(L) -> lists:all(fun is_guard_safe/1, L);
is_guard_safe(_) -> true.

-spec is_whitelisted_pure_remote(module(), atom(), arity()) -> boolean().
is_whitelisted_pure_remote(kylix_string, F, 1) -> F in [is_empty, is_blank, length, grapheme_length, byte_size, trim, lower, upper];
is_whitelisted_pure_remote(kylix_string, F, 2) -> F in [starts_with, ends_with, contains, matches, equals_ignore_case];
is_whitelisted_pure_remote(string, F, 1) -> F in [is_empty, length, trim, lowercase, uppercase];
is_whitelisted_pure_remote(lists, F, 2) -> F in [member, prefix, suffix];
is_whitelisted_pure_remote(binary, match, 2) -> true;
is_whitelisted_pure_remote(binary, match, 3) -> true;
is_whitelisted_pure_remote(maps, is_key, 2) -> true;
is_whitelisted_pure_remote(maps, size, 1) -> true;
is_whitelisted_pure_remote(re, run, A) -> A === 2 orelse A === 3;
is_whitelisted_pure_remote(unicode, characters_to_binary, 1) -> true;
is_whitelisted_pure_remote(unicode, characters_to_list, 1) -> true;
is_whitelisted_pure_remote(_, _, _) -> false.

-spec is_impure_module(module()) -> boolean().
is_impure_module(M) ->
    M in [io, file, filelib, os, ets, dets, mnesia, gen_tcp, gen_udp, ssl, httpc, rand, crypto, timer, sys, code, init, net_kernel, rpc, global, persistent_term, counters, atomics].

-spec is_impure_erlang_bif(atom()) -> boolean().
is_impure_erlang_bif(F) ->
    F in [put, get, erase, send, spawn, spawn_link, spawn_monitor, spawn_opt, register, unregister, whereis,
          now, system_time, monotonic_time, unique_integer, make_ref, process_flag, exit, throw, halt, open_port, port_command].

-spec check_pure_predicate_call(module() | self, atom(), arity(), place()) -> ok.
check_pure_predicate_call(M, F, Arity, At) when M !== self ->
    case is_whitelisted_pure_remote(M, F, Arity) orelse get({?MODULE, {verified, {M, F, Arity}}}) === true of
        true -> ok;
        false ->
            is_impure_module(M) andalso fail(At, "function ~ts:~ts/~w is not allowed in where predicate: side effects are forbidden", [atom(M), atom(F), Arity]),
            Dir = memory(dir, fun() -> "." end),
            case only_ks(files_of(M, Dir)) of
                [File | _] ->
                    ModForms = source(File),
                    check_user_fun_pure(ModForms, M, F, Arity, At, []);
                [] ->
                    fail(At, "function ~ts:~ts/~w cannot be verified as pure for a where predicate", [atom(M), atom(F), Arity])
            end
    end;
check_pure_predicate_call(self, F, Arity, At) ->
    is_impure_erlang_bif(F) andalso fail(At, "function ~ts/~w is not allowed in where predicate: side effects are forbidden", [atom(F), Arity]),
    %% Allow generated -grammar match/2,3 validators directly
    case (F === match andalso (Arity === 2 orelse Arity === 3)) orelse (F === parse andalso Arity === 1) of
        true ->
            HasGrammar = lists:any(fun(Form) ->
                case attribute(Form) of {grammar, _, _, _} -> true; {grammar_file, _, _, _} -> true; _ -> false end
            end, memory(own, fun() -> [] end)),
            case HasGrammar of
                true -> ok;
                false -> check_user_fun_pure(memory(own, fun() -> [] end), self, F, Arity, At, [])
            end;
        false ->
            check_user_fun_pure(memory(own, fun() -> [] end), self, F, Arity, At, [])
    end.

-spec check_user_fun_pure([[element()]], module() | self, atom(), arity(), place(), [{module() | self, atom(), arity()}]) -> ok.
check_user_fun_pure(ModForms, Mod, F, Arity, At, Seen) ->
    Key = {Mod, F, Arity},
    lists:member(Key, Seen) andalso fail(At, "function ~ts/~w in where predicate is recursive: recursive functions are not allowed in where predicates", [atom(F), Arity]),
    length(Seen) > 8 andalso fail(At, "function ~ts/~w in where predicate exceeds purity call depth limit", [atom(F), Arity]),
    case find_fun_form(ModForms, F, Arity) of
        none ->
            Label = Mod === self ? str([atom(F), "/", integer_to_list(Arity)]) : str([atom(Mod), ":", atom(F), "/", integer_to_list(Arity)]),
            fail(At, "~ts is not for a guard and cannot be verified as a pure predicate function", [Label]);
        Form ->
            scan_pure_tokens(Form, ModForms, Mod, F, Arity, At, [Key | Seen])
    end.

-spec find_fun_form([[element()]], atom(), arity()) -> none | [element()].
find_fun_form([], _, _) -> none;
find_fun_form([Form | Rest], F, Arity) ->
    case skip(Form) of
        [{atom, _, F}, {group, {'(', _}, Args, _} | _] ->
            case count(Args) === Arity of
                true -> Form;
                false -> find_fun_form(Rest, F, Arity)
            end;
        _ -> find_fun_form(Rest, F, Arity)
    end.

-spec scan_pure_tokens([element()], [[element()]], module() | self, atom(), arity(), place(), [{module() | self, atom(), arity()}]) -> ok.
scan_pure_tokens([], _, _, _, _, _, _) -> ok;
scan_pure_tokens([{'receive', _} | _], _, _, F, Arity, At, _) ->
    fail(At, "function ~ts/~w in where predicate cannot use receive (side effects forbidden)", [atom(F), Arity]);
scan_pure_tokens([{'!', _} | _], _, _, F, Arity, At, _) ->
    fail(At, "function ~ts/~w in where predicate cannot send messages with ! (side effects forbidden)", [atom(F), Arity]);
scan_pure_tokens([{atom, _, M}, {':', _}, {atom, _, Callee}, {group, {'(', _}, Args, _} | T], ModForms, Mod, F, Arity, At, Seen) ->
    CA = count(Args),
    case M === erlang andalso (erl_internal:guard_bif(Callee, CA) orelse erl_internal:type_test(Callee, CA)) of
        true -> ok;
        false ->
            case is_whitelisted_pure_remote(M, Callee, CA) of
                true -> ok;
                false ->
                    is_impure_module(M) andalso fail(At, "function ~ts/~w in where predicate calls impure ~ts:~ts/~w", [atom(F), Arity, atom(M), atom(Callee), CA]),
                    fail(At, "function ~ts/~w in where predicate calls unverified ~ts:~ts/~w", [atom(F), Arity, atom(M), atom(Callee), CA])
            end
    end,
    scan_pure_tokens(Args, ModForms, Mod, F, Arity, At, Seen),
    scan_pure_tokens(T, ModForms, Mod, F, Arity, At, Seen);
scan_pure_tokens([{'.', _}, {atom, _, Method}, {group, {'(', _}, Args, _} | T], ModForms, Mod, F, Arity, At, Seen) ->
    MA = count(Args) + 1,
    case is_whitelisted_pure_remote(kylix_string, Method, MA) of
        true -> ok;
        false -> fail(At, "function ~ts/~w in where predicate calls unverified method .~ts/~w", [atom(F), Arity, atom(Method), count(Args)])
    end,
    scan_pure_tokens(Args, ModForms, Mod, F, Arity, At, Seen),
    scan_pure_tokens(T, ModForms, Mod, F, Arity, At, Seen);
scan_pure_tokens([{atom, _, Callee}, {group, {'(', _}, Args, _} | T], ModForms, Mod, F, Arity, At, Seen) ->
    CA = count(Args),
    %% Skip the function head itself (Callee === F andalso CA === Arity when before '->')
    IsHead = Callee === F andalso CA === Arity andalso case skip(T) of [{'->', _} | _] -> true; [{'when', _} | _] -> true; _ -> false end,
    case IsHead of
        true -> ok;
        false ->
            case erl_internal:guard_bif(Callee, CA) orelse erl_internal:type_test(Callee, CA) of
                true -> ok;
                false ->
                    is_impure_erlang_bif(Callee) andalso fail(At, "function ~ts/~w in where predicate calls impure ~ts/~w", [atom(F), Arity, atom(Callee), CA]),
                    case (Callee === match andalso (CA === 2 orelse CA === 3)) orelse (Callee === parse andalso CA === 1) of
                        true -> ok;
                        false -> check_user_fun_pure(ModForms, Mod, Callee, CA, At, Seen)
                    end
            end
    end,
    scan_pure_tokens(Args, ModForms, Mod, F, Arity, At, Seen),
    scan_pure_tokens(T, ModForms, Mod, F, Arity, At, Seen);
scan_pure_tokens([{group, _, Inside, _} | T], ModForms, Mod, F, Arity, At, Seen) ->
    scan_pure_tokens(Inside, ModForms, Mod, F, Arity, At, Seen),
    scan_pure_tokens(T, ModForms, Mod, F, Arity, At, Seen);
scan_pure_tokens([_ | T], ModForms, Mod, F, Arity, At, Seen) ->
    scan_pure_tokens(T, ModForms, Mod, F, Arity, At, Seen).

-spec parts([expr()], shape(), place()) -> {[expr()], Needs :: expr(), Total :: boolean()}.
parts(Es, Base, At) -> {Es1, _, Needs, Total} = parts_of(Es, Base, At), {Es1, Needs, Total}.

-spec parts_of([expr()], shape(), place()) -> {[expr()], [shape()], Needs :: expr(), Total :: boolean()}.
parts_of(Es, Base, At) ->
    Parts = [part(E, Base, At) || E <- Es],
    {[E || {E, _, _, _} <- Parts], [S || {_, S, _, _} <- Parts], lists:foldr(fun also/2, true, [N || {_, _, N, _} <- Parts]), Parts.all(({_, _, _, T}) -> T)}.

%% What a function of a guard gives, and what it asks of its arguments.
-spec asks(atom(), [expr()], Kinds :: [atom()], [shape()]) -> {shape(), Needs :: expr(), Total :: boolean()}.
asks(F, [A], [K], _) when F === byte_size; F === bit_size -> {{basic, integer}, K in [binary, bitstring] ? true : bif(is_bitstring, [A]), true};
asks(tuple_size, [A], [K], _) -> {{basic, integer}, K === tuple ? true : bif(is_tuple, [A]), true};
asks(map_size, [A], [K], _) -> {{basic, integer}, K === map ? true : bif(is_map, [A]), true};
asks(length, [A], [K], _) -> {{basic, integer}, K === list ? true : bif(is_list, [A]), false};
asks(F, [A], [K], _) when F === hd; F === tl -> {any, also(K === list ? true : bif(is_list, [A]), op('=/=', A, {nil, 0})), true};
asks(abs, [A], [K], _) -> {is_integer_kind(K) ? {basic, integer} : {basic, number}, is_integer_kind(K) orelse K === number ? true : bif(is_number, [A]), true};
asks(F, [A], [K], _) when F in [trunc, round, ceil, floor] -> {{basic, integer}, is_integer_kind(K) orelse K === number ? true : bif(is_number, [A]), true};
asks(is_map_key, [_, M], [_, K], _) -> {{basic, boolean}, K === map ? true : bif(is_map, [M]), true};
asks(map_get, [Key, M], [_, K], [S1, S2]) ->
    case {S1, real(S2)} of
        {{value, _}, {map, Ps}} when element(1, hd(Ps)) === must; element(1, hd(Ps)) === may ->
            case lists:keyfind(S1, 2, Ps) of
                {must, _, S} -> {S, true, true};
                {may, _, S} -> {S, bif(is_map_key, [Key, M]), true};
                false -> {any, bif(is_map_key, [Key, M]), true}
            end;
        _ -> {any, also(K === map ? true : bif(is_map, [M]), bif(is_map_key, [Key, M])), true}
    end;
asks(element, [I, T], [KI, KT], [S1, S2]) ->
    case {S1, real(S2)} of
        {{value, N}, {tuple, Ts}} when is_integer(N), N >= 1, N =< length(Ts) -> {lists:nth(N, Ts), true, true};
        _ ->
            Ints = is_integer_kind(KI) ? true : bif(is_integer, [I]),
            {any, also(KT === tuple ? true : bif(is_tuple, [T]), also(Ints, also(op('>=', I, int(1)), op('=<', I, bif(tuple_size, [T]))))), true}
    end;
asks(F, [_], _, _) when F in [is_atom, is_binary, is_bitstring, is_boolean, is_float, is_integer, is_list, is_map, is_number, is_pid, is_port, is_reference, is_tuple, is_function] -> {{basic, boolean}, true, true};
asks(is_function, [_, _], _, [_, {value, N}]) when is_integer(N), N >= 0 -> {{basic, boolean}, true, true};
asks(F, [_, _], _, _) when F === min; F === max -> {any, true, true};
asks(F, [], _, _) when F === self; F === node -> {any, true, true};
asks(F, _, _, _) -> {lists:prefix([$i, $s, $_], atom_to_list(F)) ? {basic, boolean} : any, true, false}.

%% A name, as what it stands for.
-spec real(shape()) -> shape().
real({named, _, _, _} = T) -> real(T, 100);
real(T) -> T.

-spec real(shape(), Left :: non_neg_integer()) -> shape().
real({named, _, _, _} = T, N) when N > 0 -> {S, _} = meaning(T), real(S, N - 1);
real(T, _) -> T.

%% The one of the tests of Erlang that is true for all of the type.
-spec kind_of(shape()) -> atom().
kind_of(T) -> kind_of(T, 20).

-spec kind_of(shape(), Left :: non_neg_integer()) -> atom().
kind_of(_, 0) -> any;
kind_of(T, N) ->
    case real(T) of
        {value, V} when is_boolean(V) -> boolean;
        {value, V} when is_integer(V) -> integer;
        {value, []} -> list;
        {value, _} -> atom;
        {range, _, _} -> integer;
        {basic, B} when B in [integer, pos_integer, non_neg_integer, neg_integer] -> integer;
        {basic, B} when B === nonempty_binary; B === json; B === string -> binary;
        {basic, nonempty_bitstring} -> bitstring;
        {basic, B} when B in [atom, float, number, binary, bitstring, boolean, pid, port, reference, map, tuple, list, function] -> B;
        {basic, iolist} -> list;
        {bits, B, U} -> B rem 8 === 0 andalso U rem 8 === 0 ? binary : bitstring;
        {K, _} when K === list; K === nonempty -> list;
        {tuple, _} -> tuple;
        {record, _, _, _} -> tuple;
        {map, _} -> map;
        {'fun', _} -> function;
        {union, Ts} ->
            case lists:usort([kind_of(S, N - 1) || S <- Ts]) of
                [K] -> K;
                [atom, boolean] -> atom;
                [binary, bitstring] -> bitstring;
                Ks -> Ks -- [integer, float, number] === [] ? number : any
            end;
        _ -> any
    end.

-spec is_integer_kind(atom()) -> boolean().
is_integer_kind(K) -> K === integer.

%% -------------------------------------------------------------------
%% The tests of a type
%% -------------------------------------------------------------------

%% For a guard: {Expression, whether it is the whole type, whether it never fails}. When it is not the whole type, it is
%% true for all its values, and for others too. Total: what may fail is left out.
-spec test(shape(), X :: expr(), Mode :: total | any) -> {expr(), Exact :: boolean(), Total :: boolean()}.
test(T, X, Mode) -> test(T, X, Mode, []).

-spec test(shape(), expr(), total | any, Seen :: [shape()]) -> {expr(), boolean(), boolean()}.
test(T, X, Mode, Seen) ->
    {E, Exact, Total} = tested(T, X, Mode, Seen),
    size_of(E) > ?GUARD_SIZE ? {tag(T, X), false, true} : {E, Exact, Total}.

-spec tested(shape(), expr(), total | any, [shape()]) -> {expr(), boolean(), boolean()}.
tested(any, _, _, _) -> {true, true, true};
tested({typevar, _}, _, _, _) -> {true, true, true};
tested(none, _, _, _) -> {false, true, true};
tested({unknown, _}, _, _, _) -> {true, false, true};
tested({value, V}, X, _, _) -> {op('=:=', X, erl_parse:abstract(V, 0)), true, true};
tested({range, A, B}, X, _, _) -> {also(bif(is_integer, [X]), also(op('>=', X, int(A)), op('=<', X, int(B)))), true, true};
tested({basic, N}, X, _, _) ->
    case N of
        pos_integer -> {also(bif(is_integer, [X]), op('>=', X, int(1))), true, true};
        non_neg_integer -> {also(bif(is_integer, [X]), op('>=', X, int(0))), true, true};
        neg_integer -> {also(bif(is_integer, [X]), op('<', X, int(0))), true, true};
        nonempty_binary -> {also(bif(is_binary, [X]), op('=/=', X, {bin, 0, []})), true, true};
        nonempty_bitstring -> {also(bif(is_bitstring, [X]), op('=/=', X, {bin, 0, []})), true, true};
        identifier -> {either(bif(is_pid, [X]), either(bif(is_port, [X]), bif(is_reference, [X]))), true, true};
        iolist -> {bif(is_list, [X]), false, true};
        json -> {bif(is_binary, [X]), false, true};
        string -> {bif(is_binary, [X]), false, true};
        _ when N in [atom, integer, float, number, binary, bitstring, boolean, pid, port, reference, map, tuple, list, function] -> {bif(atom_join(["is_", atom_to_list(N)]), [X]), true, true};
        _ -> {true, false, true}
    end;
tested({bits, 0, 8}, X, _, _) -> {bif(is_binary, [X]), true, true};
tested({bits, B, 0}, X, _, _) -> {also(bif(is_bitstring, [X]), op('=:=', bif(bit_size, [X]), int(B))), true, true};
tested({bits, B, U}, X, _, _) ->
    Size = bif(bit_size, [X]),
    {also(bif(is_bitstring, [X]), also(op('>=', Size, int(B)), U === 1 ? true : op('=:=', op('rem', op('-', Size, int(B)), int(U)), int(0)))), true, true};
tested({'fun', N}, X, _, _) -> {bif(is_function, [X, int(N)]), true, true};
tested({list, T}, X, _, _) -> {bif(is_list, [X]), T === any, true};
tested({nonempty, T}, X, _, _) -> {also(bif(is_list, [X]), op('=/=', X, {nil, 0})), T === any, true};
tested({tuple, Ts} = T, X, Mode, Seen) -> tested_parts(tag(T, X), [{S, bif(element, [int(I), X])} || {I, S} <- lists:enumerate(Ts)], Mode, Seen);
tested({record, _, _, _} = T, X, Mode, Seen) ->
    case fields_of(T) of
        none -> {bif(is_tuple, [X]), false, true};
        Fields -> tested_parts(tag(T, X), [{S, bif(element, [int(I), X])} || {I, {_, S}} <- lists:enumerate(2, Fields)], Mode, Seen)
    end;
tested({map, Ps}, X, Mode, Seen) ->
    {Must, May, Others} = keys_of(Ps),
    Has = lists:foldr(fun also/2, true, [bif(is_map_key, [K, X]) || {K, _} <- Must]),
    {E, Exact, Total} = tested_parts(also(bif(is_map, [X]), Has), [{S, bif(map_get, [K, X])} || {K, S} <- Must], Mode, Seen),
    {E1, Exact1, Total1} = lists:foldl(fun({K, S}, {E0, Exact0, Total0}) ->
        {V, Exact2, Total2} = test(S, bif(map_get, [K, X]), Mode, Seen),
        {also(E0, V === true ? true : either({op, 0, 'not', bif(is_map_key, [K, X])}, V)), Exact0 andalso Exact2, Total0 andalso Total2}
    end, {E, Exact, Total}, May),
    Size = fun(N) -> op('=:=', bif(map_size, [X]), int(N)) end,
    N = length(Must),
    case {Others, May} of
        {[{_, any, any}], _} -> {E1, Exact1, Total1};
        {[], []} -> {also(E1, Size(N)), Exact1, Total1};
        %% How many of the keys that may be there are there (exact in guards up to 5 optional keys).
        {[], _} when length(May) =< 5 ->
            Sets = lists:foldl(fun({K, _}, L) -> [Ks1 || Ks <- L, Ks1 <- [Ks, [K | Ks]]] end, [[]], May),
            {also(E1, lists:foldr(fun either/2, false, [lists:foldr(fun also/2, Size(N + length(Ks)), [bif(is_map_key, [K, X]) || K <- Ks]) || Ks <- Sets])), Exact1, Total1};
        _ -> {E1, false, Total1}
    end;
tested({union, Ts}, X, Mode, Seen) ->
    Tests = [test(T, X, Mode, Seen) || T <- Ts],
    {lists:foldr(fun either/2, false, [E || {E, _, _} <- Tests]), Tests.all(({_, Exact, _}) -> Exact), Tests.all(({_, _, Total}) -> Total)};
tested({named, _, _, _} = T, X, Mode, Seen) ->
    case T in Seen of
        true -> {true, false, true};
        false ->
            {Base, P} = meaning(T),
            {E, Exact, Total} = test(Base, X, Mode, [T | Seen]),
            case P of
                none -> {E, Exact, Total};
                {Q, _, _} ->
                    case is_guard_safe(Q) of
                        false -> {E, false, false};
                        true ->
                            case P of
                                {_, true, _} when Exact -> {short(T, Base, P, X), true, Total};
                                {_, false, _} when Mode === total -> {E, false, Total};
                                {_, PTotal, _} -> {also(E, value_in(Q, X)), Exact, Total andalso PTotal}
                            end
                    end
            end
    end.

%% A type of integers with its limits only once, and one of some values without the test of its base.
-spec short(shape(), shape(), predicate(), expr()) -> expr().
short(T, Base, {P, _, _}, X) ->
    {E, _, _} = test(Base, ?VALUE, any),
    Short = case {values(P), interval(T, 20)} of
        {[_ | _] = Vs, _} -> Vs.all(V -> is_true(E, V)) ? P : also(E, P);
        {none, {A, B}} ->
            Rest = [C || C <- conjunction(also(E, P)), C !== bif(is_integer, [?VALUE]), limits(C) === []],
            lists:foldr(fun also/2, true, [bif(is_integer, [?VALUE])] ++ [op('>=', ?VALUE, int(A)) || is_integer(A)] ++ [op('=<', ?VALUE, int(B)) || is_integer(B)] ++ Rest);
        _ -> also(E, P)
    end,
    value_in(Short, X).

-spec tested_parts(expr(), [{shape(), expr()}], total | any, [shape()]) -> {expr(), boolean(), boolean()}.
tested_parts(Tag, Parts, Mode, Seen) ->
    lists:foldl(fun({S, X}, {E, Exact, Total}) ->
        {E1, Exact1, Total1} = test(S, X, Mode, Seen),
        {also(E, E1), Exact andalso Exact1, Total andalso Total1}
    end, {Tag, true, true}, Parts).

%% What is seen without looking at the parts.
-spec tag(shape(), expr()) -> expr().
tag({tuple, Ts}, X) -> also(bif(is_tuple, [X]), op('=:=', bif(tuple_size, [X]), int(length(Ts))));
tag({record, _, N, _} = T, X) ->
    case fields_of(T) of
        none -> bif(is_tuple, [X]);
        Fields -> also(tag({tuple, [T | Fields]}, X), op('=:=', bif(element, [int(1), X]), {atom, 0, N}))
    end;
tag(T, X) -> case kind_of(T) of any -> true; K -> bif(atom_join(["is_", atom_to_list(K)]), [X]) end.

%% {Key, Type} of the keys that are only one value, and the others.
-spec keys_of([{must | may, shape(), shape()}]) -> {[{expr(), shape()}], [{expr(), shape()}], [{must | may, shape(), shape()}]}.
keys_of(Ps) ->
    {[{erl_parse:abstract(K, 0), S} || {must, {value, K}, S} <- Ps], [{erl_parse:abstract(K, 0), S} || {may, {value, K}, S} <- Ps], [P || {_, K, _} = P <- Ps, element(1, tupled(K)) !== value]}.

-spec tupled(shape()) -> tuple().
tupled(T) -> is_tuple(T) ? T : {T}.

%% The expression with X in the place of Value.
-spec value_in(T, X :: expr()) -> T when T :: term().
value_in({var, _, 'Value'}, X) -> X;
value_in(E, X) when is_tuple(E) -> list_to_tuple([value_in(P, X) || P <- tuple_to_list(E)]);
value_in([H | T], X) -> [value_in(H, X) | value_in(T, X)];
value_in(E, _) -> E.

-spec size_of(ks_val()) -> non_neg_integer().
size_of({op, _, _, A, B}) -> 1 + size_of(A) + size_of(B);
size_of({op, _, _, A}) -> size_of(A);
size_of({call, _, _, _}) -> 1;
size_of(_) -> 0.

-spec code_of(expr()) -> erlang:string().
code_of(E) when is_boolean(E) -> atom_to_list(E);
code_of(E) -> str(re:replace(erl_pp:expr(E), "\n *", " ", [global, unicode, {return, list}])).

%% -------------------------------------------------------------------
%% '~is T'(V) is a boolean, and '~type T'(V) is true or {Path, #{type, value}}
%% -------------------------------------------------------------------

-spec function_name(is | type | as | to, shape()) -> erlang:string().
function_name(K, T) ->
    Name = str(["~", atom_to_list(K), " ", show(T)]),
    str(atom(list_to_atom(length(Name) =< 200 ? Name : str([Name.take(180), "... ", integer_to_list(erlang:phash2(T))])))).

%% All that Used asks for, and what those ask for.
-spec type_functions([helper_key()], Made :: #{helper_key() => true}) -> {code(), Helpers :: [helper_key()]}.
type_functions([{K, T} | Used], Made) when K === is orelse K === type orelse K === as orelse K === to ->
    Name = function_name(K, T),
    case is_map_key(Name, Made) of
        true -> type_functions(Used, Made);
        false ->
            {Code, More} = type_function(K, Name, T),
            {Codes, Others} = type_functions(More ++ Used, Made#{Name => true}),
            {[Code | Codes], Others}
    end;
type_functions([{prop_setter, Owner, Key} = F | Used], Made) when not is_map_key(F, Made) ->
    {Code, More} = prop_setter_function(Owner, Key),
    {Codes, Others} = type_functions(More ++ Used, Made#{F => true}),
    {[Code | Codes], Others};
type_functions([{method_template, _} | Used], Made) ->
    type_functions(Used, Made);
type_functions([F | Used], Made) ->
    {Codes, Others} = type_functions(Used, Made),
    {Codes, is_type_function(F) ? Others : [F | Others]};
type_functions([], _) -> {[], []}.

-spec type_function(is | type | as | to, Name :: erlang:string(), shape()) -> {code(), Needs :: [helper_key()]}.
type_function(is, F, T) ->
    case test(T, {var, 0, 'V'}, any) of
        {E, true, _} when is_boolean(E) -> {[F, "(_) -> ", code_of(E), ".\n"], []};
        {E, true, _} -> {[F, "(V) when ", code_of(E), " -> true;\n", F, "(_) -> false.\n"], []};
        _ -> {[F, "(V) -> ", function_name(type, T), "(V) =:= true.\n"], [{type, T}]}
    end;
type_function(as, F, T) -> as_function(F, T);
type_function(to, F, T) -> to_function(F, T);
type_function(type, F, T) ->
    {E, Exact, _} = test(T, {var, 0, 'V'}, any),
    Wrong = wrong(T),
    case Exact andalso is_flat(T, 20) of
        true when E === true -> {[F, "(_) -> true.\n"], []};
        true when E === false -> {[F, "(V) -> ", Wrong, ".\n"], []};
        true -> {[F, "(V) when ", code_of(E), " -> true;\n", F, "(V) -> ", Wrong, ".\n"], []};
        false -> parts_function(T, F, Wrong)
    end.

%% Whether there is nothing inside to tell about.
-spec is_flat(shape(), Left :: integer()) -> boolean().
is_flat({K, _}, _) when K === tuple; K === map; K === nonempty -> false;
is_flat({list, T}, _) -> T === any;
is_flat({record, _, _, _}, _) -> false;
is_flat({union, Ts}, N) -> Ts.all(T -> is_flat(T, N));
is_flat({named, _, _, _} = T, N) -> N > 0 andalso is_flat(element(1, meaning(T)), N - 1);
is_flat(_, _) -> true.

%% The type in the words of the program: port() where Value in 1..65535.
-spec wrong(shape()) -> code().
wrong(T) -> ["{[], #{type => ", described(T), ", value => V}}"].

-spec described(shape()) -> code().
described(T) -> ["<<", io_lib:write_string(str(words(T))), "/utf8>>"].

-spec words(shape()) -> code().
words(T) ->
    case T of
        {named, _, _, _} ->
            case meaning(T) of
                {_, {_, _, Where}} -> [show(T), " where ", Where];
                {Base, none} -> [show(T), " :: ", string:slice(show(Base), 0, 200)]
            end;
        _ -> show(T)
    end.

-spec parts_function(shape(), Name :: erlang:string(), Wrong :: code()) -> {code(), Needs :: [helper_key()]}.
parts_function({named, _, _, _} = T, F, Wrong) ->
    case meaning(T) of
        {Base, none} when Base =:= T -> {[F, "(_) -> true.\n"], []};
        {Base, none} ->
            BaseName = function_name(type, Base),
            case BaseName =:= F of
                true -> {[F, "(_) -> true.\n"], []};
                false -> {[F, "(V) -> ", BaseName, "(V).\n"], [{type, Base}]}
            end;
        {Base, {P, _, _}} ->
            Check = case is_guard_safe(P) of
                true -> ["if ", code_of(value_in(P, {var, 0, 'V'})), " -> true; true -> ", Wrong, " end"];
                false -> ["try (", code_of(value_in(P, {var, 0, 'V'})), ") =:= true of true -> true; _ -> ", Wrong, " catch _:_ -> ", Wrong, " end"]
            end,
            {[F, "(V) ->\n    case ", function_name(type, Base), "(V) of\n        true -> ", Check, ";\n        W -> W\n    end.\n"], [{type, Base}]}
    end;
parts_function({K, T}, F, Wrong) when K === list; K === nonempty ->
    {E, Exact, _} = test(T, {var, 0, 'H'}, any),
    {[F, "(V) when ", K === list ? "is_list(V)" : "is_list(V), V =/= []", " -> ", F, "(V, 1);\n", F, "(V) -> ", Wrong, ".\n",
        [[F, "([H | T], I) when ", code_of(E), " -> ", F, "(T, I + 1);\n"] || Exact, E !== true],
        [[F, "([_ | T], I) -> ", F, "(T, I + 1);\n"] || E === true, Exact],
        [[F, "([H | T], I) -> case ", function_name(type, T), "(H) of true -> ", F, "(T, I + 1); {P, W} -> {[I | P], W} end;\n"] || E !== true orelse not Exact],
        F, "([], _) -> true;\n", F, "(V, _) -> {[], #{type => <<\"the end of a proper list\">>, value => V}}.\n"],
     [{type, T} || E !== true orelse not Exact]};
parts_function({tuple, Ts}, F, Wrong) ->
    Vars = [is_anything(T) ? "_" : str(["V", integer_to_list(I)]) || {I, T} <- lists:enumerate(Ts)],
    {[F, "({", lists:join(", ", Vars), "}) ->\n    ", each_part([{integer_to_list(I), V, T} || {I, {V, T}} <- lists:enumerate(lists:zip(Vars, Ts))], "true"), ";\n", F, "(V) -> ", Wrong, ".\n"], [{type, T} || T <- Ts, not is_anything(T)]};
parts_function({record, _, N, _} = T, F, Wrong) ->
    case fields_of(T) of
        none -> {[F, "(V) when is_tuple(V) -> true;\n", F, "(V) -> ", Wrong, ".\n"], []};
        Fields ->
            Vars = [is_anything(S) ? "_" : str(["V", integer_to_list(I)]) || {I, {_, S}} <- lists:enumerate(Fields)],
            {[F, "({", lists:join(", ", [atom(N) | Vars]), "}) ->\n    ", each_part([{atom(A), V, S} || {V, {A, S}} <- lists:zip(Vars, Fields)], "true"), ";\n", F, "(V) -> ", Wrong, ".\n"],
             [{type, S} || {_, S} <- Fields, not is_anything(S)]}
    end;
parts_function({map, Ps} = T, F, Wrong) ->
    {Must, May, Others} = keys_of(Ps),
    Known = Must ++ May,
    Keys = ["[", lists:join(", ", [code_of(K) || {K, _} <- Known]), "]"],
    Rest = ["maps:without(", Keys, ", V)"],
    Look = [F, "(maps:next(maps:iterator(", Rest, ")), V)"],
    End = case Others of
        [{may, any, any}] -> "true";
        [] ->
            Alone = ["case maps:keys(", Rest, ") of [] -> true; [K | _] -> {[K], #{type => ", described(T), ", unknown => true}} end"],
            May === [] ? ["if map_size(V) =:= ", integer_to_list(length(Known)), " -> true; true -> ", Alone, " end"] : Alone;
        _ ->
            case [["lists:any(fun(K) -> ", function_name(type, K), "(K) =:= true end, Ks)"] || {must, K, _} <- Others] of
                [] -> Look;
                There -> ["Ks = maps:keys(", Rest, "), case ", lists:join(" andalso ", There), " of true -> ", Look, "; false -> ", Wrong, " end"]
            end
    end,
    Each = [{code_of(K), ["map_get(", code_of(K), ", V)"], S} || {K, S} <- Must]
        ++ [{code_of(K), {["case V of #{", code_of(K), " := V", integer_to_list(I), "} -> "], str(["V", integer_to_list(I)]), "; _ -> true end"}, S} || {I, {K, S}} <- lists:enumerate(May)],
    Loop = [begin
        Tests = lists:foldr(fun({_, K, S}, Next) -> ["case ", function_name(type, K), "(K) of true -> case ", function_name(type, S), "(A) of true -> ", F, "(maps:next(I), V); {P, W} -> {[K | P], W} end; _ -> ", Next, " end"] end,
            ["{[K], #{type => ", described(T), ", unknown => true}}"], Others),
        [F, "({K, A, I}, V) -> ", Tests, ";\n", F, "(none, _) -> true.\n"]
    end || Others !== [], Others !== [{may, any, any}]],
    {[[[F, "(V) when is_map(V), not is_map_key(", code_of(K), ", V) -> {[", code_of(K), "], #{type => ", described(S), ", missing => true}};\n"] || {K, S} <- Must],
        F, "(V) when is_map(V) ->\n    ", each_part(Each, End), ";\n", F, "(V) -> ", Wrong, ".\n", Loop],
     [{type, S} || {_, S} <- Known, not is_anything(S)] ++ lists:append([[{type, K}, {type, S}] || Loop !== [], {_, K, S} <- Others])};
parts_function({union, Ts}, F, Wrong) ->
    Tests = [{T, test(T, {var, 0, 'V'}, any)} || T <- Ts],
    Sure = lists:foldr(fun either/2, false, [E || {_, {E, true, _}} <- Tests]),
    First = [[F, "(V) when ", code_of(Sure), " -> true;\n"] || Sure !== false],
    %% With only one that has parts, what is told is the part.
    case {[T || T <- Ts, not is_flat(T, 20)], [T || {T, {_, false, _}} <- Tests]} of
        %% One of them takes anything, as a type of a library that does not say what it is
        _ when Sure === true -> {[F, "(_) -> true.\n"], []};
        {[T], Deep} when Deep === []; Deep === [T] -> {[First, F, "(V) -> ", function_name(type, T), "(V).\n"], [{type, T}]};
        {_, Deep} ->
            {[First, F, "(V) -> ", lists:foldr(fun(T, Next) -> ["case ", function_name(type, T), "(V) of true -> true; _ -> ", Next, " end"] end, Wrong, Deep), ".\n"], [{type, T} || T <- Deep]}
    end;
parts_function({basic, json}, F, Wrong) ->
    {[F, "(V) when is_binary(V) -> case '~json'(V) of true -> true; _ -> ", Wrong, " end;\n", F, "(V) -> ", Wrong, ".\n"], [json]};
parts_function({basic, string}, F, Wrong) ->
    {[F, "(V) when is_binary(V) -> case '~utf8'(V) of true -> true; _ -> ", Wrong, " end;\n", F, "(V) -> ", Wrong, ".\n"], [utf8]};
parts_function({basic, iolist}, F, Wrong) ->
    {[F, "(V) when is_list(V) -> try iolist_size(V) of _ -> true catch error:_ -> ", Wrong, " end;\n", F, "(V) -> ", Wrong, ".\n"], []};
parts_function(_, F, _) -> {[F, "(_) -> true.\n"], []}.

%% case '~type T'(V1) of true -> the next ones; ... end
-spec each_part([{Path :: code(), Value :: code() | {code(), code(), code()}, shape()}], End :: code()) -> code().
each_part(Parts, End) ->
    lists:foldr(fun({Path, V, T}, Next) ->
            Asked = case V of {Before, V1, After} -> [Before, function_name(type, T), "(", V1, ")", After]; _ -> [function_name(type, T), "(", V, ")"] end,
            ["case ", Asked, " of\n    true -> ", Next, ";\n    {P, W} -> {[", Path, " | P], W} end"]
    end, End, [P || {_, _, T} = P <- Parts, not is_anything(T)]).

%% dynamic(), or a name for it: there is nothing to look at.
-spec is_anything(shape()) -> boolean().
is_anything(T) -> is_anything(T, 20).

-spec is_anything(shape(), Left :: integer()) -> boolean().
is_anything({named, _, _, _} = T, N) when N > 0 ->
    case meaning(T) of
        {Base, none} -> Base =:= T orelse is_anything(Base, N - 1);        % itself: a type that could not be found
        _ -> false
    end;
is_anything({union, Ts}, N) when N > 0 -> Ts.any(T -> is_anything(T, N - 1));
is_anything(T, _) -> T === any.

%% -------------------------------------------------------------------
%% X is T
%% -------------------------------------------------------------------

%% {is, Place, Not, Guard, Where, X, Type} is made in the Tree, where a guard is known, and it is Erlang here.
-spec is_type(element(), state()) -> {code(), state()}.
is_type({is, At, as, Guard, _, X, Type}, S) ->
    Guard andalso fail(At, "as is not for guards: use it in the body, or is", []),
    T = known_type(Type, At),
    {Code, S1} = walk(X, S),
    {[function_name(as, T), "(", Code, ")"], use({as, T}, S1)};
is_type({is, At, Not, Guard, Where, X, Type}, S) ->
    T = known_type(Type, At),
    {Code, S1} = walk(X, S),
    {E, Exact, Total} = test(T, {var, 0, 'Value@'}, any),
    Turned = Not andalso Total andalso Exact,
    Text = code_of(Turned ? opposite(E) : E),
    Times = length(string:split(Text, "Value@", all)) - 1,
    Simple = is_simple(strip(X)),
    Inline = fun() ->
        Value = Simple ? text_of([{raw, Code}]) : str(["(", Code, ")"]),
        ["(", [["not ("] || Not, not Turned], lists:join(Value, string:split(Text, "Value@", all)), [")" || Not, not Turned], ")"]
    end,
    if
        Guard ->
            Exact orelse fail(At, "~ts is not for guards, for it has to look at each part of the value: use it in the body", [show(T)]),
            Total orelse not Not orelse fail(At, "in a guard, is not does not go with ~ts, whose predicate may fail: use it in the body", [show(T)]),
            {Inline(), S1};
        Exact, Total, Times === 1 orelse Where === define -> {Inline(), S1};
        true -> {["(", ["not " || Not], function_name(is, T), "(", Code, "))"], use({is, T}, S1)}
    end.

-spec known_type([element()], place()) -> shape().
known_type(Type, At) ->
    T = shape(text_of(Type), {self, #{}}),
    [fail(At, "there is no type ~ts", [Why]) || {_, {{unknown, Why}, _}} <- maps:to_list(reach([T], #{}))],
    T.

%% -------------------------------------------------------------------
%% X as T
%%
%% '~as T'(V) is the value, or the error badtype; and '~to T'(V) is {ok, Value}
%% or {Path, #{type, value}}. What is of the type already does not change. If
%% not, by the kind of the value: the -type_helper of the type has from_binary,
%% from_map...; and there are the ones of here, that lose nothing. Text is only
%% JSON for what has parts, and only in '~as T'.
%% -------------------------------------------------------------------

-spec as_function(Name :: erlang:string(), shape()) -> {code(), Needs :: [helper_key()]}.
as_function(F, T) ->
    To = function_name(to, T),
    Text = has_parts(T, 20),
    {[[[F, "(V) when is_binary(V) -> '~of'(case try {ok, json:decode(V)} catch error:_ -> none end of {ok, J} -> ", To, "(J); none -> ", wrong(T), " end);\n"] || Text], F, "(V) -> '~of'(", To, "(V)).\n"], ['of', {to, T}]}.

%% A map, a list, a tuple or a record, and nothing that a text may be. A type with a -type_helper for texts has its own way.
-spec has_parts(shape(), Left :: integer()) -> boolean().
has_parts(T, N) ->
    case T of
        {named, _, _, _} -> N > 0 andalso not lists:keymember(from_binary, 2, conversions(T)) andalso has_parts(element(1, meaning(T)), N - 1);
        {union, Ts} -> Ts.all(One -> has_parts(One, N - 1));
        _ -> not is_text(T) andalso kind_of(T) in [list, tuple, map]
    end.

-spec is_text(shape()) -> boolean().
is_text({K, {range, 0, 16#10FFFF}}) -> K === list orelse K === nonempty;
is_text(_) -> false.

%% The functions from_... of the module that has -type_helper(the name of T).
-spec conversions(shape()) -> [{module() | self, Function :: atom(), Test :: atom()}].
conversions({named, M, N, _}) ->
    memory({conversions, M, N}, fun() ->
        Mine = [{M1, Fs} || {N1, M1, Fs} <- memory(helpers, fun() -> [] end), N1 === N],
        Its = Mine === [] andalso M !== self andalso types_in(M),
        lists:append([[{M1, F, Test} || {F, Test} <- [{from_binary, is_binary}, {from_map, is_map}, {from_list, is_list}, {from_integer, is_integer}, {from_float, is_float}, {from_tuple, is_tuple}, {from_atom, is_atom}], {F, 1} in Fs]
            || {M1, Fs} <- case Its of #{helper := {N, Fs}} -> [{M, Fs}]; _ -> Mine.take(1) end])
    end);
conversions(_) -> [].

-spec to_function(Name :: erlang:string(), shape()) -> {code(), Needs :: [helper_key()]}.
to_function(F, T) ->
    {E, Exact, _} = test(T, {var, 0, 'V'}, any),
    Wrong = wrong(T),
    case {conversions(T), T} of
        {[], _} when Exact, E === true -> {[F, "(V) -> {ok, V}.\n"], []};
        {[], _} ->
            {Code, Needs} = conversion(T, F, Wrong),
            {[[[F, "(V) when ", code_of(E), " -> {ok, V};\n"] || Exact, E !== false, is_flat(T, 20), not type_has_props(T)], Code], Needs};
        {Fs, _} ->
            {Code, Needs} = conversion(T, str([F, "@"]), Wrong),
            Is = function_name(type, T),
            %% The names of the two functions are atoms in quotes.
            Other = re:replace(F, "'$", "@'", [unicode, {return, list}]),
            Of = "'~converted'",
            {[F, "(V) -> case ", Is, "(V) of true -> {ok, V}; _ -> ", Other, "(V) end.\n",
                [[Other, "(V) when ", atom(Test), "(V) -> ", Of, "(fun() -> ", remote(M, Function), "(V) end, fun ", Is, "/1, V, ", described(T), ");\n"] || {M, Function, Test} <- Fs],
                string:replace(str(Code), str([F, "@"]), Other, all)], [converted, {type, T} | Needs]}
    end.

%% What is not of the type yet.
-spec conversion(shape(), Name :: erlang:string(), Wrong :: code()) -> {code(), Needs :: [helper_key()]}.
conversion({named, M, N, Args} = T, F, Wrong) ->
    {Base, P} = meaning(T),
    Props = Args === [] ? props_of(M, {type, N}) : #{},
    case {Base, map_size(Props) > 0} of
        {{map, Ps}, true} ->
            conversion_prop_map(M, Ps, P, Props, T, F, Wrong);
        _ ->
            To = function_name(to, Base),
            Mine = ["{[], W} -> {[], W#{type => ", described(T), "}}; "],
            case P of
                none -> {[F, "(V) -> case ", To, "(V) of ", Mine, "R -> R end.\n"], [{to, Base}]};
                {E, _, _} ->
                    Check = case is_guard_safe(E) of
                        true -> ["if ", code_of(value_in(E, {var, 0, 'R'})), " -> {ok, R}; true -> ", Wrong, " end"];
                        false -> ["try (", code_of(value_in(E, {var, 0, 'R'})), ") =:= true of true -> {ok, R}; _ -> ", Wrong, " catch _:_ -> ", Wrong, " end"]
                    end,
                    {[F, "(V) -> case ", To, "(V) of {ok, R} -> ", Check, "; ", Mine, "R -> R end.\n"], [{to, Base}]}
            end
    end;
conversion({value, A}, F, Wrong) when is_atom(A) ->
    Text = atom_to_list(A),
    {[F, "(V) when V =:= <<", io_lib:write_string(Text), "/utf8>>; V =:= ", io_lib:write_string(Text), " -> {ok, ", atom(A), "};\n", F, "(V) -> ", Wrong, ".\n"], []};
conversion({basic, json}, F, Wrong) ->
    {[F, "(V) when is_binary(V) -> case '~json'(V) of true -> {ok, V}; _ -> ", Wrong, " end;\n",
      F, "(V) -> try {ok, '.to_json'(V)} catch error:_ -> ", Wrong, " end.\n"], [json, {method, to_json, 0, [{N, M} || {N, M, Fs} <- memory(helpers, fun() -> [] end), {to_json, 1} in Fs]}]};
conversion({basic, string}, F, Wrong) ->
    {[F, "(V) when is_binary(V) -> case '~utf8'(V) of true -> {ok, V}; _ -> ", Wrong, " end;\n",
      F, "(V) -> case '~to_binary'(V) of {ok, R} -> {ok, R}; _ -> ", Wrong, " end.\n"], [utf8, to_binary]};
conversion({K, T} = Whole, F, Wrong) when K === list; K === nonempty ->
    case is_text(Whole) of
        true ->
            {[F, "(V) -> case '~to_binary'(V) of {ok, B} when is_list(V) =:= false -> case unicode:characters_to_list(B) of ", K === list ? "L" : "[_ | _] = L", " when is_list(L) -> {ok, L}; _ -> ", Wrong, " end; ",
                "_ -> case ", function_name(type, Whole), "(V) of true -> {ok, V}; W -> W end end.\n"], [to_binary, {type, Whole}]};
        false ->
            {[F, "(V) when is_list(V)", [", V =/= []" || K === nonempty], " -> ", F, "(V, 1, []);\n", F, "(V) -> ", Wrong, ".\n",
                F, "([H | T], I, L) -> case ", function_name(to, T), "(H) of {ok, R} -> ", F, "(T, I + 1, [R | L]); {P, W} -> {[I | P], W} end;\n",
                F, "([], _, L) -> {ok, lists:reverse(L)};\n", F, "(V, _, _) -> {[], #{type => <<\"the end of a proper list\">>, value => V}}.\n"], [{to, T}]}
    end;
%% JSON has no tuples: a list of the same size is one.
conversion({tuple, Ts}, F, Wrong) ->
    Vars = [str(["V", integer_to_list(I)]) || {I, _} <- lists:enumerate(Ts)],
    {[F, "({", lists:join(", ", Vars), "}) ->\n    ", each_to([{integer_to_list(I), V, T} || {I, V, T} <- lists:zip3(lists:seq(1, length(Ts)), Vars, Ts)], ["{ok, {", lists:join(", ", [str(["R", V]) || V <- Vars]), "}}"]), ";\n",
        [[F, "([", lists:join(", ", Vars), "]) -> ", F, "({", lists:join(", ", Vars), "});\n"] || Ts !== []], F, "(V) -> ", Wrong, ".\n"], [{to, T} || T <- Ts]};
conversion({record, M, N, _} = T, F, Wrong) ->
    case fields_of(T) of
        none -> {[F, "(V) -> ", Wrong, ".\n"], []};
        Fields ->
            Props = props_of(M, {record, N}),
            Vars = [str(["V", integer_to_list(I)]) || {I, _} <- lists:enumerate(Fields)],
            Name = atom(N),
            Default = fun(K) -> M === self ? ["{default, (#", Name, "{})#", Name, ".", atom(K), "}"] : "must" end,
            {FieldSpecs, FieldNeeds} = lists:unzip([rec_or_map_field(M, {value, K}, Default(K), S, Props) || {K, S} <- Fields]),
            {TupleParts, TupleNeeds} = lists:unzip([rec_tuple_part(M, K, V, S, Props) || {V, {K, S}} <- lists:zip(Vars, Fields)]),
            CompChecks = computed_input_checks(Props, T),
            MapBody = ["case '~fields'([", lists:join(", ", FieldSpecs), "], V, #{}) of\n",
                "        {ok, R, L} when map_size(L) =:= 0 -> {ok, list_to_tuple([", Name, " | [map_get(K, R) || K <- [", lists:join(", ", [atom(K) || {K, _} <- Fields]), "]]])};\n",
                "        {ok, _, L} -> {[hd(maps:keys(L))], #{type => ", described(T), ", unknown => true}};\n        W -> W\n    end"],
            {[F, "({", lists:join(", ", [Name | Vars]), "}) ->\n    ", each_to_prop(TupleParts, ["{ok, {", lists:join(", ", [Name | [str(["R", V]) || V <- Vars]]), "}}"]), ";\n",
                F, "(V) when is_map(V) ->\n    ", wrap_computed_checks(CompChecks, MapBody), ";\n",
                F, "(V) -> ", Wrong, ".\n"],
             [fields | lists:append(FieldNeeds) ++ lists:append(TupleNeeds)]}
    end;
conversion({map, Ps} = T, F, Wrong) ->
    Known = [P || {_, {value, _}, _} = P <- Ps],
    Others = Ps -- Known,
    Must = [K || {must, K, _} <- Others] !== [],
    Left = case Others of
        [{may, any, any}] -> "{ok, R, L} -> {ok, maps:merge(L, R)}";
        [] -> ["{ok, R, L} when map_size(L) =:= 0 -> {ok, R};\n        {ok, _, L} -> {[hd(maps:keys(L))], #{type => ", described(T), ", unknown => true}}"];
        _ ->
            More = ["'~others'(maps:next(maps:iterator(L)), [", lists:join(", ", [["{fun ", function_name(to, A), "/1, fun ", function_name(to, B), "/1}"] || {_, A, B} <- Others]), "], R, ", described(T), ")"],
            ["{ok, R, L} -> ", Must ? ["case ", More, " of {ok, M} -> case ", function_name(type, T), "(M) of true -> {ok, M}; W -> W end; W -> W end"] : More]
    end,
    {[F, "(V) when is_map(V) ->\n    case '~fields'([", lists:join(", ", [map_field(K, atom(How), S) || {How, K, S} <- Known]), "], V, #{}) of\n        ", Left, ";\n        W -> W\n    end;\n", F, "(V) -> ", Wrong, ".\n"],
     [fields] ++ [{type, T} || Must] ++ [{to, S} || {_, _, S} <- Known] ++ lists:append([[others, {to, A}, {to, B}] || {_, A, B} <- Others, Others !== [{may, any, any}]])};
%% The one that takes it: two that give different values are an error. An atom that is written is known by its text; atom()
%% is only for what no other takes, for the atoms that there are change while the program runs.
conversion({union, Ts}, F, Wrong) ->
    Atoms = [A || {value, A} <- Ts, is_atom(A)],
    {Last, First} = (Ts -- [{value, A} || A <- Atoms]).partition(T -> kind_of(T) === atom),
    Text = fun(A) -> io_lib:write_string(atom_to_list(A)) end,
    Try = fun(L) -> ["lists:usort([R || {ok, R} <- [", lists:join(", ", [[function_name(to, T), "(V)"] || T <- L]), "]])"] end,
    Fail = case [T || T <- Ts, not is_flat(T, 20)] of
        [One] when First === [One] -> [function_name(to, One), "(V)"];
        _ -> Wrong
    end,
    None = Last === [] ? Fail : ["case ", Try(Last), " of [R] -> {ok, R}; _ -> ", Fail, " end"],
    {[F, "(V) -> case ", function_name(type, {union, Ts}), "(V) of true -> {ok, V}; _ -> ", F, "(V, 1) end.\n",
        [[F, "(V, _) when V =:= <<", Text(A), "/utf8>>; V =:= ", Text(A), " -> {ok, ", atom(A), "};\n"] || A <- Atoms],
        F, "(V, _) ->\n    ", First === [] ? None : ["case ", Try(First), " of\n        [R] -> {ok, R};\n        [] -> ", None, ";\n        _ -> {[], #{type => ", described({union, Ts}), ", value => V, ambiguous => true}}\n    end"], ".\n"],
     [{type, {union, Ts}} | [{to, T} || T <- First ++ Last]]};
conversion(T, F, Wrong) ->
    case kind_of(T) of
        _ when T === {basic, boolean} -> conversion({union, [{value, true}, {value, false}]}, F, Wrong);
        K when K === integer; K === float; K === number; K === binary; K === atom ->
            {E, _, _} = test(T, {var, 0, 'R'}, any),
            How = atom_join(["to_", atom_to_list(K)]),
            {[F, "(V) -> case '~", atom_to_list(How), "'(V) of {ok, R} when ", code_of(E), " -> {ok, R}; _ -> ", Wrong, " end.\n"], [How]};
        _ -> {[F, "(V) -> case ", function_name(type, T), "(V) of true -> {ok, V}; W -> W end.\n"], [{type, T}]}
    end.

-spec conversion_prop_map(module() | self, [{must | may, shape(), shape()}], predicate(), prop_map(), shape(), erlang:string(), code()) -> {code(), [helper_key()]}.
conversion_prop_map(M, Ps, Pred, Props, T, F, Wrong) ->
    Known = [P || {_, {value, _}, _} = P <- Ps],
    Others = Ps -- Known,
    Must = [K || {must, K, _} <- Others] !== [],
    {FieldSpecs, FieldNeeds} = lists:unzip([rec_or_map_field(M, K, atom(How), S, Props) || {How, K, S} <- Known]),
    Finish = fun(MapVar) ->
        case Pred of
            none -> ["{ok, ", MapVar, "}"];
            {E, _, _} -> ["if ", code_of(value_in(E, {var, 0, atom_join(MapVar)})), " -> {ok, ", MapVar, "}; true -> ", Wrong, " end"]
        end
    end,
    Left = case Others of
        [{may, any, any}] -> ["{ok, R, L} -> R1 = maps:merge(L, R), ", Finish("R1")];
        [] -> ["{ok, R, L} when map_size(L) =:= 0 -> ", Finish("R"), ";\n        {ok, _, L} -> {[hd(maps:keys(L))], #{type => ", described(T), ", unknown => true}}"];
        _ ->
            More = ["'~others'(maps:next(maps:iterator(L)), [", lists:join(", ", [["{fun ", function_name(to, A), "/1, fun ", function_name(to, B), "/1}"] || {_, A, B} <- Others]), "], R, ", described(T), ")"],
            ["{ok, R, L} -> ", Must ? ["case ", More, " of {ok, M} -> case ", function_name(type, {map, Ps}), "(M) of true -> ", Finish("M"), "; W -> W end; W -> W end"] : ["case ", More, " of {ok, M} -> ", Finish("M"), "; W -> W end"]]
    end,
    CompChecks = computed_input_checks(Props, T),
    Body = ["case '~fields'([", lists:join(", ", FieldSpecs), "], V, #{}) of\n        ", Left, ";\n        W -> W\n    end"],
    {[F, "(V) when is_map(V) ->\n    ", wrap_computed_checks(CompChecks, Body), ";\n", F, "(V) -> ", Wrong, ".\n"],
     [fields] ++ lists:append(FieldNeeds) ++ [{type, {map, Ps}} || Must] ++ lists:append([[others, {to, A}, {to, B}] || {_, A, B} <- Others, Others !== [{may, any, any}]])}.

-spec rec_or_map_field(module() | self, shape(), code(), shape(), prop_map()) -> {code(), [helper_key()]}.
rec_or_map_field(M, {value, K} = KeyShape, How, S, Props) ->
    case Props of
        #{K := #{has_setter := true, setter_fun := SF}} ->
            BaseS = base_without_where(S),
            Text = is_atom(K) ? ["<<", io_lib:write_string(atom_to_list(K)), "/utf8>>"] : io_lib:format("~0tp", [K]),
            KeyLit = io_lib:format("~0tp", [K]),
            SetRef = M === self ? ["fun ", atom(SF), "/2"] : ["fun ", atom(M), ":", atom(SF), "/2"],
            ConvFun = ["fun(X@) -> case ", function_name(to, BaseS), "(X@) of {ok, C@} -> '~prop_apply'(", SetRef, ", undefined, C@, ", KeyLit, "); E@ -> E@ end end"],
            {["{", KeyLit, ", ", Text, ", ", How, ", ", ConvFun, ", ", described(S), "}"], [prop_apply, {to, BaseS}]};
        _ ->
            {map_field(KeyShape, How, S), [{to, S}]}
    end.

-spec rec_tuple_part(module() | self, atom(), erlang:string(), shape(), prop_map()) -> {{code(), erlang:string(), code()}, [helper_key()]}.
rec_tuple_part(M, K, V, S, Props) ->
    case Props of
        #{K := #{has_setter := true, setter_fun := SF}} ->
            BaseS = base_without_where(S),
            KeyLit = io_lib:format("~0tp", [K]),
            SetRef = M === self ? ["fun ", atom(SF), "/2"] : ["fun ", atom(M), ":", atom(SF), "/2"],
            Call = ["case ", function_name(to, BaseS), "(", V, ") of {ok, C", V, "} -> '~prop_apply'(", SetRef, ", undefined, C", V, ", ", KeyLit, "); E", V, " -> E", V, " end"],
            {{atom(K), V, Call}, [prop_apply, {to, BaseS}]};
        _ ->
            {{atom(K), V, [function_name(to, S), "(", V, ")"]}, [{to, S}]}
    end.

-spec each_to_prop([{code(), erlang:string(), code()}], code()) -> code().
each_to_prop(Parts, End) ->
    lists:foldr(fun({Path, V, Call}, Next) ->
        ["case ", Call, " of\n    {ok, R", V, "} -> ", Next, ";\n    {P, W} -> {[", Path, " | P], W} end"]
    end, End, Parts).

-spec computed_input_checks(prop_map(), shape()) -> [{prop_key(), code()}].
computed_input_checks(Props, T) ->
    [{K, ["{[", io_lib:format("~0tp", [K]), "], #{type => ", described(T), ", reason => computed_property_read_only}}"]}
        || {K, #{kind := computed}} <- maps:to_list(Props)].

-spec wrap_computed_checks([{atom() | binary(), code()}], code()) -> code().
wrap_computed_checks([], Body) -> Body;
wrap_computed_checks(Checks, Body) ->
    Conds = [begin
        KeyLit = io_lib:format("~0tp", [K]),
        Cond = case is_atom(K) of
            true -> ["is_map_key(", KeyLit, ", V) orelse is_map_key(<<", io_lib:write_string(atom_to_list(K)), "/utf8>>, V)"];
            false -> ["is_map_key(", KeyLit, ", V)"]
        end,
        [Cond, " -> ", Err]
    end || {K, Err} <- Checks],
    ["if ", lists:join("; ", Conds), "; true -> ", Body, " end"].

%% For '~fields': the key, its text, must | may | {default, Value}, how to convert, and what to tell.
-spec map_field(shape(), How :: code(), shape()) -> code().
map_field({value, K}, How, T) ->
    Text = is_atom(K) ? ["<<", io_lib:write_string(atom_to_list(K)), "/utf8>>"] : io_lib:format("~0tp", [K]),
    ["{", io_lib:format("~0tp", [K]), ", ", Text, ", ", How, ", fun ", function_name(to, T), "/1, ", described(T), "}"].

%% As each_part/2. The new values are RV1, RV2...
-spec each_to([{Path :: code(), Var :: erlang:string(), shape()}], End :: code()) -> code().
each_to(Parts, End) ->
    lists:foldr(fun({Path, V, T}, Next) ->
        ["case ", function_name(to, T), "(", V, ") of\n    {ok, R", V, "} -> ", Next, ";\n    {P, W} -> {[", Path, " | P], W} end"]
    end, End, Parts).

%% -------------------------------------------------------------------
%% Simplified function type declarations (#174):
%%   -type find() :: (Data: binary, From: non_neg_integer) -> where | nomatch.
%%   -spec apply((integer) -> binary, integer()) -> binary().
%% Lowers to standard Erlang fun((Data :: binary(), From :: non_neg_integer()) -> where() | nomatch).
%% -------------------------------------------------------------------

-define(BUILTIN_TYPES, [any, term, atom, boolean, byte, char, number, integer, neg_integer, non_neg_integer, pos_integer,
    float, binary, bitstring, string, charlist, json, iolist, iodata, list, nonempty_list, maybe_improper_list,
    nonempty_improper_list, map, tuple, pid, port, reference, function, module, mfa, arity, identifier, node, timeout,
    no_return, dynamic]).

%% Universal BEAM atoms allowed bare in strict parenthesis-free -type/-opaque (#180).
-define(PRELUDE_ATOMS, [ok, error, true, false, undefined, none, null, eof, nomatch, infinity, normal, shutdown]).

-spec fun_types([[element()]]) -> [[element()]].
fun_types(Forms0) ->
    Forms = [expand_enum_form(F) || F <- Forms0],
    OwnTypes = [FA || F <- Forms, {FA, _} <- own_types(F)],
    [fun_type_form(F, OwnTypes) || F <- Forms].

%% -enum Name { member1, member2, ... }. -> -type Name() :: member1 | member2 | ... . (#180)
-spec expand_enum_form([element()]) -> [element()].
expand_enum_form(Form) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {atom, _, enum} = EnumTok | T] ->
            case skip(T) of
                [{atom, _, Name} = NameTok | AfterName] ->
                    case skip(AfterName) of
                        [{group, {'{', _} = Open, Inside, _}, {dot, _} = Dot] ->
                            At = place(NameTok),
                            skip(Inside) !== [] orelse fail(place(Open), "enum ~ts needs at least one member", [atom(Name)]),
                            Members = parse_enum_members(commas(Inside, []), Name, []),
                            Union = lists:append(lists:join([space(), token('|', At), space()], Members)),
                            Space ++ [M, token({atom, type}, place(EnumTok)), space(), NameTok,
                                {group, token('(', At), [], token(')', At)}, space(), token('::', At), space() | Union] ++ [Dot];
                        _ -> fail(place(NameTok), "enum syntax is: -enum name { member1, member2 }.", [])
                    end;
                _ -> fail(place(EnumTok), "enum syntax is: -enum name { member1, member2 }.", [])
            end;
        _ -> Form
    end.

-spec parse_enum_members([[element()]], atom(), [atom()]) -> [[element()]].
parse_enum_members([], _, _) -> [];
parse_enum_members([Item | Rest], EnumName, Seen) ->
    case strip(Item) of
        [{atom, _, A} = Tok] ->
            A in Seen andalso fail(place(Tok), "duplicate enum member ~ts in ~ts", [atom(A), atom(EnumName)]),
            [[Tok] | parse_enum_members(Rest, EnumName, [A | Seen])];
        [{Word, _} = Tok] ->
            erl_scan:reserved_word(Word) orelse fail(place(Tok), "enum members must be atoms", []),
            Word in Seen andalso fail(place(Tok), "duplicate enum member ~ts in ~ts", [atom(Word), atom(EnumName)]),
            [[event_atom(Word, place(Tok))] | parse_enum_members(Rest, EnumName, [Word | Seen])];
        [Tok | _] -> fail(place(Tok), "enum members must be atoms", []);
        [] -> fail({1, 1}, "empty member in enum ~ts", [atom(EnumName)])
    end.

%% -------------------------------------------------------------------
%% Kylix Typed Properties (#185):
%%   Stored properties:   field := Type { setter(Old, New) -> ...; getter(Val) -> ... }
%%   Computed properties: field :: Type { getter(Self) -> ... }
%%   Record properties:   field: Type = Default { setter(...) -> ...; getter(...) -> ... }
%%                        field :: Type { getter(Self) -> ... }
%% -------------------------------------------------------------------

-spec is_prop_helper_name(atom()) -> boolean().
is_prop_helper_name(N) ->
    S = atom_to_list(N),
    lists:prefix([$~, $p, $r, $o, $p, $_], S) orelse lists:prefix([$~, $r, $e, $c, $_], S).

-spec prop_key_str(atom() | binary()) -> erlang:string().
prop_key_str(K) when is_atom(K) -> atom_to_list(K);
prop_key_str(K) when is_binary(K) -> [$b, $: | str(K)].

-spec prop_fun_name(type | record, get | set | set_raw, atom(), atom() | binary()) -> atom().
prop_fun_name(OwnerKind, Hook, OwnerName, Key) ->
    Prefix = case {OwnerKind, Hook} of
        {type, get} -> "~prop_get ";
        {type, set} -> "~prop_set ";
        {type, set_raw} -> "~prop_set_raw ";
        {record, get} -> "~rec_get ";
        {record, set} -> "~rec_set ";
        {record, set_raw} -> "~rec_set_raw "
    end,
    atom_join([Prefix, atom_to_list(OwnerName), ".", prop_key_str(Key)]).

-spec props_of(module() | self, {type | record, atom()}) -> #{atom() | binary() => map()}.
props_of(M, Owner) ->
    case types_in(M) of
        #{props := #{Owner := FMap}} -> FMap;
        _ -> #{}
    end.

-spec prop_of(module() | self, {type | record, atom()}, atom() | binary()) -> none | map().
prop_of(M, Owner, Key) ->
    case props_of(M, Owner) of
        #{Key := Info} -> Info;
        _ -> none
    end.

-spec type_has_props(shape()) -> boolean().
type_has_props(T) ->
    memory({type_has_props, T}, fun() -> type_has_props(T, #{}) end).

-spec type_has_props(shape(), #{shape() => true}) -> boolean().
type_has_props({named, M, N, []} = T, Seen) ->
    case is_map_key(T, Seen) of
        true -> false;
        false ->
            case props_of(M, {type, N}) of
                P when map_size(P) > 0 -> true;
                _ ->
                    {Base, _} = meaning(T),
                    type_has_props(Base, Seen#{T => true})
            end
    end;
type_has_props({record, M, N, _} = T, Seen) ->
    case is_map_key(T, Seen) of
        true -> false;
        false ->
            case props_of(M, {record, N}) of
                P when map_size(P) > 0 -> true;
                _ ->
                    case fields_of(T) of
                        none -> false;
                        Fields -> lists:any(fun({_, FT}) -> type_has_props(FT, Seen#{T => true}) end, Fields)
                    end
            end
    end;
type_has_props({map, Ps}, Seen) ->
    lists:any(fun({_, _, VT}) -> type_has_props(VT, Seen) end, Ps);
type_has_props({K, Elem}, Seen) when K === list; K === nonempty ->
    type_has_props(Elem, Seen);
type_has_props({tuple, Ts}, Seen) ->
    lists:any(fun(S) -> type_has_props(S, Seen) end, Ts);
type_has_props({union, Ts}, Seen) ->
    lists:any(fun(S) -> type_has_props(S, Seen) end, Ts);
type_has_props(_, _) -> false.

-spec extract_properties([[element()]]) -> {[[element()]], [[element()]], prop_table()}.
extract_properties(Forms) ->
    OwnTypes = [NT || F <- Forms, NT <- collect_own_type_names(F)],
    {Forms1, {PropFormsRev, PropsMap}} = lists:mapfoldl(fun(F, {PFs, PM}) ->
        case extract_form_properties(F, OwnTypes) of
            none -> {F, {PFs, PM}};
            {F1, Owner, OwnerProps, GenForms} ->
                check_computed_cycles(Owner, OwnerProps),
                CleanProps = maps:from_list([{K, maps:without([getter_clauses, setter_clauses, at], V)} || {K, V} <- maps:to_list(OwnerProps)]),
                {F1, {lists:reverse(GenForms) ++ PFs, PM#{Owner => CleanProps}}}
        end
    end, {[], #{}}, Forms),
    {Forms1, lists:reverse(PropFormsRev), PropsMap}.

-spec collect_own_type_names([element()]) -> [{atom(), arity()}].
collect_own_type_names(Form) ->
    case skip(Form) of
        [{'-', _}, {atom, _, K} | T] when K in [type, opaque, nominal] ->
            case skip(T) of
                [{atom, _, N}, {group, {'(', _}, Args, _} | _] -> [{N, count(Args)}];
                [{atom, _, N} | After] ->
                    case skip(After) of
                        [{'::', _} | _] -> [{N, 0}];
                        _ -> []
                    end;
                _ -> []
            end;
        _ -> []
    end.

-spec extract_form_properties([element()], [{atom(), arity()}]) -> none | {[element()], prop_owner(), prop_map(), [[element()]]}.
extract_form_properties(Form, OwnTypes) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {atom, _, K} = A | T] when K in [type, opaque, nominal] ->
            extract_type_properties(Space, M, A, T, OwnTypes);
        [{'-', _} = M, {atom, _, record} = A | T] ->
            extract_record_properties(Space, M, A, T, OwnTypes);
        _ -> none
    end.

-spec extract_type_properties([element()], element(), element(), [element()], [{atom(), arity()}]) -> none | {[element()], {type, atom()}, prop_map(), [[element()]]}.
extract_type_properties(Space, M, A, T, OwnTypes) ->
    {LeadSp, Rest0} = lists:splitwith(fun is_space/1, T),
    case Rest0 of
        [{atom, _, TypeName} = NameTok | AfterName] ->
            {SpName, Rest1} = lists:splitwith(fun is_space/1, AfterName),
            {IsShort, ParamsPart, AfterParams} = case Rest1 of
                [{group, {'(', _}, Params, _} = PG | AfterP] ->
                    case count(Params) of
                        0 -> {false, [PG], AfterP};
                        _ -> {false, none, []}
                    end;
                [{'::', _} | _] -> {true, [], Rest1};
                _ -> {false, none, []}
            end,
            case ParamsPart of
                none -> none;
                _ ->
                    {SpCol, Rest2} = lists:splitwith(fun is_space/1, AfterParams),
                    case Rest2 of
                        [{'::', _} = Colons | RHS] ->
                            Dot = lists:last(RHS),
                            Body0 = lists:droplast(RHS),
                            {BasePart, WherePart} = split_type_where(Body0),
                            {BaseSp, BaseCore} = lists:splitwith(fun is_space/1, BasePart),
                            {BaseTrailRev, BaseInnerRev} = lists:splitwith(fun is_space/1, lists:reverse(BaseCore)),
                            case lists:reverse(BaseInnerRev) of
                                [{'#', _} = Hash, {group, {'{', _} = Open, Inside, Close}] ->
                                    case extract_map_prop_fields(TypeName, Inside, IsShort, OwnTypes) of
                                        {_, Props} when map_size(Props) =:= 0 -> none;
                                        {NewInside, Props} ->
                                            NewForm = Space ++ [M, A | LeadSp] ++ [NameTok | SpName] ++ ParamsPart ++ SpCol ++ [Colons | BaseSp]
                                                ++ [Hash, {group, Open, NewInside, Close}] ++ lists:reverse(BaseTrailRev) ++ WherePart ++ [Dot],
                                            GenForms = build_prop_forms({type, TypeName}, Props),
                                            {NewForm, {type, TypeName}, Props, GenForms}
                                    end;
                                _ -> none
                            end;
                        _ -> none
                    end
            end;
        _ -> none
    end.

-spec extract_map_prop_fields(atom(), [element()], boolean(), [{atom(), arity()}]) -> {[element()], prop_map()}.
extract_map_prop_fields(TypeName, Inside, IsShort, OwnTypes) ->
    case skip(Inside) of
        [] -> {Inside, #{}};
        _ ->
            Items = commas(Inside, []),
            {KeptRev, Props} = lists:foldl(fun(Item, {Acc, PMap}) ->
                case parse_map_prop_item(TypeName, Item, IsShort, OwnTypes) of
                    {keep, Item1} -> {[Item1 | Acc], PMap};
                    {keep_prop, Item1, Key, Prop} ->
                        is_map_key(Key, PMap) andalso fail(map_get(at, Prop), "duplicate property ~ts in ~ts", [prop_key_str(Key), atom(TypeName)]),
                        {[Item1 | Acc], PMap#{Key => Prop}};
                    {drop_prop, Pad, Key, Prop} ->
                        is_map_key(Key, PMap) andalso fail(map_get(at, Prop), "duplicate property ~ts in ~ts", [prop_key_str(Key), atom(TypeName)]),
                        case Acc of
                            [] -> {Acc, PMap#{Key => Prop}};
                            [Prev | RestAcc] -> {[Prev ++ Pad | RestAcc], PMap#{Key => Prop}}
                        end
                end
            end, {[], #{}}, Items),
            Kept = lists:reverse(KeptRev),
            NewInside = case Kept of
                [] -> [];
                _ -> lists:append(lists:join([token(',', {1, 1})], Kept))
            end,
            {NewInside, Props}
    end.

-spec parse_map_prop_item(atom(), [element()], boolean(), [{atom(), arity()}]) ->
    {keep, [element()]} | {keep_prop, [element()], atom() | binary(), map()} | {drop_prop, [element()], atom() | binary(), map()}.
parse_map_prop_item(TypeName, Item, IsShort, OwnTypes) ->
    {Sp0, Rest0} = lists:splitwith(fun is_space/1, Item),
    case split_map_field_op(Rest0, []) of
        none -> {keep, Item};
        {KeyToks, OpTok, ValToks} ->
            Op = element(1, OpTok),
            case Op of
                '::' ->
                    {Key, KeyAt} = parse_prop_key(KeyToks, place(OpTok)),
                    case split_trailing_prop_block(ValToks) of
                        none ->
                            fail(KeyAt, "computed property ~ts must define a { getter(Self) -> ... } block", [prop_key_str(Key)]);
                        {TypeToks, Block, TrailSp} ->
                            skip(TypeToks) === [] andalso fail(KeyAt, "computed property ~ts is missing a return type before { ... }", [prop_key_str(Key)]),
                            {Getters, Setters} = parse_prop_block(Block, computed, Key, KeyAt),
                            Setters !== [] andalso fail(KeyAt, "computed property ~ts is read-only and cannot define a setter", [prop_key_str(Key)]),
                            Getters === [] andalso fail(KeyAt, "computed property ~ts must define getter(Self) -> ...", [prop_key_str(Key)]),
                            NormType = norm_prop_field_type(TypeToks, IsShort, OwnTypes),
                            Prop = #{
                                kind => computed,
                                field_type => string:trim(text_of(NormType)),
                                has_getter => true,
                                has_setter => false,
                                getter_fun => prop_fun_name(type, get, TypeName, Key),
                                setter_fun => none,
                                setter_raw_fun => none,
                                getter_clauses => Getters,
                                setter_clauses => [],
                                at => KeyAt
                            },
                            Pad = newline_padding(Item) ++ TrailSp,
                            {drop_prop, Pad, Key, Prop}
                    end;
                _ when Op === ':='; Op === '=>' ->
                    case split_trailing_prop_block(ValToks) of
                        none -> {keep, Item};
                        {TypeToks, Block, TrailSp} ->
                            {Key, KeyAt} = parse_prop_key(KeyToks, place(OpTok)),
                            {Getters, Setters} = parse_prop_block(Block, stored, Key, KeyAt),
                            NormType = norm_prop_field_type(TypeToks, IsShort, OwnTypes),
                            Prop = #{
                                kind => stored,
                                field_type => string:trim(text_of(NormType)),
                                has_getter => Getters !== [],
                                has_setter => Setters !== [],
                                getter_fun => prop_fun_name(type, get, TypeName, Key),
                                setter_fun => prop_fun_name(type, set, TypeName, Key),
                                setter_raw_fun => prop_fun_name(type, set_raw, TypeName, Key),
                                getter_clauses => Getters,
                                setter_clauses => Setters,
                                at => KeyAt
                            },
                            CleanItem = Sp0 ++ KeyToks ++ [OpTok | TypeToks] ++ newline_padding([Block]) ++ TrailSp,
                            {keep_prop, CleanItem, Key, Prop}
                    end
            end
    end.

-spec split_map_field_op([element()], [element()]) -> none | {[element()], element(), [element()]}.
split_map_field_op(Es, _Acc) ->
    case split_map_op_kind(Es, [':=', '=>'], []) of
        none -> split_map_op_kind(Es, ['::'], []);
        Found -> Found
    end.

-spec split_map_op_kind([element()], [atom()], [element()]) -> none | {[element()], element(), [element()]}.
split_map_op_kind([E | T], Ops, Acc) ->
    case lists:member(element(1, E), Ops) of
        true -> {lists:reverse(Acc), E, T};
        false -> split_map_op_kind(T, Ops, [E | Acc])
    end;
split_map_op_kind([], _, _) -> none.

-spec parse_prop_key([element()], place()) -> {atom() | binary(), place()}.
parse_prop_key(KeyToks, FallbackAt) ->
    case strip(KeyToks) of
        [{atom, _, A} = Tok] -> {A, place(Tok)};
        [{string, _, Str} = Tok] -> {unicode:characters_to_binary(Str), place(Tok)};
        [{group, {'<<', _} = O, Inner, _}] ->
            case strip(Inner) of
                [{string, _, Str} | _] -> {unicode:characters_to_binary(Str), place(O)};
                _ -> fail(place(O), "property key must be an atom or binary string", [])
            end;
        [{Word, _} = Tok] ->
            erl_scan:reserved_word(Word) ? {Word, place(Tok)} : fail(place(Tok), "property key must be an atom or string", []);
        _ -> fail(FallbackAt, "property key must be an atom or string", [])
    end.

-spec split_trailing_prop_block([element()]) -> none | {[element()], element(), [element()]}.
split_trailing_prop_block(Toks) ->
    {TrailRev, CoreRev} = lists:splitwith(fun is_space/1, lists:reverse(Toks)),
    case CoreRev of
        [{group, {'{', _}, _, _} = Block | BeforeRev] ->
            case skip(BeforeRev) of
                [] -> none;
                [{Op, _} | _] when Op in ['#', '=', '|', ':', '::', ',', '->', '=>', ':='] -> none;
                [{atom, _, _} | AfterAtom] ->
                    case skip(AfterAtom) of
                        [{'#', _} | _] -> none;
                        [{':', _} | AfterColon] ->
                            case skip(AfterColon) of
                                [{atom, _, _} | AfterMod] ->
                                    case skip(AfterMod) of
                                        [{'#', _} | _] -> none;
                                        _ -> {lists:reverse(BeforeRev), Block, lists:reverse(TrailRev)}
                                    end;
                                _ -> {lists:reverse(BeforeRev), Block, lists:reverse(TrailRev)}
                            end;
                        _ -> {lists:reverse(BeforeRev), Block, lists:reverse(TrailRev)}
                    end;
                _ -> {lists:reverse(BeforeRev), Block, lists:reverse(TrailRev)}
            end;
        _ -> none
    end.

-spec norm_prop_field_type([element()], boolean(), [{atom(), arity()}]) -> [element()].
norm_prop_field_type(TypeToks, true, OwnTypes) -> normalize_short_type(strip(TypeToks), OwnTypes, true);
norm_prop_field_type(TypeToks, false, OwnTypes) -> rewrite_type_expr(strip(TypeToks), OwnTypes).

-spec newline_padding([element()]) -> [element()].
newline_padding(Es) ->
    Text = text_of(Es),
    N = length([C || C <- Text, C =:= $\n]),
    N > 0 ? [{white_space, {1, 1}, lists:duplicate(N, $\n)}] : [].

-spec extract_record_properties([element()], element(), element(), [element()], [{atom(), arity()}]) -> none | {[element()], {record, atom()}, prop_map(), [[element()]]}.
extract_record_properties(Space, M, A, T, OwnTypes) ->
    {LeadSp, Rest0} = lists:splitwith(fun is_space/1, T),
    case Rest0 of
        [{atom, _, RecName} = NameTok | AfterName] ->
            %% Modern record: -record name { ... }.
            {SpName, Rest1} = lists:splitwith(fun is_space/1, AfterName),
            case Rest1 of
                [{group, {'{', _} = Open, Fields, Close}, {dot, _} = Dot] ->
                    case extract_record_prop_fields(RecName, Fields, true, OwnTypes) of
                        {_, Props} when map_size(Props) =:= 0 -> none;
                        {NewFields, Props} ->
                            NewForm = Space ++ [M, A | LeadSp] ++ [NameTok | SpName] ++ [{group, Open, NewFields, Close}, Dot],
                            GenForms = build_prop_forms({record, RecName}, Props),
                            {NewForm, {record, RecName}, Props, GenForms}
                    end;
                _ -> none
            end;
        [{group, {'(', _} = POpen, Inside, PClose}, {dot, _} = Dot] ->
            %% Traditional record: -record(name, { ... }).
            {InSp, InRest} = lists:splitwith(fun is_space/1, Inside),
            case InRest of
                [{atom, _, RecName} = NameTok | AfterN] ->
                    {SpC, RestC} = lists:splitwith(fun is_space/1, AfterN),
                    case RestC of
                        [{',', _} = Comma | AfterComma] ->
                            {SpF, RestF} = lists:splitwith(fun is_space/1, AfterComma),
                            case RestF of
                                [{group, {'{', _} = Open, Fields, Close} | Tail] ->
                                    case extract_record_prop_fields(RecName, Fields, false, OwnTypes) of
                                        {_, Props} when map_size(Props) =:= 0 -> none;
                                        {NewFields, Props} ->
                                            NewInside = InSp ++ [NameTok | SpC] ++ [Comma | SpF] ++ [{group, Open, NewFields, Close} | Tail],
                                            NewForm = Space ++ [M, A | LeadSp] ++ [{group, POpen, NewInside, PClose}, Dot],
                                            GenForms = build_prop_forms({record, RecName}, Props),
                                            {NewForm, {record, RecName}, Props, GenForms}
                                    end;
                                _ -> none
                            end;
                        _ -> none
                    end;
                _ -> none
            end;
        _ -> none
    end.

-spec extract_record_prop_fields(atom(), [element()], boolean(), [{atom(), arity()}]) -> {[element()], prop_map()}.
extract_record_prop_fields(RecName, Fields, IsModern, OwnTypes) ->
    case skip(Fields) of
        [] -> {Fields, #{}};
        _ ->
            Items = commas(Fields, []),
            {KeptRev, Props} = lists:foldl(fun(Field, {Acc, PMap}) ->
                case parse_record_prop_field(RecName, Field, IsModern, OwnTypes) of
                    {keep, F1} -> {[F1 | Acc], PMap};
                    {keep_prop, F1, Key, Prop} ->
                        is_map_key(Key, PMap) andalso fail(map_get(at, Prop), "duplicate property ~ts in record ~ts", [atom(Key), atom(RecName)]),
                        {[F1 | Acc], PMap#{Key => Prop}};
                    {drop_prop, Pad, Key, Prop} ->
                        is_map_key(Key, PMap) andalso fail(map_get(at, Prop), "duplicate property ~ts in record ~ts", [atom(Key), atom(RecName)]),
                        case Acc of
                            [] -> {Acc, PMap#{Key => Prop}};
                            [Prev | RestAcc] -> {[Prev ++ Pad | RestAcc], PMap#{Key => Prop}}
                        end
                end
            end, {[], #{}}, Items),
            Kept = lists:reverse(KeptRev),
            NewFields = case Kept of
                [] -> [];
                _ -> lists:append(lists:join([token(',', {1, 1})], Kept))
            end,
            {NewFields, Props}
    end.

-spec parse_record_prop_field(atom(), [element()], boolean(), [{atom(), arity()}]) ->
    {keep, [element()]} | {keep_prop, [element()], atom(), map()} | {drop_prop, [element()], atom(), map()}.
parse_record_prop_field(RecName, Field, IsModern, OwnTypes) ->
    {Sp0, Rest0} = lists:splitwith(fun is_space/1, Field),
    case Rest0 of
        [{atom, _, Key} = NameTok | AfterName] ->
            KeyAt = place(NameTok),
            {Sp1, Rest1} = lists:splitwith(fun is_space/1, AfterName),
            case {IsModern, Rest1} of
                {true, [{'::', _} | AfterColons]} ->
                    %% Computed property in modern record: field :: Type { getter(Self) -> ... }
                    case split_trailing_prop_block(AfterColons) of
                        none ->
                            fail(KeyAt, "computed record property ~ts must define a { getter(Self) -> ... } block", [atom(Key)]);
                        {TypeToks, Block, TrailSp} ->
                            lists:keymember('=', 1, TypeToks) andalso fail(KeyAt, "computed record property ~ts cannot have a default value", [atom(Key)]),
                            {Getters, Setters} = parse_prop_block(Block, computed, Key, KeyAt),
                            Setters !== [] andalso fail(KeyAt, "computed record property ~ts is read-only and cannot define a setter", [atom(Key)]),
                            Getters === [] andalso fail(KeyAt, "computed record property ~ts must define getter(Self) -> ...", [atom(Key)]),
                            NormType = normalize_short_type(strip(TypeToks), OwnTypes),
                            Prop = #{
                                kind => computed,
                                field_type => string:trim(text_of(NormType)),
                                has_getter => true,
                                has_setter => false,
                                getter_fun => prop_fun_name(record, get, RecName, Key),
                                setter_fun => none,
                                setter_raw_fun => none,
                                getter_clauses => Getters,
                                setter_clauses => [],
                                at => KeyAt
                            },
                            {drop_prop, newline_padding(Field) ++ TrailSp, Key, Prop}
                    end;
                {true, [{':', _} = Colon | TypeAndDef]} ->
                    case split_trailing_prop_block(TypeAndDef) of
                        none -> {keep, Field};
                        {BeforeBlock, Block, TrailSp} ->
                            {TypePart, _} = lists:splitwith(E -> element(1, E) !== '=', BeforeBlock),
                            {Getters, Setters} = parse_prop_block(Block, stored, Key, KeyAt),
                            NormType = normalize_short_type(strip(TypePart), OwnTypes),
                            Prop = #{
                                kind => stored,
                                field_type => string:trim(text_of(NormType)),
                                has_getter => Getters !== [],
                                has_setter => Setters !== [],
                                getter_fun => prop_fun_name(record, get, RecName, Key),
                                setter_fun => prop_fun_name(record, set, RecName, Key),
                                setter_raw_fun => prop_fun_name(record, set_raw, RecName, Key),
                                getter_clauses => Getters,
                                setter_clauses => Setters,
                                at => KeyAt
                            },
                            CleanField = Sp0 ++ [NameTok | Sp1] ++ [Colon | BeforeBlock] ++ newline_padding([Block]) ++ TrailSp,
                            {keep_prop, CleanField, Key, Prop}
                    end;
                {false, _} ->
                    case split_trailing_prop_block(Rest1) of
                        none -> {keep, Field};
                        {BeforeBlock, Block, TrailSp} ->
                            TypeStr = case lists:splitwith(E -> element(1, E) !== '::', BeforeBlock) of
                                {_, [{'::', _} | TPart]} -> string:trim(text_of(rewrite_type_expr(strip(TPart), OwnTypes)));
                                _ -> "any()"
                            end,
                            {Getters, Setters} = parse_prop_block(Block, stored, Key, KeyAt),
                            Prop = #{
                                kind => stored,
                                field_type => TypeStr,
                                has_getter => Getters !== [],
                                has_setter => Setters !== [],
                                getter_fun => prop_fun_name(record, get, RecName, Key),
                                setter_fun => prop_fun_name(record, set, RecName, Key),
                                setter_raw_fun => prop_fun_name(record, set_raw, RecName, Key),
                                getter_clauses => Getters,
                                setter_clauses => Setters,
                                at => KeyAt
                            },
                            CleanField = Sp0 ++ [NameTok | Sp1] ++ BeforeBlock ++ newline_padding([Block]) ++ TrailSp,
                            {keep_prop, CleanField, Key, Prop}
                    end;
                _ -> {keep, Field}
            end;
        _ -> {keep, Field}
    end.

-spec parse_prop_block(element(), stored | computed, atom() | binary(), place()) -> {[[element()]], [[element()]]}.
parse_prop_block({group, {'{', _}, Inside, _}, _Kind, Key, At) ->
    case skip(Inside) of
        [] -> fail(At, "property block for ~ts cannot be empty: define getter/1 and/or setter/2", [prop_key_str(Key)]);
        _ ->
            Clauses = split_semi(Inside, [], []),
            {GettersRev, SettersRev} = lists:foldl(fun(C, {Gs, Ss}) ->
                case strip(C) of
                    [] -> {Gs, Ss};
                    [{atom, _, getter} = H, {group, {'(', _}, Args, _} | Rest] ->
                        Arity = count(Args),
                        Arity =:= 1 orelse fail(place(H), "getter for ~ts must have arity 1, got ~w", [prop_key_str(Key), Arity]),
                        lists:keymember('->', 1, Rest) orelse fail(place(H), "getter clause for ~ts is missing ->", [prop_key_str(Key)]),
                        {[C | Gs], Ss};
                    [{atom, _, setter} = H, {group, {'(', _}, Args, _} | Rest] ->
                        Arity = count(Args),
                        Arity =:= 2 orelse fail(place(H), "setter for ~ts must have arity 2 (OldValue, NewValue), got ~w", [prop_key_str(Key), Arity]),
                        lists:keymember('->', 1, Rest) orelse fail(place(H), "setter clause for ~ts is missing ->", [prop_key_str(Key)]),
                        {Gs, [C | Ss]};
                    [{atom, _, Other} = H | _] ->
                        fail(place(H), "invalid property hook ~ts in ~ts: expected getter/1 or setter/2", [atom(Other), prop_key_str(Key)]);
                    [Tok | _] ->
                        fail(place(Tok), "invalid clause in property block for ~ts: expected getter(Value) -> ... or setter(Old, New) -> ...", [prop_key_str(Key)])
                end
            end, {[], []}, Clauses),
            {lists:reverse(GettersRev), lists:reverse(SettersRev)}
    end.

-spec split_semi([element()], [element()], [[element()]]) -> [[element()]].
split_semi([{';', _} | T], Cur, Acc) -> split_semi(T, [], [lists:reverse(Cur) | Acc]);
split_semi([E | T], Cur, Acc) -> split_semi(T, [E | Cur], Acc);
split_semi([], Cur, Acc) -> lists:reverse([lists:reverse(Cur) | Acc]).

-spec check_computed_cycles(prop_owner(), prop_map()) -> ok.
check_computed_cycles(_Owner, Props) ->
    ComputedKeys = [K || {K, #{kind := computed}} <- maps:to_list(Props)],
    DepsMap = maps:from_list([{K, computed_deps(map_get(getter_clauses, map_get(K, Props)), ComputedKeys)} || K <- ComputedKeys]),
    lists:foreach(fun(K) ->
        dfs_cycle(K, DepsMap, [K], map_get(at, map_get(K, Props)))
    end, ComputedKeys),
    ok.

-spec computed_deps([[element()]], [atom() | binary()]) -> [atom() | binary()].
computed_deps(Clauses, ComputedKeys) ->
    lists:usort(lists:append([clause_self_refs(C, ComputedKeys) || C <- Clauses])).

-spec clause_self_refs([element()], [atom() | binary()]) -> [atom() | binary()].
clause_self_refs(Clause, ComputedKeys) ->
    case strip(Clause) of
        [{atom, _, getter}, {group, {'(', _}, Args, _} | Rest] ->
            case strip(Args) of
                [{var, _, SelfVar}] when SelfVar !== '_' ->
                    collect_var_field_refs(Rest, SelfVar, ComputedKeys);
                _ -> []
            end;
        _ -> []
    end.

-spec collect_var_field_refs([element()], atom(), [atom() | binary()]) -> [atom() | binary()].
collect_var_field_refs([{var, _, V}, {'.', _}, {atom, _, Field} | T], V, Keys) ->
    [Field || Field in Keys] ++ collect_var_field_refs(T, V, Keys);
collect_var_field_refs([{var, _, V}, {'?', _}, {'.', _}, {atom, _, Field} | T], V, Keys) ->
    [Field || Field in Keys] ++ collect_var_field_refs(T, V, Keys);
collect_var_field_refs([{var, _, V}, {'.', _}, {string, _, Str} | T], V, Keys) ->
    B = unicode:characters_to_binary(Str),
    [B || B in Keys] ++ collect_var_field_refs(T, V, Keys);
collect_var_field_refs([{group, _, Inside, _} | T], V, Keys) ->
    collect_var_field_refs(Inside, V, Keys) ++ collect_var_field_refs(T, V, Keys);
collect_var_field_refs([_ | T], V, Keys) -> collect_var_field_refs(T, V, Keys);
collect_var_field_refs([], _, _) -> [].

-spec dfs_cycle(prop_key(), #{prop_key() => [prop_key()]}, [prop_key()], place()) -> ok.
dfs_cycle(Node, DepsMap, Path, At) ->
    lists:foreach(fun(Next) ->
        case lists:member(Next, Path) of
            true ->
                Cycle = lists:reverse([Next | lists:takewhile(fun(X) -> X =/= Next end, Path)]) ++ [Next],
                CycleStr = lists:join(" -> ", [prop_key_str(X) || X <- [Next | tl(Cycle)]]),
                fail(At, "cyclic computed property dependency: ~ts", [CycleStr]);
            false ->
                dfs_cycle(Next, DepsMap, [Next | Path], At)
        end
    end, maps:get(Node, DepsMap, [])),
    ok.

-spec build_prop_forms(prop_owner(), prop_map()) -> [[element()]].
build_prop_forms(Owner, Props) ->
    SelfTypeStr = case Owner of
        {type, TN} -> str([atom(TN), "()"]);
        {record, RN} -> str(["#", atom(RN), "{}"])
    end,
    lists:append([build_one_prop_forms(SelfTypeStr, Prop) || Prop <- maps:values(Props)]).

-spec build_one_prop_forms(erlang:string(), map()) -> [[element()]].
build_one_prop_forms(SelfTypeStr, #{kind := Kind, field_type := FT, has_getter := HG, has_setter := HS,
        getter_fun := GF, setter_raw_fun := SRF, getter_clauses := GCs, setter_clauses := SCs, at := At}) ->
    GForms = case HG of
        true ->
            ArgType = Kind === computed ? SelfTypeStr : FT,
            GSpec = parse_synth_form(str(["-spec ", atom(GF), "(", ArgType, ") -> ", FT, ".\n"]), At),
            GFun = rename_prop_clauses(GCs, GF, At),
            GSpec ++ [GFun];
        false -> []
    end,
    SForms = case HS of
        true ->
            %% NewValue gets the declared FieldType statically (e.g. string() -> .trim() works!),
            %% while OldValue is any() (may be undefined on initialization).
            SSpec = parse_synth_form(str(["-spec ", atom(SRF), "(any(), ", FT, ") -> any().\n"]), At),
            SFun = rename_prop_clauses(SCs, SRF, At),
            SSpec ++ [SFun];
        false -> []
    end,
    GForms ++ SForms.

-spec parse_synth_form(erlang:string(), place()) -> [[element()]].
parse_synth_form(Text, _At) ->
    case scan(Text) of
        {ok, Tokens} -> [tree(F) || F <- forms(Tokens, [])];
        _ -> []
    end.

-spec rename_prop_clauses([[element()]], atom(), place()) -> [element()].
rename_prop_clauses(Clauses, FunName, At) ->
    NameTok = {atom, erl_anno:set_text(str(atom(FunName)), erl_anno:new(At)), FunName},
    Renamed = [begin
        {Sp, [_OldName | Rest]} = lists:splitwith(fun is_space/1, C),
        Sp ++ [NameTok | Rest]
    end || C <- Clauses],
    lists:append(lists:join([token(';', At), space()], Renamed)) ++ [{dot, erl_anno:set_text([$., $\n], erl_anno:new(At))}].

-spec fun_type_form([element()], [{atom(), arity()}]) -> [element()].
fun_type_form(Form, OwnTypes) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{'-', _} = M, {atom, _, K} = A | T] when K in [type, opaque] ->
            case skip(T) of
                [{atom, _, _} = NameTok | AfterName] ->
                    {SpName, RestName} = lists:splitwith(fun is_space/1, AfterName),
                    case RestName of
                        [{'::', _} = Colons | RHS] ->
                            %% Modern parenthesis-free -type name :: ... (#180)
                            At = place(NameTok),
                            LeadSp = lists:takewhile(fun is_space/1, T),
                            {Base, WherePart} = split_type_where(lists:droplast(RHS)),
                            Dot = lists:last(RHS),
                            NormBase = normalize_short_type(Base, OwnTypes, true),
                            Space ++ [M, A | LeadSp] ++ [NameTok, {group, token('(', At), [], token(')', At)} | SpName]
                                ++ [Colons | NormBase] ++ WherePart ++ [Dot];
                        _ ->
                            case lists:splitwith(E -> element(1, E) !== '::', T) of
                                {Head, [Colons | RHS]} -> Space ++ [M, A | Head] ++ [Colons | rewrite_type_expr(RHS, OwnTypes)];
                                _ -> Form
                            end
                    end;
                _ ->
                    case lists:splitwith(E -> element(1, E) !== '::', T) of
                        {Head, [Colons | RHS]} -> Space ++ [M, A | Head] ++ [Colons | rewrite_type_expr(RHS, OwnTypes)];
                        _ -> Form
                    end
            end;
        [{'-', _} = M, {atom, _, K} = A | T] when K in [spec, callback] ->
            Space ++ [M, A | rewrite_spec_clauses(T, OwnTypes)];
        [{'-', _} = M, {atom, _, record} = A | T] ->
            case skip(T) of
                [{atom, _, _} = NameTok | AfterName] ->
                    case skip(AfterName) of
                        [{group, {'{', _} = BOpen, Fields, BClose}, {dot, _} = Dot] ->
                            At = place(NameTok),
                            Fields1 = rewrite_modern_record_fields(Fields, OwnTypes, At),
                            Inner = [NameTok, token(',', At), space(), {group, BOpen, Fields1, BClose}],
                            Space ++ [M, A, {group, token('(', At), Inner, token(')', At)}, Dot];
                        _ -> Space ++ [M, A | rewrite_record_types(T, OwnTypes)]
                    end;
                _ -> Space ++ [M, A | rewrite_record_types(T, OwnTypes)]
            end;
        _ -> Form
    end.

-spec rewrite_spec_clauses([element()], [{atom(), arity()}]) -> [element()].
rewrite_spec_clauses(Es, OwnTypes) ->
    {Prefix, Rest} = lists:splitwith(E -> not is_group(E, '('), Es),
    case Rest of
        [{group, Open, Params, Close} | After] ->
            Params1 = rewrite_type_expr(Params, OwnTypes),
            {RetAndRest, More} = lists:splitwith(E -> element(1, E) !== ';', After),
            Ret1 = rewrite_type_expr(RetAndRest, OwnTypes),
            case More of
                [Semi | T] -> Prefix ++ [{group, Open, Params1, Close} | Ret1] ++ [Semi | rewrite_spec_clauses(T, OwnTypes)];
                [] -> Prefix ++ [{group, Open, Params1, Close} | Ret1]
            end;
        _ -> Es
    end.

-spec rewrite_record_types([element()], [{atom(), arity()}]) -> [element()].
rewrite_record_types([{group, Open, Inside, Close} | T], OwnTypes) ->
    [{group, Open, rewrite_type_expr(Inside, OwnTypes), Close} | rewrite_record_types(T, OwnTypes)];
rewrite_record_types([E | T], OwnTypes) -> [E | rewrite_record_types(T, OwnTypes)];
rewrite_record_types([], _) -> [].

%% Modern record field syntax (#175):
%%   field: Type = Default  ->  field = Default :: Type'
%%   field: Type            ->  field :: Type'
%%   field = Default :: T   ->  field = Default :: T'
-spec rewrite_modern_record_fields([element()], [{atom(), arity()}], place()) -> [element()].
rewrite_modern_record_fields(Fields, OwnTypes, At) ->
    case skip(Fields) of
        [] -> Fields;
        _ ->
            Items = [rewrite_modern_record_field(F, OwnTypes) || F <- commas(Fields, [])],
            lists:append(lists:join([token(',', At)], Items))
    end.

-spec rewrite_modern_record_field([element()], [{atom(), arity()}]) -> [element()].
rewrite_modern_record_field(Field, OwnTypes) ->
    {Sp0, Rest0} = lists:splitwith(fun is_space/1, Field),
    case Rest0 of
        [{atom, _, _} = Name | AfterName] ->
            {Sp1, Rest1} = lists:splitwith(fun is_space/1, AfterName),
            case Rest1 of
                [{':', CAt} | TypeAndMaybeDefault] ->
                    At = erl_scan:location({':', CAt}),
                    {TypePart, DefaultPart} = lists:splitwith(E -> element(1, E) !== '=', TypeAndMaybeDefault),
                    skip(TypePart) !== [] orelse fail(At, "a field type is missing after :", []),
                    NormType = normalize_short_type(strip(TypePart), OwnTypes),
                    case DefaultPart of
                        [{'=', _} = Eq | DefExpr] ->
                            skip(DefExpr) !== [] orelse fail(place(Eq), "a default value is missing after =", []),
                            {DefTrailRev, DefCoreRev} = lists:splitwith(fun is_space/1, DefExpr.reverse()),
                            Sp0 ++ [Name, space(), Eq, space()] ++ strip(DefCoreRev.reverse())
                                ++ [space(), token('::', At), space()] ++ NormType ++ DefTrailRev.reverse();
                        [] ->
                            {TrailRev, _} = lists:splitwith(fun is_space/1, TypePart.reverse()),
                            Sp0 ++ [Name | Sp1] ++ [space(), token('::', At), space()] ++ NormType ++ TrailRev.reverse()
                    end;
                _ -> rewrite_type_expr(Field, OwnTypes)
            end;
        _ -> rewrite_type_expr(Field, OwnTypes)
    end.

-spec rewrite_type_expr([element()], [{atom(), arity()}]) -> [element()].
rewrite_type_expr(Es, OwnTypes) -> rewrite_type_expr(Es, none, OwnTypes).

-spec rewrite_type_expr([element()], Prev :: atom(), [{atom(), arity()}]) -> [element()].
rewrite_type_expr([], _, _) -> [];
rewrite_type_expr([{'fun', _} = Fun | T], _, OwnTypes) ->
    {Sp, T1} = lists:splitwith(fun is_space/1, T),
    case T1 of
        [{group, {'(', _} = Open, Inside, Close} | T2] ->
            Inside1 = case skip(Inside) of
                [{group, {'(', _} = POpen, PIn, PClose} | AfterP] ->
                    {SpP, AfterP1} = lists:splitwith(fun is_space/1, AfterP),
                    case AfterP1 of
                        [{'->', _} = Arrow | Ret] ->
                            LeadingSp = lists:takewhile(fun is_space/1, Inside),
                            LeadingSp ++ [{group, POpen, rewrite_type_expr(PIn, none, OwnTypes), PClose} | SpP] ++ [Arrow | rewrite_type_expr(Ret, none, OwnTypes)];
                        _ -> rewrite_type_expr(Inside, none, OwnTypes)
                    end;
                _ -> rewrite_type_expr(Inside, none, OwnTypes)
            end,
            [Fun | Sp] ++ [{group, Open, Inside1, Close} | rewrite_type_expr(T2, group, OwnTypes)];
        _ -> [Fun | rewrite_type_expr(T, 'fun', OwnTypes)]
    end;
rewrite_type_expr([{group, {'(', _} = Open, Params, Close} | T], Prev, OwnTypes) when Prev !== atom, Prev !== var ->
    {Sp, T1} = lists:splitwith(fun is_space/1, T),
    case T1 of
        [{'->', _} = Arrow | T2] ->
            {Ret, Rest} = split_fun_return(T2, []),
            skip(Ret) !== [] orelse fail(place(Arrow), "a function type needs a return type after ->", []),
            At = place(Open),
            Params1 = case skip(Params) of
                [] -> Params;
                _ -> lists:append(lists:join([token(',', At)], [rewrite_fun_param(P, OwnTypes) || P <- commas(Params, [])]))
            end,
            Ret1 = normalize_short_type(Ret, OwnTypes),
            FunGroup = {group, token('(', At), [{group, Open, Params1, Close} | Sp] ++ [Arrow | Ret1], token(')', At)},
            [token('fun', At), FunGroup | rewrite_type_expr(Rest, group, OwnTypes)];
        _ ->
            [{group, Open, rewrite_type_expr(Params, none, OwnTypes), Close} | rewrite_type_expr(T, group, OwnTypes)]
    end;
rewrite_type_expr([{group, Open, Inside, Close} | T], _, OwnTypes) ->
    [{group, Open, rewrite_type_expr(Inside, none, OwnTypes), Close} | rewrite_type_expr(T, group, OwnTypes)];
%% mod:t is a type wherever it is, and never an atom.
rewrite_type_expr([{atom, _, _} = M, {':', _} = C, {atom, _, _} = N | T], Prev, OwnTypes) when Prev !== ':' ->
    case skip(T) of
        [{group, {'(', _}, _, _} | _] -> [M, C, N | rewrite_type_expr(T, atom, OwnTypes)];
        _ -> At = place(N), [M, C, N, {group, token('(', At), [], token(')', At)} | rewrite_type_expr(T, group, OwnTypes)]
    end;
rewrite_type_expr([E | T], Prev, OwnTypes) ->
    NextPrev = is_space(E) ? Prev : element(1, E),
    [E | rewrite_type_expr(T, NextPrev, OwnTypes)].

-spec split_fun_return([element()], [element()]) -> {[element()], [element()]}.
split_fun_return([], Acc) -> {Acc.reverse(), []};
split_fun_return([{K, _} | _] = Es, Acc) when K in [',', ';', dot, 'when'] -> {Acc.reverse(), Es};
split_fun_return([{atom, _, where} = E | T] = Es, Acc) ->
    IsRefine = skip(Acc) !== [] andalso case skip(T) of
        [] -> false;
        [{K, _} | _] when K in ['|', ',', ';', dot, ')', ']', '}'] -> false;
        [{group, {'(', _}, _, _} | _] -> false;
        _ -> true
    end,
    case IsRefine of
        true -> {Acc.reverse(), Es};
        false -> split_fun_return(T, [E | Acc])
    end;
split_fun_return([E | T], Acc) -> split_fun_return(T, [E | Acc]).

-spec rewrite_fun_param([element()], [{atom(), arity()}]) -> [element()].
rewrite_fun_param(P, OwnTypes) ->
    {Sp0, Rest0} = lists:splitwith(fun is_space/1, P),
    case Rest0 of
        [{var, _, _} = V | AfterV] ->
            {Sp1, Rest1} = lists:splitwith(fun is_space/1, AfterV),
            case Rest1 of
                [{':', At} | TypeEs] ->
                    skip(TypeEs) !== [] orelse fail(erl_scan:location({':', At}), "a parameter type is missing after :", []),
                    Pad = Sp1 === [] ? [space()] : Sp1,
                    Sp0 ++ [V | Pad] ++ [token('::', erl_scan:location({':', At})) | normalize_short_type(TypeEs, OwnTypes)];
                [{'::', _} = Colons | TypeEs] ->
                    Sp0 ++ [V | Sp1] ++ [Colons | normalize_short_type(TypeEs, OwnTypes)];
                _ -> normalize_short_type(P, OwnTypes)
            end;
        _ -> normalize_short_type(P, OwnTypes)
    end.

-spec split_type_where([element()]) -> {[element()], [element()]}.
split_type_where(Es) -> split_type_where(Es, []).

-spec split_type_where([element()], [element()]) -> {[element()], [element()]}.
split_type_where([], Acc) -> {Acc.reverse(), []};
split_type_where([{atom, _, where} = E | T] = Es, Acc) ->
    IsRefine = skip(Acc) !== [] andalso case skip(T) of
        [] -> false;
        [{K, _} | _] when K in ['|', ',', ';', dot, ')', ']', '}'] -> false;
        [{group, {'(', _}, _, _} | _] -> false;
        _ -> true
    end,
    case IsRefine of
        true -> {Acc.reverse(), Es};
        false -> split_type_where(T, [E | Acc])
    end;
split_type_where([E | T], Acc) -> split_type_where(T, [E | Acc]).

-spec normalize_short_type([element()], [{atom(), arity()}]) -> [element()].
normalize_short_type(Es, OwnTypes) ->
    normalize_short_type(Es, OwnTypes, false).

-spec normalize_short_type([element()], [{atom(), arity()}], Strict :: boolean()) -> [element()].
normalize_short_type(Es, OwnTypes, Strict) ->
    normalize_short_toks(rewrite_type_expr(Es, none, OwnTypes), none, OwnTypes, Strict).

-spec is_quoted_atom(element()) -> boolean().
is_quoted_atom(Tok) ->
    case erl_scan:text(Tok) of
        [$' | _] -> true;
        _ -> false
    end.

-spec normalize_short_toks([element()], Prev :: atom(), [{atom(), arity()}], Strict :: boolean()) -> [element()].
normalize_short_toks([], _, _, _) -> [];
normalize_short_toks([{var, _, _} = V | Rest], _, OwnTypes, Strict) ->
    {Sp, Rest1} = lists:splitwith(fun is_space/1, Rest),
    case Rest1 of
        [{':', At} | T] ->
            Pad = Sp === [] ? [space()] : Sp,
            [V | Pad] ++ [token('::', erl_scan:location({':', At})) | normalize_short_toks(T, '::', OwnTypes, Strict)];
        _ -> [V | normalize_short_toks(Rest, var, OwnTypes, Strict)]
    end;
normalize_short_toks([{atom, _, _} = M, {':', _} = C, {atom, _, _} = T | Rest], Prev, OwnTypes, Strict) when Prev !== ':' ->
    case skip(Rest) of
        [{group, {'(', _}, _, _} | _] -> [M, C, T | normalize_short_toks(Rest, atom, OwnTypes, Strict)];
        _ ->
            At = place(T),
            [M, C, T, {group, token('(', At), [], token(')', At)} | normalize_short_toks(Rest, group, OwnTypes, Strict)]
    end;
normalize_short_toks([{atom, _, A} = Tok | Rest], Prev, OwnTypes, Strict) when Prev !== ':', Prev !== '#', Prev !== '.' ->
    Next = skip(Rest),
    IsCall = case Next of [{group, {'(', _}, _, _} | _] -> true; _ -> false end,
    %% #{atom => T} has the key atom, but the names in a union, as binary | atom => T, are types.
    IsMapKey = Prev =/= '|' andalso case Next of [{K, _} | _] when K in ['=>', ':='] -> true; _ -> false end,
    case IsCall orelse is_quoted_atom(Tok) of
        true -> [Tok | normalize_short_toks(Rest, atom, OwnTypes, Strict)];
        false ->
            IsKnown0 = (not IsMapKey) andalso (lists:member(A, ?BUILTIN_TYPES) orelse lists:member({A, 0}, OwnTypes)),
            case IsKnown0 of
                true ->
                    At = place(Tok),
                    [Tok, {group, token('(', At), [], token(')', At)} | normalize_short_toks(Rest, group, OwnTypes, Strict)];
                false ->
                    case lists:keyfind(A, 1, OwnTypes) of
                        {A, Arity} when Arity > 0 ->
                            fail(place(Tok), "type ~ts/~w expects ~w type argument(s)", [atom(A), Arity, Arity]);
                        _ when Strict, not IsMapKey ->
                            case lists:member(A, ?PRELUDE_ATOMS) of
                                true -> [Tok | normalize_short_toks(Rest, atom, OwnTypes, Strict)];
                                false -> fail(place(Tok), "unknown type or undeclared atom '~ts': declare it with -enum, quote it as '~ts', or define -type ~ts", [atom(A), atom(A), atom(A)])
                            end;
                        _ ->
                            [Tok | normalize_short_toks(Rest, atom, OwnTypes, Strict)]
                    end
            end
    end;
normalize_short_toks([{group, Open, Inside, Close} | T], _, OwnTypes, Strict) ->
    [{group, Open, normalize_short_toks(Inside, none, OwnTypes, Strict), Close} | normalize_short_toks(T, group, OwnTypes, Strict)];
normalize_short_toks([E | T], Prev, OwnTypes, Strict) ->
    NextPrev = is_space(E) ? Prev : element(1, E),
    [E | normalize_short_toks(T, NextPrev, OwnTypes, Strict)].

%% -------------------------------------------------------------------
%% The -type of Erlang, and the arguments of a -spec
%% -------------------------------------------------------------------

%% What the predicate says in the language of the types: 1..65535. If it can not be said, it is the base.
-spec erlang_type([element()]) -> [element()].
erlang_type(Form) ->
    case type_form(Form) of
        {Head, N, Vars, Base, {At, _} = Where, Dot} ->
            case where_uses_vars(Vars, Where) of
                true ->
                    Lost = lines(text_of(element(2, Where))),
                    underscore_type_vars(Head, Vars) ++ strip_end(Base) ++ [{raw, lists:duplicate(Lost, $\n)}, Dot];
                false ->
                    T = {named, self, N, [any || _ <- Vars]},
                    {S, {P, _, _}} = meaning(T),
                    New = case narrow(S, P) of
                        none -> fail(At, "no value is a ~ts: its predicate is never true", [show(T)]);
                        same -> strip_end(Base);
                        Text -> [{raw, [" ", Text]}]
                    end,
                    Lost = lines(text_of(Base)) - lines(text_of(New)) + lines(text_of(element(2, Where))),
                    Head ++ New ++ [{raw, lists:duplicate(Lost, $\n)}, Dot]
            end;
        _ -> Form
    end.

-spec narrow(shape(), expr()) -> none | same | erlang:string().
narrow(Base, P) ->
    Parts = conjunction(P),
    Values = [Vs || E <- Parts, Vs <- [values(E)], Vs !== none],
    case {Values, interval(Base, 20)} of
        {[Vs | _], _} ->
            {E, _, _} = test(Base, ?VALUE, any),
            case [V || V <- lists:usort(Vs), is_true(also(E, P), V)] of [] -> none; Vs1 -> str(lists:join(" | ", [show({value, V}) || V <- Vs1])) end;
        {_, {A, B}} ->
            Limits = [L || E <- Parts, L <- limits(E)],
            case {lists:max([A | [V || {low, V} <- Limits]]), lists:min([B | [V || {high, V} <- Limits]])} of
                {A, B} -> same;
                {A1, B1} when is_integer(A1), B1 < A1 -> none;
                {A1, B1} when is_integer(A1), is_integer(B1) -> show({range, A1, B1});
                {A1, _} when is_integer(A1), A1 >= 0 -> A1 > 0 ? "pos_integer()" : "non_neg_integer()";
                {_, B1} when is_integer(B1), B1 < 0 -> "neg_integer()";
                _ -> same
            end;
        _ -> same
    end.

-spec conjunction(expr()) -> [expr()].
conjunction({op, _, 'andalso', A, B}) -> conjunction(A) ++ conjunction(B);
conjunction(E) -> [E].

%% The values of Value =:= a orelse Value =:= b.
-spec values(expr()) -> none | [atom() | integer()].
values({op, _, 'orelse', A, B}) ->
    case {values(A), values(B)} of {L1, L2} when is_list(L1), is_list(L2) -> L1 ++ L2; _ -> none end;
values({op, _, '=:=', {var, _, 'Value'}, {K, _, V}}) when K in [atom, integer, char] -> [V];
values(_) -> none.

-spec limits(expr()) -> [{low | high, integer()}].
limits({op, _, Op, {var, _, 'Value'}, E}) ->
    case {Op, try integer_of(E) catch _:_ -> none end} of
        {'>=', N} when is_integer(N) -> [{low, N}];
        {'>', N} when is_integer(N) -> [{low, N + 1}];
        {'=<', N} when is_integer(N) -> [{high, N}];
        {'<', N} when is_integer(N) -> [{high, N - 1}];
        _ -> []
    end;
limits(_) -> [].

%% An atom is more than any number, and so infinity is the end; and minus infinity is a tuple of the other sign: see lists:max/1.
-spec interval(shape(), Left :: integer()) -> none | {integer() | float(), integer() | atom()}.
interval({range, A, B}, _) -> {A, B};
interval({basic, integer}, _) -> {-1.0e300, infinity};
interval({basic, pos_integer}, _) -> {1, infinity};
interval({basic, non_neg_integer}, _) -> {0, infinity};
interval({basic, neg_integer}, _) -> {-1.0e300, -1};
interval({named, _, _, _} = T, N) when N > 0 ->
    case meaning(T) of
        {S, none} -> interval(S, N - 1);
        {S, {P, _, _}} ->
            case interval(S, N - 1) of
                none -> none;
                {A, B} -> Limits = [L || E <- conjunction(P), L <- limits(E)], {lists:max([A | [V || {low, V} <- Limits]]), lists:min([B | [V || {high, V} <- Limits]])}
            end
    end;
interval(_, _) -> none.

%% The value of a predicate, that has only what a guard has.
-spec is_true(expr(), ks_val()) -> boolean().
is_true(E, _) when is_boolean(E) -> E;
is_true(E, V) -> try erl_eval:expr(E, #{'Value' => V}) of {value, R, _} -> R === true catch _:_ -> false end.

%% Whether a module may have a type with where. Of the installation, only those of Kylix.
-spec may_refine(module() | self) -> boolean().
may_refine(self) -> memory({refines, self}, fun() -> memory(own, fun() -> [] end).any(F -> case type_form(F) of {_, _, _, Base, Where, _} -> Where !== none orelse has_refined_builtin(Base); _ -> false end) end);
may_refine(M) ->
    memory({refines, M}, fun() ->
        case code:which(M) of
            Path when is_list(Path), Path !== [] ->
                not lists:prefix(code:lib_dir(), Path) orelse string:find(Path, "/kylix-") !== nomatch;
            _ -> only_ks(files_of(M, memory(dir, fun() -> "." end))) !== []
        end
    end).

%% A specification without a name of such a module is not read.
-spec may_be_refined([element()]) -> boolean().
may_be_refined([{atom, _, M}, {':', _}, {atom, _, _} | T]) -> may_refine(M) orelse may_be_refined(T);
may_be_refined([{atom, _, N}, {group, {'(', _}, [], _} | _]) when N === json; N === string -> true;
may_be_refined([{group, _, Inside, _} | T]) -> may_be_refined(Inside) orelse may_be_refined(T);
may_be_refined([_ | T]) -> may_be_refined(T);
may_be_refined([]) -> false.

%% json() or string(), that is not qualified by a module.
-spec has_refined_builtin([element()]) -> boolean().
has_refined_builtin([{':', _}, {atom, _, _} | T]) -> has_refined_builtin(T);
has_refined_builtin([{atom, _, N}, {group, {'(', _}, [], _} | _]) when N === json; N === string -> true;
has_refined_builtin([{group, _, Inside, _} | T]) -> has_refined_builtin(Inside) orelse has_refined_builtin(T);
has_refined_builtin([_ | T]) -> has_refined_builtin(T);
has_refined_builtin([]) -> false.

%% The arguments and the result of each function whose specification has a type with where: none is one without it.
-spec contracts([[element()]], Results :: boolean()) -> #{{atom(), arity()} => {[none | shape()], none | shape()}}.
contracts(Forms, Results) ->
    maps:from_list([C || F <- Forms, {spec, _, T} <- [is_spec(F)], may_refine(self) orelse may_be_refined(T), C <- contract_of(text_of(lists:droplast(F)), Results, self)]).

-spec is_spec([element()]) -> none | {spec, element(), [element()]}.
is_spec(Form) -> case skip(Form) of [{'-', _}, {atom, _, spec} = A | T] -> {spec, A, T}; _ -> none end.

-spec contract_of(erlang:string(), boolean(), module() | self) -> [{{atom(), arity()}, {[none | shape()], none | shape()}}].
contract_of(Text, Results, M) ->
    maybe
        {ok, Tokens, _} ?= erl_scan:string(str([Text, "."])),
        {ok, {attribute, _, spec, {FA, Clauses}}} ?= erl_parse:parse_form(Tokens),
        Shapes = [clause_shapes(C, M) || C <- Clauses],
        Args = [one_of(Ts) || Ts <- columns([As || {As, _} <- Shapes])],
        Result = Results ? one_of([R || {_, R} <- Shapes]) : none,
        true ?= [T || T <- [Result | Args], T !== none] !== [],
        [{case FA of {_, F, A} -> {F, A}; _ -> FA end, {Args, Result}}]
    else
        _ -> []
    end.

-spec columns([[T]]) -> [[T]].
columns([[] | _]) -> [];
columns(Rows) -> [[hd(R) || R <- Rows] | columns([tl(R) || R <- Rows])].

-spec one_of([shape()]) -> none | shape().
one_of(Ts) -> T = case lists:usort(Ts) of [One] -> One; Many -> {union, Many} end, is_refined(T) ? T : none.

-spec clause_shapes(tuple(), module() | self) -> {[shape()], shape()}.
clause_shapes({type, _, bounded_fun, [F, Constraints]}, M) ->
    Types = [{V, T} || {type, _, constraint, [{atom, _, is_subtype}, [{var, _, V}, T]]} <- Constraints],
    Vars = lists:foldl(fun(_, Known) -> #{V => case top_type(T) of true -> {typevar, V}; false -> shaped(T, {M, Known}) end || {V, T} <- Types} end, #{}, [1, 2, 3]),
    clause_shapes(F, M, Vars);
clause_shapes(F, M) -> clause_shapes(F, M, #{}).

-spec top_type(tuple()) -> boolean().
top_type({type, _, T, []}) -> T in [any, term, dynamic];
top_type(_) -> false.

-spec clause_shapes(tuple(), module() | self, #{atom() => shape()}) -> {[shape()], shape()}.
clause_shapes({type, _, 'fun', [{type, _, product, As}, R]}, M, Vars) -> {[shaped(A, {M, Vars}) || A <- As], shaped(R, {M, Vars})}.

%% -------------------------------------------------------------------
%% f(#{a => 1}) where the specification of f asks for json()
%%
%% What is seen here to be a map or a list becomes X as json(): it is written
%% there, or a variable of the same function has it. It is the same with the
%% last expression of a function that gives json(). A text never is, for no one
%% can say if it is JSON already.
%% -------------------------------------------------------------------

-type asked() :: #{{atom(), arity()} => {Args :: [boolean()], Result :: boolean()}}.

-spec into_json([[element()]]) -> [[element()]].
into_json(Forms) ->
    Own = asked(Forms, self),
    Clauses = fun(F) -> case skip(F) of [{atom, _, N}, {group, {'(', _}, Args, _} | _] -> json_clauses(F, maps:get({N, count(Args)}, Own, {[], false}), Own); _ -> F end end,
    %% With another json() here, there is no way to say this one.
    [F || F <- Forms, {{json, 0}, _} <- own_types(F)] === [] ? lists:map(Clauses, Forms) : Forms.

%% The functions whose specification has json() as an argument or as the result.
-spec asked([[element()]], module() | self) -> asked().
asked(Forms, M) ->
    Is = fun(T) -> T !== none andalso real(T) === {basic, json} end,
    maps:from_list([{FA, {lists:map(Is, Args), Is(Result)}} || F <- Forms, {spec, _, T} <- [is_spec(F)], M !== self orelse may_refine(self) orelse may_be_refined(T),
        {FA, {Args, Result}} <- contract_of(text_of(lists:droplast(F)), true, M), lists:any(Is, [Result | Args])]).

-spec asked_of(module()) -> asked().
asked_of(M) ->
    memory({asked, M}, fun() ->
        case only_ks(files_of(M, memory(dir, fun() -> "." end))) of
            [File | _] -> asked(source(File), M);
            [] -> #{}
        end
    end).

-spec json_clauses([element()], {[boolean()], boolean()}, asked()) -> [element()].
json_clauses(Es, {_, Result} = Mine, Own) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | T]} ->
            {Body, Rest} = lists:splitwith(E -> element(1, E) !== ';' andalso element(1, E) !== dot, T),
            Parts = commas(Body, []),
            Known = lists:foldl(fun(P, Vs) ->
                case not_spaces(P) of
                    [{var, _, V}, {'=', _} | X] -> is_known(X, Vs) ? [V | Vs] : Vs;
                    _ -> Vs
                end
            end, [], Parts),
            {Before, Last} = lists:split(length(Body) - length(lists:last(Parts)), Body),
            Last1 = Result andalso is_known(not_spaces(Last), Known) ? as_json(Last) : json_calls(Last, none, Known, Own),
            Head ++ [Arrow | json_calls(Before, none, Known, Own)] ++ Last1 ++ json_clauses(Rest, Mine, Own);
        _ -> Es
    end.

-spec not_spaces([element()]) -> [element()].
not_spaces(Es) -> [E || E <- Es, not is_space(E)].

%% A map, or a list; the variables are the ones that have one.
-spec is_known([element()], [atom()]) -> boolean().
is_known([{'#', _}, {group, {'{', _}, _, _}], _) -> true;
is_known([{group, {'[', _}, _, _}], _) -> true;
is_known([{var, _, _}, {'#', _}, {group, {'{', _}, _, _}], _) -> true;
is_known([{var, _, V}], Known) -> lists:member(V, Known);
is_known(_, _) -> false.

-spec as_json([element()]) -> [element()].
as_json(Es) ->
    {Before, E} = lists:splitwith(fun is_space/1, Es),
    {After, E1} = lists:splitwith(fun is_space/1, E.reverse()),
    At = place(hd(E)),
    Open = {group, token('(', At), [], token(')', At)},
    Before ++ [setelement(3, Open, E1.reverse()), space(), token({atom, as}, At), space(), token({atom, json}, At), Open | After.reverse()].

-spec json_calls([element()], Before :: atom() | none, [atom()], asked()) -> [element()].
json_calls([{atom, _, M} = A, {':', _} = C, {atom, _, F} = B, {group, _, Args, _} = G | T], Before, Known, Own) when Before !== 'fun', Before !== '.' ->
    Asked = may_refine(M) ? asked_of(M) : #{},
    [A, C, B, json_group(G, maps:get(asked_name(F, count(Args)), Asked, none), Known, Own) | json_calls(T, group, Known, Own)];
json_calls([{atom, _, F} = A, {group, {'(', _}, Args, _} = G | T], Before, Known, Own) when Before not in [':', '.', '?', '#', 'fun'] ->
    [A, json_group(G, maps:get(asked_name(F, count(Args)), Own, none), Known, Own) | json_calls(T, group, Known, Own)];
json_calls([{group, _, _, _} = G | T], _, Known, Own) -> [json_group(G, none, Known, Own) | json_calls(T, group, Known, Own)];
json_calls([E | T], Before, Known, Own) -> [E | json_calls(T, is_space(E) ? Before : element(1, E), Known, Own)];
json_calls([], _, _, _) -> [].

%% 'send/4' is send/4 by name.
-spec asked_name(atom(), arity()) -> {atom(), arity()}.
asked_name(F, N) -> case string:split(atom_to_list(F), "/", trailing) of [[_ | _] = Of, _] -> {list_to_atom(Of), N}; _ -> {F, N} end.

-spec json_group(element(), none | {[boolean()], boolean()}, [atom()], asked()) -> element().
json_group({group, Open, Inside, Close}, none, Known, Own) -> {group, Open, json_calls(Inside, none, Known, Own), Close};
json_group({group, Open, Inside, Close}, {Asked, _}, Known, Own) ->
    Args = [Is andalso is_known(not_spaces(A), Known) ? as_json(A) : json_calls(A, none, Known, Own) || {A, Is} <- lists:zip(commas(Inside, []), Asked)],
    {group, Open, lists:append(lists:join([C || C <- [lists:keyfind(',', 1, Inside)], C !== false], Args)), Close}.



-spec checks_of([[element()]], #{checks => checks()}) -> checks().
checks_of(Forms, Options) ->
    case [{value(G), place(G)} || F <- Forms, {checks, _, G, _} <- [attribute(F)]] of
        [] -> maps:get(checks, Options, on);
        [{C, _}] when C === full; C === on; C === off -> C;
        Bad -> {_, At} = lists:last(Bad), fail(At, "-checks is only one, of full, on or off", [])
    end.

-spec reject_strict_types_flag([[element()]], unicode:chardata(), #{checks => checks()}) -> boolean().
reject_strict_types_flag(Forms, File, Options) ->
    IsKs = lists:suffix([$., $k, $s], str(File)),
    case IsKs of
        false -> false;
        true ->
            case [place(G) || F <- Forms, {strict_types, _, G, _} <- [attribute(F)]] of
                [At | _] -> fail(At, "-strict_types was removed; typing is now mandatory in all .ks modules without directives or flags", []);
                [] -> ok
            end,
            case lists:keymember(strict_types, 1, maps:to_list(Options)) of
                true -> fail({1, 1}, "option strict_types was removed; typing is now mandatory in all .ks modules without options or flags", []);
                false -> true
            end
    end.

-spec check_strict_contracts([[element()]], [{boolean(), boolean(), [element()]}], #{{atom(), arity()} => {[static_type()], static_type()}}, unicode:chardata()) -> ok.
check_strict_contracts(Trees, Made, Specs, File) ->
    lists:foreach(fun(Form) -> check_strict_type_form(Form, File) end, Trees),
    Declared = maps:from_list([{{Name, count(Args)}, true} || F <- Trees, {spec, _, T} <- [is_spec(F)],
        [{atom, _, Name}, {group, {'(', _}, Args, _} | _] <- [skip(T)]]),
    lists:foreach(fun
        ({false, _, F}) ->
            case head_of(F) of
                {Name, Arity, At} ->
                    case not is_prop_helper_name(Name) andalso not is_map_key({Name, Arity}, Specs) andalso not is_map_key({Name, Arity}, Declared) of
                        true -> fail(At, "function ~ts/~w must have a -spec (mandatory for public and private functions in .ks)", [atom(Name), Arity]);
                        false -> ok
                    end;
                none -> ok
            end;
        (_) -> ok
    end, Made),
    ok.

-spec head_of([element()]) -> none | {atom(), arity(), place()}.
head_of(Form) ->
    case skip(Form) of
        [{atom, _, Name} = A, {group, {'(', _}, Args, _} | _] -> {Name, count(Args), place(A)};
        _ -> none
    end.

-spec check_strict_type_form([element()], unicode:chardata()) -> ok.
check_strict_type_form(Form, File) ->
    case skip(Form) of
        [{'-', _}, {atom, _, spec} | Rest] ->
            {Head, _} = lists:splitwith(E -> element(1, E) !== 'when', Rest),
            %% The first name is the one of the function, and not a type, though it may be map or tuple.
            forbid_any_term(Head, ':', File);
        [{'-', _}, {atom, _, Kind} | Rest] when Kind in [type, opaque, nominal, record] ->
            forbid_any_term(Rest, none, File);
        _ -> ok
    end.

-spec forbid_any_term([element()], Prev :: atom(), unicode:chardata()) -> ok.
forbid_any_term([], _, _) -> ok;
forbid_any_term([{atom, _, Name} = A, {group, {'(', _}, Inside, _} | Rest], Prev, File) when (Name === any orelse Name === term), Prev !== ':' ->
    case skip(Inside) of
        [] -> fail(place(A), "~ts() is not allowed in .ks; use a concrete type or a type variable", [atom(Name)]);
        _ -> forbid_any_term(Inside, none, File), forbid_any_term(Rest, group, File)
    end;
forbid_any_term([{atom, _, Name} = A, {group, {'(', _}, Inside, _} | Rest], Prev, File) when (Name === list orelse Name === map orelse Name === tuple), Prev !== ':' ->
    case skip(Inside) of
        [] ->
            {L, C} = place(A),
            io:format(standard_error, "~ts:~w:~w: warning: vague type ~ts() without shape~n", [str(File), L, C, atom(Name)]),
            forbid_any_term(Rest, group, File);
        _ -> forbid_any_term(Inside, none, File), forbid_any_term(Rest, group, File)
    end;
forbid_any_term([{group, _, Inside, _} | Rest], _, File) ->
    forbid_any_term(Inside, none, File),
    forbid_any_term(Rest, group, File);
forbid_any_term([E | Rest], Prev, File) ->
    case is_space(E) of
        true -> forbid_any_term(Rest, Prev, File);
        false -> forbid_any_term(Rest, element(1, E), File)
    end.

%% f(A, B) when not (A is a port) -> error(...); before the clauses of f. A type with parts that a guard can not see, as a
%% list of ports, is looked at only when the call comes from outside: f is then a function that does it and calls 'f.body',
%% where the calls of the module go. Made: the functions of ?=, that others call.
-spec checked([{Made :: boolean(), Safe :: boolean(), [element()]}], [[element()]], checks()) -> {[[element()]], Used :: [helper_key()]}.
checked(Forms, Attributes, Checks) ->
    case Checks === off ? #{} : contracts(Attributes, Checks === full) of
        None when map_size(None) === 0 -> {[F || {_, _, F} <- Forms], []};
        Contracts ->
            Exports = exports(Attributes),
            Split = [FA || {FA, {Args, Result}} <- maps:to_list(Contracts), Exports === all orelse FA in Exports orelse Result !== none,
                Result !== none orelse Args.any(T -> T !== none andalso not element(2, test(T, ?VALUE, total)))],
            {New, Used} = lists:mapfoldl(fun({Made, Safe, F}, Acc) ->
                F1 = Made orelse element(1, hd(skip(F))) === '-' ? F : to_body(F, Split, none),
                Of = case skip(F) of [{atom, _, N}, {group, {'(', _}, Args, _} | _] when not Made -> is_prop_helper_name(N) ? none : {N, count(Args)}; _ -> none end,
                case Contracts of
                    #{Of := Contract} ->
                        {F2, Used1} = contract(Of, Contract, Of in Split, Safe, F1),
                        {F2, Used1 ++ Acc};
                    _ -> {F1, Acc}
                end
            end, [], Forms),
            {New, Used}
    end.

-spec exports([[element()]]) -> all | [{atom(), arity()}].
exports(Forms) ->
    Compile = lists:append([plain([G]) || F <- Forms, {compile, _, G, _} <- [attribute(F)]]),
    case lists:keymember(export_all, 3, [T || T <- Compile, tuple_size(T) === 3]) of
        true -> all;
        false -> lists:append([names(plain([G])) || F <- Forms, {export, _, G, _} <- [attribute(F)]])
    end.

-spec body_name(atom()) -> atom().
body_name(F) -> atom_join([atom_to_list(F), ".body"]).

-spec to_body([element()], [{atom(), arity()}], Before :: atom() | none) -> [element()].
to_body([{atom, At, F} = E, {group, {'(', _} = Open, Args, Close} | T], Split, Before) ->
    New = Before not in [':', '.', '?', '#', 'fun'] andalso {F, count(Args)} in Split ? {atom, erl_anno:set_text(str(atom(body_name(F))), At), body_name(F)} : E,
    [New, {group, Open, to_body(Args, Split, none), Close} | to_body(T, Split, group)];
to_body([{group, Open, Inside, Close} | T], Split, _) -> [{group, Open, to_body(Inside, Split, none), Close} | to_body(T, Split, group)];
to_body([E | T], Split, Before) -> [E | to_body(T, Split, is_space(E) ? Before : element(1, E))];
to_body([], _, _) -> [].

-spec contract({atom(), arity()}, {[none | shape()], none | shape()}, Split :: boolean(), Safe :: boolean(), [element()]) -> {[element()], Used :: [helper_key()]}.
contract({F, N}, {Types, Result}, Split, Safe, Form) ->
    {Space, Clauses} = lists:splitwith(fun is_space/1, Form),
    Vars = [str(["V@", integer_to_list(I)]) || I <- lists:seq(1, N)],
    Head = ["(", lists:join(", ", Vars), ")"],
    Args = [{I, V, T} || {I, {V, T}} <- lists:enumerate(lists:zip(Vars, Types)), T !== none],
    Bad = fun(Wrong) -> Safe ? ["{error, '~badtype'([", Wrong, "])}"] : ["error('~badtype'([", Wrong, "]), [", lists:join(", ", Vars), "])"] end,
    Ask = fun({I, V, T}) -> ["{", integer_to_list(I), ", ", function_name(type, T), "(", V, ")}"] end,
    Tests = [{A, test(T, {var, 0, list_to_atom(V)}, total)} || {_, V, T} = A <- Args],
    Quick = [{A, E} || {A, {E, _, _}} <- Tests, E !== true],
    Body = [[atom(Split ? body_name(F) : F), Head, " when ", code_of(opposite(lists:foldr(fun also/2, true, [E || {_, E} <- Quick]))), " -> ", Bad(lists:join(", ", [Ask(A) || {A, _} <- Quick])), "; "] || Quick !== []],
    Call = [atom(body_name(F)), Head],
    Inner = case Result of
        none -> Call;
        _ -> ["case ", Call, " of R@ -> case ", function_name(type, Result), "(R@) of true -> R@; W@ -> ", Bad("{result, W@}"), " end end"]
    end,
    Entry = [[atom(F), Head, " -> ", lists:foldr(fun({I, V, T}, Next) -> W = str(["W@", integer_to_list(I)]), ["case ", function_name(type, T), "(", V, ") of true -> ", Next, "; ", W, " -> ", Bad(["{", integer_to_list(I), ", ", W, "}"]), " end"] end,
        Inner, [A || {A, {_, false, _}} <- Tests]), ". "] || Split],
    {Space ++ [{raw, [Entry, Body]} | Clauses], [badtype | [{type, T} || {_, _, T} <- Args] ++ [{type, Result} || Result !== none]]}.

%% After -module: the types with where, for the compiler and for other modules; and what is only used inside of a test.
-spec about_types([[element()]], Used :: [helper_key()], prop_table()) -> code().
about_types(Forms, Used, OwnProps) ->
    Own = [begin
        T = {named, self, N, [{unknown, atom_to_list(V)} || V <- Vars]},
        {E, Text} = case meaning(T) of {_, {E0, _, Text0}} -> {E0, Text0}; _ -> {true, ""} end,
        #{types := Types} = types_in(self),
        {_, Base, _} = map_get({N, length(Vars)}, Types),
        {N, Vars, str(Base), code_of(E), Text}
    end || F <- Forms, {_, N, Vars, Kept, Where, _} <- [type_form(F)], (Where !== none orelse has_refined_builtin(Kept)) andalso not where_uses_vars(Vars, Where)],
    Reached = maps:keys(reach([T || {K, T} <- Used, K in [is, type, as, to]], #{})),
    Types = lists:usort([{N, length(As)} || {named, self, N, As} <- Reached]),
    Records = lists:usort([N || {record, self, N, _} <- Reached]),
    PropsAttr = [{Owner, maps:from_list([{K, {Kind, FT, HG, HS, GF, SF, SRF}} || {K, #{kind := Kind, field_type := FT, has_getter := HG, has_setter := HS, getter_fun := GF, setter_fun := SF, setter_raw_fun := SRF}} <- maps:to_list(FMap)])} || {Owner, FMap} <- maps:to_list(OwnProps)],
    PublicTypes = lists:append([names(plain([G])) || F <- Forms, {export_type, _, G, _} <- [attribute(F)]]),
    PropExports = lists:usort(lists:append([
        lists:append([
            [{GF, 1} || HG] ++ [{SF, 2} || HS]
            || #{has_getter := HG, has_setter := HS, getter_fun := GF, setter_fun := SF} <- maps:values(FMap)
        ])
        || {{type, TN}, FMap} <- maps:to_list(OwnProps), {TN, 0} in PublicTypes
    ])),
    PropNoWarn = lists:usort(lists:append([
        lists:append([
            [{GF, 1} || HG] ++ [{SRF, 2} || HS]
            || #{has_getter := HG, has_setter := HS, getter_fun := GF, setter_raw_fun := SRF} <- maps:values(FMap)
        ])
        || {_, FMap} <- maps:to_list(OwnProps)
    ])),
    [[". -kylix_type([", lists:join(", ", [io_lib:format("~0tp", [T]) || T <- Own]), "])"] || Own !== []]
        ++ [[". -kylix_props([", lists:join(", ", [io_lib:format("~0tp", [P]) || P <- PropsAttr]), "])"] || PropsAttr !== []]
        ++ [[". -export([", lists:join(", ", [io_lib:format("~tp/~p", [F, A]) || {F, A} <- PropExports]), "])"] || PropExports !== []]
        ++ [[". -dialyzer({nowarn_function, [", lists:join(", ", [io_lib:format("~tp/~p", [F, A]) || {F, A} <- PropNoWarn]), "]}). -compile({nowarn_unused_function, [", lists:join(", ", [io_lib:format("~tp/~p", [F, A]) || {F, A} <- PropNoWarn]), "]})"] || PropNoWarn !== []]
        ++ [[". -compile({nowarn_redefined_builtin_type, ", io_lib:format("~0tp", [[{N, length(Vs)} || {N, Vs, _, _, _} <- Own, erl_internal:is_type(N, length(Vs))]]), "})"] || Own !== []]
        ++ [[". -compile({nowarn_unused_type, ", io_lib:format("~0tp", [Types]), "})"] || Types !== []]
        ++ [[". -compile({nowarn_unused_record, ", io_lib:format("~0tp", [Records]), "})"] || Records !== []].

%% -------------------------------------------------------------------
%% X in 1..10   X not in [a, b]   Cond ? A : B   #{a, b}   f(X, Y ?= 1)
%%
%% These join more than the two values at their sides, so they become
%% Erlang in the Tree, before anything else. A level of the tree is cut where
%% an expression ends; then ? and :, that join least; then the comparisons,
%% in, and the ranges.
%% -------------------------------------------------------------------

-define(ENDS, [',', ';', '->', '=', '=>', ':=', '|', '||', '&&', '<-', '<=', '<:-', '<:=', 'when', 'of', 'after', 'catch', 'else', '!', '::', '?=', dot]).
-define(COMPARE, ['andalso', 'orelse', 'and', 'or', 'xor', 'not', '=:=', '=/=', '==', '/=', '<', '>', '=<', '>=']).

%% An attribute stays: there 1..10 is a type. In a macro it may be one too.
-spec infix([element()]) -> [element()].
infix(Form) ->
    case attribute(Form) of
        {define, Before, {group, Open, Inside, Close}, After} -> Before ++ [{group, Open, level(Inside, false, define), Close} | After];
        _ -> case skip(Form) of [{'-', _} | _] -> Form; _ -> level(defers(Form, []), false, code) end
    end.

%% Guard: whether it is in one, where only some of Erlang is allowed.
-spec level([element()], Guard :: boolean(), where()) -> [element()].
level(Es, Guard, Where) -> level(Es, [], Guard, Where).

-spec level([element()], Acc :: [element()], Guard :: boolean(), where()) -> [element()].
level([], Acc, Guard, Where) -> lower_ks_expr(parse_ks_expr(Acc.reverse(), Guard, Where), Guard, Where);
level([{K, _} = E | T], Acc, Guard, Where) ->
    case lists:member(K, ?ENDS) of
        true ->
            Next = case K of 'when' -> true; '->' -> false; ';' when Where === 'if' -> true; _ -> Guard end,
            lower_ks_expr(parse_ks_expr(Acc.reverse(), Guard, Where), Guard, Where) ++ [E | level(T, [], Next, Where)];
        false -> level(T, [E | Acc], Guard, Where)
    end;
%% The else of a maybe is an atom in some versions of Erlang.
level([{atom, _, 'else'} = E | T], [_ | _] = Acc, Guard, Where) -> lower_ks_expr(parse_ks_expr(Acc.reverse(), Guard, Where), Guard, Where) ++ [E | level(T, [], Guard, Where)];
level([{atom, _, lazy} = Lazy | T], Acc, Guard, Where) ->
    case query(T) of
        true ->
            {QEs, Rest} = take_lazy_query(T, []),
            lower_ks_expr(parse_ks_expr(Acc.reverse(), Guard, Where), Guard, Where)
                ++ deep_lazy_query([Lazy | QEs], Where)
                ++ level(Rest, [], Guard, Where);
        false -> level(T, [Lazy | Acc], Guard, Where)
    end;
level([E | T], Acc, Guard, Where) -> level(T, [E | Acc], Guard, Where).

%% -------------------------------------------------------------------
%% Shared Pratt precedence table & structured native expression AST (#171).
%%
%% Precedence levels match kylix_front:infix_info/1 for all Erlang operators,
%% with Kylix operators slotted cleanly into the same lattice:
%%   18: ?= (right)
%%   20: = ! (right)
%%   25: ? : (right, ternary)
%%   30: orelse (left)
%%   40: andalso (left)
%%   50: == /= =< < >= > =:= =/= in not_in is as (left/non-assoc)
%%   55: union union_all except except_all (left)
%%   57: intersect intersect_all (left)
%%   60: ++ -- (right)
%%   62: .. ..< (non-assoc)
%%   65: ?? (right)
%%   70: + - bor bxor bsl bsr or xor (left)
%%   80: * / div rem band and (left)
%% -------------------------------------------------------------------

-spec infix_operators() -> [{atom(), pos_integer(), left | right}].
infix_operators() ->
    [
        {'?=', 18, right},
        {'=', 20, right}, {'!', 20, right},
        {'?', 25, right},
        {'orelse', 30, left},
        {'andalso', 40, left},
        {'==', 50, left}, {'/=', 50, left}, {'=<', 50, left}, {'<', 50, left},
        {'>=', 50, left}, {'>', 50, left}, {'=:=', 50, left}, {'=/=', 50, left},
        {'in', 50, left}, {'not_in', 50, left}, {'is', 50, left}, {'as', 50, left},
        {'union', 55, left}, {'union_all', 55, left}, {'except', 55, left}, {'except_all', 55, left},
        {'intersect', 57, left}, {'intersect_all', 57, left},
        {'++', 60, right}, {'--', 60, right},
        {'..', 62, left}, {'..<', 62, left},
        {'??', 65, right},
        {'+', 70, left}, {'-', 70, left}, {'bor', 70, left}, {'bxor', 70, left},
        {'bsl', 70, left}, {'bsr', 70, left}, {'or', 70, left}, {'xor', 70, left},
        {'*', 80, left}, {'/', 80, left}, {'div', 80, left}, {'rem', 80, left},
        {'band', 80, left}, {'and', 80, left}
    ].

-spec infix_info(atom()) -> {Precedence :: pos_integer(), left | right} | none.
infix_info(Op) ->
    case lists:keyfind(Op, 1, infix_operators()) of
        {Op, Prec, Assoc} -> {Prec, Assoc};
        false -> none
    end.

%% Public structured AST parser for a single Kylix expression (used by tests & tools).
-spec parse_expr(unicode:chardata()) -> {ok, ks_expr()} | {error, {pos_integer(), pos_integer(), erlang:string()}}.
parse_expr(Text) -> parse_expr(Text, #{}).

-spec parse_expr(unicode:chardata(), #{guard => boolean(), where => where()}) -> {ok, ks_expr()} | {error, {pos_integer(), pos_integer(), erlang:string()}}.
parse_expr(Text, Opts) ->
    Guard = maps:get(guard, Opts, false),
    Where = maps:get(where, Opts, code),
    case scan(Text) of
        {ok, Tokens} ->
            try {ok, parse_ks_expr(tree(Tokens), Guard, Where)}
            catch throw:{?MODULE, {L, C}, _, Why} -> {error, {L, C, str(Why)}}
            end;
        {error, {{L, C}, M, Why}} -> {error, {L, C, str(M:format_error(Why))}}
    end.

-spec expr_place([element()]) -> place().
expr_place([{raw, _} | T]) -> expr_place(T);
expr_place([{white_space, _, _} | T]) -> expr_place(T);
expr_place([{comment, _, _} | T]) -> expr_place(T);
expr_place([H | _]) -> place(H);
expr_place([]) -> {1, 1}.

-spec parse_ks_expr([element()], Guard :: boolean(), where()) -> ks_expr().
parse_ks_expr(Es, Guard, Where) ->
    case is_lazy_query(Es) of
        true -> {ks_tokens, expr_place(Es), deep_lazy_query(Es, Where)};
        false -> parse_ks_ternary(Es, Guard, Where)
    end.

-spec is_lazy_query([element()]) -> boolean().
is_lazy_query(Es) ->
    case skip(Es) of
        [{atom, _, lazy} | T] -> query(T);
        _ -> false
    end.

-spec deep_lazy_query([element()], where()) -> [element()].
deep_lazy_query(Es, Where) ->
    {Sp0, [Lazy | Rest0]} = lists:splitwith(fun is_space/1, Es),
    {Sp1, [From | Rest]} = lists:splitwith(fun is_space/1, Rest0),
    Clauses = clauses(Rest, from, place(From), [], false),
    Lowered = lists:append([case W of
        from -> [token(W, At) | C];
        in ->
            case bounds(strip(C)) of
                {_, _, _, _} -> [token(W, At) | C];
                none -> [token(W, At) | deep(C, false, Where)]
            end;
        _ -> [token(W, At) | level(C, false, Where)]
    end || {W, At, C} <- Clauses]),
    Sp0 ++ [Lazy | Sp1] ++ Lowered.

-spec deep_lazy_from([element()], where()) -> [element()].
deep_lazy_from(Es, Where) ->
    case lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === in), Es) of
        {Pat, [In | Src]} ->
            case bounds(strip(Src)) of
                {_, _, _, _} -> Pat ++ [In | Src];
                none -> Pat ++ [In | deep(Src, false, Where)]
            end;
        _ -> Es
    end.

%% Right-associative ternary: Cond ? Then : Else (precedence 25).
-spec parse_ks_ternary([element()], Guard :: boolean(), where()) -> ks_expr().
parse_ks_ternary(Es, Guard, Where) ->
    case mark('?', Es, 0) of
        none -> parse_ks_compare(Es, Guard, Where);
        {Cond, At, T} ->
            Guard andalso fail(At, "? is not for guards: use andalso and orelse", []),
            case mark(':', T, 0) of
                none -> fail(At, "? needs its :, with a space at each side: Condition ? A : B", []);
                {A, _, B} ->
                    [skip(X) !== [] orelse fail(At, "a value is missing: Condition ? A : B", []) || X <- [Cond, A, B]],
                    {Before, Cond1} = lists:splitwith(fun is_space/1, Cond),
                    {AfterRev, B1Rev} = lists:splitwith(fun is_space/1, B.reverse()),
                    {ks_ternary, At, Before,
                        parse_ks_ternary(Cond1, false, Where),
                        parse_ks_ternary(A, false, Where),
                        parse_ks_ternary(B1Rev.reverse(), false, Where),
                        AfterRev.reverse()}
            end
    end.

%% Comparisons, boolean connectives, membership (in / not in), and type checks (is / is not / as).
-spec parse_ks_compare([element()], Guard :: boolean(), where()) -> ks_expr().
parse_ks_compare(Es, Guard, Where) ->
    case parse_ks_compare_items(Es, [], Guard, Where) of
        [{expr, Single}] -> Single;
        [{expr, First} | Rest] ->
            {ks_compare_chain, expr_place(Es), First, pair_compare_ops(Rest)};
        [] -> {ks_tokens, expr_place(Es), []}
    end.

-spec pair_compare_ops([ks_val()]) -> [{element(), ks_expr()}].
pair_compare_ops([{op, OpTok}, {expr, E} | T]) -> [{OpTok, E} | pair_compare_ops(T)];
pair_compare_ops([]) -> [].

-spec parse_ks_compare_items([element()], Acc :: [element()], Guard :: boolean(), where()) -> [ks_val()].
parse_ks_compare_items([{K, _} = E | T], Acc, Guard, Where) ->
    case lists:member(K, ?COMPARE) of
        true when K === 'not' ->
            case {skip(Acc), skip(T)} of
                {[Last | _], [{atom, _, in} | T1]} ->
                    case ends(Last) of
                        true -> parse_ks_membership(Acc.reverse(), true, place(E), T1, Guard, Where);
                        false -> [{expr, parse_ks_setop(Acc.reverse(), Guard, Where)}, {op, E} | parse_ks_compare_items(T, [], Guard, Where)]
                    end;
                _ -> [{expr, parse_ks_setop(Acc.reverse(), Guard, Where)}, {op, E} | parse_ks_compare_items(T, [], Guard, Where)]
            end;
        true -> [{expr, parse_ks_setop(Acc.reverse(), Guard, Where)}, {op, E} | parse_ks_compare_items(T, [], Guard, Where)];
        false -> parse_ks_compare_items(T, [E | Acc], Guard, Where)
    end;
parse_ks_compare_items([{atom, _, Word} = E | T], Acc, Guard, Where) when Word === is; Word === as ->
    {Mode, T1} = case skip(T) of [{'not', _} | T0] when Word === is -> {true, skip(T0)}; T0 -> {Word === as ? as : false, T0} end,
    case {skip(Acc), T1} of
        {[Last | _], [Next | _]} ->
            case ends(Last) andalso begins_type(Next) of
                true ->
                    {Type, Rest} = lists:splitwith(X -> tuple_size(X) !== 2 orelse not lists:member(element(1, X), ?COMPARE), T1),
                    {AfterRev, TypeRev} = lists:splitwith(fun is_space/1, Type.reverse()),
                    {Before, X1} = lists:splitwith(fun is_space/1, Acc.reverse()),
                    Node = {ks_is, place(E), Mode, Guard, Where, Before, parse_ks_setop(X1, Guard, Where), TypeRev.reverse(), AfterRev.reverse()},
                    case Rest of
                        [] -> [{expr, Node}];
                        [OpTok | Rest1] -> [{expr, Node}, {op, OpTok} | parse_ks_compare_items(Rest1, [], Guard, Where)]
                    end;
                false -> parse_ks_compare_items(T, [E | Acc], Guard, Where)
            end;
        _ -> parse_ks_compare_items(T, [E | Acc], Guard, Where)
    end;
parse_ks_compare_items([{atom, _, in} = E | T], Acc, Guard, Where) ->
    case {skip(Acc), skip(T)} of
        {[Last | _], [_ | _]} ->
            case ends(Last) of
                true -> parse_ks_membership(Acc.reverse(), false, place(E), T, Guard, Where);
                false -> parse_ks_compare_items(T, [E | Acc], Guard, Where)
            end;
        _ -> parse_ks_compare_items(T, [E | Acc], Guard, Where)
    end;
parse_ks_compare_items([E | T], Acc, Guard, Where) -> parse_ks_compare_items(T, [E | Acc], Guard, Where);
parse_ks_compare_items([], Acc, Guard, Where) -> [{expr, parse_ks_setop(Acc.reverse(), Guard, Where)}].

-spec parse_ks_membership([element()], Not :: boolean(), place(), [element()], Guard :: boolean(), where()) -> [ks_val()].
parse_ks_membership(X, Not, At, T, Guard, Where) ->
    {Y, Rest} = lists:splitwith(E -> tuple_size(E) !== 2 orelse not lists:member(element(1, E), ?COMPARE), T),
    skip(Y) !== [] orelse fail(At, "there is nothing after in", []),
    {Before, X1} = lists:splitwith(fun is_space/1, X),
    {AfterRev, Y1Rev} = lists:splitwith(fun is_space/1, Y.reverse()),
    Node = {ks_in, At, Not, Before, {ks_tokens, expr_place(X1), X1}, {ks_tokens, expr_place(Y1Rev.reverse()), Y1Rev.reverse()}, AfterRev.reverse()},
    case Rest of
        [] -> [{expr, Node}];
        [OpTok | Rest1] -> [{expr, Node}, {op, OpTok} | parse_ks_compare_items(Rest1, [], Guard, Where)]
    end.

%% Set operators: intersect/intersect_all (57) bind tighter than union/union_all/except/except_all (55).
-spec parse_ks_setop([element()], Guard :: boolean(), where()) -> ks_expr().
parse_ks_setop(Es, Guard, Where) ->
    case (not Guard andalso Where !== define) ? split_infix_setops(Es) : none of
        {ok, Parts} ->
            Nodes = [case P of
                {op, Info, _} -> {op, Info};
                Expr -> parse_ks_range(Expr, false, Where)
            end || P <- Parts],
            Pass1 = fold_setop_level(Nodes, [intersect, intersect_all], fun(Op, At, L, R) -> {ks_setop, At, Op, L, R} end),
            [Final] = fold_setop_level(Pass1, [union, union_all, except, except_all], fun(Op, At, L, R) -> {ks_setop, At, Op, L, R} end),
            Final;
        none ->
            parse_ks_range(Es, Guard, Where)
    end.

%% Range expressions: A..B and A..<B (precedence 62).
-spec parse_ks_range([element()], Guard :: boolean(), where()) -> ks_expr().
parse_ks_range(Es, Guard, Where) ->
    case bounds(Es) of
        {A, Op, B, At} when Where !== define ->
            Guard andalso fail(At, "a range in a guard needs in: X in A..B", []),
            {Before, A1} = lists:splitwith(fun is_space/1, A),
            {ks_range, At, Op, Before, {ks_tokens, expr_place(A1), A1}, {ks_tokens, expr_place(B), B}};
        _ ->
            {ks_tokens, expr_place(Es), Es}
    end.

%% Structured AST lowering back to token elements (preserving exact spans & comments).
-spec lower_ks_expr(ks_expr(), Guard :: boolean(), where()) -> [element()].
lower_ks_expr({ks_ternary, At, Before, Cond, Then, Else, After}, _, Where) ->
    [C2, A2, B2] = [tight(lower_ks_expr(X, false, Where)) || X <- [Cond, Then, Else]],
    Inside = [space()] ++ C2 ++ tokens([space, 'of', space, true, space, '->', space], At) ++ A2 ++ tokens([';', space, false, space, '->', space], At) ++ B2 ++ [space()],
    Before ++ [{group, token('case', At), Inside, token('end', At)} | After];
lower_ks_expr({ks_compare_chain, _, First, Rest}, Guard, Where) ->
    lower_ks_expr(First, Guard, Where) ++ lists:append([[OpTok | lower_ks_expr(E, Guard, Where)] || {OpTok, E} <- Rest]);
lower_ks_expr({ks_in, At, Not, Before, {ks_tokens, _, X1}, {ks_tokens, _, Y1}, After}, Guard, Where) ->
    Before ++ member(X1, Not, open(Y1), At, Guard, Where) ++ After;
lower_ks_expr({ks_is, At, Mode, Guard, Where, Before, Expr, Type, After}, _, _) ->
    Before ++ [{is, At, Mode, Guard, Where, tight(lower_ks_expr(Expr, Guard, Where)), Type} | After];
lower_ks_expr({ks_setop, At, Op, L, R}, _, Where) ->
    call(Op, At, [tight(lower_ks_expr(L, false, Where)), tight(lower_ks_expr(R, false, Where))]);
lower_ks_expr({ks_range, At, Op, Before, {ks_tokens, _, A1}, {ks_tokens, _, B}}, _, Where) ->
    Before ++ call(range, At, [tight(deep(A1, false, Where)), limit(Op, tight(deep(B, false, Where)), At)]);
lower_ks_expr({ks_tokens, _, Es}, Guard, Where) ->
    deep(Es, Guard, Where).

-spec deep([element()], Guard :: boolean(), where()) -> [element()].
deep([{'#', _} = H, {group, {'{', _}, _, _} = G | T], Guard, Where) ->
    [H | deep([G | T], Guard, Where)];
deep([{group, {atom, _, 'for'} = Open, Inside, Close} | T], Guard, Where) ->
    Where1 = Where === define ? define : code,
    New = case lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === do), Inside) of
        {Header, [Do | Body]} ->
            deep_lazy_from(Header, Where1) ++ [Do | level(defers(Body, [], true), false, Where1)];
        _ -> Inside
    end,
    [{group, Open, New, Close} | deep(T, Guard, Where)];
deep([{group, {O, _} = Open, Inside, Close} | T], Guard, Where) ->
    Where1 = case Where of define -> define; _ when O === 'if' -> 'if'; _ -> code end,
    New = case query(Inside) of
        true ->
            deep_query_branches(Inside, Where1);
        false when O === '[' ->
            is_lazy_query(Inside) ? deep_lazy_query(Inside, Where1) : level(Inside, Guard, Where1);
        false when Where1 !== define, O === 'maybe' -> level(defers(Inside, [], false), Guard, Where1);
        false when Where1 !== define, O !== '(', O !== '[', O !== '{', O !== '<<' -> level(defers(Inside, [], true), Guard orelse O === 'if', Where1);
        false -> level(Inside, Guard, Where1)
    end,
    [{group, Open, New, Close} | deep(T, Guard, Where)];
deep([E | T], Guard, Where) -> [E | deep(T, Guard, Where)];
deep([], _, _) -> [].

%% {Before, Place, After} of the first one, that is not of a ? : inside of this one.
-spec mark(atom(), [element()], Depth :: integer()) -> none | {[element()], place(), [element()]}.
mark(K, Es, Depth) -> mark(K, Es, Depth, []).

-spec mark(atom(), [element()], Depth :: integer(), Acc :: [element()]) -> none | {[element()], place(), [element()]}.
mark(K, [Sp, {M, _} = E, Sp1 | T], Depth, Acc) when M in ['?', ':'] ->
    case is_space(Sp) andalso is_space(Sp1) of
        true when M === K, Depth === 0 -> {lists:reverse(Acc, [Sp]), place(E), [Sp1 | T]};
        true -> mark(K, [Sp1 | T], case M of '?' -> Depth + 1; _ -> Depth - 1 end, [E, Sp | Acc]);
        false -> mark(K, [E, Sp1 | T], Depth, [Sp | Acc])
    end;
mark(K, [E | T], Depth, Acc) -> mark(K, T, Depth, [E | Acc]);
mark(_, [], _, _) -> none.

%% An atom, a value, ( ), [ ], { }, #{ }, << >>, fun( ) or a macro.
-spec begins_type(element()) -> boolean().
begins_type({K, _, _}) -> K in [atom, integer, char];
begins_type({K, _}) -> K in ['#', '-', '?', 'fun'];
begins_type(E) -> element(1, E) === group.

-spec deep_query_branches([element()], where()) -> [element()].
deep_query_branches(Inside, Where1) ->
    case split_query_setops(Inside) of
        [Single] -> deep_single_query(Single, Where1);
        Parts ->
            lists:append([case P of
                {op, _, Toks} -> Toks;
                Branch -> deep_single_query(Branch, Where1)
            end || P <- Parts])
    end.

-spec deep_single_query([element()], where()) -> [element()].
deep_single_query(Inside, Where1) ->
    {Space, [From | Rest]} = lists:splitwith(fun is_space/1, Inside),
    [{_, _, First} | Clauses] = clauses(Rest, from, place(From), [], false),
    Space ++ [From | First] ++ lists:append([[token(W, At) | level(Es, false, Where1)] || {W, At, Es} <- Clauses]).

%% Splits direct collection expressions by union [all], intersect [all], except [all].
-spec split_infix_setops([element()]) -> none | {ok, [ks_val()]}.
split_infix_setops(Es) ->
    Parts = scan_setops(Es, [], false, false, []),
    case Parts of
        [_] -> none;
        _ -> {ok, Parts}
    end.

%% Splits compound query contents by union [all], intersect [all], except [all] followed by from.
-spec split_query_setops([element()]) -> [ks_val()].
split_query_setops(Es) ->
    scan_setops(Es, [], false, true, []).

-spec scan_setops([element()], [element()], boolean(), boolean(), [ks_val()]) -> [ks_val()].
scan_setops([], Cur, _, _, Acc) -> lists:reverse([lists:reverse(Cur) | Acc]);
scan_setops([{atom, _, Word} = E | T], Cur, true, NeedFrom, Acc) when Word in [union, intersect, except] ->
    {Sp1, AfterWord} = lists:splitwith(fun is_space/1, T),
    {Op, Toks, Rest} = case AfterWord of
        [{atom, _, all} = AllTok | T2] ->
            {Sp2, AfterAll} = lists:splitwith(fun is_space/1, T2),
            OpName = case Word of union -> union_all; intersect -> intersect_all; except -> except_all end,
            {OpName, [E | Sp1] ++ [AllTok | Sp2], AfterAll};
        _ ->
            {Word, [E | Sp1], AfterWord}
    end,
    ValidNext = case {NeedFrom, Rest} of
        {true, [{atom, _, from}, {white_space, _, _} | _]} -> true;
        {false, [Next | _]} -> begins_type(Next) orelse element(1, Next) === var orelse element(1, Next) === string;
        _ -> false
    end,
    case ValidNext of
        true ->
            scan_setops(Rest, [], false, NeedFrom, [{op, {Op, place(E)}, Toks}, lists:reverse(Cur) | Acc]);
        false ->
            scan_setops(T, [E | Cur], ends(E), NeedFrom, Acc)
    end;
scan_setops([E | T], Cur, Ended, NeedFrom, Acc) ->
    scan_setops(T, [E | Cur], is_space(E) ? Ended : ends(E), NeedFrom, Acc).

-spec fold_setop_level([ks_val()], [atom()], fun((atom(), place(), ks_val(), ks_val()) -> ks_val())) -> [ks_val()].
fold_setop_level([L, {op, {Op, At}}, R | Rest], Ops, Combine) ->
    case lists:member(Op, Ops) of
        true -> fold_setop_level([Combine(Op, At, L, R) | Rest], Ops, Combine);
        false -> [L, {op, {Op, At}} | fold_setop_level([R | Rest], Ops, Combine)]
    end;
fold_setop_level(Other, _, _) -> Other.

-spec limit('..' | '..<', [element()], place()) -> [element()].
limit('..', B, _) -> B;
limit('..<', B, At) -> [{group, token('(', At), B, token(')', At)} | tokens(['-', {integer, 1}], At)].

-spec bounds([element()]) -> none | {From :: [element()], '..' | '..<', To :: [element()], place()}.
bounds(Es) ->
    case lists:splitwith(E -> element(1, E) not in ['..', '..<', '...'], Es) of
        {A, [{'...', _} = E | B]} -> skip(A) === [] orelse skip(B) === [] orelse fail(place(E), "there is no ... : A..B has the last one, and A..<B does not", []), none;
        {A, [{Op, _} = E | B]} -> skip(A) !== [] andalso skip(B) !== [] orelse fail(place(E), "a range needs its two ends: A..B", []), {A, Op, B, place(E)};
        _ -> none
    end.

%% Without the one space that is at a side.
-spec tight([element()]) -> [element()].
tight(Es) -> tight1(tight1(Es).reverse()).reverse().

-spec tight1([element()]) -> [element()].
tight1([{white_space, _, [$\s]} | T]) -> T;
tight1(Es) -> Es.

%% (1..10) is 1..10.
-spec open([element()]) -> [element()].
open(Y) ->
    case strip(Y) of
        [{group, {'(', _}, Inside, _}] -> case bounds(Inside) of none -> Y; _ -> open(Inside) end;
        _ -> Y
    end.

%% With not, the comparisons are the opposite ones: it reads better, and a guard with not (... orelse ...)
%% takes twice the time.
-spec member([element()], Not :: boolean(), [element()], place(), Guard :: boolean(), where()) -> [element()].
member(X, Not, Y, At, Guard, Where) ->
    Short = is_simple(strip(X)),
    X1 = tight(deep(X, Guard, Where)),
    Again = [(is_space(E) ? space() : E) || E <- strip(X1)],
    Paren = fun(Es) -> [{group, token('(', At), Es, token(')', At)}] end,
    Negated = fun(Es) -> (Not ? Paren(tokens(['not', space], At) ++ Es) : Es) end,
    case bounds(Y) of
        {A, Op, B, _} ->
            [A1, B1] = [tight(deep(E, Guard, Where)) || E <- [A, B]],
            {From, And, To} = case {Not, Op} of
                {false, '..'} -> {'>=', 'andalso', '=<'};
                {false, '..<'} -> {'>=', 'andalso', '<'};
                {true, '..'} -> {'<', 'orelse', '>'};
                {true, '..<'} -> {'<', 'orelse', '>='}
            end,
            case Guard orelse Short of
                true -> Paren(X1 ++ tokens([space, From, space], At) ++ A1 ++ tokens([space, And, space], At) ++ Again ++ tokens([space, To, space], At) ++ B1);
                false -> Negated(call(case Op of '..' -> within; '..<' -> below end, At, [X1, A1, B1]))
            end;
        none ->
            case items(Y) of
                {ok, []} when Guard -> tokens([Not], At);
                {ok, [_ | _] = Items} ->
                    case Guard orelse Short andalso Items.all(I -> is_simple(strip(I))) of
                        true ->
                            {Same, Or} = Not ? {'=/=', 'andalso'} : {'=:=', 'orelse'},
                            Compare = fun(V, I) -> V ++ tokens([space, Same, space], At) ++ (is_simple(strip(I)) ? tight(I) : Paren(level(I, Guard, Where))) end,
                            [First | More] = Items,
                            Paren(Compare(X1, First) ++ lists:append([tokens([space, Or, space], At) ++ Compare(Again, I) || I <- More]));
                        false -> Negated(call(in, At, [X1, tight(level(Y, Guard, Where))]))
                    end;
                _ when Guard ->
                    case strip(Y) of
                        [{string, _, []}] -> tokens([Not], At);
                        [{string, _, Str}] ->
                            {Same, Or} = Not ? {'=/=', 'andalso'} : {'=:=', 'orelse'},
                            Cs = lists:usort(Str),
                            Compare = fun(V, C) -> V ++ tokens([space, Same, space], At) ++ [{raw, ["<<", io_lib:write_string([C]), "/utf8>>"]}] end,
                            [First | More] = Cs,
                            Paren(Compare(X1, First) ++ lists:append([tokens([space, Or, space], At) ++ Compare(Again, C) || C <- More]));
                        _ -> fail(At, "in a guard, in needs what is written there: X in A..B, or X in [a, b]", [])
                    end;
                _ -> Negated(call(in, At, [X1, tight(level(Y, Guard, Where))]))
            end
    end.

%% The values of a list or set that is written there.
-spec items([element()]) -> none | {ok, [[element()]]}.
items(Y) ->
    case strip(Y) of
        [{group, {'[', _}, Inside, _}] -> items_of(Inside);
        [{'#', _}, {group, {'{', _}, Inside, _}] -> is_set(Inside) ? items_of(Inside) : none;
        _ -> none
    end.

-spec items_of([element()]) -> none | {ok, [[element()]]}.
items_of(Inside) ->
    case query(Inside) orelse Inside.any(E -> element(1, E) in ['|', '||']) of
        true -> none;
        false when Inside === [] -> {ok, []};
        false -> {ok, commas(Inside, [])}
    end.

%% #{a, b} is the set of the module sets: a map with [] in each key. #{?PAIRS} is of Erlang.
-spec set(element()) -> element().
set({group, Open, Inside, Close}) ->
    At = place(Open),
    {Items, Rest} = lists:splitwith(E -> element(1, E) !== '||', Inside),
    {group, Open, lists:append(lists:join([token(',', At)], [set_item(I, At) || I <- commas(Items, [])])) ++ Rest, Close}.

-spec set_item([element()], place()) -> [element()].
set_item(I, At) ->
    {After, I1} = lists:splitwith(fun is_space/1, I.reverse()),
    I1 !== [] orelse fail(At, "a value is missing in #{...}", []),
    lists:reverse(I1, tokens([space, '=>', space], At) ++ [{group, token('[', At), [], token(']', At)}] ++ After.reverse()).

-spec is_set([element()]) -> boolean().
is_set(Inside) ->
    skip(Inside) !== [] andalso not query(Inside)
        andalso not Inside.any(E -> element(1, E) in ['=>', ':=', raw])
        andalso not commas(Inside, []).any(I -> case skip(I) of [{'?', _} | _] -> true; _ -> case field(I) of {_, [_], _} -> true; _ -> false end end).

-spec call(Function :: atom(), place(), [[element()]]) -> [element()].
call(Function, At, Args) ->
    Name = {helper, erl_anno:set_text(str(["'~", atom_to_list(Function), "'"]), erl_anno:new(At)), Function},
    [Name, {group, token('(', At), lists:append(lists:join(tokens([',', space], At), Args)), token(')', At)}].

-spec tokens([ks_val()], place()) -> [element()].
tokens(Ts, At) -> [token(T, At) || T <- Ts].

-spec token(ks_val(), place()) -> element().
token(space, _) -> space();
token({var, N}, At) -> {var, erl_anno:set_text(atom_to_list(N), erl_anno:new(At)), N};
token({K, V}, At) -> {K, erl_anno:set_text(case K of char -> io_lib:write_char(V); _ -> str(io_lib:write(V)) end, erl_anno:new(At)), V};
token(K, At) ->
    Anno = erl_anno:set_text(atom_to_list(K), erl_anno:new(At)),
    erl_scan:reserved_word(K) orelse hd(atom_to_list(K)) not in lists:seq($a, $z) ? {K, Anno} : {atom, Anno, K}.

-spec space() -> element().
space() -> {white_space, erl_anno:set_text([$\s], erl_anno:new({1, 1})), [$\s]}.

%% -------------------------------------------------------------------
%% connect(Host, Secure := true)
%%
%% The names are those of the -spec, or of the first clause when it has ?=.
%% The call becomes one by position: connect(Host, true), or, when one with
%% a default is left out in the middle, 'connect/3'(Host, '~default', true),
%% that is made beside connect and gives the defaults. The values are
%% evaluated in the order in which they are written.
%% -------------------------------------------------------------------

-type names() :: #{{atom(), arity()} => [{Name :: atom(), Optional :: boolean()}]}.
-type exported() :: all | [{atom(), arity()}].

%% The forms, and the functions that need one by name.
-spec named([[element()]]) -> {[[element()]], [{atom(), arity()}], About :: code()}.
named(Forms) ->
    Own = names_of(Forms),
    Exports = exports(Forms),
    memory({names, self}, fun() -> {Own, with_named(Own, Exports)} end),
    New = [named_calls(F, none, {Own, case attribute(F) of {define, _, _, _} -> define; _ -> code end}) || F <- Forms],
    Public = needed(Own, Exports),
    Called = maps:from_keys(New.flatmap(fun named_atoms/1), true),
    Used = [FA || {F, N} = FA <- maps:keys(Own), is_map_key(named_name(F, N), Called), not lists:member(FA, Public)],
    About = [{F, N, Ps} || {{F, N} = FA, Ps} <- lists:sort(maps:to_list(Own)), lists:keymember(true, 2, Ps), is_exported(FA, Exports)],
    %% An arity of ?= that is not exported is called by its name.
    Left = [[atom(F), "/", integer_to_list(I)] || {F, N, Ps} <- About, I <- lists:seq(N - length([1 || {_, true} <- Ps]), N - 1), not is_exported({F, I}, Exports)],
    {New, Public ++ Used, [[". -compile({nowarn_unused_function, [", lists:join(", ", [string:replace(["{", T, "}"], "/", ", ", trailing) || T <- Left]), "]})"] || Left !== []] ++ [[". -kylix_args(", io_lib:format("~0tp", [About]), ")"] || About !== []]
        ++ [[". -export([", lists:join(", ", [[atom(named_name(F, N)), "/", integer_to_list(N)] || {F, N} <- Public]), "])"] || Public !== []]}.

-spec named_name(atom(), arity()) -> atom().
named_name(F, N) -> atom_join([atom_to_list(F), "/", integer_to_list(N)]).

%% The atoms with a / in the name.
-spec named_atoms([element()]) -> [atom()].
named_atoms(Es) -> lists:append([case E of {group, _, Inside, _} -> named_atoms(Inside); {atom, _, A} -> [A || lists:member($/, atom_to_list(A))]; _ -> [] end || E <- Es]).

-spec is_exported({atom(), arity()}, exported()) -> boolean().
is_exported(FA, Exports) -> Exports === all orelse lists:member(FA, Exports).

%% The exported functions where a call can leave out what no other arity does.
-spec needed(names(), exported()) -> [{atom(), arity()}].
needed(Names, Exports) ->
    [{F, N} || {{F, N}, Ps} <- lists:sort(maps:to_list(Names)), is_exported({F, N}, Exports), Can <- [length([1 || {_, true} <- Ps])],
        Can > 1 orelse Can === 1 andalso not is_exported({F, N - 1}, Exports)].

-spec with_named(names(), exported()) -> exported().
with_named(_, all) -> all;
with_named(Names, Exports) -> [{named_name(F, N), N} || {F, N} <- needed(Names, Exports)] ++ Exports.

-spec names_of([[element()]]) -> names().
names_of(Forms) ->
    Of = fun(Args) -> [begin {A, V} = default_of(P), {case strip(A) of [{var, _, N} | T] -> case skip(T) of [] -> N; [{'::', _} | _] -> N; _ -> '_' end; _ -> '_' end, V !== none} end || count(Args) > 0, P <- commas(Args, [])] end,
    Specs = [{{F, count(Args)}, Of(Args)} || Form <- Forms, {spec, _, T} <- [is_spec(Form)], [{atom, _, F}, {group, {'(', _}, Args, _} | _] <- [skip(T)]],
    Heads = [{{F, count(Args)}, Of(Args)} || Form <- Forms, [{atom, _, F}, {group, {'(', _}, Args, _} | _] <- [skip(Form)], lists:keymember('?=', 1, Args)],
    joined(maps:from_list(Specs), maps:from_list(Heads)).

%% What has the names, and what has the defaults.
-spec joined(names(), names()) -> names().
joined(Specs, Defaults) -> maps:merge_with((_, Ps, Ds) -> [{N === '_' ? N1 : N, V orelse V1} || {{N, V}, {N1, V1}} <- lists:zip(Ps, Ds)], Specs, Defaults).

%% Of M.ks beside this file, or of the .beam that is there.
-spec names_in(module() | self) -> {names(), exported()} | none.
names_in(M) ->
    memory({names, M}, fun() ->
        Dir = memory(dir, fun() -> "." end),
        case files_of(M, Dir) of
            [File | _] -> Forms = source(File), Names = names_of(Forms), {Names, with_named(Names, exports(Forms))};
            [] -> try names_of_beam(M) catch error:_ -> none end
        end
    end).

-spec names_of_beam(module()) -> {names(), exported()}.
names_of_beam(M) ->
    {Forms, As, _} = beam_forms(M),
    Name = fun({ann_type, _, [{var, _, N} | _]}) -> N; ({var, _, N}) -> N; (_) -> '_' end,
    Specs = [{case FA of {_, F, A} -> {F, A}; _ -> FA end, [{Name(P), false} || P <- Ps]} || {attribute, _, spec, {FA, [C | _]}} <- Forms,
        {type, _, 'fun', [{type, _, product, Ps}, _]} <- [case C of {type, _, bounded_fun, [Fun, _]} -> Fun; _ -> C end]],
    {joined(maps:from_list(Specs), #{{F, N} => Ps || {kylix_args, L} <- As, {F, N, Ps} <- L}), M:module_info(exports)}.

-spec named_calls([element()], Before :: atom() | none, {names(), code | define}) -> [element()].
named_calls([{'?', _} = Q, {var, _, 'MODULE'} = A, {':', _} = C, {atom, _, F} = B, {group, {'(', _}, _, _} = G | T], _, In) ->
    named_call(names_in(self), [Q, A, C], F, B, G, In) ++ named_calls(T, group, In);
named_calls([{atom, _, M} = A, {':', _} = C, {atom, _, F} = B, {group, {'(', _}, Args, _} = G | T], Before, In) when Before !== 'fun', Before !== '.', Before !== '?' ->
    case lists:any(P -> named_arg(P) !== none, commas(Args, [])) of
        true ->
            case names_in(M) of
                none -> fail(place(G), "the names of the arguments of ~ts:~ts are not known: there is no ~ts.ks here, nor a .beam", [atom(M), atom(F), atom(M)]);
                Names -> named_call(Names, [A, C], F, B, G, In)
            end;
        false -> [A, C, B, named_group(G, In)]
    end ++ named_calls(T, group, In);
named_calls([{atom, _, F} = A, {group, {'(', _}, _, _} = G | T], Before, {Own, _} = In) when Before not in [':', '.', '?', '#', 'fun'] ->
    named_call({Own, all}, [], F, A, G, In) ++ named_calls(T, group, In);
named_calls([{group, Open, Args, _} = G | T], _, In) ->
    [fail(place(Name), "a name goes only in the call of a function that is known here: f(~ts := ...) or m:f(~ts := ...)", [N, N]) || element(1, Open) === '(', P <- commas(Args, []), {Name, N, _, _} <- [named_arg(P)]],
    [named_group(G, In) | named_calls(T, group, In)];
named_calls([E | T], Before, In) -> [E | named_calls(T, is_space(E) ? Before : element(1, E), In)];
named_calls([], _, _) -> [].

-spec named_group(element(), {names(), code | define}) -> element().
named_group({group, Open, Inside, Close}, In) -> {group, Open, named_calls(Inside, none, In), Close}.

%% Name := Value: where it is, the name, the lines before the value, and the value.
-spec named_arg([element()]) -> none | {element(), atom(), element(), [element()]}.
named_arg(P) ->
    case skip(P) of
        [{var, _, N} = V | T] -> case skip(T) of [{':=', _} | E] -> {V, N, newlines(lists:sublist(P, length(P) - length(E))), E}; _ -> none end;
        _ -> none
    end.

-spec named_call({names(), exported()}, Module :: [element()], atom(), Name :: element(), element(), {names(), code | define}) -> [element()].
named_call({Names, Exports}, M, F, Name, {group, Open, Args, Close} = G, {_, Where} = In) ->
    Parts = [{P, named_arg(P)} || P <- commas(Args, [])],
    case lists:splitwith(({_, A}) -> A === none, Parts) of
        {_, []} -> M ++ [Name, named_group(G, In)];
        {ByPlace, ByName} ->
            At = place(Name),
            Told = text_of(M) ++ atom(F),
            [fail(place(case skip(P) of [E | _] -> E; [] -> Name end), "an argument without a name goes before the ones that have it", []) || {P, none} <- ByName],
            Given = [N || {_, {_, N, _, _}} <- ByName],
            [fail(place(V), "the argument ~ts is there twice", [N]) || {I, {_, {V, N, _, _}}} <- lists:enumerate(ByName), N in lists:sublist(Given, I - 1)],
            P = length(ByPlace),
            Known = lists:sort([{N, Ps} || {{F1, N}, Ps} <- maps:to_list(Names), F1 === F, is_exported({F, N}, Exports)]),
            {N, Ps} = signature_for(Known, P, ByName, Told, At),
            Index = #{A => I || {I, {A, _}} <- lists:enumerate(Ps), A !== '_'},
            Values = [{I, named_calls(V, none, In)} || {I, {V, _}} <- lists:enumerate(ByPlace)] ++ [{map_get(A, Index), [Lines | named_calls(V, none, In)]} || {_, {_, A, Lines, V}} <- ByName],
            Places = [I || {I, _} <- Values],
            {Before, Ready} = case Places === lists:sort(Places) orelse length([1 || {_, V} <- Values, not is_quiet(V)]) < 2 of
                true -> {[], Values};
                false ->
                    Where === define andalso fail(At, "in a macro, the arguments of ~ts go in the order of the function", [Told]),
                    {L, C} = At,
                    Vars = [{I, token({var, atom_join(["N@", integer_to_list(L), "_", integer_to_list(C), "_", integer_to_list(I)])}, At), V} || {I, V} <- Values],
                    {lists:append([[Var, space(), token('=', At), space() | V] ++ [token(',', At), space()] || {_, Var, V} <- Vars]), [{I, [Var]} || {I, Var, _} <- Vars]}
            end,
            Last = lists:max(Places),
            {Call, Count} = case lists:sort(Places) === lists:seq(1, Last) andalso (Last === N orelse is_exported({F, Last}, Exports)) of
                true -> {Name, Last};
                false -> {token({atom, named_name(F, N)}, At), N}
            end,
            All = [case lists:keyfind(I, 1, Ready) of {_, V} -> V; false -> tokens([space, {atom, '~default'}], At) end || I <- lists:seq(1, Count)],
            Made = M ++ [Call, {group, Open, lists:append(lists:join([token(',', At)], All)), Close}],
            Before === [] ? Made : [{group, token('begin', At), [space() | Before] ++ Made ++ [space()], token('end', At)}]
    end.

%% The arity that a call with these names is of.
-spec signature_for([{arity(), [{atom(), boolean()}]}], arity(), [tuple()], erlang:string(), place()) -> {arity(), [{atom(), boolean()}]}.
signature_for([], _, _, F, At) -> fail(At, "the arguments of ~ts have no names here: they are in its -spec, as ~ts(Host :: binary()), or in its first clause with ?=", [F, F]);
signature_for(Known, P, ByName, F, At) ->
    Given = [N || {_, {_, N, _, _}} <- ByName],
    Left = fun(Ps) -> [Pair || Pair <- lists:nthtail(min(P, length(Ps)), Ps)] end,
    Missing = fun(Ps) -> [N || {N, false} <- Left(Ps), N not in Given] end,
    Fits = [K || {N, Ps} = K <- Known, P =< N, Given -- [A || {A, _} <- Left(Ps)] === [], Missing(Ps) === []],
    case {lists:keyfind(P + length(Given), 1, Fits), Fits} of
        {{_, _} = Exact, _} -> Exact;
        {_, [One]} -> One;
        {_, [_ | _]} -> fail(At, "this can be ~ts: write one more argument", [lists:join(" or ", [[F, "/", integer_to_list(N)] || {N, _} <- Fits])]);
        _ ->
            {_, N, Ps} = lists:min([{length(Given -- [A || {A, _} <- Ps]), N, Ps} || {N, Ps} <- Known]),
            Has = [A || {A, _} <- Ps],
            [fail(place(V), "~ts/~w has no argument ~ts: it has ~ts", [F, N, A, lists:join(", ", [atom_to_list(H) || H <- Has])]) || {_, {V, A, _, _}} <- ByName, A not in Has],
            [fail(place(V), "the argument ~ts of ~ts/~w is there already, in the place ~w", [A, F, N, I]) || {_, {V, A, _, _}} <- ByName, {I, H} <- lists:enumerate(lists:sublist(Has, P)), H === A],
            fail(At, "~ts/~w needs the argument ~ts", [F, N, lists:join(", ", [case A of '_' -> "without a name"; _ -> atom_to_list(A) end || A <- Missing(Ps)])])
    end.

%% Whether it does not matter when it is evaluated: a variable, a constant, data of them, or a fun.
-spec is_quiet([element()]) -> boolean().
is_quiet(Es) ->
    lists:keymember('->', 1, Es) orelse lists:all(E -> case E of
        {group, {Open, _}, Inside, _} -> Open in ['[', '{', '<<', 'fun'] andalso (Open === 'fun' orelse is_quiet(Inside));
        {K, _} -> K in [',', '|', '#', '=>', '-', '/', ':', '::', '+'];
        {K, _, _} -> K in [var, atom, integer, float, string, char, white_space, comment];
        _ -> false
    end, Es).

%% connect(Host, Timeout@, Secure@) -> Timeout = case Timeout@ of '~default' -> 1000; _ -> Timeout@ end, ...
-spec named_function(atom(), Vars :: [[element()]], params(), Head :: fun(([[element()]]) -> element()), Safe :: [element()], place()) -> [element()].
named_function(F, Vars, Params, Paren, Safe, At) ->
    Given = [case V of none -> Var; _ -> tokens([{var, atom_join([atom_to_list(N), "@"])}], At) end || {[{var, _, N}] = Var, {_, V}} <- lists:zip(Vars, Params)],
    [token({atom, named_name(F, length(Params))}, At), Paren(Given)] ++ Safe ++ tokens([space, '->', space], At)
        ++ lists:append([Var ++ tokens([space, '=', space], At) ++ [{group, token('case', At), [space()] ++ G ++ tokens([space, 'of', space, {atom, '~default'}, space, '->', space], At) ++ in_line(strip(V)) ++ tokens([';', space, {var, '_'}, space, '->', space], At) ++ G ++ [space()], token('end', At)}]
            ++ tokens([',', space], At) || {Var, G, {_, V}} <- lists:zip3(Vars, Given, Params), V !== none])
        ++ [token({atom, F}, At), Paren(Vars)].

%% Without its ends of line, for what is written in the middle of another one.
-spec in_line([element()]) -> [element()].
in_line(Es) -> [case E of {group, O, Inside, C} -> {group, O, in_line(Inside), C}; _ -> is_space(E) ? space() : E end || E <- Es].

%% f(X, Y ?= 1) -> ... has before it f(X) -> f(X, 1). It is in the first clause, and for all of them. Each one calls the
%% next, so a default may use what is before it. With -spec f(X :: a(), Y :: b() ?= 1) -> c(), the names are those of
%% the specification, and each function that is made has its own.
-type params() :: [{Argument :: [element()], Default :: none | [element()]}].
-type signature() :: {place(), params(), Rest :: [element()]}.

-spec defaults([element()], #{{atom(), arity()} => signature()}, ByName :: [{atom(), arity()}]) -> [[element()]].
defaults(Form, Signed, ByName) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Form),
    case Rest of
        [{atom, _, F} = Name, {group, {'(', _} = Open, Args, Close} | T] ->
            Later = [G || {{';', _}, Next} <- T.zip(tails(T)), [{atom, _, N}, {group, {'(', _}, Inside, _} = G | _] <- [skip(Next)], N === F, lists:keymember('?=', 1, Inside)],
            Later === [] orelse fail(place(hd(Later)), "?= goes only in the first clause, and is for all of them", []),
            Here = lists:keymember('?=', 1, Args),
            Key = {F, count(Args)},
            case Signed of
                #{Key := {{L, _}, _, _}} when Here -> fail(place(Open), "the specification of ~ts/~w, in line ~w, has ?= too: write the defaults only there", [atom(F), count(Args), L]);
                #{Key := {_, Params, _} = Signature} -> add_defaults(Form, Space, Name, place(Open), Params, Rest, Signature, ByName);
                _ when Here ->
                    Params = [default_of(P) || P <- commas(Args, [])],
                    Head = lists:append(lists:join([token(',', place(Open))], [case V of none -> A; _ -> strip_end(A) ++ lists:takewhile(fun is_space/1, V.reverse()).reverse() end || {A, V} <- Params])),
                    add_defaults(Form, Space, Name, place(Open), Params, [Name, {group, Open, Head, Close} | T], none, ByName);
                _ -> [Form]
            end;
        _ -> [Form]
    end.

-spec default_of([element()]) -> {[element()], none | [element()]}.
default_of(P) -> case lists:splitwith(E -> element(1, E) !== '?=', P) of {A, [_ | V]} -> {A, V}; {A, []} -> {A, none} end.

-spec add_defaults([element()], Space :: [element()], Name :: element(), place(), params(), Function :: [element()], none | signature(), ByName :: [{atom(), arity()}]) -> [[element()]].
add_defaults(Form, Space, {_, _, F} = Name, At, Params, Function, Signature, ByName) ->
    {Needed, Optional} = lists:splitwith(({_, V}) -> V === none, Params),
    [V !== none andalso skip(V) !== [] andalso skip(A) !== [] orelse fail(At, "the arguments with ?= Value are the last ones", []) || {A, V} <- Optional],
    Vars = [case strip(A) of
        [{var, _, N}] when N !== '_' -> tokens([{var, N}], At);
        [{var, _, N}, {white_space, _, _}, {'::', _} | _] when N !== '_', Signature !== none -> tokens([{var, N}], At);
        [{var, _, N}, {'::', _} | _] when N !== '_', Signature !== none -> tokens([{var, N}], At);
        _ -> tokens([{var, atom_join(["A@", integer_to_list(I)])}], At)
    end || {I, {A, _}} <- lists:enumerate(Params)],
    Paren = fun(Es) -> {group, token('(', At), lists:append(lists:join(tokens([',', space], At), Es)), token(')', At)} end,
    %% With safecall, the value of a default is under it too.
    Safe = case clause(Form) of {_, P, _, _, _} when P !== none -> tokens([space, {atom, safecall}], P); _ -> [] end,
    Dot = {dot, erl_anno:set_text(str(". "), erl_anno:new(At))},
    Made = lists:append([begin
        Given = Vars.take(N),
        %% A variable of the types that is left alone is an error of Erlang, and then there is no specification.
        Own = case Signature of
            {_, _, Rest} when Rest !== none -> [tokens(['-', {atom, spec}, space], At) ++ [Name, Paren([strip(A) || {A, _} <- Params.take(N)])] ++ Rest ++ [Dot]];
            _ -> []
        end,
        Own ++ [[Name, Paren(Given)] ++ Safe ++ tokens([space, '->', space], At) ++ [Name, Paren(Given ++ [strip(V)]), Dot]]
    end || {N, {_, V}} <- lists:enumerate(length(Needed), Optional)]),
    One = [named_function(F, Vars, Params, Paren, Safe, At) ++ [Dot] || lists:member({F, length(Params)}, ByName)],
    [First | More] = Made ++ One ++ [Function],
    [Space ++ First | More].

%% The specifications without their ?=, and what they had.
-spec signatures([[element()]]) -> {[[element()]], #{{atom(), arity()} => signature()}}.
signatures(Forms) ->
    {New, Signed} = lists:mapfoldl(fun(F, Acc) ->
        case is_spec(F) of
            {spec, _, T} ->
                case has_default(T) andalso skip(T) of
                    false -> {F, Acc};
                    [{atom, _, N} = Name, {group, Open, Args, Close} | Rest] ->
                        At = place(Name),
                        lists:keymember(';', 1, Rest) andalso fail(At, "?= is for a specification with only one clause", []),
                        lists:keymember('?=', 1, Args) orelse fail(At, "?= goes after an argument of the specification: Port :: port() ?= 443", []),
                        Params = [default_of(P) || P <- commas(Args, [])],
                        check_signature(Params, At),
                        {Before, _} = lists:splitwith(E -> E !== Name, F),
                        Plain = lists:append(lists:join([token(',', At)], [case V of none -> A; _ -> strip_end(A) ++ [newlines(V)] end || {A, V} <- Params])),
                        Types = lists:keymember('when', 1, Rest) orelse [1 || {A, _} <- Params, has_variable(skip(A))] !== [],
                        {Before ++ [Name, {group, Open, Plain, Close} | Rest], Acc#{{N, length(Params)} => {At, Params, Types ? none : one_line_of(lists:droplast(Rest))}}};
                    [E | _] -> fail(place(E), "?= goes after an argument of the specification of a function of this module", [])
                end;
            none -> {F, Acc}
        end
    end, #{}, Forms),
    Known = functions(Forms),
    [fail(At, "there is no function ~ts/~w for this specification", [atom(N), A]) || {{N, A} = FA, {At, _, _}} <- maps:to_list(Signed), not is_map_key(FA, Known)],
    {New, Signed}.

-spec has_default([element()]) -> boolean().
has_default(Es) -> Es.any(E -> case E of {group, _, Inside, _} -> has_default(Inside); _ -> element(1, E) === '?=' end).

%% A variable that is of a type, and not the name of an argument.
-spec has_variable([element()]) -> boolean().
has_variable([{var, _, _} | T]) -> case skip(T) of [{'::', _} | T1] -> has_var(T1); _ -> true end;
has_variable(Es) -> has_var(Es).

-spec has_var([element()]) -> boolean().
has_var(Es) -> Es.any(fun({var, _, V}) -> V !== '_'; ({group, _, Inside, _}) -> has_var(Inside); (_) -> false end).

%% The names of the types stay as they are: json() and string() still have to become the ones of Erlang.
-spec one_line_of([element()]) -> [element()].
one_line_of(Es) -> [case E of {group, Open, Inside, Close} -> {group, Open, one_line_of(Inside), Close}; _ -> is_space(E) ? space() : E end || E <- Es].

%% A default uses only what is before it, and one that is a constant is of the type, when this has a where.
-spec check_signature(params(), place()) -> [].
check_signature(Params, At0) ->
    Names = [case skip(A) of [{var, _, N} | T] -> case skip(T) of [{'::', _} | _] -> N; _ -> none end; _ -> none end || {A, _} <- Params],
    [begin
        At = case skip(V) of [E | _] -> place(E); [] -> At0 end,
        [fail(At, "the default uses ~ts, that is not an argument before it", [N]) || {var, _, N} <- plain(V), N in lists:nthtail(I - 1, Names)],
        Type = case lists:splitwith(E -> element(1, E) !== '::', A) of {_, [_ | T]} -> T; _ -> A end,
        T1 = shape(text_of(Type), {self, #{}}),
        case is_refined(T1) andalso constant_of(V) of
            {ok, Value} ->
                {Test, Exact, _} = test(T1, ?VALUE, any),
                not Exact orelse is_true(Test, Value) orelse fail(At, "the default ~0tp is not ~ts", [Value, str(words(T1))]);
            _ -> ok
        end
    end || {I, {A, V}} <- lists:enumerate(Params), V !== none],
    [].

-spec constant_of([element()]) -> {ok, ks_val()} | none.
constant_of(Es) ->
    maybe
        {ok, Tokens, _} ?= erl_scan:string(str([text_of(Es), "."])),
        {ok, V} ?= erl_parse:parse_term(Tokens),
        {ok, V}
    else
        _ -> none
    end.

%% defer Close, Rest is Defer@ = fun() -> Close end, try Rest after Defer@() end, so that the lines stay. Rest goes to
%% the end of the body where it is: the one of a function, or of a clause of a case.
-spec defers([element()], Acc :: [element()]) -> [element()].
defers(Es, Acc) -> defers(Es, Acc, true).

-spec defers([element()], Acc :: [element()], AllowMatchElse :: boolean()) -> [element()].
defers([{atom, _, defer} = E, Space | T] = Es, Acc, AllowElse) ->
    Starts = case skip(Acc) of [] -> true; [{K, _} | _] -> K === ',' orelse K === '->'; _ -> false end,
    HasValue = case skip(T) of
        [{group, {O, _}, _, _} | _] -> O !== '(';
        [{K1, _} | _] -> K1 in ['?', '#', 'fun', 'catch'];
        [{K1, _, _} | _] -> K1 in [var, atom];
        _ -> false
    end,
    case Starts andalso is_space(Space) andalso HasValue of
        true ->
            {L, C} = At = place(E),
            {Close, After} = lists:splitwith(X -> element(1, X) not in [',', ';', dot, 'of', 'after'], T),
            {Rest, Tail} = case After of [{',', _} | T1] -> body(T1, [], AllowElse); _ -> {[], []} end,
            {Spaces, Rest1} = lists:splitwith(fun is_space/1, Rest.reverse()),
            Rest1 !== [] orelse fail(At, "defer needs something after it: it is done when the rest ends", []),
            Var = {var, atom_join(["Defer@", integer_to_list(L), "@", integer_to_list(C)])},
            Fun = {group, token('fun', At), [none(At)] ++ tokens([space, '->'], At) ++ [Space | Close] ++ [space()], token('end', At)},
            Try = {group, token('try', At), lists:reverse(Rest1, tokens([space, 'after', space, Var], At) ++ [none(At), space()]), token('end', At)},
            lists:reverse(Acc, tokens([Var, space, '='], At) ++ [space(), Fun, hd(After), space(), Try | Spaces.reverse()]) ++ defers(Tail, [], AllowElse);
        false -> defers(tl(Es), [E | Acc], AllowElse)
    end;
defers([E | T] = Es, Acc, true) ->
    Starts = case skip(Acc) of [] -> true; [{K, _} | _] -> K in [',', '->', ';', 'of', 'catch', 'after']; _ -> false end,
    case Starts andalso not is_space(E) of
        true ->
            case try_match_else(Es) of
                {ok, At, Pat, Expr, ElseClauses, AfterClause} ->
                    {L, C} = At,
                    {CaseNode, Tail} = case AfterClause of
                        [{',', _} | T1] ->
                            {Rest, Tail1} = body(T1, [], true),
                            {SpacesRev, RestRev} = lists:splitwith(fun is_space/1, Rest.reverse()),
                            Inside = [space()] ++ strip(Expr) ++ tokens([space, 'of', space], At)
                                ++ strip(Pat) ++ tokens([space, '->', space], At) ++ lists:reverse(RestRev)
                                ++ tokens([';', space], At) ++ ElseClauses ++ [space()],
                            {[{group, token('case', At), Inside, token('end', At)}, space() | SpacesRev.reverse()], Tail1};
                        _ ->
                            Var = {var, atom_join(["Match@", integer_to_list(L), "@", integer_to_list(C)])},
                            Inside = [space()] ++ strip(Expr) ++ tokens([space, 'of', space], At)
                                ++ strip(Pat) ++ tokens([space, '=', space, Var, space, '->', space, Var, ';', space], At)
                                ++ ElseClauses ++ [space()],
                            {[{group, token('case', At), Inside, token('end', At)}, space()], AfterClause}
                    end,
                    lists:reverse(Acc, CaseNode) ++ defers(Tail, [], true);
                no -> defers(T, [E | Acc], true)
            end;
        false -> defers(T, [E | Acc], true)
    end;
defers([E | T], Acc, AllowElse) -> defers(T, [E | Acc], AllowElse);
defers([], Acc, _) -> Acc.reverse().

%% Pat = Expr else ElsePat [when Guard] -> ElseBody   (or else { Clause1; Clause2 }) (#173).
-spec try_match_else([element()]) -> no | {ok, place(), [element()], [element()], [element()], [element()]}.
try_match_else(Es) ->
    case split_at_stmt_else(Es, []) of
        no -> no;
        {BeforeElse, ElseTok, AfterElse} ->
            case lists:splitwith(X -> element(1, X) !== '=', BeforeElse) of
                {Pat, [{'=', _} | Expr]} ->
                    case skip(Pat) !== [] andalso skip(Expr) !== [] of
                        true ->
                            At = place(ElseTok),
                            {ElseClauses, AfterClause} = parse_match_else_clauses(AfterElse, At),
                            {ok, At, Pat, Expr, ElseClauses, AfterClause};
                        false -> no
                    end;
                _ -> no
            end
    end.

-spec is_else_tok(element()) -> boolean().
is_else_tok({'else', _}) -> true;
is_else_tok({atom, _, 'else'}) -> true;
is_else_tok(_) -> false.

-spec split_at_stmt_else([element()], [element()]) -> no | {[element()], element(), [element()]}.
split_at_stmt_else([], _) -> no;
split_at_stmt_else([E | T], Acc) ->
    case is_else_tok(E) of
        true -> {Acc.reverse(), E, T};
        false ->
            case element(1, E) of
                K when K in [',', ';', dot, 'of', 'after', 'catch', '->'] -> no;
                _ -> split_at_stmt_else(T, [E | Acc])
            end
    end.

-spec parse_match_else_clauses([element()], place()) -> {[element()], [element()]}.
parse_match_else_clauses(AfterElse, At) ->
    IsBlock = case skip(AfterElse) of
        [{group, {'{', _}, _, {'}', _}} | Rest0] ->
            case skip(Rest0) of
                [{'->', _} | _] -> false;
                [{'when', _} | _] -> false;
                _ -> true
            end;
        _ -> false
    end,
    case IsBlock of
        true ->
            [{group, {'{', _}, Inside, {'}', _}} | Rest] = skip(AfterElse),
            lists:keymember('->', 1, Inside) orelse fail(At, "else { ... } needs at least one clause: Pat -> Body", []),
            {strip(Inside), Rest};
        false ->
            {Clause, Rest} = lists:splitwith(X -> element(1, X) not in [',', ';', dot, 'of', 'after', 'catch'], AfterElse),
            case lists:splitwith(X -> element(1, X) !== '->', Clause) of
                {ElsePat, [{'->', _} | ElseBody]} ->
                    skip(ElsePat) !== [] andalso skip(ElseBody) !== []
                        orelse fail(At, "else after = needs a clause: Pat = Expr else ElsePat -> Body", []),
                    {strip(Clause), Rest};
                _ ->
                    fail(At, "else after = needs a clause: Pat = Expr else ElsePat -> Body", [])
            end
    end.

-spec none(place()) -> element().
none(At) -> {group, token('(', At), [], token(')', At)}.

%% What is left of a body, and what is after it. A catch after a comma is of an expression.
-spec body([element()], Acc :: [element()], AllowMatchElse :: boolean()) -> {[element()], [element()]}.
body([{K, _} | _] = Es, Acc, _) when K in [';', dot, 'of', 'after'] -> {Acc.reverse(), Es};
body([{'else', _} | _] = Es, Acc, false) -> {Acc.reverse(), Es};
body([{'catch', _} = E | T] = Es, Acc, AllowElse) ->
    case skip(Acc) of
        [Last | _] -> ends(Last) ? {Acc.reverse(), Es} : body(T, [E | Acc], AllowElse);
        [] -> body(T, [E | Acc], AllowElse)
    end;
body([E | T], Acc, AllowElse) -> body(T, [E | Acc], AllowElse);
body([], Acc, _) -> {Acc.reverse(), []}.

%% f(X) safecall -> Body. It is for all the clauses, and is written in the first.
-spec is_safe([element()]) -> boolean().
is_safe(Form) -> case clause(Form) of {_, At, _, _, _} -> At !== none; none -> false end.

-spec safecall([element()]) -> [element()].
safecall(Form) ->
    case clause(Form) of
        {Head, At, Arrow, Body, Rest} when At !== none -> Head ++ [Arrow | safe(Body, At)] ++ safecall(Rest, At);
        {_, none, _, _, Rest} -> unsafe(Rest), Form;
        none -> Form
    end.

-spec safecall([element()], place()) -> [element()].
safecall([], _) -> [];
safecall(Rest, At) ->
    case clause(Rest) of
        {Head, _, Arrow, Body, Rest1} -> Head ++ [Arrow | safe(Body, At)] ++ safecall(Rest1, At);
        none -> Rest
    end.

-spec unsafe([element()]) -> ok.
unsafe(Rest) ->
    case clause(Rest) of
        {_, none, _, _, Rest1} -> unsafe(Rest1);
        {_, At, _, _, _} -> fail(At, "safecall is for all the clauses, and goes in the first one", []);
        none -> ok
    end.

%% {Head without the word, its place or none, ->, Body, Rest}
-spec clause([element()]) -> none | {Head :: [element()], place() | none, Arrow :: element(), Body :: [element()], Rest :: [element()]}.
clause(Form) ->
    case skip(Form) of
        [{'-', _} | _] -> none;
        _ ->
            case lists:splitwith(E -> element(1, E) !== '->', Form) of
                {Head, [Arrow | T]} ->
                    {Body, Rest} = lists:splitwith(E -> element(1, E) !== ';' andalso element(1, E) !== dot, T),
                    {Head1, At} = without(Head, []),
                    {Head1, At, Arrow, Body, Rest};
                _ -> none
            end
    end.

-spec without([element()], Acc :: [element()]) -> {[element()], place() | none}.
without([{atom, _, safecall} = E | T], [Space, Last | Acc] = All) ->
    case is_space(Space) andalso ends(Last) of
        true -> {lists:reverse(Acc, [Last | T]), place(E)};
        false -> without(T, [E | All])
    end;
without([E | T], Acc) -> without(T, [E | Acc]);
without([], Acc) -> {Acc.reverse(), none}.

-spec safe([element()], place()) -> [element()].
safe(Body, At) ->
    {Spaces, Body1} = lists:splitwith(fun is_space/1, Body.reverse()),
    Body1 !== [] orelse fail(At, "there is nothing after safecall ->", []),
    Name = {helper, erl_anno:set_text(str("'~safe'"), erl_anno:new(At)), safe},
    Value = [Name, {group, token('(', At), [{group, token('begin', At), lists:reverse(Body1, [space()]), token('end', At)}], token(')', At)}],
    Reason = {var, 'Reason@'},
    Catch = tokens([space, 'catch', space, {var, '_'}, ':', Reason, space, '->', space], At)
        ++ [{group, token('{', At), tokens([{atom, error}, ',', space, Reason], At), token('}', At)}, space()],
    [space(), {group, token('try', At), [space() | Value] ++ Catch, token('end', At)} | Spaces.reverse()].

%% f(X ?= 1) makes f/0, that can not be there too. Of two equal functions without ?=, the compiler tells.
-spec once([[element()]]) -> [].
once(Forms) ->
    Heads = [{element(3, Name), count(Args), place(Name)} || F <- Forms, [{atom, _, _} = Name, {group, {'(', _}, Args, _} | _] <- [skip(F)]],
    Twice = [{F, N} || {F, N, At} <- Heads, Heads.any(({F1, N1, At1}) -> F1 === F andalso At1 === At andalso N1 !== N)],
    [fail(At, "~ts/~w is written here already, and one with ?= makes it too", [atom(F), N]) || {F, N, At} <- Heads, {F, N} in Twice, length([1 || {F1, N1, _} <- Heads, F1 === F, N1 === N]) > 1].

-spec tails([T]) -> [[T]].
tails([_ | T]) -> [T | tails(T)];
tails([]) -> [].

-spec strip_end([element()]) -> [element()].
strip_end(Es) -> skip(Es.reverse()).reverse().

%% -------------------------------------------------------------------
%% Static Type Inference and Propagation Engine (#153, #152, #154)
%%
%% Builds a conservative static type environment per function clause from:
%%   1. Local -spec declarations (argument and return types)
%%   2. Clause head patterns and guards (is_binary, is_list, literals, etc.)
%%   3. Sequential bindings (Var = Expr) within clause bodies
%%
%% Only sound, unambiguous static types are propagated; heterogeneous unions
%% fall back to 'any'.
%% -------------------------------------------------------------------

-spec module_specs([[element()]]) -> #{{atom(), arity()} => {[static_type()], static_type()}}.
module_specs(Forms) ->
    module_specs(Forms, self).

-spec module_specs([[element()]], module() | self) -> #{{atom(), arity()} => {[static_type()], static_type()}}.
module_specs(Forms, M) ->
    maps:from_list([Entry || F <- Forms, {spec, _, _} <- [is_spec(F)], Entry <- spec_static(text_of(lists:droplast(F)), M)]).

-spec spec_static(erlang:string(), module() | self) -> [{{atom(), arity()}, {[static_type()], static_type()}}].
spec_static(Text, M) ->
    maybe
        {ok, Tokens, _} ?= erl_scan:string(str([Text, "."])),
        {ok, {attribute, _, spec, {FA, Clauses}}} ?= erl_parse:parse_form(Tokens),
        Shapes = [clause_shapes(C, M) || C <- Clauses],
        Args = [join_static([shape_static(T) || T <- Col]) || Col <- columns([As || {As, _} <- Shapes])],
        Ret = join_static([shape_static(R) || {_, R} <- Shapes]),
        [{case FA of {_, F, A} -> {F, A}; _ -> FA end, {Args, Ret}}]
    else
        _ -> []
    end.

-spec shape_static(shape()) -> static_type().
shape_static(T) -> shape_static(T, 4).

-spec shape_static(shape(), non_neg_integer()) -> static_type().
shape_static(_, 0) -> any;
shape_static({named, _, json, []}, _) -> json;
shape_static({named, json, decode_value, []}, _) -> json;
shape_static({named, sets, set, _}, _) -> set;
shape_static({named, M, N, []} = T, Depth) ->
    case real(T) of
        {map, _} ->
            case type_has_props(T) of
                true -> {typed_map, M, N};
                false -> shape_static_real(T, Depth)
            end;
        _ -> shape_static_real(T, Depth)
    end;
shape_static({typevar, V}, _) -> {typevar, V};
shape_static(T, N) -> shape_static_real(T, N).

-spec shape_static_real(shape(), non_neg_integer()) -> static_type().
shape_static_real(T, N) ->
    case real(T) of
        {basic, string} -> string;
        {basic, json} -> json;
        {basic, B} when B in [binary, nonempty_binary] -> binary;
        {basic, B} when B in [integer, pos_integer, non_neg_integer, neg_integer] -> integer;
        {range, _, _} -> integer;
        {basic, float} -> float;
        {basic, boolean} -> boolean;
        {basic, atom} -> atom;
        {basic, list} -> list;
        {basic, iolist} -> list;
        {basic, map} -> map;
        {basic, tuple} -> tuple;
        {list, Elem} when N > 1 ->
            case shape_static(Elem, N - 1) of
                any -> list;
                ET -> {list, ET}
            end;
        {list, _} -> list;
        {nonempty, Elem} when N > 1 ->
            case shape_static(Elem, N - 1) of
                any -> list;
                ET -> {list, ET}
            end;
        {nonempty, _} -> list;
        {map, Pairs} when is_list(Pairs), Pairs !== [], length(Pairs) =< 16, N > 1 ->
            AllBinKeys = lists:all(fun
                ({_, K, _}) -> shape_static(K, N - 1) in [string, binary];
                (_) -> false
            end, Pairs),
            case AllBinKeys of
                true -> text_keyed([shape_static(V, N - 1) || {_, _, V} <- Pairs]);
                false ->
                    Fields = maps:from_list([{A, FT} || {_, {value, A}, VT} <- Pairs, is_atom(A),
                        FT <- [shape_static(VT, N - 1)], FT =/= any]),
                    map_size(Fields) > 0 ? {map, Fields} : map
            end;
        {map, _} -> map;
        {tuple, Elems} when is_list(Elems), length(Elems) =< 4, N > 1 -> {tuple, [shape_static(E, N - 1) || E <- Elems]};
        {tuple, _} -> tuple;
        {record, _, R, _} -> {record, R};
        {value, V} when is_boolean(V) -> boolean;
        {value, V} when is_integer(V) -> integer;
        {value, []} -> list;
        {value, V} when is_atom(V) -> atom;
        {union, Ts} when length(Ts) =< 6, N > 1 ->
            case [S || S <- Ts, S =/= {value, undefined}, S =/= {value, null}] of
                [One] when length(Ts) > 1 ->
                    case shape_static(One, N - 1) of
                        {typed_map, _, _} = TM -> TM;
                        {map, _} = MP -> MP;
                        {record, _} = RT -> RT;
                        _ -> join_static([shape_static(S, N - 1) || S <- Ts])
                    end;
                _ -> join_static([shape_static(S, N - 1) || S <- Ts])
            end;
        _ -> any
    end.

%% A map with texts as keys. It is json, unless its specification says that a value is a common map, whose keys are atoms:
%% in #{binary() => #{first := atom()}}, M[K].first is the atom.
-spec text_keyed([static_type()]) -> static_type().
text_keyed(Values) -> lists:any(fun is_common/1, Values) ? {dict, join_static(Values)} : json.

-spec is_common(static_type()) -> boolean().
is_common({list, T}) -> is_common(T);
is_common({tuple, Ts}) -> lists:any(fun is_common/1, Ts);
is_common({record, _}) -> true;
is_common(T) -> is_map_static(T).

-spec has_text_keys(static_type()) -> boolean().
has_text_keys(json) -> true;
has_text_keys({dict, _}) -> true;
has_text_keys(_) -> false.

%% What is in a key, or in a path of keys
-spec value_static(static_type()) -> static_type().
value_static(json) -> json;
value_static({dict, V}) -> V;
value_static(_) -> any.

-spec value_static([element()], static_type()) -> static_type().
value_static(Key, T) ->
    case skip(Key) of
        [_, {'.', _} | Rest] when Rest !== [] -> value_static(Rest, value_static(T));
        _ -> value_static(T)
    end.

-spec join_static([static_type()]) -> static_type().
join_static([]) -> any;
join_static(Ts) ->
    case lists:usort(Ts) of
        [T] -> T;
        [binary, string] -> binary;
        [list, {list, _}] -> list;
        _ -> any
    end.

-spec is_list_type(static_type()) -> boolean().
is_list_type(list) -> true;
is_list_type({list, _}) -> true;
is_list_type(_) -> false.

-spec base_fun_name(atom()) -> atom().
base_fun_name(F) ->
    S = atom_to_list(F),
    case lists:suffix([$., $b, $o, $d, $y], S) of
        true -> list_to_atom(lists:sublist(S, length(S) - 5));
        false -> F
    end.

-spec walk_function([element()], state()) -> {code(), state()}.
walk_function(Form, S = #{specs := Specs}) ->
    {Lead, Rest} = lists:splitwith(fun(E) -> is_space(E) orelse element(1, E) === raw end, Form),
    case Rest of
        [{atom, _, F}, {group, {'(', _}, Args, _} | _] ->
            Arity = count(Args),
            {ArgTypes0, RetType} = case maps:find({F, Arity}, Specs) of
                {ok, {Ts, Rt}} -> {Ts, Rt};
                error ->
                    case maps:find({base_fun_name(F), Arity}, Specs) of
                        {ok, {Ts, Rt}} -> {Ts, Rt};
                        error -> {lists:duplicate(Arity, any), any}
                    end
            end,
            ArgTypes = infer_clause_arg_types(Rest, ArgTypes0),
            {Code, S1} = walk_clauses(Rest, ArgTypes, S#{expect := RetType}),
            {[[text(E) || E <- Lead], Code], S1#{env := #{}, expect := any}};
        _ -> walk(Form, S)
    end.

%% Without a -spec, infer string() for argument position I when at least one clause matches ""
%% (empty string literal) at position I and NO clause matches [] at position I.
-spec infer_clause_arg_types([element()], [static_type()]) -> [static_type()].
infer_clause_arg_types(Es, ArgTypes) ->
    Heads = collect_clause_args(Es),
    [case T of
        any ->
            Col = [lists:nth(I, Ps) || Ps <- Heads, length(Ps) >= I],
            HasStr = lists:any(fun is_empty_str_pat/1, Col),
            HasNil = lists:any(fun is_nil_pat/1, Col),
            HasStr andalso not HasNil ? string : any;
        _ -> T
    end || {I, T} <- lists:enumerate(ArgTypes)].

-spec collect_clause_args([element()]) -> [[[element()]]].
collect_clause_args([]) -> [];
collect_clause_args(Es) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [_ | T]} ->
            {_, Rest} = lists:splitwith(E -> element(1, E) !== ';' andalso element(1, E) !== dot, T),
            Ps = case skip(Head) of
                [{atom, _, _}, {group, {'(', _}, Args, _} | _] -> commas(Args, []);
                [{var, _, _}, {group, {'(', _}, Args, _} | _] -> commas(Args, []);
                [{group, {'(', _}, Args, _} | _] -> commas(Args, []);
                _ -> []
            end,
            Next = case Rest of [_ | More] -> collect_clause_args(More); [] -> [] end,
            Ps === [] ? Next : [Ps | Next];
        _ -> []
    end.

-spec is_empty_str_pat([element()]) -> boolean().
is_empty_str_pat(Pat) ->
    case strip(Pat) of
        [{string, _, []}] -> true;
        [{group, {'(', _}, Inside, _}] -> is_empty_str_pat(Inside);
        Es ->
            case split_top_match(Es, []) of
                {L, R} -> is_empty_str_pat(L) orelse is_empty_str_pat(R);
                none -> false
            end
    end.

-spec is_nil_pat([element()]) -> boolean().
is_nil_pat(Pat) ->
    case strip(Pat) of
        [{group, {'[', _}, Inside, _}] -> skip(Inside) === [];
        [{group, {'(', _}, Inside, _}] -> is_nil_pat(Inside);
        Es ->
            case split_top_match(Es, []) of
                {L, R} -> is_nil_pat(L) orelse is_nil_pat(R);
                none -> false
            end
    end.

-spec walk_clauses([element()], [static_type()], state()) -> {code(), state()}.
walk_clauses([], _, S) -> {[], S};
walk_clauses(Es, ArgTypes, S) ->
    case lists:splitwith(E -> element(1, E) !== '->', Es) of
        {Head, [Arrow | T]} ->
            {Body, Rest} = lists:splitwith(E -> element(1, E) !== ';' andalso element(1, E) !== dot, T),
            Env = clause_env(Head, ArgTypes, map_get(env, S)),
            {Head1, Bindings, S0} = rewrite_head(Head, ArgTypes, S),
            {Head2, BodyPre} = apply_cp_bindings(Head1, Bindings, map_get(env, S)),
            SHead0 = S0#{env := Env},
            {HeadCode, SHead1} = walk(Head2, SHead0),
            {BodyCode, SBody1} = walk_body(Body, SHead1),
            case Rest of
                [Sep | More] ->
                    {RestCode, SRest} = walk_clauses(More, ArgTypes, SBody1#{env := map_get(env, S)}),
                    {[HeadCode, text(Arrow), BodyPre, BodyCode, text(Sep), RestCode], SRest};
                [] ->
                    {[HeadCode, text(Arrow), BodyPre, BodyCode], SBody1#{env := map_get(env, S)}}
            end;
        _ -> walk(Es, S)
    end.

-spec rewrite_head([element()], [static_type()], state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_head(Head, ArgTypes, S) ->
    {Lead, Rest} = lists:splitwith(fun is_space/1, Head),
    case Rest of
        [{atom, _, _} = Name, {group, {'(', _} = Open, Args, Close} | After] ->
            {Args1, Bindings, S1} = rewrite_arg_list(Args, ArgTypes, S),
            {Lead ++ [Name, {group, Open, Args1, Close} | After], Bindings, S1};
        [{group, {'(', _} = Open, Args, Close} | After] ->
            {Args1, Bindings, S1} = rewrite_arg_list(Args, ArgTypes, S),
            {Lead ++ [{group, Open, Args1, Close} | After], Bindings, S1};
        _ -> {Head, [], S}
    end.

-spec rewrite_arg_list([element()], [static_type()], state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_arg_list(Args, ArgTypes, S) ->
    Pats = commas(Args, []),
    case length(Pats) === length(ArgTypes) of
        true ->
            Comma = case lists:keyfind(',', 1, Args) of false -> token(',', {1, 1}); C -> C end,
            {Rewritten, {Bindings, S1}} = lists:mapfoldl(fun({P, T}, {Bs, Sx}) ->
                {P1, B1, Sy} = rewrite_pat(P, T, Sx),
                {P1, {Bs ++ B1, Sy}}
            end, {[], S}, lists:zip(Pats, ArgTypes)),
            {lists:append(lists:join([Comma], Rewritten)), Bindings, S1};
        false -> {Args, [], S}
    end.

%% Lower string sequence patterns ([H | T], [A, B | T], [A, B]) when T === string,
%% and always lower string prefix patterns ("pre" ++ Rest) in any pattern position.
%% Variable heads bind a 1-codepoint UTF-8 string via <<Cp/utf8>> while _ skips allocation.
-spec rewrite_pat([element()], static_type(), state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_pat(Pat, T, S) ->
    {Pre, Rest0} = lists:splitwith(fun is_space/1, Pat),
    {PostRev, CoreRev} = lists:splitwith(fun is_space/1, lists:reverse(Rest0)),
    Core = lists:reverse(CoreRev),
    Post = lists:reverse(PostRev),
    case Core of
        [] -> {Pat, [], S};
        _ ->
            {Core1, Bs, S1} = rewrite_pat_core(Core, T, S),
            {Pre ++ Core1 ++ Post, Bs, S1}
    end.

-spec rewrite_pat_core([element()], static_type(), state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_pat_core([{group, {'(', _} = O, Inside, C}], T, S) ->
    {Inside1, Bs, S1} = rewrite_pat(Inside, T, S),
    {[{group, O, Inside1, C}], Bs, S1};
rewrite_pat_core([{group, {'[', _}, Inside, _} = G], string, S) ->
    case lower_str_list_pat(Inside, S) of
        {ok, BinPat, Bs, S1} -> {BinPat, Bs, S1};
        no -> {[G], [], S}
    end;
rewrite_pat_core([{group, {'{', _} = O, Inside, C}], T, S) ->
    ElemTs = case T of {tuple, Ts} -> Ts; _ -> [] end,
    {Inside1, Bs, S1} = rewrite_pat_tuple_items(Inside, ElemTs, S),
    {[{group, O, Inside1, C}], Bs, S1};
rewrite_pat_core([{group, {'[', _} = O, Inside, C}], T, S) ->
    ElemT = case T of {list, ET} -> ET; _ -> any end,
    {Inside1, Bs, S1} = rewrite_pat_list_items(Inside, ElemT, T, S),
    {[{group, O, Inside1, C}], Bs, S1};
rewrite_pat_core([{'#', _} = Hash, {group, {'{', _} = O, Inside, C}], T, S) ->
    {Inside1, Bs, S1} = rewrite_pat_map_items(Inside, T, S),
    {[Hash, {group, O, Inside1, C}], Bs, S1};
rewrite_pat_core([{'#', _} = Hash, {atom, _, _} = RecName, {group, {'{', _} = O, Inside, C}], _, S) ->
    {Inside1, Bs, S1} = rewrite_pat_rec_items(Inside, S),
    {[Hash, RecName, {group, O, Inside1, C}], Bs, S1};
rewrite_pat_core([{'#', _} = Hash, {atom, _, _} = Mod, {':', _} = Col, {atom, _, _} = RecName, {group, {'{', _} = O, Inside, C}], _, S) ->
    {Inside1, Bs, S1} = rewrite_pat_rec_items(Inside, S),
    {[Hash, Mod, Col, RecName, {group, O, Inside1, C}], Bs, S1};
rewrite_pat_core(Es, T, S) ->
    case split_top_match(Es, []) of
        {L, R} ->
            T1 = pattern_type(L, pattern_type(R, T)),
            {L1, BsL, S1} = rewrite_pat(L, T1, S),
            {R1, BsR, S2} = rewrite_pat(R, T1, S1),
            {L1 ++ [token('=', place(hd(Es))) | R1], BsL ++ BsR, S2};
        none ->
            case lower_str_prefix_pat(Es, S) of
                {ok, BinPat, Bs, S1} -> {BinPat, Bs, S1};
                no -> {Es, [], S}
            end
    end.

-spec rewrite_pat_items([element()], static_type(), state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_pat_items(Inside, ElemT, S) ->
    case skip(Inside) of
        [] -> {Inside, [], S};
        _ ->
            Comma = case lists:keyfind(',', 1, Inside) of false -> token(',', {1, 1}); C -> C end,
            {Items, {Bs, S1}} = lists:mapfoldl(fun(P, {BAcc, Sx}) ->
                {P1, B1, Sy} = rewrite_pat(P, ElemT, Sx),
                {P1, {BAcc ++ B1, Sy}}
            end, {[], S}, commas(Inside, [])),
            {lists:append(lists:join([Comma], Items)), Bs, S1}
    end.

-spec rewrite_pat_tuple_items([element()], [static_type()], state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_pat_tuple_items(Inside, ElemTs, S) ->
    case skip(Inside) of
        [] -> {Inside, [], S};
        _ ->
            Pats = commas(Inside, []),
            Ts = length(Pats) === length(ElemTs) ? ElemTs : lists:duplicate(length(Pats), any),
            Comma = case lists:keyfind(',', 1, Inside) of false -> token(',', {1, 1}); C -> C end,
            {Items, {Bs, S1}} = lists:mapfoldl(fun({P, ET}, {BAcc, Sx}) ->
                {P1, B1, Sy} = rewrite_pat(P, ET, Sx),
                {P1, {BAcc ++ B1, Sy}}
            end, {[], S}, lists:zip(Pats, Ts)),
            {lists:append(lists:join([Comma], Items)), Bs, S1}
    end.

-spec rewrite_pat_list_items([element()], static_type(), static_type(), state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_pat_list_items(Inside, ElemT, ListT, S) ->
    case lists:any(fun(E) -> element(1, E) === '||' end, Inside) orelse query(Inside) of
        true -> {Inside, [], S};
        false ->
            case lists:splitwith(fun(E) -> element(1, E) !== '|' end, Inside) of
                {Heads, [Bar | Tail]} ->
                    {H1, BsH, S1} = rewrite_pat_items(Heads, ElemT, S),
                    {T1, BsT, S2} = rewrite_pat(Tail, ListT, S1),
                    {H1 ++ [Bar | T1], BsH ++ BsT, S2};
                {Heads, []} -> rewrite_pat_items(Heads, ElemT, S)
            end
    end.

-spec rewrite_pat_map_items([element()], static_type(), state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_pat_map_items(Inside, T, S) ->
    case skip(Inside) of
        [] -> {Inside, [], S};
        _ ->
            Comma = case lists:keyfind(',', 1, Inside) of false -> token(',', {1, 1}); C -> C end,
            {Items, {Bs, S1}} = lists:mapfoldl(fun(P, {BAcc, Sx}) ->
                case lists:splitwith(fun(E) -> element(1, E) !== ':=' end, P) of
                    {K, [Op | V]} ->
                        {V1, B1, Sy} = rewrite_pat(V, value_static(K, T), Sx),
                        {rewrite_key_path(K, T) ++ [Op | V1], {BAcc ++ B1, Sy}};
                    _ ->
                        case expand_shorthand_field(P, map, has_text_keys(T)) of
                            {ok, Expanded} -> {Expanded, {BAcc, Sx}};
                            no -> {P, {BAcc, Sx}}
                        end
                end
            end, {[], S}, commas(Inside, [])),
            {lists:append(lists:join([Comma], Items)), Bs, S1}
    end.

%% Implicit field bindings in record patterns: #how{Visible, Tabs} -> #how{visible = Visible, tabs = Tabs} (#176).
-spec rewrite_pat_rec_items([element()], state()) -> {[element()], [{atom(), erlang:string()}], state()}.
rewrite_pat_rec_items(Inside, S) ->
    case skip(Inside) of
        [] -> {Inside, [], S};
        _ ->
            Comma = case lists:keyfind(',', 1, Inside) of false -> token(',', {1, 1}); C -> C end,
            {Items, {Bs, S1}} = lists:mapfoldl(fun(P, {BAcc, Sx}) ->
                case lists:splitwith(fun(E) -> element(1, E) !== '=' end, P) of
                    {K, [Eq | V]} ->
                        {V1, B1, Sy} = rewrite_pat(V, any, Sx),
                        {K ++ [Eq | V1], {BAcc ++ B1, Sy}};
                    _ ->
                        case expand_shorthand_field(P, record, false) of
                            {ok, Expanded} -> {Expanded, {BAcc, Sx}};
                            no -> {P, {BAcc, Sx}}
                        end
                end
            end, {[], S}, commas(Inside, [])),
            {lists:append(lists:join([Comma], Items)), Bs, S1}
    end.

-spec expand_shorthand_field([element()], map | record, boolean()) -> {ok, [element()]} | no.
expand_shorthand_field(P, Kind, IsJson) ->
    {Lead, Rest0} = lists:splitwith(fun is_space/1, P),
    {TrailRev, CoreRev} = lists:splitwith(fun is_space/1, lists:reverse(Rest0)),
    case lists:reverse(CoreRev) of
        [{var, Loc, V} = VarTok] ->
            At = erl_scan:location(VarTok),
            FieldAtom = var_to_field_name(V, At),
            Op = Kind === record ? '=' : ':=',
            KeyTok = case Kind === map andalso IsJson of
                true -> make_str_tok(Loc, FieldAtom);
                false -> token({atom, FieldAtom}, At)
            end,
            {ok, Lead ++ [KeyTok, space(), token(Op, At), space(), VarTok] ++ lists:reverse(TrailRev)};
        _ -> no
    end.

%% Convert a PascalCase/CamelCase variable name to snake_case field atom (#176).
%% Visible -> visible, FirstName -> first_name, UserID -> user_id, HTTPStatus -> http_status.
-spec var_to_field_name(atom(), place()) -> atom().
var_to_field_name(V, At) ->
    Chars = atom_to_list(V),
    case Chars of
        [$_ | _] -> fail(At, "implicit field binding cannot start with _: write field = ~ts explicitly", [Chars]);
        _ -> list_to_atom(camel_to_snake(Chars, none, []))
    end.

-spec camel_to_snake(erlang:string(), Prev :: none | lower | upper | sep, erlang:string()) -> erlang:string().
camel_to_snake([], _, Acc) -> lists:reverse(Acc);
camel_to_snake([$_ | T], _, Acc) -> camel_to_snake(T, sep, [$_ | Acc]);
camel_to_snake([C | T], Prev, Acc) when C >= $A, C =< $Z ->
    Low = C + 32,
    NextIsLower = case T of [N | _] when N >= $a, N =< $z -> true; _ -> false end,
    NeedSep = (Prev === lower) orelse (Prev === upper andalso NextIsLower),
    Acc1 = NeedSep ? [Low, $_ | Acc] : [Low | Acc],
    camel_to_snake(T, upper, Acc1);
camel_to_snake([C | T], _, Acc) ->
    camel_to_snake(T, lower, [C | Acc]).

-spec make_str_tok(erl_anno:anno(), atom()) -> element().
make_str_tok(Loc, A) ->
    Str = atom_to_list(A),
    {string, erl_anno:set_text(lists:flatten(io_lib:write_string(Str)), Loc), Str}.

%% Rewrite unquoted atom segments in a map key or dot-path to UTF-8 string tokens for JSON objects.
-spec rewrite_json_key_path([element()]) -> [element()].
rewrite_json_key_path(Key) ->
    {Lead, Rest0} = lists:splitwith(fun is_space/1, Key),
    {TrailRev, CoreRev} = lists:splitwith(fun is_space/1, lists:reverse(Rest0)),
    Core = lists:reverse(CoreRev),
    Trail = lists:reverse(TrailRev),
    Core1 = case Core of
        [{atom, Loc, A}] -> [make_str_tok(Loc, A)];
        [{Word, Loc}] -> erl_scan:reserved_word(Word) ? [make_str_tok(Loc, Word)] : Core;
        [First, {D, _} | _] when (element(1, First) === atom orelse element(1, First) === string), (D === '.' orelse D === dot) ->
            rewrite_json_path_segs(Core);
        _ -> Core
    end,
    Lead ++ Core1 ++ Trail.

-spec rewrite_json_path_segs([element()]) -> [element()].
rewrite_json_path_segs([]) -> [];
rewrite_json_path_segs([{atom, Loc, A} | T]) -> [make_str_tok(Loc, A) | rewrite_json_path_segs(T)];
rewrite_json_path_segs([{Word, Loc} = E | T]) ->
    E1 = erl_scan:reserved_word(Word) ? make_str_tok(Loc, Word) : E,
    [E1 | rewrite_json_path_segs(T)];
rewrite_json_path_segs([E | T]) -> [E | rewrite_json_path_segs(T)].

-spec rewrite_key_path([element()], static_type()) -> [element()].
rewrite_key_path(Key, json) -> rewrite_json_key_path(Key);
rewrite_key_path(Key, {dict, V}) ->
    case lists:splitwith(fun is_space/1, Key) of
        {Lead, [First, {'.', _} = Dot | Rest]} -> Lead ++ rewrite_json_key_path([First]) ++ [Dot | rewrite_key_path(Rest, V)];
        _ -> rewrite_json_key_path(Key)
    end;
rewrite_key_path(Key, _) -> Key.

-spec rewrite_json_map_update([element()], static_type()) -> [element()].
rewrite_json_map_update(Inside, T) ->
    case skip(Inside) of
        [] -> Inside;
        _ ->
            Comma = case lists:keyfind(',', 1, Inside) of false -> token(',', {1, 1}); C -> C end,
            Items = [case lists:splitwith(fun(E) -> element(1, E) not in ['=>', ':=', '='] end, F) of
                {_, []} -> F;
                {Key, [{'=', _} = Eq | Val]} ->
                    case lists:reverse(Key) of
                        [{Sign, _} = Sgn | KRev] when Sign in ['+', '-', '*', '++'] ->
                            rewrite_key_path(lists:reverse(KRev), T) ++ [Sgn, Eq | Val];
                        _ -> rewrite_key_path(Key, T) ++ [Eq | Val]
                    end;
                {Key, [Op | Val]} ->
                    rewrite_key_path(Key, T) ++ [Op | Val]
            end || F <- commas(Inside, [])],
            lists:append(lists:join([Comma], Items))
    end.

-spec lower_str_list_pat([element()], state()) -> {ok, [element()], [{atom(), erlang:string()}], state()} | no.
lower_str_list_pat(Inside, S) ->
    case skip(Inside) of
        [] -> no;
        _ ->
            case lists:any(fun(E) -> element(1, E) === '||' end, Inside) orelse query(Inside) of
                true -> no;
                false ->
                    case lists:splitwith(fun(E) -> element(1, E) !== '|' end, Inside) of
                        {Heads, [_ | Tail]} ->
                            HeadPats = commas(Heads, []),
                            case HeadPats !== [] andalso lower_str_heads(HeadPats, S, [], []) of
                                {ok, HSegs, BsH, S1} ->
                                    case tail_bin_seg(strip(Tail), S1) of
                                        {ok, TSegs, BsT, S2} ->
                                            {ok, [{raw, ["<<", lists:join(", ", HSegs ++ TSegs), ">>"]}], BsH ++ BsT, S2};
                                        no -> no
                                    end;
                                _ -> no
                            end;
                        {Heads, []} ->
                            HeadPats = commas(Heads, []),
                            case HeadPats !== [] andalso lower_str_heads(HeadPats, S, [], []) of
                                {ok, HSegs, BsH, S1} ->
                                    {ok, [{raw, ["<<", lists:join(", ", HSegs), ">>"]}], BsH, S1};
                                _ -> no
                            end
                    end
            end
    end.

-spec lower_str_heads([[element()]], state(), [code()], [{atom(), erlang:string()}]) -> {ok, [code()], [{atom(), erlang:string()}], state()} | no.
lower_str_heads([], S, Segs, Bs) -> {ok, lists:reverse(Segs), lists:reverse(Bs), S};
lower_str_heads([H | Rest], S, Segs, Bs) ->
    case strip(H) of
        [{var, _, '_'}] -> lower_str_heads(Rest, S, ["_/utf8" | Segs], Bs);
        [{var, _, V}] ->
            {CpVar, S1} = variable(S),
            CpStr = str(CpVar),
            lower_str_heads(Rest, S1, [[CpStr, "/utf8"] | Segs], [{V, CpStr} | Bs]);
        [{string, _, [_] = One}] ->
            lower_str_heads(Rest, S, [[io_lib:write_string(One), "/utf8"] | Segs], Bs);
        [{char, _, _} = C] ->
            lower_str_heads(Rest, S, [[text(C), "/utf8"] | Segs], Bs);
        [{integer, _, _} = I] ->
            lower_str_heads(Rest, S, [[text(I), "/utf8"] | Segs], Bs);
        _ -> no
    end.

-spec tail_bin_seg([element()], state()) -> {ok, [code()], [{atom(), erlang:string()}], state()} | no.
tail_bin_seg([{var, _, _} = V], S) -> {ok, [[text(V), "/binary"]], [], S};
tail_bin_seg([{string, _, []}], S) -> {ok, [], [], S};
tail_bin_seg([{string, _, _} = Str], S) -> {ok, [[text(Str), "/utf8"]], [], S};
tail_bin_seg([{group, {'[', _}, Inside, _}], S) ->
    case lower_str_list_pat(Inside, S) of
        {ok, [{raw, ["<<", Inner, ">>"]}], Bs, S1} -> {ok, [Inner], Bs, S1};
        _ -> no
    end;
tail_bin_seg(_, _) -> no.

%% Lower "prefix" ++ Rest (and "p1" ++ "p2" ++ Rest) in patterns to <<"prefix"/utf8, Rest/binary>>.
-spec lower_str_prefix_pat([element()], state()) -> {ok, [element()], [{atom(), erlang:string()}], state()} | no.
lower_str_prefix_pat(Es, S) ->
    case split_prefix_concat(Es, []) of
        {[_ | _] = Prefixes, Tail} ->
            PSegs = [[text(Str), "/utf8"] || {string, _, Chars} = Str <- Prefixes, Chars !== []],
            case tail_bin_seg(strip(Tail), S) of
                {ok, TSegs, Bs, S1} ->
                    Segs = PSegs ++ TSegs,
                    {ok, [{raw, ["<<", lists:join(", ", Segs), ">>"]}], Bs, S1};
                no -> no
            end;
        no -> no
    end.

-spec split_prefix_concat([element()], [element()]) -> {[element()], [element()]} | no.
split_prefix_concat(Es, Acc) ->
    case skip(Es) of
        [{string, _, _} = S | After] ->
            case skip(After) of
                [{'++', _} | Rest] -> split_prefix_concat(Rest, [S | Acc]);
                _ -> Acc === [] ? no : {lists:reverse(Acc), Es}
            end;
        _ -> Acc === [] ? no : {lists:reverse(Acc), Es}
    end.

%% Substitute codepoint-bound Head variables in clause guards with <<Cp/utf8>>,
%% and emit `Head = <<Cp/utf8>>, ` at the start of the clause body (or add guard check if already bound).
-spec apply_cp_bindings([element()], [{atom(), erlang:string()}], #{atom() => static_type()}) -> {[element()], code()}.
apply_cp_bindings(Head, [], _) -> {Head, []};
apply_cp_bindings(Head, Bindings, OuterEnv) ->
    {Pat, Guard} = lists:splitwith(fun(E) -> element(1, E) !== 'when' end, Head),
    HeadVars = pat_vars(Pat),
    Map = maps:from_list(Bindings),
    {BoundChecks, Fresh} = lists:partition(fun({V, _}) -> is_map_key(V, OuterEnv) orelse lists:member(V, HeadVars) end, Bindings),
    Guard1 = case Guard of
        [{'when', _} = W | G] -> [W | subst_cp_vars(G, Map)];
        [] -> []
    end,
    ExtraChecks = [str(["<<", Cp, "/utf8>> =:= ", atom_to_list(V)]) || {V, Cp} <- BoundChecks],
    Guard2 = case {Guard1, ExtraChecks} of
        {_, []} -> Guard1;
        {[], _} -> [{raw, [" when ", lists:join(", ", ExtraChecks)]}];
        {_, _} -> Guard1 ++ [{raw, [", ", lists:join(", ", ExtraChecks)]}]
    end,
    BodyPre = [[atom_to_list(V), " = <<", Cp, "/utf8>>, "] || {V, Cp} <- Fresh],
    {Pat ++ Guard2, BodyPre}.

-spec pat_vars([element()]) -> [atom()].
pat_vars([{var, _, '_'} | T]) -> pat_vars(T);
pat_vars([{var, _, V} | T]) -> [V | pat_vars(T)];
pat_vars([{group, _, Inside, _} | T]) -> pat_vars(Inside) ++ pat_vars(T);
pat_vars([_ | T]) -> pat_vars(T);
pat_vars([]) -> [].

-spec subst_cp_vars([element()], #{atom() => erlang:string()}) -> [element()].
subst_cp_vars([{var, _, V} | T], Map) when is_map_key(V, Map) ->
    [{raw, ["<<", map_get(V, Map), "/utf8>>"]} | subst_cp_vars(T, Map)];
subst_cp_vars([{group, O, Inside, C} | T], Map) ->
    [{group, O, subst_cp_vars(Inside, Map), C} | subst_cp_vars(T, Map)];
subst_cp_vars([E | T], Map) -> [E | subst_cp_vars(T, Map)];
subst_cp_vars([], _) -> [].

-spec walk_body([element()], state()) -> {code(), state()}.
walk_body(Body, S) ->
    walk_body_parts(commas(Body, []), S, []).

-spec walk_body_parts([[element()]], state(), [code()]) -> {code(), state()}.
walk_body_parts([], S, Acc) -> {lists:join(",", lists:reverse(Acc)), S};
walk_body_parts([Part | Rest], S, Acc) ->
    Expect = maps:get(expect, S, any),
    PartExpect = Rest === [] ? Expect : any,
    {Part1, Bindings, Env1, S0} = rewrite_and_propagate(Part, S#{expect => any}),
    {Code, S1} = walk(Part1, S0#{expect => PartExpect}),
    Post = case Bindings of
        [] -> [];
        _ -> [", ", lists:join(", ", [[atom_to_list(V), " = <<", Cp, "/utf8>>"] || {V, Cp} <- Bindings])]
    end,
    walk_body_parts(Rest, S1#{env => Env1, expect => Expect}, [[Code, Post] | Acc]).

-spec rewrite_and_propagate([element()], state()) -> {[element()], [{atom(), erlang:string()}], #{atom() => static_type()}, state()}.
rewrite_and_propagate(Part, S = #{env := Env}) ->
    case split_top_assign(Part, []) of
        {Lhs, Op, Rhs} ->
            {Rhs1, BsR, EnvR, S1} = rewrite_and_propagate(Rhs, S),
            T = infer_expr(Rhs, S1#{env := EnvR}),
            {Lhs1, BsL, S2} = rewrite_pat(Lhs, T, S1),
            Env1 = bind_pattern(Lhs, T, EnvR),
            {Lhs1 ++ [Op | Rhs1], BsL ++ BsR, Env1, S2};
        none -> {Part, [], Env, S}
    end.

-spec split_top_assign([element()], [element()]) -> none | {[element()], element(), [element()]}.
split_top_assign([{Op, _} = Tok | Rhs], Lhs) when Op === '='; Op === '?=' -> {lists:reverse(Lhs), Tok, Rhs};
split_top_assign([E | T], Lhs) -> split_top_assign(T, [E | Lhs]);
split_top_assign([], _) -> none.

-spec split_top_match([element()], [element()]) -> none | {[element()], [element()]}.
split_top_match([{'=', _} | Rhs], Lhs) -> {lists:reverse(Lhs), Rhs};
split_top_match([E | T], Lhs) -> split_top_match(T, [E | Lhs]);
split_top_match([], _) -> none.

-spec clause_env([element()], [static_type()], #{atom() => static_type()}) -> #{atom() => static_type()}.
clause_env(Head, ArgTypes, Env0) ->
    case skip(Head) of
        [{atom, _, _}, {group, {'(', _}, Args, _} | After] ->
            clause_env_args(Args, After, ArgTypes, Env0);
        [{group, {'(', _}, Args, _} | After] ->
            clause_env_args(Args, After, ArgTypes, Env0);
        _ -> Env0
    end.

-spec clause_env_args([element()], [element()], [static_type()], #{atom() => static_type()}) -> #{atom() => static_type()}.
clause_env_args(Args, After, ArgTypes, Env0) ->
    Pats = commas(Args, []),
    Env1 = case length(Pats) === length(ArgTypes) of
        true -> lists:foldl(fun({P, T}, E) -> bind_pattern(P, T, E) end, Env0, lists:zip(Pats, ArgTypes));
        false -> lists:foldl(fun(P, E) -> bind_pattern(P, any, E) end, Env0, Pats)
    end,
    case skip(After) of
        [{'when', _} | Guard] -> guard_env(Guard, Env1);
        _ -> Env1
    end.

-spec bind_pattern([element()], static_type(), #{atom() => static_type()}) -> #{atom() => static_type()}.
bind_pattern(Pat, T, Env) ->
    case strip(Pat) of
        [] -> Env;
        [{var, _, '_'}] -> Env;
        [{var, _, V}] -> T === any ? Env : Env#{V => T};
        [{group, {'(', _}, Inside, _}] -> bind_pattern(Inside, T, Env);
        [{group, {'[', _}, Inside, _}] when T === string -> bind_str_list_pat(Inside, Env);
        [{group, {'[', _}, Inside, _}] ->
            case T of
                {list, ET} -> bind_typed_list_pat(Inside, ET, T, Env);
                _ -> Env
            end;
        [{group, {'{', _}, Inside, _}] ->
            case T of
                {tuple, Ts} ->
                    Pats = commas(Inside, []),
                    length(Pats) === length(Ts) ? lists:foldl(fun({P, ET}, E) -> bind_pattern(P, ET, E) end, Env, lists:zip(Pats, Ts)) : Env;
                _ -> Env
            end;
        [{'#', _}, {group, {'{', _}, Inside, _}] when T === json; element(1, T) === dict ->
            lists:foldl(fun(F, E) ->
                case lists:splitwith(fun(El) -> element(1, El) !== ':=' end, F) of
                    {K, [_ | V]} -> bind_pattern(V, value_static(K, T), E);
                    _ -> E
                end
            end, Env, commas(Inside, []));
        Es ->
            case split_top_match(Es, []) of
                {L, R} ->
                    Inferred = pattern_type(L, pattern_type(R, T)),
                    Env1 = bind_pattern(L, Inferred, Env),
                    bind_pattern(R, Inferred, Env1);
                none ->
                    case split_prefix_concat(Es, []) of
                        {[_ | _], Tail} -> bind_pattern(Tail, string, Env);
                        no -> Env
                    end
            end
    end.

-spec bind_str_list_pat([element()], #{atom() => static_type()}) -> #{atom() => static_type()}.
bind_str_list_pat(Inside, Env) ->
    bind_typed_list_pat(Inside, string, string, Env).

-spec bind_typed_list_pat([element()], static_type(), static_type(), #{atom() => static_type()}) -> #{atom() => static_type()}.
bind_typed_list_pat(Inside, ElemT, TailT, Env) ->
    case lists:splitwith(fun(E) -> element(1, E) !== '|' end, Inside) of
        {Heads, [_ | Tail]} ->
            Env1 = lists:foldl(fun(H, E) -> bind_pattern(H, ElemT, E) end, Env, commas(Heads, [])),
            bind_pattern(Tail, TailT, Env1);
        {Heads, []} ->
            lists:foldl(fun(H, E) -> bind_pattern(H, ElemT, E) end, Env, commas(Heads, []))
    end.

-spec pattern_type([element()], static_type()) -> static_type().
pattern_type(Es, Fallback) ->
    case strip(Es) of
        [{string, _, _} | _] -> string;
        [{sigil_prefix, _, r}, {string, _, _}, {sigil_suffix, _, _}] -> regex;
        [{sigil_prefix, _, K}, {string, _, _}, {sigil_suffix, _, _}] when K === b; K === 'B' -> binary;
        [{sigil_prefix, _, K}, {string, _, _}, {sigil_suffix, _, _}] when K === s; K === 'S' -> list;
        [{group, {'<<', _}, _, _}] -> Fallback === string ? string : binary;
        [{group, {'[', _}, _, _}] -> Fallback === string ? string : list;
        [{group, {'{', _}, _, _}] -> tuple;
        [{'#', _}, {group, {'{', _}, _, _}] -> map;
        [{'#', _}, {atom, _, R}, {group, {'{', _}, _, _}] -> {record, R};
        [{integer, _, _}] -> integer;
        [{float, _, _}] -> float;
        [{atom, _, B}] when is_boolean(B) -> boolean;
        [{atom, _, _}] -> atom;
        _ -> Fallback
    end.

-spec guard_env([element()], #{atom() => static_type()}) -> #{atom() => static_type()}.
guard_env(Guard, Env) ->
    Flat = [E || E <- Guard, not is_space(E)],
    case lists:any(fun(E) -> element(1, E) in [';', 'orelse', 'or', 'not'] end, Flat) of
        true -> Env;
        false ->
            lists:foldl(fun(Part, Acc) -> guard_term(strip(Part), Acc) end, Env, commas(Guard, []))
    end.

-spec guard_term([element()], #{atom() => static_type()}) -> #{atom() => static_type()}.
guard_term([{atom, _, Test}, {group, {'(', _}, Inside, _}], Env) ->
    case strip(Inside) of
        [{var, _, V}] ->
            case guard_test_type(Test) of
                none -> Env;
                binary -> maps:get(V, Env, any) === string ? Env : Env#{V => binary};
                T -> Env#{V => T}
            end;
        _ -> Env
    end;
guard_term([{atom, _, erlang}, {':', _} | Rest], Env) -> guard_term(Rest, Env);
guard_term([{group, {'(', _}, Inside, _}], Env) -> guard_env(Inside, Env);
guard_term(_, Env) -> Env.

-spec guard_test_type(atom()) -> none | static_type().
guard_test_type(is_binary) -> binary;
guard_test_type(is_list) -> list;
guard_test_type(is_map) -> map;
guard_test_type(is_integer) -> integer;
guard_test_type(is_float) -> float;
guard_test_type(is_boolean) -> boolean;
guard_test_type(is_atom) -> atom;
guard_test_type(is_tuple) -> tuple;
guard_test_type(_) -> none.

-spec infer_expr([element()], state()) -> static_type().
infer_expr(Es, S = #{env := Env, specs := Specs}) ->
    case split_top_match(Es, []) of
        {_, Rhs} -> infer_expr(Rhs, S);
        none ->
            case split_top_default(Es, []) of
                {Lhs, Def} ->
                    case infer_expr(Lhs, S) of
                        any -> infer_expr(Def, S);
                        LT -> LT
                    end;
                none ->
                    case split_top_concat(Es) of
                        [_ | [_ | _]] = Parts ->
                            Ts = [infer_expr(P, S) || P <- Parts],
                            lists:member(string, Ts) andalso not lists:any(fun is_list_type/1, Ts) ? string : any;
                        _ -> infer_simple_expr(strip(Es), S, Env, Specs)
                    end
            end
    end.

-spec split_top_default([element()], [element()]) -> none | {[element()], [element()]}.
split_top_default([{'?', _}, {'?', _} | Def], Lhs) -> {lists:reverse(Lhs), Def};
split_top_default([E | T], Lhs) -> split_top_default(T, [E | Lhs]);
split_top_default([], _) -> none.

-spec split_top_concat([element()]) -> [[element()]].
split_top_concat(Es) -> split_top_concat(Es, [], []).

-spec split_top_concat([element()], [element()], [[element()]]) -> [[element()]].
split_top_concat([{'++', _} | T], Cur, Acc) -> split_top_concat(T, [], [lists:reverse(Cur) | Acc]);
split_top_concat([E | T], Cur, Acc) -> split_top_concat(T, [E | Cur], Acc);
split_top_concat([], Cur, Acc) -> lists:reverse([lists:reverse(Cur) | Acc]).

-spec infer_simple_expr([element()], state(), #{atom() => static_type()}, #{{atom(), arity()} => {[static_type()], static_type()}}) -> static_type().
infer_simple_expr(Stripped, S, Env, Specs) ->
    case Stripped of
        [{var, _, V}] -> maps:get(V, Env, any);
        [{group, {'(', _}, Inside, _}] -> infer_expr(Inside, S);
        [{is, _, as, _, _, _, Type}] ->
            try shape_static(shape(text_of(Type), {self, #{}})) catch _:_ -> any end;
        [{is, _, _, _, _, _, _}] -> boolean;
        [{string, _, _} | Rest] ->
            case Rest of
                [] -> string;
                _ -> lists:all(fun(E) -> is_space(E) orelse element(1, E) === string end, Rest) ? string : infer_method_chain(Stripped, S)
            end;
        [{sigil_prefix, _, f}, {string, _, _}, {sigil_suffix, _, _}] -> string;
        [{sigil_prefix, _, r}, {string, _, _}, {sigil_suffix, _, _}] -> regex;
        [{sigil_prefix, _, K}, {string, _, _}, {sigil_suffix, _, _}] when K === b; K === 'B' -> binary;
        [{sigil_prefix, _, K}, {string, _, _}, {sigil_suffix, _, _}] when K === s; K === 'S' -> list;
        [{integer, _, _}] -> integer;
        [{float, _, _}] -> float;
        [{atom, _, B}] when is_boolean(B) -> boolean;
        [{atom, _, _}] -> atom;
        [{atom, _, binary}, {group, {'{', _}, _, _}] -> binary;
        [{group, {'<<', _}, _, _}] -> binary;
        [{group, {'[', _}, Inside, _}] -> infer_list_type(Inside, S);
        [{group, {'{', _}, _, _}] -> tuple;
        [{'#', _}, {group, {'{', _}, Inside, _}] -> infer_brace_type(Inside, S);
        [{'#', _}, {atom, _, R}, {group, {'{', _}, _, _}] -> {record, R};
        [{atom, _, F}, {group, {'(', _}, Args, _}] ->
            case maps:find({F, count(Args)}, Specs) of
                {ok, {SpecArgs, Ret}} -> instantiate_spec(SpecArgs, Ret, Args, S);
                error -> any
            end;
        [{atom, _, M}, {':', _}, {atom, _, F}, {group, {'(', _}, Args, _}] ->
            remote_return_type(M, F, Args, S);
        _ -> infer_method_chain(Stripped, S)
    end.

-spec infer_list_type([element()], state()) -> static_type().
infer_list_type(Inside, S) ->
    case skip(Inside) of
        [{atom, _, from} | Rest] ->
            try
                Clauses = sources(clauses(Rest, from, expr_place(Inside), [], false)),
                Env1 = lists:foldl(fun
                    ({source, _, Pat, Src}, E) ->
                        ST = infer_expr(Src, S#{env := E}),
                        ET = case ST of {list, T} -> T; json -> json; _ -> any end,
                        bind_pattern(Pat, ET, E);
                    ({'let', _, Es}, E) ->
                        case skip(Es) of
                            [{var, _, V} | T1] ->
                                case skip(T1) of
                                    [{'=', _} | Val] ->
                                        VT = infer_expr(Val, S#{env := E}),
                                        VT === any ? E : E#{V => VT};
                                    _ -> E
                                end;
                            _ -> E
                        end;
                    (_, E) -> E
                end, map_get(env, S), Clauses),
                case [Sel || {select, _, Sel} <- Clauses] of
                    [SelEs | _] ->
                        case strip(SelEs) of
                            [{atom, _, distinct}, {white_space, _, _} | SelBody] ->
                                SelT = infer_expr(SelBody, S#{env := Env1}),
                                SelT === any ? list : {list, SelT};
                            _ ->
                                SelT = infer_expr(SelEs, S#{env := Env1}),
                                SelT === any ? list : {list, SelT}
                        end;
                    [] -> list
                end
            catch _:_ -> list
            end;
        _ -> list
    end.

-spec typed_field_static_type(static_type(), atom() | binary()) -> static_type().
typed_field_static_type({typed_map, M, TN}, Key) ->
    case prop_of(M, {type, TN}, Key) of
        #{field_type := FT} -> shape_static(shape(FT, {M, #{}}));
        none ->
            case real({named, M, TN, []}) of
                {map, Ps} ->
                    case [VT || {_, {value, K}, VT} <- Ps, K =:= Key] of
                        [VT | _] -> shape_static(VT);
                        [] -> any
                    end;
                _ -> any
            end
    end;
typed_field_static_type({record, RN}, Key) when is_atom(Key) ->
    case prop_of(self, {record, RN}, Key) of
        #{field_type := FT} -> shape_static(shape(FT, {self, #{}}));
        none ->
            case fields_of({record, self, RN, []}) of
                none -> any;
                Fields ->
                    case lists:keyfind(Key, 1, Fields) of
                        {_, VT} -> shape_static(VT);
                        false -> any
                    end
            end
    end;
typed_field_static_type(_, _) -> any.

-spec elem_prop_key(element()) -> none | atom() | binary().
elem_prop_key({atom, _, A}) -> A;
elem_prop_key({string, _, Str}) -> unicode:characters_to_binary(Str);
elem_prop_key({Word, _}) -> erl_scan:reserved_word(Word) ? Word : none;
elem_prop_key(_) -> none.

-spec remote_prop(module() | self, atom()) -> code().
remote_prop(self, F) -> atom(F);
remote_prop(M, F) -> [atom(M), ":", atom(F)].

-spec infer_method_chain([element()], state()) -> static_type().
infer_method_chain(Es, S) ->
    case lists:reverse(Es) of
        [{group, {'(', _}, Args, _}, {atom, _, F}, {'.', _} | RevRec] when RevRec !== [] ->
            RecT = infer_expr(lists:reverse(RevRec), S),
            method_return_type(F, count(Args), RecT);
        [K, {'.', _}, {'?', _} | RevRec] when RevRec !== [] ->
            RecT = infer_expr(lists:reverse(RevRec), S),
            case {RecT, elem_prop_key(K)} of
                {json, _} -> key(K) !== none ? json : any;
                {{dict, V}, _} -> key(K) !== none ? V : any;
                {{typed_map, _, _}, PK} when PK !== none -> typed_field_static_type(RecT, PK);
                {{record, _}, PK} when is_atom(PK) -> typed_field_static_type(RecT, PK);
                _ -> any
            end;
        [K, {'.', _} | RevRec] when RevRec !== [] ->
            RecT = infer_expr(lists:reverse(RevRec), S),
            case {RecT, elem_prop_key(K)} of
                {json, _} -> key(K) !== none ? json : any;
                {{dict, V}, _} -> key(K) !== none ? V : any;
                {{typed_map, _, _}, PK} when PK !== none -> typed_field_static_type(RecT, PK);
                {{record, _}, PK} when is_atom(PK) -> typed_field_static_type(RecT, PK);
                {{map, Fields}, PK} when PK !== none -> maps:get(PK, Fields, any);
                _ -> any
            end;
        [{group, {'{', _}, _, _}, {atom, _, R}, {'#', _} | RevRec] when RevRec !== [] ->
            {record, R};
        [{group, {'{', _}, _, _}, {'#', _} | RevRec] when RevRec !== [] ->
            case infer_expr(lists:reverse(RevRec), S) of
                json -> json;
                {dict, _} = D -> D;
                {typed_map, _, _} = TM -> TM;
                {map, _} = MP -> MP;
                _ -> map
            end;
        [{group, {'{', _}, _, _} | RevRec] when RevRec !== [] ->
            case infer_expr(lists:reverse(RevRec), S) of {record, _} = RT -> RT; _ -> any end;
        _ -> any
    end.

-spec method_return_type(atom(), arity(), static_type()) -> static_type().
method_return_type(F, _, _) when F in [upper, lower, capitalize, trim_start, trim_end, substring, replace_all, replace_first, repeat, concat, indent, tail, pad_start, pad_end, normalize, to_binary] -> string;
method_return_type(F, _, string) when F in [trim, replace, reverse, take, drop] -> string;
method_return_type(F, _, _) when F in [length, byte_size, grapheme_length, count, to_integer] -> integer;
method_return_type(to_float, 0, _) -> float;
method_return_type(F, _, _) when F in [is_empty, is_blank, contains, starts_with, ends_with, equals_ignore_case, matches] -> boolean;
method_return_type(F, _, _) when F in [split, lines, words, chars, code_points, graphemes, to_charlist, bytes] -> list;
method_return_type(F, _, RecT) when F in [select, exclude, with, without, merge, put, remove] -> has_text_keys(RecT) ? RecT : map;
method_return_type(_, _, _) -> any.

-spec is_map_static(static_type()) -> boolean().
is_map_static(map) -> true;
is_map_static({map, _}) -> true;
is_map_static({dict, _}) -> true;
is_map_static({typed_map, _, _}) -> true;
is_map_static(_) -> false.

-spec infer_brace_type([element()], state()) -> static_type().
infer_brace_type(Inside, S) ->
    case skip(Inside) of
        [] -> map;
        _ ->
            case lists:any(fun(E) -> element(1, E) === '||' end, Inside) orelse query(Inside) of
                true -> map;
                false ->
                    case lists:any(fun(E) -> element(1, E) in ['=>', ':='] end, Inside) of
                        true ->
                            Fields = maps:from_list([Entry || Item <- commas(Inside, []), Entry <- static_map_entry(Item, S)]),
                            map_size(Fields) > 0 ? {map, Fields} : map;
                        false ->
                            Items = commas(Inside, []),
                            HasProj = lists:any(fun(I) -> split_map_selector(I) !== none end, Items),
                            case HasProj of
                                true -> map;
                                false ->
                                    Ts = [infer_expr(I, S) || I <- Items],
                                    AllJson = lists:all(fun(X) -> X === json end, Ts),
                                    AllMap = lists:all(fun(X) -> is_map_static(X) orelse X === json end, Ts),
                                    if
                                        AllJson -> json;
                                        AllMap -> map;
                                        true -> set
                                    end
                            end
                    end
            end
    end.

-spec static_map_entry([element()], state()) -> [{atom() | binary(), static_type()}].
static_map_entry(Item, S) ->
    case lists:splitwith(fun(E) -> not (element(1, E) in ['=>', ':=']) end, Item) of
        {KeyEs, [_ | ValEs]} ->
            case strip(KeyEs) of
                [{atom, _, A}] -> [{A, infer_expr(ValEs, S)}];
                [{string, _, Str}] -> [{unicode:characters_to_binary(Str), infer_expr(ValEs, S)}];
                _ -> []
            end;
        _ -> []
    end.

%% What was taken out of the libraries, and what to use in its place (SEM-SQL-002). A call that is only known when the
%% program runs finds no function.
-spec removed_api(module(), atom(), place()) -> ok.
removed_api(kylix_db, query_sql, At) ->
    fail(At, "kylix_db:query_sql/3 was removed; declare a native -sql query and call kylix_db:query/2,3 (or use Kylix Query, kylix_db_migration, or typed admin APIs in kylix_db)", []);
removed_api(kylix_db, exec_sql, At) ->
    fail(At, "kylix_db:exec_sql/3 was removed; declare a native -sql command and call kylix_db:exec/2,3 (or use kylix_db_migration or typed admin APIs in kylix_db)", []);
removed_api(_, _, _) ->
    ok.

-spec check_removed_api(module(), atom(), [element()], place()) -> ok.
check_removed_api(erlang, apply, Args, At) ->
    case [strip(A) || A <- commas(Args, [])] of
        [[{atom, _, M}], [{atom, _, F}] | _] -> removed_api(M, F, At);
        _ -> ok
    end;
check_removed_api(M, F, _Args, At) ->
    removed_api(M, F, At).

%% fun module:name/Arity
-spec check_removed_ref([element()], place()) -> ok.
check_removed_ref(Name, At) ->
    case [E || E <- Name, not is_space(E)] of
        [{atom, _, M}, {':', _}, {atom, _, F} | _] -> removed_api(M, F, At);
        _ -> ok
    end.

-spec check_otp_string_boundary(module(), atom(), [element()], place(), state()) -> ok.
check_otp_string_boundary(M, F, Args, At, S) ->
    Arity = count(Args),
    case otp_charlist_arg(M, F, Arity) of
        false -> ok;
        Hint ->
            [Arg1 | _] = commas(Args, []),
            case infer_expr(Arg1, S) of
                T when T === string; T === binary ->
                    fail(At, "~ts:~w/~w expects a charlist(), got ~ts() (~ts)", [atom(M), F, Arity, atom(T), Hint]);
                _ -> ok
            end
    end.

%% OTP reads a format that is a binary one byte at a time, as Latin-1. So a literal with something else stays a list of characters.
-spec with_format(static_type(), element()) -> element().
with_format({remote_ref, M, F}, {group, Open, Inside, Close} = G) ->
    Args = commas(Inside, []),
    N = format_arg(M, F, length(Args)),
    Texts = N === 0 ? [] : [E || E <- lists:nth(N, Args), not is_space(E)],
    IsWide = lists:any(fun({string, _, Text}) -> lists:any(C -> C > 127, Text); (_) -> false end, Texts),
    case IsWide andalso lists:all(E -> element(1, E) === string, Texts) of
        true -> {group, Open, [lists:member(E, Texts) ? {raw, text(E)} : E || E <- Inside], Close};
        false -> G
    end;
with_format(_, G) -> G.

%% Which argument is the format. 0: none.
-spec format_arg(module(), atom(), arity()) -> non_neg_integer().
format_arg(io, F, A) when F === format orelse F === fwrite, A in [1, 2] -> 1;
format_arg(io, F, 3) when F === format; F === fwrite -> 2;
format_arg(io_lib, F, A) when F === format orelse F === fwrite, A in [2, 3] -> 1;
format_arg(logger, log, A) when A in [3, 4] -> 2;
format_arg(logger, F, A) when A in [2, 3], F in [debug, info, notice, warning, error, critical, alert, emergency] -> 1;
format_arg(_, _, _) -> 0.

-spec otp_charlist_arg(module(), atom(), arity()) -> false | erlang:string().
otp_charlist_arg(os, cmd, 1) -> "use .to_charlist()";
otp_charlist_arg(os, find_executable, A) when A === 1; A === 2 -> "use .to_charlist()";
otp_charlist_arg(inet, parse_ipv4_address, 1) -> "use .to_charlist()";
otp_charlist_arg(inet, parse_ipv6_address, 1) -> "use .to_charlist()";
otp_charlist_arg(inet, parse_ipv4strict_address, 1) -> "use .to_charlist()";
otp_charlist_arg(inet, parse_ipv6strict_address, 1) -> "use .to_charlist()";
otp_charlist_arg(inet, parse_address, 1) -> "use .to_charlist()";
otp_charlist_arg(inet, getaddr, 2) -> "use .to_charlist()";
otp_charlist_arg(filelib, wildcard, A) when A === 1; A === 2 -> "use .to_charlist()";
otp_charlist_arg(erlang, list_to_integer, A) when A === 1; A === 2 -> "use binary_to_integer or .to_charlist()";
otp_charlist_arg(erlang, list_to_float, 1) -> "use binary_to_float or .to_charlist()";
otp_charlist_arg(erlang, list_to_atom, 1) -> "use binary_to_atom or .to_charlist()";
otp_charlist_arg(erlang, list_to_existing_atom, 1) -> "use binary_to_existing_atom or .to_charlist()";
otp_charlist_arg(erlang, list_to_binary, 1) -> "argument is already a binary/string";
otp_charlist_arg(erlang, list_to_tuple, 1) -> "use .to_charlist() or a list";
otp_charlist_arg(_, _, _) -> false.

-spec remote_return_type(module(), atom(), [element()], state()) -> static_type().
remote_return_type(M, F, _Args, _S)
  when (M === kylix_yaml orelse M === kylix_json orelse M === kylix_csv) andalso (F === file orelse F === files);
       M === kylix_http_query andalso F === json;
       M === kylix_k8s_query andalso F in [resource, pods, deployments, services, watch];
       M === kylix_db andalso F === table ->
    {list, json};
remote_return_type(M, F, Args, S) ->
    A = count(Args),
    case types_in(M) of
        #{specs := #{{F, A} := {SpecArgs, Return}}} -> instantiate_spec(SpecArgs, Return, Args, S);
        _ -> any
    end.

-spec instantiate_spec([static_type()], static_type(), [element()], state()) -> static_type().
instantiate_spec(SpecArgs, Return, Args, S) ->
    Actuals = count(Args) === 0 ? [] : [infer_expr(A, S) || A <- commas(Args, [])],
    Bindings = lists:foldl(fun({Expected, Actual}, Acc) -> bind_typevars(Expected, Actual, Acc) end,
        #{}, lists:zip(SpecArgs, Actuals)),
    resolve_typevars(Return, Bindings).

-spec bind_typevars(static_type(), static_type(), #{atom() => static_type()}) -> #{atom() => static_type()}.
bind_typevars({typevar, V}, Actual, Bindings) -> Bindings#{V => Actual};
bind_typevars({list, E}, {list, A}, Bindings) -> bind_typevars(E, A, Bindings);
bind_typevars({tuple, Es}, {tuple, As}, Bindings) when length(Es) === length(As) ->
    lists:foldl(fun({E, A}, Acc) -> bind_typevars(E, A, Acc) end, Bindings, lists:zip(Es, As));
bind_typevars(_, _, Bindings) -> Bindings.

-spec resolve_typevars(static_type(), #{atom() => static_type()}) -> static_type().
resolve_typevars({typevar, V}, Bindings) -> maps:get(V, Bindings, any);
resolve_typevars({list, T}, Bindings) ->
    case resolve_typevars(T, Bindings) of any -> list; Resolved -> {list, Resolved} end;
resolve_typevars({tuple, Ts}, Bindings) -> {tuple, [resolve_typevars(T, Bindings) || T <- Ts]};
resolve_typevars(T, _) -> T.

%% -------------------------------------------------------------------
%% Expressions
%% -------------------------------------------------------------------

-spec walk([element()], state()) -> {code(), state()}.
walk(Es, S) -> walk(Es, false, [], S).

%% Start: here may begin a function, X -> Expression. That is only so for a part of ( ), [ ] or { }, where Erlang
%% has no arrows.
-spec walk([element()], Start :: boolean() | inside, Acc :: [code()], state()) -> {code(), state()}.
walk([], _, Acc, S) -> {Acc.reverse(), S};
walk([{raw, Text} | T], Start, Acc, S) -> walk(T, Start, [Text | Acc], S);
walk([{is, _, _, _, _, _, _} = E | T], _, Acc, S) -> {Code, S1} = is_type(E, S), walk(T, inside, [Code | Acc], S1);
walk([E | T] = Es, Start, Acc, S) ->
    case is_space(E) of
        true -> walk(T, Start, [text(E) | Acc], S);
        false when Start === true ->
            case arrow(Es) of
                {Params, Body, Rest} -> {Code, S1} = lambda(Params, Body, S), walk(Rest, inside, [Code | Acc], S1);
                no -> walk(Es, inside, Acc, S)
            end;
        false ->
            case Es of
                [{'?', _}, {'?', _}, X | T1] -> walk(T1, Start, [["??", text(X)] | Acc], S);
                %% A type, or fun name/1.
                [{'fun', _} | _] ->
                    {Space, T1} = lists:splitwith(fun is_space/1, T),
                    case T1 of
                        [{group, {'(', _}, Inside, _} | T2] -> {Code, S1} = walk(Inside, S), walk(T2, Start, [["fun", [text(X) || X <- Space], "(", Code, ")"] | Acc], S1);
                        _ -> check_removed_ref(lists:sublist(T1, 8), place(E)), walk(T, Start, ["fun" | Acc], S)
                    end;
                _ ->
                    case operand(Es, S) of
                        {Code, T1, S1} ->
                            case skip(T1) of
                                [{'++', _} | _] ->
                                    Consumed = lists:sublist(Es, length(Es) - length(T1)),
                                    case try_str_concat(Consumed, Code, T1, S, S1) of
                                        {ok, BinCode, T2, S2} -> walk(T2, Start, [BinCode | Acc], S2);
                                        no -> walk(T1, Start, [Code | Acc], S1)
                                    end;
                                _ -> walk(T1, Start, [Code | Acc], S1)
                            end;
                        none -> walk(T, Start !== false andalso (starts(E) orelse inside), [text(E) | Acc], S)
                    end
            end
    end.

-spec starts(element()) -> boolean().
starts({O, _}) -> O === ',' orelse O === '=>' orelse O === '=';
starts(_) -> false.

-spec arrow([element()]) -> no | {{boolean(), [element()], [element()]}, Body :: [element()], Rest :: [element()]}.
arrow([{'#', _} = H, {group, {'{', _}, _, _} = G | T]) -> arrow_body(false, [H, G], T);
arrow([P | T]) ->
    IsParams = case P of
        {var, _, _} -> true;
        {group, {O, _}, _, _} -> O in ['(', '[', '{'];
        _ -> false
    end,
    IsParams ? arrow_body(is_group(P, '('), [P], T) : no;
arrow([]) -> no.

-spec arrow_body(boolean(), [element()], [element()]) -> no | {{boolean(), [element()], [element()]}, [element()], [element()]}.
arrow_body(Wrapped, Ps, T) ->
    case skip(T) of
        [{'->', _} = A | T1] ->
            {Body, Rest} = lists:splitwith(E -> element(1, E) not in [',', '|', '||', '&&'], T1),
            skip(Body) !== [] orelse fail(place(A), "there is nothing after ->", []),
            {{Wrapped, Ps, lists:takewhile(fun is_space/1, T)}, Body, Rest};
        _ -> no
    end.

%% The end goes before the spaces and comments after the body.
-spec lambda({boolean(), [element()], [element()]}, [element()], state()) -> {code(), state()}.
lambda({Wrapped, Ps, Space}, Body, S) ->
    {PCode, S0} = case Ps of
        [{group, Open, Inside, Close}] when Wrapped ->
            {Inner, Sx} = walk(Inside, S),
            {[text(Open), Inner, text(Close)], Sx};
        _ ->
            {Inner, Sx} = walk(Ps, S),
            {["(", Inner, ")"], Sx}
    end,
    {After, Rest} = lists:splitwith(fun is_space/1, Body.reverse()),
    {Code, S1} = walk(Rest.reverse(), true, [], S0),
    {["fun", PCode, [text(E) || E <- Space], "->", Code, " end", [text(E) || E <- After.reverse()]], S1}.

-spec inside([element()], state()) -> {code(), state()}.
inside(Es, S) ->
    Expect = maps:get(expect, S, any),
    {Code, S1} = walk(Es, true, [], S#{expect => any}),
    {Code, S1#{expect => Expect}}.

%% A value, with everything that is after it as part of it: {Code, Rest, S}, or none.
-spec operand([element()], state()) -> none | {code(), [element()], state()}.
operand(Es, S) ->
    case base(Es, S) of
        {Code, Rest, S1} ->
            Consumed = lists:sublist(Es, length(Es) - length(Rest)),
            RecT = case strip(Consumed) of
                [{atom, _, F}] -> {fun_ref, F};
                _ -> infer_expr(Consumed, S)
            end,
            after_it(Code, plain, RecT, Rest, S1);
        none -> none
    end.

-spec base([element()], state()) -> none | {code(), [element()], state()}.
base([{atom, _, binary} = BinTok | T], S) ->
    case skip(T) of
        [{group, {'{', _} = Open, Inside, _} | T1] ->
            {Code, S1} = binary_block(place(Open), Inside, S),
            {Code, T1, S1};
        _ -> {text(BinTok), T, S}
    end;
base([{atom, _, lazy} = Lazy | T], S) ->
    case query(T) of
        true ->
            {QEs, Rest} = take_lazy_query(T, []),
            {Code, S1} = lazy_query(place(Lazy), QEs, S),
            {Code, Rest, S1};
        false -> {text(Lazy), T, S}
    end;
base([{atom, _, exists} = Ex | T], S) ->
    case skip(T) of
        [{group, {'(', _}, Inside, _} = G | T1] ->
            case query(Inside) of
                true ->
                    {Code, S1} = query_exists(G, S),
                    {Code, T1, S1};
                false -> {text(Ex), T, S}
            end;
        _ -> {text(Ex), T, S}
    end;
base([{'~', _} = T | _], _) ->
    fail(place(T), "~~ is only for map exclusion inside #{Map[~~key]}", []);
base([{sigil_prefix, _, ''} = A, {string, _, _}, {sigil_suffix, _, _} | _], _) ->
    fail(place(A), "~~\"...\" was removed: double quotes \"...\" are UTF-8 binaries by default", []);
base([{sigil_prefix, _, i} = A, {string, _, _}, {sigil_suffix, _, _} | _], _) ->
    fail(place(A), "~~i\"...\" was removed: use a list of fragments [\"a\", Value, \"b\"] or ~~f\"...\"", []);
base([{sigil_prefix, _, r} = A, {string, _, Value} = Text, {sigil_suffix, _, Suffix} | T], S) ->
    {regex_literal(Value, text(Text), Suffix, place(A)), T, S};
base([{sigil_prefix, _, X}, {string, _, Value} = Text, {sigil_suffix, _, Suffix} | T], S) when X in [f, h] ->
    At = place(Text),
    Suffix === [] orelse fail(At, "~~~s takes nothing after the text: ~ts", [X, Suffix]),
    {Code, S1} = interpolate(X, Value, str(text(Text)), At, S),
    {Code, T, S1};
base([{sigil_prefix, _, _} = A, B, C | T], S) -> {[text(A), text(B), text(C)], T, S};
base([{'?', _}, N | T], S) when element(1, N) === var; element(1, N) === atom -> {["?", text(N)], T, S};
base([{helper, _, Function} = Name, G | T], S) -> {Code, S1} = group(G, S), {[text(Name), Code], T, use(Function, S1)};
base([{'#', _} | _] = Es, S) -> record(Es, S);
base([{group, _, _, _} = G | T], S) -> {Code, S1} = group(G, S), {Code, T, S1};
base([{string, _, _} = V | T], S) ->
    {Code, Rest} = utf8_string(V, T),
    {Code, Rest, S};
base([{K, _, _} = V | T], S) when K in [var, atom, integer, float, char] -> {text(V), T, S};
%% fun name/1 and fun module:name/1. The ones with a body are groups.
base([{'fun', _} = H | T], S) ->
    case lists:splitwith(E -> element(1, E) in ['?', atom, var, ':', white_space], T) of
        {[_ | _] = Name, [{'/', _} = Slash, {K, _, _} = Arity | T1]} when K === integer; K === var ->
            check_removed_ref(Name, place(H)),
            {[text(E) || E <- [H | Name] ++ [Slash, Arity]], T1, S};
        _ -> none
    end;
base(_, _) -> none.

%% #{...}, #name{...} and #name.field; the name may be a macro, and the one of another module.
-spec record([element()], state()) -> {code(), [element()], state()}.
record([{'#', _}, {group, {'{', _}, Inside, _} = G | T], S) ->
    Expect = maps:get(expect, S, any),
    case query(Inside) of
        true -> {Code, S1} = query(map, G, S#{expect => any}), {Code, T, S1#{expect => Expect}};
        false ->
            case has_pattern_paths(Inside) of
                true -> {Code, S1} = map_pattern(G, S#{expect => any}), {Code, T, S1#{expect => Expect}};
                false ->
                    {Code, S1} = map_or_set_brace(G, S),
                    {Code, T, S1}
            end
    end;
record([{'#', _} = H | T], S) ->
    {Name, T1} = lists:splitwith(E -> element(1, E) in ['?', atom, var, ':', white_space] orelse is_group(E, '('), T),
    case T1 of
        [{group, {'{', _}, _, _} = G | T2] -> {Code, S1} = group(G, S), {[text(H), [text(E) || E <- Name], Code], T2, S1};
        [{'.', _}, K | T2] -> {[text(H), [text(E) || E <- Name], ".", text(K)], T2, S};
        _ -> {text(H), T, S}
    end.

-spec is_group(element(), Open :: atom()) -> boolean().
is_group({group, {O, _}, _, _}, O) -> true;
is_group(_, _) -> false.

%% -------------------------------------------------------------------
%% #{...} map composition, projection, exclusion, and contextual sets (#154)
%% -------------------------------------------------------------------

-spec map_or_set_brace(element(), state()) -> {code(), state()}.
map_or_set_brace({group, Open, Inside, _} = G, S) ->
    Expect = maps:get(expect, S, any),
    S0 = S#{expect => any},
    HasBar = lists:any(fun(E) -> element(1, E) === '||' end, Inside),
    HasColon = lists:any(fun(E) -> element(1, E) === ':=' end, Inside),
    HasRaw = lists:any(fun(E) -> element(1, E) === raw end, Inside),
    Empty = skip(Inside) === [],
    if
        Empty; HasColon; HasRaw ->
            {Code, S1} = group(G, S0),
            {["#", Code], S1#{expect := Expect}};
        HasBar ->
            G1 = is_set(Inside) ? set(G) : G,
            {Code, S1} = group(G1, S0),
            {["#", Code], S1#{expect := Expect}};
        true ->
            Items = commas(Inside, []),
            HasMacroOrUpdate = lists:any(fun(I) ->
                case skip(I) of
                    [{'?', _} | _] -> true;
                    _ -> case field(I) of {_, [_], _} -> true; _ -> false end
                end
            end, Items),
            case HasMacroOrUpdate of
                true ->
                    {Code, S1} = group(G, S0),
                    {["#", Code], S1#{expect := Expect}};
                false ->
                    Classified = [classify_brace_item(I, place(Open)) || I <- Items],
                    AllAssoc = lists:all(fun({K, _}) -> K === assoc end, Classified),
                    AnyCompose = lists:any(fun({K, _}) -> K === assoc orelse K === proj end, Classified),
                    if
                        AllAssoc ->
                            {Code, S1} = group(G, S0),
                            {["#", Code], S1#{expect := Expect}};
                        AnyCompose ->
                            Expect === set andalso fail(place(Open), "map composition/projection cannot be used where a set is expected", []),
                            {Code, S1} = emit_map_compose(Classified, S0),
                            {Code, S1#{expect := Expect}};
                        true ->
                            %% All bare entries: resolve set vs map composition via context & static types.
                            Ts = [infer_expr(Es, S0) || {bare, Es} <- Classified],
                            AllMap = lists:all(fun(X) -> is_map_static(X) orelse X === json end, Ts),
                            AnyMap = lists:any(fun(X) -> is_map_static(X) orelse X === json end, Ts),
                            if
                                Expect === set ->
                                    {Code, S1} = group(set(G), S0),
                                    {["#", Code], S1#{expect := Expect}};
                                Expect === map; is_tuple(Expect), element(1, Expect) === map; is_tuple(Expect), element(1, Expect) === dict; Expect === json ->
                                    {Code, S1} = emit_map_compose(Classified, S0),
                                    {Code, S1#{expect := Expect}};
                                AllMap ->
                                    {Code, S1} = emit_map_compose(Classified, S0),
                                    {Code, S1#{expect := Expect}};
                                not AnyMap ->
                                    {Code, S1} = group(set(G), S0),
                                    {["#", Code], S1#{expect := Expect}};
                                true ->
                                    fail(place(Open), "ambiguous #{...}: mixes map and non-map values; use => or annotate with map() or sets:set()", [])
                            end
                    end
            end
    end.

-spec classify_brace_item([element()], place()) -> {assoc, [element()]} | {proj, {[element()], element()}} | {bare, [element()]}.
classify_brace_item(Item, At) ->
    skip(Item) !== [] orelse fail(At, "a value is missing: #{A, }", []),
    case lists:any(fun(E) -> element(1, E) === '=>' end, Item) of
        true -> {assoc, Item};
        false ->
            case split_map_selector(Item) of
                {RecEs, SelGroup} -> {proj, {RecEs, SelGroup}};
                none -> {bare, Item}
            end
    end.

%% Splits `Rec[...]` where `[...]` is a trailing bracket group after a non-empty receiver expression.
-spec split_map_selector([element()]) -> none | {[element()], element()}.
split_map_selector(Item) ->
    case lists:reverse(strip(Item)) of
        [{group, {'[', _}, _, _} = Sel | RevRec] when RevRec !== [] ->
            Rec = lists:reverse(RevRec),
            case skip(Rec) of
                [] -> none;
                _ ->
                    LastRec = hd(skip(RevRec)),
                    IsReceiverEnd = case LastRec of
                        {var, _, _} -> true;
                        {atom, _, _} -> true;
                        {string, _, _} -> true;
                        {group, {O, _}, _, _} -> O in ['(', '{'];
                        _ -> false
                    end,
                    IsReceiverEnd ? {Rec, Sel} : none
            end;
        _ -> none
    end.

-spec emit_map_compose([{assoc, [element()]} | {proj, {[element()], element()}} | {bare, [element()]}], state()) -> {code(), state()}.
emit_map_compose(Entries, S) ->
    Chunks = group_assoc_chunks(Entries, []),
    {Codes, S1} = lists:mapfoldl(fun lower_compose_chunk/2, S, Chunks),
    case {Chunks, Codes} of
        {[{bare, _}], [C1]} -> {["maps:merge(#{}, ", C1, ")"], S1};
        {_, [C1]} -> {C1, S1};
        {_, [C1 | Rest]} ->
            Merged = lists:foldl(fun(Next, Acc) -> ["maps:merge(", Acc, ", ", Next, ")"] end, C1, Rest),
            {Merged, S1}
    end.

-spec group_assoc_chunks([ks_val()], [ks_val()]) -> [ks_val()].
group_assoc_chunks([], Acc) -> lists:reverse(Acc);
group_assoc_chunks([{assoc, A} | T], [{assoc_group, As} | Acc]) ->
    group_assoc_chunks(T, [{assoc_group, As ++ [A]} | Acc]);
group_assoc_chunks([{assoc, A} | T], Acc) ->
    group_assoc_chunks(T, [{assoc_group, [A]} | Acc]);
group_assoc_chunks([Other | T], Acc) ->
    group_assoc_chunks(T, [Other | Acc]).

-spec lower_compose_chunk(ks_val(), state()) -> {code(), state()}.
lower_compose_chunk({assoc_group, Items}, S) ->
    {Parts, S1} = lists:mapfoldl(fun inside/2, S, Items),
    {["#{", lists:join(",", Parts), "}"], S1};
lower_compose_chunk({bare, Es}, S) ->
    inside(Es, S);
lower_compose_chunk({proj, {RecEs, {group, Open, SelInside, _}}}, S) ->
    RecT = infer_expr(RecEs, S),
    IsJson = has_text_keys(RecT),
    {RecCode, S1} = inside(RecEs, S),
    case skip(SelInside) of
        [] ->
            {["maps:with([], ", RecCode, ")"], S1};
        _ ->
            SelItems = commas(SelInside, []),
            Parsed = [parse_selector_item(It, place(Open), IsJson) || It <- SelItems],
            HasInc = lists:any(fun({Kind, _}) -> Kind === include end, Parsed),
            HasExc = lists:any(fun({Kind, _}) -> Kind === exclude end, Parsed),
            HasInc andalso HasExc andalso fail(place(Open), "cannot mix inclusion and exclusion (~~) in the same map selector", []),
            FunName = HasExc ? "maps:without" : "maps:with",
            {KeyCodes, S2} = lists:mapfoldl(fun({_, KeyEs}, Sx) -> inside(KeyEs, Sx) end, S1, Parsed),
            KeysList = ["[", lists:join(", ", KeyCodes), "]"],
            case is_pure(RecEs, S) orelse is_pure(SelInside, S) of
                true -> {[FunName, "(", KeysList, ", ", RecCode, ")"], S2};
                false ->
                    {V, S3} = variable(S2),
                    {["begin ", V, " = ", RecCode, ", ", FunName, "(", KeysList, ", ", V, ") end"], S3}
            end
    end.

-spec parse_selector_item([element()], place(), boolean()) -> {include | exclude, [element()]}.
parse_selector_item(Item, At, IsJson) ->
    Core = strip(Item),
    Core !== [] orelse fail(At, "empty key in map selector", []),
    {Kind, KeyEs} = case Core of
        [{'~', _} | Rest] ->
            skip(Rest) !== [] orelse fail(At, "missing key after ~~ in map selector", []),
            {exclude, strip(Rest)};
        [{sigil_prefix, _, ''}, {string, _, _} = Str, {sigil_suffix, _, []}] ->
            {exclude, [Str]};
        _ ->
            {include, Core}
    end,
    KeyEs1 = case {IsJson, KeyEs} of
        {true, [{atom, Loc, A}]} -> [make_str_tok(Loc, A)];
        {true, [{Word, Loc}]} -> erl_scan:reserved_word(Word) ? [make_str_tok(Loc, Word)] : KeyEs;
        _ -> KeyEs
    end,
    {Kind, KeyEs1}.

-spec utf8_string(element(), [element()]) -> {code(), [element()]}.
utf8_string(First, T) ->
    {More, Rest} = adjacent_strings(T, []),
    case More of
        [] -> {utf8_string_one(First), Rest};
        _ -> {["<<", text(First), "/utf8", [[",", [text(E) || E <- Sp], text(S), "/utf8"] || {Sp, S} <- More], ">>"], Rest}
    end.

-spec utf8_string_one(element()) -> code().
utf8_string_one({string, _, []} = E) ->
    case lines(text(E)) of
        0 -> "<<>>";
        N -> ["<<>>", lists:duplicate(N, $\n)]
    end;
utf8_string_one(E) -> ["<<", text(E), "/utf8>>"].

-spec adjacent_strings([element()], [{[element()], element()}]) -> {[{[element()], element()}], [element()]}.
adjacent_strings(Es, Acc) ->
    {Sp, Rest} = lists:splitwith(fun is_space/1, Es),
    case Rest of
        [{string, _, _} = S | T] -> adjacent_strings(T, [{Sp, S} | Acc]);
        _ -> {lists:reverse(Acc), Es}
    end.

-spec regex_literal(erlang:string(), code(), erlang:string(), place()) -> code().
regex_literal(Value, Source, Suffix, At) ->
    Flags = lists:usort([regex_flag(C, At) || C <- Suffix]),
    Opts = [unicode, ucp | Flags],
    case re:compile(unicode:characters_to_binary(Value), Opts) of
        {ok, _} ->
            Lines = lines(Source),
            ["{regex, <<", io_lib:write_string(Value), "/utf8>>, ", io_lib:format("~0tp", [Opts]), "}", lists:duplicate(Lines, $\n)];
        {error, {Msg, Pos}} ->
            fail(At, "invalid regex: ~ts (at position ~w)", [Msg, Pos])
    end.

-spec regex_flag(char(), place()) -> atom().
regex_flag($i, _) -> caseless;
regex_flag($m, _) -> multiline;
regex_flag($s, _) -> dotall;
regex_flag($x, _) -> extended;
regex_flag($u, _) -> ungreedy;
regex_flag(C, At) -> fail(At, "unknown regex flag ~c in ~~r (valid: i, m, s, x, u)", [C]).

-spec group(element(), state()) -> {code(), state()}.
group({group, {atom, _, 'for'} = Open, Inside, _}, S) ->
    for_generator(place(Open), Inside, S);
group({group, Open, Inside, Close} = G, S) ->
    case {element(1, Open), query(Inside)} of
        {'[', true} -> query(list, G, S);
        {'[', false} ->
            case is_lazy_query(Inside) of
                true ->
                    [{atom, _, lazy} = Lazy | T] = skip(Inside),
                    lazy_query(place(Lazy), T, S);
                false ->
                    {Code, S1} = inside(Inside, S),
                    {[text(Open), Code, text(Close)], S1}
            end;
        {'<<', true} -> query(binary, G, S);
        {'<<', false} ->
            {Code, S1} = bitstring_inside(Inside, S),
            {[text(Open), Code, text(Close)], S1};
        {'begin', _} ->
            {Code, S1} = walk_body(Inside, S),
            {[text(Open), Code, text(Close)], S1};
        {'maybe', _} ->
            {Code, S1} = walk_maybe(Inside, S),
            {[text(Open), Code, text(Close)], S1};
        {'try', _} ->
            {Code, S1} = walk_try(Inside, S),
            {[text(Open), Code, text(Close)], S1};
        {'case', _} ->
            {Code, S1} = walk_case(Inside, S),
            {[text(Open), Code, text(Close)], S1};
        {'fun', _} ->
            {Code, S1} = walk_fun(Inside, S),
            {[text(Open), Code, text(Close)], S1};
        {O, _} ->
            {Code, S1} = O in ['(', '[', '{'] ? inside(Inside, S) : walk(Inside, S),
            {[text(Open), Code, text(Close)], S1}
    end.

%% -------------------------------------------------------------------
%% Simplified binary construction and binary query projections (#179):
%%   binary { "a", 10, [<<"b">>, 67] }
%%   binary { from C in P.bytes() select ... }
%% -------------------------------------------------------------------

-spec binary_block(place(), [element()], state()) -> {code(), state()}.
binary_block(At, Inside, S) ->
    case query(Inside) of
        true ->
            {Inside1, UsesFrag} = rewrite_binary_query(Inside, At),
            S0 = UsesFrag ? use(bin_frag, S) : S,
            query(binary, {group, token('<<', At), Inside1, token('>>', At)}, S0);
        false ->
            case skip(Inside) of
                [] -> {"<<>>", S};
                _ ->
                    Frags = commas(Inside, []),
                    {Parts, S1} = lists:mapfoldl(fun(F, Sx) ->
                        {FC, Sy} = walk(F, Sx),
                        {["('~bin_frag'(", FC, "))/binary"], use(bin_frag, Sy)}
                    end, S, Frags),
                    {["<<", lists:join(", ", Parts), ">>"], S1}
            end
    end.

%% Rewrites `from Pat in Src.bytes()` -> `from <<Pat>> in Src` (zero intermediate list)
%% and wraps `select Expr` as `select <<('~bin_frag'(Expr))/binary>>` (unless already <<...>>).
-spec rewrite_binary_query([element()], place()) -> {[element()], boolean()}.
rewrite_binary_query(Inside, At) ->
    {Sp0, [From | Rest]} = lists:splitwith(fun is_space/1, Inside),
    Clauses = clauses(Rest, from, place(From), [], false),
    {Rewritten, UsesFrag} = rewrite_bq_clauses(Clauses, At, false),
    {Sp0 ++ Rewritten, UsesFrag}.

-spec rewrite_bq_clauses([{atom(), place(), [element()]}], place(), boolean()) -> {[element()], boolean()}.
rewrite_bq_clauses([], _, Used) -> {[], Used};
rewrite_bq_clauses([{from, At1, PatEs}, {in, At2, SrcEs} | Rest], TopAt, Used) ->
    case strip_bytes_call(SrcEs) of
        {ok, BaseSrc} ->
            BinPat = case strip(PatEs) of
                [{group, {'<<', _}, _, _}] -> PatEs;
                _ -> [space(), {group, token('<<', At1), strip(PatEs), token('>>', At1)}, space()]
            end,
            {Rest1, Used1} = rewrite_bq_clauses(Rest, TopAt, Used),
            {[token(from, At1) | BinPat] ++ [token(in, At2), space() | BaseSrc] ++ [space() | Rest1], Used1};
        no ->
            {Rest1, Used1} = rewrite_bq_clauses(Rest, TopAt, Used),
            {[token(from, At1) | PatEs] ++ [token(in, At2) | SrcEs] ++ Rest1, Used1}
    end;
rewrite_bq_clauses([{select, At1, SelEs} | Rest], TopAt, Used) ->
    {Sel1, Used1} = case strip(SelEs) of
        [{group, {'<<', _}, _, _}] -> {SelEs, Used};
        _ ->
            Wrapped = [space(), {group, token('<<', At1),
                [{group, token('(', At1),
                    [{helper, erl_anno:set_text(str("'~bin_frag'"), erl_anno:new(At1)), bin_frag},
                     {group, token('(', At1), strip(SelEs), token(')', At1)}],
                    token(')', At1)},
                 token('/', At1), token({atom, binary}, At1)],
                token('>>', At1)}],
            {Wrapped, true}
    end,
    {Rest1, Used2} = rewrite_bq_clauses(Rest, TopAt, Used1),
    {[token(select, At1) | Sel1] ++ Rest1, Used2};
rewrite_bq_clauses([{W, At1, Es} | Rest], TopAt, Used) ->
    {Rest1, Used1} = rewrite_bq_clauses(Rest, TopAt, Used),
    {[token(W, At1) | Es] ++ Rest1, Used1}.

-spec strip_bytes_call([element()]) -> {ok, [element()]} | no.
strip_bytes_call(SrcEs) ->
    case lists:reverse(strip(SrcEs)) of
        [{group, {'(', _}, Args, _}, {atom, _, bytes}, {'.', _} | RevBase] when RevBase !== [] ->
            skip(Args) === [] ? {ok, lists:reverse(RevBase)} : no;
        _ -> no
    end.

%% -------------------------------------------------------------------
%% Native generators (for Pat in Source do ... yield ... end) and
%% lazy Kylix Query (lazy from ... select ...) integrated with kylix_stream (#178).
%% -------------------------------------------------------------------

-spec take_lazy_query([element()], [element()]) -> {[element()], [element()]}.
take_lazy_query(Es, Acc) -> take_lazy_query(Es, false, Acc).

-spec take_lazy_query([element()], SeenSelect :: boolean(), [element()]) -> {[element()], [element()]}.
take_lazy_query([], _, Acc) -> {Acc.reverse(), []};
take_lazy_query([{',', _} | _] = Es, true, Acc) -> {Acc.reverse(), Es};
take_lazy_query([{K, _} | _] = Es, _, Acc) when K in [';', dot, 'of', 'after', 'catch', 'end', ')', ']', '}'] ->
    {Acc.reverse(), Es};
take_lazy_query([{atom, _, select} = E | T], _, Acc) -> take_lazy_query(T, true, [E | Acc]);
take_lazy_query([E | T], SeenSelect, Acc) -> take_lazy_query(T, SeenSelect, [E | Acc]).

-spec stream_source_code([element()], state()) -> {code(), state()}.
stream_source_code(SrcEs, S) ->
    Stripped = strip(SrcEs),
    case bounds(Stripped) of
        {A, Op, B, _} ->
            {ACode, S1} = walk(A, S),
            {BCode, S2} = walk(B, S1),
            {EndV, S3} = variable(S2),
            {NV, S4} = variable(S3),
            Cmp = Op === '..' ? "=<" : "<",
            Code = ["(fun(", EndV, ") -> [{unfold, fun(", NV, ") when ", NV, " ", Cmp, " ", EndV,
                    " -> {", NV, ", ", NV, " + 1}; (_) -> done end, ", ACode, "}] end)(", BCode, ")"],
            {Code, S4};
        none ->
            case Stripped of
                [{atom, _, file}, {':', _}, {atom, _, lines}, {group, {'(', _}, PathEs, _}] ->
                    {PathCode, S1} = walk(PathEs, S),
                    {["[{file, ", PathCode, "}, lines]"], S1};
                _ ->
                    {SrcCode, S1} = walk(SrcEs, S),
                    {["'~stream_src'(", SrcCode, ")"], use(stream_src, S1)}
            end
    end.

-spec for_generator(place(), [element()], state()) -> {code(), state()}.
for_generator(At, Inside, S) ->
    case lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === do), Inside) of
        {Header, [_ | Body]} ->
            case lists:splitwith(E -> not (element(1, E) === atom andalso element(3, E) === in), Header) of
                {PatEs, [_ | SrcEs]} ->
                    skip(PatEs) !== [] andalso skip(SrcEs) !== []
                        orelse fail(At, "for needs pattern and source: for X in Source do yield X end", []),
                    {Pat1, _, S0} = rewrite_pat(PatEs, any, S),
                    {PatCode, S1} = walk(Pat1, S0),
                    {SrcCode, S2} = stream_source_code(SrcEs, S1),
                    case strip(Body) of
                        [{atom, _, yield} | YieldEs] ->
                            skip(YieldEs) !== [] orelse fail(At, "yield needs a value: yield Expr", []),
                            case has_yield(YieldEs) orelse lists:keymember(',', 1, YieldEs) of
                                false ->
                                    {YCode, S3} = walk(YieldEs, S2),
                                    {["(", SrcCode, " ++ [{map, fun(", PatCode, ") -> ", YCode, " end}])"], S3};
                                true ->
                                    for_generator_expand(At, PatCode, SrcCode, Body, S2)
                            end;
                        _ ->
                            for_generator_expand(At, PatCode, SrcCode, Body, S2)
                    end;
                _ -> fail(At, "for needs in: for X in Source do yield X end", [])
            end;
        _ -> fail(At, "for needs do ... end: for X in Source do yield X end", [])
    end.

-spec for_generator_expand(place(), code(), code(), [element()], state()) -> {code(), state()}.
for_generator_expand(At, PatCode, SrcCode, Body, S) ->
    {YieldVar, S1} = variable(S),
    Body1 = rewrite_yields(Body, YieldVar, At),
    {BodyCode, S2} = walk_body(Body1, S1),
    Code = ["(", SrcCode, " ++ [{expand, fun(", PatCode, ") -> '~gen'(fun(", YieldVar, ") -> ", BodyCode, " end) end}])"],
    {Code, use(gen, S2)}.

-spec has_yield([element()]) -> boolean().
has_yield([{atom, _, yield} | _]) -> true;
has_yield([{group, _, Inside, _} | T]) -> has_yield(Inside) orelse has_yield(T);
has_yield([_ | T]) -> has_yield(T);
has_yield([]) -> false.

-spec rewrite_yields([element()], code(), place()) -> [element()].
rewrite_yields([], _, _) -> [];
rewrite_yields([{atom, _, yield} = Y | T], YieldVar, At) ->
    {Expr, Rest} = lists:splitwith(E -> element(1, E) not in [',', ';', dot, 'of', 'after', 'catch', 'end'], T),
    skip(Expr) !== [] orelse fail(place(Y), "yield needs a value: yield Expr", []),
    Expr1 = rewrite_yields(Expr, YieldVar, At),
    [token({var, atom_join(YieldVar)}, place(Y)), {group, token('(', At), strip(Expr1), token(')', At)} | rewrite_yields(Rest, YieldVar, At)];
rewrite_yields([{group, Open, Inside, Close} | T], YieldVar, At) ->
    [{group, Open, rewrite_yields(Inside, YieldVar, At), Close} | rewrite_yields(T, YieldVar, At)];
rewrite_yields([E | T], YieldVar, At) -> [E | rewrite_yields(T, YieldVar, At)].

-spec lazy_query(place(), [element()], state()) -> {code(), state()}.
lazy_query(At, QEs, S) ->
    [{atom, _, from} = From | Rest] = skip(QEs),
    RawClauses = clauses(Rest, from, place(From), [], false),
    Clauses = pair_lazy_sources(RawClauses, At),
    case Clauses of
        [{lazy_src, _, Pat0Es, Src0Es} | MoreClauses] ->
            Src0T = infer_expr(Src0Es, S),
            Elem0T = case Src0T of {list, ET} -> ET; json -> json; _ -> any end,
            {Pat0Rew, _, S0} = rewrite_pat(Pat0Es, Elem0T, S),
            {Pat0Code, S1} = walk(Pat0Rew, S0),
            {Src0Code, S2} = stream_source_code(Src0Es, S1),
            Env1 = bind_pattern(Pat0Es, Elem0T, map_get(env, S2)),
            {Steps1, _FinalPat, S3} = lists:foldl(fun(Cl, {AccSteps, CPat, Sx}) ->
                lazy_clause(Cl, CPat, AccSteps, Sx)
            end, {[], Pat0Code, S2#{env := Env1}}, MoreClauses),
            S4 = S3#{env := map_get(env, S)},
            case Steps1 of
                [] -> {Src0Code, S4};
                _ -> {["(", Src0Code, " ++ [", lists:join(", ", lists:reverse(Steps1)), "])"], S4}
            end;
        _ -> fail(At, "lazy from needs Pattern in Source", [])
    end.

-spec pair_lazy_sources([{atom(), place(), [element()]}], place()) -> [ks_val()].
pair_lazy_sources([], _) -> [];
pair_lazy_sources([{from, At, PatEs}, {in, _, SrcEs} | Rest], TopAt) ->
    case commas(SrcEs, []) of
        [Src0] -> [{lazy_src, At, PatEs, Src0} | pair_lazy_sources(Rest, TopAt)];
        [Src0 | ExtraPats] ->
            [{lazy_src, At, PatEs, Src0} | pair_lazy_comma_in(ExtraPats, Rest, At, TopAt)]
    end;
pair_lazy_sources([{from, At, _} | _], _) ->
    fail(At, "lazy from needs Pattern in Source", []);
pair_lazy_sources([Other | Rest], TopAt) ->
    [Other | pair_lazy_sources(Rest, TopAt)].

-spec pair_lazy_comma_in([[element()]], [{atom(), place(), [element()]}], place(), place()) -> [ks_val()].
pair_lazy_comma_in([PatEs], [{in, At, SrcEs} | Rest], _, TopAt) ->
    pair_lazy_sources([{from, At, PatEs}, {in, At, SrcEs} | Rest], TopAt);
pair_lazy_comma_in([PatEs | More], [{in, At, SrcEs} | Rest], _, TopAt) ->
    [{lazy_src, At, PatEs, SrcEs} | pair_lazy_comma_in(More, Rest, At, TopAt)];
pair_lazy_comma_in(_, _, At, _) ->
    fail(At, "lazy from needs Pattern in Source", []).

-spec add_lazy_nested([element()], [element()], code(), [code()], state()) -> {[code()], code(), state()}.
add_lazy_nested(PEs, SEs, CurPat, AccSteps, S) ->
    ST = infer_expr(SEs, S),
    ET = case ST of {list, T} -> T; json -> json; _ -> any end,
    {PRew, _, S0} = rewrite_pat(PEs, ET, S),
    {PCode, S1} = walk(PRew, S0),
    {SCode, S2} = case bounds(strip(SEs)) of
        {A, Op, B, _} ->
            {ACode, Sa} = walk(A, S1),
            {BCode, Sb} = walk(B, Sa),
            EndCode = Op === '..' ? BCode : ["(", BCode, ") - 1"],
            {["'~range'(", ACode, ", ", EndCode, ")"], use(range, Sb)};
        none ->
            {SC, Sa} = walk(SEs, S1),
            {["'~stream_list'(", SC, ")"], use(stream_src, use(stream_list, Sa))}
    end,
    Env1 = bind_pattern(PEs, ET, map_get(env, S2)),
    {OuterV, S3} = variable(S2#{env := Env1}),
    NewPat = ["{", CurPat, ", ", PCode, "}"],
    Step = ["{expand, fun(", CurPat, " = ", OuterV, ") -> [{", OuterV, ", ", PCode, "} || ", PCode, " <- ", SCode, "] end}"],
    {[Step | AccSteps], NewPat, S3}.

-spec lazy_clause(ks_val(), code(), [code()], state()) -> {[code()], code(), state()}.
lazy_clause({lazy_src, _, PEs, SEs}, CurPat, AccSteps, S) ->
    add_lazy_nested(PEs, SEs, CurPat, AccSteps, S);
lazy_clause({where, _, Es}, CurPat, AccSteps, S) ->
    lists:foldl(fun(CondEs, {Acc, CPat, Sx}) ->
        {CCode, Sy} = walk(CondEs, Sx),
        {[["{filter, fun(", CPat, ") -> ", CCode, " end}"] | Acc], CPat, Sy}
    end, {AccSteps, CurPat, S}, commas(Es, []));
lazy_clause({'let', At, Es}, CurPat, AccSteps, S) ->
    lists:foldl(fun(BindEs, {Acc, CPat, Sx}) ->
        case lists:splitwith(E -> element(1, E) !== '=', BindEs) of
            {Lhs, [_ | Rhs]} ->
                {LCode, Sy} = walk(Lhs, Sx),
                {RCode, Sz} = walk(Rhs, Sy),
                {OuterV, Sw} = variable(Sz),
                Step = ["{map, fun(", CPat, " = ", OuterV, ") -> {", OuterV, ", ", RCode, "} end}"],
                {[Step | Acc], ["{", CPat, ", ", LCode, "}"], Sw};
            _ -> fail(At, "let needs Pattern = Expr", [])
        end
    end, {AccSteps, CurPat, S}, commas(Es, []));
lazy_clause({offset, _, Es}, CurPat, AccSteps, S) ->
    {OCode, S1} = walk(Es, S),
    {[["{drop, ", OCode, "}"] | AccSteps], CurPat, S1};
lazy_clause({limit, _, Es}, CurPat, AccSteps, S) ->
    {LCode, S1} = walk(Es, S),
    {[["{take, ", LCode, "}"] | AccSteps], CurPat, S1};
lazy_clause({select, _, Es}, CurPat, AccSteps, S) ->
    {SCode, S1} = walk(Es, S),
    {[["{map, fun(", CurPat, ") -> ", SCode, " end}"] | AccSteps], CurPat, S1};
lazy_clause({Word, At, _}, _, _, _) when Word in [orderby, groupby, join, having, distinct] ->
    fail(At, "~ts requires materialization and is not allowed in lazy from: materialize with kylix_stream:to_list/1 or use eager [from ...]", [Word]);
lazy_clause({Word, At, _}, _, _, _) ->
    fail(At, "unsupported clause ~ts in lazy from", [Word]).

%% String ++ concatenation: fuses A ++ B ++ C into a single <<Seg1, Seg2, Seg3>> when
%% at least one operand is statically string and none is statically list.
-spec try_str_concat([element()], code(), [element()], state(), state()) -> {ok, code(), [element()], state()} | no.
try_str_concat(FirstEs, FirstCode, Rest0, SOrig, S1) ->
    case collect_concat_chain([{FirstEs, FirstCode}], Rest0, S1) of
        {ok, Chain, FinalRest, SFinal} ->
            Types = [infer_expr(E, SOrig) || {E, _} <- Chain],
            case lists:member(string, Types) andalso not lists:any(fun is_list_type/1, Types) of
                true ->
                    Segs = lists:append([concat_seg(E, C) || {E, C} <- Chain]),
                    BinCode = case Segs of
                        [] -> "<<>>";
                        _ -> ["<<", lists:join(", ", Segs), ">>"]
                    end,
                    {ok, BinCode, FinalRest, SFinal};
                false -> no
            end;
        no -> no
    end.

-spec collect_concat_chain([{[element()], code()}], [element()], state()) -> {ok, [{[element()], code()}], [element()], state()} | no.
collect_concat_chain(Acc, Rest, S) ->
    {Space, AfterSpace} = lists:splitwith(fun is_space/1, Rest),
    case AfterSpace of
        [{'++', _} | AfterOp] ->
            {Space2, AfterOp2} = lists:splitwith(fun is_space/1, AfterOp),
            case operand(AfterOp2, S) of
                {Code, NextRest, S1} ->
                    case skip(NextRest) of
                        [{Op, _} | _] when Op in ['+', '-', '*', '/', 'div', 'rem', 'band', 'bor', 'bxor', 'bsl', 'bsr'] -> no;
                        _ ->
                            Consumed = lists:sublist(AfterOp2, length(AfterOp2) - length(NextRest)),
                            %% Preserve newlines from whitespace around ++
                            Nls = lists:duplicate(lines([text(E) || E <- Space ++ Space2]), $\n),
                            collect_concat_chain([{Consumed, [Nls, Code]} | Acc], NextRest, S1)
                    end;
                none -> no
            end;
        _ -> {ok, lists:reverse(Acc), Rest, S}
    end.

-spec concat_seg([element()], code()) -> [code()].
concat_seg(Es, Code) ->
    Nls = lists:duplicate(max(0, lines(Code) - lines(text_of(Es))), $\n),
    case strip(Es) of
        [{string, _, []}] -> Nls === [] ? [] : [];
        [{string, _, _} = S] -> [[Nls, text(S), "/utf8"]];
        _ -> [["(", Code, ")/binary"]]
    end.

%% case Expr of Pat1 [when G1] -> Body1; ... end
-spec walk_maybe([element()], state()) -> {code(), state()}.
walk_maybe(Inside, S) ->
    case lists:splitwith(fun(E) -> element(1, E) !== 'else' end, Inside) of
        {Body, [Else | Clauses]} ->
            {BodyCode, S1} = walk_body(Body, S),
            {ClausesCode, S2} = walk_case_clauses(Clauses, any, S1#{env => map_get(env, S)}),
            {[BodyCode, text(Else), ClausesCode], S2#{env => map_get(env, S)}};
        {Body, []} ->
            {BodyCode, S1} = walk_body(Body, S),
            {BodyCode, S1#{env => map_get(env, S)}}
    end.

-spec walk_try([element()], state()) -> {code(), state()}.
walk_try(Inside, S) ->
    case lists:splitwith(fun(E) -> not (element(1, E) in ['of', 'catch', 'after']) end, Inside) of
        {Body, Rest} ->
            {BodyCode, S1} = walk_body(Body, S),
            {RestCode, S2} = walk_try_tail(Rest, S1#{env => map_get(env, S)}),
            {[BodyCode, RestCode], S2#{env => map_get(env, S)}}
    end.

-spec walk_try_tail([element()], state()) -> {code(), state()}.
walk_try_tail([], S) -> {[], S};
walk_try_tail([{'after', _} = Kw | Body], S) ->
    {Code, S1} = walk_body(Body, S),
    {[text(Kw), Code], S1};
walk_try_tail([Kw | Rest], S) when element(1, Kw) === 'of'; element(1, Kw) === 'catch' ->
    {Section, Tail} = lists:splitwith(fun(E) -> not (element(1, E) in ['catch', 'after']) end, Rest),
    {SecCode, S1} = walk_case_clauses(Section, any, S),
    {TailCode, S2} = walk_try_tail(Tail, S1#{env => map_get(env, S)}),
    {[text(Kw), SecCode, TailCode], S2};
walk_try_tail(Rest, S) -> walk(Rest, S).

-spec walk_case([element()], state()) -> {code(), state()}.
walk_case(Inside, S) ->
    case lists:splitwith(fun(E) -> element(1, E) !== 'of' end, Inside) of
        {Expr, [Of | Clauses]} ->
            ExprT0 = infer_expr(Expr, S),
            ExprT = case ExprT0 of
                any ->
                    Pats = collect_case_pats(Clauses),
                    lists:any(fun is_empty_str_pat/1, Pats) andalso not lists:any(fun is_nil_pat/1, Pats) ? string : any;
                _ -> ExprT0
            end,
            {ExprCode, S1} = walk(Expr, S),
            {ClausesCode, S2} = walk_case_clauses(Clauses, ExprT, S1),
            {[ExprCode, text(Of), ClausesCode], S2};
        _ -> walk(Inside, S)
    end.

-spec collect_case_pats([element()]) -> [[element()]].
collect_case_pats([]) -> [];
collect_case_pats(Es) ->
    case lists:splitwith(fun(E) -> element(1, E) !== '->' end, Es) of
        {Head, [_ | T]} ->
            {_, Rest} = lists:splitwith(fun(E) -> element(1, E) !== ';' end, T),
            {Pat, _} = lists:splitwith(fun(E) -> element(1, E) !== 'when' end, Head),
            Next = case Rest of [_ | More] -> collect_case_pats(More); [] -> [] end,
            [Pat | Next];
        _ -> []
    end.

-spec walk_case_clauses([element()], static_type(), state()) -> {code(), state()}.
walk_case_clauses([], _, S) -> {[], S};
walk_case_clauses(Es, ExprT, S) ->
    case lists:splitwith(fun(E) -> element(1, E) !== '->' end, Es) of
        {Head, [Arrow | T]} ->
            {Body, Rest} = lists:splitwith(fun(E) -> element(1, E) !== ';' end, T),
            {Pat, Guard} = lists:splitwith(fun(E) -> element(1, E) !== 'when' end, Head),
            {Pat1, Bindings, S0} = rewrite_pat(Pat, ExprT, S),
            {Head2, BodyPre} = apply_cp_bindings(Pat1 ++ Guard, Bindings, map_get(env, S)),
            Env1 = bind_pattern(Pat, ExprT, map_get(env, S)),
            Env2 = case Guard of [{'when', _} | G] -> guard_env(G, Env1); _ -> Env1 end,
            {HeadCode, S1} = walk(Head2, S0#{env := Env2}),
            {BodyCode, S2} = walk_body(Body, S1),
            case Rest of
                [Sep | More] ->
                    {RestCode, S3} = walk_case_clauses(More, ExprT, S2#{env := map_get(env, S)}),
                    {[HeadCode, text(Arrow), BodyPre, BodyCode, text(Sep), RestCode], S3};
                [] ->
                    {[HeadCode, text(Arrow), BodyPre, BodyCode], S2#{env := map_get(env, S)}}
            end;
        _ -> walk(Es, S)
    end.

%% fun(...) -> ...; (...) -> ... end
-spec walk_fun([element()], state()) -> {code(), state()}.
walk_fun(Inside, S) ->
    {Lead, Rest} = lists:splitwith(fun is_space/1, Inside),
    case Rest of
        [{var, _, _}, {group, {'(', _}, Args, _} | _] ->
            Arity = count(Args),
            ArgTypes = infer_clause_arg_types(Rest, lists:duplicate(Arity, any)),
            {Code, S1} = walk_fun_clauses(Rest, ArgTypes, S),
            {[[text(E) || E <- Lead], Code], S1};
        [{group, {'(', _}, Args, _} | _] ->
            Arity = count(Args),
            ArgTypes = infer_clause_arg_types(Rest, lists:duplicate(Arity, any)),
            {Code, S1} = walk_clauses(Rest, ArgTypes, S),
            {[[text(E) || E <- Lead], Code], S1};
        _ -> walk(Inside, S)
    end.

-spec walk_fun_clauses([element()], [static_type()], state()) -> {code(), state()}.
walk_fun_clauses([], _, S) -> {[], S};
walk_fun_clauses(Es, ArgTypes, S) ->
    case lists:splitwith(fun(E) -> element(1, E) !== '->' end, Es) of
        {Head, [Arrow | T]} ->
            {Body, Rest} = lists:splitwith(fun(E) -> element(1, E) !== ';' end, T),
            {Lead, HRest} = lists:splitwith(fun is_space/1, Head),
            {Head1, Bindings, Env, S0} = case HRest of
                [{var, _, _} = Name, {group, {'(', _} = O, Args, C} | After] ->
                    {Args1, Bs, Sx} = rewrite_arg_list(Args, ArgTypes, S),
                    {Lead ++ [Name, {group, O, Args1, C} | After], Bs,
                     clause_env_args(Args, After, ArgTypes, map_get(env, S)), Sx};
                _ -> {Head, [], map_get(env, S), S}
            end,
            {Head2, BodyPre} = apply_cp_bindings(Head1, Bindings, map_get(env, S)),
            {HeadCode, S1} = walk(Head2, S0#{env := Env}),
            {BodyCode, S2} = walk_body(Body, S1),
            case Rest of
                [Sep | More] ->
                    {RestCode, S3} = walk_fun_clauses(More, ArgTypes, S2#{env := map_get(env, S)}),
                    {[HeadCode, text(Arrow), BodyPre, BodyCode, text(Sep), RestCode], S3};
                [] ->
                    {[HeadCode, text(Arrow), BodyPre, BodyCode], S2#{env := map_get(env, S)}}
            end;
        _ -> walk(Es, S)
    end.

-spec bitstring_inside([element()], state()) -> {code(), state()}.
bitstring_inside(Inside, S) ->
    case lists:splitwith(E -> element(1, E) !== '||', Inside) of
        {Segs, [Bars | Quals]} ->
            {SegCode, S1} = bitstring_segments(Segs, S),
            {QualCode, S2} = walk(Quals, S1),
            {[SegCode, text(Bars), QualCode], S2};
        {Segs, []} ->
            bitstring_segments(Segs, S)
    end.

-spec bitstring_segments([element()], state()) -> {code(), state()}.
bitstring_segments(Es, S) ->
    case skip(Es) of
        [] -> {[text(E) || E <- Es], S};
        _ ->
            {Parts, S1} = lists:mapfoldl(fun bitstring_segment/2, S, commas(Es, [])),
            {lists:join(",", Parts), S1}
    end.

-spec bitstring_segment([element()], state()) -> {code(), state()}.
bitstring_segment(Seg, S) ->
    {Lead, Rest} = lists:splitwith(fun is_space/1, Seg),
    case Rest of
        [{string, _, _} = Str | After] ->
            {MoreStrs, AfterAll} = take_raw_strings(After, [Str]),
            case skip(AfterAll) of
                [] -> {[text(E) || E <- Seg], S};
                [{O, _} | _] when O === '/'; O === ':' ->
                    {AfterCode, S1} = walk(AfterAll, S),
                    {[[text(E) || E <- Lead], [text(E) || E <- MoreStrs], AfterCode], S1};
                _ -> walk(Seg, S)
            end;
        _ -> walk(Seg, S)
    end.

-spec take_raw_strings([element()], [element()]) -> {[element()], [element()]}.
take_raw_strings(Es, Acc) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Es),
    case Rest of
        [{string, _, _} = S | T] -> take_raw_strings(T, [S | lists:reverse(Space, Acc)]);
        _ -> {lists:reverse(Acc), Es}
    end.

%% Kind: plain, sugar, or one that is a sugar too: {field, Key, Map}, {index, Idx, Container, RecT}, or a chain of each/5.
-spec after_it(code(), plain | sugar | {field, Key :: code(), Map :: code()} | {index, Idx :: code(), Container :: code(), static_type()} | chain(), static_type(), [element()], state()) -> {code(), [element()], state()}.
after_it(Code, Kind, RecT, Es, S = #{params := Params, specs := Specs}) ->
    {Space, T} = lists:splitwith(fun is_space/1, Es),
    Value = [Code | [text(E) || E <- Space]],
    %% A call can not be followed by these without parentheses.
    Whole = if Kind === plain -> Value; true -> ["(", Code, ")" | [text(E) || E <- Space]] end,
    IsJson = has_text_keys(RecT),
    case T of
        [{group, {'[', _} = Open, Inside, _} | T1] when Space === [] ->
            {IdxCode, S1} = index_expr(Inside, place(Open), S),
            IsCoalesce = case skip(T1) of
                [{'?', _}, {'?', _}, {var, _, X} | _] when Params !== [] -> not (X in Params);
                [{'?', _}, {'?', _} | _] -> true;
                _ -> false
            end,
            {Call, S2} = case IsCoalesce of
                true -> {"", S1};
                false -> index_code_typed(strict, RecT, Inside, IdxCode, Value, S1)
            end,
            NextT = index_return_type(RecT, Inside),
            after_it(Call, {index, IdxCode, Value, RecT}, NextT, T1, S2);
        [{'?', _}, {group, {'[', _} = Open, Inside, _} | T1] ->
            {IdxCode, S1} = index_expr(Inside, place(Open), S),
            {Call, S2} = index_code_typed(optional, RecT, Inside, IdxCode, Value, S1),
            NextT = index_return_type(RecT, Inside),
            after_it(Call, sugar, NextT, T1, S2);
        [{'.', _}, {atom, _, M}, {':', _}, {atom, _, F}, {group, {'(', _}, Args, _} | T1] ->
            {Call, S1} = explicit(M, F, Value, Args, S), after_it(Call, sugar, any, T1, S1);
        [{'.', _}, {atom, _, F} = At, {group, {'(', _}, Args, _} | T1] ->
            NextT = method_return_type(F, count(Args), RecT),
            case each(F, Kind, Value, Args, S) of
                none -> {Call, S1} = straight(F, Kind, Value, Args, place(At), RecT, S), after_it(Call, sugar, NextT, T1, S1);
                {Chain, S1} -> {All, S2} = comprehension(Chain, S1), after_it(All, Chain, NextT, T1, S2)
            end;
        [{'.', _}, {atom, _, Field} | T1] when element(1, RecT) === record ->
            {record, RecName} = RecT,
            NextT = typed_field_static_type(RecT, Field),
            case prop_of(self, {record, RecName}, Field) of
                #{kind := computed, getter_fun := GF} ->
                    after_it([atom(GF), "(", Value, ")"], sugar, NextT, T1, S);
                #{kind := stored, has_getter := true, getter_fun := GF} ->
                    after_it([atom(GF), "(", Whole, "#", atom(RecName), ".", atom(Field), ")"], sugar, NextT, T1, S);
                _ ->
                    after_it([Whole, "#", atom(RecName), ".", atom(Field)], plain, NextT, T1, S)
            end;
        [{'.', _}, K | T1] ->
            PK = elem_prop_key(K),
            FieldT = case {RecT, K} of
                {json, _} -> json;
                {{dict, V}, _} -> V;
                {{typed_map, _, _}, _} when PK !== none -> typed_field_static_type(RecT, PK);
                {{map, Fields}, {atom, _, A}} -> maps:get(A, Fields, any);
                {{map, Fields}, {string, _, Str}} -> maps:get(unicode:characters_to_binary(Str), Fields, any);
                _ -> any
            end,
            case {RecT, PK} of
                {{typed_map, PM, TN}, _} when PK !== none ->
                    case prop_of(PM, {type, TN}, PK) of
                        #{kind := computed, getter_fun := GF} ->
                            after_it([remote_prop(PM, GF), "(", Value, ")"], sugar, FieldT, T1, S);
                        #{kind := stored, has_getter := true, getter_fun := GF} ->
                            case key_for(K, IsJson) of
                                none -> {Code, Es, S};
                                Key -> after_it([remote_prop(PM, GF), "(map_get(", Key, ", ", Value, "))"], {field, Key, Value}, FieldT, T1, S)
                            end;
                        _ ->
                            case key_for(K, IsJson) of none -> {Code, Es, S}; Key -> after_it(["map_get(", Key, ", ", Value, ")"], {field, Key, Value}, FieldT, T1, S) end
                    end;
                _ ->
                    case key_for(K, IsJson) of none -> {Code, Es, S}; Key -> after_it(["map_get(", Key, ", ", Value, ")"], {field, Key, Value}, FieldT, T1, S) end
            end;
        [{'?', _}, {'.', _}, K | T1] ->
            PK = elem_prop_key(K),
            case {key_for(K, IsJson), T1} of
                {none, _} -> {Code, Es, S};
                {_, [{group, {'(', _}, _, _} | _]} -> fail(place(K), "?. is for fields: a function needs a value", []);
                {Key, _} ->
                    case {RecT, PK} of
                        {{record, RecName}, _} when is_atom(PK) ->
                            NextT = typed_field_static_type(RecT, PK),
                            case prop_of(self, {record, RecName}, PK) of
                                #{kind := computed, getter_fun := GF} ->
                                    after_it(["'~prop_opt_computed'(fun ", atom(GF), "/1, ", Value, ")"], sugar, NextT, T1, use(prop_opt_computed, S));
                                #{kind := stored, has_getter := true, getter_fun := GF} ->
                                    after_it(["'~prop_opt_computed'(fun(R@) -> ", atom(GF), "(R@#", atom(RecName), ".", atom(PK), ") end, ", Value, ")"], sugar, NextT, T1, use(prop_opt_computed, S));
                                _ ->
                                    after_it(["'~prop_opt_computed'(fun(R@) -> R@#", atom(RecName), ".", atom(PK), " end, ", Value, ")"], sugar, NextT, T1, use(prop_opt_computed, S))
                            end;
                        {{typed_map, PM, TN}, _} when PK !== none ->
                            NextT = typed_field_static_type(RecT, PK),
                            case prop_of(PM, {type, TN}, PK) of
                                #{kind := computed, getter_fun := GF} ->
                                    after_it(["'~prop_opt_computed'(fun ", remote_prop(PM, GF), "/1, ", Value, ")"], sugar, NextT, T1, use(prop_opt_computed, S));
                                #{kind := stored, has_getter := true, getter_fun := GF} ->
                                    after_it(["'~prop_opt_stored'(", Key, ", fun ", remote_prop(PM, GF), "/1, ", Value, ")"], sugar, NextT, T1, use(prop_opt_stored, S));
                                _ ->
                                    after_it(["'~get'(", Key, ", ", Value, ")"], sugar, NextT, T1, use(get, S))
                            end;
                        _ ->
                            after_it(["'~get'(", Key, ", ", Value, ")"], sugar, value_static(RecT), T1, use(get, S))
                    end
            end;
        [{'?', _} = Q, {'?', _}, {var, _, X} | _] when Params !== [] ->
            X in Params ? {Code, Es, S} : default(Kind, Value, place(Q), tl(tl(T)), S);
        [{'?', _} = Q, {'?', _} | T1] -> default(Kind, Value, place(Q), T1, S);
        [{group, {'{', _} = Open, Inside, _} = G | T1] when Space === [] ->
            case RecT of
                {record, RecName} ->
                    Hash = ["#", atom(RecName)],
                    HasRecProps = map_size(props_of(self, {record, RecName})) > 0,
                    case HasRecProps orelse changes(Inside) of
                        true ->
                            {Code1, S1} = HasRecProps ? change_typed(Value, Hash, G, {record, RecName}, S) : change(Value, Hash, G, S),
                            after_it(Code1, sugar, {record, RecName}, T1, S1);
                        false ->
                            {Fields, S1} = group(G, S),
                            after_it([Whole, Hash, Fields], plain, {record, RecName}, T1, S1)
                    end;
                _ ->
                    fail(place(Open), "cannot update record without #name{...}: the record type of this value is not statically known", [])
            end;
        [{group, {'(', _}, Args, _} = G | T1] ->
            NextT = case RecT of
                {fun_ref, F} ->
                    Arity = count(Args),
                    case maps:is_key({F, Arity}, maps:get(functions, S, #{})) of
                        true -> ok;
                        false ->
                            check_removed_api(erlang, F, Args, place(G)),
                            check_otp_string_boundary(erlang, F, Args, place(G), S)
                    end,
                    case maps:find({F, Arity}, Specs) of {ok, {SpecArgs, Ret}} -> instantiate_spec(SpecArgs, Ret, Args, S); error -> any end;
                {remote_ref, M, F} ->
                    check_removed_api(M, F, Args, place(G)),
                    check_otp_string_boundary(M, F, Args, place(G), S),
                    remote_return_type(M, F, Args, S);
                _ -> any
            end,
            {ArgsCode, S1} = group(with_format(RecT, G), S), after_it([Whole, ArgsCode], sugar, NextT, T1, S1);
        [{'#', _} = H | T0] ->
            {Name, T1} = lists:splitwith(E -> not is_group(E, '{') andalso (is_space(E) orelse element(1, E) in ['?', atom, var, ':']), T0),
            case T1 of
                [{group, {'{', _} = Open, Inside, Close} | T2] ->
                    IsJsonMap = IsJson andalso skip(Name) === [],
                    Inside1 = IsJsonMap ? rewrite_json_map_update(Inside, RecT) : Inside,
                    G1 = {group, Open, Inside1, Close},
                    RecUpdateT = case {skip(Name), RecT} of
                        {[{atom, _, RName}], _} ->
                            map_size(props_of(self, {record, RName})) > 0 ? {record, RName} : none;
                        {[], {typed_map, _, _} = TM} -> TM;
                        _ -> none
                    end,
                    NextT = case {IsJsonMap, RecUpdateT, skip(Name)} of
                        {true, _, _} -> RecT;
                        {_, {typed_map, _, _} = TM1, _} -> TM1;
                        {_, {record, RName1}, _} -> {record, RName1};
                        {_, _, [{atom, _, RName2}]} -> {record, RName2};
                        _ -> any
                    end,
                    Hash = skip(Name) === [] ? "#" : [text(H), [text(E) || E <- Name]],
                    case RecUpdateT !== none of
                        true ->
                            {Code1, S1} = change_typed(Value, Hash, G1, RecUpdateT, S),
                            after_it(Code1, sugar, NextT, T2, S1);
                        false ->
                            case changes(Inside1) of
                                true -> {Code1, S1} = change(Value, Hash, G1, S), after_it(Code1, sugar, NextT, T2, S1);
                                false -> {Fields, T3, S1} = record([H | Name] ++ [G1 | T2], S), after_it([Whole, Fields], plain, NextT, T3, S1)
                            end
                    end;
                _ -> {Fields, T3, S1} = record(T, S), after_it([Whole, Fields], plain, any, T3, S1)
            end;
        [{':', _} | T1] ->
            {Space1, T2} = lists:splitwith(fun is_space/1, T1),
            case base(T2, S) of
                {Name, T3, S1} ->
                    NextT = case {RecT, strip(T2)} of
                        {{fun_ref, M}, [{atom, _, F} | _]} -> {remote_ref, M, F};
                        _ -> any
                    end,
                    after_it([Whole, ":", [text(E) || E <- Space1], Name], plain, NextT, T3, S1);
                none -> {[Whole], T, S}
            end;
        _ -> {Code, Es, S}
    end.

-spec key_for(element(), boolean()) -> none | code().
key_for({atom, _, A}, true) -> ["<<", io_lib:write_string(atom_to_list(A)), "/utf8>>"];
key_for({Word, _}, true) -> erl_scan:reserved_word(Word) ? ["<<", io_lib:write_string(atom_to_list(Word)), "/utf8>>"] : none;
key_for(K, _) -> key(K).

%% Structured indexed access: Expr[Index] and Expr?[Index] (#172).
-spec index_expr([element()], place(), state()) -> {code(), state()}.
index_expr(Inside, At, S) ->
    skip(Inside) === [] andalso fail(At, "an index is missing inside []", []),
    (lists:keymember('||', 1, Inside) orelse query(Inside)) andalso fail(At, "a comprehension cannot be used as an index: put a space or parentheses", []),
    (lists:keymember(',', 1, Inside) orelse lists:keymember('|', 1, Inside)) andalso fail(At, "an index must be a single expression: X[Key]", []),
    Expect = maps:get(expect, S, any),
    {IdxCode, S1} = walk(Inside, false, [], S#{expect => any}),
    {IdxCode, S1#{expect => Expect}}.

-spec index_code_typed(strict | optional, static_type(), [element()], code(), code(), state()) -> {code(), state()}.
index_code_typed(Mode, {typed_map, PM, TN}, Inside, Idx, Value, S) ->
    PK = case strip(Inside) of [KTok] -> elem_prop_key(KTok); _ -> none end,
    case PK !== none andalso prop_of(PM, {type, TN}, PK) of
        #{kind := computed, getter_fun := GF} ->
            case Mode of
                strict -> {[remote_prop(PM, GF), "(", Value, ")"], S};
                optional -> {["'~prop_opt_computed'(fun ", remote_prop(PM, GF), "/1, ", Value, ")"], use(prop_opt_computed, S)}
            end;
        #{kind := stored, has_getter := true, getter_fun := GF} ->
            case Mode of
                strict -> {[remote_prop(PM, GF), "(map_get(", Idx, ", ", Value, "))"], S};
                optional -> {["'~prop_opt_stored'(", Idx, ", fun ", remote_prop(PM, GF), "/1, ", Value, ")"], use(prop_opt_stored, S)}
            end;
        _ -> index_code(Mode, map, Idx, Value, S)
    end;
index_code_typed(Mode, RecT, _, Idx, Value, S) -> index_code(Mode, RecT, Idx, Value, S).

-spec index_code(strict | optional, static_type(), code(), code(), state()) -> {code(), state()}.
index_code(strict, map, Idx, Value, S) -> {["map_get(", Idx, ", ", Value, ")"], S};
index_code(strict, {map, _}, Idx, Value, S) -> {["map_get(", Idx, ", ", Value, ")"], S};
index_code(strict, {dict, _}, Idx, Value, S) -> {["map_get(", Idx, ", ", Value, ")"], S};
index_code(strict, {typed_map, _, _}, Idx, Value, S) -> {["map_get(", Idx, ", ", Value, ")"], S};
index_code(strict, list, Idx, Value, S) -> {["lists:nth(", Idx, ", ", Value, ")"], S};
index_code(strict, {list, _}, Idx, Value, S) -> {["lists:nth(", Idx, ", ", Value, ")"], S};
index_code(strict, tuple, Idx, Value, S) -> {["element(", Idx, ", ", Value, ")"], S};
index_code(strict, {tuple, _}, Idx, Value, S) -> {["element(", Idx, ", ", Value, ")"], S};
index_code(strict, binary, Idx, Value, S) -> {["binary:at(", Value, ", ", Idx, ")"], S};
index_code(strict, string, Idx, Value, S) -> {["binary:at(", Value, ", ", Idx, ")"], S};
index_code(strict, _, Idx, Value, S) -> {["'~at'(", Idx, ", ", Value, ")"], use(at, S)};
index_code(optional, map, Idx, Value, S) -> {["maps:get(", Idx, ", ", Value, ", undefined)"], S};
index_code(optional, {map, _}, Idx, Value, S) -> {["maps:get(", Idx, ", ", Value, ", undefined)"], S};
index_code(optional, {dict, _}, Idx, Value, S) -> {["maps:get(", Idx, ", ", Value, ", undefined)"], S};
index_code(optional, {typed_map, _, _}, Idx, Value, S) -> {["maps:get(", Idx, ", ", Value, ", undefined)"], S};
index_code(optional, _, Idx, Value, S) -> {["'~at_opt'(", Idx, ", ", Value, ")"], use(at_opt, S)}.

-spec index_return_type(static_type(), [element()]) -> static_type().
index_return_type(json, _) -> json;
index_return_type({dict, V}, _) -> V;
index_return_type({list, ElemT}, _) -> ElemT;
index_return_type(binary, _) -> integer;
index_return_type(string, _) -> integer;
index_return_type({typed_map, _, _} = TM, Inside) ->
    case strip(Inside) of
        [KTok] -> case elem_prop_key(KTok) of none -> any; PK -> typed_field_static_type(TM, PK) end;
        _ -> any
    end;
index_return_type({map, Fields}, Inside) ->
    case strip(Inside) of
        [{atom, _, A}] -> maps:get(A, Fields, any);
        [{string, _, Str}] -> maps:get(unicode:characters_to_binary(Str), Fields, any);
        _ -> any
    end;
index_return_type({tuple, Elems}, Inside) ->
    case strip(Inside) of
        [{integer, _, I}] when I >= 1, I =< length(Elems) -> lists:nth(I, Elems);
        _ -> any
    end;
index_return_type(_, _) -> any.

%% -------------------------------------------------------------------
%% Map#{n += 1, address.city := X}
%%
%% As Map#{n := map_get(n, Map) + (1), address := (map_get(address, Map))#{city := X}}: the form that the VM changes in
%% place. The same with the fields of a record.
%% -------------------------------------------------------------------

%% {Key, Signs, Value}: the first := => or = that is there, and what is before = in += -= *= ++=.
-spec field([element()]) -> none | {[element()], Signs :: [atom()], [element()]}.
field(Es) ->
    case lists:splitwith(E -> element(1, E) not in ['=>', ':=', '='], Es) of
        {_, []} -> none;
        {Key, [{'=', _} | V]} ->
            case Key.reverse() of
                [{Sign, _} | K] when Sign in ['+', '-', '*', '++'] -> {K.reverse(), [Sign], V};
                _ -> {Key, [], V}
            end;
        {Key, [_ | V]} -> {Key, [], V}
    end.

%% address.city or "metadata"."name": static path; Var.id is a key as any other.
-spec path([element()]) -> none | {First :: element(), Rest :: [element()]}.
path(Key) ->
    case strip(Key) of
        [K, {'.', _}, K1 | T] ->
            key(K) === none orelse key(K1) === none orelse is_group_first(T) ? none : {K, [K1 | T]};
        _ -> none
    end.

-spec is_group_first([element()]) -> boolean().
is_group_first(Es) -> case skip(Es) of [{group, _, _, _} | _] -> true; _ -> false end.

-spec changes([element()]) -> boolean().
changes(Inside) -> commas(Inside, []).any(F -> case field(F) of {_, [_], _} -> true; {Key, _, _} -> path(Key) !== none; none -> false end).

%% Hash: # or #name. What is not a variable is only evaluated once.
-spec change(Value :: code(), Hash :: code(), element(), state()) -> {code(), state()}.
change(Value, Hash, G, S) ->
    Text = str(Value),
    case re:run(Text, "^[A-Z_][A-Za-z0-9_@]*\\s*$", [{capture, none}]) of
        match -> change(string:trim(Text), Value, Hash, G, S);
        nomatch ->
            {V, S1} = variable(S),
            {Code, S2} = change(V, V, Hash, G, S1),
            %% A macro may be twice in a function.
            S.define ? {["(fun(", V, ") -> ", Code, " end)(", Value, ")"], S2} : {["case ", Value, " of ", V, " -> ", Code, " end"], S2}
    end.

-spec change(Map :: code(), Whole :: code(), Hash :: code(), element(), state()) -> {code(), state()}.
change(Map, Whole, Hash, {group, Open, Inside, Close}, S) ->
    Fields = together(commas(Inside, []), []),
    once_each(Fields),
    {Code, S1} = lists:mapfoldl((F, Acc) -> change_field(F, Map, Hash, Acc), S, Fields),
    {[Whole, Hash, text(Open), lists:join(",", Code), text(Close)], S1}.

%% The fields with the same start, that are one after the other, are one field: {First, [Field without it]}.
-spec together([[element()]], Acc) -> Acc when Acc :: [[element()] | {element(), [[element()]]}].
together([F | T], Acc) ->
    Path = case field(F) of {Key, _, _} -> path(Key); none -> none end,
    case {Path, Acc} of
        {none, _} -> together(T, [F | Acc]);
        {{K, _}, [{K0, Fs} | Acc1]} ->
            case key_id(K) =:= key_id(K0) of
                true -> together(T, [{K0, Fs ++ [without_first(F)]} | Acc1]);
                false -> together(T, [{K, [without_first(F)]} | Acc])
            end;
        {{K, _}, _} -> together(T, [{K, [without_first(F)]} | Acc])
    end;
together([], Acc) -> Acc.reverse().

-spec without_first([element()]) -> [element()].
without_first(F) ->
    {Space, [_, _ | T]} = lists:splitwith(fun is_space/1, F),
    Space ++ case T of
        [K | Rest] ->
            IsMore = case Rest of [{'.', _} | _] -> true; _ -> false end,
            case IsMore of
                true -> T;
                false ->
                    case K of
                        {string, _, _} -> [{raw, key(K)} | Rest];
                        {Word, _} -> erl_scan:reserved_word(Word) ? [{raw, key(K)} | Rest] : T;
                        _ -> T
                    end
            end;
        _ -> T
    end.

%% Two changes of the same key would both start from the old value, and only the last one would stay.
-spec once_each([[element()] | {element(), [[element()]]}]) -> [].
once_each(Fields) ->
    Keys = [case F of
        {K, _} -> {true, place(K), key_id(K), text_of([K])};
        _ -> case field(F) of {Key, Signs, _} when Key !== [] -> {Signs !== [], place(hd(Key)), field_key_id(strip(Key)), text_of(strip(Key))}; _ -> {false, none, none, none} end
    end || F <- Fields],
    [fail(At, "~ts is here twice: write its changes only once, and together", [Label]) || {true, At, Id, Label} <- Keys, length([1 || {_, _, Id1, _} <- Keys, Id1 =:= Id]) > 1].

-spec key_id(element()) -> ks_val().
key_id({atom, _, A}) -> {atom, A};
key_id({string, _, S}) -> {binary, unicode:characters_to_binary(S)};
key_id({Word, _}) -> erl_scan:reserved_word(Word) ? {atom, Word} : {other, Word};
key_id(E) -> {other, text_of([E])}.

-spec field_key_id([element()]) -> ks_val().
field_key_id(Ks) ->
    case single_static_key(Ks) of
        {ok, Id, _, _, _} -> Id;
        none -> {other, text_of(Ks)}
    end.

-spec text_of([element()]) -> erlang:string().
text_of(Es) -> str([text(E) || E <- Es]).

-spec change_field([element()] | {element(), [[element()]]}, Map :: code(), Hash :: code(), state()) -> {code(), state()}.
change_field({K, Fields}, Map, Hash, S) ->
    {Space, _} = lists:splitwith(fun is_space/1, hd(Fields)),
    KCode = key(K),
    Open = {'{', element(2, token('{', place(K)))},
    Inside = lists:append(lists:join([token(',', place(K))], [skip(hd(Fields)) | tl(Fields)])),
    {Code, S1} = change(value_of(KCode, Map, Hash), ["(", value_of(KCode, Map, Hash), ")"], "#", {group, Open, Inside, token('}', place(K))}, S),
    {[[text(E) || E <- Space], KCode, sign(Hash), Code], S1};
change_field(F, Map, Hash, S) ->
    case field(F) of
        {Key, [Sign], V} ->
            {Space, _} = lists:splitwith(fun is_space/1, Key),
            Key1 = strip(Key),
            Key1 !== [] andalso skip(V) !== [] orelse fail(place(hd(F)), "Key ~ts= Value has no ~ts", [Sign, Key1 === [] ? "key" : "value"]),
            IsRawKey = case Key1 of [{raw, _}] -> true; _ -> false end,
            IsRawKey orelse is_pure(Key1, S) orelse fail(place(hd(Key1)), "the key of ~ts= is read and written: put it in a variable first", [Sign]),
            {K, S1} = inside(Key1, S),
            {End, V1} = lists:splitwith(fun is_space/1, V.reverse()),
            {Code, S2} = inside(V1.reverse(), S1),
            {[[text(E) || E <- Space], K, sign(Hash), value_of(K, Map, Hash), " ", atom_to_list(Sign), " (", Code, ")", [text(E) || E <- End.reverse()]], S2};
        _ -> inside(F, S)
    end.

-spec change_typed(Value :: code(), Hash :: code(), element(), {typed_map, module() | self, atom()} | {record, atom()}, state()) -> {code(), state()}.
change_typed(Value, Hash, G, RecT, S) ->
    Text = str(Value),
    case re:run(Text, "^[A-Z_][A-Za-z0-9_@]*\\s*$", [{capture, none}]) of
        match -> change_typed_body(string:trim(Text), Value, Hash, G, RecT, S);
        nomatch ->
            {V, S1} = variable(S),
            {Code, S2} = change_typed_body(V, V, Hash, G, RecT, S1),
            S.define ? {["(fun(", V, ") -> ", Code, " end)(", Value, ")"], S2} : {["case ", Value, " of ", V, " -> ", Code, " end"], S2}
    end.

-spec change_typed_body(Map :: code(), Whole :: code(), Hash :: code(), element(), {typed_map, module() | self, atom()} | {record, atom()}, state()) -> {code(), state()}.
change_typed_body(Map, Whole, Hash, {group, Open, Inside, Close}, RecT, S) ->
    Fields = together(commas(Inside, []), []),
    once_each(Fields),
    {Code, S1} = lists:mapfoldl((F, Acc) -> change_typed_field(F, Map, Hash, RecT, Acc), S, Fields),
    Updated = [Whole, Hash, text(Open), lists:join(",", Code), text(Close)],
    %% If the compound map type has a top-level where predicate, validate atomically after update.
    case RecT of
        {typed_map, M, TN} ->
            ShapeT = {named, M, TN, []},
            case meaning(ShapeT) of
                {_, Pred} when Pred !== none ->
                    {RV, S2} = variable(S1),
                    {PV, S3} = variable(S2),
                    {WV, S4} = variable(S3),
                    CheckCode = ["case ", Updated, " of ", RV, " -> case ", function_name(type, ShapeT), "(", RV, ") of true -> ", RV, "; {", PV, ", ", WV, "} -> error({badtype, ", WV, "#{path => ", PV, "}}) end end"],
                    {CheckCode, use({type, ShapeT}, S4)};
                _ -> {Updated, S1}
            end;
        _ -> {Updated, S1}
    end.

-spec lookup_prop_info({typed_map, module() | self, atom()} | {record, atom()}, atom() | binary()) -> none | {module() | self, map()}.
lookup_prop_info({typed_map, M, TN}, Key) ->
    case prop_of(M, {type, TN}, Key) of
        none -> none;
        Info -> {M, Info}
    end;
lookup_prop_info({record, RN}, Key) when is_atom(Key) ->
    case prop_of(self, {record, RN}, Key) of
        none -> none;
        Info -> {self, Info}
    end;
lookup_prop_info(_, _) -> none.

-spec field_op_code([element()], code()) -> code().
field_op_code(F, Hash) ->
    case lists:splitwith(E -> element(1, E) not in ['=>', ':=', '='], F) of
        {_, [{Op, _} | _]} -> [" ", atom_to_list(Op), " "];
        _ -> sign(Hash)
    end.

-spec change_typed_field([element()] | {element(), [[element()]]}, Map :: code(), Hash :: code(), {typed_map, module() | self, atom()} | {record, atom()}, state()) -> {code(), state()}.
change_typed_field({K, Fields}, Map, Hash, RecT, S) ->
    {Space, _} = lists:splitwith(fun is_space/1, hd(Fields)),
    KCode = key(K),
    PK = elem_prop_key(K),
    case PK !== none andalso lookup_prop_info(RecT, PK) of
        {_, #{kind := computed}} ->
            fail(place(K), "cannot assign to read-only computed property ~ts", [prop_key_str(PK)]);
        PropMatch ->
            SubT = PK !== none ? typed_field_static_type(RecT, PK) : any,
            Open = {'{', element(2, token('{', place(K)))},
            Inside = lists:append(lists:join([token(',', place(K))], [skip(hd(Fields)) | tl(Fields)])),
            SubGroup = {group, Open, Inside, token('}', place(K))},
            OldSub = value_of(KCode, Map, Hash),
            {NewSub, S1} = case SubT of
                {typed_map, _, _} -> change_typed(OldSub, "#", SubGroup, SubT, S);
                {record, RN} -> change_typed(OldSub, ["#", atom(RN)], SubGroup, SubT, S);
                _ -> change(OldSub, ["(", OldSub, ")"], "#", SubGroup, S)
            end,
            FinalSub = case PropMatch of
                {PM, #{has_setter := true, setter_fun := SF}} ->
                    [remote_prop(PM, SF), "(", OldSub, ", ", NewSub, ")"];
                _ -> NewSub
            end,
            {[[text(E) || E <- Space], KCode, sign(Hash), FinalSub], S1}
    end;
change_typed_field(F, Map, Hash, RecT, S) ->
    case field(F) of
        {Key, [Sign], V} ->
            {Space, _} = lists:splitwith(fun is_space/1, Key),
            Key1 = strip(Key),
            Key1 !== [] andalso skip(V) !== [] orelse fail(place(hd(F)), "Key ~ts= Value has no ~ts", [Sign, Key1 === [] ? "key" : "value"]),
            IsRawKey = case Key1 of [{raw, _}] -> true; _ -> false end,
            IsRawKey orelse is_pure(Key1, S) orelse fail(place(hd(Key1)), "the key of ~ts= is read and written: put it in a variable first", [Sign]),
            PK = case Key1 of [KTok] -> elem_prop_key(KTok); _ -> none end,
            PropMatch = PK !== none ? lookup_prop_info(RecT, PK) : none,
            case PropMatch of
                {_, #{kind := computed}} ->
                    fail(place(hd(Key1)), "cannot assign to read-only computed property ~ts", [prop_key_str(PK)]);
                _ ->
                    {K, S1} = inside(Key1, S),
                    {End, V1} = lists:splitwith(fun is_space/1, V.reverse()),
                    {Code, S2} = inside(V1.reverse(), S1),
                    OldRaw = value_of(K, Map, Hash),
                    OldLogical = case PropMatch of
                        {PM0, #{has_getter := true, getter_fun := GF}} -> [remote_prop(PM0, GF), "(", OldRaw, ")"];
                        _ -> OldRaw
                    end,
                    Candidate = [OldLogical, " ", atom_to_list(Sign), " (", Code, ")"],
                    FinalVal = case PropMatch of
                        {PM1, #{has_setter := true, setter_fun := SF}} ->
                            [remote_prop(PM1, SF), "(", OldRaw, ", ", Candidate, ")"];
                        _ -> Candidate
                    end,
                    {[[text(E) || E <- Space], K, sign(Hash), FinalVal, [text(E) || E <- End.reverse()]], S2}
            end;
        {Key, [], V} ->
            {Space, _} = lists:splitwith(fun is_space/1, Key),
            Key1 = strip(Key),
            PK = case Key1 of [KTok] -> elem_prop_key(KTok); _ -> none end,
            PropMatch = PK !== none ? lookup_prop_info(RecT, PK) : none,
            case PropMatch of
                {_, #{kind := computed}} ->
                    fail(place(hd(Key1)), "cannot assign to read-only computed property ~ts", [prop_key_str(PK)]);
                {PM, #{has_setter := true, setter_fun := SF}} ->
                    {K, S1} = inside(Key1, S),
                    {End, V1} = lists:splitwith(fun is_space/1, V.reverse()),
                    {Code, S2} = inside(V1.reverse(), S1),
                    OpCode = field_op_code(F, Hash),
                    OldRaw = case Hash of
                        "#" -> ["maps:get(", K, ", ", Map, ", undefined)"];
                        _ -> value_of(K, Map, Hash)
                    end,
                    FinalVal = [remote_prop(PM, SF), "(", OldRaw, ", ", Code, ")"],
                    {[[text(E) || E <- Space], K, OpCode, FinalVal, [text(E) || E <- End.reverse()]], S2};
                _ ->
                    %% Check if this field has a refined type (even without setter) in a typed map
                    case {RecT, PK} of
                        {{typed_map, PM, TN}, _} when PK !== none ->
                            case typed_field_shape(PM, TN, PK) of
                                {ok, FieldShape} ->
                                    case is_refined(FieldShape) of
                                        true ->
                                            {K, S1} = inside(Key1, S),
                                            {End, V1} = lists:splitwith(fun is_space/1, V.reverse()),
                                            {Code, S2} = inside(V1.reverse(), S1),
                                            OpCode = field_op_code(F, Hash),
                                            {RV, S3} = variable(S2),
                                            {PV, S4} = variable(S3),
                                            {WV, S5} = variable(S4),
                                            KeyLit = io_lib:format("~0tp", [PK]),
                                            CheckedVal = ["case ", Code, " of ", RV, " -> case ", function_name(type, FieldShape), "(", RV, ") of true -> ", RV, "; {", PV, ", ", WV, "} -> error({badtype, ", WV, "#{path => [", KeyLit, " | ", PV, "]}}) end end"],
                                            {[[text(E) || E <- Space], K, OpCode, CheckedVal, [text(E) || E <- End.reverse()]], use({type, FieldShape}, S5)};
                                        false -> inside(F, S)
                                    end;
                                none -> inside(F, S)
                            end;
                        _ -> inside(F, S)
                    end
            end;
        none -> inside(F, S)
    end.

-spec typed_field_shape(module() | self, atom(), atom() | binary()) -> none | {ok, shape()}.
typed_field_shape(M, TN, Key) ->
    case real({named, M, TN, []}) of
        {map, Ps} ->
            case [VT || {_, {value, K}, VT} <- Ps, K =:= Key] of
                [VT | _] -> {ok, VT};
                [] -> none
            end;
        _ -> none
    end.

%% -------------------------------------------------------------------
%% #{cliente.endereco.cidade := Cidade, "metadata"."name" := Name}
%%
%% Expands static dot-paths in map patterns into native Erlang nested map
%% patterns, grouping shared prefixes (adjacent or not), preserving overlaps
%% with `=`, and rejecting provably incompatible patterns at compile time.
%% -------------------------------------------------------------------

-spec has_pattern_paths([element()]) -> boolean().
has_pattern_paths(Inside) ->
    skip(Inside) !== [] andalso not Inside.any(E -> element(1, E) === '||') andalso
        commas(Inside, []).any(fun(F) ->
            case pattern_field(F) of
                {Key, _} -> pattern_key_path(Key) !== none;
                none -> false
            end
        end).

-spec pattern_field([element()]) -> none | {[element()], [element()]}.
pattern_field(Es) ->
    case lists:splitwith(E -> element(1, E) !== ':=', Es) of
        {Key, [{':=', _} | Value]} -> {Key, Value};
        _ -> none
    end.

-spec pattern_key_path([element()]) -> none | {path, [{ks_val(), code(), erlang:string(), place()}]} | {error, place(), erlang:string()}.
pattern_key_path(Key) ->
    case strip(Key) of
        [{D, _} = Dot | _] when D === '.'; D === dot -> {error, place(Dot), "invalid map pattern path"};
        [K, {D, _} = Dot | Rest] when (element(1, K) === atom orelse element(1, K) === string), (D === '.' orelse D === dot) ->
            Seg0 = {key_id(K), key(K), text_of([K]), place(K)},
            parse_pattern_path(Rest, Dot, [Seg0]);
        _ -> none
    end.

-spec parse_pattern_path([element()], element(), [{ks_val(), code(), erlang:string(), place()}]) -> none | {path, [{ks_val(), code(), erlang:string(), place()}]} | {error, place(), erlang:string()}.
parse_pattern_path([], D, _) -> {error, place(D), "invalid map pattern path"};
parse_pattern_path([Seg | Rest], D, Acc) ->
    case key(Seg) of
        none -> {error, place(D), "invalid map pattern path"};
        Code ->
            SegInfo = {key_id(Seg), Code, text_of([Seg]), place(Seg)},
            case Rest of
                [] -> {path, lists:reverse([SegInfo | Acc])};
                [{D1, _} = Dot1 | More] when D1 === '.'; D1 === dot -> parse_pattern_path(More, Dot1, [SegInfo | Acc]);
                [{group, {'(', _}, _, _} | _] -> none;
                [{':', _} | _] -> none;
                _ -> {error, place(Seg), "invalid map pattern path"}
            end
    end.

-spec single_static_key([element()]) -> none | {ok, ks_val(), code(), erlang:string(), place()}.
single_static_key([{atom, _, A} = K]) -> {ok, {atom, A}, text(K), text(K), place(K)};
single_static_key([{string, _, Str} = K]) -> {ok, {binary, unicode:characters_to_binary(Str)}, utf8_string_one(K), text(K), place(K)};
single_static_key([{sigil_prefix, _, P} = A, {string, _, Str} = B, {sigil_suffix, _, []} = C]) when P === b; P === 'B' ->
    {ok, {binary, unicode:characters_to_binary(Str)}, [text(A), text(B), text(C)], text(B), place(A)};
single_static_key([{group, {'<<', _}, Inner, _} = G]) ->
    case strip(Inner) of
        [{string, _, Str}, {'/', _}, {atom, _, utf8}] ->
            {ok, {binary, unicode:characters_to_binary(Str)}, text(G), text_of([G]), place(G)};
        [{string, _, Str}] ->
            case lists:all(C -> C =< 255, Str) of
                true -> {ok, {binary, list_to_binary(Str)}, text(G), text_of([G]), place(G)};
                false -> none
            end;
        _ -> none
    end;
single_static_key(_) -> none.

-spec map_pattern(element(), state()) -> {code(), state()}.
map_pattern({group, Open, Inside, Close}, S) ->
    OrigLines = lines(text_of(Inside)),
    {TrailRev, CoreRev} = lists:splitwith(fun is_space/1, Inside.reverse()),
    Trail = TrailRev.reverse(),
    Entries = insert_map_fields(commas(CoreRev.reverse(), []), []),
    {Body, S1} = emit_map_entries(Entries, S),
    TrailCode = [text(E) || E <- Trail],
    EmittedLines = lines([Body, TrailCode]),
    Pad = OrigLines > EmittedLines ? lists:duplicate(OrigLines - EmittedLines, $\n) : "",
    {["#", text(Open), Body, TrailCode, Pad, text(Close)], S1}.

-spec insert_map_fields([[element()]], [ks_val()]) -> [ks_val()].
insert_map_fields(Fields, Entries) ->
    lists:reverse(insert_map_fields_rev(Fields, lists:reverse(Entries))).

-spec insert_map_fields_rev([[element()]], [ks_val()]) -> [ks_val()].
insert_map_fields_rev([], Entries) -> Entries;
insert_map_fields_rev([F | T], Entries) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, F),
    Entries1 = case pattern_field(Rest) of
        none -> [{raw_entry, F} | Entries];
        {Key, Val} ->
            case pattern_key_path(Key) of
                {error, At, Msg} -> fail(At, Msg, []);
                {path, Segs} -> insert_path_rev(Segs, Space, Val, Entries);
                none ->
                    case single_static_key(strip(Key)) of
                        {ok, Id, Code, Label, At} -> insert_path_rev([{Id, Code, Label, At}], Space, Val, Entries);
                        none -> [{raw_entry, F} | Entries]
                    end
            end
    end,
    insert_map_fields_rev(T, Entries1).

-spec insert_path_rev([{ks_val(), code(), erlang:string(), place()}], [element()], [element()], [ks_val()]) -> [ks_val()].
insert_path_rev([{Id, Code, Label, At} | Rest], Space, Val, Entries) ->
    Update = fun(Node) ->
        case Rest of
            [] -> attach_pattern(Val, Node);
            _ -> Node#{children := insert_path_rev(Rest, [], Val, map_get(children, Node))}
        end
    end,
    case find_key_entry(Id, Entries) of
        true ->
            %% Keep the extra entry's leading space on the leaf if merging into an existing prefix.
            UpdateMerge = fun(Node) ->
                case Rest of
                    [] -> attach_pattern(Val, Node);
                    _ -> Node#{children := insert_path_rev(Rest, Space, Val, map_get(children, Node))}
                end
            end,
            replace_key_entry(Id, UpdateMerge, Entries);
        false ->
            Node0 = #{label => Label, at => At, space => Space, has_map => false, aliases => [], children => []},
            [{key_node, Id, Code, Update(Node0)} | Entries]
    end.

-spec find_key_entry(ks_val(), [ks_val()]) -> boolean().
find_key_entry(Id, [{key_node, Id1, _, _} | _]) when Id =:= Id1 -> true;
find_key_entry(Id, [_ | T]) -> find_key_entry(Id, T);
find_key_entry(_, []) -> false.

-spec replace_key_entry(ks_val(), fun((map()) -> map()), [ks_val()]) -> [ks_val()].
replace_key_entry(Id, Fun, [{key_node, Id1, Code, Node} | T]) when Id =:= Id1 -> [{key_node, Id1, Code, Fun(Node)} | T];
replace_key_entry(Id, Fun, [H | T]) -> [H | replace_key_entry(Id, Fun, T)].

-spec attach_pattern([element()], map()) -> map().
attach_pattern(Val, Node) ->
    lists:foldl(fun attach_conjunct/2, Node, split_matches(Val, [])).

-spec attach_conjunct([element()], map()) -> map().
attach_conjunct(Part, Node) ->
    case strip(Part) of
        [{group, {'(', _}, Inner, _}] -> attach_pattern(Inner, Node);
        [{'#', _}, {group, {'{', _}, Inner, _}] ->
            IsMapPat = not query(Inner) andalso not Inner.any(E -> element(1, E) in ['||', '=>'])
                andalso (skip(Inner) === [] orelse not is_set(Inner)),
            case IsMapPat of
                true ->
                    Node1 = Node#{has_map := true},
                    skip(Inner) === [] ? Node1 : Node1#{children := insert_map_fields_rev(commas(Inner, []), map_get(children, Node1))};
                false -> Node#{aliases := map_get(aliases, Node) ++ [Part]}
            end;
        _ -> Node#{aliases := map_get(aliases, Node) ++ [Part]}
    end.

-spec split_matches([element()], [[element()]]) -> [[element()]].
split_matches(Es, Acc) ->
    case lists:splitwith(E -> element(1, E) !== '=', Es) of
        {L, [_ | T]} -> split_matches(T, [L | Acc]);
        {L, []} -> lists:reverse([L | Acc])
    end.

-spec emit_map_entries([ks_val()], state()) -> {code(), state()}.
emit_map_entries(Entries, S) ->
    {Parts, S1} = lists:mapfoldl(fun emit_map_entry/2, S, Entries),
    {lists:join(",", Parts), S1}.

-spec emit_map_entry(ks_val(), state()) -> {code(), state()}.
emit_map_entry({raw_entry, F}, S) -> walk(F, S);
emit_map_entry({key_node, _, Code, #{label := Label, at := At, space := Space, has_map := HasMap, aliases := Aliases, children := Children}}, S) ->
    MustBeMap = HasMap orelse Children !== [],
    validate_aliases(Label, At, MustBeMap, Aliases),
    {MapPart, S1} = case MustBeMap of
        true ->
            {Inner, Sx} = emit_map_entries(lists:reverse(Children), S),
            {[["#{", Inner, "}"]], Sx};
        false -> {[], S}
    end,
    {AliasParts, S2} = lists:mapfoldl(fun(A, Acc) ->
        {C, Acc1} = walk(strip(A), Acc),
        {C, Acc1}
    end, S1, Aliases),
    ValCode = lists:join(" = ", MapPart ++ AliasParts),
    {[[text(E) || E <- Space], Code, " := ", ValCode], S2}.

-spec validate_aliases(erlang:string(), place(), boolean(), [[element()]]) -> ok.
validate_aliases(Label, At, MustBeMap, Aliases) ->
    Classified = [{pat_class(strip(A)), strip(A)} || A <- Aliases],
    case MustBeMap of
        true ->
            [fail(At, "~ts cannot match both a map and ~ts", [Label, text_of(P)]) || {Class, P} <- Classified, Class !== any];
        false -> ok
    end,
    check_alias_pairs(Label, At, Classified).

-spec check_alias_pairs(erlang:string(), place(), [{ks_val(), [element()]}]) -> ok.
check_alias_pairs(_, _, []) -> ok;
check_alias_pairs(Label, At, [{C1, P1} | Rest]) ->
    [patterns_compatible(C1, C2) orelse fail(At, "conflicting patterns for ~ts: ~ts and ~ts", [Label, text_of(P1), text_of(P2)]) || {C2, P2} <- Rest],
    check_alias_pairs(Label, At, Rest).

-spec pat_class([element()]) -> any | {lit, ks_val()} | {ctor, tuple | list | binary}.
pat_class([{group, {'(', _}, Inner, _}]) -> pat_class(strip(Inner));
pat_class([{var, _, _}]) -> any;
pat_class([{'?', _} | _]) -> any;
pat_class([{integer, _, I}]) -> {lit, I};
pat_class([{'-', _}, {integer, _, I}]) -> {lit, -I};
pat_class([{'+', _}, {integer, _, I}]) -> {lit, I};
pat_class([{float, _, F}]) -> {lit, F};
pat_class([{'-', _}, {float, _, F}]) -> {lit, -F};
pat_class([{'+', _}, {float, _, F}]) -> {lit, F};
pat_class([{char, _, C}]) -> {lit, C};
pat_class([{atom, _, A}]) -> {lit, A};
pat_class([{string, _, Str}]) -> {lit, unicode:characters_to_binary(Str)};
pat_class([{sigil_prefix, _, P}, {string, _, Str}, {sigil_suffix, _, []}]) when P === b; P === 'B' ->
    {lit, unicode:characters_to_binary(Str)};
pat_class([{sigil_prefix, _, P}, {string, _, Str}, {sigil_suffix, _, []}]) when P === s; P === 'S' ->
    {lit, Str};
pat_class([{group, {'{', _}, _, _}]) -> {ctor, tuple};
pat_class([{'#', _}, {atom, _, _}, {group, {'{', _}, _, _}]) -> {ctor, tuple};
pat_class([{group, {'[', _}, Inner, _}]) -> skip(Inner) === [] ? {lit, []} : {ctor, list};
pat_class([{group, {'<<', _}, Inner, _}]) ->
    case strip(Inner) of
        [] -> {lit, <<>>};
        [{string, _, Str}, {'/', _}, {atom, _, utf8}] -> {lit, unicode:characters_to_binary(Str)};
        [{string, _, Str}] -> lists:all(C -> C =< 255, Str) ? {lit, list_to_binary(Str)} : {ctor, binary};
        _ -> {ctor, binary}
    end;
pat_class(_) -> any.

-spec patterns_compatible(ks_val(), ks_val()) -> boolean().
patterns_compatible(any, _) -> true;
patterns_compatible(_, any) -> true;
patterns_compatible({lit, V1}, {lit, V2}) -> V1 =:= V2;
patterns_compatible({ctor, C1}, {ctor, C2}) -> C1 === C2;
patterns_compatible({lit, V}, {ctor, list}) -> is_list(V) andalso V !== [];
patterns_compatible({ctor, list}, {lit, V}) -> is_list(V) andalso V !== [];
patterns_compatible({lit, V}, {ctor, binary}) -> is_binary(V);
patterns_compatible({ctor, binary}, {lit, V}) -> is_binary(V);
patterns_compatible(_, _) -> false.

-spec value_of(Key :: code(), Map :: code(), Hash :: code()) -> code().
value_of(Key, Map, "#") -> ["map_get(", Key, ", ", Map, ")"];
value_of(Key, Record, Hash) -> [Record, Hash, ".", Key].

-spec sign(Hash :: code()) -> code().
sign("#") -> " := ";
sign(_) -> " = ".

-spec key(element()) -> none | code().
key({atom, _, _} = K) -> text(K);
key({string, _, _} = K) -> ["<<", text(K), "/utf8>>"];
key({Word, _} = K) -> erl_scan:reserved_word(Word) ? ["'", text(K), "'"] : none;
key(_) -> none.

%% Value ?? Default, only with the values at its sides. What is not simple is only evaluated when it is needed.
-spec default(plain | sugar | {field, code(), code()} | {index, code(), code(), static_type()} | chain(), code(), place(), [element()], state()) -> {code(), [element()], state()}.
default(Kind, Value, {QL, QC}, Es, S) ->
    {Space, T} = lists:splitwith(fun is_space/1, Es),
    {Minus, T1} = case T of [{'-', _} | T0] -> {"-", T0}; _ -> {"", T} end,
    case operand(T1, S) of
        none -> fail(place(hd(T ++ Es ++ [{'??', {QL, QC + 2}}])), "there is no value after ??", []);
        {Code, Rest, S1} ->
            {Value1, S1a} = case Kind of
                {field, Key, Map} -> {["maps:get(", Key, ", ", Map, ", undefined)" | tl(Value)], S1};
                {index, Idx, Container, RecT} ->
                    {OptCode, Sx} = index_code(optional, RecT, Idx, Container, S1),
                    {[OptCode | tl(Value)], Sx};
                _ -> {Value, S1}
            end,
            Code1 = [[text(E) || E <- Space], Minus, Code],
            Used = T1.take(length(T1) - length(Rest)),
            %% A macro may be twice in a function, and the variables of the default are only its own.
            case is_simple(Used) ? simple : S1a.define orelse may_bind(Used) of
                simple -> {["'~or'(", Value1, ", ", Code1, ")"], Rest, use('or', S1a)};
                true -> {["'~else'(", Value1, ", fun() -> ", Code1, " end)"], Rest, use('else', S1a)};
                false ->
                    {V, S2} = variable(S1a),
                    {["case ", Value1, " of ", V, " when ", V, " =/= undefined, ", V, " =/= null -> ", V, "; _ -> ", Code1, " end"], Rest, S2}
            end
    end.

%% Whether it may give a value to a variable. A text of ~f may have anything.
-spec may_bind([element()]) -> boolean().
may_bind(Es) ->
    Es.any(fun
        ({group, {O, _}, Inside, _}) -> O in ['case', 'if', 'receive', 'try', 'begin', 'maybe'] orelse may_bind(Inside);
        ({sigil_prefix, _, _}) -> true;
        ({K, _}) -> K === '=';
        (_) -> false
    end).

-spec is_simple([element()]) -> boolean().
is_simple([{K, _, _}]) -> K !== group;
is_simple([{sigil_prefix, _, X}, _, _]) -> X not in [f, h, i];
is_simple([{group, {O, _}, Inside, _}]) -> skip(Inside) === [] andalso (O === '[' orelse O === '{');
is_simple([{'#', _}, G]) -> is_group(G, '{') andalso skip(element(3, G)) === [];
is_simple(_) -> false.

%% -------------------------------------------------------------------
%% Value.function(Arguments)
%%
%% In order: a function of this module; one for the type of the value, of the
%% modules of -use_helper or of methods/2. The value is always the first
%% argument, so what is written is evaluated in the same order, and the lines
%% do not move.
%% -------------------------------------------------------------------

-spec method(atom(), Value :: code(), [element()], place(), static_type(), state()) -> {code(), state()}.
method(F, Value, Args, At, RecT, S = #{functions := Functions, helpers := Helpers}) ->
    N = count(Args),
    {Code, S1} = inside(Args, S),
    Call = fun(Name) -> [Name, "(", Value, [", " || N > 0], Code, ")"] end,
    AllOurs = [{Type, M} || {Type, M, Fs} <- Helpers, {F, N + 1} in Fs],
    AllMethods = methods(F, N),
    {Known, Ours, Native} = case receiver_types(RecT) of
        none -> {false, AllOurs, AllMethods};
        [map] when AllOurs !== [] -> {false, AllOurs, AllMethods};
        Types ->
            Ours1 = [{T, M} || {T, M} <- AllOurs, T in Types],
            Native1 = [Method || {Supported, _} = Method <- AllMethods, lists:any(fun(T) -> T in Types end, Supported)],
            case {Ours1, Native1} of
                {[], []} -> {false, AllOurs, AllMethods};
                _ -> {true, Ours1, Native1}
            end
    end,
    case {is_map_key({F, N + 1}, Functions), Ours, Native} of
        {true, _, _} ->
            %% With a value that is not known here, no one would see that Req.session() calls something else.
            Hidden = [M || {_, M} <- Ours, M === kylix_request orelse M === kylix_response],
            {Call(atom(F)), Hidden === [] ? S1 : use({hidden, F, N, hd(Hidden), At}, S1)};
        {_, [], []} ->
            KnownArities = [Ar || Ar <- lists:seq(0, 3), methods(F, Ar) !== [] orelse Helpers.any(({_, _, Fs}) -> {F, Ar + 1} in Fs)],
            case KnownArities of
                [] -> fail(At, "no function ~ts/~w here, and no type has .~ts()", [atom(F), N + 1, atom(F)]);
                _ -> fail(At, ".~ts() does not take ~w argument~ts, but ~ts", [atom(F), N, [$s || N !== 1], lists:join(" or ", [integer_to_list(K) || K <- KnownArities])])
            end;
        {_, [{_, M}], []} -> {Call(remote(M, F)), S1};
        {_, [], [{[binary], {kylix_string, Target}}]} -> {Call(remote(kylix_string, Target)), S1};
        {_, [], [{_, {M, Target}}]} when Known -> {Call(remote(M, Target)), S1};
        {_, [], [{_, Body}]} when Known, N =< 1 ->
            case direct_method_body(Body, Value, N === 1 ? [Code] : []) of
                none -> {Call(dispatch(F)), use({method, F, N, Ours}, S1)};
                Direct -> {Direct, use({method_template, Body}, S1)}
            end;
        {_, _, _} -> {Call(dispatch(F)), use({method, F, N, Ours}, S1)}
    end.

-spec direct_method_body(code() | {module(), atom()}, code(), [code()]) -> none | code().
direct_method_body(Body, Value, Args) when is_list(Body); is_binary(Body) ->
    maybe
        {ok, Tokens, _} ?= erl_scan:string(str(Body), 1, [text, return_white_spaces]),
        Values = maps:from_list(lists:zip(lists:sublist(['S', 'A', 'B'], length(Args) + 1), [Value | Args])),
        case lists:any(fun({var, _, V}) -> V !== '_' andalso not is_map_key(V, Values); (_) -> false end, Tokens) of
            true -> none;
            false ->
                Rendered = text_of([case E of {var, _, V} when is_map_key(V, Values) -> {raw, ["(", map_get(V, Values), ")"]}; _ -> E end || E <- Tokens]),
                is_direct_call_tokens(Tokens) ? Rendered : ["(", Rendered, ")"]
        end
    else
        _ -> none
    end;
direct_method_body(_, _, _) -> none.

-spec is_direct_call_tokens([tuple()]) -> boolean().
is_direct_call_tokens(Tokens) ->
    Clean = [T || T <- Tokens, element(1, T) !== white_space],
    case Clean of
        [{atom, _, _}, {':', _}, {atom, _, _}, {'(', _} | _] -> element(1, lists:last(Clean)) === ')';
        [{atom, _, _}, {'(', _} | _] -> element(1, lists:last(Clean)) === ')';
        _ -> false
    end.

-spec receiver_types(static_type()) -> none | [atom()].
receiver_types(string) -> [binary];
receiver_types(binary) -> [binary];
receiver_types(list) -> [list];
receiver_types({list, _}) -> [list];
receiver_types(map) -> [map];
receiver_types({map, _}) -> [map];
receiver_types({dict, _}) -> [map];
receiver_types(json) -> [map];
receiver_types(set) -> [set];
receiver_types(tuple) -> [tuple];
receiver_types({tuple, _}) -> [tuple];
receiver_types({record, Name}) -> [Name];
receiver_types(_) -> none.

%% -------------------------------------------------------------------
%% L.filter(X -> C).map(Y -> E) is one loop, and makes one list:
%%
%%   [E || X <- L, begin C end]
%%
%% Each element goes through all the functions before the next one, so only one
%% of them may do more than compute. With begin, a filter that fails is an error.
%% -------------------------------------------------------------------

-spec each(atom(), Kind :: ks_val(), Value :: code(), [element()], state()) -> none | {chain(), state()}.
each(F, Kind, Value, Args, S) when F === map; F === filter ->
    {Before, T} = lists:splitwith(fun is_space/1, Args),
    Ours = is_own(F, 2, S),
    Function = case T of [{group, {'(', _}, Inside, _} | T0] -> case strip(Inside) of [{var, _, _} = V] -> [V | T0]; _ -> [] end; _ -> T end,
    case Function of
        [{var, _, X} | T1] ->
            Named = hd(atom_to_list(X)) !== $_,
            case arrow(Function) of
                {_, Body, []} when Named, not Ours ->
                    {Parts, Var, Used, Effects, S1} = next(Kind, Value, X, Body, S),
                    {Code, S2} = walk(tight1(X === Var ? Body : rename(Body, X, Var)), true, [], S1),
                    Code1 = [text(E) || E <- Before ++ tight1(lists:takewhile(fun is_space/1, T1))] ++ Code,
                    case F of
                        map -> {{chain, Parts, {value, Code1}, Used, Effects}, S2};
                        filter -> {{chain, [Parts, ", begin ", Code1, " end"], {var, Var}, Used, Effects}, S2}
                    end;
                _ -> none
            end;
        _ -> none
    end;
each(_, _, _, _, _) -> none.

%% With a function written there, .then() and .tap() only call it; and a chain is a list, whose size the compiler counts.
-spec straight(atom(), Kind :: ks_val(), Value :: code(), [element()], place(), static_type(), state()) -> {code(), state()}.
straight(F, Kind, Value, Args, At, RecT, S) ->
    N = count(Args),
    IsHere = N === 1 andalso F in [then, tap] andalso is_function_here(Args) andalso lines(Value) === 0,
    IsSize = N === 0 andalso F in [size, length] andalso is_tuple(Kind) andalso element(1, Kind) === chain,
    case is_own(F, N + 1, S) of
        false when IsSize -> {["length(", Value, ")"], S};
        %% Req.json(vote()): what is there is a type.
        true when F === json, N === 1, not is_map_key({json, 2}, map_get(functions, S)) ->
            case lists:keymember(kylix_request, 2, map_get(helpers, S)) andalso strip(Args) of
                [{K, _, _} | _] = Type when K !== var -> known_json(Type, Value, At, S);
                [{K, _} | _] = Type when K === '#' -> known_json(Type, Value, At, S);
                [{group, _, _, _} | _] = Type -> known_json(Type, Value, At, S);
                _ -> method(F, Value, Args, At, RecT, S)
            end;
        false when IsHere, F === then -> {Code, S1} = inside(Args, S), {["(", Code, ")(", Value, ")"], S1};
        false when IsHere -> {Code, S1} = inside(Args, S), {V, S2} = variable(S1), {["(fun(", V, ") -> (", Code, ")(", V, "), ", V, " end)(", Value, ")"], S2};
        _ -> method(F, Value, Args, At, RecT, S)
    end.

-spec known_json([element()], Value :: code(), place(), state()) -> {code(), state()}.
known_json(Type, Value, At, S) ->
    T = known_type(Type, At),
    {["kylix_request:json(", Value, ", fun ", function_name(to, T), "/1)"], use({to, T}, S)}.

%% X -> Expression, alone.
-spec is_function_here([element()]) -> boolean().
is_function_here(Es) ->
    case strip(Es) of
        [] -> false;
        Es1 -> case arrow(Es1) of {_, _, []} -> true; _ -> false end
    end.

%% The chain with a variable that has the value for this body: the one that is there, or another. If the two may not be
%% one loop, a new chain from this value.
-spec next(Kind :: ks_val(), Value :: code(), atom(), [element()], state()) -> {Parts :: code(), atom(), Used :: [atom()], Effects :: boolean(), state()}.
next(Kind, Value, X, Body, S) ->
    Pure = is_pure(Body, S),
    New = {[atom_to_list(X), " <- ", Value], X, [X], not Pure, S},
    case Kind of
        {chain, Parts, Last, Used, Effects} when Pure; not Effects ->
            Space = tl(Value),
            Bind = fun(V, E, S1) -> {[Parts, ", ", atom_to_list(V), " <- [", E, "]", Space], V, [V | Used], Effects orelse not Pure, S1} end,
            %% These names would be other variables for the body.
            Strange = Used.any(N -> N !== X andalso has_name(N, Body)),
            Free = X not in Used,
            case Last of
                _ when Strange -> New;
                {var, V} when V === X; Pure -> {[Parts, Space], V, Used, Effects orelse not Pure, S};
                {var, V} when Free -> Bind(X, atom_to_list(V), S);
                {value, E} when Free -> Bind(X, E, S);
                {value, E} when Pure -> {V, S1} = variable(S), Bind(atom_join(V), E, S1);
                _ -> New
            end;
        _ -> New
    end.

%% In more than one line, what goes to the list is at the end, where it was written.
-spec comprehension(chain(), state()) -> {code(), state()}.
comprehension({chain, Parts, {var, V}, _, _}, S) -> {["[", atom_to_list(V), " || ", Parts, "]"], S};
comprehension({chain, Parts, {value, E}, _, _}, S) ->
    case lines([Parts, E]) of
        0 -> {["[", E, " || ", Parts, "]"], S};
        _ -> {V, S1} = variable(S), {["[", V, " || ", Parts, ", ", V, " <- [", E, "]]"], S1}
    end.

%% It only computes: it has no effects, and no variables of its own.
-spec is_pure([element()], state()) -> boolean().
is_pure(Es, S) -> only_computes(Es.filter(E -> not is_space(E)), S).

-spec only_computes([element()], state()) -> boolean().
only_computes([{'.', _}, {atom, _, F}, {group, {'(', _}, Args, _} | T], S) ->
    N = count(Args),
    methods(F, N) !== [] andalso F !== tap andalso F !== then andalso not is_own(F, N + 1, S) andalso is_pure(Args, S) andalso only_computes(T, S);
only_computes([{'.', _}, {K, _, _} | T], S) when K === atom; K === string -> only_computes(T, S);
only_computes([{atom, _, F}, {group, {'(', _}, Args, _} | T], S) ->
    N = count(Args),
    erl_internal:guard_bif(F, N) andalso not is_own(F, N, S) andalso is_pure(Args, S) andalso only_computes(T, S);
only_computes([{K, _, _}, {group, {'(', _}, _, _} | _], _) when K === var -> false;
only_computes([{group, _, _, _}, {group, _, _, _} | _], _) -> false;
only_computes([{helper, _, F}, {group, _, Args, _} | T], S) when F in [in, within, below, range] -> is_pure(Args, S) andalso only_computes(T, S);
only_computes([{group, {O, _}, Inside, _} | T], S) when O in ['(', '[', '{'] -> not query(Inside) andalso is_pure(Inside, S) andalso only_computes(T, S);
only_computes([{sigil_prefix, _, X}, {string, _, _}, {sigil_suffix, _, _} | T], S) when X not in [f, h, i] -> only_computes(T, S);
only_computes([{K, _, _} | T], S) when K in [var, atom, integer, float, char, string] -> only_computes(T, S);
only_computes([{K, _} | T], S) ->
    K in [',', '|', '+', '-', '*', '/', 'div', 'rem', 'band', 'bor', 'bxor', 'bnot', 'bsl', 'bsr', 'and', 'or', 'xor', 'not', 'andalso', 'orelse',
        '++', '--', '==', '/=', '!=', '<', '>', '=<', '<=', '>=', '=:=', '=/=', '===', '!=='] andalso only_computes(T, S);
only_computes(Es, _) -> Es === [].

-spec is_own(atom(), arity(), state()) -> boolean().
is_own(F, N, #{functions := Functions, helpers := Helpers}) -> is_map_key({F, N}, Functions) orelse Helpers.any(({_, _, Fs}) -> {F, N} in Fs).

%% A macro may have any name, and a text may be of ~f or ~h.
-spec has_name(atom(), [element()]) -> boolean().
has_name(N, Es) ->
    Es.any(fun
        ({var, _, V}) -> V === N;
        ({string, _, Text}) -> string:find(Text, atom_to_list(N)) !== nomatch;
        ({'?', _}) -> true;
        ({group, _, Inside, _}) -> has_name(N, Inside);
        (_) -> false
    end).

-spec rename([element()], atom(), atom()) -> [element()].
rename(Es, From, To) ->
    lists:map(fun
        ({var, _, V} = E) when V === From -> token({var, To}, place(E));
        ({group, Open, Inside, Close}) -> {group, Open, rename(Inside, From, To), Close};
        (E) -> E
    end, Es).

-spec remote(module(), atom()) -> code().
remote(self, F) -> atom(F);
remote(M, F) -> [atom(M), ":", atom(F)].

-spec atom(atom()) -> code().
atom(A) -> io_lib:write_atom(A).

-spec dispatch(atom()) -> code().
dispatch(F) -> ["'.", atom_to_list(F), "'"].

%% Value.module:function(Arguments). In these the value is the last argument, or the one in that place.
-spec explicit(module(), atom(), Value :: code(), [element()], state()) -> {code(), state()}.
explicit(M, F, Value, Args, S) ->
    N = count(Args),
    {Code, S1} = inside(Args, S),
    Sep = [", " || N > 0],
    %% These may be evaluated before the value: no one sees it.
    Early = commas(Args, []).all(A -> is_simple(strip(A)) orelse is_function_here(A)) andalso lines([Value, Code]) === 0,
    case N > 0 andalso subject(M, F, N + 1) of
        false -> {[atom(M), ":", atom(F), "(", Value, Sep, Code, ")"], S1};
        true when Early -> {[atom(M), ":", atom(F), "(", Code, Sep, Value, ")"], S1};
        true -> {["'.", atom_to_list(M), ":", atom_to_list(F), "'(", Value, Sep, Code, ")"], use({explicit, M, F, N}, S1)}
    end.

-spec subject(module(), atom(), arity()) -> boolean().
subject(lists, F, _) -> F not in [append, nthtail, sublist, sum, zip, zip3, zipwith, subtract, duplicate, seq, max, min, last, reverse, merge, ukeymerge, umerge, prefix, suffix, concat, flatten];
subject(maps, F, 2) -> F in [filter, filtermap, find, foreach, get, groups_from_list, is_key, map, remove, take, with, without, fold];
subject(maps, F, N) -> N === 3 andalso F === fold;
subject(M, F, 2) when M in [sets, ordsets, gb_sets] -> F in [add_element, del_element, is_element, filter, map, add, delete, insert, is_member];
subject(proplists, F, 2) -> F in [get_value, get_all_values, get_bool, lookup, lookup_all, delete, is_defined];
subject(queue, F, 2) -> F in [in, in_r, member, filter];
subject(_, _, _) -> false.

%% The types and functions of the modules of -use_helper([a, b]), the last one first: it may change what others do.
-spec type_helpers([element()], file:filename()) -> [helper()].
type_helpers(Form, File) ->
    case attribute(Form) of
        {use_helper, _, G, _} ->
            Modules = case value(G) of L when is_list(L) -> L; M -> [M] end,
            [type_helper(M, filename:dirname(File), place(G)) || M <- Modules.reverse()];
        _ -> []
    end.

-spec type_helper(module() | ks_val(), file:filename(), place()) -> helper().
type_helper(M, Dir, At) ->
    is_atom(M) orelse fail(At, "-use_helper takes names of modules: ~tp", [M]),
    Sources = files_of(M, Dir),
    {Types, Exports} = case Sources of
        [Source | _] ->
            {ok, B} = file:read_file(Source),
            Forms = case scan(grammar(unicode:characters_to_list(B))) of {ok, Tokens} -> [tree(F) || F <- forms(Tokens, [])]; _ -> [] end,
            own_type(Forms);
        [] ->
            case code:ensure_loaded(M) of
                {module, _} -> {lists:append([T || {type_helper, T} <- M:module_info(attributes)]), M:module_info(exports)};
                _ -> fail(At, "there is no ~ts.ks nor ~ts.erl in ~ts, and no module with this name", [M, M, Dir])
            end
    end,
    case Types of
        [Type] when is_atom(Type) -> {Type, M, Exports};
        _ -> fail(At, "~ts has no -type_helper(type)", [M])
    end.

%% In such a module, what it exports is for the values of its type, and not for any value.
-spec own_type([[element()]]) -> {[atom()], [{atom(), arity()}]}.
own_type(Forms) ->
    Groups = [{N, G} || F <- Forms, {N, _, G, _} <- [attribute(F)]],
    case [value(G) || {type_helper, G} <- Groups] of
        [] -> {[], []};
        Types -> {Types, lists:append([names(plain([G])) || {export, G} <- Groups])}
    end.

-spec names([element()]) -> [{atom(), arity()}].
names([{atom, _, F}, {'/', _}, {integer, _, N} | T]) -> [{F, N} | names(T)];
names([_ | T]) -> names(T);
names([]) -> [].

%% One clause for each type. The types of the program come first: they are maps or tuples too.
-spec method_function(atom(), arity(), [{atom(), module()}]) -> code().
method_function(F, N, Ours) ->
    Args = lists:sublist(["A", "B", "C"], N),
    Head = fun(P) -> [dispatch(F), "(", lists:join(", ", [P | Args]), ")"] end,
    Call = fun(M) -> [" -> ", remote(M, F), "(", lists:join(", ", ["S" | Args]), ")"] end,
    Own = lists:uniq(({T, _}) -> T, Ours),
    {Native, Tagged} = Own.partition(({T, _}) -> test(T) !== none),
    Clauses = lists:append([[[Head(["#{'__type__' := ", atom(T), "} = S"]), Call(M)], [Head("S"), " when element(1, S) =:= ", atom(T), Call(M)]] || {T, M} <- Tagged])
        ++ [[Head("S"), " when ", test(T), Call(M)] || {T, M} <- Native]
        ++ [[Head("S"), " when ", lists:join("; ", [test(T) || T <- Left]), " -> ", method_body(Body, Args)] || {Ts, Body} <- methods(F, N), Left <- [Ts -- [T || {T, _} <- Native]], Left !== []],
    [lists:join(";\n", Clauses), ".\n"].

-spec method_body(code() | {module(), atom()}, [code()]) -> code().
method_body({M, F}, Args) -> [remote(M, F), "(", lists:join(", ", ["S" | Args]), ")"];
method_body(Body, _) -> Body.

-spec test(atom()) -> none | code().
test(any) -> "true";
test(T) ->
    case T in [list, binary, bitstring, integer, float, number, boolean, atom, map, tuple, pid, reference, port, function] of
        true -> ["is_", atom_to_list(T), "(S)"];
        false -> none
    end.

%% What the types of Erlang have, by name and number of arguments: S is the value, and A and B the arguments.
-spec methods(atom(), non_neg_integer()) -> [{Types :: [atom()], Body :: code() | {module(), atom()}}].
methods(map, 1) -> [{[list], "lists:map(A, S)"}, {[map], "maps:map(A, S)"}];
methods(filter, 1) -> [{[list], "lists:filter(A, S)"}, {[map], "maps:filter(A, S)"}];
methods(foreach, 1) -> [{[list], "lists:foreach(A, S)"}, {[map], "maps:foreach(A, S)"}];
methods(fold, 2) -> [{[list], "lists:foldl(B, A, S)"}, {[map], "maps:fold(B, A, S)"}];
methods(flatmap, 1) -> [{[list], "lists:flatmap(A, S)"}];
methods(any, 1) -> [{[list], "lists:any(A, S)"}, {[binary], "'~any'(A, S)"}, {[map], "lists:any(A, map_get(items, S))"}];
methods(all, 1) -> [{[list], "lists:all(A, S)"}, {[binary], "not '~any'(fun(C) -> not A(C) end, S)"}, {[map], "lists:all(A, map_get(items, S))"}];
methods(find, 1) -> [{[list], "case lists:search(A, S) of {value, V} -> V; false -> undefined end"}];
methods(partition, 1) -> [{[list], "lists:partition(A, S)"}];
methods(sort, 0) -> [{[list], "lists:sort(S)"}];
methods(sort, 1) -> [{[list], "lists:sort(A, S)"}];
methods(sort_by, 1) -> [{[list], "[V || {_, V} <- lists:keysort(1, [{A(V), V} || V <- S])]"}];
methods(group_by, 1) -> [{[list], "'~group'([{A(V), V} || V <- S])"}];
methods(unique, 0) -> [{[list], "lists:uniq(S)"}];
methods(reverse, 0) -> [{[list], "lists:reverse(S)"}, {[binary], {kylix_string, reverse}}];
methods(min_by, 1) -> [{[list], "'~best'(S, A, min)"}];
methods(max_by, 1) -> [{[list], "'~best'(S, A, max)"}];
methods(count, 0) -> [{[map], "length(map_get(items, S))"}];
methods(count, 1) -> [{[list], "length([V || V <- S, A(V)])"}, {[binary], {kylix_string, count}}, {[map], "length([V || V <- map_get(items, S), A(V)])"}];
methods(key, 0) -> [{[map], "map_get(key, S)"}];
methods(items, 0) -> [{[map], "map_get(items, S)"}];
methods(sum, 0) -> [{[list], "lists:sum(S)"}, {[map], "lists:sum(map_get(items, S))"}];
methods(sum, 1) -> [{[map], "lists:sum([A(V) || V <- map_get(items, S)])"}];
methods(avg, 0) -> [{[list], "(lists:sum(S) / length(S))"}, {[map], "(lists:sum(map_get(items, S)) / length(map_get(items, S)))"}];
methods(avg, 1) -> [{[map], "begin Vs@g = [A(V) || V <- map_get(items, S)], lists:sum(Vs@g) / length(Vs@g) end"}];
methods(max, 0) -> [{[list], "lists:max(S)"}, {[map], "lists:max(map_get(items, S))"}];
methods(max, 1) -> [{[map], "lists:max([A(V) || V <- map_get(items, S)])"}];
methods(min, 0) -> [{[list], "lists:min(S)"}, {[map], "lists:min(map_get(items, S))"}];
methods(min, 1) -> [{[map], "lists:min([A(V) || V <- map_get(items, S)])"}];
methods(first, 0) -> [{[list], "case S of [V | _] -> V; [] -> undefined end"}, {[binary], {kylix_string, first}}, {[map], "case map_get(items, S) of [V | _] -> V; [] -> undefined end"}];
methods(last, 0) -> [{[list], "case S of [] -> undefined; _ -> lists:last(S) end"}, {[binary], {kylix_string, last}}, {[map], "case map_get(items, S) of [] -> undefined; L -> lists:last(L) end"}];
methods(nth, 1) -> [{[list], "lists:nth(A, S)"}];
methods(take, 1) -> [{[list], "lists:sublist(S, A)"}, {[binary], {kylix_string, take}}];
methods(drop, 1) -> [{[list], "'~drop'(A, S)"}, {[binary], {kylix_string, drop}}];
methods(append, 1) -> [{[list], "S ++ A"}];
methods(zip, 1) -> [{[list], "lists:zip(S, A)"}];
methods(enumerate, 0) -> [{[list], "lists:enumerate(S)"}];
methods(join, 1) -> [{[list], "iolist_to_binary(lists:join('~f'(A), ['~f'(V) || V <- S]))"}];
methods(contains, 1) -> [{[list], "lists:member(A, S)"}, {[binary], {kylix_string, contains}}];
methods(size, 0) -> [{[list], "length(S)"}, {[map], "map_size(S)"}, {[binary], "byte_size(S)"}, {[tuple], "tuple_size(S)"}];
methods(length, 0) -> [{[list], "length(S)"}, {[binary], {kylix_string, length}}];
methods(byte_size, 0) -> [{[binary], {kylix_string, byte_size}}];
methods(grapheme_length, 0) -> [{[binary], {kylix_string, grapheme_length}}];
methods(graphemes, 0) -> [{[binary], {kylix_string, graphemes}}];
methods(is_empty, 0) -> [{[list], "S =:= []"}, {[map], "map_size(S) =:= 0"}, {[binary], {kylix_string, is_empty}}];
methods(is_blank, 0) -> [{[binary], {kylix_string, is_blank}}];
methods(char_at, 1) -> [{[binary], {kylix_string, char_at}}];
methods(equals_ignore_case, 1) -> [{[binary], {kylix_string, equals_ignore_case}}];
methods(compare_to, 1) -> [{[binary], {kylix_string, compare_to}}];
methods(index_of, 1) -> [{[binary], {kylix_string, index_of}}];
methods(last_index_of, 1) -> [{[binary], {kylix_string, last_index_of}}];
methods(matches, 1) -> [{[binary], {kylix_string, matches}}];
methods(trim, 0) -> [{[binary], {kylix_string, trim}}, {[list], "string:trim(S)"}];
methods(trim, 1) -> [{[binary], {kylix_string, trim}}];
methods(trim_start, 0) -> [{[binary], {kylix_string, trim_start}}];
methods(trim_start, 1) -> [{[binary], {kylix_string, trim_start}}];
methods(trim_end, 0) -> [{[binary], {kylix_string, trim_end}}];
methods(trim_end, 1) -> [{[binary], {kylix_string, trim_end}}];
methods(compact, 0) -> [{[list], "[V || V <- S, V =/= undefined, V =/= null]"}];
methods(tally, 0) -> [{[list], "lists:foldl(fun(V, M) -> case M of #{V := N} -> M#{V := N + 1}; _ -> M#{V => 1} end end, #{}, S)"}];
methods(chunk, 1) -> [{[list], "'~chunk'(A, A, S, [])"}];
methods(tap, 1) -> [{[any], "A(S), S"}];
methods(then, 1) -> [{[any], "A(S)"}];
%% Not sets:union/2 and the like, whose type is opaque for Dialyzer.
methods(union, 1) -> [{[map], "maps:merge(S, A)"}];
methods(intersect, 1) -> [{[map], "maps:intersect(A, S)"}];
methods(diff, 1) -> [{[map], "maps:without(maps:keys(A), S)"}];
methods(add, 1) -> [{[map], "S#{A => []}"}];
methods(is_subset, 1) -> [{[map], "map_size(S) =< map_size(A) andalso '~subset'(maps:next(maps:iterator(S)), A)"}];
methods(upper, 0) -> [{[binary], {kylix_string, upper}}];
methods(lower, 0) -> [{[binary], {kylix_string, lower}}];
methods(capitalize, 0) -> [{[binary], {kylix_string, capitalize}}];
methods(split, 1) -> [{[binary], {kylix_string, split}}, {[list], "string:split(S, A, all)"}];
methods(split, 2) -> [{[binary], {kylix_string, split}}];
methods(lines, 0) -> [{[binary], {kylix_string, lines}}];
methods(words, 0) -> [{[binary], {kylix_string, words}}];
methods(indent, 1) -> [{[binary], {kylix_string, indent}}];
methods(replace, 2) -> [{[binary], {kylix_string, replace}}, {[list], "unicode:characters_to_list(string:replace(S, A, B, all))"}];
methods(replace_all, 2) -> [{[binary], {kylix_string, replace_all}}];
methods(replace_first, 2) -> [{[binary], {kylix_string, replace_first}}];
methods(repeat, 1) -> [{[binary], {kylix_string, repeat}}];
methods(concat, 1) -> [{[binary], {kylix_string, concat}}];
methods(starts_with, 1) -> [{[binary], {kylix_string, starts_with}}, {[list], "string:prefix(S, A) =/= nomatch"}];
methods(ends_with, 1) -> [{[binary], {kylix_string, ends_with}}, {[list], "lists:suffix(A, S)"}];
methods(substring, 1) -> [{[binary], {kylix_string, substring}}];
methods(substring, 2) -> [{[binary], {kylix_string, substring}}];
methods(tail, 0) -> [{[binary], {kylix_string, tail}}];
methods(pad_start, 1) -> [{[binary], {kylix_string, pad_start}}];
methods(pad_start, 2) -> [{[binary], {kylix_string, pad_start}}];
methods(pad_end, 1) -> [{[binary], {kylix_string, pad_end}}];
methods(pad_end, 2) -> [{[binary], {kylix_string, pad_end}}];
methods(normalize, 0) -> [{[binary], {kylix_string, normalize}}];
methods(normalize, 1) -> [{[binary], {kylix_string, normalize}}];
methods(chars, 0) -> [{[binary], {kylix_string, chars}}];
methods(code_points, 0) -> [{[binary], {kylix_string, code_points}}];
methods(to_charlist, 0) -> [{[binary], {kylix_string, to_charlist}}];
methods(bytes, 0) -> [{[binary], {binary, bin_to_list}}];
methods(to_integer, 0) -> [{[binary], {kylix_string, to_integer}}, {[list], "list_to_integer(S)"}];
methods(to_float, 0) -> [{[binary], {kylix_string, to_float}}, {[number], "float(S)"}];
methods(to_binary, 0) -> [{[binary, number, atom, list], "'~f'(S)"}];
methods(to_atom, 0) -> [{[binary], {kylix_string, to_atom}}];
methods(to_existing_atom, 0) -> [{[binary], {kylix_string, to_existing_atom}}];
methods(to_list, 0) -> [{[map], "maps:to_list(S)"}, {[tuple], "tuple_to_list(S)"}];
methods(to_map, 0) -> [{[list], "maps:from_list(S)"}];
methods(to_set, 0) -> [{[list], "#{V => [] || V <- S}"}];
methods(is_even, 0) -> [{[integer], "S rem 2 =:= 0"}];
methods(is_odd, 0) -> [{[integer], "S rem 2 =/= 0"}];
methods(abs, 0) -> [{[number], "abs(S)"}];
methods(round, 0) -> [{[number], "round(S)"}];
methods(clamp, 2) -> [{[number], "min(max(S, A), B)"}];
methods(times, 1) -> [{[integer], "[A(V) || V <- lists:seq(1, S)]"}];
methods(keys, 0) -> [{[map], "maps:keys(S)"}];
methods(values, 0) -> [{[map], "maps:values(S)"}];
methods(merge, 1) -> [{[map], "maps:merge(S, A)"}];
methods(with, 1) -> [{[map], "maps:with(A, S)"}];
methods(without, 1) -> [{[map], "maps:without(A, S)"}];
methods(select, 1) -> [{[map], "maps:with(A, S)"}];
methods(exclude, 1) -> [{[map], "maps:without(A, S)"}];
methods(has_key, 1) -> [{[map], "is_map_key(A, S)"}];
methods(get, 1) -> [{[map], "map_get(A, S)"}];
methods(get, 2) -> [{[map], "maps:get(A, S, B)"}];
methods(put, 2) -> [{[map], "S#{A => B}"}];
%% json is the one of OTP. The mark of a type of the program does not go to the text.
methods(to_json, 0) -> [{[any], "iolist_to_binary(json:encode(S, fun Encode(#{'__type__' := _} = M, E) -> Encode(maps:remove('__type__', M), E); Encode(V, E) -> json:encode_value(V, E) end))"}];
methods(from_json, 0) -> [{[binary], "json:decode(S)"}];
methods(remove, 1) -> [{[map], "maps:remove(A, S)"}];
methods(_, _) -> [].

%% -------------------------------------------------------------------
%% Queries: [from X in L where C let Y = E orderby K desc limit N select V]
%%
%%   [V@1 || X <- L, C, Y <- [E], V@1 <- [V]]
%%
%% The parts stay in the order in which they are written, and so in their
%% lines. In one line, V goes to the front, as anyone would write it.
%% -------------------------------------------------------------------

-define(WORDS, [from, in, where, 'let', orderby, groupby, into, having, limit, offset, select, by, join, left_join, right_join, full_join, cross_join, on]).

%% Two values together mean nothing in Erlang.
-spec query([element()]) -> boolean().
query(Inside) ->
    case skip(Inside) of
        [{atom, _, from}, {white_space, _, _} | T] ->
            case skip(T) of
                [{O, _} | _] -> O === '#';
                [{K, _, _} | _] -> K in [var, atom, integer, float, char, string];
                [{group, {O, _}, _, _} | _] -> O !== '(';
                _ -> false
            end;
        _ -> false
    end.

-spec query_exists(element(), state()) -> {code(), state()}.
query_exists({group, Open, Inside, _}, S0) ->
    At = place(Open),
    {_, [_ | T]} = lists:splitwith(fun is_space/1, Inside),
    Clauses = sources(clauses(T, from, place(hd(skip(Inside))), [], false)),
    {Parts, Q, S1} = qualifiers(Clauses, #{order => none, group => none, take => none, select => none, by => none, distinct => false, vars => []}, [], S0),
    map_get(select, Q) !== none andalso fail(At, "exists subquery does not take select", []),
    {Found, S2} = variable(S1),
    {["'~exists'(fun(", Found, ") -> [", Found, "() || ", lists:join(",", Parts), "] end)"], use(exists, S2)}.
-spec query(list | binary | map, element(), state()) -> {code(), state()}.
query(Kind, {group, Open, Inside, Close} = G, S0) ->
    case split_query_setops(Inside) of
        [_] -> query_single(Kind, G, S0);
        Parts ->
            Kind === binary andalso fail(place(Open), "union/intersect/except does not make a binary", []),
            {Lowered, S1} = lists:mapfoldl(fun
                ({op, {Op, OpAt}, _}, Sx) ->
                    Kind === map andalso Op in [union_all, intersect_all, except_all] andalso
                        fail(OpAt, "~s is not valid for a set query #{...}: sets do not keep duplicates", [Op]),
                    {{op, {Op, OpAt}}, use(Op, Sx)};
                (Branch, Sx) ->
                    query_single(Kind, {group, Open, Branch, Close}, Sx)
            end, S0, Parts),
            Combine = fun(Op, _, L, R) -> ["'~", atom_to_list(Op), "'(", L, ", ", R, ")"] end,
            Pass1 = fold_setop_level(Lowered, [intersect, intersect_all], Combine),
            [Final] = fold_setop_level(Pass1, [union, union_all, except, except_all], Combine),
            {Final, S1}
    end.

-spec query_single(list | binary | map, element(), state()) -> {code(), state()}.
query_single(Kind, {group, Open, Inside, _} = G, S0) ->
    At = place(Open),
    {Space, [_ | T]} = lists:splitwith(fun is_space/1, Inside),
    Clauses = sources(clauses(T, from, place(hd(skip(Inside))), [], false)),
    HasIntoOrHaving = lists:any(fun(C) -> element(1, C) in [into, having] end, Clauses),
    HasGroupBy = lists:any(fun(C) -> element(1, C) === groupby end, Clauses),
    HasSelect = lists:any(fun(C) -> element(1, C) === select end, Clauses),
    case HasGroupBy andalso (HasIntoOrHaving orelse not HasSelect) of
        true -> query_grouped(Kind, At, Clauses, S0);
        false ->
            HasIntoOrHaving andalso fail(At, "into/having requires group by", []),
            query_plain(Kind, G, Space, Clauses, S0)
    end.

-spec query_grouped(list | binary | map, place(), [part()], state()) -> {code(), state()}.
query_grouped(binary, At, _, _) -> fail(At, "group by does not make a binary", []);
query_grouped(Kind, At, Clauses, S0) ->
    {Pre, [{groupby, GAt, GEs} | AfterGroup]} = lists:splitwith(fun(C) -> element(1, C) !== groupby end, Clauses),
    something(GEs, groupby, GAt),
    {GroupVar, Post} = case AfterGroup of
        [{into, IntoAt, IntoEs} | Rest] ->
            case strip(IntoEs) of
                [{var, _, VName}] -> {atom_to_list(VName), Rest};
                _ -> fail(IntoAt, "into needs a variable name: group by Key into Group", [])
            end;
        _ -> {none, AfterGroup}
    end,
    {PreParts, PreQ, S1} = qualifiers(Pre, #{order => none, group => none, take => none, select => none, by => none, distinct => false, vars => []}, [], S0),
    KeyExprs = commas(GEs, []),
    {KeyCodes, S2} = lists:mapfoldl(fun walk/2, S1, KeyExprs),
    KeyTuple = case KeyCodes of
        [OneK] -> OneK;
        _ -> ["{", lists:join(", ", KeyCodes), "}"]
    end,
    RowVars = map_get(vars, PreQ),
    RowExpr = case RowVars of
        [] -> "ok";
        [OneV] -> atom_to_list(OneV);
        _ -> ["{", lists:join(", ", [atom_to_list(V) || V <- RowVars]), "}"]
    end,
    {GVar, S3} = case GroupVar of none -> variable(S2); _ -> {GroupVar, S2} end,
    {KVar, S4} = variable(S3),
    {IVar, S5} = variable(S4),
    GroupsGen = [GVar, " <- [#{'__type__' => kylix_group, key => ", KVar, ", items => ", IVar, "} || {", KVar, ", ", IVar, "} <- '~group_list'([{", KeyTuple, ", ", RowExpr, "} || ", lists:join(",", PreParts), "])]"],
    %% Post-group clauses operate only on the group variable (not raw row bindings).
    GEnv = case GroupVar of none -> #{}; _ -> #{list_to_atom(GroupVar) => map} end,
    {PostParts, PostQ, S6} = qualifiers(Post, #{order => none, group => none, take => none, select => none, by => none, distinct => false, vars => []}, [GroupsGen], use(group_list, S5#{env := GEnv})),
    #{order := Order, take := Take, select := Select, by := By, distinct := Distinct} = PostQ,
    Kind === list andalso Select === none andalso fail(At, "list query with group by needs select", []),
    {Give, S7} = Order === none andalso not Distinct andalso Take !== none ? variable(S6) : {"", S6},
    {Wrap, S8} = lists:foldl(fun
        ({_, none}, Acc) -> Acc;
        ({distinct, false}, Acc) -> Acc;
        ({distinct, true}, {W, X}) -> {["'~distinct'(" | W], use(distinct, X)};
        ({order, {_, Dirs}}, {W, X}) -> {["'~order'(", case lists:usort(Dirs) of [D] -> D; _ -> ["[", lists:join(", ", Dirs), "]"] end, ", " | W], use(order, X)};
        ({take, {Offset, Limit}}, {W, X}) when Order === none, not Distinct, Limit !== "infinity" ->
            {["'~limit'(", Offset, ", ", Limit, ", fun(", Give, ") -> " | W], use(limit, use(take, X))};
        ({take, {Offset, Limit}}, {W, X}) -> {["'~take'(", Offset, ", ", Limit, ", " | W], use(take, X)}
    end, {"", S7}, [{order, Order}, {distinct, Distinct}, {take, Take}]),
    Ends = Order === none andalso not Distinct andalso is_tuple(Take) andalso element(2, Take) !== "infinity",
    Closing = [[")" || Order !== none], [")" || Distinct], [Ends ? " end)" : ")" || Take !== none]],
    Item = fun(V) -> (Ends ? [Give, "(", item(Order, none, V), ")"] : item(Order, none, V)) end,
    Quals = lists:join(",", PostParts),
    case {Kind, Select, By} of
        {map, none, none} ->
            {["#{map_get(key, ", GVar, ") => map_get(items, ", GVar, ") || ", Quals, "}"], S8#{env := map_get(env, S0)}};
        {map, {_, SelEs}, none} ->
            {SelCode, S9} = inside(SelEs, S8),
            case Wrap of
                "" -> {["#{map_get(key, ", GVar, ") => ", SelCode, " || ", Quals, "}"], S9#{env := map_get(env, S0)}};
                _ -> {["maps:from_list(", Wrap, "[", Item(["{map_get(key, ", GVar, "), ", SelCode, "}"]), " || ", Quals, "]", Closing, ")"], S9#{env := map_get(env, S0)}}
            end;
        {map, {_, SelEs}, {_, ByEs}} ->
            {KCode, S9} = inside(ByEs, S8),
            {VCode, S10} = inside(SelEs, S9),
            case Wrap of
                "" -> {["#{", KCode, " => ", VCode, " || ", Quals, "}"], S10#{env := map_get(env, S0)}};
                _ -> {["maps:from_list(", Wrap, "[", Item(["{", KCode, ", ", VCode, "}"]), " || ", Quals, "]", Closing, ")"], S10#{env := map_get(env, S0)}}
            end;
        {list, {_, SelEs}, none} ->
            {SelCode, S9} = inside(SelEs, S8),
            {[Wrap, "[", Item(SelCode), " || ", Quals, "]", Closing], S9#{env := map_get(env, S0)}}
    end.

-spec query_plain(list | binary | map, element(), [element()], [part()], state()) -> {code(), state()}.
query_plain(Kind, {group, Open, Inside, _}, Space, Clauses, S0) ->
    At = place(Open),
    Lines = lines([text(E) || E <- Inside]),
    {Parts, Q, S2} = qualifiers(Clauses, #{order => none, group => none, take => none, select => none, by => none, distinct => false, vars => []}, [], S0),
    #{order := Order, group := Group, take := Take, select := Select, by := By, distinct := Distinct} = Q,
    Kind !== map andalso By !== none andalso fail(element(1, By), "by makes a map: #{from ... by ...}", []),
    Group !== none andalso By !== none andalso fail(element(1, By), "cannot combine groupby and by", []),
    {SelectAt, Selected} = case {Select, By} of
        {none, none} -> fail(At, "the query has no select", []);
        {none, {ByAt, _}} ->
            case [P || {source, _, P, _} <- Clauses] of
                [SinglePat] ->
                    case strip(SinglePat) of
                        [{var, _, _} = VarTok] -> {ByAt, [VarTok]};
                        _ -> fail(ByAt, "by without select requires a simple variable in from, or add select", [])
                    end;
                _ -> fail(ByAt, "by without select requires a single from source, or add select", [])
            end;
        {Sel, _} -> Sel
    end,
    Kind !== map andalso Group !== none andalso fail(At, "groupby makes a map: #{from ... groupby ... select ...}", []),
    Kind === binary andalso Group !== none andalso fail(At, "groupby makes a map", []),
    {Give, S20} = Order === none andalso not Distinct andalso Take !== none ? variable(S2) : {"", S2},
    {Wrap, S3} = lists:foldl(fun
        ({_, none}, Acc) -> Acc;
        ({distinct, false}, Acc) -> Acc;
        ({distinct, true}, {W, X}) -> {["'~distinct'(" | W], use(distinct, X)};
        ({group, _}, {W, X}) -> {["'~group'(" | W], use(group, X)};
        ({order, {_, Dirs}}, {W, X}) -> {["'~order'(", case lists:usort(Dirs) of [D] -> D; _ -> ["[", lists:join(", ", Dirs), "]"] end, ", " | W], use(order, X)};
        ({take, {Offset, Limit}}, {W, X}) when Order === none, not Distinct, Limit !== "infinity" ->
            {["'~limit'(", Offset, ", ", Limit, ", fun(", Give, ") -> " | W], use(limit, use(take, X))};
        ({take, {Offset, Limit}}, {W, X}) -> {["'~take'(", Offset, ", ", Limit, ", " | W], use(take, X)}
    end, {"", S20}, [{order, Order}, {distinct, Distinct}, {take, Take}, {group, Group}]),
    %% With no order or distinct, the limit ends the search.
    Ends = Order === none andalso not Distinct andalso is_tuple(Take) andalso element(2, Take) !== "infinity",
    Closing = [[")" || Order !== none], [")" || Distinct], [Ends ? " end)" : ")" || Take !== none], [")" || Group !== none]],
    Item = fun(V) -> (Ends ? [Give, "(", item(Order, Group, V), ")"] : item(Order, Group, V)) end,
    Short = Lines === 0 andalso Wrap === "",
    Pre = [text(E) || E <- Space],
    Quals = lists:join(",", Parts),
    PairOrNone = case By of
        {_, ByEs} ->
            split_pair(Selected) !== none andalso fail(SelectAt, "cannot combine select Key => Value with by", []),
            {ByEs, Selected};
        none -> split_pair(Selected)
    end,
    case PairOrNone of
        {Key, Value} when Kind === map, Group === none ->
            (skip(Key) !== [] andalso skip(Value) !== []) orelse fail(SelectAt, "select Key => Value needs both key and value", []),
            {K, Sa} = inside(Key, S3), {V, Sb} = inside(Value, Sa),
            case Short of
                true -> {["#{", string:trim(str(K)), " => ", string:trim(str(V)), " || ", Pre, Quals, "}"], Sb};
                false ->
                    {V1, Sc} = variable(Sb), {V2, Sd} = variable(Sc),
                    Last = [", ", V1, " <- [", K, "], ", V2, " <- [", V, "]"],
                    case Wrap of
                        "" -> {["#{", V1, " => ", V2, " || ", Pre, Quals, Last, "}"], Sd};
                        _ -> {["maps:from_list(", Wrap, "[", Item([${, V1, ", ", V2, $}]), " || ", Pre, Quals, Last, "]", Closing, ")"], Sd}
                    end
            end;
        {_, _} -> fail(SelectAt, "only #{from ...} without groupby selects Key => Value", []);
        none when Kind === map, Group === none ->
            skip(Selected) !== [] orelse fail(SelectAt, "select needs an expression", []),
            {V, Sa} = inside(Selected, S3),
            Plain = string:trim(str(V)),
            case Short of
                true -> {["#{", Plain, " => [] || ", Pre, Quals, "}"], Sa};
                false ->
                    {V1, Sb} = variable(Sa),
                    Last = [", ", V1, " <- [", V, "]"],
                    case Wrap of
                        "" -> {["#{", V1, " => [] || ", Pre, Quals, Last, "}"], Sb};
                        _ ->
                            {V2, Sc} = variable(Sb),
                            List = [Wrap, "[", Item(V1), " || ", Pre, Quals, Last, "]", Closing],
                            {["#{", V2, " => [] || ", V2, " <- ", List, "}"], Sc}
                    end
            end;
        none ->
            skip(Selected) !== [] orelse fail(SelectAt, "select needs an expression", []),
            {V, Sa} = inside(Selected, S3),
            Plain = string:trim(str(V)),
            Bits = Kind === binary andalso Wrap === "",
            IsBits = case strip(Selected) of [G] -> is_group(G, '<<'); _ -> false end,
            if
                Short, Bits, IsBits -> {["<< ", Plain, " || ", Pre, Quals, " >>"], Sa};
                Short, not Bits, Kind !== binary -> {["[", Plain, " || ", Pre, Quals, "]"], Sa};
                true ->
                    {V1, Sb} = variable(Sa),
                    Last = [", ", V1, " <- [", V, "]"],
                    case Bits of
                        true -> {["<< <<", V1, "/bitstring>> || ", Pre, Quals, Last, " >>"], Sb};
                        false ->
                            List = [Wrap, "[", Item(V1), " || ", Pre, Quals, Last, "]", Closing],
                            {case Kind of binary -> ["list_to_bitstring(", List, ")"]; _ -> List end, Sb}
                    end
            end
    end.

-spec item(Order :: none | {code(), [erlang:string()]}, Group :: none | code(), code()) -> code().
item(Order, Group, V) ->
    V1 = case Group of none -> V; _ -> [${, Group, ", ", V, $}] end,
    case Order of none -> V1; {K, _} -> [${, K, ", ", V1, $}] end.

%% [{Word, Place, Elements}]. A word is one of the query only after a value: P.select and {select, 1} are not.
-spec clauses([element()], Word :: atom(), place(), Acc :: [element()], Ended :: boolean()) -> [part()].
clauses([E | T], Word, At, Acc, Ended) ->
    TwoWord = case {Ended, E} of
        {true, {atom, _, order}} ->
            case skip(T) of [{atom, _, by} | Rest] -> {orderby, Rest}; _ -> none end;
        {true, {atom, _, group}} ->
            case skip(T) of [{atom, _, by} | Rest] -> {groupby, Rest}; _ -> none end;
        {true, {atom, _, inner}} ->
            case skip(T) of [{atom, _, join} | Rest] -> {join, Rest}; _ -> none end;
        {true, {atom, _, left}} ->
            case skip(T) of [{atom, _, join} | Rest] -> {left_join, Rest}; _ -> none end;
        {true, {atom, _, right}} ->
            case skip(T) of [{atom, _, join} | Rest] -> {right_join, Rest}; _ -> none end;
        {true, {atom, _, full}} ->
            case skip(T) of [{atom, _, join} | Rest] -> {full_join, Rest}; _ -> none end;
        {true, {atom, _, cross}} ->
            case skip(T) of [{atom, _, join} | Rest] -> {cross_join, Rest}; _ -> none end;
        _ -> none
    end,
    case TwoWord of
        {W2, Rest2} -> [{Word, At, Acc.reverse()} | clauses(Rest2, W2, place(E), [], false)];
        none ->
            Name = case E of {atom, _, A} -> A; {'let', _} -> 'let'; _ -> none end,
            IsWord = case Name of
                in -> Word in [from, in, join, left_join, right_join, full_join, cross_join];
                on -> Word === in;
                _ -> true
            end,
            case Ended andalso IsWord andalso lists:member(Name, ?WORDS) of
                true -> [{Word, At, Acc.reverse()} | clauses(T, Name, place(E), [], false)];
                false -> clauses(T, Word, At, [E | Acc], is_space(E) ? Ended : ends(E))
            end
    end;
clauses([], Word, At, Acc, _) -> [{Word, At, Acc.reverse()}].

-spec ends(element()) -> boolean().
ends({group, _, _, _}) -> true;
ends({raw, _}) -> true;
ends({is, _, _, _, _, _, _}) -> true;
ends({K, _, _}) -> K in [var, atom, integer, float, char, string, sigil_suffix];
ends({Word, _}) -> erl_scan:reserved_word(Word) andalso Word not in ['andalso', 'orelse', 'and', 'or', 'not', 'xor', 'div', 'rem', 'band', 'bor', 'bxor', 'bnot', 'bsl', 'bsr', 'catch', 'of', 'when', 'let', 'fun'];
ends(_) -> false.

%% from A in X, B in Y: a from and its in are {source, Place, Pattern, List}.
-spec sources([part()]) -> [part()].
sources([{from, At, Pattern}, {in, _, Es} | T]) ->
    case T of
        [{in, At1, _} | _] ->
            {After, Before} = lists:splitwith(E -> element(1, E) !== ',', Es.reverse()),
            Before !== [] orelse fail(At1, "there is an in without its from", []),
            Next = case lists:splitwith(fun is_space/1, After.reverse()) of {Sp, [{atom, _, from} | N]} -> Sp ++ N; {Sp, N} -> Sp ++ N end,
            [{source, At, Pattern, tl(Before).reverse()} | sources([{from, At1, Next} | T])];
        _ -> [{source, At, Pattern, Es} | sources(T)]
    end;
sources([{cross_join, _, _}, {in, _, _}, {on, OnAt, _} | _]) ->
    fail(OnAt, "cross join does not take an on condition", []);
sources([{cross_join, At, Pattern}, {in, _, Es} | T]) ->
    [{join, cross, At, Pattern, Es, none} | sources(T)];
sources([{J, At, Pattern}, {in, _, Es}, {on, _, Cond} | T]) when J in [join, left_join, right_join, full_join] ->
    Kind = case J of join -> inner; left_join -> left; right_join -> right; full_join -> full end,
    [{join, Kind, At, Pattern, Es, Cond} | sources(T)];
sources([{J, At, _} | _]) when J in [join, left_join, right_join, full_join] ->
    fail(At, "join needs in and on: join Y in List on Cond", []);
sources([{cross_join, At, _} | _]) ->
    fail(At, "cross join needs in: cross join Y in List", []);
sources([{on, At, _} | _]) ->
    fail(At, "there is an on without its join", []);
sources([{from, At, _} | _]) -> fail(At, "from needs its in: from X in List", []);
sources([{in, At, _} | _]) -> fail(At, "there is an in without its from", []);
sources([H | T]) -> [H | sources(T)];
sources([]) -> [].

-spec wrap_query_src([element()], static_type(), code(), state()) -> {code(), state()}.
wrap_query_src(From, FromT, RawCode, S) ->
    case strip(From) of
        [{group, {'[', _}, _, _}] -> {RawCode, S};
        [{atom, _, M}, {':', _}, {atom, _, F}, {group, {'(', _}, _, _}]
          when (M === kylix_yaml orelse M === kylix_json orelse M === kylix_csv) andalso (F === file orelse F === files);
               M === kylix_http_query andalso F === json;
               M === kylix_k8s_query andalso F in [resource, pods, deployments, services, watch];
               M === kylix_db andalso F === table ->
            {["'~query_src'(", RawCode, ")"], use(query_src, S)};
        _ when FromT === string; FromT === binary; FromT === set ->
            {RawCode, S};
        _ ->
            case FromT of
                {list, json} -> {["'~query_src'(", RawCode, ")"], use(query_src, S)};
                {list, _} -> {RawCode, S};
                list -> {RawCode, S};
                _ ->
                    case bounds(strip(From)) of
                        none -> {["'~query_src'(", RawCode, ")"], use(query_src, S)};
                        _ -> {RawCode, S}
                    end
            end
    end.

-spec qualifiers([part()], map(), Acc :: [code()], state()) -> {[code()], map(), state()}.
qualifiers([], Q, Acc, S) -> {Acc.reverse(), Q, S};
qualifiers([{source, At, Pattern, From} | T], Q, Acc, S) ->
    (skip(Pattern) !== [] andalso skip(From) !== []) orelse fail(At, "from needs its in: from X in List", []),
    FromT = infer_expr(From, S),
    IsStrSource = FromT === string andalso split_pair(Pattern) === none andalso
        case strip(Pattern) of [G0] -> not is_group(G0, '<<'); _ -> true end,
    ElemT = case FromT of {list, ET} -> ET; json -> json; _ -> any end,
    {Code, Arrow, ExtraQual, S1} = case IsStrSource of
        true ->
            {Pre, Rest0} = lists:splitwith(fun is_space/1, Pattern),
            {PostRev, CoreRev} = lists:splitwith(fun is_space/1, lists:reverse(Rest0)),
            Core = lists:reverse(CoreRev),
            Post = lists:reverse(PostRev),
            case Core of
                [{var, _, '_'}] ->
                    {[[text(E) || E <- Pre], "<<_/utf8>>", [text(E) || E <- Post]], "<=", [], S};
                _ ->
                    {CpVar, Sa} = variable(S),
                    {PCode, Sb} = walk(Core, Sa),
                    Env1 = bind_pattern(Pattern, string, map_get(env, Sb)),
                    {[[text(E) || E <- Pre], "<<", CpVar, "/utf8>>", [text(E) || E <- Post]], "<=",
                     [[PCode, " <- [<<", CpVar, "/utf8>>]"]], Sb#{env := Env1}}
            end;
        false ->
            {Pat1, _, S0} = rewrite_pat(Pattern, ElemT, S),
            {C0, Sa} = case split_pair(Pat1) of
                {K, V} -> {P1, Sx} = walk(K, S0), {P2, Sy} = walk(V, Sx), {[P1, ":=", P2], Sy};
                none -> walk(Pat1, S0)
            end,
            Arr = case strip(Pat1) of
                [G] ->
                    case is_group(G, '<<') andalso (FromT === binary orelse FromT === string orelse FromT === any) of
                        true -> "<=";
                        false -> "<-"
                    end;
                _ -> "<-"
            end,
            Env1 = bind_pattern(Pattern, ElemT, map_get(env, Sa)),
            {C0, Arr, [], Sa#{env := Env1}}
    end,
    {Code1, S2} = case {strip(From), S1} of
        {[{atom, _, ets}, {group, {'(', _}, Tab, _}], #{functions := Fs}} when not is_map_key({ets, 1}, Fs) ->
            {TabCode, Sc} = inside(Tab, S1),
            Before = [text(E) || E <- lists:takewhile(fun is_space/1, From)],
            After = [text(E) || E <- lists:takewhile(fun is_space/1, From.reverse()).reverse()],
            {[Before, "ets:select(", TabCode, ", ", match_spec(Pattern, T), ")", After], Sc};
        _ ->
            {RawCode, Sc} = inside(From, S1),
            case Arrow === "<-" andalso split_pair(Pattern) === none of
                true -> wrap_query_src(From, FromT, RawCode, Sc);
                false -> {RawCode, Sc}
            end
    end,
    PatVars = pattern_vars(Pattern),
    Vars1 = map_get(vars, Q) ++ [V || V <- PatVars, not lists:member(V, map_get(vars, Q))],
    qualifiers(T, Q#{vars := Vars1}, ExtraQual ++ [[Code, Arrow, Code1] | Acc], S2);
qualifiers([{join, cross, At, Pattern, From, none} | T], Q, Acc, S) ->
    qualifiers([{source, At, Pattern, From} | T], Q, Acc, S);
qualifiers([{join, inner, At, Pattern, From, Cond} | T], Q, Acc, S) ->
    something(Cond, on, At),
    qualifiers([{source, At, Pattern, From}, {where, At, Cond} | T], Q, Acc, S);
qualifiers([{join, left, At, Pattern, From, Cond} | T], Q, Acc, S) ->
    (skip(Pattern) !== [] andalso skip(From) !== []) orelse fail(At, "left join needs Pattern in List on Cond", []),
    something(Cond, on, At),
    FromT = infer_expr(From, S),
    ElemT = case FromT of {list, ET} -> ET; json -> json; _ -> any end,
    {Pat1, _, S0} = rewrite_pat(Pattern, ElemT, S),
    {PatCode, S1} = walk(Pat1, S0),
    {FromCode0, S2} = inside(From, S1),
    {FromCode, S2b} = wrap_query_src(From, FromT, FromCode0, S2),
    EnvR = bind_pattern(Pattern, ElemT, map_get(env, S2b)),
    {CondCode, S3} = walk(Cond, S2b#{env := EnvR}),
    {MsVar, S4} = variable(S3),
    RVars = pattern_vars(Pattern),
    JoinQual = case strip(Pat1) of
        [{var, _, _}] ->
            [PatCode, " <- case [", PatCode, " || ", PatCode, " <- ", FromCode, ", ", CondCode, "] of [] -> [undefined]; ", MsVar, " -> ", MsVar, " end"];
        _ ->
            EmptyTuple = ["{", lists:join(", ", lists:duplicate(length(RVars), "undefined")), "}"],
            TupleVars = ["{", lists:join(", ", [atom_to_list(V) || V <- RVars]), "}"],
            [TupleVars, " <- case [", TupleVars, " || ", PatCode, " <- ", FromCode, ", ", CondCode, "] of [] -> [", EmptyTuple, "]; ", MsVar, " -> ", MsVar, " end"]
    end,
    Vars1 = map_get(vars, Q) ++ [V || V <- RVars, not lists:member(V, map_get(vars, Q))],
    qualifiers(T, Q#{vars := Vars1}, [JoinQual | Acc], S4#{env := EnvR});
qualifiers([{join, JKind, At, Pattern, From, Cond} | T], Q, Acc, S) when JKind === right; JKind === full ->
    (skip(Pattern) !== [] andalso skip(From) !== []) orelse fail(At, "~s join needs Pattern in List on Cond", [JKind]),
    something(Cond, on, At),
    FromT = infer_expr(From, S),
    ElemT = case FromT of {list, ET} -> ET; json -> json; _ -> any end,
    {Pat1, _, S0} = rewrite_pat(Pattern, ElemT, S),
    {PatCode, S1} = walk(Pat1, S0),
    {FromCode0, S2} = inside(From, S1),
    {FromCode, S2b} = wrap_query_src(From, FromT, FromCode0, S2),
    EnvR = bind_pattern(Pattern, ElemT, map_get(env, S2b)),
    {CondCode, S3} = walk(Cond, S2b#{env := EnvR}),
    LVars = map_get(vars, Q),
    RVars = pattern_vars(Pattern),
    {LPat, EmptyL} = case LVars of
        [SingleL] -> {atom_to_list(SingleL), "undefined"};
        _ -> {["{", lists:join(", ", [atom_to_list(V) || V <- LVars]), "}"],
              ["{", lists:join(", ", lists:duplicate(length(LVars), "undefined")), "}"]}
    end,
    RPatTuple = case strip(Pat1) of
        [{var, _, _}] -> PatCode;
        _ -> ["{", lists:join(", ", [atom_to_list(V) || V <- RVars]), "}"]
    end,
    LeftList = ["[", LPat, " || ", lists:join(",", lists:reverse(Acc)), "]"],
    RightList = case strip(Pat1) of
        [{var, _, _}] -> FromCode;
        _ -> ["[", RPatTuple, " || ", PatCode, " <- ", FromCode, "]"]
    end,
    HelperAtom = JKind === right ? rjoin : fjoin,
    HelperName = JKind === right ? "'~rjoin'" : "'~fjoin'",
    MatchFun = ["fun(", LPat, ", ", RPatTuple, ") -> ", CondCode, "; (_, _) -> false end"],
    JoinQual = ["{", LPat, ", ", RPatTuple, "} <- ", HelperName, "(", LeftList, ", ", RightList, ", ", EmptyL, ", ", MatchFun, ")"],
    Vars1 = LVars ++ [V || V <- RVars, not lists:member(V, LVars)],
    qualifiers(T, Q#{vars := Vars1}, [JoinQual], use(HelperAtom, S3#{env := EnvR}));
qualifiers([{where, At, Es} | T], Q, Acc, S) -> something(Es, where, At), {Code, S1} = walk(Es, S), qualifiers(T, Q, [Code | Acc], S1);
qualifiers([{having, At, Es} | T], Q, Acc, S) -> something(Es, having, At), {Code, S1} = walk(Es, S), qualifiers(T, Q, [Code | Acc], S1);
qualifiers([{'let', At, Es} | T], Q, Acc, S) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Es),
    case Rest of
        [{var, _, VName} = V | T1] ->
            case lists:splitwith(fun is_space/1, T1) of
                {Space1, [{'=', _} | Value]} ->
                    something(Value, 'let', At),
                    ValType = infer_expr(Value, S),
                    {Code, S1} = walk(Value, S),
                    Env1 = ValType === any ? map_get(env, S1) : (map_get(env, S1))#{VName => ValType},
                    Vars1 = lists:member(VName, map_get(vars, Q)) ? map_get(vars, Q) : map_get(vars, Q) ++ [VName],
                    qualifiers(T, Q#{vars := Vars1}, [[[text(E) || E <- Space], text(V), [text(E) || E <- Space1], "<- [", Code, "]"] | Acc], S1#{env := Env1});
                _ -> fail(At, "let is written as let Name = Value", [])
            end;
        _ -> fail(At, "let is written as let Name = Value", [])
    end;
qualifiers([{orderby, At, Es} | T], Q, Acc, S) ->
    once(order, orderby, At, Q),
    something(Es, orderby, At),
    {Keys, Dirs} = lists:unzip([direction(K) || K <- commas(Es, [])]),
    {Codes, S1} = lists:mapfoldl(fun walk/2, S, Keys),
    {V, S2} = variable(S1),
    %% Two or more are compared as a list.
    {Open, Close} = Dirs === [hd(Dirs)] ? {"[", "]"} : {"[[", "]]"},
    qualifiers(T, Q#{order := {V, Dirs}}, [[" ", V, " <- ", Open, lists:join(",", Codes), Close] | Acc], S2);
qualifiers([{groupby, At, Es} | T], Q, Acc, S) ->
    once(group, groupby, At, Q),
    something(Es, groupby, At),
    {Code, S1} = walk(Es, S),
    {V, S2} = variable(S1),
    qualifiers(T, Q#{group := V}, [[" ", V, " <- [", Code, "]"] | Acc], S2);
%% These are for the whole list, so they go before it. Their lines stay.
qualifiers([{Word, At, Es} | T], Q = #{take := Take}, Acc, S) when Word in [limit, offset] ->
    something(Es, Word, At),
    {Code, S1} = walk(strip(Es), S),
    Text = str(Code),
    lines(Text) === 0 orelse fail(At, "~s has to be in one line", [Word]),
    {Offset, Limit} = case Take of none -> {"0", "infinity"}; _ -> Take end,
    Take1 = case Word of
        limit when Limit === "infinity" -> {Offset, Text};
        offset when Offset === "0" -> {Text, Limit};
        _ -> fail(At, "there are two ~s", [Word])
    end,
    [Last | Acc1] = Acc,
    qualifiers(T, Q#{take := Take1}, [[Last | [text(E) || E <- Es, is_space(E)]] | Acc1], S1);
qualifiers([{select, At, Es} | T], Q, Acc, S) ->
    once(select, select, At, Q),
    something(Es, select, At),
    case T of
        [] -> ok;
        [{by, _, _}] -> ok;
        [{_, NextAt, _} | _] -> fail(NextAt, "select is the last part of a query", [])
    end,
    {IsDistinct, SelEs} = case skip(Es) of
        [{atom, _, distinct}, {white_space, _, _} | Rest] ->
            skip(Rest) !== [] orelse fail(At, "select distinct needs an expression", []),
            {true, Rest};
        _ -> {false, Es}
    end,
    qualifiers(T, Q#{select := {At, SelEs}, distinct := IsDistinct}, Acc, S);
qualifiers([{by, At, Es}], Q, Acc, S) ->
    once(by, by, At, Q),
    something(Es, by, At),
    qualifiers([], Q#{by := {At, Es}}, Acc, S);
qualifiers([{by, _, _}, {_, At, _} | _], _, _, _) -> fail(At, "by is the last part of a query", []).

-spec something([element()], Word :: atom(), place()) -> true.
something(Es, Word, At) -> skip(Es) !== [] orelse fail(At, "there is nothing after ~s", [Word]).

-spec pattern_vars([element()]) -> [atom()].
pattern_vars(Es) -> lists:reverse(pattern_vars(Es, [])).

-spec pattern_vars([element()], [atom()]) -> [atom()].
pattern_vars([], Acc) -> Acc;
pattern_vars([{var, _, V} | T], Acc) when V !== '_' ->
    case lists:member(V, Acc) of
        true -> pattern_vars(T, Acc);
        false -> pattern_vars(T, [V | Acc])
    end;
pattern_vars([{group, _, Inside, _} | T], Acc) -> pattern_vars(T, pattern_vars(Inside, Acc));
pattern_vars([_ | T], Acc) -> pattern_vars(T, Acc).

-spec once(Field :: atom(), Word :: atom(), place(), map()) -> true.
once(Field, Word, At, Q) -> map_get(Field, Q) === none orelse fail(At, "there are two ~s", [Word]).

%% Key => Value
-spec split_pair([element()]) -> none | {[element()], [element()]}.
split_pair(Es) ->
    case lists:splitwith(E -> element(1, E) !== '=>', Es) of {K, [_ | V]} -> {K, V}; _ -> none end.

-spec commas([element()], Acc :: [[element()]]) -> [[element()]].
commas(Es, Acc) ->
    case lists:splitwith(E -> element(1, E) !== ',', Es) of
        {L, [_ | T]} -> commas(T, [L | Acc]);
        {L, []} -> lists:reverse([L | Acc])
    end.

-spec direction([element()]) -> {[element()], erlang:string()}.
direction(Es) ->
    {Space, Rest} = lists:splitwith(fun is_space/1, Es.reverse()),
    case Rest of
        [{atom, _, D}, B | T] when D in [asc, desc] ->
            is_space(B) ? {lists:reverse(T, Space.reverse()), atom_to_list(D)} : {Es, "asc"};
        _ -> {Es, "asc"}
    end.

%% -------------------------------------------------------------------
%% from {Id, P} in ets(Table) where Id === Key
%%
%% The table is asked only for the rows that the pattern and the simplest
%% conditions allow, by its key when it is known. The conditions stay in the
%% query too, so here it is enough never to leave out a row that serves.
%% -------------------------------------------------------------------

-spec match_spec([element()], [part()]) -> code().
match_spec(Pattern0, Next0) ->
    Pattern = sigils(Pattern0),
    Next = [case P of {where, At, Es} -> {where, At, sigils(Es)}; _ -> P end || P <- Next0],
    Bound = [N || {var, _, N} <- plain(Pattern)] ++ lists:append([bound(C) || C <- Next]),
    Conditions = lists:append([conditions(Es) || {where, _, Es} <- Next]),
    Known = [C || {N, _, V} = C <- Conditions, N in Bound, [] === [X || {var, _, X} <- plain([V]), X in ['_' | Bound]]],
    Equal = #{N => constant(V) || {N, '=:=', V} <- Known},
    Names = lists:uniq([N || {var, _, N} <- plain(Pattern), N !== '_', not is_map_key(N, Equal)]),
    Numbers = #{N => ["'$", integer_to_list(I), "'"] || {I, N} <- lists:enumerate(Names)},
    try pattern(strip(Pattern), Equal, Numbers) of
        Head -> ["[{", Head, ", [", lists:join(", ", [["{'", atom_to_list(Op), "', ", map_get(N, Numbers), ", {const, ", constant(V), "}}"] || {N, Op, V} <- Known, is_map_key(N, Numbers)]), "], ['$_']}]"]
    catch throw:any -> "[{'_', [], ['$_']}]"
    end.

%% A text with a sigil or UTF-8 string is one element for ETS match_spec.
-spec sigils([element()]) -> [element()].
sigils([{sigil_prefix, _, X} = A, B, C | T]) when X !== f, X !== h, X !== i, X !== r, X !== '' -> [{raw, str([text(A), text(B), text(C)])} | sigils(T)];
sigils([{string, _, _} = E | T]) -> [{raw, str(utf8_string_one(E))} | sigils(T)];
sigils([{group, {'<<', _}, _, _} = G | T]) -> [G | sigils(T)];
sigils([{group, Open, Inside, Close} | T]) -> [{group, Open, sigils(Inside), Close} | sigils(T)];
sigils([E | T]) -> [E | sigils(T)];
sigils([]) -> [].

-spec bound(part()) -> [atom()].
bound({source, _, P, _}) -> [N || {var, _, N} <- plain(P)];
bound({'let', _, Es}) -> [N || {var, _, N} <- skip(Es).take(1)];
bound(_) -> [].

%% Variable Operator Value, of what is joined only by andalso.
-spec conditions([element()]) -> [{atom(), atom(), element()}].
conditions(Es) ->
    Flat = [E || E <- Es, not is_space(E)],
    case Flat.any(E -> element(1, E) in ['orelse', 'or', 'xor', 'not', '=', 'catch', '->']) of
        true -> [];
        false -> conditions(Flat, [], [])
    end.

-spec conditions([element()], Acc :: [element()], [{atom(), atom(), element()}]) -> [{atom(), atom(), element()}].
conditions([E | T], Acc, All) when element(1, E) === 'andalso'; element(1, E) === ',' -> conditions(T, [], condition(Acc.reverse()) ++ All);
conditions([E | T], Acc, All) -> conditions(T, [E | Acc], All);
conditions([], Acc, All) -> condition(Acc.reverse()) ++ All.

%% X in A..B is (X >= A andalso X =< B).
-spec condition([element()]) -> [{atom(), atom(), element()}].
condition([{group, {'(', _}, Inside, _}]) -> conditions(Inside);
condition([A, {Op, _}, B]) ->
    case lists:keyfind(Op, 1, [{'=:=', '=:='}, {'=/=', '=/='}, {'==', '=='}, {'/=', '/='}, {'<', '>'}, {'>', '<'}, {'>=', '=<'}, {'=<', '>='}]) of
        {_, Other} -> [{N, Op, B} || {var, _, N} <- [A], is_constant(B)] ++ [{N, Other, A} || {var, _, N} <- [B], is_constant(A)];
        false -> []
    end;
condition(_) -> [].

%% A variable, a literal, or a tuple or list of them. Of the binaries, those with only texts and numbers.
-spec is_constant(element()) -> boolean().
is_constant({raw, _}) -> true;
is_constant({group, {'<<', _}, Inside, _}) -> Inside.all(fun({K, _}) -> K in [',', '/']; ({atom, _, T}) -> T === utf8; ({K, _, _}) -> K in [integer, char, string, white_space]; (_) -> false end);
is_constant({group, {O, _}, Inside, _}) -> (O === '{' orelse O === '[') andalso Inside.all(E -> element(1, E) === ',' orelse is_space(E) orelse is_constant(E));
is_constant({K, _, _}) -> K in [var, atom, integer, float, char, string];
is_constant(_) -> false.

-spec constant(element()) -> code().
constant(V) -> lists:join(" ", [text(T) || T <- plain([V])]).

%% The pattern as a term. What a term can not say accepts everything.
-spec pattern([element()], Equal :: #{atom() => code()}, Numbers :: #{atom() => code()}) -> code().
pattern([], _, _) -> [];
pattern([E | T], Equal, Numbers) ->
    Code = case E of
        {var, _, N} -> case Equal of #{N := V} -> V; _ -> maps:get(N, Numbers, "'_'") end;
        {group, {O, _}, Inside, _} when O in ['{', '['] -> [atom_to_list(O), pattern(Inside, Equal, Numbers), case O of '{' -> "}"; _ -> "]" end];
        {K, _, _} when K in [atom, integer, float, char, string] -> text(E);
        {raw, Text} -> Text;
        {group, {'<<', _}, _, _} -> is_constant(E) ? constant(E) : throw(any);
        {white_space, _, _} -> " ";
        {comment, _, _} -> "";
        {':=', _} -> "=>";
        {O, _} when O in [',', '|'] -> text(E);
        {'#', _} -> case T of [G | _] -> is_group(G, '{') ? "#" : throw(any); _ -> throw(any) end;
        _ -> throw(any)
    end,
    [Code | pattern(T, Equal, Numbers)].

%% -------------------------------------------------------------------
%% Texts with Values
%% -------------------------------------------------------------------

%% One binary, made at once. Source is how the text is written, that may have more lines than Value: """.
-spec interpolate(f | h, erlang:string(), Source :: erlang:string(), place(), state()) -> {code(), state()}.
interpolate(Sigil, Value, Source, At, S) ->
    Lines = lines(Source),
    Before = case Source of [$", $", $" | _] -> 1; _ -> 0 end,
    %% A new line of the value may also be \n, in the same line of the file.
    Same = Lines === lines(Value) + 2 * Before,
    {Parts, S1} = parts(Value, Sigil, Same, At, [], S),
    First = [$\n || Same, Before === 1],
    Code = case Parts of
        %% It is a binary already.
        [{value, Code0}] -> [First, Code0];
        _ -> ["<<", First, lists:join(", ", [K === text ? P : ["(", P, ")/binary"] || {K, P} <- Parts]), ">>"]
    end,
    Code1 = [Code, lists:duplicate(max(0, Lines - lines(Code)), $\n)],
    case Sigil of h -> {["{safe, ", Code1, "}"], S1}; _ -> {Code1, S1} end.

-spec lines(unicode:chardata()) -> non_neg_integer().
lines(Text) when is_binary(Text) -> length([1 || <<$\n>> <= Text]);
lines(Text) -> length([1 || $\n <- str(Text)]).

-spec parts(erlang:string(), f | h, Same :: boolean(), place(), Acc, state()) -> {Acc, state()} when Acc :: [{text | value, code()}].
parts(Text, Sigil, Same, At, Acc, S) ->
    case string:split(Text, "{{") of
        [Rest] -> {lists:reverse([{text, literal(Rest, Same)} || Rest !== []] ++ Acc), S};
        [Before, Inside] ->
            {Code, Align, Format, Rest, S1} = expression(Inside, [], At, S),
            {Code1, S2} = format(Format, Code, S1),
            {Code2, S3} = align(Align, Code1, S2),
            %% What is formatted is a binary already, but may have what means something in HTML.
            {Code3, S4} = case Sigil of
                _ when Sigil !== h, Format !== []; Sigil !== h, Align !== [] -> {Code2, S3};
                _ -> {["'~", atom_to_list(Sigil), "'(", Code2, ")"], use(Sigil, S3)}
            end,
            parts(Rest, Sigil, Same, At, [{value, Code3} | [{text, literal(Before, Same)} || Before !== []] ++ Acc], S4)
    end.

-spec literal(erlang:string(), Same :: boolean()) -> code().
literal(Text, true) ->
    [lists:join("\n", [quote(L) || L <- keep_lines(Text)]), "/utf8"];
literal(Text, false) -> [quote(Text), "/utf8"].

-spec quote(erlang:string()) -> code().
quote(Text) -> [$", [case C of $" -> "\\\""; $\\ -> "\\\\"; $\n -> "\\n"; $\r -> "\\r"; _ when C < 32; C === 127 -> io_lib:format("\\x{~.16B}", [C]); _ -> C end || C <- Text], $"].

-spec keep_lines(erlang:string()) -> [erlang:string()].
keep_lines(Text) ->
    case string:split(Text, "\n") of [Last] -> [Last]; [L, Rest] -> [L ++ [$\n] | keep_lines(Rest)] end.

%% It ends in the first "}}" with which it is complete: {{#{a => #{b => 1}}}}.
-spec expression(erlang:string(), Before :: erlang:string(), place(), state()) -> {code(), Align :: erlang:string(), Format :: erlang:string(), Rest :: erlang:string(), state()}.
expression(Text, Before, At, S) ->
    case string:split(Text, "}}") of
        [_] ->
            [Shown | _] = string:split(Before ++ Text, "}}"),
            fail(At, "\"{{\" without an expression and its \"}}\": ~ts~ts", [string:slice(Shown, 0, 60), why(Shown, At, S)]);
        [Part, Rest] ->
            All = Before ++ Part,
            Formats = case re:run(All, ?FORMAT, [dotall, unicode, {capture, all_but_first, list}]) of
                {match, [E, Align, Format]} -> [{E, Align, Format}];
                {match, [E, Align]} -> [{E, Align, []}];
                _ -> []
            end,
            case [{Code, A, F, S1} || {E, A, F} <- [{All, [], []} | Formats], {ok, Code, S1} <- [complete(E, At, S)]] of
                [{Code, A, F, S1} | _] -> {Code, A, F, Rest, S1};
                [] -> expression([$} | Rest], All ++ [$}], At, S)
            end
    end.

%% a:b alone means nothing in Erlang: it is a value and its format.
-spec complete(erlang:string(), place(), state()) -> no | {ok, code(), state()}.
complete(Text, At, S) ->
    case parse(Text, At, S) of
        {ok, Code, [E], S1} -> is_format(E) ? no : {ok, Code, S1};
        _ -> no
    end.

-spec is_format(erl_parse:abstract_expr()) -> boolean().
is_format({remote, _, _, _}) -> true;
is_format({op, _, _, A}) -> is_format(A);
is_format({op, _, _, _, B}) -> is_format(B);
is_format({'case', _, _, Clauses}) -> Clauses.any(({clause, _, _, _, Body}) -> is_format(lists:last(Body)));
is_format(_) -> false.

-spec parse(erlang:string(), place(), state()) -> {ok, code(), [erl_parse:abstract_expr()], state()} | {error, code()}.
parse(Text, At, S) ->
    case scan(Text) of
        {ok, Tokens} ->
            Tree = in_expression(tree(Tokens), memory(contexts, fun() -> #{} end)),
            %% With a { still open the text goes on, after this }}.
            Open = [1 || {O, _} <- Tree, O in ['(', '[', '{', '<<', 'begin', 'case', 'if', 'receive', 'try', 'fun']] !== [],
            {Code, S1} = try walk(Open ? Tree : level(Tree, false, code), S) catch throw:{?MODULE, _, Family, Reason} -> throw({?MODULE, At, Family, Reason}) end,
            {ok, Plain, End} = erl_scan:string(str(io_lib:format("~ts", [Code])), 1),
            %% ?NAME is an expression as NAME is.
            case erl_parse:parse_exprs([T || T <- Plain, element(1, T) !== '?'] ++ [{dot, End}]) of
                {ok, Es} -> {ok, Code, Es, S1};
                {error, {_, M, Why}} -> {error, M:format_error(Why)}
            end;
        {error, {_, M, Why}} -> {error, M:format_error(Why)}
    end.

-spec why(erlang:string(), place(), state()) -> code().
why(Text, At, S) -> case parse(Text, At, S) of {error, Why} -> [" (", Why, ")"]; _ -> "" end.

%% -------------------------------------------------------------------
%% Formats: {{Value:Format}}
%% -------------------------------------------------------------------

-spec format(erlang:string(), code(), state()) -> {code(), state()}.
format([], Code, S) -> {Code, S};
format([$p], Code, S) -> {["'~f'(io_lib:format(\"~tp\", [", Code, "]))"], use(f, S)};
format([$. | Digits], Code, S) -> {["float_to_binary(float(", Code, "), [{decimals, ", lists:droplast(Digits), "}])"], S};
format(Format, Code, S) ->
    {Width, Base} = case Format of [$0 | W] -> {lists:droplast(W), lists:last(W)}; [B] -> {[$0], B} end,
    case {Width, Base} of
        {[$0], $d} -> {["integer_to_binary(", Code, ")"], S};
        {[$0], $b} -> {["integer_to_binary(", Code, ", 2)"], S};
        {[$0], $X} -> {["integer_to_binary(", Code, ", 16)"], S};
        _ -> number(Width, Base, Code, S)
    end.

-spec number(Width :: erlang:string(), char(), code(), state()) -> {code(), state()}.
number(Width, Base, Code, S) ->
    {["'~d'(", Code, ", ", case Base of $d -> "10"; $b -> "2"; $X -> "16"; $x -> "-16" end, ", ", Width, ")"], use(d, S)}.

-spec align(erlang:string(), code(), state()) -> {code(), state()}.
align([], Code, S) -> {Code, S};
align([Side | Width], Code, S) -> {["'~a'(", Code, ", ", case Side of $< -> "trailing"; $> -> "leading" end, ", ", Width, ")"], use(a, S)}.

%% The functions go inside the module: what is made needs nothing of Kylix. ~f is used by others.
-spec helpers([helper_key()]) -> code().
helpers(Used) ->
    Others = [drop, subset, chunk, group, best, any, to_integer],
    Templates = [str(Body) || {method_template, Body} <- Used],
    {Types, Asked} = type_functions(Used, #{}),
    Text = str([[helper(U) || U <- lists:usort(Asked), U !== f, U not in Others], Types]),
    Needs = fun(H) -> H in Asked orelse string:find(Text, str(["'~", atom_to_list(H), "'("])) !== nomatch
        orelse lists:any(fun(Template) -> string:find(Template, str(["'~", atom_to_list(H), "'("])) !== nomatch end, Templates) end,
    case str([[helper(H) || H <- [f | Others], Needs(H)], Text]) of
        [] -> "";
        All -> [quiet(All), All]
    end.

-spec prop_setter_function(prop_owner(), prop_key()) -> {code(), Needs :: [helper_key()]}.
prop_setter_function(Owner, Key) ->
    #{field_type := FT, setter_fun := SF, setter_raw_fun := SRF} = prop_of(self, Owner, Key),
    FieldShape = shape(FT, {self, #{}}),
    KeyLit = io_lib:format("~0tp", [Key]),
    RawCall = ["R = try ", atom(SRF), "(Old, New)\n"
        "        catch error:function_clause ->\n"
        "            error({badtype, #{type => ", described(FieldShape), ", value => New, path => [", KeyLit, "], hook => setter, reason => setter_rejected}})\n"
        "        end"],
    case FieldShape of
        any ->
            {[atom(SF), "(Old, New) ->\n    ", RawCall, ",\n    R.\n"], []};
        _ ->
            {[atom(SF), "(Old, New) ->\n    ", RawCall, ",\n    case ", function_name(type, FieldShape), "(R) of\n"
                "        true -> R;\n"
                "        {P, W} -> error({badtype, W#{path => [", KeyLit, " | P], hook => setter}})\n"
                "    end.\n"], [{type, FieldShape}]}
    end.

-spec base_without_where(shape()) -> shape().
base_without_where({named, _, _, _} = T) ->
    case meaning(T) of
        {_, none} -> T;
        {Base, _} -> base_without_where(Base)
    end;
base_without_where(T) -> T.

-spec is_type_function(helper_key()) -> boolean().
is_type_function({K, _}) -> K in [is, type, as, to];
is_type_function({prop_setter, _, _}) -> true;
is_type_function(_) -> false.

%% They take every type: that a module uses one with lists only is not something for Dialyzer to tell.
-spec quiet(erlang:string()) -> code().
quiet(Text) ->
    {ok, Ts, _} = erl_scan:string(Text),
    Heads = lists:usort([io_lib:format("~tp/~p", [N, A]) || F <- forms(Ts, []), {ok, {function, _, N, A, _}} <- [erl_parse:parse_form(F)]]),
    ["-dialyzer({nowarn_function, [", lists:join(", ", Heads), "]}).\n"].


-spec helper(helper_key()) -> code().
helper({method, F, N, Ours}) -> method_function(F, N, Ours);
helper({hidden, F, N, M, {L, _}}) ->
    io_lib:format("-warning(\"line ~w: .~ts() calls ~ts/~w of this module, and not the one of ~ts\").\n", [L, atom(F), atom(F), N + 1, M]);
helper({explicit, M, F, N}) ->
    Args = lists:sublist(["A", "B", "C"], N),
    ["'.", atom_to_list(M), ":", atom_to_list(F), "'(", lists:join(", ", ["S" | Args]), ") -> ", atom(M), ":", atom(F), "(", lists:join(", ", Args ++ ["S"]), ").\n"];
helper(in) ->
    "'~in'(X, L) when is_list(L) -> lists:member(X, L);\n"
    "'~in'(X, M) when is_map(M) -> is_map_key(X, M);\n"
    "'~in'(<<>>, B) when is_binary(B) -> true;\n"
    "'~in'(X, B) when is_binary(B), is_integer(X), X >= 0, X =< 16#10FFFF -> binary:match(B, <<X/utf8>>) =/= nomatch;\n"
    "'~in'(X, B) when is_binary(B) -> binary:match(B, X) =/= nomatch.\n";
helper(safe) ->
    "'~safe'({ok, _} = V) -> V;\n"
    "'~safe'({error, _} = V) -> V;\n"
    "'~safe'(V) -> {ok, V}.\n";
helper(badtype) ->
    "'~badtype'([{_, true} | T]) -> '~badtype'(T);\n"
    "'~badtype'([{I, {Path, What}} | _]) -> {badtype, What#{argument => I, path => Path}};\n"
    "'~badtype'([]) -> badtype.\n";
helper('of') ->
    "'~of'({ok, V}) -> V;\n"
    "'~of'({Path, W}) -> error({badtype, W#{path => Path}}).\n";
%% The VM of Kylix has it ready. json:decode/3 makes no values here; the numbers are read, for a float may be too big.
helper(utf8) ->
    "'~utf8'(B) -> '~utf8'(B, kylix_helper).\n"
    "'~utf8'(B, M) ->\n"
    "    case erlang:function_exported(M, is_utf8, 1) of\n"
    "        true -> M:is_utf8(B);\n"
    "        false -> unicode:characters_to_binary(B) =:= B\n"
    "    end.\n";
helper(json) ->
    "'~json'(B) -> '~json'(B, kylix_helper).\n"
    "'~json'(B, M) ->\n"
    "    case erlang:function_exported(M, json, 1) of\n"
    "        true -> M:json(B);\n"
    "        false ->\n"
    "            End = fun(_, Old) -> {[], Old} end,\n"
    "            try json:decode(B, [], #{array_start => fun(A) -> A end, array_push => fun(_, A) -> A end, array_finish => End,\n"
    "                    object_start => fun(A) -> A end, object_push => fun(_, _, A) -> A end, object_finish => End}) of {_, _, Rest} -> Rest =:= <<>>\n"
    "            catch error:_ -> false end\n"
    "    end.\n";
%% {ok, V} and {error, Why} are what a function with safecall gives.
helper(converted) ->
    "'~converted'(F, Is, V, Type) ->\n"
    "    Wrong = #{type => Type, value => V},\n"
    "    try case F() of {ok, R0} -> {R0}; {error, Why0} -> Wrong#{reason => Why0}; R0 -> {R0} end of\n"
    "        {R} -> case Is(R) of true -> {ok, R}; W -> W end;\n"
    "        W -> {[], W}\n"
    "    catch error:Why -> {[], Wrong#{reason => Why}} end.\n";
helper(prop_opt_computed) ->
    "'~prop_opt_computed'(_, undefined) -> undefined;\n"
    "'~prop_opt_computed'(_, null) -> undefined;\n"
    "'~prop_opt_computed'(F, V) -> F(V).\n";
helper(prop_opt_stored) ->
    "'~prop_opt_stored'(_, _, undefined) -> undefined;\n"
    "'~prop_opt_stored'(_, _, null) -> undefined;\n"
    "'~prop_opt_stored'(K, F, M) when is_map(M) ->\n"
    "    case maps:find(K, M) of\n"
    "        {ok, Val} -> F(Val);\n"
    "        error -> undefined\n"
    "    end;\n"
    "'~prop_opt_stored'(_, _, _) -> undefined.\n";
helper(prop_apply) ->
    "'~prop_apply'(F, Old, Val, Key) ->\n"
    "    try {ok, F(Old, Val)}\n"
    "    catch\n"
    "        error:{badtype, #{path := P} = W} ->\n"
    "            P1 = case P of [Key | Rest] -> Rest; _ -> P end,\n"
    "            {P1, maps:remove(path, W)};\n"
    "        error:{badtype, W} -> {[], W};\n"
    "        error:Why -> {[], #{reason => Why, value => Val, hook => setter}}\n"
    "    end.\n";
helper(fields) ->
    "'~fields'([{K, Text, How, To, Type} | T] = L, V, M) ->\n"
    "    case V of\n"
    "        #{K := X} -> '~fields'(L, K, To(X), V, M);\n"
    "        #{Text := X} -> '~fields'(L, Text, To(X), V, M);\n"
    "        _ when How =:= may -> '~fields'(T, V, M);\n"
    "        _ ->\n"
    "            case How of\n"
    "                {default, D} -> case To(D) of {ok, D1} -> '~fields'(T, V, M#{K => D1}); _ -> {[K], #{type => Type, missing => true}} end;\n"
    "                must -> {[K], #{type => Type, missing => true}}\n"
    "            end\n"
    "    end;\n"
    "'~fields'([], V, M) -> {ok, M, V}.\n"
    "'~fields'([{K, _, _, _, _} | T], Key, {ok, R}, V, M) -> '~fields'(T, maps:remove(Key, V), M#{K => R});\n"
    "'~fields'([{K, _, _, _, _} | _], _, {Path, W}, _, _) -> {[K | Path], W}.\n";
helper(others) ->
    "'~others'({K, V, I}, Tos, M, Type) ->\n"
    "    case [{R, To} || {ToKey, To} <- Tos, {ok, R} <- [ToKey(K)]] of\n"
    "        [] -> {[K], #{type => Type, unknown => true}};\n"
    "        [{R, _} | _] when is_map_key(R, M) -> {[K], #{type => Type, value => V, ambiguous => true}};\n"
    "        [{R, To} | _] -> case To(V) of {ok, V1} -> '~others'(maps:next(I), Tos, M#{R => V1}, Type); {P, W} -> {[K | P], W} end\n"
    "    end;\n"
    "'~others'(none, _, M, _) -> {ok, M}.\n";
helper(to_integer) ->
    "'~to_integer'(V) when is_binary(V) -> try {ok, binary_to_integer(V)} catch error:_ -> none end;\n"
    "'~to_integer'([_ | _] = V) -> try {ok, list_to_integer(V)} catch error:_ -> none end;\n"
    "'~to_integer'(V) when is_float(V), trunc(V) == V -> {ok, trunc(V)};\n"
    "'~to_integer'(_) -> none.\n";
helper(to_float) ->
    "'~to_float'(V) when is_integer(V) -> try float(V) of F when trunc(F) =:= V -> {ok, F}; _ -> none catch error:_ -> none end;\n"
    "'~to_float'(V) when is_binary(V) -> try {ok, binary_to_float(V)} catch error:_ -> case '~to_integer'(V) of {ok, I} -> '~to_float'(I); _ -> none end end;\n"
    "'~to_float'([_ | _] = V) -> try '~to_float'(list_to_binary(V)) catch error:_ -> none end;\n"
    "'~to_float'(_) -> none.\n";
helper(to_number) ->
    "'~to_number'(V) when is_binary(V) -> case '~to_integer'(V) of none -> try {ok, binary_to_float(V)} catch error:_ -> none end; R -> R end;\n"
    "'~to_number'([_ | _] = V) -> try '~to_number'(list_to_binary(V)) catch error:_ -> none end;\n"
    "'~to_number'(_) -> none.\n";
%% undefined and null are the lack of a value, and not a text.
helper(to_binary) ->
    "'~to_binary'(V) when is_binary(V) -> {ok, V};\n"
    "'~to_binary'(V) when is_integer(V) -> {ok, integer_to_binary(V)};\n"
    "'~to_binary'(V) when is_float(V) -> {ok, float_to_binary(V, [short])};\n"
    "'~to_binary'(V) when is_atom(V), V =/= undefined, V =/= null -> {ok, atom_to_binary(V)};\n"
    "'~to_binary'(V) when is_list(V) -> try unicode:characters_to_binary(V) of B when is_binary(B) -> {ok, B}; _ -> none catch error:_ -> none end;\n"
    "'~to_binary'(_) -> none.\n";
%% No atom is made.
helper(to_atom) ->
    "'~to_atom'(V) when is_binary(V) -> try {ok, binary_to_existing_atom(V)} catch error:_ -> none end;\n"
    "'~to_atom'([_ | _] = V) -> try {ok, list_to_existing_atom(V)} catch error:_ -> none end;\n"
    "'~to_atom'(_) -> none.\n";
helper(within) -> "'~within'(X, A, B) -> X >= A andalso X =< B.\n";
helper(below) -> "'~below'(X, A, B) -> X >= A andalso X < B.\n";
helper(range) ->
    "'~range'(A, B) when A =< B -> lists:seq(A, B);\n"
    "'~range'(_, _) -> [].\n";
helper(any) ->
    "'~any'(F, <<C, T/binary>>) -> F(C) orelse '~any'(F, T);\n"
    "'~any'(_, <<>>) -> false.\n";
helper(chunk) ->
    "'~chunk'(N, _, _, _) when not is_integer(N); N < 1 -> error(badarg);\n"
    "'~chunk'(_, _, [], []) -> [];\n"
    "'~chunk'(_, _, [], Part) -> [lists:reverse(Part)];\n"
    "'~chunk'(N, 0, L, Part) -> [lists:reverse(Part) | '~chunk'(N, N, L, [])];\n"
    "'~chunk'(N, I, [H | T], Part) -> '~chunk'(N, I - 1, T, [H | Part]).\n";
helper(get) ->
    "'~get'(_, undefined) -> undefined;\n"
    "'~get'(_, null) -> undefined;\n"
    "'~get'(K, M) -> maps:get(K, M, undefined).\n";
helper(at) ->
    "'~at'(K, M) when is_map(M) -> map_get(K, M);\n"
    "'~at'(I, L) when is_list(L), is_integer(I), I >= 1 -> lists:nth(I, L);\n"
    "'~at'(I, T) when is_tuple(T), is_integer(I), I >= 1, I =< tuple_size(T) -> element(I, T);\n"
    "'~at'(I, B) when is_binary(B), is_integer(I), I >= 0, I < byte_size(B) -> binary:at(B, I);\n"
    "'~at'(I, C) -> erlang:error({badindex, C, I}).\n";
helper(at_opt) ->
    "'~at_opt'(_, undefined) -> undefined;\n"
    "'~at_opt'(_, null) -> undefined;\n"
    "'~at_opt'(K, M) when is_map(M) -> maps:get(K, M, undefined);\n"
    "'~at_opt'(I, L) when is_list(L), is_integer(I), I >= 1 -> '~nth_opt'(I, L);\n"
    "'~at_opt'(I, L) when is_list(L), is_integer(I) -> undefined;\n"
    "'~at_opt'(I, T) when is_tuple(T), is_integer(I), I >= 1, I =< tuple_size(T) -> element(I, T);\n"
    "'~at_opt'(I, T) when is_tuple(T), is_integer(I) -> undefined;\n"
    "'~at_opt'(I, B) when is_binary(B), is_integer(I), I >= 0, I < byte_size(B) -> binary:at(B, I);\n"
    "'~at_opt'(I, B) when is_binary(B), is_integer(I) -> undefined;\n"
    "'~at_opt'(I, C) -> erlang:error({badindex, C, I}).\n"
    "'~nth_opt'(1, [H | _]) -> H;\n"
    "'~nth_opt'(N, [_ | T]) -> '~nth_opt'(N - 1, T);\n"
    "'~nth_opt'(_, []) -> undefined.\n";
helper('or') ->
    "'~or'(undefined, D) -> D;\n"
    "'~or'(null, D) -> D;\n"
    "'~or'(V, _) -> V.\n";
helper('else') ->
    "'~else'(undefined, F) -> F();\n"
    "'~else'(null, F) -> F();\n"
    "'~else'(V, _) -> V.\n";
helper(order) ->
    "'~order'(asc, L) -> [V || {_, V} <- lists:keysort(1, L)];\n"
    "'~order'(desc, L) -> '~order'(asc, lists:reverse(L), []);\n"
    "'~order'(Dirs, L) -> [V || {_, V} <- lists:sort(fun({A, _}, {B, _}) -> '~before'(Dirs, A, B) end, L)].\n"
    "'~order'(asc, L, Acc) -> lists:foldl(fun({_, V}, Vs) -> [V | Vs] end, Acc, lists:keysort(1, L)).\n"
    "'~before'([D | T], [A | As], [B | Bs]) -> if A == B -> '~before'(T, As, Bs); D =:= asc -> A < B; true -> A > B end;\n"
    "'~before'([], [], []) -> true.\n";
helper(take) ->
    "'~take'(0, infinity, L) -> L;\n"
    "'~take'(0, N, L) -> lists:sublist(L, N);\n"
    "'~take'(O, N, L) -> '~take'(0, N, '~drop'(O, L)).\n";
helper(drop) ->
    "'~drop'(0, L) -> L;\n"
    "'~drop'(N, []) when is_integer(N), N > 0 -> [];\n"
    "'~drop'(N, [_ | T]) when is_integer(N), N > 0 -> '~drop'(N - 1, T).\n";
helper(subset) ->
    "'~subset'({K, _, I}, A) -> is_map_key(K, A) andalso '~subset'(maps:next(I), A);\n"
    "'~subset'(none, _) -> true.\n";
helper(bin_frag) ->
    "'~bin_frag'(B) when is_binary(B) -> B;\n"
    "'~bin_frag'(C) when is_integer(C), C >= 0, C =< 255 -> <<C>>;\n"
    "'~bin_frag'(L) when is_list(L) -> iolist_to_binary(L);\n"
    "'~bin_frag'(Other) -> erlang:error({badbin, Other}).\n";
helper(query_src) ->
    "'~query_src'(L) when is_list(L) -> L;\n"
    "'~query_src'(#{'__type__' := kylix_query_source} = S) -> case kylix_query_provider:collect(S) of {ok, R} -> R; {error, Why} -> erlang:error({query_error, Why}) end;\n"
    "'~query_src'(X) -> X.\n";
helper(stream_src) ->
    "'~stream_src'(#{'__type__' := kylix_query_source} = S) -> case kylix_query_provider:to_pipeline(S) of {ok, P} -> P; {error, Why} -> erlang:error({query_error, Why}) end;\n"
    "'~stream_src'([{Tag, _} | _] = P) when Tag =:= file; Tag =:= follow; Tag =:= list; Tag =:= every; Tag =:= tcp; Tag =:= merge; Tag =:= shared -> P;\n"
    "'~stream_src'([{Tag, _, _} | _] = P) when Tag =:= unfold; Tag =:= program; Tag =:= inbox -> P;\n"
    "'~stream_src'([{Tag, _, _, _} | _] = P) when Tag =:= tcp; Tag =:= retry -> P;\n"
    "'~stream_src'([H | _] = P) when is_tuple(H), tuple_size(H) =:= 2, is_atom(element(1, H)) -> P;\n"
    "'~stream_src'(L) when is_list(L) -> [{list, L}];\n"
    "'~stream_src'(T) when is_tuple(T) -> [T].\n";
helper(stream_list) ->
    "'~stream_list'(L) when is_list(L) -> case '~stream_src'(L) of [{list, L}] -> L; Pipe -> {ok, Res} = kylix_stream:to_list(Pipe), Res end;\n"
    "'~stream_list'(Pipe) -> {ok, Res} = kylix_stream:to_list('~stream_src'(Pipe)), Res.\n";
helper(gen) ->
    "'~gen'(F) -> K = {'~gen', make_ref()}, put(K, []), try F(fun(V) -> put(K, [V | get(K)]) end), lists:reverse(get(K)) after erase(K) end.\n";
helper(limit) ->
    %% F gives each value to a fun, that ends all when there are enough. What is not a number is for '~take' to tell.
    "'~limit'(O, N, F) when is_integer(O), O >= 0, is_integer(N), N > 0 ->\n"
    "    K = {'~limit', make_ref()},\n"
    "    put(K, {O + N, []}),\n"
    "    try\n"
    "        F(fun(V) -> case get(K) of {1, L} -> put(K, {0, [V | L]}), throw(K); {I, L} -> put(K, {I - 1, [V | L]}) end end),\n"
    "        '~drop'(O, lists:reverse(element(2, get(K))))\n"
    "    catch throw:K -> '~drop'(O, lists:reverse(element(2, get(K))))\n"
    "    after erase(K)\n"
    "    end;\n"
    "'~limit'(O, N, F) -> '~take'(O, N, F(fun(V) -> V end)).\n";
helper(group) ->
    "'~group'(L) -> '~group'(lists:reverse(L), #{}).\n"
    "'~group'([{K, V} | T], M) -> case M of #{K := Vs} -> '~group'(T, M#{K := [V | Vs]}); _ -> '~group'(T, M#{K => [V]}) end;\n"
    "'~group'([], M) -> M.\n";
helper(group_list) ->
    "'~group_list'(L) ->\n"
    "    {Order, Map} = lists:foldl(fun({K, V}, {Ord, M}) ->\n"
    "        case M of #{K := Vs} -> {Ord, M#{K := [V | Vs]}}; _ -> {[K | Ord], M#{K => [V]}} end\n"
    "    end, {[], #{}}, L),\n"
    "    [{K, lists:reverse(map_get(K, Map))} || K <- lists:reverse(Order)].\n";
helper(distinct) ->
    "'~distinct'(L) -> '~distinct'(L, #{}, []).\n"
    "'~distinct'([H | T], Seen, Acc) -> case Seen of #{H := _} -> '~distinct'(T, Seen, Acc); _ -> '~distinct'(T, Seen#{H => []}, [H | Acc]) end;\n"
    "'~distinct'([], _, Acc) -> lists:reverse(Acc).\n";
helper(union) ->
    "'~union'(A, B) when is_map(A), is_map(B) -> maps:merge(A, B);\n"
    "'~union'(A, B) when is_list(A), is_list(B) -> '~union_l'(A ++ B, #{}, []).\n"
    "'~union_l'([H | T], Seen, Acc) -> case Seen of #{H := _} -> '~union_l'(T, Seen, Acc); _ -> '~union_l'(T, Seen#{H => []}, [H | Acc]) end;\n"
    "'~union_l'([], _, Acc) -> lists:reverse(Acc).\n";
helper(union_all) ->
    "'~union_all'(A, B) when is_list(A), is_list(B) -> A ++ B.\n";
helper(intersect) ->
    "'~intersect'(A, B) when is_map(A), is_map(B) -> #{K => [] || K := _ <- A, is_map_key(K, B)};\n"
    "'~intersect'(A, B) when is_list(A), is_list(B) -> SetB = #{X => [] || X <- B}, '~inter_l'(A, SetB, #{}, []).\n"
    "'~inter_l'([H | T], SetB, Seen, Acc) -> case {is_map_key(H, SetB), is_map_key(H, Seen)} of {true, false} -> '~inter_l'(T, SetB, Seen#{H => []}, [H | Acc]); _ -> '~inter_l'(T, SetB, Seen, Acc) end;\n"
    "'~inter_l'([], _, _, Acc) -> lists:reverse(Acc).\n";
helper(intersect_all) ->
    "'~intersect_all'(A, B) when is_list(A), is_list(B) ->\n"
    "    Cnt = lists:foldl(fun(X, M) -> M#{X => maps:get(X, M, 0) + 1} end, #{}, B),\n"
    "    '~inter_all_l'(A, Cnt, []).\n"
    "'~inter_all_l'([H | T], Cnt, Acc) -> case maps:get(H, Cnt, 0) of N when N > 0 -> '~inter_all_l'(T, Cnt#{H := N - 1}, [H | Acc]); _ -> '~inter_all_l'(T, Cnt, Acc) end;\n"
    "'~inter_all_l'([], _, Acc) -> lists:reverse(Acc).\n";
helper(except) ->
    "'~except'(A, B) when is_map(A), is_map(B) -> maps:without(maps:keys(B), A);\n"
    "'~except'(A, B) when is_list(A), is_list(B) -> SetB = #{X => [] || X <- B}, '~exc_l'(A, SetB, #{}, []).\n"
    "'~exc_l'([H | T], SetB, Seen, Acc) -> case {is_map_key(H, SetB), is_map_key(H, Seen)} of {false, false} -> '~exc_l'(T, SetB, Seen#{H => []}, [H | Acc]); _ -> '~exc_l'(T, SetB, Seen, Acc) end;\n"
    "'~exc_l'([], _, _, Acc) -> lists:reverse(Acc).\n";
helper(except_all) ->
    "'~except_all'(A, B) when is_list(A), is_list(B) ->\n"
    "    Cnt = lists:foldl(fun(X, M) -> M#{X => maps:get(X, M, 0) + 1} end, #{}, B),\n"
    "    '~exc_all_l'(A, Cnt, []).\n"
    "'~exc_all_l'([H | T], Cnt, Acc) -> case maps:get(H, Cnt, 0) of N when N > 0 -> '~exc_all_l'(T, Cnt#{H := N - 1}, Acc); _ -> '~exc_all_l'(T, Cnt, [H | Acc]) end;\n"
    "'~exc_all_l'([], _, Acc) -> lists:reverse(Acc).\n";
helper(exists) ->
    "'~exists'(F) -> Tag = make_ref(), try F(fun() -> throw(Tag) end), false catch throw:Tag -> true end.\n";
helper(rjoin) ->
    "'~rjoin'(Ls, Rs, EmptyL, F) ->\n"
    "    lists:append([case [L || L <- Ls, F(L, R)] of [] -> [{EmptyL, R}]; Ms -> [{L, R} || L <- Ms] end || R <- Rs]).\n";
helper(fjoin) ->
    "'~fjoin'(Ls, Rs, EmptyL, F) ->\n"
    "    IdxRs = lists:enumerate(Rs),\n"
    "    {LeftOut, Matched} = lists:foldl(fun(L, {Acc, M}) ->\n"
    "        case [{I, R} || {I, R} <- IdxRs, F(L, R)] of\n"
    "            [] -> {[{L, undefined} | Acc], M};\n"
    "            Ms -> {lists:reverse([{L, R} || {_, R} <- Ms], Acc), lists:foldl(fun({I, _}, M1) -> M1#{I => true} end, M, Ms)}\n"
    "        end\n"
    "    end, {[], #{}}, Ls),\n"
    "    RightUnmatched = [{EmptyL, R} || {I, R} <- IdxRs, not is_map_key(I, Matched)],\n"
    "    lists:reverse(LeftOut) ++ RightUnmatched.\n";
helper(best) ->
    "'~best'([V | T], F, Op) -> '~best'(T, F, Op, F(V), V);\n"
    "'~best'([], _, _) -> undefined.\n"
    "'~best'([V | T], F, Op, K0, V0) ->\n"
    "    K = F(V),\n"
    "    case Op of\n"
    "        min when K < K0 -> '~best'(T, F, Op, K, V);\n"
    "        max when K > K0 -> '~best'(T, F, Op, K, V);\n"
    "        _ -> '~best'(T, F, Op, K0, V0)\n"
    "    end;\n"
    "'~best'([], _, _, _, V) -> V.\n";
helper(f) ->
    "'~f'(V) when is_binary(V) -> V;\n"
    "'~f'(V) when is_integer(V) -> integer_to_binary(V);\n"
    "'~f'(V) when is_float(V) -> float_to_binary(V, [short]);\n"
    "'~f'(V) when is_atom(V) -> atom_to_binary(V);\n"
    "'~f'(V) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> B; _ -> error(badarg, [V]) end.\n";
helper(h) ->
    "'~h'(V) when is_binary(V) ->\n"
    "    case binary:matches(V, [<<\"&\">>, <<\"<\">>, <<\">\">>, <<\"\\\"\">>, <<\"'\">>]) of\n"
    "        [] -> V;\n"
    "        Found -> iolist_to_binary('~h'(V, 0, Found))\n"
    "    end;\n"
    "'~h'({safe, V}) when is_binary(V) -> V;\n"
    "'~h'({safe, V}) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> B; _ -> error(badarg, [{safe, V}]) end;\n"
    "'~h'([{safe, _} | _] = L) -> << <<('~h'(V))/binary>> || V <- L >>;\n"
    "'~h'(V) when is_integer(V) -> integer_to_binary(V);\n"
    "'~h'(V) when is_float(V) -> float_to_binary(V, [short]);\n"
    "'~h'(V) when is_atom(V) -> '~h'(atom_to_binary(V));\n"
    "'~h'(V) when is_list(V) -> case unicode:characters_to_binary(V) of B when is_binary(B) -> '~h'(B); _ -> error(badarg, [V]) end.\n"
    "'~h'(V, At, [{P, _} | T]) ->\n"
    "    [binary_part(V, At, P - At), case binary:at(V, P) of $& -> <<\"&amp;\">>; $< -> <<\"&lt;\">>; $> -> <<\"&gt;\">>; $\" -> <<\"&quot;\">>; $' -> <<\"&#39;\">> end | '~h'(V, P + 1, T)];\n"
    "'~h'(V, At, []) -> [binary_part(V, At, byte_size(V) - At)].\n";
helper(d) ->
    "'~d'(V, Base, Width) when V < 0 -> <<\"-\", ('~d'(-V, Base, Width - 1))/binary>>;\n"
    "'~d'(V, -16, Width) -> string:lowercase('~d'(V, 16, Width));\n"
    "'~d'(V, Base, Width) ->\n"
    "    B = integer_to_binary(V, Base),\n"
    "    case Width - byte_size(B) of N when N > 0 -> <<(binary:copy(<<\"0\">>, N))/binary, B/binary>>; _ -> B end.\n";
helper(a) ->
    "'~a'(V, Side, Width) -> unicode:characters_to_binary(string:pad('~f'(V), Width, Side)).\n".

%% -------------------------------------------------------------------
%% Semantic facts extraction (#189)
%% Reuses scan/1, grammar/1, forms/2, tree/1, attribute/1 and route
%% parsing without executing any project code.
%% -------------------------------------------------------------------

-spec facts(file:filename()) -> {ok, module_facts()} | {error, error_fact()}.
facts(File) -> facts(File, #{}).

-spec facts(file:filename(), #{checks => checks()}) -> {ok, module_facts()} | {error, error_fact()}.
facts(File, Options) ->
    case file:read_file(File) of
        {ok, B} ->
            case unicode:characters_to_list(B) of
                Text when is_list(Text) -> facts_string(Text, File, Options);
                _ -> {error, error_fact(1, 1, "KYLIX-PARSE-ERROR", ~s"the file is not UTF-8")}
            end;
        {error, E} -> {error, error_fact(1, 1, "KYLIX-FILE", file:format_error(E))}
    end.

-spec facts_string(unicode:chardata(), unicode:chardata()) -> {ok, module_facts()} | {error, error_fact()}.
facts_string(Text, File) -> facts_string(Text, File, #{}).

-spec facts_string(unicode:chardata(), unicode:chardata(), #{checks => checks()}) -> {ok, module_facts()} | {error, error_fact()}.
facts_string(Text, File, _Options) ->
    FileStr = str(File),
    Lang = lists:suffix(~s".ks", FileStr) ? ks : erl,
    forget(),
    try
        case scan(sql_preprocess(grammar(Text))) of
            {ok, Tokens} ->
                RawForms = forms(Tokens, []),
                Trees = [tree(F) || F <- RawForms],
                {ModName, Exports, ExportTypes, Includes, Attrs, Routes, Types, SpecTexts, Errors0} = collect_header_facts(Trees),
                {SqlFacts, SqlErrors} = collect_sql_facts(Trees),
                Policies = lists:append([policy_facts(F) || F <- Trees]),
                Protected = Policies !== [] orelse [1 || {auth, _, _, _} <- [attribute(F) || F <- Trees]] !== [] orelse [1 || #{policy := _} <- Routes] !== [],
                Behaviours = [B || {K, _, {group, _, Inner, _}, _} <- [attribute(F) || F <- Trees], K === behaviour orelse K === behavior, [{atom, _, B}] <- [skip(Inner)]],
                Functions = collect_function_facts(Trees, Exports, SpecTexts),
                {Contexts, ContextErrors} = context_facts(Trees),
                {Stores, StoreErrors} = store_facts(Trees),
                {Sessions, SessionErrors} = session_facts(Trees),
                Errors = Errors0 ++ SqlErrors ++ ContextErrors ++ StoreErrors ++ SessionErrors ++ [error_fact(F.line, F.column, "KYLIX-SPEC-MISSING", str(io_lib:format("function ~ts/~w missing -spec", [atom(F.name), F.arity])))
                    || Lang === ks, F <- Functions, F.spec_status === missing],
                Completeness = case Errors of [] -> complete; _ -> partial end,
                {ok, #{module => ModName, file => FileStr, language => Lang,
                    exports => Exports, export_types => ExportTypes,
                    includes => Includes, attributes => Attrs,
                    routes => Routes, types => Types, functions => Functions,
                    sqls => SqlFacts, policies => Policies, protected => Protected, behaviours => Behaviours, contexts => Contexts, stores => Stores, sessions => Sessions,
                    errors => Errors, completeness => Completeness}};
            {error, {{L, C}, M, Why}} ->
                {ok, #{module => none, file => FileStr, language => Lang,
                    exports => [], export_types => [],
                    includes => [], attributes => [],
                    routes => [], types => [], functions => [],
                    errors => [error_fact(L, C, "KYLIX-PARSE-ERROR", str(M:format_error(Why)))],
                    completeness => partial}}
        end
    catch
        throw:{?MODULE, {EL, EC}, Code, EWhy} ->
            {ok, #{module => none, file => FileStr, language => Lang,
                exports => [], export_types => [],
                includes => [], attributes => [],
                routes => [], types => [], functions => [],
                errors => [error_fact(EL, EC, Code, str(EWhy))],
                completeness => partial}}
    after
        forget()
    end.

-spec fact_pos(place()) -> pos_map().
fact_pos({L, C}) when is_integer(L), L > 0, is_integer(C), C > 0 -> #{line => L, column => C};
fact_pos(L) when is_integer(L), L > 0 -> #{line => L, column => 1};
fact_pos(_) -> #{line => 1, column => 1}.

-spec collect_header_facts([[element()]]) ->
    {atom() | none, all | [{atom(), arity()}], [{atom(), arity()}], [erlang:string()],
     [{atom(), pos_map()}], [route_fact()], [type_fact()],
     #{{atom(), arity()} => {[erlang:string()], erlang:string()}}, [error_fact()]}.
collect_header_facts(Trees) ->
    {Mod, Exports, ExpAll, ExpTypes, Includes, Attrs, Routes, Types0, Specs, Errors} =
        lists:foldl(fun(Form, {M0, Ex0, All0, ET0, Inc0, At0, R0, T0, Sp0, Er0}) ->
            case attribute(Form) of
                none ->
                    case skip(Form) of
                        [{'-', _}, {atom, _, spec} | SpecRest] ->
                            Sp1 = fact_spec_entry(SpecRest, Sp0),
                            {M0, Ex0, All0, ET0, Inc0, At0, R0, T0, Sp1, Er0};
                        [{'-', _}, {atom, _, TK} = TTok | TypeRest] when TK === type; TK === opaque; TK === nominal; TK === enum ->
                            P = fact_pos(place(TTok)),
                            T1 = case fact_type_entry(TK, TypeRest, P) of
                                none -> T0;
                                Entry -> [Entry | T0]
                            end,
                            {M0, Ex0, All0, ET0, Inc0, [{TK, P} | At0], R0, T1, Sp0, Er0};
                        _ ->
                            {M0, Ex0, All0, ET0, Inc0, At0, R0, T0, Sp0, Er0}
                    end;
                {compile, _, G, _} ->
                    All1 = All0 orelse is_export_all(G),
                    {M0, Ex0, All1, ET0, Inc0, [{compile, fact_pos(place(G))} | At0], R0, T0, Sp0, Er0};
                {module, _, {group, {'(', _}, Inner, _} = G, _} ->
                    M1 = case skip(Inner) of [{atom, _, Name} | _] -> Name; _ -> M0 end,
                    {M1, Ex0, All0, ET0, Inc0, [{module, fact_pos(place(G))} | At0], R0, T0, Sp0, Er0};
                {export, _, {group, {'(', _}, Inner, _} = G, _} ->
                    FAs = fact_fa_list(Inner),
                    {M0, FAs ++ Ex0, All0, ET0, Inc0, [{export, fact_pos(place(G))} | At0], R0, T0, Sp0, Er0};
                {export_type, _, {group, {'(', _}, Inner, _} = G, _} ->
                    FAs = fact_fa_list(Inner),
                    {M0, Ex0, All0, FAs ++ ET0, Inc0, [{export_type, fact_pos(place(G))} | At0], R0, T0, Sp0, Er0};
                {IncKind, _, {group, {'(', _}, Inner, _} = G, _} when IncKind === include; IncKind === include_lib ->
                    Inc1 = case skip(Inner) of [{string, _, Path} | _] -> [Path | Inc0]; _ -> Inc0 end,
                    {M0, Ex0, All0, ET0, Inc1, [{IncKind, fact_pos(place(G))} | At0], R0, T0, Sp0, Er0};
                {route, _, {group, {'(', _}, Inner, _} = G, _} ->
                    At = place(G),
                    try
                        Parsed = parse_route_attr(skip(Inner), At),
                        RFacts = [case Pol of
                            none -> #{path => P, methods => Ms, handler => H,
                                line => (fact_pos(EAt)).line, column => (fact_pos(EAt)).column};
                            _ -> #{path => P, methods => Ms, handler => H, policy => Pol,
                                line => (fact_pos(EAt)).line, column => (fact_pos(EAt)).column}
                        end || {EAt, P, Ms, H, Pol} <- Parsed],
                        {M0, Ex0, All0, ET0, Inc0, [{route, fact_pos(At)} | At0], RFacts ++ R0, T0, Sp0, Er0}
                    catch throw:{?MODULE, {EL, EC}, Code, EWhy} ->
                        {M0, Ex0, All0, ET0, Inc0, [{route, fact_pos(At)} | At0], R0, T0, Sp0,
                            [error_fact(EL, EC, Code, str(EWhy)) | Er0]}
                    end;
                {TK, _, Rest, _} when TK === type; TK === opaque; TK === nominal; TK === enum ->
                    P = fact_pos(place(hd(skip(Form)))),
                    T1 = case fact_type_entry(TK, Rest, P) of
                        none -> T0;
                        Entry -> [Entry | T0]
                    end,
                    {M0, Ex0, All0, ET0, Inc0, [{TK, P} | At0], R0, T1, Sp0, Er0};
                {spec, _, Rest, _} ->
                    Sp1 = fact_spec_entry(Rest, Sp0),
                    {M0, Ex0, All0, ET0, Inc0, At0, R0, T0, Sp1, Er0};
                {AttrName, _, G, _} ->
                    P = fact_pos(place(G)),
                    {M0, Ex0, All0, ET0, Inc0, [{AttrName, P} | At0], R0, T0, Sp0, Er0}
            end
        end, {none, [], false, [], [], [], [], [], #{}, []}, Trees),
    ExpFinal = ExpAll ? all : lists:usort(Exports),
    ExpSet = sets:from_list(ExpTypes),
    Types = [T#{exported => sets:is_element({T.name, T.arity}, ExpSet)} || T <- lists:reverse(Types0)],
    {Mod, ExpFinal, lists:usort(ExpTypes), lists:reverse(Includes), lists:reverse(Attrs),
     lists:reverse(Routes), Types, Specs, lists:reverse(Errors)}.

%% The -policy of a form. One that is wrong is an error of the compiler, and is not here.
-spec context_facts([[element()]]) -> {[context_fact()], [error_fact()]}.
context_facts(Forms) ->
    try
        Hooks = [N || F <- Forms, [{atom, _, N}, {'.', _}, {atom, _, loaded}, {group, _, _, _} | _] <- [skip(F)]],
        {[maps:merge(#{name => N, type => C.type, resource => C.file, hook => N in Hooks}, fact_pos(C.at))
            || N := C <- maps:iterator(own_contexts(Forms), ordered)], []}
    catch throw:{?MODULE, {L, C}, Code, Why} -> {[], [error_fact(L, C, Code, str(Why))]}
    end.

-spec store_facts([[element()]]) -> {[store_fact()], [error_fact()]}.
store_facts(Forms) ->
    Type = fun({M, N}) -> unicode_text(M in [self, basic] ? [atom(N), "()"] : [atom(M), ":", atom(N), "()"]) end,
    try {[maps:merge(#{name => N, key => Type(C.key), value => Type(C.value)}, fact_pos(C.at)) || N := C <- maps:iterator(own_stores(Forms), ordered)], []}
    catch throw:{?MODULE, {L, C}, Code, Why} -> {[], [error_fact(L, C, Code, str(Why))]}
    end.

-spec session_facts([[element()]]) -> {[session_fact()], [error_fact()]}.
session_facts(Forms) ->
    try own_session(Forms) of
        #{app := none} -> {[], []};
        #{type := Type, at := At} -> {[maps:merge(#{type => Type}, fact_pos(At))], []}
    catch throw:{?MODULE, {L, C}, Code, Why} -> {[], [error_fact(L, C, Code, str(Why))]}
    end.

-spec unicode_text(code()) -> binary().
unicode_text(Text) -> unicode:characters_to_binary(Text).

-spec policy_facts([element()]) -> [policy_fact()].
policy_facts(Form) ->
    maybe
        {policy, Head, {group, _, Inner, _}, _} ?= attribute(Form),
        [{group, {'{', _}, Inside, _}] ?= skip(Inner),
        [Name, Map] ?= commas(Inside, []),
        {[{atom, _, Policy}], [{'#', _}, {group, {'{', _}, Entries, _}]} ?= {skip(Name), skip(Map)},
        At = place(hd(skip(Head))),
        #{} = Given ?= try maps:from_list(parse_attr_map(Entries, At, "-policy")) catch throw:_ -> none end,
        [maps:merge(#{name => Policy, authenticated => is_true(maps:get(authenticated, Given, [])),
            principals => atoms_of(maps:get(principals, Given, [])),
            roles => texts_of(maps:get(roles, Given, [])), permissions => texts_of(maps:get(permissions, Given, [])),
            authorizer => case maps:get(authorizer, Given, []) of [{atom, _, A}] -> A; _ -> none end,
            authorize => case maps:get(authorize, Given, []) of
                [{atom, _, F}] -> F;
                [{group, _, Pair, _}] -> case [skip(P) || P <- commas(Pair, [])] of [[{atom, _, M}], [{atom, _, F}]] -> {M, F}; _ -> none end;
                _ -> none
            end}, fact_pos(At))]
    else
        _ -> []
    end.

%% Without the key, a policy asks for who is authenticated.
-spec is_true([element()]) -> boolean().
is_true([{atom, _, false}]) -> false;
is_true(_) -> true.

-spec atoms_of([element()]) -> [atom()].
atoms_of([{group, _, Inside, _}]) -> [A || [{atom, _, A}] <- [skip(I) || I <- commas(Inside, [])]];
atoms_of(_) -> [].

-spec texts_of([element()]) -> [binary()].
texts_of([{group, _, Inside, _}]) -> [unicode:characters_to_binary(T) || [{string, _, T}] <- [skip(I) || I <- commas(Inside, [])]];
texts_of(_) -> [].

-spec is_export_all(element()) -> boolean().
is_export_all({group, {'(', _}, Inner, _}) ->
    case skip(Inner) of
        [{atom, _, export_all} | _] -> true;
        [{group, {'[', _}, Items, _}] ->
            lists:any(fun(E) -> case skip(E) of [{atom, _, export_all} | _] -> true; _ -> false end end, commas(Items, []));
        _ -> false
    end;
is_export_all(_) -> false.

-spec fact_fa_list([element()]) -> [{atom(), arity()}].
fact_fa_list(Inner) ->
    case skip(Inner) of
        [{group, {'[', _}, Items, _}] ->
            lists:filtermap(fun(Item) ->
                case skip(Item) of
                    [{atom, _, N}, {'/', _}, {integer, _, A}] when A >= 0 -> {true, {N, A}};
                    _ -> false
                end
            end, commas(Items, []));
        _ -> []
    end.

-spec fact_type_entry(type | opaque | nominal | enum, [element()] | element(), pos_map()) -> none | type_fact().
fact_type_entry(TK, {group, {'(', _}, Inner, _}, P) ->
    fact_type_entry(TK, Inner, P);
fact_type_entry(TK, Es, P) when is_list(Es) ->
    case skip(Es) of
        [{atom, _, Name}, {group, {'(', _}, Args, _} | _] ->
            #{name => Name, arity => count(Args), kind => TK,
              line => P.line, column => P.column, exported => false,
              text => str(string:trim(str(raw_tokens_text(Es))))};
        [{atom, _, Name} | _] ->
            #{name => Name, arity => 0, kind => TK,
              line => P.line, column => P.column, exported => false,
              text => str(string:trim(str(raw_tokens_text(Es))))};
        _ -> none
    end;
fact_type_entry(_, _, _) -> none.

-spec fact_spec_entry([element()] | element(), #{{atom(), arity()} => {[erlang:string()], erlang:string()}}) ->
    #{{atom(), arity()} => {[erlang:string()], erlang:string()}}.
fact_spec_entry({group, {'(', _}, Inner, _}, Specs) -> fact_spec_entry(Inner, Specs);
fact_spec_entry(Es, Specs) when is_list(Es) ->
    case skip(Es) of
        [{atom, _, Name} | Rest1] ->
            case skip(Rest1) of
                [{group, {'(', _}, Args, _} | Rest2] ->
                    case skip(Rest2) of
                        [{'->', _} | RetEs] ->
                            Params = case skip(Args) of
                                [] -> [];
                                _ -> [str(string:trim(str(raw_tokens_text(A)))) || A <- commas(Args, [])]
                            end,
                            Ret = str(string:trim(str(raw_tokens_text(RetEs)))),
                            Specs#{{Name, count(Args)} => {Params, Ret}};
                        _ -> Specs
                    end;
                _ -> Specs
            end;
        _ -> Specs
    end;
fact_spec_entry(_, Specs) -> Specs.

-spec raw_tokens_text([element()]) -> code().
raw_tokens_text(Es) ->
    [case E of
        {group, {O, _}, In, {Cl, _}} -> [atom_to_list(O), raw_tokens_text(In), atom_to_list(Cl)];
        {atom, _, A} -> io_lib:format("~tp", [A]);
        {var, _, V} -> atom_to_list(V);
        {integer, _, I} -> integer_to_list(I);
        {float, _, F} -> float_to_list(F);
        {string, _, S} -> io_lib:format("~tp", [S]);
        {white_space, _, W} -> W;
        {comment, _, _} -> "";
        {dot, _} -> "";
        {Op, _} -> atom_to_list(Op);
        _ -> ""
    end || E <- Es].

-spec collect_function_facts([[element()]], all | [{atom(), arity()}],
    #{{atom(), arity()} => {[erlang:string()], erlang:string()}}) -> [func_fact()].
collect_function_facts(Trees, Exports, SpecTexts) ->
    Raw = lists:foldl(fun(Form, Acc) ->
        case attribute(Form) of
            none ->
                case skip(Form) of
                    [{'-', _} | _] -> Acc;
                    _ ->
                        case head_of(Form) of
                            {Name, Arity, At} ->
                                BodyCalls = collect_calls_in_form(Form),
                                case maps:find({Name, Arity}, Acc) of
                                    {ok, Prev} ->
                                        Acc#{{Name, Arity} => Prev#{calls => lists:usort(Prev.calls ++ BodyCalls)}};
                                    error ->
                                        P = fact_pos(At),
                                        Vis = case Exports of
                                            all -> public;
                                            L -> {Name, Arity} in L ? public : private
                                        end,
                                        Origin = is_prop_helper_name(Name) ? generated : authored,
                                        {SpecStatus, Params, Ret} = case maps:find({Name, Arity}, SpecTexts) of
                                            {ok, {Ps, R}} -> {declared, Ps, R};
                                            error -> {missing, [], ~s""}
                                        end,
                                        Acc#{{Name, Arity} => #{name => Name, arity => Arity,
                                            visibility => Vis, origin => Origin,
                                            line => P.line, column => P.column,
                                            spec_status => SpecStatus, spec_params => Params, spec_returns => Ret,
                                            calls => lists:usort(BodyCalls)}}
                                end;
                            none -> Acc
                        end
                end;
            _ -> Acc
        end
    end, #{}, Trees),
    [V || {_, V} <- lists:sort(maps:to_list(Raw))].

-spec collect_calls_in_form([element()]) -> [call_fact()].
collect_calls_in_form(Form) ->
    Body = case split_arrow(Form) of
        none -> [];
        B -> B
    end,
    scan_calls(Body, []).

-spec split_arrow([element()]) -> none | [element()].
split_arrow([]) -> none;
split_arrow([{'->', _} | Rest]) -> Rest;
split_arrow([_ | Rest]) -> split_arrow(Rest).

-spec scan_calls([element()], [call_fact()]) -> [call_fact()].
scan_calls([], Acc) -> lists:reverse(Acc);
scan_calls([{'fun', _} | Rest0], Acc) ->
    case skip(Rest0) of
        [{atom, _, M}, {':', _}, {atom, _, F} = FTok, {'/', _}, {integer, _, A} | Rest] ->
            P = fact_pos(place(FTok)),
            Call = #{kind => remote_fun_ref, module => M, name => F, arity => A,
                line => P.line, column => P.column, certainty => resolved, reason => none},
            scan_calls(Rest, [Call | Acc]);
        [{atom, _, F} = FTok, {'/', _}, {integer, _, A} | Rest] ->
            P = fact_pos(place(FTok)),
            Call = #{kind => fun_ref, module => self, name => F, arity => A,
                line => P.line, column => P.column, certainty => resolved, reason => none},
            scan_calls(Rest, [Call | Acc]);
        _ ->
            scan_calls(Rest0, Acc)
    end;
scan_calls([{atom, _, apply} = FTok, {group, {'(', _}, Args, _} = G | Rest], Acc) ->
    P = fact_pos(place(FTok)),
    A = count(Args),
    Call = #{kind => dynamic, module => none, name => apply, arity => A,
        line => P.line, column => P.column, certainty => unknown, reason => dynamic_apply},
    scan_calls(Rest, scan_group_calls(G, [Call | Acc]));
scan_calls([{atom, _, erlang}, {':', _}, {atom, _, apply} = FTok, {group, {'(', _}, Args, _} = G | Rest], Acc) ->
    P = fact_pos(place(FTok)),
    A = count(Args),
    Call = #{kind => dynamic, module => erlang, name => apply, arity => A,
        line => P.line, column => P.column, certainty => unknown, reason => dynamic_apply},
    scan_calls(Rest, scan_group_calls(G, [Call | Acc]));
scan_calls([{atom, _, M}, {':', _}, {atom, _, F} = FTok, {group, {'(', _}, Args, _} = G | Rest], Acc) ->
    P = fact_pos(place(FTok)),
    Call = #{kind => remote, module => M, name => F, arity => count(Args),
        line => P.line, column => P.column, certainty => resolved, reason => none},
    scan_calls(Rest, scan_group_calls(G, [Call | Acc]));
scan_calls([{var, _, _} = VTok, {':', _}, {atom, _, F}, {group, {'(', _}, Args, _} = G | Rest], Acc) ->
    P = fact_pos(place(VTok)),
    Call = #{kind => dynamic, module => none, name => F, arity => count(Args),
        line => P.line, column => P.column, certainty => unknown, reason => dynamic_callee},
    scan_calls(Rest, scan_group_calls(G, [Call | Acc]));
scan_calls([{atom, _, M}, {':', _}, {var, _, _} = VTok, {group, {'(', _}, Args, _} = G | Rest], Acc) ->
    P = fact_pos(place(VTok)),
    Call = #{kind => dynamic, module => M, name => none, arity => count(Args),
        line => P.line, column => P.column, certainty => unknown, reason => dynamic_callee},
    scan_calls(Rest, scan_group_calls(G, [Call | Acc]));
scan_calls([{atom, _, F} = FTok, {group, {'(', _}, Args, _} = G | Rest], Acc) ->
    P = fact_pos(place(FTok)),
    Call = #{kind => local, module => self, name => F, arity => count(Args),
        line => P.line, column => P.column, certainty => resolved, reason => none},
    scan_calls(Rest, scan_group_calls(G, [Call | Acc]));
scan_calls([{group, _, _, _} = G | Rest], Acc) ->
    scan_calls(Rest, scan_group_calls(G, Acc));
scan_calls([_ | Rest], Acc) ->
    scan_calls(Rest, Acc).

-spec scan_group_calls(element(), [call_fact()]) -> [call_fact()].
scan_group_calls({group, _, Inside, _}, Acc) ->
    lists:reverse(scan_calls(Inside, lists:reverse(Acc))).


%% ===================================================================
%% Kylix SQL (-sql) — declarative SQL, derived types & descriptors (#236)
%% ===================================================================

-type sql_mode() :: map | record | command.
-type sql_kind() :: select | insert | update | delete | ddl.
-type sql_effect() :: read | write | schema.
-type sql_tok() ::
    {word, place(), binary(), binary()}
  | {qident, place(), binary()}
  | {str, place(), binary()}
  | {param, place(), atom(), binary()}
  | {int, place(), binary()}
  | {float, place(), binary()}
  | {op, place(), binary()}
  | {punct, place(), atom()}.
-type sql_proj() :: #{
    name := atom(),
    sql_name := binary(),
    nullable := true | false | unknown,
    static_type := pending | integer | non_neg_integer | float | string | binary | boolean | null
}.
-type sql_part() :: binary() | {param, atom()}.
-type sql_parsed() :: #{
    kind := sql_kind(),
    effect := sql_effect(),
    has_returning := boolean(),
    projections := [sql_proj()],
    params := [atom()],
    tables := [binary()],
    sql_parts := [sql_part()]
}.

-spec sql_preprocess(unicode:chardata()) -> erlang:string().
sql_preprocess(Text0) ->
    sql_scan_text(str(Text0), true, 1, 1, []).

-spec sql_scan_text(erlang:string(), boolean(), pos_integer(), pos_integer(), erlang:string()) -> erlang:string().
sql_scan_text([], _, _, _, Acc) -> lists:reverse(Acc);
sql_scan_text([$% | _] = S, _, Line, Col, Acc) ->
    {Comment, Rest} = lists:splitwith(C -> C !== $\n, S),
    sql_scan_text(Rest, false, Line, Col + length(Comment), lists:reverse(Comment, Acc));
sql_scan_text([$\n | T], _, Line, _Col, Acc) ->
    sql_scan_text(T, true, Line + 1, 1, [$\n | Acc]);
sql_scan_text([C | T], true, Line, Col, Acc) when C === $\s; C === $\t ->
    sql_scan_text(T, true, Line, Col + 1, [C | Acc]);
sql_scan_text([$$, $\\, C | T], _, Line, Col, Acc) ->
    Line1 = C === $\n ? Line + 1 : Line,
    Col1 = C === $\n ? 1 : Col + 3,
    sql_scan_text(T, false, Line1, Col1, [C, $\\, $$ | Acc]);
sql_scan_text([$$, C | T], _, Line, Col, Acc) ->
    Line1 = C === $\n ? Line + 1 : Line,
    Col1 = C === $\n ? 1 : Col + 2,
    sql_scan_text(T, false, Line1, Col1, [C, $$ | Acc]);
sql_scan_text([$", $", $" | T], _, Line, Col, Acc) ->
    {Taken, Rest, Line1, Col1} = sql_skip_triple_quote(T, Line, Col + 3, [$", $", $"]),
    sql_scan_text(Rest, false, Line1, Col1, Taken ++ Acc);
sql_scan_text([Q | T], _, Line, Col, Acc) when Q === $"; Q === $' ->
    {Taken, Rest, Line1, Col1} = sql_skip_erl_quoted(T, Q, Line, Col + 1, [Q]),
    sql_scan_text(Rest, false, Line1, Col1, Taken ++ Acc);
sql_scan_text([$-, $s, $q, $l, C | T], true, Line, Col, Acc) when C === $\s; C === $\t; C === $\n; C === $\r ->
    {Line1, Col1} = C === $\n ? {Line + 1, 1} : {Line, Col + 5},
    NLs0 = C === $\n ? 1 : 0,
    case sql_take_decl(T, Line, Col, Line1, Col1, NLs0) of
        {ok, Repl, Rest, EndLine, EndCol} ->
            sql_scan_text(Rest, false, EndLine, EndCol, lists:reverse(Repl, Acc));
        {err, ErrLine, ErrCol, Msg, Rest, EndLine, EndCol, NLs} ->
            Repl = str(io_lib:format("-kylix_sql_err({~w, ~w, ~ts}).", [ErrLine, ErrCol, io_lib:write_string(Msg)])) ++ lists:duplicate(NLs, $\n),
            sql_scan_text(Rest, false, EndLine, EndCol, lists:reverse(Repl, Acc))
    end;
sql_scan_text([C | T], _, Line, Col, Acc) ->
    sql_scan_text(T, false, Line, Col + 1, [C | Acc]).

-spec sql_skip_triple_quote(erlang:string(), pos_integer(), pos_integer(), erlang:string()) -> {erlang:string(), erlang:string(), pos_integer(), pos_integer()}.
sql_skip_triple_quote([], Line, Col, Acc) -> {Acc, [], Line, Col};
sql_skip_triple_quote([$", $", $" | T], Line, Col, Acc) -> {[$", $", $" | Acc], T, Line, Col + 3};
sql_skip_triple_quote([$\n | T], Line, _Col, Acc) -> sql_skip_triple_quote(T, Line + 1, 1, [$\n | Acc]);
sql_skip_triple_quote([C | T], Line, Col, Acc) -> sql_skip_triple_quote(T, Line, Col + 1, [C | Acc]).

-spec sql_skip_erl_quoted(erlang:string(), integer(), pos_integer(), pos_integer(), erlang:string()) -> {erlang:string(), erlang:string(), pos_integer(), pos_integer()}.
sql_skip_erl_quoted([], _Q, Line, Col, Acc) -> {Acc, [], Line, Col};
sql_skip_erl_quoted([$\\, C | T], Q, Line, Col, Acc) ->
    {L1, C1} = C === $\n ? {Line + 1, 1} : {Line, Col + 2},
    sql_skip_erl_quoted(T, Q, L1, C1, [C, $\\ | Acc]);
sql_skip_erl_quoted([Q | T], Q, Line, Col, Acc) -> {[Q | Acc], T, Line, Col + 1};
sql_skip_erl_quoted([$\n | T], Q, Line, _Col, Acc) -> sql_skip_erl_quoted(T, Q, Line + 1, 1, [$\n | Acc]);
sql_skip_erl_quoted([C | T], Q, Line, Col, Acc) -> sql_skip_erl_quoted(T, Q, Line, Col + 1, [C | Acc]).

-spec sql_skip_ws(erlang:string(), pos_integer(), pos_integer(), non_neg_integer()) -> {erlang:string(), pos_integer(), pos_integer(), non_neg_integer()}.
sql_skip_ws([$\n | T], Line, _Col, NLs) -> sql_skip_ws(T, Line + 1, 1, NLs + 1);
sql_skip_ws([C | T], Line, Col, NLs) when C === $\s; C === $\t; C === $\r -> sql_skip_ws(T, Line, Col + 1, NLs);
sql_skip_ws(S, Line, Col, NLs) -> {S, Line, Col, NLs}.

-spec sql_take_atom(erlang:string(), pos_integer(), pos_integer()) -> {ok, erlang:string(), erlang:string(), pos_integer(), pos_integer()} | error.
sql_take_atom([$' | T], Line, Col) ->
    sql_take_quoted_atom(T, Line, Col + 1, [$']);
sql_take_atom([C | T], Line, Col) when C >= $a, C =< $z ->
    {More, Rest} = lists:splitwith(X -> (X >= $a andalso X =< $z) orelse (X >= $A andalso X =< $Z) orelse (X >= $0 andalso X =< $9) orelse X === $_ orelse X === $@, T),
    Name = [C | More],
    {ok, Name, Rest, Line, Col + length(Name)};
sql_take_atom(_, _, _) -> error.

-spec sql_take_quoted_atom(erlang:string(), pos_integer(), pos_integer(), erlang:string()) -> {ok, erlang:string(), erlang:string(), pos_integer(), pos_integer()} | error.
sql_take_quoted_atom([], _, _, _) -> error;
sql_take_quoted_atom([$\\, C | T], Line, Col, Acc) -> sql_take_quoted_atom(T, Line, Col + 2, [C, $\\ | Acc]);
sql_take_quoted_atom([$' | T], Line, Col, Acc) -> {ok, lists:reverse([$' | Acc]), T, Line, Col + 1};
sql_take_quoted_atom([$\n | _], _, _, _) -> error;
sql_take_quoted_atom([C | T], Line, Col, Acc) -> sql_take_quoted_atom(T, Line, Col + 1, [C | Acc]).

-spec sql_take_decl(erlang:string(), pos_integer(), pos_integer(), pos_integer(), pos_integer(), non_neg_integer()) ->
    {ok, erlang:string(), erlang:string(), pos_integer(), pos_integer()}
  | {err, pos_integer(), pos_integer(), erlang:string(), erlang:string(), pos_integer(), pos_integer(), non_neg_integer()}.
sql_take_decl(S0, StartLine, StartCol, Line0, Col0, NLs0) ->
    {S1, Line1, Col1, NLs1} = sql_skip_ws(S0, Line0, Col0, NLs0),
    case sql_take_atom(S1, Line1, Col1) of
        error ->
            {err, Line1, Col1, "expected SQL declaration name after -sql", S1, Line1, Col1, NLs1};
        {ok, NameStr, S2, Line2, Col2} ->
            {S3, Line3, Col3, NLs3} = sql_skip_ws(S2, Line2, Col2, NLs1),
            case S3 of
                [$:, $: | S4] ->
                    {S5, Line5, Col5, NLs5} = sql_skip_ws(S4, Line3, Col3 + 2, NLs3),
                    case sql_take_delim(S5, Line5, Col5) of
                        error ->
                            {err, Line5, Col5, "expected #{, #record{, or { after :: in -sql declaration", S5, Line5, Col5, NLs5};
                        {ok, Mode, TargetRecStr, BodyStart, BodyLine, BodyCol} ->
                            case sql_scan_block(BodyStart, 1, BodyLine, BodyCol, NLs5, []) of
                                {error, Msg, RestErr, EndL, EndC, NLsErr} ->
                                    {err, BodyLine, BodyCol, Msg, RestErr, EndL, EndC, NLsErr};
                                {ok, Body, AfterBrace, Line6, Col6, NLs6} ->
                                    {S7, Line7, Col7, NLs7} = sql_skip_ws(AfterBrace, Line6, Col6, NLs6),
                                    case S7 of
                                        [$. | Rest] ->
                                            Repl = str(io_lib:format("-kylix_sql_raw({~ts, ~w, ~ts, ~w, ~w, ~ts}).", [
                                                NameStr, Mode, TargetRecStr, StartLine, StartCol, io_lib:write_string(Body)
                                            ])) ++ lists:duplicate(NLs7, $\n),
                                            {ok, Repl, Rest, Line7, Col7 + 1};
                                        _ ->
                                            {err, Line7, Col7, "expected '.' to terminate -sql declaration", S7, Line7, Col7, NLs7}
                                    end
                            end
                    end;
                _ ->
                    {err, Line3, Col3, "expected '::' after -sql name", S3, Line3, Col3, NLs3}
            end
    end.

-spec sql_take_delim(erlang:string(), pos_integer(), pos_integer()) ->
    {ok, sql_mode(), erlang:string(), erlang:string(), pos_integer(), pos_integer()} | error.
sql_take_delim([$#, ${ | Rest], Line, Col) ->
    {ok, map, "none", Rest, Line, Col + 2};
sql_take_delim([$# | Rest0], Line, Col) ->
    case sql_take_atom(Rest0, Line, Col + 1) of
        {ok, RecName, [${ | Rest], Line1, Col1} ->
            {ok, record, RecName, Rest, Line1, Col1 + 1};
        _ -> error
    end;
sql_take_delim([${ | Rest], Line, Col) ->
    {ok, command, "none", Rest, Line, Col + 1};
sql_take_delim(_, _, _) -> error.

-spec sql_scan_block(erlang:string(), pos_integer(), pos_integer(), pos_integer(), non_neg_integer(), erlang:string()) ->
    {ok, erlang:string(), erlang:string(), pos_integer(), pos_integer(), non_neg_integer()}
  | {error, erlang:string(), erlang:string(), pos_integer(), pos_integer(), non_neg_integer()}.
sql_scan_block([], _Depth, Line, Col, NLs, _Acc) ->
    {error, "unterminated -sql block (missing '}')", [], Line, Col, NLs};
sql_scan_block([$-, $- | T], Depth, Line, Col, NLs, Acc) ->
    {Comment, Rest} = lists:splitwith(C -> C !== $\n, T),
    sql_scan_block(Rest, Depth, Line, Col + 2 + length(Comment), NLs, lists:reverse(Comment, [$-, $- | Acc]));
sql_scan_block([$/, $* | T], Depth, Line, Col, NLs, Acc) ->
    case sql_scan_block_comment(T, Line, Col + 2, NLs, [$*, $/ | Acc]) of
        {ok, Rest, Line1, Col1, NLs1, Acc1} -> sql_scan_block(Rest, Depth, Line1, Col1, NLs1, Acc1);
        {error, Msg, Line1, Col1, NLs1} -> {error, Msg, [], Line1, Col1, NLs1}
    end;
sql_scan_block([$' | T], Depth, Line, Col, NLs, Acc) ->
    case sql_scan_sql_quoted(T, $', Line, Col + 1, NLs, [$' | Acc]) of
        {ok, Rest, Line1, Col1, NLs1, Acc1} -> sql_scan_block(Rest, Depth, Line1, Col1, NLs1, Acc1);
        {error, Msg, Line1, Col1, NLs1} -> {error, Msg, [], Line1, Col1, NLs1}
    end;
sql_scan_block([$" | T], Depth, Line, Col, NLs, Acc) ->
    case sql_scan_sql_quoted(T, $", Line, Col + 1, NLs, [$" | Acc]) of
        {ok, Rest, Line1, Col1, NLs1, Acc1} -> sql_scan_block(Rest, Depth, Line1, Col1, NLs1, Acc1);
        {error, Msg, Line1, Col1, NLs1} -> {error, Msg, [], Line1, Col1, NLs1}
    end;
sql_scan_block([${ | T], Depth, Line, Col, NLs, Acc) ->
    sql_scan_block(T, Depth + 1, Line, Col + 1, NLs, [${ | Acc]);
sql_scan_block([$} | T], 1, Line, Col, NLs, Acc) ->
    {ok, lists:reverse(Acc), T, Line, Col + 1, NLs};
sql_scan_block([$} | T], Depth, Line, Col, NLs, Acc) ->
    sql_scan_block(T, Depth - 1, Line, Col + 1, NLs, [$} | Acc]);
sql_scan_block([$\n | T], Depth, Line, _Col, NLs, Acc) ->
    sql_scan_block(T, Depth, Line + 1, 1, NLs + 1, [$\n | Acc]);
sql_scan_block([C | T], Depth, Line, Col, NLs, Acc) ->
    sql_scan_block(T, Depth, Line, Col + 1, NLs, [C | Acc]).

-spec sql_scan_block_comment(erlang:string(), pos_integer(), pos_integer(), non_neg_integer(), erlang:string()) ->
    {ok, erlang:string(), pos_integer(), pos_integer(), non_neg_integer(), erlang:string()}
  | {error, erlang:string(), pos_integer(), pos_integer(), non_neg_integer()}.
sql_scan_block_comment([], Line, Col, NLs, _Acc) ->
    {error, "unterminated SQL block comment '/* ... */'", Line, Col, NLs};
sql_scan_block_comment([$*, $/ | T], Line, Col, NLs, Acc) ->
    {ok, T, Line, Col + 2, NLs, [$/, $* | Acc]};
sql_scan_block_comment([$\n | T], Line, _Col, NLs, Acc) ->
    sql_scan_block_comment(T, Line + 1, 1, NLs + 1, [$\n | Acc]);
sql_scan_block_comment([C | T], Line, Col, NLs, Acc) ->
    sql_scan_block_comment(T, Line, Col + 1, NLs, [C | Acc]).

-spec sql_scan_sql_quoted(erlang:string(), integer(), pos_integer(), pos_integer(), non_neg_integer(), erlang:string()) ->
    {ok, erlang:string(), pos_integer(), pos_integer(), non_neg_integer(), erlang:string()}
  | {error, erlang:string(), pos_integer(), pos_integer(), non_neg_integer()}.
sql_scan_sql_quoted([], Q, Line, Col, NLs, _Acc) ->
    Msg = Q === $' ? "unterminated SQL string literal" : "unterminated SQL quoted identifier",
    {error, Msg, Line, Col, NLs};
sql_scan_sql_quoted([Q, Q | T], Q, Line, Col, NLs, Acc) ->
    sql_scan_sql_quoted(T, Q, Line, Col + 2, NLs, [Q, Q | Acc]);
sql_scan_sql_quoted([Q | T], Q, Line, Col, NLs, Acc) ->
    {ok, T, Line, Col + 1, NLs, [Q | Acc]};
sql_scan_sql_quoted([$\n | T], Q, Line, _Col, NLs, Acc) ->
    sql_scan_sql_quoted(T, Q, Line + 1, 1, NLs + 1, [$\n | Acc]);
sql_scan_sql_quoted([C | T], Q, Line, Col, NLs, Acc) ->
    sql_scan_sql_quoted(T, Q, Line, Col + 1, NLs, [C | Acc]).

%% --- Expand -kylix_sql_raw forms into derived -type, -spec, descriptor fun/0, and -kylix_sql ---

-spec sql_no_space([element()]) -> [element()].
sql_no_space(Es) -> [E || E <- Es, not is_space(E)].

-spec expand_sql_forms([[element()]], prop_table(), unicode:chardata()) -> {[[element()]], [[element()]]}.
expand_sql_forms(Forms, OwnProps, File) ->
    HasSql = lists:any(fun(F) ->
        case sql_no_space(F) of
            [{'-', _}, {atom, _, K} | _] when K === kylix_sql_raw; K === kylix_sql_err -> true;
            _ -> false
        end
    end, Forms),
    case HasSql of
        false -> {Forms, []};
        true ->
            ModName = sql_module_name(Forms),
            ExistingFuns = sql_collect_existing_funs(Forms),
            ExistingTypes = sql_collect_existing_types(Forms),
            Records = sql_collect_records(Forms, OwnProps),
            {Expanded, FunFormsRev, _Seen} = lists:foldl(fun(Form, {Acc, FAcc, SeenSql}) ->
                case sql_no_space(Form) of
                    [{'-', _}, {atom, _, kylix_sql_err}, {group, {'(', _}, Inside, _}, {dot, _}] ->
                        {EL, EC, Msg} = sql_extract_err(Inside),
                        fail({EL, EC}, "~ts", [Msg]);
                    [{'-', _}, {atom, _, kylix_sql_raw}, {group, {'(', _}, Inside, _}, {dot, _}] ->
                        {Name, Mode, TargetRec, Line, Col, SqlStr} = sql_extract_raw(Inside),
                        At = {Line, Col},
                        case maps:is_key(Name, SeenSql) of
                            true -> fail(At, "duplicate -sql declaration '~ts'", [atom(Name)]);
                            false -> ok
                        end,
                        case maps:is_key({Name, 0}, ExistingFuns) of
                            true -> fail(At, "-sql '~ts' collides with existing function ~ts/0", [atom(Name), atom(Name)]);
                            false -> ok
                        end,
                        case Mode === map andalso maps:is_key({Name, 0}, ExistingTypes) of
                            true -> fail(At, "-sql '~ts' collides with existing type ~ts/0", [atom(Name), atom(Name)]);
                            false -> ok
                        end,
                        Tokens = sql_lex(SqlStr, Line, Col),
                        Parsed = sql_parse(Tokens, Mode, At),
                        case Mode of
                            record -> sql_validate_record(TargetRec, Parsed.projections, Records, At);
                            _ -> ok
                        end,
                        {[First | Others], GenFunForms} = sql_emit_forms(ModName, Name, Mode, TargetRec, Parsed, ExistingTypes, Records, At, str(File)),
                        %% The space before it has the lines of the declaration that came before.
                        Space = lists:takewhile(fun is_space/1, Form),
                        {lists:reverse([Space ++ First | Others], Acc), lists:reverse(GenFunForms, FAcc), SeenSql#{Name => true}};
                    _ ->
                        {[Form | Acc], FAcc, SeenSql}
                end
            end, {[], [], #{}}, Forms),
            {lists:reverse(Expanded), lists:reverse(FunFormsRev)}
    end.

-spec sql_module_name([[element()]]) -> atom().
sql_module_name([]) -> undefined;
sql_module_name([F | Rest]) ->
    case attribute(F) of
        {module, _, {group, _, Inside, _}, _} ->
            case skip(Inside) of
                [{atom, _, M} | _] -> M;
                _ -> sql_module_name(Rest)
            end;
        _ -> sql_module_name(Rest)
    end.

-spec sql_extract_err([element()]) -> {pos_integer(), pos_integer(), erlang:string()}.
sql_extract_err(Inside) ->
    case skip(Inside) of
        [{group, {'{', _}, Fields, _}] ->
            Items = [E || E <- skip_commas(Fields)],
            [{integer, _, L}, {integer, _, C}, {string, _, Msg}] = Items,
            {L, C, Msg};
        _ -> {1, 1, "invalid -sql syntax"}
    end.

-spec sql_extract_raw([element()]) -> {atom(), sql_mode(), atom(), pos_integer(), pos_integer(), erlang:string()}.
sql_extract_raw(Inside) ->
    [{group, {'{', _}, Fields, _}] = skip(Inside),
    [{atom, _, Name}, {atom, _, Mode}, {atom, _, TargetRec}, {integer, _, L}, {integer, _, C}, {string, _, SqlStr}] = skip_commas(Fields),
    {Name, Mode, TargetRec, L, C, SqlStr}.

-spec skip_commas([element()]) -> [element()].
skip_commas(Es) -> [E || E <- Es, not is_space(E), element(1, E) !== ','].

-spec sql_collect_existing_funs([[element()]]) -> #{{atom(), arity()} => true}.
sql_collect_existing_funs(Forms) ->
    lists:foldl(fun(F, Acc) ->
        case head_of(F) of
            {Name, Arity, _} -> Acc#{{Name, Arity} => true};
            none -> Acc
        end
    end, #{}, Forms).

-spec sql_collect_existing_types([[element()]]) -> #{{atom(), arity()} => true}.
sql_collect_existing_types(Forms) ->
    lists:foldl(fun(F, Acc) ->
        lists:foldl(fun({N, A}, M) -> M#{{N, A} => true} end, Acc, own_types(F))
    end, #{}, Forms).

-spec sql_collect_records([[element()]], prop_table()) -> #{atom() => #{fields := [atom()], required := [atom()], types := #{atom() => erlang:string()}}}.
sql_collect_records(Forms, OwnProps) ->
    lists:foldl(fun(F, Acc) ->
        case sql_no_space(F) of
            [{'-', _}, {atom, _, record}, {atom, _, RecName}, {group, {'{', _}, Inside, _}, {dot, _}] ->
                Acc#{RecName => sql_parse_record_fields(RecName, Inside, true, OwnProps)};
            [{'-', _}, {atom, _, record}, {group, {'(', _}, Inside, _}, {dot, _}] ->
                case [sql_no_space(P) || P <- sql_split_elements(Inside, ',')] of
                    [[{atom, _, RecName}], [{group, {'{', _}, FInside, _}]] ->
                        Acc#{RecName => sql_parse_record_fields(RecName, FInside, false, OwnProps)};
                    _ -> Acc
                end;
            _ -> Acc
        end
    end, #{}, Forms).

-spec sql_split_elements([element()], atom()) -> [[element()]].
sql_split_elements(Es, Sep) ->
    sql_split_elements_loop(Es, Sep, [], []).

-spec sql_split_elements_loop([element()], atom(), [element()], [[element()]]) -> [[element()]].
sql_split_elements_loop([], _Sep, Cur, Acc) ->
    lists:reverse(Cur === [] ? Acc : [lists:reverse(Cur) | Acc]);
sql_split_elements_loop([E | Rest], Sep, Cur, Acc) ->
    case element(1, E) === Sep of
        true -> sql_split_elements_loop(Rest, Sep, [], [lists:reverse(Cur) | Acc]);
        false -> sql_split_elements_loop(Rest, Sep, [E | Cur], Acc)
    end.

-spec sql_parse_record_fields(atom(), [element()], boolean(), prop_table()) -> #{fields := [atom()], required := [atom()], types := #{atom() => erlang:string()}}.
sql_parse_record_fields(RecName, Inside, IsModern, OwnProps) ->
    Props = maps:get({record, RecName}, OwnProps, #{}),
    Items = [skip(I) || I <- sql_split_elements(Inside, ','), skip(I) !== []],
    {Fs, Reqs, Types} = lists:foldl(fun(Item, {FAcc, RAcc, TAcc}) ->
        case Item of
            [{atom, _, FName} | Rest] ->
                IsVirtual = case maps:find(FName, Props) of
                    {ok, #{kind := virtual}} -> true;
                    _ -> false
                end,
                case IsVirtual of
                    true -> {FAcc, RAcc, TAcc};
                    false ->
                        HasDefault = lists:any(fun(E) -> element(1, E) === '=' end, Rest),
                        TypeStr = sql_extract_rec_field_type(Rest, IsModern),
                        RAcc1 = HasDefault ? RAcc : [FName | RAcc],
                        {[FName | FAcc], RAcc1, TAcc#{FName => TypeStr}}
                end;
            _ -> {FAcc, RAcc, TAcc}
        end
    end, {[], [], #{}}, Items),
    #{fields => lists:reverse(Fs), required => lists:reverse(Reqs), types => Types}.

-spec sql_extract_rec_field_type([element()], boolean()) -> erlang:string().
sql_extract_rec_field_type(Rest, true) ->
    case skip(Rest) of
        [{':', _} | After] ->
            {TypeToks, _} = lists:splitwith(E -> element(1, E) !== '=', After),
            string:trim(str(raw_tokens_text(TypeToks)));
        _ -> "sql_value"
    end;
sql_extract_rec_field_type(Rest, false) ->
    case lists:dropwhile(E -> element(1, E) !== '::', Rest) of
        [{'::', _} | After] -> string:trim(str(raw_tokens_text(After)));
        _ -> "sql_value"
    end.

-spec sql_validate_record(atom(), [sql_proj()], #{atom() => #{fields := [atom()], required := [atom()], types := #{atom() => erlang:string()}}}, place()) -> ok.
sql_validate_record(RecName, Projections, Records, At) ->
    case maps:find(RecName, Records) of
        error ->
            fail(At, "unknown target record #~ts{} in -sql declaration", [atom(RecName)]);
        {ok, #{fields := Fields, required := Required}} ->
            ProjNames = [P.name || P <- Projections],
            lists:foreach(fun(PName) ->
                case lists:member(PName, Fields) of
                    true -> ok;
                    false -> fail(At, "SQL projection '~ts' is not a field of record #~ts{}", [atom(PName), atom(RecName)])
                end
            end, ProjNames),
            lists:foreach(fun(RName) ->
                case lists:member(RName, ProjNames) of
                    true -> ok;
                    false -> fail(At, "record #~ts{} requires field '~ts' which is missing from SQL projection", [atom(RecName), atom(RName)])
                end
            end, Required),
            ok
    end.

%% --- SQL Lexer ---

-spec sql_lex(erlang:string(), pos_integer(), pos_integer()) -> [sql_tok()].
sql_lex(Chars, Line, Col) -> sql_lex(Chars, Line, Col, []).

-spec sql_lex(erlang:string(), pos_integer(), pos_integer(), [sql_tok()]) -> [sql_tok()].
sql_lex([], _Line, _Col, Acc) -> lists:reverse(Acc);
sql_lex([$\n | T], Line, _Col, Acc) -> sql_lex(T, Line + 1, 1, Acc);
sql_lex([C | T], Line, Col, Acc) when C === $\s; C === $\t; C === $\r -> sql_lex(T, Line, Col + 1, Acc);
sql_lex([$-, $- | T], Line, Col, Acc) ->
    {Comment, Rest} = lists:splitwith(C -> C !== $\n, T),
    sql_lex(Rest, Line, Col + 2 + length(Comment), Acc);
sql_lex([$/, $* | T], Line, Col, Acc) ->
    {Rest, Line1, Col1} = sql_lex_skip_bcomment(T, Line, Col + 2),
    sql_lex(Rest, Line1, Col1, Acc);
sql_lex([$' | T], Line, Col, Acc) ->
    {StrBin, Rest, Line1, Col1} = sql_lex_quoted(T, $', Line, Col + 1, []),
    sql_lex(Rest, Line1, Col1, [{str, {Line, Col}, StrBin} | Acc]);
sql_lex([$" | T], Line, Col, Acc) ->
    {IdBin, Rest, Line1, Col1} = sql_lex_quoted(T, $", Line, Col + 1, []),
    sql_lex(Rest, Line1, Col1, [{qident, {Line, Col}, IdBin} | Acc]);
sql_lex([$:, C | T], Line, Col, Acc) when (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z); C === $_ ->
    {More, Rest} = lists:splitwith(fun sql_is_ident_char/1, T),
    NameStr = [C | More],
    OrigBin = unicode:characters_to_binary(NameStr),
    ParamAtom = list_to_atom(string:lowercase(NameStr)),
    sql_lex(Rest, Line, Col + 1 + length(NameStr), [{param, {Line, Col}, ParamAtom, OrigBin} | Acc]);
sql_lex([$: | _], Line, Col, _Acc) ->
    fail({Line, Col}, "invalid SQL parameter syntax after ':'", []);
sql_lex([C | T], Line, Col, Acc) when C >= $0, C =< $9 ->
    {Digits, Rest0} = lists:splitwith(X -> X >= $0 andalso X =< $9, T),
    case Rest0 of
        [$., D | Rest1] when D >= $0, D =< $9 ->
            {Frac, Rest2} = lists:splitwith(X -> X >= $0 andalso X =< $9, Rest1),
            NumStr = [C | Digits] ++ [$., D | Frac],
            sql_lex(Rest2, Line, Col + length(NumStr), [{float, {Line, Col}, unicode:characters_to_binary(NumStr)} | Acc]);
        _ ->
            NumStr = [C | Digits],
            sql_lex(Rest0, Line, Col + length(NumStr), [{int, {Line, Col}, unicode:characters_to_binary(NumStr)} | Acc])
    end;
sql_lex([C | T], Line, Col, Acc) when (C >= $a andalso C =< $z); (C >= $A andalso C =< $Z); C === $_ ->
    {More, Rest} = lists:splitwith(fun sql_is_ident_char/1, T),
    Word = [C | More],
    OrigBin = unicode:characters_to_binary(Word),
    UpperBin = unicode:characters_to_binary(string:uppercase(Word)),
    sql_lex(Rest, Line, Col + length(Word), [{word, {Line, Col}, UpperBin, OrigBin} | Acc]);
sql_lex([$<, $> | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 2, [{op, {Line, Col}, <<"<>">>} | Acc]);
sql_lex([$!, $= | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 2, [{op, {Line, Col}, <<"!=">>} | Acc]);
sql_lex([$<, $= | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 2, [{op, {Line, Col}, <<"<=">>} | Acc]);
sql_lex([$>, $= | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 2, [{op, {Line, Col}, <<">=">>} | Acc]);
sql_lex([$|, $| | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 2, [{op, {Line, Col}, <<"||">>} | Acc]);
sql_lex([$( | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 1, [{punct, {Line, Col}, lparen} | Acc]);
sql_lex([$) | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 1, [{punct, {Line, Col}, rparen} | Acc]);
sql_lex([$, | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 1, [{punct, {Line, Col}, comma} | Acc]);
sql_lex([$. | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 1, [{punct, {Line, Col}, dot} | Acc]);
sql_lex([$; | T], Line, Col, Acc) -> sql_lex(T, Line, Col + 1, [{punct, {Line, Col}, semi} | Acc]);
sql_lex([C | T], Line, Col, Acc) when C in [$=, $<, $>, $+, $-, $*, $/, $%] ->
    sql_lex(T, Line, Col + 1, [{op, {Line, Col}, <<C>>} | Acc]);
sql_lex([C | _], Line, Col, _Acc) ->
    fail({Line, Col}, "unexpected character '~c' in SQL statement", [C]).

-spec sql_is_ident_char(integer()) -> boolean().
sql_is_ident_char(C) ->
    (C >= $a andalso C =< $z) orelse (C >= $A andalso C =< $Z) orelse (C >= $0 andalso C =< $9) orelse C === $_.

-spec sql_lex_skip_bcomment(erlang:string(), pos_integer(), pos_integer()) -> {erlang:string(), pos_integer(), pos_integer()}.
sql_lex_skip_bcomment([], Line, Col) -> fail({Line, Col}, "unterminated SQL block comment", []);
sql_lex_skip_bcomment([$*, $/ | T], Line, Col) -> {T, Line, Col + 2};
sql_lex_skip_bcomment([$\n | T], Line, _Col) -> sql_lex_skip_bcomment(T, Line + 1, 1);
sql_lex_skip_bcomment([_ | T], Line, Col) -> sql_lex_skip_bcomment(T, Line, Col + 1).

-spec sql_lex_quoted(erlang:string(), integer(), pos_integer(), pos_integer(), erlang:string()) -> {binary(), erlang:string(), pos_integer(), pos_integer()}.
sql_lex_quoted([], Q, Line, Col, _Acc) ->
    Msg = Q === $' ? "unterminated SQL string literal" : "unterminated SQL quoted identifier",
    fail({Line, Col}, "~ts", [Msg]);
sql_lex_quoted([Q, Q | T], Q, Line, Col, Acc) ->
    sql_lex_quoted(T, Q, Line, Col + 2, [Q | Acc]);
sql_lex_quoted([Q | T], Q, Line, Col, Acc) ->
    {unicode:characters_to_binary(lists:reverse(Acc)), T, Line, Col + 1};
sql_lex_quoted([$\n | T], Q, Line, _Col, Acc) ->
    sql_lex_quoted(T, Q, Line + 1, 1, [$\n | Acc]);
sql_lex_quoted([C | T], Q, Line, Col, Acc) ->
    sql_lex_quoted(T, Q, Line, Col + 1, [C | Acc]).

%% --- SQL Parser & Static Validator ---

-spec sql_parse([sql_tok()], sql_mode(), place()) -> sql_parsed().
sql_parse([], _Mode, At) ->
    fail(At, "empty SQL statement in -sql declaration", []);
sql_parse(Toks0, Mode, At) ->
    Toks = sql_check_single_stmt(Toks0, At),
    sql_check_balanced_parens(Toks, 0, At),
    case Toks of
        [] -> fail(At, "empty SQL statement in -sql declaration", []);
        [{word, _, <<"SELECT">>, _} | _] ->
            sql_parse_select(Toks, Mode, At);
        [{punct, _, lparen} | _] ->
            sql_parse_select(Toks, Mode, At);
        [{word, _, <<"INSERT">>, _} | _] ->
            sql_parse_dml(insert, Toks, Mode, At);
        [{word, _, <<"UPDATE">>, _} | _] ->
            sql_parse_dml(update, Toks, Mode, At);
        [{word, _, <<"DELETE">>, _} | _] ->
            sql_parse_dml(delete, Toks, Mode, At);
        [{word, _, Kw, _} | _] when Kw === <<"CREATE">>; Kw === <<"ALTER">>; Kw === <<"DROP">> ->
            sql_parse_ddl(Toks, Mode, At);
        [Tok | _] ->
            fail(element(2, Tok), "unsupported or invalid SQL statement in -sql declaration", [])
    end.

-spec sql_check_single_stmt([sql_tok()], place()) -> [sql_tok()].
sql_check_single_stmt(Toks, _At) ->
    case lists:splitwith(T -> element(1, T) !== punct orelse element(3, T) !== semi, Toks) of
        {Before, []} -> Before;
        {Before, [{punct, _, semi}]} -> Before;
        {_, [{punct, Pos, semi} | _]} ->
            fail(Pos, "multiple SQL statements are not allowed in a single -sql declaration", [])
    end.

-spec sql_check_balanced_parens([sql_tok()], non_neg_integer(), place()) -> ok.
sql_check_balanced_parens([], 0, _At) -> ok;
sql_check_balanced_parens([], _, At) -> fail(At, "unclosed '(' in SQL statement", []);
sql_check_balanced_parens([{punct, _, lparen} | Rest], D, At) -> sql_check_balanced_parens(Rest, D + 1, At);
sql_check_balanced_parens([{punct, Pos, rparen} | _], 0, _At) -> fail(Pos, "unexpected ')' in SQL statement", []);
sql_check_balanced_parens([{punct, _, rparen} | Rest], D, At) -> sql_check_balanced_parens(Rest, D - 1, At);
sql_check_balanced_parens([_ | Rest], D, At) -> sql_check_balanced_parens(Rest, D, At).

-spec sql_parse_select([sql_tok()], sql_mode(), place()) -> sql_parsed().
sql_parse_select(_Toks, command, At) ->
    fail(At, "SELECT statement must use #{ ... } or #record{ ... }, not { ... }", []);
sql_parse_select(Toks, _Mode, At) ->
    sql_validate_structural_params(Toks),
    {ProjToks, FromRest} = sql_extract_select_proj(Toks, At),
    {Tables, NullableAliases} = sql_collect_tables_and_joins(Toks),
    Projections = sql_parse_projections(ProjToks, NullableAliases, At),
    case Projections of
        [] -> fail(At, "SELECT statement must project at least one column", []);
        _ -> ok
    end,
    _ = FromRest,
    {Parts, Params} = sql_build_parts_and_params(Toks),
    #{
        kind => select,
        effect => read,
        has_returning => false,
        projections => Projections,
        params => Params,
        tables => Tables,
        sql_parts => Parts
    }.

-spec sql_extract_select_proj([sql_tok()], place()) -> {[sql_tok()], [sql_tok()]}.
sql_extract_select_proj([{punct, _, lparen} | Rest], At) ->
    sql_extract_select_proj(Rest, At);
sql_extract_select_proj([{word, _, <<"SELECT">>, _} | Rest0], _At) ->
    Rest1 = case Rest0 of
        [{word, _, <<"DISTINCT">>, _} | R] -> R;
        [{word, _, <<"ALL">>, _} | R] -> R;
        _ -> Rest0
    end,
    sql_take_until_clause(Rest1, [<<"FROM">>, <<"WHERE">>, <<"GROUP">>, <<"HAVING">>, <<"ORDER">>, <<"LIMIT">>, <<"OFFSET">>, <<"UNION">>, <<"INTERSECT">>, <<"EXCEPT">>], 0, []);
sql_extract_select_proj([Tok | _], _At) ->
    fail(element(2, Tok), "expected SELECT keyword", []);
sql_extract_select_proj([], At) ->
    fail(At, "expected SELECT keyword", []).

-spec sql_take_until_clause([sql_tok()], [binary()], non_neg_integer(), [sql_tok()]) -> {[sql_tok()], [sql_tok()]}.
sql_take_until_clause([], _Stops, _Depth, Acc) -> {lists:reverse(Acc), []};
sql_take_until_clause([{punct, _, lparen} = T | Rest], Stops, Depth, Acc) ->
    sql_take_until_clause(Rest, Stops, Depth + 1, [T | Acc]);
sql_take_until_clause([{punct, _, rparen} = T | Rest], Stops, Depth, Acc) when Depth > 0 ->
    sql_take_until_clause(Rest, Stops, Depth - 1, [T | Acc]);
sql_take_until_clause([{punct, _, rparen} | _] = Rest, _Stops, 0, Acc) ->
    {lists:reverse(Acc), Rest};
sql_take_until_clause([{word, _, Kw, _} | _] = Rest, Stops, 0, Acc) ->
    case lists:member(Kw, Stops) of
        true -> {lists:reverse(Acc), Rest};
        false -> sql_take_until_clause(tl(Rest), Stops, 0, [hd(Rest) | Acc])
    end;
sql_take_until_clause([T | Rest], Stops, Depth, Acc) ->
    sql_take_until_clause(Rest, Stops, Depth, [T | Acc]).

-spec sql_parse_dml(insert | update | delete, [sql_tok()], sql_mode(), place()) -> sql_parsed().
sql_parse_dml(Kind, Toks, Mode, At) ->
    sql_validate_structural_params(Toks),
    sql_validate_dml_header(Kind, Toks, At),
    {BeforeRet, RetToks} = sql_split_returning(Toks, 0, []),
    HasRet = RetToks !== [],
    case {HasRet, Mode} of
        {true, command} ->
            fail(At, "DML statement with RETURNING must use #{ ... } or #record{ ... }, not { ... }", []);
        {false, M} when M === map; M === record ->
            fail(At, "DML statement without RETURNING must use { ... } command block", []);
        _ -> ok
    end,
    Projections = case HasRet of
        true -> sql_parse_projections(RetToks, #{}, At);
        false -> []
    end,
    {Tables, _} = sql_collect_tables_and_joins(BeforeRet),
    {Parts, Params} = sql_build_parts_and_params(Toks),
    #{
        kind => Kind,
        effect => write,
        has_returning => HasRet,
        projections => Projections,
        params => Params,
        tables => Tables,
        sql_parts => Parts
    }.

-spec sql_validate_dml_header(insert | update | delete, [sql_tok()], place()) -> ok.
sql_validate_dml_header(insert, [{word, _, <<"INSERT">>, _} | Rest], At) ->
    Rest1 = case Rest of
        [{word, _, <<"OR">>, _}, {word, _, Kw, _} | R] when Kw === <<"IGNORE">>; Kw === <<"REPLACE">>; Kw === <<"ABORT">>; Kw === <<"FAIL">>; Kw === <<"ROLLBACK">> -> R;
        _ -> Rest
    end,
    case Rest1 of
        [{word, _, <<"INTO">>, _}, {param, Pos, Name, _} | _] ->
            fail(Pos, "SQL parameter :~ts cannot be used as table name", [atom(Name)]);
        [{word, _, <<"INTO">>, _}, Tok | AfterTbl] when element(1, Tok) === word; element(1, Tok) === qident ->
            sql_validate_insert_cols(AfterTbl);
        _ ->
            fail(At, "invalid INSERT syntax: expected INTO <table>", [])
    end;
sql_validate_dml_header(update, [{word, _, <<"UPDATE">>, _}, {param, Pos, Name, _} | _], _At) ->
    fail(Pos, "SQL parameter :~ts cannot be used as table name", [atom(Name)]);
sql_validate_dml_header(update, [{word, _, <<"UPDATE">>, _}, Tok | Rest], At) when element(1, Tok) === word; element(1, Tok) === qident ->
    case lists:any(fun({word, _, <<"SET">>, _}) -> true; (_) -> false end, Rest) of
        true -> ok;
        false -> fail(At, "invalid UPDATE syntax: missing SET clause", [])
    end;
sql_validate_dml_header(delete, [{word, _, <<"DELETE">>, _}, {word, _, <<"FROM">>, _}, {param, Pos, Name, _} | _], _At) ->
    fail(Pos, "SQL parameter :~ts cannot be used as table name", [atom(Name)]);
sql_validate_dml_header(delete, [{word, _, <<"DELETE">>, _}, {word, _, <<"FROM">>, _}, Tok | _], _At) when element(1, Tok) === word; element(1, Tok) === qident ->
    ok;
sql_validate_dml_header(_, _, At) ->
    fail(At, "invalid DML statement syntax", []).

-spec sql_validate_insert_cols([sql_tok()]) -> ok.
sql_validate_insert_cols([{punct, _, lparen} | Rest]) ->
    {ColToks, _} = sql_take_until_rparen(Rest, 0, []),
    lists:foreach(fun
        ({param, Pos, Name, _}) -> fail(Pos, "SQL parameter :~ts cannot be used as column name in INSERT", [atom(Name)]);
        (_) -> ok
    end, ColToks);
sql_validate_insert_cols(_) -> ok.

-spec sql_take_until_rparen([sql_tok()], non_neg_integer(), [sql_tok()]) -> {[sql_tok()], [sql_tok()]}.
sql_take_until_rparen([], _D, Acc) -> {lists:reverse(Acc), []};
sql_take_until_rparen([{punct, _, lparen} = T | Rest], D, Acc) -> sql_take_until_rparen(Rest, D + 1, [T | Acc]);
sql_take_until_rparen([{punct, _, rparen} | Rest], 0, Acc) -> {lists:reverse(Acc), Rest};
sql_take_until_rparen([{punct, _, rparen} = T | Rest], D, Acc) -> sql_take_until_rparen(Rest, D - 1, [T | Acc]);
sql_take_until_rparen([T | Rest], D, Acc) -> sql_take_until_rparen(Rest, D, [T | Acc]).

-spec sql_split_returning([sql_tok()], non_neg_integer(), [sql_tok()]) -> {[sql_tok()], [sql_tok()]}.
sql_split_returning([], _D, Acc) -> {lists:reverse(Acc), []};
sql_split_returning([{punct, _, lparen} = T | Rest], D, Acc) -> sql_split_returning(Rest, D + 1, [T | Acc]);
sql_split_returning([{punct, _, rparen} = T | Rest], D, Acc) when D > 0 -> sql_split_returning(Rest, D - 1, [T | Acc]);
sql_split_returning([{word, _, <<"RETURNING">>, _} | Rest], 0, Acc) -> {lists:reverse(Acc), Rest};
sql_split_returning([T | Rest], D, Acc) -> sql_split_returning(Rest, D, [T | Acc]).

-spec sql_parse_ddl([sql_tok()], sql_mode(), place()) -> sql_parsed().
sql_parse_ddl(_Toks, Mode, At) when Mode !== command ->
    fail(At, "DDL statement must use { ... } command block", []);
sql_parse_ddl(Toks, command, At) ->
    lists:foreach(fun
        ({param, Pos, Name, _}) ->
            fail(Pos, "SQL parameter :~ts is not allowed in DDL statements", [atom(Name)]);
        (_) -> ok
    end, Toks),
    Tables = sql_collect_ddl_tables(Toks, At),
    {Parts, Params} = sql_build_parts_and_params(Toks),
    #{
        kind => ddl,
        effect => schema,
        has_returning => false,
        projections => [],
        params => Params,
        tables => Tables,
        sql_parts => Parts
    }.

-spec sql_collect_ddl_tables([sql_tok()], place()) -> [binary()].
sql_collect_ddl_tables([{word, _, <<"CREATE">>, _}, {word, _, <<"UNIQUE">>, _} | Rest], At) ->
    sql_collect_ddl_tables([{word, At, <<"CREATE">>, <<"CREATE">>} | Rest], At);
sql_collect_ddl_tables([{word, _, <<"CREATE">>, _}, {word, _, Kind, _} | Rest], At) when Kind === <<"TABLE">>; Kind === <<"INDEX">> ->
    Rest1 = case Rest of
        [{word, _, <<"IF">>, _}, {word, _, <<"NOT">>, _}, {word, _, <<"EXISTS">>, _} | R] -> R;
        _ -> Rest
    end,
    case Rest1 of
        [Tok | _] when element(1, Tok) === word; element(1, Tok) === qident -> [sql_ident_bin(Tok)];
        _ -> fail(At, "invalid CREATE ~ts syntax: expected identifier", [Kind])
    end;
sql_collect_ddl_tables([{word, _, <<"ALTER">>, _}, {word, _, <<"TABLE">>, _}, Tok | _], _At) when element(1, Tok) === word; element(1, Tok) === qident ->
    [sql_ident_bin(Tok)];
sql_collect_ddl_tables([{word, _, <<"DROP">>, _}, {word, _, Kind, _} | Rest], At) when Kind === <<"TABLE">>; Kind === <<"INDEX">> ->
    Rest1 = case Rest of
        [{word, _, <<"IF">>, _}, {word, _, <<"EXISTS">>, _} | R] -> R;
        _ -> Rest
    end,
    case Rest1 of
        [Tok | _] when element(1, Tok) === word; element(1, Tok) === qident -> [sql_ident_bin(Tok)];
        _ -> fail(At, "invalid DROP ~ts syntax: expected identifier", [Kind])
    end;
sql_collect_ddl_tables(_, At) ->
    fail(At, "invalid or unsupported DDL statement in -sql declaration", []).

-spec sql_validate_structural_params([sql_tok()]) -> ok.
sql_validate_structural_params([]) -> ok;
sql_validate_structural_params([{word, _, Kw, _}, {param, Pos, Name, _} | _]) when
    Kw === <<"FROM">>; Kw === <<"JOIN">>; Kw === <<"INTO">>; Kw === <<"UPDATE">>; Kw === <<"AS">> ->
    fail(Pos, "SQL parameter :~ts cannot be used in structural ~ts position", [atom(Name), Kw]);
sql_validate_structural_params([{word, _, <<"SET">>, _}, {param, Pos, Name, _} | _]) ->
    fail(Pos, "SQL parameter :~ts cannot be used as target column in SET", [atom(Name)]);
sql_validate_structural_params([{word, _, <<"ORDER">>, _}, {word, _, <<"BY">>, _}, _Col, {param, Pos, Name, _} | _]) ->
    fail(Pos, "SQL parameter :~ts cannot be used as ORDER BY direction", [atom(Name)]);
sql_validate_structural_params([_ | Rest]) ->
    sql_validate_structural_params(Rest).

-spec sql_collect_tables_and_joins([sql_tok()]) -> {[binary()], #{binary() => true}}.
sql_collect_tables_and_joins(Toks) ->
    sql_scan_tables(Toks, [], [], #{}).

-spec sql_scan_tables([sql_tok()], [binary()], [binary()], #{binary() => true}) -> {[binary()], #{binary() => true}}.
sql_scan_tables([], Tables, _AllAliases, NullAliases) ->
    {lists:usort(Tables), NullAliases};
sql_scan_tables([{word, _, <<"FROM">>, _}, Tok | Rest], Tables, AllAliases, NullAliases) when element(1, Tok) === word; element(1, Tok) === qident ->
    Tbl = sql_ident_bin(Tok),
    {Alias, Rest1} = sql_optional_alias(Rest, Tbl),
    sql_scan_tables(Rest1, [Tbl | Tables], [Alias | AllAliases], NullAliases);
sql_scan_tables([{word, _, <<"INTO">>, _}, Tok | Rest], Tables, AllAliases, NullAliases) when element(1, Tok) === word; element(1, Tok) === qident ->
    Tbl = sql_ident_bin(Tok),
    sql_scan_tables(Rest, [Tbl | Tables], AllAliases, NullAliases);
sql_scan_tables([{word, _, <<"UPDATE">>, _}, Tok | Rest], Tables, AllAliases, NullAliases) when element(1, Tok) === word; element(1, Tok) === qident ->
    Tbl = sql_ident_bin(Tok),
    sql_scan_tables(Rest, [Tbl | Tables], AllAliases, NullAliases);
sql_scan_tables([{word, _, JKind, _}, {word, _, <<"OUTER">>, _}, {word, _, <<"JOIN">>, _}, Tok | Rest], Tables, AllAliases, NullAliases) when
    (JKind === <<"LEFT">> orelse JKind === <<"RIGHT">> orelse JKind === <<"FULL">>), (element(1, Tok) === word orelse element(1, Tok) === qident) ->
    sql_handle_join(JKind, Tok, Rest, Tables, AllAliases, NullAliases);
sql_scan_tables([{word, _, JKind, _}, {word, _, <<"JOIN">>, _}, Tok | Rest], Tables, AllAliases, NullAliases) when
    (JKind === <<"LEFT">> orelse JKind === <<"RIGHT">> orelse JKind === <<"FULL">> orelse JKind === <<"INNER">> orelse JKind === <<"CROSS">>),
    (element(1, Tok) === word orelse element(1, Tok) === qident) ->
    sql_handle_join(JKind, Tok, Rest, Tables, AllAliases, NullAliases);
sql_scan_tables([{word, _, <<"JOIN">>, _}, Tok | Rest], Tables, AllAliases, NullAliases) when element(1, Tok) === word; element(1, Tok) === qident ->
    sql_handle_join(<<"INNER">>, Tok, Rest, Tables, AllAliases, NullAliases);
sql_scan_tables([_ | Rest], Tables, AllAliases, NullAliases) ->
    sql_scan_tables(Rest, Tables, AllAliases, NullAliases).

-spec sql_handle_join(binary(), sql_tok(), [sql_tok()], [binary()], [binary()], #{binary() => true}) -> {[binary()], #{binary() => true}}.
sql_handle_join(JKind, Tok, Rest, Tables, AllAliases, NullAliases0) ->
    Tbl = sql_ident_bin(Tok),
    {Alias, Rest1} = sql_optional_alias(Rest, Tbl),
    NullAliases1 = case JKind of
        <<"LEFT">> -> NullAliases0#{Alias => true};
        <<"RIGHT">> -> lists:foldl(fun(A, M) -> M#{A => true} end, NullAliases0, AllAliases);
        <<"FULL">> -> lists:foldl(fun(A, M) -> M#{A => true} end, NullAliases0#{Alias => true}, AllAliases);
        _ -> NullAliases0
    end,
    sql_scan_tables(Rest1, [Tbl | Tables], [Alias | AllAliases], NullAliases1).

-spec sql_optional_alias([sql_tok()], binary()) -> {binary(), [sql_tok()]}.
sql_optional_alias([{word, _, <<"AS">>, _}, Tok | Rest], _Default) when element(1, Tok) === word; element(1, Tok) === qident ->
    {sql_ident_lower(Tok), Rest};
sql_optional_alias([{word, _, Upper, Orig} | Rest], Default) ->
    case sql_is_clause_keyword(Upper) of
        true -> {unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(Default))), [{word, {1, 1}, Upper, Orig} | Rest]};
        false -> {unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(Orig))), Rest}
    end;
sql_optional_alias([{qident, _, Bin} | Rest], _Default) ->
    {unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(Bin))), Rest};
sql_optional_alias(Rest, Default) ->
    {unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(Default))), Rest}.

-spec sql_is_clause_keyword(binary()) -> boolean().
sql_is_clause_keyword(Kw) ->
    lists:member(Kw, [
        <<"ON">>, <<"WHERE">>, <<"JOIN">>, <<"INNER">>, <<"LEFT">>, <<"RIGHT">>, <<"FULL">>, <<"OUTER">>, <<"CROSS">>,
        <<"GROUP">>, <<"HAVING">>, <<"ORDER">>, <<"LIMIT">>, <<"OFFSET">>, <<"UNION">>, <<"INTERSECT">>, <<"EXCEPT">>,
        <<"SET">>, <<"VALUES">>, <<"RETURNING">>, <<"AND">>, <<"OR">>, <<"USING">>
    ]).

-spec sql_ident_bin(sql_tok()) -> binary().
sql_ident_bin({word, _, _, Orig}) -> Orig;
sql_ident_bin({qident, _, Bin}) -> Bin.

-spec sql_ident_lower(sql_tok()) -> binary().
sql_ident_lower(Tok) ->
    unicode:characters_to_binary(string:lowercase(unicode:characters_to_list(sql_ident_bin(Tok)))).

%% --- Projections parsing & duplicate/wildcard/type inference ---

-spec sql_parse_projections([sql_tok()], #{binary() => true}, place()) -> [sql_proj()].
sql_parse_projections(ProjToks, NullableAliases, At) ->
    Items = sql_split_top_commas(ProjToks, 0, [], []),
    {Projs, _Seen} = lists:foldl(fun(Item, {Acc, Seen}) ->
        case Item of
            [] -> fail(At, "empty projection item in SQL statement", []);
            _ ->
                Proj = sql_parse_one_proj(Item, NullableAliases, At),
                case maps:is_key(Proj.name, Seen) of
                    true ->
                        fail(element(2, hd(Item)), "duplicate SQL projection column '~ts'; use AS alias to disambiguate", [atom(Proj.name)]);
                    false ->
                        {[Proj | Acc], Seen#{Proj.name => true}}
                end
        end
    end, {[], #{}}, Items),
    lists:reverse(Projs).

-spec sql_split_top_commas([sql_tok()], non_neg_integer(), [sql_tok()], [[sql_tok()]]) -> [[sql_tok()]].
sql_split_top_commas([], _D, Cur, Acc) ->
    lists:reverse(Cur === [] ? Acc : [lists:reverse(Cur) | Acc]);
sql_split_top_commas([{punct, _, lparen} = T | Rest], D, Cur, Acc) ->
    sql_split_top_commas(Rest, D + 1, [T | Cur], Acc);
sql_split_top_commas([{punct, _, rparen} = T | Rest], D, Cur, Acc) when D > 0 ->
    sql_split_top_commas(Rest, D - 1, [T | Cur], Acc);
sql_split_top_commas([{punct, _, comma} | Rest], 0, Cur, Acc) ->
    sql_split_top_commas(Rest, 0, [], [lists:reverse(Cur) | Acc]);
sql_split_top_commas([T | Rest], D, Cur, Acc) ->
    sql_split_top_commas(Rest, D, [T | Cur], Acc).

-spec sql_parse_one_proj([sql_tok()], #{binary() => true}, place()) -> sql_proj().
sql_parse_one_proj([{op, Pos, <<"*">>}], _NullAliases, _At) ->
    fail(Pos, "SELECT * is not allowed in typed -sql projections; list columns explicitly", []);
sql_parse_one_proj([_, {punct, _, dot}, {op, Pos, <<"*">>}], _NullAliases, _At) ->
    fail(Pos, "SELECT table.* is not allowed in typed -sql projections; list columns explicitly", []);
sql_parse_one_proj(Item, NullAliases, At) ->
    {ExprToks, OutNameBin} = sql_extract_proj_alias(Item, At),
    NameAtom = list_to_atom(string:lowercase(unicode:characters_to_list(OutNameBin))),
    {StaticType, Nullable} = sql_infer_proj_type(ExprToks, NullAliases),
    #{
        name => NameAtom,
        sql_name => OutNameBin,
        nullable => Nullable,
        static_type => StaticType
    }.

-spec sql_extract_proj_alias([sql_tok()], place()) -> {[sql_tok()], binary()}.
sql_extract_proj_alias(Item, _At) ->
    Rev = lists:reverse(Item),
    case Rev of
        [AliasTok, {word, _, <<"AS">>, _} | RestRev] when (element(1, AliasTok) === word orelse element(1, AliasTok) === qident), RestRev !== [] ->
            {lists:reverse(RestRev), sql_ident_bin(AliasTok)};
        [{word, _, _, Orig}] ->
            {Item, Orig};
        [{qident, _, Bin}] ->
            {Item, Bin};
        [ColTok, {punct, _, dot}, _TblTok] when element(1, ColTok) === word; element(1, ColTok) === qident ->
            {Item, sql_ident_bin(ColTok)};
        _ ->
            fail(element(2, hd(Item)), "SQL projection expression requires an explicit AS alias", [])
    end.

-spec sql_infer_proj_type([sql_tok()], #{binary() => true}) -> {pending | integer | non_neg_integer | float | string | binary | boolean | null, true | false | unknown}.
sql_infer_proj_type([{word, _, <<"COUNT">>, _}, {punct, _, lparen} | _], _) ->
    {non_neg_integer, false};
sql_infer_proj_type([{int, _, _}], _) ->
    {integer, false};
sql_infer_proj_type([{op, _, <<"-">>}, {int, _, _}], _) ->
    {integer, false};
sql_infer_proj_type([{float, _, _}], _) ->
    {float, false};
sql_infer_proj_type([{str, _, _}], _) ->
    {string, false};
sql_infer_proj_type([{word, _, Kw, _}], _) when Kw === <<"TRUE">>; Kw === <<"FALSE">> ->
    {boolean, false};
sql_infer_proj_type([{word, _, <<"NULL">>, _}], _) ->
    {null, true};
sql_infer_proj_type([{word, _, <<"CAST">>, _}, {punct, _, lparen} | Rest], _) ->
    case lists:reverse(Rest) of
        [{punct, _, rparen}, {word, _, TypeKw, _}, {word, _, <<"AS">>, _} | _] ->
            {sql_cast_type(TypeKw), unknown};
        _ ->
            {pending, unknown}
    end;
sql_infer_proj_type([TblTok, {punct, _, dot}, _ColTok], NullAliases) when element(1, TblTok) === word; element(1, TblTok) === qident ->
    TblLower = sql_ident_lower(TblTok),
    case maps:is_key(TblLower, NullAliases) of
        true -> {pending, true};
        false -> {pending, unknown}
    end;
sql_infer_proj_type(_, _) ->
    {pending, unknown}.

-spec sql_cast_type(binary()) -> pending | integer | float | string | binary | boolean.
sql_cast_type(<<"INTEGER">>) -> integer;
sql_cast_type(<<"INT">>) -> integer;
sql_cast_type(<<"BIGINT">>) -> integer;
sql_cast_type(<<"SMALLINT">>) -> integer;
sql_cast_type(<<"REAL">>) -> float;
sql_cast_type(<<"FLOAT">>) -> float;
sql_cast_type(<<"DOUBLE">>) -> float;
sql_cast_type(<<"TEXT">>) -> string;
sql_cast_type(<<"VARCHAR">>) -> string;
sql_cast_type(<<"CHAR">>) -> string;
sql_cast_type(<<"BLOB">>) -> binary;
sql_cast_type(<<"BOOLEAN">>) -> boolean;
sql_cast_type(<<"BOOL">>) -> boolean;
sql_cast_type(_) -> pending.

%% --- Reconstruct safe SQL parts + ordered param list ---

-spec sql_build_parts_and_params([sql_tok()]) -> {[sql_part()], [atom()]}.
sql_build_parts_and_params(Toks) ->
    {PartsRev, CurBuf, ParamsRev} = sql_build_parts_loop(Toks, none, [], [], []),
    Parts = case CurBuf of
        [] -> lists:reverse(PartsRev);
        _ -> lists:reverse([iolist_to_binary(lists:reverse(CurBuf)) | PartsRev])
    end,
    {Parts, sql_unique_order(lists:reverse(ParamsRev), #{}, [])}.

-spec sql_unique_order([atom()], #{atom() => true}, [atom()]) -> [atom()].
sql_unique_order([], _Seen, Acc) -> lists:reverse(Acc);
sql_unique_order([P | Rest], Seen, Acc) ->
    case maps:is_key(P, Seen) of
        true -> sql_unique_order(Rest, Seen, Acc);
        false -> sql_unique_order(Rest, Seen#{P => true}, [P | Acc])
    end.

-spec sql_build_parts_loop([sql_tok()], atom(), [binary()], [sql_part()], [atom()]) -> {[sql_part()], [binary()], [atom()]}.
sql_build_parts_loop([], _PrevKind, CurBuf, Parts, Params) ->
    {Parts, CurBuf, Params};
sql_build_parts_loop([{param, _, ParamAtom, _} | Rest], PrevKind, CurBuf, Parts, Params) ->
    Sep = sql_needs_space(PrevKind, param) ? [<<" ">>] : [],
    Buf1 = Sep ++ CurBuf,
    Parts1 = case Buf1 of
        [] -> [{param, ParamAtom} | Parts];
        _ -> [{param, ParamAtom}, iolist_to_binary(lists:reverse(Buf1)) | Parts]
    end,
    sql_build_parts_loop(Rest, param, [], Parts1, [ParamAtom | Params]);
sql_build_parts_loop([Tok | Rest], PrevKind, CurBuf, Parts, Params) ->
    {Kind, TextBin} = sql_tok_render(Tok),
    Sep = sql_needs_space(PrevKind, Kind) ? [<<" ">>] : [],
    sql_build_parts_loop(Rest, Kind, [TextBin | Sep ++ CurBuf], Parts, Params).

-spec sql_tok_render(sql_tok()) -> {atom(), binary()}.
sql_tok_render({word, _, _, Orig}) -> {word, Orig};
sql_tok_render({qident, _, Bin}) ->
    Esc = binary:replace(Bin, <<"\"">>, <<"\"\"">>, [global]),
    {qident, <<"\"", Esc/binary, "\"">>};
sql_tok_render({str, _, Bin}) ->
    Esc = binary:replace(Bin, <<"'">>, <<"''">>, [global]),
    {str, <<"'", Esc/binary, "'">>};
sql_tok_render({int, _, Bin}) -> {num, Bin};
sql_tok_render({float, _, Bin}) -> {num, Bin};
sql_tok_render({op, _, Bin}) -> {op, Bin};
sql_tok_render({punct, _, lparen}) -> {lparen, <<"(">>};
sql_tok_render({punct, _, rparen}) -> {rparen, <<")">>};
sql_tok_render({punct, _, comma}) -> {comma, <<",">>};
sql_tok_render({punct, _, dot}) -> {dot, <<".">>};
sql_tok_render({punct, _, semi}) -> {semi, <<";">>}.

-spec sql_needs_space(atom(), atom()) -> boolean().
sql_needs_space(none, _) -> false;
sql_needs_space(_, dot) -> false;
sql_needs_space(dot, _) -> false;
sql_needs_space(lparen, _) -> false;
sql_needs_space(_, rparen) -> false;
sql_needs_space(_, comma) -> false;
sql_needs_space(word, lparen) -> false;
sql_needs_space(_, _) -> true.

%% --- Emit derived -type, -spec, descriptor function/0, and -kylix_sql metadata ---

-spec sql_emit_forms(atom(), atom(), sql_mode(), atom(), sql_parsed(), #{{atom(), arity()} => true},
    #{atom() => #{fields := [atom()], required := [atom()], types := #{atom() => erlang:string()}}},
    place(), erlang:string()) -> {[[element()]], [[element()]]}.
sql_emit_forms(ModName, Name, Mode, TargetRec, Parsed, ExistingTypes, Records, {Line, Col} = At, FileStr) ->
    NameStr = str(atom(Name)),
    Fingerprint = sql_fingerprint(ModName, Name, Mode, TargetRec, Parsed),
    ParamsTypeStr = sql_params_type_str(Parsed.params),
    {TypeForms, SpecRetStr} = case Mode of
        map ->
            RowFields = lists:join(", ", [sql_proj_type_field(P) || P <- Parsed.projections]),
            TypeText = str(["-type ", NameStr, "() :: #{", RowFields, "}. "]),
            {parse_synth_form(TypeText, At), str(["kylix_db:sql_query(", NameStr, "(), ", ParamsTypeStr, ")"])};
        record ->
            RecStr = str(atom(TargetRec)),
            AliasForms = case maps:is_key({Name, 0}, ExistingTypes) of
                true -> [];
                false -> parse_synth_form(str(["-type ", NameStr, "() :: #", RecStr, "{}. "]), At)
            end,
            {AliasForms, str(["kylix_db:sql_query(#", RecStr, "{}, ", ParamsTypeStr, ")"])};
        command ->
            {[], str(["kylix_db:sql_command(", ParamsTypeStr, ")"])}
    end,
    RecFieldsInfo = case Mode of
        record ->
            #{fields := RFs, types := RTs} = maps:get(TargetRec, Records),
            #{fields => RFs, types => #{K => unicode:characters_to_binary(V) || {K, V} <- maps:to_list(RTs)}};
        _ -> none
    end,
    DescTerm = #{
        '__type__' => kylix_sql_descriptor,
        id => {ModName, Name, Fingerprint},
        module => ModName,
        name => Name,
        kind => Parsed.kind,
        effect => Parsed.effect,
        result_mode => Mode,
        target_record => TargetRec,
        record_info => RecFieldsInfo,
        has_returning => Parsed.has_returning,
        projections => Parsed.projections,
        params => Parsed.params,
        tables => Parsed.tables,
        sql_parts => Parsed.sql_parts,
        span => #{file => unicode:characters_to_binary(FileStr), line => Line, column => Col}
    },
    SpecText = str(["-spec ", NameStr, "() -> ", SpecRetStr, ".\n"]),
    FunText = case Mode of
        record ->
            BuilderText = sql_record_builder_text(TargetRec, Parsed.projections),
            str([NameStr, "() -> maps:put(record_builder, ", BuilderText, ", ", io_lib:format("~0tp", [DescTerm]), ").\n"]);
        _ ->
            str([NameStr, "() -> ", io_lib:format("~0tp", [DescTerm]), ".\n"])
    end,
    AttrText = str(["-kylix_sql(", io_lib:format("~0tp", [DescTerm]), ").\n"]),
    {TypeForms ++ parse_synth_form(AttrText, At), parse_synth_form(SpecText, At) ++ parse_synth_form(FunText, At)}.

-spec sql_record_builder_text(atom(), [sql_proj()]) -> erlang:string().
sql_record_builder_text(RecName, Projections) ->
    Indexed = lists:enumerate(Projections),
    PatFields = lists:join(", ", [str([atom(P.name), " := __SqlV", integer_to_list(I)]) || {I, P} <- Indexed]),
    RecFields = lists:join(", ", [str([atom(P.name), " = __SqlV", integer_to_list(I)]) || {I, P} <- Indexed]),
    str(["fun(#{", PatFields, "}) -> #", atom(RecName), "{", RecFields, "} end"]).

-spec sql_proj_type_field(sql_proj()) -> erlang:string().
sql_proj_type_field(#{name := Name, static_type := ST, nullable := Null}) ->
    Base = case ST of
        integer -> "integer()";
        non_neg_integer -> "non_neg_integer()";
        float -> "float()";
        string -> "unicode:unicode_binary()";
        binary -> "binary()";
        boolean -> "boolean()";
        null -> "null";
        pending -> "kylix_db:sql_value()"
    end,
    Final = case {ST, Null} of
        {pending, _} -> Base;
        {null, _} -> Base;
        {_, true} -> Base ++ " | null";
        _ -> Base
    end,
    str([atom(Name), " := ", Final]).

-spec sql_params_type_str([atom()]) -> erlang:string().
sql_params_type_str([]) -> "#{}";
sql_params_type_str(Params) ->
    Fields = lists:join(", ", [str([atom(P), " := kylix_db:sql_param()"]) || P <- Params]),
    str(["#{", Fields, "}"]).

-spec sql_fingerprint(atom(), atom(), sql_mode(), atom(), sql_parsed()) -> binary().
sql_fingerprint(ModName, Name, Mode, TargetRec, Parsed) ->
    Payload = term_to_binary({ModName, Name, Mode, TargetRec, Parsed.kind, Parsed.projections, Parsed.params, Parsed.sql_parts}),
    Hash = erlang:phash2(Payload, 1 bsl 32),
    iolist_to_binary(io_lib:format("~8.16.0b", [Hash])).

-spec collect_sql_facts([[element()]]) -> {[sql_fact()], [error_fact()]}.
collect_sql_facts(Forms) ->
    {SqlsRev, ErrsRev} = lists:foldl(fun(Form, {SAcc, EAcc}) ->
        case sql_no_space(Form) of
            [{'-', _}, {atom, _, kylix_sql_err}, {group, {'(', _}, Inside, _}, {dot, _}] ->
                {EL, EC, Msg} = sql_extract_err(Inside),
                {SAcc, [#{line => EL, column => EC, message => Msg} | EAcc]};
            [{'-', _}, {atom, _, kylix_sql_raw}, {group, {'(', _}, Inside, _}, {dot, _}] ->
                {Name, Mode, TargetRec, Line, Col, SqlStr} = sql_extract_raw(Inside),
                try
                    Tokens = sql_lex(SqlStr, Line, Col),
                    Parsed = sql_parse(Tokens, Mode, {Line, Col}),
                    Fact = #{
                        name => Name,
                        kind => Parsed.kind,
                        effect => Parsed.effect,
                        result_mode => Mode,
                        target_record => TargetRec,
                        has_returning => Parsed.has_returning,
                        projections => Parsed.projections,
                        params => Parsed.params,
                        tables => Parsed.tables,
                        line => Line,
                        column => Col
                    },
                    {[Fact | SAcc], EAcc}
                catch throw:{?MODULE, {EL, EC}, Code, EWhy} ->
                    {SAcc, [error_fact(EL, EC, Code, str(EWhy)) | EAcc]}
                end;
            _ ->
                {SAcc, EAcc}
        end
    end, {[], []}, Forms),
    {lists:reverse(SqlsRev), lists:reverse(ErrsRev)}.
