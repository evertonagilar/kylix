%% Extended refinement tests for issue #130:
%% - Value-parameterized types (fixed_binary(N))
%% - Exact 5 vs 6 optional map keys in guards vs body
%% - Pure predicate functions in `where` (stdlib, local pure, -grammar, base-first, strict boolean, rejections)
%% - Static interval proofs in kylix_mid ((Id + 1) band 16#FFFF :: u16(), rem, bsr)
-module(kylix_refine_ext_test).

-export([run/0, is_valid_email/1, save_email/1, open/1, next_id/1, low_byte/1, high_byte/1, mod10/1]).

-grammar(slug, {
    root <- [a-z0-9] ([a-z0-9] / "-")* => ok ;
}).

-type u8() :: 0..255.
-type u16() :: 0..65535.
-type fixed_binary(N) :: binary() where byte_size(Value) === N.

-type cfg5() :: #{
    host := binary(),
    a => integer(), b => integer(), c => integer(),
    d => integer(), e => integer()
}.

-type cfg6() :: #{
    host := binary(),
    a => integer(), b => integer(), c => integer(),
    d => integer(), e => integer(), f => integer()
}.

%% Pure predicate functions in `where` (#130 §3)
-type email() :: string() where is_valid_email(Value).
-type proj_name() :: string() where Value.starts_with("proj_") andalso byte_size(Value) in 6..32.
-type slug_str() :: string() where match(slug, Value).
-type boom_pred() :: string() where non_bool_or_crash(Value).

-spec is_valid_email(string()) -> boolean().
is_valid_email(S) ->
    byte_size(S) >= 5 andalso kylix_string:contains(S, "@") andalso kylix_string:contains(S, ".").

-spec non_bool_or_crash(string()) -> atom() | integer() | binary().
non_bool_or_crash("crash") -> 1 div (byte_size(<<"crash">>) - 5);
non_bool_or_crash("notbool") -> ok;
non_bool_or_crash("yes") -> true;
non_bool_or_crash(_) -> false.

%% A type of another module, whose predicate is a function of that module
-spec open(kylix_refine_types:address()) -> ok.
open(_) -> ok.

%% Guard with exactly 5 optional map keys
-spec is_cfg5_guard(map() | atom() | integer() | binary()) -> boolean().
is_cfg5_guard(X) when X is cfg5() -> true;
is_cfg5_guard(_) -> false.

%% Static interval proofs (#130 §4): must compile cleanly with zero type warnings!
-spec next_id(u16()) -> u16().
next_id(Id) -> (Id + 1) band 16#FFFF.

-spec low_byte(integer()) -> u8().
low_byte(X) -> X band 255.

-spec high_byte(u16()) -> u8().
high_byte(X) -> X bsr 8.

-spec mod10(non_neg_integer()) -> 0..9.
mod10(X) -> X rem 10.

-spec save_email(email()) -> ok.
save_email(_) -> ok.

-spec run() -> ok.
run() ->
    Tests = [
        {"fixed_binary_runtime", fun test_fixed_binary/0},
        {"optional_map_keys_5_vs_6", fun test_optional_map_keys/0},
        {"pure_predicate_functions", fun test_pure_predicate_functions/0},
        {"predicate_of_another_module", fun test_predicate_of_another_module/0},
        {"predicate_compile_rejections", fun test_predicate_compile_rejections/0},
        {"interval_proofs_runtime_and_compile", fun test_interval_proofs/0}
    ],
    Results = [run_one(Name, F) || {Name, F} <- Tests],
    Passed = length([ok || ok <- Results]),
    Total = length(Tests),
    io:format("kylix_refine_ext_test: ~w of ~w passed~n", [Passed, Total]),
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

-spec test_fixed_binary() -> ok.
test_fixed_binary() ->
    true = (<<1, 2, 3, 4>> is fixed_binary(4)),
    false = (<<1, 2, 3>> is fixed_binary(4)),
    false = (42 is fixed_binary(4)),
    <<1, 2, 3, 4>> = (<<1, 2, 3, 4>> as fixed_binary(4)),
    ok.

-spec test_optional_map_keys() -> ok.
test_optional_map_keys() ->
    %% 5 optional keys in guard: exact matching
    true = is_cfg5_guard(#{host => "a"}),
    true = is_cfg5_guard(#{host => "a", a => 1, c => 3, e => 5}),
    true = is_cfg5_guard(#{host => "a", a => 1, b => 2, c => 3, d => 4, e => 5}),
    false = is_cfg5_guard(#{host => "a", extra => 1}),
    false = is_cfg5_guard(#{host => "a", a => "wrong"}),

    %% 6 optional keys works in body
    true = (#{host => "a", a => 1, f => 6} is cfg6()),
    false = (#{host => "a", extra => 1} is cfg6()),

    %% 6 optional keys rejected in guard
    assert_compile_error(
        "-module(bad_cfg6).\n"
        "-type cfg6() :: #{h := binary(), a => integer(), b => integer(), c => integer(), d => integer(), e => integer(), f => integer()}.\n"
        "g(X) when X is cfg6() -> true; g(_) -> false.\n",
        "not for guards"
    ),
    ok.

-spec test_pure_predicate_functions() -> ok.
test_pure_predicate_functions() ->
    %% Local pure validator
    true = ("ana@unb.br" is email()),
    false = ("invalid" is email()),
    true = ("invalid" is not email()),
    %% Base type checked BEFORE predicate (non-binary fails cleanly without calling validator)
    false = (12345 is email()),
    ok = ?MODULE:save_email("ana@unb.br"),
    try
        ?MODULE:save_email("bad"),
        error(should_have_failed)
    catch
        error:{badtype, #{argument := 1}} -> ok
    end,

    %% Stdlib pure method in where
    true = ("proj_kylix" is proj_name()),
    false = ("other_kylix" is proj_name()),
    false = ("proj_" is proj_name()),

    %% Grammar validator in where
    true = ("kylix-130" is slug_str()),
    false = ("BAD SLUG!" is slug_str()),

    %% Strict boolean & exception safety: non-boolean or crash -> false in `is`, badtype in `as`
    true = ("yes" is boom_pred()),
    false = ("notbool" is boom_pred()),
    false = ("crash" is boom_pred()),
    try
        _ = "crash" as boom_pred(),
        error(should_have_failed)
    catch
        error:{badtype, _} -> ok
    end,
    ok.

%% The .ks of the type is beside this one when it is translated, and its .beam when the texts below are (#246).
-spec test_predicate_of_another_module() -> ok.
test_predicate_of_another_module() ->
    true = ("a://b" is kylix_refine_types:address()),
    false = ("a" is kylix_refine_types:address()),
    false = (1 is kylix_refine_types:address()),
    ok = ?MODULE:open("a://b"),
    ok = try ?MODULE:open("a") catch error:{badtype, #{argument := 1}} -> ok end,
    {ok, Made} = kylix_ks:string("-module(user_246).\n-spec f(string()) -> boolean().\nf(X) -> X is kylix_refine_types:address().\n", "user_246.ks"),
    true = string:find(Made, ~s"kylix_refine_types:is_address(") =/= nomatch,
    assert_compile_error(
        "-module(user_246).\n-spec f(string()) -> boolean().\nf(X) -> X is kylix_refine_types:private_address().\n",
        "calls is_private/1, that kylix_refine_types does not export"
    ),
    ok.

-spec test_predicate_compile_rejections() -> ok.
test_predicate_compile_rejections() ->
    %% 1. Pure predicate function cannot be used in Erlang guard
    assert_compile_error(
        "-module(bad_guard_pred).\n"
        "-type p() :: string() where kylix_string:starts_with(Value, \"a\").\n"
        "f(X) when X is p() -> ok; f(_) -> no.\n",
        "not for guards"
    ),
    %% 2. Impure side effect (io:format) rejected
    assert_compile_error(
        "-module(bad_io_pred).\n"
        "-type p() :: string() where bad_fn(Value).\n"
        "bad_fn(V) -> io:format(\"~p\", [V]), true.\n"
        "f(X) -> X is p().\n",
        "impure"
    ),
    %% 3. Process dictionary side effect (put/2) rejected
    assert_compile_error(
        "-module(bad_put_pred).\n"
        "-type p() :: string() where bad_fn(Value).\n"
        "bad_fn(V) -> put(k, V), true.\n"
        "f(X) -> X is p().\n",
        "impure"
    ),
    %% 4. Recursive function rejected
    assert_compile_error(
        "-module(bad_rec_pred).\n"
        "-type p() :: integer() where rec(Value).\n"
        "rec(0) -> true; rec(N) -> rec(N - 1).\n"
        "f(X) -> X is p().\n",
        "recursive"
    ),
    %% 5. Direct impure remote call rejected
    assert_compile_error(
        "-module(bad_file_pred).\n"
        "-type p() :: string() where file:read_file(Value) =:= ok.\n"
        "f(X) -> X is p().\n",
        "side effects are forbidden"
    ),
    ok.

-spec test_interval_proofs() -> ok.
test_interval_proofs() ->
    %% Boundary wrap-around tests for (Id + 1) band 16#FFFF
    1 = next_id(0),
    0 = next_id(65535),
    255 = low_byte(-1),
    0 = low_byte(256),
    255 = high_byte(65535),
    0 = high_byte(255),
    9 = mod10(19),
    0 = mod10(20),
    ok.

-spec assert_compile_error(string(), string()) -> ok.
assert_compile_error(Src, ExpectedSubstr) ->
    case kylix_ks:string(Src, "bad_130.ks") of
        {error, {_, _, Msg}} ->
            case string:find(Msg, unicode:characters_to_list(ExpectedSubstr)) of
                nomatch -> error({unexpected_error_msg, Msg, expected, ExpectedSubstr});
                _ -> ok
            end;
        {ok, _} ->
            error({expected_compile_error, ExpectedSubstr})
    end.
