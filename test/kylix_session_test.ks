%% The sessions (#255): the service with each provider, and an application of kylix_flash with -session and the local accounts.
%% run/0 needs nothing; redis/0 starts a server of Redis with docker, on a port of its own, and stops it. The login by a server of
%% identity is in kylix_login_test.
-module(kylix_session_test).
-use_helper([kylix_request, kylix_response]).
-export([run/0, redis/0]).
-export([read/1, theme/1, count/1, tag/1, out/1, wrong/1, child/1, twice/1, parts/1, open/1]).

-type kept() :: #{theme => string(), n => integer(), tags => [string()]}.
-session(kept).

-auth(#{default => deny}).
-policy({signed, #{authenticated => true}}).
-route(#{path => "/read", methods => [get], handler => read, policy => signed}).
-route(#{path => "/theme/<string:to>", methods => [post], handler => theme, policy => signed}).
-route(#{path => "/count/<int:to>", methods => [post], handler => count, policy => signed}).
-route(#{path => "/tag", methods => [post], handler => tag, policy => signed}).
-route(#{path => "/out", methods => [post], handler => out, policy => signed}).
-route(#{path => "/wrong", methods => [post], handler => wrong, policy => signed}).
-route(#{path => "/child", methods => [get], handler => child, policy => signed}).
-route(#{path => "/twice", methods => [post], handler => twice, policy => signed}).
-route(#{path => "/parts", methods => [get], handler => parts, policy => signed}).
-route(#{path => "/open", methods => [get], handler => open, policy => public}).

-define(PASSWORD, "uma frase longa da ana").

-type store() :: kylix_session:store().
-type jar() :: #{binary() => binary()}.
-type app() :: #{wsgi := kylix_flash:application(), provider := kylix_security:provider_handle(), accounts := kylix_local_auth:accounts()}.
-type test() :: {string(), fun(() -> ok)}.

%% ------------------------------------------------------------------
%% The application
%% ------------------------------------------------------------------

-spec read(kylix_flash:request()) -> binary().
read(_) -> ~f"{{session.subject.id === principal.subject.id}} {{session.data?.theme ?? \"none\"}} {{session.data?.n ?? 0}}".

-spec theme(kylix_flash:request()) -> binary().
theme(Req) ->
    ok = kylix_session:update(#{theme => Req.args.to}),
    session.data?.theme ?? "none".

-spec count(kylix_flash:request()) -> binary().
count(Req) -> ok = kylix_session:update(#{n => Req.args.to}), "ok".

-spec tag(kylix_flash:request()) -> binary().
tag(_) ->
    Big = binary:copy("x", 70000),
    {error, too_large} = kylix_session:update(#{tags => [Big]}),
    ok = kylix_session:update(#{tags => ["a", "b"]}),
    integer_to_binary(length(session.data?.tags ?? [])).

-spec out(kylix_flash:request()) -> binary().
out(_) -> ok = kylix_session:revoke(), "ok".

%% The type is looked at where the compiler cannot.
-spec wrong(kylix_flash:request()) -> binary().
wrong(_) ->
    Other = json:decode("{\"n\": 1}"),
    try kylix_session:update(Other) === ok ? "changed" : "error" catch error:_ -> "badtype" end.

-spec child(kylix_flash:request()) -> binary().
child(_) ->
    Me = self(),
    _ = spawn(fun() -> Me ! {child, nobody()} end),
    receive {child, Answer} -> Answer end.

%% What one part of the request changes is there for the next one.
-spec twice(kylix_flash:request()) -> kylix_flash:response().
twice(_) ->
    ok = kylix_session:update(#{theme => "of the first"}),
    kylix_flash:stream(once()).

-spec parts(kylix_flash:request()) -> kylix_flash:response().
parts(_) -> kylix_flash:stream(once()).

-spec once() -> kylix_flash:next().
once() -> fun() -> {session.data?.theme ?? "none", () -> done} end.

-spec open(kylix_flash:request()) -> binary().
open(_) -> nobody().

-spec nobody() -> binary().
nobody() -> try session.id catch error:{no_context, 'session'} -> "nobody" end.

%% ------------------------------------------------------------------
%% The tests
%% ------------------------------------------------------------------

-spec run() -> ok.
run() ->
    _ = file:del_dir_r(~s"session"),
    ok = filelib:ensure_path(~s"session"),
    File = #{provider => "sqlite", url => "sqlite://./session/contract.db"},
    report("session", contract("memory", #{provider => "memory"}) ++ contract("sqlite", File) ++ shared("sqlite", File) ++ [
        {"another type of data", fun older/0}, {"without the store", fun unavailable/0}, {"nobody", fun without/0}, {"the atom is still an atom", fun atoms/0},
        {"sqlite: with the accounts", fun with_accounts/0}, {"the configuration", fun configuration/0}]).

-spec redis() -> ok.
redis() ->
    Id = string:trim(os:cmd(~s"docker run -d --rm -p 127.0.0.1::6379 redis:alpine redis-server --requirepass s3cret")),
    64 = length(Id),
    try
        [Port | _] = lists:reverse(string:split(string:trim(os:cmd(~s"docker port " ++ Id ++ ~s" 6379/tcp")), ~s":")),
        Store = #{provider => "redis", url => ~f"redis://127.0.0.1:{{Port}}/0", password => "s3cret", timeout => 2},
        ok = answering(Store, 50),
        report("session, redis", contract("redis", Store) ++ shared("redis", Store) ++ [{"redis: when it stops", fun() -> stopped(Store, Id) end}])
    after os:cmd(~s"docker rm -f " ++ Id)
    end.

-spec answering(store(), non_neg_integer()) -> ok.
answering(Store, Left) ->
    case kylix_session:open(Store, limits("probe", 10, 10)) of
        {ok, Sessions} -> kylix_session:close(Sessions);
        {error, _} when Left > 0 -> timer:sleep(200), answering(Store, Left - 1)
    end.

-spec report(string(), [test()]) -> ok.
report(What, Tests) ->
    ok = logger:set_primary_config(level, none),
    Bad = [N || {N, F} <- Tests, not passed(N, F)],
    io:format("~ts: ~w of ~w passed~n", [What, length(Tests) - length(Bad), length(Tests)]),
    Bad === [] orelse halt(1),
    ok.

-spec passed(string(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() === ok
    catch C:R:St -> io:format("FAILED ~ts: ~0tp~n~tp~n", [Name, {C, R}, lists:sublist(St, 5)]), false
    end.

-spec contract(string(), store()) -> [test()].
contract(Name, Store) ->
    [{~f"{{Name}}: {{What}}", fun() -> F(Store) end} || {What, F} <- [
        {"a session", fun life/1}, {"it ends", fun ends/1}, {"of one person", fun many/1}, {"who renews", fun renewal/1}, {"what is kept", fun secret/1},
        {"an application", fun application/1}, {"at the same time", fun together/1}, {"passwords and accounts", fun accounts/1}]].

-spec shared(string(), store()) -> [test()].
shared(Name, Store) -> [{~f"{{Name}}: two programs", fun() -> programs(Store) end}, {~f"{{Name}}: after it closes", fun() -> durable(Store) end}].

-spec limits(string(), pos_integer(), pos_integer()) -> kylix_session:limits().
limits(Name, Idle, Absolute) -> #{idle_timeout => Idle, absolute_timeout => Absolute, namespace => ~f"{{Name}}-{{erlang:unique_integer([positive])}}"}.

-spec ana() -> kylix_security:subject().
ana() -> #{issuer => "test", id => "ana"}.

-spec life(store()) -> ok.
life(Store) ->
    {ok, S} = kylix_session:open(Store, limits("life", 60, 120)),
    Before = erlang:system_time(millisecond),
    {ok, #{token := A, session := Made}} = kylix_session:create(S, ana(), #{secret => 1}),
    {ok, #{token := B}} = kylix_session:create(S, ana(), #{secret => 2}),
    43 = byte_size(A),
    #session{subject = #{id := "ana"}, created_at = At, expires_at = Until, last_accessed = At, data = #{}, id = Id} = Made,
    true = At >= Before andalso Until === At + 120000 andalso Id =/= A,
    {ok, #{session := #session{id = Id, created_at = At}, private := #{secret := 1}}} = kylix_session:find(S, A),
    {ok, #{private := #{secret := 2}}} = kylix_session:find(S, B),
    <<First, Rest/binary>> = A,
    [{error, not_found} = kylix_session:find(S, T) || T <- ["", "x", <<(First bxor 1), Rest/binary>>, <<A/binary, "=">>, kylix_jwt:encode64(crypto:hash(sha256, A))]],
    %% The same session with another token
    {ok, C} = kylix_session:rotate(S, A),
    {error, not_found} = kylix_session:find(S, A),
    {error, not_found} = kylix_session:rotate(S, A),
    {ok, #{session := #session{id = Id, expires_at = Until}, private := #{secret := 1}}} = kylix_session:find(S, C),
    {ok, #{secret := 1}} = kylix_session:drop(S, C),
    none = kylix_session:drop(S, C),
    {error, not_found} = kylix_session:find(S, C),
    {ok, _} = kylix_session:find(S, B),
    kylix_session:close(S).

-spec ends(store()) -> ok.
ends(Store) ->
    {ok, Idle} = kylix_session:open(Store, limits("idle", 2, 60)),
    {ok, Absolute} = kylix_session:open(Store, limits("absolute", 60, 3)),
    [{ok, #{token := Used}}, {ok, #{token := Left}}] = [kylix_session:create(Idle, ana(), #{}) || _ <- [1, 2]],
    {ok, #{token := Short}} = kylix_session:create(Absolute, ana(), #{}),
    [begin timer:sleep(1000), {ok, _} = kylix_session:find(Idle, Used) end || _ <- lists:seq(1, 4)],
    {error, not_found} = kylix_session:find(Idle, Left),
    {error, not_found} = kylix_session:find(Absolute, Short),
    {error, not_found} = kylix_session:rotate(Absolute, Short),
    kylix_session:close(Idle),
    kylix_session:close(Absolute).

%% Only the newest ones of the same person, also when they come in at the same time.
-spec many(store()) -> ok.
many(Store) ->
    {ok, S} = kylix_session:open(Store, limits("many", 60, 60)),
    New = fun(Who) -> {ok, #{token := T}} = kylix_session:create(S, Who, #{}), T end,
    Is = fun(T) -> element(1, kylix_session:find(S, T)) === ok end,
    Other = New(#{issuer => "tes", id => "tana"}),
    Tokens = [New(ana()) || _ <- lists:seq(1, 23)],
    [false, false, false, true | _] = [Is(T) || T <- Tokens],
    20 = length([T || T <- Tokens, Is(T)]),
    Me = self(),
    Pids = [spawn_link(fun() -> Me ! {self(), New(ana())} end) || _ <- lists:seq(1, 15)],
    20 = length([T || T <- Tokens ++ [receive {P, T} -> T end || P <- Pids], Is(T)]),
    true = Is(Other),
    kylix_session:close(S).

%% One asks the server, and the others have its answer. What fails changes nothing.
-spec renewal(store()) -> ok.
renewal(Store) ->
    {ok, S} = kylix_session:open(Store, limits("renewal", 60, 60)),
    {ok, #{token := T}} = kylix_session:create(S, ana(), #{n => 0}),
    {ok, Seen} = kylix_session:find(S, T),
    Times = counters:new(1, []),
    Change = fun(#{n := N}) -> counters:add(Times, 1, 1), timer:sleep(50), {ok, #{n => N + 1}} end,
    Me = self(),
    Pids = [spawn_link(fun() -> Me ! {self(), kylix_session:renew(S, T, Seen, Change)} end) || _ <- lists:seq(1, 20)],
    [{ok, #{n := 1}} = receive {P, Answer} -> Answer end || P <- Pids],
    1 = counters:get(Times, 1),
    {ok, Now} = kylix_session:find(S, T),
    {error, unavailable} = kylix_session:renew(S, T, Now, _ -> {error, unavailable}),
    {error, unavailable} = kylix_session:renew(S, T, Now, _ -> error(oops)),
    {ok, #{private := #{n := 1}}} = kylix_session:find(S, T),
    %% The lock is not left behind.
    {ok, #{n := 2}} = kylix_session:renew(S, T, Now, Change),
    {ok, Last} = kylix_session:find(S, T),
    {error, not_found} = kylix_session:renew(S, T, Last, _ -> {error, ended}),
    {error, not_found} = kylix_session:find(S, T),
    kylix_session:close(S).

%% Who reads the store has no token, and nothing of what is in a session.
-spec secret(store()) -> ok.
secret(Store) ->
    {ok, #{store := #{provider := Provider, state := State}} = S} = kylix_session:open(Store, limits("secret", 60, 60)),
    {ok, #{token := T}} = kylix_session:create(S, #{issuer => "the-issuer", id => "the-subject"}, #{refresh => "the-refresh-token"}),
    {ok, Entries, _} = Provider:scan(State, none, 100),
    2 = length(Entries),
    All = iolist_to_binary([[K, V] || {K, #{value := V}} <- Entries]),
    [nomatch = binary:match(All, X) || X <- [T, base64:decode(T, #{mode => urlsafe, padding => false}), "the-issuer", "the-subject", "refresh"]],
    %% One that was put in the place of another one does not open.
    {ok, #{token := U}} = kylix_session:create(S, ana(), #{}),
    Key = fun(Token) -> <<"s", (crypto:hash(sha256, Token))/binary>> end,
    {ok, #{value := Of}} = Provider:read(State, Key(U)),
    {ok, _} = Provider:change(State, Key(T), {put, Of, any, {set, none}}),
    {error, not_found} = kylix_session:find(S, T),
    kylix_session:close(S).

-spec application(store()) -> ok.
application(Store) ->
    App = app(Store),
    {Ana, Bia} = {came_in(App, "ana"), came_in(App, "bia")},
    {200, "true none 0"} = got(App, "/read", Ana),
    {200, "dark"} = posted(App, "/theme/dark", Ana),
    {200, "ok"} = posted(App, "/count/7", Ana),
    {200, "true dark 7"} = got(App, "/read", Ana),
    {200, "true none 0"} = got(App, "/read", Bia),
    {200, "2"} = posted(App, "/tag", Ana),
    {200, "badtype"} = posted(App, "/wrong", Ana),
    {200, "nobody"} = got(App, "/child", Ana),
    {200, "nobody"} = got(App, "/open", Ana),
    {200, "of the first"} = posted(App, "/twice", Bia),
    {200, "of the first"} = got(App, "/parts", Bia),
    {200, "true dark 7"} = got(App, "/read", Ana),
    %% Another login of the same person has its own.
    Again = came_in(App, "ana"),
    {200, "true none 0"} = got(App, "/read", Again),
    {200, "ok"} = posted(App, "/out", Ana),
    {401, _} = got(App, "/read", Ana),
    {303, _} = posted(App, "/auth/logout", Bia),
    {401, _} = got(App, "/read", Bia),
    {200, _} = got(App, "/read", Again),
    kylix_auth:stop(App.provider).

%% Requests of one session, each one with its key: nothing is lost.
-spec together(store()) -> ok.
together(Store) ->
    App = app(Store),
    Jar = came_in(App, "ana"),
    Me = self(),
    [begin
        Pids = [spawn_link(fun() -> Me ! {self(), posted(App, Path, Jar)} end) || Path <- [~f"/theme/t{{N}}", ~f"/count/{{N}}"]],
        [{200, _} = receive {P, Answer} -> Answer end || P <- Pids],
        Expected = ~f"true t{{N}} {{N}}",
        {200, Expected} = got(App, "/read", Jar)
     end || N <- lists:seq(1, 20)],
    %% One that is changed when it ends does not come back.
    Pids = [spawn_link(fun() -> Me ! {self(), posted(App, Path, Jar)} end) || Path <- lists:duplicate(10, "/count/1") ++ ["/auth/logout"] ++ lists:duplicate(10, "/count/2")],
    [receive {P, _} -> ok end || P <- Pids],
    {401, _} = got(App, "/read", Jar),
    kylix_auth:stop(App.provider).

%% What ends all of the sessions of an account, wherever they are.
-spec accounts(store()) -> ok.
accounts(Store) ->
    #{accounts := Accounts} = App = app(Store),
    {ok, Admin} = kylix_local_auth:verify_login(Accounts, "ana", ?PASSWORD),
    Ends = fun(How) ->
        [One, Two] = [came_in(App, "bia") || _ <- [1, 2]],
        Mine = came_in(App, "ana"),
        ok = How(),
        [{401, _} = got(App, "/read", J) || J <- [One, Two]],
        {200, _} = got(App, "/read", Mine)
    end,
    Ends(() -> kylix_local_auth:revoke_user_sessions(Accounts, Admin, "bia")),
    Ends(() -> kylix_local_auth:change_password(Accounts, "bia", ?PASSWORD, ?PASSWORD)),
    Ends(() -> kylix_local_auth:set_password(Accounts, Admin, "bia", ?PASSWORD)),
    Ends(() -> kylix_local_auth:disable_user(Accounts, Admin, "bia")),
    ok = kylix_local_auth:enable_user(Accounts, Admin, "bia"),
    %% The rights are the ones of now, with the same session.
    Jar = came_in(App, "bia"),
    ok = kylix_local_auth:set_roles(Accounts, Admin, "bia", ["reader"]),
    {200, _} = got(App, "/read", Jar),
    kylix_auth:stop(App.provider).

%% The same as two pods: what one does, the other one sees.
-spec programs(store()) -> ok.
programs(Store) ->
    Limits = limits("programs", 60, 60),
    [{ok, A}, {ok, B}] = [kylix_session:open(Store, Limits) || _ <- [1, 2]],
    {ok, #{token := T}} = kylix_session:create(A, ana(), #{n => 0}),
    {ok, Seen} = kylix_session:find(B, T),
    Times = counters:new(1, []),
    Change = fun(#{n := N}) -> counters:add(Times, 1, 1), timer:sleep(100), {ok, #{n => N + 1}} end,
    Me = self(),
    Pids = [spawn_link(fun() -> Me ! {self(), kylix_session:renew(S, T, Seen, Change)} end) || S <- [A, B, A, B]],
    [{ok, #{n := 1}} = receive {P, Answer} -> Answer end || P <- Pids],
    1 = counters:get(Times, 1),
    {ok, _} = kylix_session:drop(B, T),
    {error, not_found} = kylix_session:find(A, T),
    %% Another application of the same server
    {ok, Other} = kylix_session:open(Store, limits("other", 60, 60)),
    {ok, #{token := U}} = kylix_session:create(A, ana(), #{}),
    {error, not_found} = kylix_session:find(Other, U),
    [kylix_session:close(S) || S <- [A, B, Other]],
    ok.

-spec durable(store()) -> ok.
durable(Store) ->
    Limits = limits("durable", 60, 60),
    {ok, A} = kylix_session:open(Store, Limits),
    {ok, #{token := T}} = kylix_session:create(A, ana(), #{n => 5}),
    ok = kylix_session:close(A),
    {error, unavailable} = kylix_session:find(A, T),
    {ok, B} = kylix_session:open(Store, Limits),
    {ok, #{private := #{n := 5}}} = kylix_session:find(B, T),
    kylix_session:close(B).

%% An older program kept something else: the data begins again, and the session goes on.
-spec older() -> ok.
older() ->
    Is = fun(V) -> V is kept() end,
    {ok, S} = kylix_session:open(#{}, limits("older", 60, 60)),
    {ok, #{session := Session}} = kylix_session:create(S, ana(), #{}),
    #session{data = #{n := 1}} = kylix_session:seen(Is, Session#session{data = #{n => 1}}),
    #session{data = Data} = kylix_session:seen(Is, setelement(#session.data, Session, #{theme => 1})),
    0 = map_size(Data),
    kylix_session:close(S).

%% The cookie stays: nobody is told that a session ended when it may be there.
-spec unavailable() -> ok.
unavailable() ->
    #{accounts := #{sessions := Sessions}} = App = app(#{}),
    Jar = came_in(App, "ana"),
    ok = kylix_session:close(Sessions),
    {503, _} = got(App, "/read", Jar),
    {503, _} = got(App, "/auth/session", Jar),
    {<<"503", _/binary>>, Headers, _} = kylix_flash:request(App.wsgi, "POST", "/auth/logout", headers(Jar), <<>>),
    false = lists:keymember("set-cookie", 1, [{string:lowercase(iolist_to_binary(N)), V} || {N, V} <- Headers]),
    {<<"503", _/binary>>, _, _} = login(App, "ana"),
    kylix_auth:stop(App.provider).

-spec without() -> ok.
without() ->
    App = app(#{}),
    {401, _} = got(App, "/read", #{}),
    {401, _} = got(App, "/read", #{"kylix_session" => "x"}),
    {200, "nobody"} = got(App, "/open", #{}),
    Is = fun(E) -> E === {no_context, 'session'} end,
    [true = Is(try F() catch error:Why -> Why end) || F <- [fun() -> session.data end, fun() -> kylix_session:update(#{n => 1}) end, fun() -> kylix_session:revoke() end]],
    kylix_auth:stop(App.provider).

-spec atoms() -> ok.
atoms() ->
    #{session := 1} = #{session => 1},
    "session" = atom_to_binary('session'),
    ok.

%% Without a provider for the sessions, they are in the file of the accounts, and there after the program starts again.
-spec with_accounts() -> ok.
with_accounts() ->
    Options = #{driver => sqlite, path => "session/accounts.db"},
    {ok, A} = kylix_local_auth:init(Options),
    {ok, _} = kylix_local_auth:bootstrap_admin(A, "ana", ?PASSWORD, "Ana"),
    {ok, #{token := T}} = kylix_local_auth:login(A, "ana", ?PASSWORD, #{}),
    ok = kylix_local_auth:close(A),
    {ok, B} = kylix_local_auth:init(Options),
    {ok, _} = kylix_local_auth:verify_session(B, T),
    ok = kylix_local_auth:close(B),
    %% In another place, they are not.
    {ok, C} = kylix_local_auth:init(Options#{session_store => #{provider => "memory"}}),
    {error, invalid_credentials} = kylix_local_auth:verify_session(C, T),
    kylix_local_auth:close(C).

-spec configuration() -> ok.
configuration() ->
    Start = fun(Session) ->
        kylix_auth:start(#{"authentication" => #{"provider" => "local", "kdf-iterations" => 2000, "browser-login" => "form"}, "storage" => #{"driver" => "memory"}, "session" => Session})
    end,
    {ok, P} = Start(#{"provider" => "sqlite", "url" => "sqlite://./session/configured.db", "idle-timeout" => "30m", "absolute-timeout" => "8h", "namespace" => "loja"}),
    #{state := #{settings := #{idle_timeout := 1800, absolute_timeout := 28800}}} = P,
    ok = kylix_auth:stop(P),
    [{error, {invalid_session_store, _}} = Start(S) || S <- [#{"provider" => "other"}, #{"provider" => "sqlite"}, #{"provider" => "memory", "url" => "sqlite://x.db"},
        #{"provider" => "redis", "url" => "redis://:s3cret@127.0.0.1:1/0", "timeout" => 1}]],
    {error, {invalid_session_store, Why}} = Start(#{"provider" => "redis", "url" => "redis://:s3cret@127.0.0.1:1/0", "timeout" => 1}),
    nomatch = binary:match(Why, "s3cret"),
    {error, {unknown_option, "session.path"}} = Start(#{"path" => "x"}),
    {error, {invalid_option, "idle_timeout"}} = Start(#{"idle-timeout" => "soon"}),
    ok.

-spec stopped(store(), charlist()) -> ok.
stopped(Store, Id) ->
    {ok, S} = kylix_session:open(Store, limits("stopped", 60, 60)),
    {ok, #{token := T}} = kylix_session:create(S, ana(), #{}),
    os:cmd(~s"docker pause " ++ Id),
    {error, unavailable} = kylix_session:find(S, T),
    {error, unavailable} = kylix_session:drop(S, T),
    os:cmd(~s"docker unpause " ++ Id),
    ok = again(S, T, 30),
    kylix_session:close(S).

-spec again(kylix_session:sessions(), binary(), non_neg_integer()) -> ok.
again(S, T, Left) when Left > 0 ->
    case kylix_session:find(S, T) of
        {ok, _} -> ok;
        %% The delete that had no answer was done.
        {error, not_found} -> ok;
        {error, unavailable} -> timer:sleep(200), again(S, T, Left - 1)
    end.

%% ------------------------------------------------------------------
%% The browser
%% ------------------------------------------------------------------

-spec app(store()) -> app().
app(Store) ->
    Session = #{atom_to_binary(K) => V || K := V <- Store},
    Given = map_size(Store) === 0 ? #{} : Session#{"namespace" => ~f"app-{{erlang:unique_integer([positive])}}"},
    {ok, Provider} = kylix_auth:start(#{"authentication" => #{"provider" => "local", "kdf-iterations" => 2000, "browser-login" => "form"}, "storage" => #{"driver" => "memory"}, "session" => Given}),
    {ok, Accounts} = kylix_auth:accounts(Provider),
    {ok, _} = kylix_local_auth:bootstrap_admin(Accounts, "ana", ?PASSWORD, "Ana"),
    {ok, Admin} = kylix_local_auth:verify_login(Accounts, "ana", ?PASSWORD),
    {ok, _} = kylix_local_auth:create_user(Accounts, Admin, #{username => "bia", password => ?PASSWORD}),
    #{wsgi => kylix_flash:wsgi(?MODULE, #{authenticator => Provider}), provider => Provider, accounts => Accounts}.

-spec login(app(), binary()) -> {binary(), [{iodata(), iodata()}], binary()}.
login(#{wsgi := Wsgi}, Name) ->
    Body = iolist_to_binary(json:encode(#{"username" => Name, "password" => ?PASSWORD})),
    kylix_flash:request(Wsgi, "POST", "/auth/login", [{"content-type", "application/json"} | headers(#{})], Body).

-spec came_in(app(), binary()) -> jar().
came_in(App, Name) ->
    {<<"200", _/binary>>, Headers, _} = login(App, Name),
    [Cookie] = [iolist_to_binary(V) || {N, V} <- Headers, string:lowercase(iolist_to_binary(N)) === "set-cookie"],
    [Pair | _] = binary:split(Cookie, ";"),
    [Key, Value] = binary:split(Pair, "="),
    #{Key => Value}.

-spec headers(jar()) -> [{binary(), binary()}].
headers(Jar) -> [{"host", "localhost"}, {"sec-fetch-site", "same-origin"} | [{"cookie", <<N/binary, "=", V/binary>>} || N := V <- Jar]].

-spec got(app(), binary(), jar()) -> {integer(), binary()}.
got(App, Path, Jar) -> asked(App, "GET", Path, Jar).

-spec posted(app(), binary(), jar()) -> {integer(), binary()}.
posted(App, Path, Jar) -> asked(App, "POST", Path, Jar).

-spec asked(app(), binary(), binary(), jar()) -> {integer(), binary()}.
asked(#{wsgi := Wsgi}, Method, Path, Jar) ->
    {<<Status:3/binary, _/binary>>, _, Body} = kylix_flash:request(Wsgi, Method, Path, headers(Jar), <<>>),
    {binary_to_integer(Status), Body}.
