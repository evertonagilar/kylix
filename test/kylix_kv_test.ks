%% The stores of -kv (#253). The same tests for each provider, what is of only one of them, and the programs that declare stores.
%% run/0 needs nothing; official/0 is what of it does not need the helper of SQLite nor the type checker of Kylix; redis/0 starts a server of Redis with docker, on a port of its own, and stops it.
-module(kylix_kv_test).
-export([run/0, official/0, redis/0]).

-enum status { ready, not_ready }.
-type percent() :: integer() where Value >= 0 andalso Value =< 100.
-record(address, {host :: string(), port = 80 :: pos_integer()}).
-type address() :: #address{}.
-type node_info() :: #{name := string(), status := status(), load => percent(), address => address(), tags => [atom()]}.
-type spot() :: {string(), integer()}.
-type older() :: #{name := string(), status := string()}.

-kv(nodes, string, node_info).
-kv(spots, spot, percent()).
-kv(hits, string, integer).
-kv(old_nodes, string, older).

-type options() :: kylix_kv:store_config().

-spec run() -> ok.
run() ->
    _ = file:del_dir_r(~s"kv"),
    ok = filelib:ensure_path(~s"kv"),
    report("kv", contract("memory", #{provider => "memory"})
        ++ contract("distributed", #{provider => "distributed"})
        ++ contract("sqlite", #{provider => "sqlite", url => "sqlite://./kv/contract.db"})
        ++ contract("sqlite in memory", #{provider => "sqlite", url => "sqlite::memory:"})
        ++ [
            {"memory: its limit", fun() -> its_limit("memory") end},
            {"memory: watching", fun() -> watching("memory") end},
            {"distributed: its limit", fun() -> its_limit("distributed") end},
            {"distributed: watching", fun() -> watching("distributed") end},
            {"memory: without its process", fun memory_lost/0},
            {"sqlite: after it closes", fun sqlite_durable/0},
            {"sqlite: two programs", fun sqlite_shared/0},
            {"sqlite: a file that is not one", fun sqlite_wrong/0},
            {"redis: nobody answers", fun redis_absent/0},
            {"redis: no answer to the commit", fun redis_ambiguous/0},
            {"the configuration", fun configuration/0},
            {"an application", fun application/0},
            {"what does not compile", fun wrong_programs/0},
            {"the atom is still an atom", fun atoms/0}
        ]).

-spec official() -> ok.
official() ->
    report("kv, official", contract("memory", #{provider => "memory"}) ++ contract("distributed", #{provider => "distributed"}) ++ [
        {"memory: its limit", fun() -> its_limit("memory") end},
        {"memory: watching", fun() -> watching("memory") end},
        {"distributed: its limit", fun() -> its_limit("distributed") end},
        {"distributed: watching", fun() -> watching("distributed") end},
        {"memory: without its process", fun memory_lost/0},
        {"redis: nobody answers", fun redis_absent/0},
        {"redis: no answer to the commit", fun redis_ambiguous/0},
        {"the configuration", fun configuration/0},
        {"the atom is still an atom", fun atoms/0}
    ]).

-spec redis() -> ok.
redis() ->
    Id = string:trim(os:cmd(~s"docker run -d --rm -p 127.0.0.1::6379 redis:alpine redis-server --requirepass s3cret --maxmemory-policy noeviction")),
    64 = length(Id),
    try
        [Port | _] = lists:reverse(string:split(string:trim(os:cmd(~s"docker port " ++ Id ++ ~s" 6379/tcp")), ~s":")),
        Url = ~f"redis://127.0.0.1:{{Port}}/0",
        Options = #{provider => "redis", url => Url, password => "s3cret", timeout => 2},
        ok = answering(Options, 50),
        report("kv, redis", contract("redis", Options) ++ [
            {"redis: another client", fun() -> redis_others(Options) end},
            {"redis: what expired leaves the index", fun() -> redis_swept(Options) end},
            {"redis: password", fun() -> redis_password(Url) end},
            {"redis: when it stops", fun() -> redis_stops(Options, Id) end}
        ])
    after os:cmd(~s"docker rm -f " ++ Id)
    end.

-spec answering(options(), non_neg_integer()) -> ok.
answering(Options, Left) ->
    case opened(Options) of
        ok -> closed();
        {error, _} when Left > 0 -> timer:sleep(200), answering(Options, Left - 1)
    end.

-spec report(string(), [{string(), fun(() -> ok)}]) -> ok.
report(What, Tests) ->
    Bad = [N || {N, F} <- Tests, not passed(N, F)],
    io:format("~ts: ~w of ~w passed~n", [What, length(Tests) - length(Bad), length(Tests)]),
    Bad === [] orelse halt(1),
    ok.

-spec passed(string(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() === ok
    catch C:R:St -> io:format("FAILED ~ts: ~tp~n~tp~n", [Name, {C, R}, St]), false
    after closed()
    end.

%% ---- The same for all

-define(STORES, [nodes, spots, hits, old_nodes]).

-spec opened(options()) -> ok | {error, string()}.
opened(Options) -> opened(Options, #{}).

%% Other: what each store has that the others do not.
-spec opened(options(), #{atom() => map()}) -> ok | {error, string()}.
opened(Options, Other) ->
    kylix_kv:open(?MODULE, [{?MODULE, N} || N <- ?STORES], #{atom_to_binary(N) => maps:merge(Options, maps:get(N, Other, #{})) || N <- ?STORES}).

-spec closed() -> ok.
closed() -> kylix_kv:close(?MODULE).

-spec contract(string(), options()) -> [{string(), fun(() -> ok)}].
contract(Provider, Options) ->
    With = fun(Other, F) -> fun() -> ok = opened(Options, Other), emptied(), F(), ok end end,
    [{~f"{{Provider}}: {{Name}}", F} || {Name, F} <- [
        {"values come back", With(#{}, fun values/0)},
        {"writing and deleting", With(#{}, fun writing/0)},
        {"versions", With(#{}, fun versions/0)},
        {"the end of an entry", With(#{hits => #{ttl => 1}}, fun ending/0)},
        {"many at the same time", With(#{}, fun contention/0)},
        {"keys and values of another type", With(#{old_nodes => #{namespace => "same"}, nodes => #{namespace => "same"}}, fun other_types/0)},
        {"pages", With(#{}, fun pages/0)},
        {"queries", With(#{hits => #{max_rows => 3}}, fun queries/0)}
    ]].

-spec emptied() -> ok.
emptied() ->
    [ok = kylix_kv:delete(nodes, K) || {K, _} <- kylix_kv:entries(nodes)],
    [ok = kylix_kv:delete(spots, K) || {K, _} <- kylix_kv:entries(spots)],
    {ok, #{entries := Hits}} = kylix_kv:scan(hits, #{limit => 1000}),
    [ok = kylix_kv:delete(hits, K) || {K, _} <- Hits],
    ok.

-define(NODE, #{name => "node-ção", status => ready, load => 40, address => #address{host = "10.0.0.1"}, tags => [a, b]}).

-spec values() -> ok.
values() ->
    ok = kylix_kv:put(nodes, "n/1 ç", ?NODE),
    Node = ?NODE,
    {ok, Node} = kylix_kv:get(nodes, "n/1 ç"),
    ok = kylix_kv:put(spots, {"a", -1}, 7),
    {ok, 7} = kylix_kv:get(spots, {"a", -1}),
    {error, not_found} = kylix_kv:get(spots, {"a", 1}),
    %% An empty key is a key.
    ok = kylix_kv:put(hits, "", 0),
    {ok, 0} = kylix_kv:get(hits, ""),
    [{"", 0}] = kylix_kv:entries(hits),
    ok.

-spec writing() -> ok.
writing() ->
    {error, not_found} = kylix_kv:get(hits, "a"),
    {ok, false} = kylix_kv:exists(hits, "a"),
    ok = kylix_kv:put(hits, "a", 1, #{if_absent => true}),
    {error, conflict} = kylix_kv:put(hits, "a", 2, #{if_absent => true}),
    {ok, 1} = kylix_kv:get(hits, "a"),
    ok = kylix_kv:put(hits, "a", 3),
    {ok, 3} = kylix_kv:get(hits, "a"),
    {ok, true} = kylix_kv:exists(hits, "a"),
    {ok, 6} = kylix_kv:update(hits, "a", N -> N * 2),
    {error, not_found} = kylix_kv:update(hits, "b", N -> N * 2),
    {ok, 1} = kylix_kv:increment(hits, "b"),
    {ok, -4} = kylix_kv:increment(hits, "b", -5),
    ok = kylix_kv:delete(hits, "a"),
    ok = kylix_kv:delete(hits, "a"),
    {error, not_found} = kylix_kv:get(hits, "a"),
    ok.

-spec versions() -> ok.
versions() ->
    ok = kylix_kv:put(hits, "v", 1),
    {ok, 1, V1} = kylix_kv:get_versioned(hits, "v"),
    ok = kylix_kv:compare_and_set(hits, "v", V1, 2),
    {error, conflict} = kylix_kv:compare_and_set(hits, "v", V1, 3),
    {error, conflict} = kylix_kv:delete(hits, "v", V1),
    {ok, 2, V2} = kylix_kv:get_versioned(hits, "v"),
    ok = kylix_kv:delete(hits, "v", V2),
    {error, not_found} = kylix_kv:compare_and_set(hits, "v", V2, 3),
    {error, not_found} = kylix_kv:delete(hits, "v", V2),
    %% One that comes back is not the one that was there, though it has the same value.
    ok = kylix_kv:put(hits, "v", 2),
    {error, conflict} = kylix_kv:compare_and_set(hits, "v", V2, 3),
    {error, conflict} = kylix_kv:compare_and_set(hits, "v", V1, 3),
    ok.

-spec ending() -> ok.
ending() ->
    %% hits has a ttl of one second.
    ok = kylix_kv:put(hits, "default", 1),
    ok = kylix_kv:put(hits, "never", 1, #{ttl => none}),
    ok = kylix_kv:put(hits, "later", 1, #{ttl => 60}),
    ok = kylix_kv:put(nodes, "n", ?NODE, #{ttl => 1}),
    timer:sleep(600),
    %% Another value does not make it last longer.
    ok = kylix_kv:put(hits, "default", 2),
    {ok, 3} = kylix_kv:increment(hits, "default"),
    ok = kylix_kv:put(hits, "again", 1),
    timer:sleep(600),
    {error, not_found} = kylix_kv:get(hits, "default"),
    {error, not_found} = kylix_kv:get(nodes, "n"),
    {ok, 1} = kylix_kv:get(hits, "again"),
    [{"again", 1}, {"later", 1}, {"never", 1}] = lists:sort(kylix_kv:entries(hits)),
    %% It is not there: who wants a new one gets it, with a new end.
    ok = kylix_kv:put(hits, "default", 9, #{if_absent => true}),
    {ok, 9} = kylix_kv:get(hits, "default"),
    ok = kylix_kv:put(hits, "later", 2, #{ttl => 1}),
    ok = kylix_kv:put(hits, "default", 9, #{ttl => none}),
    timer:sleep(1100),
    {error, not_found} = kylix_kv:get(hits, "later"),
    {ok, 9} = kylix_kv:get(hits, "default"),
    ok.

-spec contention() -> ok.
contention() ->
    Me = self(),
    Pids = [spawn_link(fun() -> Me ! {self(), [increased() || _ <- lists:seq(1, 25)]} end) || _ <- lists:seq(1, 8)],
    [receive {Pid, All} -> true = lists:all(X -> X, All) after 60000 -> error(late) end || Pid <- Pids],
    {ok, 200} = kylix_kv:get(hits, "all"),
    %% Of many that create it, one did.
    [spawn_link(fun() -> Me ! {created, kylix_kv:put(hits, "one", N, #{if_absent => true})} end) || N <- lists:seq(1, 20)],
    [ok] = [ok || _ <- lists:seq(1, 20), (receive {created, R} -> R after 60000 -> late end) === ok],
    ok.

-spec increased() -> boolean().
increased() -> case kylix_kv:increment(hits, "all") of {ok, _} -> true; {error, Why} -> error(Why) end.

%% What the compiler cannot see comes from outside.
-spec outside(X) -> dynamic() when X :: dynamic().
outside(X) -> X.

-spec other_types() -> ok.
other_types() ->
    {error, invalid_key} = kylix_kv:put(hits, outside(5), 1),
    {error, invalid_key} = kylix_kv:get(spots, outside("a")),
    {error, invalid_value} = kylix_kv:put(spots, {"a", 1}, outside(101)),
    {error, invalid_value} = kylix_kv:put(nodes, "a", outside(#{name => "a"})),
    {error, invalid_value} = kylix_kv:put(nodes, "a", outside(#{name => "a", status => gone})),
    {error, not_found} = kylix_kv:get(nodes, "a"),
    {error, too_large} = kylix_kv:put(hits, binary:copy("k", 2000), 1),
    {error, too_large} = kylix_kv:put(nodes, "a", #{name => binary:copy("x", 1100000), status => ready}),
    %% The type of the values is another one now: it is not taken for one of these, nor for nothing.
    ok = kylix_kv:put(nodes, "a", #{name => "a", status => ready}),
    case kylix_kv:exists(old_nodes, "a") of
        %% What is in memory is of one store only.
        {ok, false} -> ok;
        {ok, true} ->
            {error, invalid_value} = kylix_kv:get(old_nodes, "a"),
            {error, invalid_value} = kylix_kv:scan(old_nodes),
            ok = kylix_kv:put(old_nodes, "a", #{name => "a", status => "up"}),
            {error, invalid_value} = kylix_kv:get(nodes, "a")
    end,
    ok = kylix_kv:delete(nodes, "a"),
    %% Two stores with the same key are two entries.
    ok = kylix_kv:put(nodes, "x", ?NODE),
    {error, not_found} = kylix_kv:get(hits, "x"),
    ok.

-spec pages() -> ok.
pages() ->
    Keys = [~f"key-{{N:03d}}" || N <- lists:seq(1, 25)],
    [ok = kylix_kv:put(hits, K, 1) || K <- lists:reverse(Keys)],
    {ok, #{entries := First, next := Next}} = kylix_kv:scan(hits, #{limit => 10}),
    true = First =/= [] andalso length(First) =< 10,
    %% What changes in the middle does not make another one be missed nor come twice.
    [ok = kylix_kv:delete(hits, K) || {K, _} <- First],
    ok = kylix_kv:put(hits, "zzz", 1),
    Rest = left(Next),
    Keys = lists:sort([K || {K, _} <- First ++ Rest, K =/= "zzz"]),
    {ok, #{entries := [], next := none}} = kylix_kv:scan(spots),
    {badarg, _} = reason(() -> kylix_kv:scan(hits, #{limit => 1001})),
    ok.

-spec left(dynamic()) -> [{string(), integer()}].
left(none) -> [];
left(Cursor) ->
    {ok, #{entries := Entries, next := Next}} = kylix_kv:scan(hits, #{limit => 4, cursor => Cursor}),
    Entries ++ left(Next).

-spec queries() -> ok.
queries() ->
    [ok = kylix_kv:put(nodes, N, #{name => N, status => S, load => L}) || {N, S, L} <- [{"a", ready, 10}, {"b", not_ready, 20}, {"c", ready, 30}]],
    ["c", "a"] = [from N in nodes where N.status === ready orderby N.load desc select N.name],
    [40] = [from {K, N} in kylix_kv:entries(nodes) where K === "b" select N.load * 2],
    [ok = kylix_kv:put(hits, <<K>>, 1) || K <- "abc".to_charlist()],
    3 = length([from N in hits select N]),
    ok = kylix_kv:put(hits, "d", 1),
    {query_error, {too_many_rows, 'hits'}} = reason(() -> [from N in hits select N]),
    ok.

-spec reason(() -> dynamic()) -> dynamic().
reason(F) -> try F() of _ -> none catch error:Why -> Why end.

%% ---- Of one provider

-spec its_limit(string()) -> ok.
its_limit(Provider) ->
    ok = opened(#{provider => Provider, max_entries => 3}),
    [ok = kylix_kv:put(hits, <<K>>, 1, #{ttl => 1}) || K <- "abc".to_charlist()],
    {error, full} = kylix_kv:put(hits, "d", 1),
    ok = kylix_kv:put(hits, "a", 2),
    timer:sleep(1100),
    ok = kylix_kv:put(hits, "d", 1),
    ok.

-spec watching(string()) -> ok.
watching(Provider) ->
    ok = opened(#{provider => Provider}),
    {ok, W} = kylix_kv:watch(hits),
    ok = kylix_kv:put(hits, "a", 1),
    ok = kylix_kv:delete(hits, "a"),
    {put, "a", 1} = next(),
    {delete, "a"} = next(),
    none = kylix_kv:change_of(hits, outside({other, 1})),
    ok = kylix_kv:unwatch(hits, W),
    ok = kylix_kv:put(hits, "a", 1),
    receive {kylix_kv, _, _} = M -> error({M, after_unwatch}) after 100 -> ok end.

-spec next() -> dynamic().
next() -> receive {kylix_kv, _, _} = M -> (case kylix_kv:change_of(hits, M) of none -> error({unknown, M}); C -> C end) after 5000 -> none end.

-spec memory_lost() -> ok.
memory_lost() ->
    ok = opened(#{provider => "memory"}),
    ok = kylix_kv:put(hits, "a", 1),
    #{state := #{pid := Pid}} = persistent_term:get({kylix_kv, ?MODULE, 'hits'}),
    exit(Pid, kill),
    timer:sleep(50),
    {error, unavailable} = kylix_kv:get(hits, "a"),
    {error, unavailable} = kylix_kv:put(hits, "a", 1),
    {error, unavailable} = kylix_kv:scan(hits),
    {error, unavailable} = kylix_kv:exists(hits, "a"),
    ok.

-spec sqlite_durable() -> ok.
sqlite_durable() ->
    Options = #{provider => "sqlite", url => "sqlite://./kv/durable.db"},
    ok = opened(Options),
    ok = kylix_kv:put(nodes, "n", ?NODE),
    ok = kylix_kv:put(hits, "short", 1, #{ttl => 1}),
    {ok, Node, Version} = kylix_kv:get_versioned(nodes, "n"),
    ok = closed(),
    {no_store, {?MODULE, 'nodes'}} = reason(() -> kylix_kv:get(nodes, "n")),
    timer:sleep(1100),
    ok = opened(Options),
    {ok, Node, Version} = kylix_kv:get_versioned(nodes, "n"),
    {error, not_found} = kylix_kv:get(hits, "short"),
    #{durable := true, replicated := false, watch := false} = kylix_kv:capabilities(nodes),
    {error, unsupported} = kylix_kv:watch(nodes),
    ok.

%% Each store here has its own connection, as another program would.
-spec sqlite_shared() -> ok.
sqlite_shared() ->
    ok = opened(#{provider => "sqlite", url => "sqlite://./kv/shared.db"}, #{nodes => #{namespace => "same"}, old_nodes => #{namespace => "same"}}),
    Me = self(),
    [spawn_link(fun() -> Me ! {created, kylix_kv:put(nodes, ~f"{{N}}", ?NODE, #{if_absent => true})} end) || N <- lists:seq(1, 20)],
    [spawn_link(fun() -> Me ! {created, kylix_kv:put(old_nodes, ~f"{{N}}", #{name => "n", status => "s"}, #{if_absent => true})} end) || N <- lists:seq(1, 20)],
    Results = [receive {created, R} -> R after 60000 -> late end || _ <- lists:seq(1, 40)],
    {20, 20} = {length([1 || ok <- Results]), length([1 || {error, conflict} <- Results])},
    ok.

-spec sqlite_wrong() -> ok.
sqlite_wrong() ->
    ok = file:write_file(~s"kv/wrong.db", binary:copy("not a database ", 1000)),
    {error, Why} = opened(#{provider => "sqlite", url => "sqlite://./kv/wrong.db"}),
    contains(Why, "kv.nodes: the database does not open"),
    {error, None} = opened(#{provider => "sqlite"}),
    contains(None, "url: it is needed"),
    ok.

-spec redis_absent() -> ok.
redis_absent() ->
    {error, Why} = opened(#{provider => "redis", url => "redis://user:s3cret@127.0.0.1:1/0", timeout => 1}),
    contains(Why, "kv.nodes: 127.0.0.1:1 does not answer"),
    nomatch = binary:match(Why, "s3cret"),
    %% Somebody that is not Redis
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> {ok, C} = gen_tcp:accept(L), _ = gen_tcp:recv(C, 0), _ = gen_tcp:send(C, "HTTP/1.1 400 Bad Request\r\n\r\n"), timer:sleep(3000) end),
    {error, Other} = opened(#{provider => "redis", url => ~f"redis://127.0.0.1:{{Port}}", timeout => 1}),
    contains(Other, "the server does not answer: protocol"),
    exit(Pid, kill),
    ok = gen_tcp:close(L).

-spec asked(options(), [[iodata()]]) -> [dynamic()].
asked(#{url := Url, password := Password}, Commands) ->
    {ok, Conn} = kylix_redis:connect(Url, #{timeout => 2000, password => Password}),
    {ok, Replies, Conn1} = kylix_redis:ask(Conn, Commands),
    ok = kylix_redis:close(Conn1),
    Replies.

-define(PREFIX, <<"kylix:{kylix_kv_test/hits}:">>).

-spec redis_others(options()) -> ok.
redis_others(Options) ->
    ok = opened(Options),
    emptied(),
    ok = kylix_kv:put(hits, "a", 1, #{ttl => 100}),
    [Ttl, "OK", "OK"] = asked(Options, [["PTTL", [?PREFIX, "e:sa"]], ["SET", [?PREFIX, "e:sbad"], "short"], ["SET", [?PREFIX, "e:sbad2"], binary:copy("x", 100)]]),
    true = Ttl > 90000 andalso Ttl =< 100000,
    {error, invalid_value} = kylix_kv:get(hits, "bad"),
    {error, invalid_value} = kylix_kv:get(hits, "bad2"),
    %% The connections end, and the next request makes another.
    [_] = asked(Options, [["CLIENT", "KILL", "TYPE", "normal"]]),
    {ok, 1} = kylix_kv:get(hits, "a"),
    [_] = asked(Options, [["CLIENT", "KILL", "TYPE", "normal"]]),
    ok = kylix_kv:put(hits, "a", 2),
    {ok, 2} = kylix_kv:get(hits, "a"),
    #{shared := true, durable := false} = kylix_kv:capabilities(hits),
    [_] = asked(Options, [["DEL", [?PREFIX, "e:sbad"], [?PREFIX, "e:sbad2"]]]),
    ok.

-spec redis_swept(options()) -> ok.
redis_swept(Options) ->
    ok = opened(Options),
    emptied(),
    [ok = kylix_kv:put(hits, <<K>>, 1, #{ttl => 1}) || K <- "abc".to_charlist()],
    ok = kylix_kv:put(hits, "c", 1, #{ttl => none}),
    timer:sleep(1200),
    #{state := #{pid := Pid}} = persistent_term:get({kylix_kv, ?MODULE, 'hits'}),
    Pid ! sweep,
    [{"c", 1}] = kylix_kv:entries(hits),
    [1, 0] = asked(Options, [["ZCARD", [?PREFIX, "i"]], ["ZCARD", [?PREFIX, "x"]]]),
    ok.

-spec redis_password(string()) -> ok.
redis_password(Url) ->
    {error, Wrong} = opened(#{provider => "redis", url => Url, password => "other-one"}),
    contains(Wrong, "kv.nodes: the server refused: WRONGPASS"),
    nomatch = binary:match(Wrong, "other-one"),
    {error, None} = opened(#{provider => "redis", url => Url}),
    contains(None, "the server refused: NOAUTH"),
    ok.

-spec redis_stops(options(), charlist()) -> ok.
redis_stops(Options, Id) ->
    ok = opened(Options),
    ok = kylix_kv:put(hits, "a", 1),
    _ = os:cmd(~s"docker pause " ++ Id),
    {error, unavailable} = kylix_kv:get(hits, "a"),
    {error, unavailable} = kylix_kv:put(hits, "a", 5),
    _ = os:cmd(~s"docker unpause " ++ Id),
    {ok, 1} = kylix_kv:get(hits, "a"),
    _ = os:cmd(~s"docker rm -f " ++ Id),
    {error, unavailable} = kylix_kv:get(hits, "a"),
    {error, unavailable} = kylix_kv:delete(hits, "a"),
    ok.

%% A server that answers until the EXEC, and then nothing: nobody knows whether it was done.
-spec redis_ambiguous() -> ok.
redis_ambiguous() ->
    {ok, L} = gen_tcp:listen(0, [binary, {active, false}, {ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(L),
    Pid = spawn(fun() -> {ok, C} = gen_tcp:accept(L), half_answered(C) end),
    ok = kylix_kv:open(?MODULE, [{?MODULE, 'hits'}], #{"hits" => #{provider => "redis", url => ~f"redis://127.0.0.1:{{Port}}", timeout => 1}}),
    {error, timeout} = kylix_kv:put(hits, "a", 1),
    exit(Pid, kill),
    ok = gen_tcp:close(L).

-spec half_answered(gen_tcp:socket()) -> ok.
half_answered(C) ->
    case gen_tcp:recv(C, 0) of
        {ok, Asked} ->
            _ = gen_tcp:send(C, case {binary:match(Asked, "EXEC"), binary:match(Asked, "INCR")} of
                {nomatch, nomatch} -> "+OK\r\n+PONG\r\n";
                {nomatch, _} -> "+OK\r\n*2\r\n$1\r\n1\r\n$1\r\n0\r\n$-1\r\n:1\r\n";
                _ -> "+OK\r\n"
            end),
            half_answered(C);
        {error, _} -> ok
    end.

%% ---- The programs. The folders are the ones of the standard layout.

-type files() :: [{Name :: string(), Text :: string()}].

-spec started(atom(), files()) -> dynamic().
started(App, Files) ->
    ok = built(App, Files),
    try {ok, App:main([])} catch error:{config_error, #{message := Message}} -> {error, Message} end.

-spec built(atom(), files()) -> ok.
built(App, Files) ->
    ok = kylix_config:remove(App),
    Root = filename:absname(~s"kv/" ++ atom_to_list(App)),
    _ = file:del_dir_r(Root),
    [begin
        File = filename:join([Root, ~s"src/main", (filename:extension(Name) === ".ks" ? ~s"kylix" : ~s"resources"), Name.to_charlist()]),
        ok = filelib:ensure_dir(File),
        ok = file:write_file(File, Text)
    end || {Name, Text} <- Files],
    Ebin = Root ++ ~s"/build/ebin",
    ok = filelib:ensure_path(Ebin),
    _ = code:add_patha(Ebin),
    [begin
        {ok, Erlang} = kylix_ks:file(F),
        Out = filename:join([Root, ~s"build", filename:basename(F, ~s".ks") ++ ~s".erl"]),
        ok = file:write_file(Out, Erlang),
        {ok, M} = compile:file(Out, [{outdir, Ebin}, return_errors, nowarn_types]),
        _ = code:purge(M),
        {module, M} = code:load_file(M)
    end || F <- filelib:wildcard(Root ++ ~s"/src/main/kylix/**/*.ks")],
    ok.

-spec contains(string(), string()) -> ok.
contains(Text, Part) -> binary:match(Text, Part) !== nomatch orelse error({Text, no, Part}), ok.

-define(SHOP, <<"-module(kvt_shop).\n-export([sold/2, missing/0]).\n"
    "-type product :: #{name := string, price := float, stock := non_neg_integer}.\n"
    "-kv(products, string, product).\n-kv(sales, string, integer).\n"
    "-spec sold(string(), integer()) -> {ok, integer()} | {error, kylix_kv:kv_error}.\nsold(Id, N) ->\n"
    "    {ok, _} = kylix_kv:update(products, Id, P -> P#{stock := P.stock - N}),\n    kylix_kv:increment(sales, Id, N).\n"
    "-spec missing() -> [string()].\nmissing() -> [from P in products where P.stock === 0 select P.name].\n">>).

%% The stores are in one module, the configuration in another, and a third one uses them.
-spec application() -> ok.
application() ->
    Main = fun(More) -> <<"-module(kvt).\n-export([main/1]).\n", More/binary,
        "-spec main([charlist()]) -> {[string()], integer(), boolean()}.\nmain(_) ->\n"
        "    ok = kylix_kv:put(products, \"P-1\", #{name => \"Teclado\", price => 149.9, stock => 2}),\n"
        "    ok = kylix_kv:put(products, \"P-2\", #{name => \"Mouse\", price => 49.9, stock => 9}),\n"
        "    {ok, N} = kvt_shop:sold(\"P-1\", 2),\n    {kvt_shop:missing(), N, (kylix_kv:capabilities(products)).durable}.\n">> end,
    %% Without a configuration they are in memory.
    {ok, {["Teclado"], 2, false}} = started(kvt, [{"kvt.ks", Main("")}, {"shop/kvt_shop.ks", ?SHOP}]),
    With = "-type app_config() :: #{port := pos_integer(), kv := kylix_kv:config()}.\n-configfile(config, app_config).\n"
        "-spec config.loaded(app_config()) -> ok.\nconfig.loaded(#{port := 81}) -> error(\"not 81\");\nconfig.loaded(_) -> ok = kylix_kv:put(sales, \"P-1\", 5).\n",
    Files = fun(Yaml) -> [{"kvt.ks", Main(With)}, {"shop/kvt_shop.ks", ?SHOP}, {"application.yaml", Yaml}] end,
    Yaml = <<"port: 80\nkv:\n  products:\n    provider: sqlite\n    url: \"${KVT_URL:sqlite://./kv/app.db}\"\n  sales:\n    provider: memory\n    max-entries: 10\n    ttl: 1h\n    max-rows: 50\n">>,
    %% Another provider, the same program. The hook of the configuration has the stores already.
    {ok, {["Teclado"], 7, true}} = started(kvt, Files(Yaml)),
    %% When the hook fails nothing stays open.
    {error, "application.yaml: not 81"} = started(kvt, Files(binary:replace(Yaml, "80", "81"))),
    none = persistent_term:get({kylix_kv, kvt_shop, sales}, none),
    ok = kylix_config:remove(kvt),
    ok.

-spec configuration() -> ok.
configuration() ->
    Wrong = fun(Yaml) ->
        {error, Why} = started(kvw, [{"application.yaml", Yaml}, {"kvw.ks", "-module(kvw).\n-export([main/1]).\n-kv(seen, string, integer).\n-kv(left, string, integer).\n"
            "-type app_config() :: #{kv := kylix_kv:config()}.\n-configfile(config, app_config).\n-spec main([charlist()]) -> ok.\nmain(_) -> ok = kylix_kv:put(seen, \"a\", 1).\n"}]),
        Why
    end,
    Left = "kv:\n  left: {provider: memory}\n",
    contains(Wrong(Left), "application.yaml: kv.seen: it is not in the configuration"),
    contains(Wrong(<<Left/binary, "  seen: {provider: memory}\n  other: {provider: memory}\n">>), "kv.other: the application has no such store"),
    contains(Wrong(<<Left/binary, "  seen: {provider: nothing}\n">>), "kv.seen: there is no provider nothing"),
    contains(Wrong(<<Left/binary, "  seen: {provider: lists}\n">>), "kv.seen: there is no provider lists"),
    contains(Wrong(<<Left/binary, "  seen: {provider: memory, url: \"redis://u:s3cret@h\"}\n">>), "kv.seen: the provider memory has no url"),
    contains(Wrong(<<Left/binary, "  seen: {provider: memory, siz: 1}\n">>), "kv.seen.siz: there is no such key"),
    contains(Wrong(<<Left/binary, "  seen: {provider: memory, ttl: soon}\n">>), "kv.seen.ttl: expected"),
    ok.

-spec wrong_programs() -> ok.
wrong_programs() ->
    Failed = fun(More) ->
        Text = <<"-module(kvx).\n-export([run/0]).\n-type product :: #{name := string, stock := non_neg_integer}.\n-kv(products, string, product).\n-kv(counts, string, integer).\n", More/binary>>,
        case kylix_ks:translate(Text, ~s"kvx.ks", #{}) of
            {error, #{code := Code, message := Message}} -> {Code, Message.to_binary()};
            {ok, Erlang} ->
                ok = file:write_file(~s"kv/kvx.erl", Erlang),
                case compile:file(~s"kv/kvx.erl", [{outdir, ~s"kv"}, return, type_errors]) of
                    {error, Errors, Warnings} -> [{_, [{_, M, Why} | _]} | _] = Errors ++ Warnings, {type, unicode:characters_to_binary(M:format_error(Why))};
                    {ok, _, _} -> compiled
                end
        end
    end,
    Run = fun(Body) -> Failed(<<"-spec run() -> dynamic().\nrun() -> ", Body/binary, ".\n">>) end,
    compiled = Run("kylix_kv:put(products, \"a\", #{name => \"a\", stock => 1})"),
    {type, <<"argument ", _/binary>>} = Run("kylix_kv:put(products, 5, #{name => \"a\", stock => 1})"),
    {type, <<"argument ", _/binary>>} = Run("kylix_kv:put(products, \"a\", #{stock => 1})"),
    {type, <<"argument ", _/binary>>} = Run("kylix_kv:put(products, \"a\", #{name => \"a\", stock => -1})"),
    {type, <<"argument ", _/binary>>} = Run("kylix_kv:increment(products, \"a\")"),
    [begin
        {"KYLIX-KV-INVALID", Message} = Failed(Text),
        contains(Message, Part)
    end || {Text, Part} <- [
        {"-spec run() -> dynamic().\nrun() -> products.name.\n", "the store products has no fields"},
        {"-spec run() -> dynamic().\nrun() -> case self() of products -> 1 end.\n", "for the atom, write 'products'"},
        {"-spec run() -> dynamic().\nrun() -> if products === 1 -> 1 end.\n", "cannot be read in a guard"},
        {"-kv(products, string, integer).\n", "is there twice"},
        {"-kv(principal, string, integer).\n", "this name is of Kylix"},
        {"-kv(session, string, integer).\n", "this name is of Kylix"},
        {"-kv(a, string, nothing).\n", "there is no type nothing"},
        {"-kv(a, string, any).\n", "says nothing"},
        {"-kv(a, string, [integer]).\n", "declare a -type"},
        {"-kv(a, string).\n", "takes a name, the type of the key and the type of the value"},
        {"-type c() :: #{kv := map}.\n-configfile(products, c).\n-spec main([charlist()]) -> ok.\nmain(_) -> ok.\n", "there is a -configfile with this name"},
        {"-type c() :: #{kv := #{a := integer}}.\n-configfile(conf, c).\n-spec main([charlist()]) -> ok.\nmain(_) -> ok.\n", "is of the type kylix_kv:config()"}
    ]],
    ok.

-spec atoms() -> ok.
atoms() ->
    ok = opened(#{provider => "memory"}),
    'hits' = hits_atom(),
    #{hits := 1} = #{hits => 1},
    3 = hits(3),
    X = #{hits => 2},
    2 = X.hits,
    ok.

-spec hits_atom() -> atom().
hits_atom() -> 'hits'.

-spec hits(integer()) -> integer().
hits(N) -> N.
