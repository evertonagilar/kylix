-module(kylix_properties_test).

-export([run/0, bench/0]).

%% -------------------------------------------------------------------
%% Types & Records for Typed Properties tests (#185)
%% -------------------------------------------------------------------

-type nome() :: string()
    where byte_size(Value) in 1..200.

-type port_num() :: integer()
    where Value in 1..65535.

-type contato() :: #{
    name := nome() {
        setter(_, NewValue) -> NewValue.trim()
    },
    phone := string() {
        setter(_, NewValue) -> NewValue.trim()
    },
    nickname => string() {
        setter(_, NewValue) -> NewValue.trim();
        getter(Value) -> ~f"@{{Value}}"
    },
    display :: string() {
        getter(Self) -> ~f"{{Self.name}} <{{Self.phone}}>"
    },
    shout :: string() {
        getter(Self) -> Self.display.upper()
    }
}.

%% Parenthesis-free modern syntax (#180 + #185)
-type server_config :: #{
    host := string {
        setter(_, NewValue) -> NewValue.trim()
    },
    port := port_num
}.

-enum db_driver { sqlite, postgres }.

-type database_config :: #{
    driver := db_driver,
    path := string
}.

-type application_config :: #{
    server := server_config,
    database := database_config
}.

%% Compound where invariant
-type range_box() :: #{
    min := integer() {
        setter(_, V) -> V
    },
    max := integer() {
        setter(_, V) -> V
    },
    span :: non_neg_integer() {
        getter(Self) -> Self.max - Self.min
    }
} where map_get(min, Value) =< map_get(max, Value).

%% Failing getter to prove ?. does not swallow real getter errors
-type strict_getter_box() :: #{
    code := integer() {
        getter(V) when V < 0 -> error(negative_code_boom);
        getter(V) -> V * 10
    },
    computed_boom :: integer() {
        getter(Self) ->
            case Self.code of
                0 -> error(zero_boom);
                N -> N
            end
    }
}.

%% Modern record with monotonic rv setter and computed property
-record state {
    name: string = "default" {
        setter(_, NewValue) -> NewValue.trim()
    },
    rv: non_neg_integer = 0 {
        setter(undefined, NewValue) -> NewValue;
        setter(OldValue, NewValue) when NewValue >= OldValue -> NewValue;
        setter(_, _) -> error(invalid_resource_version)
    },
    label :: string {
        getter(Self) -> ~f"{{Self.name}}@v{{Self.rv}}"
    }
}.

%% Real ecosystem examples (#185 §6)

%% 1. KCenter: cluster URL normalization
-type cluster_registration() :: #{
    name := nome() {
        setter(_, V) -> V.trim()
    },
    endpoint := string() {
        setter(_, V) ->
            Clean = V.trim(),
            case Clean.starts_with("http://") orelse Clean.starts_with("https://") of
                true -> Clean.trim_end("/");
                false -> error(invalid_endpoint_scheme)
            end
    }
}.

%% 2. Kaptain: immutable selector + computed api_version
-type deployment_spec() :: #{
    replicas := non_neg_integer(),
    selector := #{string() => string()} {
        setter(undefined, V) -> V;
        setter(Old, Old) -> Old;
        setter(_, _) -> error(immutable_selector)
    }
}.

-type k8s_resource() :: #{
    api_group := string(),
    version := string(),
    kind := string(),
    api_version :: string() {
        getter(Self) ->
            case Self.api_group of
                "" -> Self.version;
                G -> ~f"{{G}}/{{Self.version}}"
            end
    }
}.

%% 3. KProxy: HTTP header normalization
-type received_header() :: #{
    name := nome() {
        setter(_, V) -> V.trim().lower()
    },
    value := string() {
        setter(_, V) -> V.trim()
    },
    wire :: string() {
        getter(Self) -> ~f"{{Self.name}}: {{Self.value}}"
    }
}.

%% 4. KLink: device_name normalization
-type device_name_str() :: string()
    where byte_size(Value) in 1..15.

-type device_cfg() :: #{
    device_name := device_name_str() {
        setter(_, V) -> V.trim().lower()
    }
}.

%% -------------------------------------------------------------------
%% Test runner
%% -------------------------------------------------------------------

-spec run() -> ok.
run() ->
    Tests = [
        {"stored_setter_getter_and_as", fun test_stored_setter_getter_and_as/0},
        {"computed_properties_and_native_repr", fun test_computed_properties_and_native_repr/0},
        {"record_properties_and_tuple_layout", fun test_record_properties_and_tuple_layout/0},
        {"nested_config_and_compound_where", fun test_nested_config_and_compound_where/0},
        {"compound_ops_and_single_eval", fun test_compound_ops_and_single_eval/0},
        {"safe_navigation_and_literal_index", fun test_safe_navigation_and_literal_index/0},
        {"is_non_normalizing_and_raw_bypass", fun test_is_non_normalizing_and_raw_bypass/0},
        {"checks_off_preserves_hooks", fun test_checks_off_preserves_hooks/0},
        {"compile_time_rejections", fun test_compile_time_rejections/0},
        {"cross_module_properties", fun test_cross_module_properties/0},
        {"stripped_beam_cross_module", fun test_stripped_beam_cross_module/0},
        {"query_eager_and_lazy", fun test_query_eager_and_lazy/0},
        {"ecosystem_examples", fun test_ecosystem_examples/0}
    ],
    Results = [run_one(Name, F) || {Name, F} <- Tests],
    Passed = length([ok || ok <- Results]),
    Total = length(Tests),
    io:format("kylix_properties_test: ~w of ~w passed~n", [Passed, Total]),
    case Passed =:= Total of
        true -> ok;
        false -> error({failed, Total - Passed})
    end.

-spec run_one(erlang:string(), fun(() -> ok)) -> ok | fail.
run_one(Name, F) ->
    try
        ok = F(),
        ok
    catch
        C:R:St ->
            io:format("FAIL ~ts: ~p:~p~n~p~n", [Name, C, R, St]),
            fail
    end.

%% -------------------------------------------------------------------
%% 1. Stored getter/setter, as binding, whitespace rejection, optional field
%% -------------------------------------------------------------------
-spec test_stored_setter_getter_and_as() -> ok.
test_stored_setter_getter_and_as() ->
    C = #{name => "  Ana Silva  ", phone => "  99999-1234  "} as contato(),
    "Ana Silva" = C.name,
    "99999-1234" = C.phone,
    undefined = C?.nickname,

    %% Update via := invokes setter
    C2 = C#{name := "  Carlos  "},
    "Carlos" = C2.name,
    %% Original is immutable
    "Ana Silva" = C.name,

    %% Optional field insert via => invokes setter, read invokes stored getter
    C3 = C2#{nickname => "  Carlao  "},
    "@Carlao" = C3.nickname,
    %% Raw stored value is canonical without getter decoration
    "Carlao" = maps:get(nickname, C3),

    %% Whitespace-only must fail AFTER setter trims to ""
    try
        _ = #{name => "   ", phone => "123"} as contato(),
        error(should_have_failed)
    catch
        error:{badtype, #{path := [name], hook := setter}} -> ok
    end,

    %% Update with whitespace-only also fails
    try
        _ = C#{name := "   "},
        error(should_have_failed)
    catch
        error:{badtype, #{path := [name], hook := setter}} -> ok
    end,

    %% Idempotence: applying as again on already-normalized value keeps same value
    C4 = C as contato(),
    true = (C4 =:= C),
    ok.

%% -------------------------------------------------------------------
%% 2. Computed properties, chaining, native representation, input rejection
%% -------------------------------------------------------------------
-spec test_computed_properties_and_native_repr() -> ok.
test_computed_properties_and_native_repr() ->
    C = #{name => "  Ana  ", phone => "1234"} as contato(),
    "Ana <1234>" = C.display,
    "ANA <1234>" = C.shout,

    %% Computed properties are NEVER materialized in the native map
    false = maps:is_key(display, C),
    false = maps:is_key(shout, C),
    2 = map_size(C),
    true = (C =:= #{name => "Ana", phone => "1234"}),
    true = (term_to_binary(C) =:= term_to_binary(#{name => "Ana", phone => "1234"})),

    %% Supplying a computed key in input to `as` must fail with computed_property_read_only
    try
        _ = #{name => "Ana", phone => "1234", display => "hack"} as contato(),
        error(should_have_failed)
    catch
        error:{badtype, #{path := [display], reason := computed_property_read_only}} -> ok
    end,
    ok.

%% -------------------------------------------------------------------
%% 3. Record properties, monotonic rv, tuple arity preserved
%% -------------------------------------------------------------------
-spec test_record_properties_and_tuple_layout() -> ok.
test_record_properties_and_tuple_layout() ->
    S0 = #{name => "  node-1  ", rv => 1} as #state{},
    "node-1" = S0.name,
    1 = S0.rv,
    "node-1@v1" = S0.label,
    %% Virtual property `label` does NOT add tuple element: {state, Name, Rv} -> size 3
    3 = tuple_size(S0),
    {state, "node-1", 1} = S0,

    %% Monotonic updates via modern R{...} and classic R#state{...}
    S1 = S0{rv += 1},
    2 = S1.rv,
    "node-1@v2" = S1.label,

    S2 = S1#state{rv = 5, name = "  node-2  "},
    5 = S2.rv,
    "node-2" = S2.name,
    "node-2@v5" = S2.label,

    %% Regression in rv must fail with invalid_resource_version
    try
        _ = S2{rv = 3},
        error(should_have_failed)
    catch
        error:invalid_resource_version -> ok
    end,
    ok.

%% -------------------------------------------------------------------
%% 4. Nested config (KNote §4) and compound where invariant
%% -------------------------------------------------------------------
-spec test_nested_config_and_compound_where() -> ok.
test_nested_config_and_compound_where() ->
    Raw = #{
        server => #{host => "  127.0.0.1  ", port => "8080"},
        database => #{driver => "sqlite", path => "./data/knote.db"}
    },
    Config = Raw as application_config(),
    "127.0.0.1" = Config.server.host,
    8080 = Config.server.port,
    sqlite = Config.database.driver,
    "./data/knote.db" = Config.database.path,

    %% Nested path update triggers setter on server.host and refinement check on server.port
    Config2 = Config#{server.host := "  0.0.0.0  ", server.port := 9090},
    "0.0.0.0" = Config2.server.host,
    9090 = Config2.server.port,

    %% Invalid port in startup `as` fails with path [server, port]
    try
        _ = Raw#{server := #{host => "127.0.0.1", port => 99999}} as application_config(),
        error(should_have_failed)
    catch
        error:{badtype, #{path := [server, port]}} -> ok
    end,

    %% Invalid port in nested update fails atomically
    try
        _ = Config#{server.port := 99999},
        error(should_have_failed)
    catch
        error:{badtype, #{path := [port]}} -> ok
    end,

    %% Compound where invariant
    Box = #{min => 10, max => 20} as range_box(),
    10 = Box.span,
    Box2 = Box#{min := 15, max := 25},
    10 = Box2.span,
    try
        _ = Box#{min := 30},
        error(should_have_failed)
    catch
        error:{badtype, _} -> ok
    end,
    ok.

%% -------------------------------------------------------------------
%% 5. Compound ops (+=, -=) and single evaluation of receiver
%% -------------------------------------------------------------------
-spec make_counted_state() -> #state{}.
make_counted_state() ->
    put(eval_count, get(eval_count) + 1),
    #{name => "cnt", rv => 10} as #state{}.

-spec test_compound_ops_and_single_eval() -> ok.
test_compound_ops_and_single_eval() ->
    put(eval_count, 0),
    S1 = (make_counted_state()){rv += 5},
    1 = get(eval_count),
    15 = S1.rv,
    erase(eval_count),
    ok.

%% -------------------------------------------------------------------
%% 6. Safe navigation (?.) and literal index X[key]
%% -------------------------------------------------------------------
-spec test_safe_navigation_and_literal_index() -> ok.
test_safe_navigation_and_literal_index() ->
    C = #{name => "  Ana  ", phone => "123", nickname => "  aninha  "} as contato(),
    %% Literal index invokes getters too (no accidental bypass)
    "@aninha" = C[nickname],
    "Ana <123>" = C[display],

    %% Safe navigation on undefined returns undefined
    None = maybe_contato(false),
    undefined = None?.display,
    undefined = None?.nickname,

    %% Safe navigation on present value invokes getters
    Some = maybe_contato(true),
    "Ana <123>" = Some?.display,
    undefined = Some?.nickname,

    %% Real runtime error in getter is NOT swallowed by ?.
    BadBox = #{code => -1} as strict_getter_box(),
    try
        _ = BadBox?.code,
        error(should_have_failed)
    catch
        error:negative_code_boom -> ok
    end,
    ZeroBox = #{code => 0} as strict_getter_box(),
    try
        _ = ZeroBox?.computed_boom,
        error(should_have_failed)
    catch
        error:zero_boom -> ok
    end,
    ok.

-spec maybe_contato(boolean()) -> contato() | undefined.
maybe_contato(true) -> #{name => "Ana", phone => "123"} as contato();
maybe_contato(false) -> undefined.

%% -------------------------------------------------------------------
%% 7. `is` is non-normalizing; raw maps:get/maps:put bypasses hooks
%% -------------------------------------------------------------------
-spec test_is_non_normalizing_and_raw_bypass() -> ok.
test_is_non_normalizing_and_raw_bypass() ->
    Raw = #{name => "  Ana  ", phone => "123"},
    true = (Raw is contato()),
    %% Raw was not mutated or normalized
    "  Ana  " = maps:get(name, Raw),
    %% Raw maps:put bypasses hooks by design
    Raw2 = maps:put(name, "   ", Raw),
    "   " = maps:get(name, Raw2),
    ok.

%% -------------------------------------------------------------------
%% 8. `--checks off` must NOT disable setters, getters or explicit `as`
%% -------------------------------------------------------------------
-spec test_checks_off_preserves_hooks() -> ok.
test_checks_off_preserves_hooks() ->
    Src = "-module(tmp_prop_checks_off).\n"
          "-checks(off).\n"
          "-export([go/0]).\n"
          "-type nome() :: string() where byte_size(Value) in 1..20.\n"
          "-type item() :: #{name := nome() { setter(_, V) -> V.trim() }, up :: string() { getter(Self) -> Self.name.upper() }}.\n"
          "-spec go() -> {string(), string()}.\n"
          "go() -> I = #{name => \"  ok  \"} as item(), {I.name, I.up}.\n",
    {ok, ErlBin} = kylix_ks:string(Src, "tmp_prop_checks_off.ks", #{checks => off}),
    {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list(ErlBin)),
    Forms = [begin {ok, F} = erl_parse:parse_form(T), F end || T <- split_forms(Tokens, [])],
    {ok, tmp_prop_checks_off, Beam} = compile:forms(Forms, [return_errors]),
    {module, tmp_prop_checks_off} = code:load_binary(tmp_prop_checks_off, ~s"tmp_prop_checks_off.beam", Beam),
    {"ok", "OK"} = tmp_prop_checks_off:go(),
    code:purge(tmp_prop_checks_off),
    code:delete(tmp_prop_checks_off),
    ok.

-spec split_forms([tuple()], [tuple()]) -> [[tuple()]].
split_forms([], []) -> [];
split_forms([{dot, _} = D | T], Acc) -> [lists:reverse([D | Acc]) | split_forms(T, [])];
split_forms([H | T], Acc) -> split_forms(T, [H | Acc]).

%% -------------------------------------------------------------------
%% 9. Compile-time rejections (cycles, computed setter, computed write, bad hooks)
%% -------------------------------------------------------------------
-spec test_compile_time_rejections() -> ok.
test_compile_time_rejections() ->
    %% 1. Setter on computed property
    assert_compile_error(
        "-module(bad1).\n"
        "-type t() :: #{a := integer(), b :: integer() { getter(S) -> S.a; setter(_, V) -> V }}.\n",
        "read-only"
    ),
    %% 2. Direct cycle in computed property
    assert_compile_error(
        "-module(bad2).\n"
        "-type t() :: #{a := integer(), c :: integer() { getter(Self) -> Self.c + 1 }}.\n",
        "cyclic"
    ),
    %% 3. Indirect cycle in computed properties
    assert_compile_error(
        "-module(bad3).\n"
        "-type t() :: #{x :: integer() { getter(S) -> S.y }, y :: integer() { getter(S) -> S.x }}.\n",
        "cyclic"
    ),
    %% 4. Write to computed property on map
    assert_compile_error(
        "-module(bad4).\n"
        "-export([f/0]).\n"
        "-type t() :: #{a := integer(), dbl :: integer() { getter(S) -> S.a * 2 }}.\n"
        "f() -> X = #{a => 1} as t(), X#{dbl := 4}.\n",
        "read-only"
    ),
    %% 5. Write to computed property on record
    assert_compile_error(
        "-module(bad5).\n"
        "-export([f/0]).\n"
        "-record r { a: integer = 1, dbl :: integer { getter(S) -> S.a * 2 } }.\n"
        "f() -> X = #r{}, X{dbl = 4}.\n",
        "read-only"
    ),
    %% 6. Invalid hook name
    assert_compile_error(
        "-module(bad6).\n"
        "-type t() :: #{a := integer() { watch(V) -> V }}.\n",
        "invalid property hook"
    ),
    %% 7. Wrong hook arity
    assert_compile_error(
        "-module(bad7).\n"
        "-type t() :: #{a := integer() { setter(V) -> V }}.\n",
        "arity 2"
    ),
    ok.

-spec assert_compile_error(string(), string()) -> ok.
assert_compile_error(Src, ExpectedSubstr) ->
    case kylix_ks:string(Src, "bad.ks") of
        {error, {_, _, Msg}} ->
            case string:find(Msg, unicode:characters_to_list(ExpectedSubstr)) of
                nomatch -> error({unexpected_error_msg, Msg, expected, ExpectedSubstr});
                _ -> ok
            end;
        {ok, _} ->
            error({expected_compile_error, ExpectedSubstr})
    end.

%% -------------------------------------------------------------------
%% 10. Cross-module typed properties
%% -------------------------------------------------------------------
-spec test_cross_module_properties() -> ok.
test_cross_module_properties() ->
    RC = #{first => "  Ada  ", last => "  Lovelace  ", tag => "  VIP "} as kylix_properties_mod:remote_contact(),
    "Ada" = RC.first,
    "Lovelace" = RC.last,
    "[vip]" = RC.tag,
    "Ada Lovelace" = RC.full_name,
    "Ada Lovelace" = kylix_properties_mod:read_full(RC),

    RC2 = RC#{first := "  Grace  ", last := "  Hopper  "},
    "Grace Hopper" = RC2.full_name,

    RC3 = kylix_properties_mod:make_remote("  Alan  ", "  Turing  "),
    "Alan Turing" = RC3.full_name,
    ok.

%% -------------------------------------------------------------------
%% 10b. Cross-module against stripped .beam (no .ks sibling, no debug_info)
%% -------------------------------------------------------------------
-spec test_stripped_beam_cross_module() -> ok.
test_stripped_beam_cross_module() ->
    %% Translate a consumer in a virtual path where kylix_properties_mod.ks does not exist,
    %% so kylix_ks MUST resolve remote_contact() from the compiled .beam (-kylix_props + KSpc).
    Src = "-module(tmp_stripped_consumer).\n"
          "-export([go/0]).\n"
          "-spec go() -> {string(), string(), string()}.\n"
          "go() ->\n"
          "    C = #{first => \"  Linus  \", last => \"  Torvalds  \", tag => \"  OSS \"} as kylix_properties_mod:remote_contact(),\n"
          "    C2 = C#{first := \"  Ken  \", last := \"  Thompson  \"},\n"
          "    {C.full_name, C.tag, C2.full_name}.\n",
    {ok, ErlBin} = kylix_ks:string(Src, "/nonexistent_dir/tmp_stripped_consumer.ks"),
    {ok, Tokens, _} = erl_scan:string(unicode:characters_to_list(ErlBin)),
    Forms = [begin {ok, F} = erl_parse:parse_form(T), F end || T <- split_forms(Tokens, [])],
    {ok, tmp_stripped_consumer, Beam} = compile:forms(Forms, [return_errors]),
    {module, tmp_stripped_consumer} = code:load_binary(tmp_stripped_consumer, ~s"tmp_stripped_consumer.beam", Beam),
    {"Linus Torvalds", "[oss]", "Ken Thompson"} = tmp_stripped_consumer:go(),
    code:purge(tmp_stripped_consumer),
    code:delete(tmp_stripped_consumer),
    ok.

%% -------------------------------------------------------------------
%% 11. Kylix Query integration (eager + lazy)
%% -------------------------------------------------------------------
-spec test_query_eager_and_lazy() -> ok.
test_query_eager_and_lazy() ->
    Agenda = [
        #{name => "  Carlos  ", phone => "222"},
        #{name => "  Ana  ", phone => "111"},
        #{name => "  Bia  ", phone => "333"}
    ] as [contato()],

    Displays = [from C in Agenda
                order by C.name
                select C.display],
    ["Ana <111>", "Bia <333>", "Carlos <222>"] = Displays,

    LazyStream = lazy from C in Agenda
                 where C.name =/= "Bia"
                 select C.shout,
    {ok, LazyOut} = kylix_query_provider:collect(LazyStream),
    ["CARLOS <222>", "ANA <111>"] = LazyOut,
    ok.

%% -------------------------------------------------------------------
%% 12. Four real ecosystem examples (#185 §6)
%% -------------------------------------------------------------------
-spec test_ecosystem_examples() -> ok.
test_ecosystem_examples() ->
    %% 1. KCenter cluster registration
    Reg = #{name => "  prod-br  ", endpoint => "  https://k8s.unb.br:6443/  "} as cluster_registration(),
    "prod-br" = Reg.name,
    "https://k8s.unb.br:6443" = Reg.endpoint,
    try
        _ = #{name => "bad", endpoint => "ftp://nope"} as cluster_registration(),
        error(should_have_failed)
    catch
        error:{badtype, #{path := [endpoint], reason := invalid_endpoint_scheme}} -> ok
    end,

    %% 2. Kaptain immutable selector + computed api_version
    Spec = #{replicas => 3, selector => #{"app" => "voting"}} as deployment_spec(),
    Spec2 = Spec#{replicas := 5},
    5 = Spec2.replicas,
    Spec3 = Spec2#{selector := #{"app" => "voting"}},
    #{"app" := "voting"} = Spec3.selector,
    try
        _ = Spec2#{selector := #{"app" => "other"}},
        error(should_have_failed)
    catch
        error:immutable_selector -> ok
    end,

    CoreRes = #{api_group => "", version => "v1", kind => "Pod"} as k8s_resource(),
    "v1" = CoreRes.api_version,
    AppsRes = #{api_group => "apps", version => "v1", kind => "Deployment"} as k8s_resource(),
    "apps/v1" = AppsRes.api_version,

    %% 3. KProxy received_header
    Hdr = #{name => "  Content-Type  ", value => "  application/json  "} as received_header(),
    "content-type" = Hdr.name,
    "application/json" = Hdr.value,
    "content-type: application/json" = Hdr.wire,

    %% 4. KLink device_name
    Dev = #{device_name => "  ETH0  "} as device_cfg(),
    "eth0" = Dev.device_name,
    try
        _ = #{device_name => "  interface_name_way_too_long  "} as device_cfg(),
        error(should_have_failed)
    catch
        error:{badtype, #{path := [device_name], hook := setter}} -> ok
    end,
    ok.

%% -------------------------------------------------------------------
%% Microbenchmark (#185 §6)
%% -------------------------------------------------------------------
-spec bench() -> ok.
bench() ->
    N = 100000,
    C = #{name => "  Ana Silva  ", phone => "99999-1234", nickname => "  aninha  "} as contato(),
    {T1, _} = timer:tc(fun() -> bench_raw_get(N, C) end),
    {T2, _} = timer:tc(fun() -> bench_stored_getter(N, C) end),
    {T3, _} = timer:tc(fun() -> bench_computed_getter(N, C) end),
    {T4, _} = timer:tc(fun() -> bench_raw_update(N, C) end),
    {T5, _} = timer:tc(fun() -> bench_setter_update(N, C) end),
    io:format("kylix_properties_bench (~w ops):~n", [N]),
    io:format("  raw maps:get/2:     ~w us (~.3f us/op)~n", [T1, T1 / N]),
    io:format("  stored getter:      ~w us (~.3f us/op)~n", [T2, T2 / N]),
    io:format("  computed getter:    ~w us (~.3f us/op)~n", [T3, T3 / N]),
    io:format("  raw maps:put/3:     ~w us (~.3f us/op)~n", [T4, T4 / N]),
    io:format("  setter update:      ~w us (~.3f us/op)~n", [T5, T5 / N]),
    ok.

-spec bench_raw_get(non_neg_integer(), map()) -> ok.
bench_raw_get(0, _) -> ok;
bench_raw_get(N, C) -> _ = maps:get(name, C), bench_raw_get(N - 1, C).

-spec bench_stored_getter(non_neg_integer(), contato()) -> ok.
bench_stored_getter(0, _) -> ok;
bench_stored_getter(N, C) -> _ = C.nickname, bench_stored_getter(N - 1, C).

-spec bench_computed_getter(non_neg_integer(), contato()) -> ok.
bench_computed_getter(0, _) -> ok;
bench_computed_getter(N, C) -> _ = C.display, bench_computed_getter(N - 1, C).

-spec bench_raw_update(non_neg_integer(), map()) -> ok.
bench_raw_update(0, _) -> ok;
bench_raw_update(N, C) -> _ = maps:put(name, "Carlos", C), bench_raw_update(N - 1, C).

-spec bench_setter_update(non_neg_integer(), contato()) -> ok.
bench_setter_update(0, _) -> ok;
bench_setter_update(N, C) -> _ = C#{name := "  Carlos  "}, bench_setter_update(N - 1, C).
