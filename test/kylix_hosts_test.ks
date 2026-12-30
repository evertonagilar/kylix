%% kylix_hosts, in a file of the test. On Kylix and on the official Erlang.
-module(kylix_hosts_test).
-export([run/0]).

-define(HOSTS, "hosts-of-the-test").
-define(OLD, "127.0.0.1 localhost\n10.0.0.1\tServer  web # trabalho\n").

-spec run() -> no_return().
run() ->
    Failed = [Name || {Name, Want, Test} <- tests(), Got <- [try Test() catch C:R:St -> {C, R, St} end], Got =/= Want, ok =:= io:format("FAILED ~ts~n  ~0tp~n", [Name, Got])],
    _ = file:delete(?HOSTS),
    io:format("kylix_hosts: ~s~n", [Failed =:= [] ? "all passed" : "FAILED"]),
    halt(Failed =:= [] ? 0 : 1).

-spec tests() -> [{charlist(), tuple() | boolean(), fun(() -> tuple() | boolean())}].
tests() -> [
    {"the block goes after what was there, and goes away without a trace", {true, true, true}, fun() ->
        New = text([{"127.80.0.1", ["casa.klink", "casa"]}], ?OLD),
        {binary:part(New, 0, byte_size(?OLD)) =:= ?OLD, has(New, "\n127.80.0.1 casa.klink casa\n"), text([], New) =:= ?OLD} end},
    {"another list takes the place of the one of before", {false, true, 1}, fun() ->
        New = text([{"127.80.0.2", ["b"]}], text([{"127.80.0.1", ["a"]}], ?OLD)),
        {has(New, "127.80.0.1"), has(New, "127.80.0.2 b\n"), length(binary:matches(New, "begin"))} end},
    {"a name that somebody wrote is not taken, also in capitals; one in a comment is free", {false, true}, fun() ->
        New = text([{"127.80.0.1", ["server"]}, {"127.80.0.2", ["web", "trabalho"]}], ?OLD), {has(New, "127.80.0.1"), has(New, "127.80.0.2 trabalho\n")} end},
    {"two owners, each one with its block", {true, true}, fun() ->
        Two = kylix_hosts:text("b", [{"127.0.0.3", ["y"]}], text([{"127.0.0.2", ["x"]}], ?OLD)), One = kylix_hosts:text("klink", [], Two), {has(One, "127.0.0.3 y\n"), not has(One, "127.0.0.2")} end},
    {"without the end of the block nothing of another is lost", true, fun() ->
        Cut = binary:replace(text([{"127.80.0.1", ["a"]}], ?OLD), "# klink: end\n", "8.8.8.8 dns\n"), has(text([], Cut), "8.8.8.8 dns\n") end},
    {"a last line without its end", true, fun() -> has(text([{"127.80.0.1", ["a"]}], "127.0.0.1 localhost"), "localhost\n# klink") end},
    {"in the file: written, the same again, and what could write another line is refused", {ok, 8#644, ok, [{error, bad_entry}, {error, bad_entry}, {error, bad_entry}], true, {error, enoent}}, fun() ->
        ok = file:write_file(?HOSTS, ?OLD), Put = fun(E) -> kylix_hosts:put("klink", E, ?HOSTS) end,
        One = Put([{"127.80.0.1", ["a"]}]), {ok, Info} = file:read_file_info(?HOSTS), {ok, Text} = file:read_file(?HOSTS),
        {One, element(8, Info) band 8#777, Put([{"127.80.0.1", ["a"]}]), [Put(E) || E <- [[{"127.80.0.1", ["a\n1.1.1.1 bank"]}], [{"1.1.1.1 x\n2.2.2.2", ["a"]}], [{"127.0.0.1", []}]]],
            {ok, Text} =:= file:read_file(?HOSTS), kylix_hosts:put("klink", [], "not-there")} end}
].

-spec text([{binary(), [binary()]}], binary()) -> binary().
text(Entries, Old) -> kylix_hosts:text("klink", Entries, Old).
-spec has(binary(), binary()) -> boolean().
has(Text, Part) -> binary:match(Text, Part) =/= nomatch.
