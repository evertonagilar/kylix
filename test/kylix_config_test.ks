-module(kylix_config_test).

-export([run/0]).

%% Typed Properties + Refinements integration (#185 + #182)
-type port_num() :: integer() where Value in 1..65535.
-enum db_driver { sqlite, postgres }.
-enum log_level { debug, info, warn, error }.

-type server_config :: #{
    host := string {
        setter(_, V) -> V.trim()
    },
    port := port_num
}.

-type database_config :: #{
    driver := db_driver,
    path := string,
    busy_timeout => pos_integer
}.

-type application_config :: #{
    application := #{
        name := string,
        banner => string
    },
    server := server_config,
    database := database_config,
    logging := #{
        level := log_level
    }
}.

-spec run() -> ok.
run() ->
    Tests = [
        {"precedence_env_envfile_default", fun test_precedence_env_envfile_default/0},
        {"empty_string_is_present", fun test_empty_string_is_present/0},
        {"placeholders_urls_multi_and_escapes", fun test_placeholders_urls_multi_and_escapes/0},
        {"internal_property_refs_and_cycles", fun test_internal_property_refs_and_cycles/0},
        {"env_values_never_reparsed_as_yaml", fun test_env_values_never_reparsed_as_yaml/0},
        {"envfile_validation_and_cli_args", fun test_envfile_validation_and_cli_args/0},
        {"typed_properties_binding_and_fail_fast", fun test_typed_properties_binding_and_fail_fast/0},
        {"origins_and_secret_redaction", fun test_origins_and_secret_redaction/0},
        {"malformed_and_security_bounds", fun test_malformed_and_security_bounds/0}
    ],
    Results = [run_one(Name, F) || {Name, F} <- Tests],
    Passed = length([ok || ok <- Results]),
    Total = length(Tests),
    io:format("kylix_config_test: ~w of ~w passed~n", [Passed, Total]),
    case Passed =:= Total of
        true -> ok;
        false -> error({failed, Total - Passed})
    end.

-spec run_one(erlang:string(), fun(() -> ok)) -> ok | fail.
run_one(Name, F) ->
    try
        ok = F(),
        io:format("  ok ~ts~n", [Name]),
        ok
    catch
        C:R:St ->
            io:format("  FAIL ~ts: ~p:~p~n~p~n", [Name, C, R, St]),
            fail
    end.

%% 1. Precedence: process env > envfile > default
-spec test_precedence_env_envfile_default() -> ok.
test_precedence_env_envfile_default() ->
    Yaml = "server:\n"
           "  host: \"${KNOTE_HOST:127.0.0.1}\"\n"
           "  port: \"${KNOTE_PORT:8080}\"\n"
           "  mode: \"${KNOTE_MODE:prod}\"\n",
    EnvFilePath = write_tmp_envfile("KNOTE_PORT: \"9090\"\nKNOTE_HOST: \"0.0.0.0\"\n"),
    try
        %% Defaults only
        {ok, C0} = kylix_config:from_yaml(Yaml, #{env => #{}}),
        #{"server" := #{"host" := "127.0.0.1", "port" := "8080", "mode" := "prod"}} = C0,

        %% Envfile overrides defaults
        {ok, C1} = kylix_config:from_yaml(Yaml, #{env => #{}, envfile => EnvFilePath}),
        #{"server" := #{"host" := "0.0.0.0", "port" := "9090", "mode" := "prod"}} = C1,

        %% Process env overrides envfile
        {ok, C2} = kylix_config:from_yaml(Yaml, #{env => #{"KNOTE_PORT" => "7070"}, envfile => EnvFilePath}),
        #{"server" := #{"host" := "0.0.0.0", "port" := "7070", "mode" := "prod"}} = C2,
        ok
    after
        file:delete(unicode:characters_to_list(EnvFilePath))
    end.

%% 2. Empty string "" is PRESENT (never replaced by default or envfile)
-spec test_empty_string_is_present() -> ok.
test_empty_string_is_present() ->
    Yaml = "a: \"${EMPTY_VAR:fallback}\"\nb: \"${OPT:}\"\n",
    {ok, C1} = kylix_config:from_yaml(Yaml, #{env => #{"EMPTY_VAR" => ""}}),
    #{"a" := "", "b" := ""} = C1,
    ok.

%% 3. Multiple placeholders, ':' in defaults (URLs), nested defaults, escapes
-spec test_placeholders_urls_multi_and_escapes() -> ok.
test_placeholders_urls_multi_and_escapes() ->
    Yaml = "title: \"${APP_NAME:KNote} - ${ENV:local}\"\n"
           "url: \"${BASE_URL:https://localhost:8443/api}\"\n"
           "escaped1: '\\${LITERAL_VAR}'\n"
           "escaped2: \"$${ALSO_LITERAL}\"\n"
           "zip_code: \"${ZIP:00123}\"\n"
           "items:\n"
           "  - \"${ITEM1:alpha}\"\n"
           "  - \"${ITEM2:beta}\"\n",
    {ok, C} = kylix_config:from_yaml(Yaml, #{env => #{"ITEM2" => "gamma"}}),
    "KNote - local" = maps:get("title", C),
    "https://localhost:8443/api" = maps:get("url", C),
    "${LITERAL_VAR}" = maps:get("escaped1", C),
    "${ALSO_LITERAL}" = maps:get("escaped2", C),
    %% Leading zeros preserved as string
    "00123" = maps:get("zip_code", C),
    ["alpha", "gamma"] = maps:get("items", C),
    ok.

%% 4. Internal property references (${application.name}) and cycle detection
-spec test_internal_property_refs_and_cycles() -> ok.
test_internal_property_refs_and_cycles() ->
    Yaml = "application:\n"
           "  name: \"${APP_NAME:KNote}\"\n"
           "  banner: \"Welcome to ${application.name} (${ENV:dev})\"\n"
           "  fallback_ref: \"${missing.path:default_val}\"\n",
    {ok, C} = kylix_config:from_yaml(Yaml, #{env => #{"APP_NAME" => "KNotePro"}}),
    #{"application" := #{"name" := "KNotePro", "banner" := "Welcome to KNotePro (dev)", "fallback_ref" := "default_val"}} = C,

    %% Direct self-cycle
    Cycle1 = "a:\n  x: \"${a.x}\"\n",
    {error, {cyclic_reference, ["a", "x"], ["a", "x"]}} = kylix_config:from_yaml(Cycle1, #{env => #{}}),

    %% Indirect cycle a.x -> a.y -> a.x
    Cycle2 = "a:\n  x: \"${a.y}\"\n  y: \"${a.x}\"\n",
    {error, {cyclic_reference, _, _}} = kylix_config:from_yaml(Cycle2, #{env => #{}}),

    %% Missing internal ref without default
    MissingRef = "a:\n  x: \"${does.not.exist}\"\n",
    {error, {missing_property_ref, ["a", "x"], ["does", "not", "exist"]}} = kylix_config:from_yaml(MissingRef, #{env => #{}}),
    ok.

%% 5. Environment/envfile values are strictly literal (never re-parsed as YAML or expanded)
-spec test_env_values_never_reparsed_as_yaml() -> ok.
test_env_values_never_reparsed_as_yaml() ->
    Yaml = "msg: \"${RAW_VAL}\"\n",
    Tricky = "line1\n# comment\nkey: {nested: true}\n${SHOULD_NOT_EXPAND}",
    {ok, C} = kylix_config:from_yaml(Yaml, #{env => #{"RAW_VAL" => Tricky}}),
    Tricky = maps:get("msg", C),
    ok.

%% 6. Envfile validation and CLI --envfile parsing
-spec test_envfile_validation_and_cli_args() -> ok.
test_envfile_validation_and_cli_args() ->
    %% Valid CLI forms
    {ok, {none, ["--port", "8080"]}} = kylix_env:parse_args(["--port", "8080"]),
    {ok, {"local.yaml", ["--port", "8080"]}} = kylix_env:parse_args(["--envfile=local.yaml", "--port", "8080"]),
    {ok, {"local.yaml", ["run"]}} = kylix_env:parse_args(["run", "--envfile", "local.yaml"]),

    %% Invalid CLI forms
    {error, {cli, duplicate_envfile}} = kylix_env:parse_args(["--envfile=a.yaml", "--envfile=b.yaml"]),
    {error, {cli, empty_envfile_path}} = kylix_env:parse_args(["--envfile="]),
    {error, {cli, missing_envfile_path}} = kylix_env:parse_args(["--envfile"]),

    %% Nonexistent envfile fails fast
    {error, {envfile, "/nonexistent/nope.yaml", {read_failed, enoent}}} =
        kylix_env:parse_envfile("/nonexistent/nope.yaml"),

    %% Non-string value (nested map / list / null / int) rejected in envfile
    {error, {envfile, _, {non_string_value, "BAD"}}} = kylix_env:decode_envfile("BAD: 123\n"),
    {error, {envfile, _, {non_string_value, "BAD"}}} = kylix_env:decode_envfile("BAD: null\n"),
    {error, {envfile, _, {non_string_value, "BAD"}}} = kylix_env:decode_envfile("BAD:\n  nested: \"x\"\n"),
    {error, {envfile, _, {invalid_var_name, "bad.name"}}} = kylix_env:decode_envfile("bad.name: \"x\"\n"),
    {error, {envfile, _, _}} = kylix_env:decode_envfile("A: \"1\"\n---\nB: \"2\"\n"),
    ok.

%% 7. Integration with Typed Properties (#185): kylix_config:load(...) as application_config()
-spec test_typed_properties_binding_and_fail_fast() -> ok.
test_typed_properties_binding_and_fail_fast() ->
    Yaml = "application:\n"
           "  name: KNote\n"
           "  banner: \"${application.name} ready\"\n"
           "server:\n"
           "  host: \"${KNOTE_HOST:  127.0.0.1  }\"\n"
           "  port: \"${KNOTE_PORT:8080}\"\n"
           "database:\n"
           "  driver: sqlite\n"
           "  path: \"${KNOTE_DB_PATH:./data/knote.db}\"\n"
           "  busy_timeout: \"${KNOTE_DB_BUSY_TIMEOUT:5000}\"\n"
           "logging:\n"
           "  level: \"${KNOTE_LOG_LEVEL:info}\"\n",

    Config = kylix_config:load(knote, #{yaml => Yaml, env => #{"KNOTE_PORT" => "9090", "KNOTE_LOG_LEVEL" => "debug"}}) as application_config(),
    "KNote" = Config.application.name,
    "KNote ready" = Config.application.banner,
    %% Setter trimmed whitespace from server.host
    "127.0.0.1" = Config.server.host,
    9090 = Config.server.port,
    sqlite = Config.database.driver,
    "./data/knote.db" = Config.database.path,
    5000 = Config.database.busy_timeout,
    debug = Config.logging.level,

    %% Fail-fast on invalid port (99999) before starting HTTP/DB
    try
        _ = kylix_config:load(knote, #{yaml => Yaml, env => #{"KNOTE_PORT" => "99999"}}) as application_config(),
        error(should_have_failed)
    catch
        error:{badtype, #{path := [server, port]}} -> ok
    end,
    ok.

%% 8. Origins tracking (no secrets leaked) and schema-driven redaction
-spec test_origins_and_secret_redaction() -> ok.
test_origins_and_secret_redaction() ->
    Yaml = "server:\n"
           "  host: \"${HOST:localhost}\"\n"
           "  port: 8080\n"
           "security:\n"
           "  api_key: \"${API_KEY}\"\n",
    SecretVal = "super-secret-token-xyz",
    {ok, Cfg, Origins} = kylix_config:from_yaml_with_origins(Yaml, #{env => #{"API_KEY" => SecretVal}}),
    {default, "HOST"} = maps:get(["server", "host"], Origins),
    literal = maps:get(["server", "port"], Origins),
    {environment, "API_KEY"} = maps:get(["security", "api_key"], Origins),

    %% Origins must never contain the secret value
    OriginsStr = unicode:characters_to_binary(io_lib:format("~p", [Origins])),
    nomatch = binary:match(OriginsStr, SecretVal),

    %% Redaction replaces declared sensitive paths
    Redacted = kylix_config:redact(Cfg, [["security", "api_key"]]),
    "***REDACTED***" = maps:get("api_key", maps:get("security", Redacted)),
    %% Original map remains untouched
    SecretVal = maps:get("api_key", maps:get("security", Cfg)),
    ok.

%% 9. Malformed placeholders, missing required env, and security bounds
-spec test_malformed_and_security_bounds() -> ok.
test_malformed_and_security_bounds() ->
    %% Missing required env var (no default)
    {error, {missing_env_var, ["secret"], "MY_SECRET"}} =
        kylix_config:from_yaml("secret: \"${MY_SECRET}\"\n", #{env => #{}}),

    %% Unclosed placeholder
    {error, {malformed_placeholder, ["x"], unclosed}} =
        kylix_config:from_yaml("x: \"${UNCLOSED\"\n", #{env => #{}}),

    %% Empty placeholder name
    {error, {malformed_placeholder, ["x"], empty_name}} =
        kylix_config:from_yaml("x: \"${}\"\n", #{env => #{}}),

    %% Invalid placeholder name
    {error, {invalid_placeholder_name, ["x"], "BAD NAME"}} =
        kylix_config:from_yaml("x: \"${BAD NAME}\"\n", #{env => #{}}),

    %% Expansion budget exceeded
    {error, {max_expansions_exceeded, _, 2}} =
        kylix_config:from_yaml("x: \"${A:1}-${B:2}-${C:3}\"\n", #{env => #{}, max_expansions => 2}),

    %% Value byte size exceeded
    {error, {value_too_large, ["x"], _, 5}} =
        kylix_config:from_yaml("x: \"${A:1234567890}\"\n", #{env => #{}, max_value_bytes => 5}),
    ok.

-spec write_tmp_envfile(binary()) -> binary().
write_tmp_envfile(Content) ->
    Path = ~f"/tmp/kylix_cfg_test_{{erlang:unique_integer([positive])}}.yaml",
    ok = file:write_file(unicode:characters_to_list(Path), Content),
    Path.
