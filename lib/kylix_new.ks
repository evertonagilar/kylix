%% Kylix CLI scaffolding: `kylix new <name> [--template=cli|web] [--dir <path>]` (RFC #184).
%%
%% Generates projects in the Kylix Standard Project Layout (#183) using pure .ks,
%% deterministic UTF-8 output, zero network calls, and atomic non-overwriting creation.
-module(kylix_new).

-export([run/1, create/3, usage/0]).

-spec usage() -> string().
usage() ->
    "usage: kylix new <name> [--template=cli|web] [--dir <path>]\n"
    "\n"
    "Templates:\n"
    "  cli   Minimal CLI application in src/main/kylix/ (default)\n"
    "  web   Web application with Kylix Flash, Jinja templates, static assets and Kylix Config\n"
    "\n"
    "Options:\n"
    "  --template=Name, --template Name   Select template (cli or web)\n"
    "  --dir Path                         Parent directory where <name> will be created (default: .)\n"
    "  --help, -h                         Show this help\n".

-spec run([string()]) -> {made, [iodata()]} | {error, iodata()}.
run([]) -> {error, usage()};
run(["--help"]) -> {made, [usage()]};
run(["-h"]) -> {made, [usage()]};
run(Args) ->
    case parse_args(Args, none, cli, ".") of
        {help} -> {made, [usage()]};
        {error, Msg} -> {error, Msg};
        {ok, Name, Template, BaseDir} -> create(Name, Template, BaseDir)
    end.

-spec parse_args([string()], string() | none, atom(), string()) ->
    {ok, string(), atom(), string()} | {help} | {error, iodata()}.
parse_args([], none, _, _) ->
    {error, ~f"missing project name\n{{usage()}}"};
parse_args([], Name, Template, BaseDir) ->
    {ok, Name, Template, BaseDir};
parse_args(["--help" | _], _, _, _) -> {help};
parse_args(["-h" | _], _, _, _) -> {help};
parse_args([<<"--template=", T/binary>> | Rest], Name, _, BaseDir) ->
    case parse_template(T) of
        {ok, Tpl} -> parse_args(Rest, Name, Tpl, BaseDir);
        {error, Msg} -> {error, Msg}
    end;
parse_args(["--template", T | Rest], Name, _, BaseDir) ->
    case parse_template(T) of
        {ok, Tpl} -> parse_args(Rest, Name, Tpl, BaseDir);
        {error, Msg} -> {error, Msg}
    end;
parse_args(["--template"], _, _, _) ->
    {error, "missing value for --template (expected cli or web)"};
parse_args([<<"--dir=", D/binary>> | Rest], Name, Tpl, _) ->
    case byte_size(D) =:= 0 of
        true -> {error, "empty path for --dir"};
        false -> parse_args(Rest, Name, Tpl, D)
    end;
parse_args(["--dir", D | Rest], Name, Tpl, _) ->
    case byte_size(D) =:= 0 of
        true -> {error, "empty path for --dir"};
        false -> parse_args(Rest, Name, Tpl, D)
    end;
parse_args(["--dir"], _, _, _) ->
    {error, "missing value for --dir"};
parse_args([<<"-", _/binary>> = Bad | _], _, _, _) ->
    {error, ~f"unknown option {{Bad}}\n{{usage()}}"};
parse_args([Arg | Rest], none, Tpl, BaseDir) ->
    parse_args(Rest, Arg, Tpl, BaseDir);
parse_args([Extra | _], _Name, _, _) ->
    {error, ~f"unexpected argument {{Extra}}\n{{usage()}}"}.

-spec parse_template(string()) -> {ok, cli | web} | {error, iodata()}.
parse_template("cli") -> {ok, cli};
parse_template("web") -> {ok, web};
parse_template(Other) -> {error, ~f"unknown template '{{Other}}': available templates are cli, web"}.

-spec create(string(), cli | web, string()) -> {made, [iodata()]} | {error, iodata()}.
create(Name, Template, BaseDir) ->
    case validate_name(Name) of
        {error, Msg} -> {error, Msg};
        ok ->
            BaseList = unicode:characters_to_list(BaseDir),
            NameList = unicode:characters_to_list(Name),
            Dest = filename:join(BaseList, NameList),
            case filelib:is_file(Dest) of
                true ->
                    {error, ~f"destination '{{Dest}}' already exists: refusing to overwrite"};
                false ->
                    Files = template_files(Name, Template),
                    write_atomic(Dest, Files)
            end
    end.

-spec validate_name(string()) -> ok | {error, iodata()}.
validate_name(<<>>) ->
    {error, "project name cannot be empty"};
validate_name(Name) ->
    case is_valid_module_name(Name) of
        false ->
            {error, ~f"invalid project name '{{Name}}': must match [a-z][a-z0-9_]* (valid Kylix/Erlang module name)"};
        true ->
            case is_reserved_name(Name) of
                true -> {error, ~f"invalid project name '{{Name}}': reserved Erlang/Kylix name"};
                false -> ok
            end
    end.

-spec is_valid_module_name(binary()) -> boolean().
is_valid_module_name(<<C, Rest/binary>>) when C >= $a, C =< $z ->
    is_valid_mod_rest(Rest);
is_valid_module_name(_) -> false.

-spec is_valid_mod_rest(binary()) -> boolean().
is_valid_mod_rest(<<>>) -> true;
is_valid_mod_rest(<<C, Rest/binary>>) when (C >= $a andalso C =< $z) orelse (C >= $0 andalso C =< $9) orelse C =:= $_ ->
    is_valid_mod_rest(Rest);
is_valid_mod_rest(_) -> false.

-spec is_reserved_name(binary()) -> boolean().
is_reserved_name(Name) ->
    Name in ["erlang", "kernel", "stdlib", "kylix", "init", "code", "file", "lists", "maps", "io",
             "after", "and", "andalso", "band", "begin", "bnot", "bor", "bsl", "bsr", "bxor",
             "case", "catch", "cond", "div", "end", "fun", "if", "let", "not", "of", "or",
             "orelse", "receive", "rem", "try", "when", "xor"].

%% Stage into a sibling temporary directory and rename atomically into Dest.
-spec write_atomic(charlist(), [{charlist(), binary()}]) -> {made, [iodata()]} | {error, iodata()}.
write_atomic(Dest, Files) ->
    Parent = filename:dirname(Dest),
    case filelib:ensure_path(Parent) of
        {error, Reason} ->
            {error, ~f"{{Parent}}: {{file:format_error(Reason)}}"};
        ok ->
            Stage = filename:join(Parent, unicode:characters_to_list(~f".kylix-new-{{erlang:unique_integer([positive])}}")),
            try
                lists:foreach(fun({RelPath, Data}) ->
                    Full = filename:join(Stage, RelPath),
                    ok = filelib:ensure_dir(Full),
                    case file:write_file(Full, Data) of
                        ok -> ok;
                        {error, E} -> throw({write_failed, Full, E})
                    end
                end, Files),
                case file:rename(Stage, Dest) of
                    ok ->
                        Created = [unicode:characters_to_binary(filename:join(Dest, Rel)) || {Rel, _} <- Files],
                        {made, Created};
                    {error, E} ->
                        file:del_dir_r(Stage),
                        {error, ~f"{{Dest}}: {{file:format_error(E)}}"}
                end
            catch
                throw:{write_failed, Path, Err} ->
                    file:del_dir_r(Stage),
                    {error, ~f"{{Path}}: {{file:format_error(Err)}}"}
            end
    end.

-spec template_files(string(), cli | web) -> [{charlist(), binary()}].
template_files(Name, cli) ->
    Mod = unicode:characters_to_list(Name),
    [
        {filename:join([~s"src", ~s"main", ~s"kylix", Mod ++ ~s".ks"]), cli_main_ks(Name)},
        {filename:join([~s"src", ~s"main", ~s"kylix", Mod ++ ~s".app.src"]), app_src(Name, "Kylix CLI application")},
        {filename:join([~s"src", ~s"test", ~s"kylix", Mod ++ ~s"_test.ks"]), cli_test_ks(Name)},
        {~s".gitignore", gitignore_content()},
        {~s"README.md", cli_readme(Name)}
    ];
template_files(Name, web) ->
    Mod = unicode:characters_to_list(Name),
    [
        {filename:join([~s"src", ~s"main", ~s"kylix", Mod ++ ~s".ks"]), web_main_ks(Name)},
        {filename:join([~s"src", ~s"main", ~s"kylix", Mod ++ ~s".app.src"]), app_src(Name, "Kylix Web application")},
        {filename:join([~s"src", ~s"main", ~s"resources", ~s"application.yaml"]), web_app_yaml(Name)},
        {filename:join([~s"src", ~s"main", ~s"resources", ~s"templates", ~s"index.html"]), web_index_html(Name)},
        {filename:join([~s"src", ~s"main", ~s"resources", ~s"static", ~s"style.css"]), web_style_css()},
        {filename:join([~s"src", ~s"test", ~s"kylix", Mod ++ ~s"_test.ks"]), web_test_ks(Name)},
        {~s"env.example.yaml", web_env_example(Name)},
        {~s".gitignore", gitignore_content()},
        {~s"README.md", web_readme(Name)}
    ].

-spec app_src(string(), string()) -> binary().
app_src(Name, Desc) ->
    iolist_to_binary([
        "{application, ", Name, ", [\n",
        "    {description, \"", Desc, "\"},\n",
        "    {vsn, \"0.1.0\"},\n",
        "    {registered, []},\n",
        "    {applications, [kernel, stdlib, kylix]},\n",
        "    {modules, []}\n",
        "]}.\n"
    ]).

-spec gitignore_content() -> binary().
gitignore_content() ->
    "build/\n"
    "*.beam\n"
    "erl_crash.dump\n"
    "env.local.yaml\n"
    "*.db\n".

-spec cli_main_ks(string()) -> binary().
cli_main_ks(Name) ->
    iolist_to_binary([
        "-module(", Name, ").\n\n",
        "-export([main/1, greet/1]).\n\n",
        "-spec greet(string()) -> string().\n",
        "greet(Target) ->\n",
        "    ~f\"Hello from ", Name, ", {{Target}}!\".\n\n",
        "-spec main([charlist()]) -> ok.\n",
        "main([]) ->\n",
        "    io:format(\"~ts~n\", [greet(\"world\")]);\n",
        "main([Target | _]) ->\n",
        "    io:format(\"~ts~n\", [greet(unicode:characters_to_binary(Target))]).\n"
    ]).

-spec cli_test_ks(string()) -> binary().
cli_test_ks(Name) ->
    iolist_to_binary([
        "-module(", Name, "_test).\n\n",
        "-export([run/0]).\n\n",
        "-spec run() -> ok.\n",
        "run() ->\n",
        "    \"Hello from ", Name, ", world!\" = ", Name, ":greet(\"world\"),\n",
        "    ok.\n"
    ]).

-spec cli_readme(string()) -> binary().
cli_readme(Name) ->
    iolist_to_binary([
        "# ", Name, "\n\n",
        "Kylix CLI project using the standard project layout.\n\n",
        "## Build and run\n\n",
        "```sh\n",
        "kylix build\n",
        "./build/", Name, "\n",
        "./build/", Name, " Kylix\n",
        "```\n"
    ]).

-spec web_main_ks(string()) -> binary().
web_main_ks(Name) ->
    iolist_to_binary([
        "-module(", Name, ").\n\n",
        "-export([main/1, index/1, health/1]).\n\n",
        "-type port_num() :: integer() where Value in 1..65535.\n\n",
        "-type server_cfg :: #{\n",
        "    host := string { setter(_, V) -> V.trim() },\n",
        "    port := port_num\n",
        "}.\n\n",
        "-type app_cfg :: #{\n",
        "    application := #{name := string},\n",
        "    server := server_cfg\n",
        "}.\n\n",
        "-route({\"/\", [get], index}).\n",
        "-route({\"/health\", [get], health}).\n\n",
        "-spec index(kylix_request:request()) -> kylix_flash:content().\n",
        "index(_Req) ->\n",
        "    kylix_flash:render(\"index.html\", #{title => \"", Name, "\"}).\n\n",
        "-spec health(kylix_request:request()) -> kylix_flash:content().\n",
        "health(_Req) ->\n",
        "    {json, #{status => \"ok\", app => \"", Name, "\"}}.\n\n",
        "-spec main([charlist()]) -> ok.\n",
        "main(Args) ->\n",
        "    Config = kylix_config:load(", Name, ", #{args => Args}) as app_cfg(),\n",
        "    Host = Config.server.host,\n",
        "    Port = Config.server.port,\n",
        "    io:format(\"", Name, " listening on http://~ts:~w~n\", [Host, Port]),\n",
        "    {ok, _} = kylix_flash:run(", Name, ", #{port => Port}),\n",
        "    receive stop -> ok end.\n"
    ]).

-spec web_app_yaml(string()) -> binary().
web_app_yaml(Name) ->
    Upper = string:uppercase(Name),
    iolist_to_binary([
        "application:\n",
        "  name: \"", Name, "\"\n",
        "server:\n",
        "  host: \"${", Upper, "_HOST:127.0.0.1}\"\n",
        "  port: \"${", Upper, "_PORT:8080}\"\n"
    ]).

-spec web_index_html(string()) -> binary().
web_index_html(Name) ->
    iolist_to_binary([
        "<!doctype html>\n",
        "<html lang=\"en\">\n",
        "<head>\n",
        "  <meta charset=\"utf-8\">\n",
        "  <title>{{ title }}</title>\n",
        "  <link rel=\"stylesheet\" href=\"/static/style.css\">\n",
        "</head>\n",
        "<body>\n",
        "  <main>\n",
        "    <h1>Welcome to {{ title }}</h1>\n",
        "    <p>Running on Kylix (", Name, ") with standard project layout.</p>\n",
        "  </main>\n",
        "</body>\n",
        "</html>\n"
    ]).

-spec web_style_css() -> binary().
web_style_css() ->
    "body { font-family: system-ui, sans-serif; margin: 2rem; color: #1f2937; }\n"
    "main { max-width: 42rem; margin: 0 auto; }\n".

-spec web_test_ks(string()) -> binary().
web_test_ks(Name) ->
    iolist_to_binary([
        "-module(", Name, "_test).\n\n",
        "-export([run/0]).\n\n",
        "-spec run() -> ok.\n",
        "run() ->\n",
        "    {json, #{status := \"ok\"}} = ", Name, ":health(#{}),\n",
        "    ok.\n"
    ]).

-spec web_env_example(string()) -> binary().
web_env_example(Name) ->
    Upper = string:uppercase(Name),
    iolist_to_binary([
        "# Example local environment overrides (copy to env.local.yaml, do not commit secrets)\n",
        Upper, "_HOST: \"127.0.0.1\"\n",
        Upper, "_PORT: \"8080\"\n"
    ]).

-spec web_readme(string()) -> binary().
web_readme(Name) ->
    iolist_to_binary([
        "# ", Name, "\n\n",
        "Kylix Web project using the standard project layout, Kylix Flash, Jinja templates, and Kylix Config.\n\n",
        "## Build and run\n\n",
        "```sh\n",
        "kylix build\n",
        "./build/", Name, "\n",
        "# Open http://127.0.0.1:8080\n",
        "```\n\n",
        "With an optional envfile:\n\n",
        "```sh\n",
        "./build/", Name, " --envfile=env.example.yaml\n",
        "```\n"
    ]).
