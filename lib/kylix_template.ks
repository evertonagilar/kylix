%% Texts with holes. Two kinds:
%%   templates in the language of Jinja 3.1: "Hello {{ name }}, {% for i in items %}{{ i }}{% endfor %}";
%%   names with a dollar, as in the configuration of nginx: "$scheme://${host}/".
%% See docs/TEMPLATES.md. The language is in kylix_jinja, and its values in kylix_jinja_run.
-module(kylix_template).
-export_type([values/0, options/0, files/0, error/0]).
-export([render/2, render/3, prepare/1, prepare/2, compile/2, compile/3, load/2, load/3, files/1, vars/2, format/1]).

%% What a template shows: #{title => ~"Devices"}. The keys may be texts too.
-type value() :: binary() | charlist() | number() | boolean() | atom() | [value()] | #{atom() | binary() => value()} | tuple() | function().
-type values() :: #{atom() | binary() => value()}.
%% autoescape: every value is escaped for HTML. by_name: only in the templates whose name ends with .html, .htm, .xml or .svg.
%% The others are the ones of Jinja; filters and tests of the program are #{~"money" => {Module, Function}}.
-type options() :: #{autoescape => boolean() | by_name, trim_blocks => boolean(), lstrip_blocks => boolean(), keep_trailing_newline => boolean(),
    filters => #{binary() => {module(), atom()}}, tests => #{binary() => {module(), atom()}}}.
%% Templates that use each other, by name: #{~"base.html" => Text, ~"partials/menu.html" => Text}.
-type files() :: #{binary() => unicode:chardata()}.
%% As in kylix_grammar:format/2, with the name of the template in file
-type error() :: #{line := pos_integer(), column := pos_integer(), message := binary(), source := charlist(), file => binary(), expected => [binary()], found => binary()}.

grammar
vars     <- (dollar / var / <[^$]+>)* ;
dollar   <- "$$" => "$" ;
var      <- "$" At:@ Name:("{" name "}" / name) => {var, At, Name} ;
name "a name" <- <[a-zA-Z_] [a-zA-Z0-9_]*> ;
end.

%% The page of a text. What is wrong in the text is an {error, _}; what goes wrong with the values is an
%% exception {template, Class, Why}, as {template, 'UndefinedError', <<"'x' is undefined">>}.
-spec render(unicode:chardata(), values(), options()) -> {ok, iodata()} | {error, error()}.
render(Text, Values, Options ?= #{}) ->
    maybe
        {ok, Render} ?= prepare(Text, Options),
        {ok, Render(Values)}
    end.

%% The text is read once, and there is no module nor need of the compiler. That of load/2 is faster.
%% With many templates the function takes the name of one: Render(~"page.html", Values).
-spec prepare(unicode:chardata(), options()) -> {ok, (values) -> iodata} | {error, error()}; (files(), options()) -> {ok, (binary, values) -> iodata} | {error, error()}.
prepare(Given, Options ?= #{}) ->
    maybe
        {ok, Codes} ?= codes(Given, Options),
        Templates = #{Name => value(erl_eval:expr(Code, #{})) || {Name, Code} <- Codes},
        Load = (Name -> maps:get(Name, Templates, none)),
        {ok, is_map(Given) ? ((Name, Values) -> kylix_jinja_run:render(Load, Name, Values, #{})) : (Values -> kylix_jinja_run:render(Load, "", Values, #{}))}
    end.

-spec value({value, V, map()}) -> V when V :: term().
value({value, V, _}) -> V.

%% A module with all the templates: render(Name, Values), or render(Name, Values, Globals) with the names that
%% every template sees; names(); and template(Name), for kylix_jinja_run. An error while a page is made has the
%% name of the template and the line in its stack.
-spec compile(module(), files(), options()) -> {ok, module(), Beam :: binary()} | {error, error()}.
compile(Module, Files, Options ?= #{}) ->
    maybe
        {ok, Codes} ?= codes(Files, Options),
        Numbered = lists:enumerate(Codes),
        Function = (N -> list_to_atom(unicode:characters_to_list(["template_", integer_to_list(N)]))),
        Text = (B -> erl_parse:abstract(B)),
        Call = ((M, F, As) -> {call, 1, {remote, 1, {atom, 1, M}, {atom, 1, F}}, As}),
        Var = (N -> {var, 1, N}),
        Forms = [{attribute, 1, module, Module}, {attribute, 1, export, [{render, 2}, {render, 3}, {names, 0}, {template, 1}]},
            {function, 1, render, 2, [{clause, 1, [Var('N'), Var('V')], [], [{call, 1, {atom, 1, render}, [Var('N'), Var('V'), {map, 1, []}]}]}]},
            {function, 1, render, 3, [{clause, 1, [Var('N'), Var('V'), Var('G')], [], [Call(kylix_jinja_run, render, [{'fun', 1, {function, template, 1}}, Var('N'), Var('V'), Var('G')])]}]},
            {function, 1, names, 0, [{clause, 1, [], [], [erl_parse:abstract([Name || {Name, _} <- Codes])]}]},
            {function, 1, template, 1, [{clause, 1, [Text(Name)], [], [{call, 1, {atom, 1, Function(N)}, []}]} || {N, {Name, _}} <- Numbered] ++ [{clause, 1, [Var('_')], [], [{atom, 1, none}]}]}
            | lists:append([[{attribute, 1, file, {unicode:characters_to_list(Name), 1}}, {function, 1, Function(N), 0, [{clause, 1, [], [], [Code]}]}] || {N, {Name, Code}} <- Numbered])],
        {ok, Module, Beam} = compile:forms(Forms, []),
        {ok, Module, Beam}
    end.

-spec load(module(), files(), options()) -> ok | {error, error()}.
load(Module, Files, Options ?= #{}) ->
    maybe
        {ok, Module, Beam} ?= compile(Module, Files, Options),
        code:purge(Module),
        {module, Module} = code:load_binary(Module, atom_to_list(Module), Beam),
        ok
    end.

%% The templates of a folder and of the ones inside it. The name is the path: partials/menu.html. A file whose
%% name begins with a point is not a template, and neither is what a link shows from out of the folder.
-spec files(file:name_all()) -> files().
files(Dir) -> #{Name => read(filename:join(Dir, Name)) || Name <- names(unicode:characters_to_binary(Dir), "")}.

-spec names(binary(), binary()) -> [binary()].
names(Dir, Inside) ->
    Found = case file:list_dir(filename:join(Dir, Inside)) of {ok, Fs} -> Fs; {error, Why} -> error({template, 'TemplateNotFound', ~f"{{Dir}}: {{file:format_error(Why)}}"}) end,
    [Name || File <- lists:sort(Found), hd(File) !== $., Path <- [Inside === "" ? unicode:characters_to_binary(File) : <<Inside/binary, "/", (unicode:characters_to_binary(File))/binary>>],
        Name <- case file:read_link_info(filename:join(Dir, Path)) of
            {ok, Info} when element(3, Info) === directory -> names(Dir, Path);
            {ok, Info} when element(3, Info) === regular -> [Path];
            _ -> []
        end].

-spec read(file:name_all()) -> binary().
read(File) -> {ok, Text} = file:read_file(File), Text.

%% An error for people, with the place in the template
-spec format(error()) -> binary().
format(Error) -> kylix_grammar:format(Error?.file ?? "template", Error).

%% The code of each template, from the first that is wrong the error
-spec codes(files() | unicode:chardata(), options()) -> {ok, [{binary(), tuple()}]} | {error, error()}.
codes(Files, Options) when is_map(Files) -> codes(lists:sort(maps:to_list(Files)), Options, []);
codes(Text, Options) -> codes([{"", Text}], Options, []).

-spec codes([{binary(), unicode:chardata()}], options(), [{binary(), tuple()}]) -> {ok, [{binary(), tuple()}]} | {error, error()}.
codes([{Name, Text} | Rest], Options, Done) ->
    Escapes = case Options?.autoescape ?? (Name === "" ? false : by_name) of
        by_name -> filename:extension(Name) in [".html", ".htm", ".xhtml", ".xml", ".svg"];
        Given -> Given
    end,
    case kylix_jinja:code(Name, Text, Options#{autoescape => Escapes}) of
        {ok, Code} -> codes(Rest, Options, [{Name, Code} | Done]);
        {error, Error} -> {error, Name === "" ? Error : Error#{file => Name}}
    end;
codes([], _, Done) -> {ok, lists:reverse(Done)}.

%% For a text with $names, all of them in Names.
-spec vars(unicode:chardata(), Names :: [binary()]) -> {ok, (#{binary() => iodata()}) -> iodata} | {error, error()}.
vars(Text, Names) ->
    maybe
        {ok, Parts} ?= parse(vars, Text),
        [] ?= [kylix_grammar:error_at(Text, At, ["there is no $", N]) || {var, At, N} <- Parts, N not in Names],
        {ok, case Parts of
            [] -> fun(_) -> "" end;
            [{var, _, N}] -> fun(#{N := V}) -> V end;
            [P] -> fun(_) -> P end;
            _ -> fun(Values) -> [case P of {var, _, N} -> Values[N]; _ -> P end || P <- Parts] end
        end}
    else
        [Error | _] -> {error, Error};
        Error -> Error
    end.

