%% Accounts, groups and sessions of a program that stands alone: the provider "local" of Kylix Security (#203).
%%
%%     {ok, Accounts} = kylix_local_auth:init(#{driver => sqlite, path => "data/identity.db"}),
%%     {ok, #{token := Token}} = kylix_local_auth:login(Accounts, "ana", Password, #{remote_addr => "10.0.0.7"}),
%%     {ok, Principal} = kylix_local_auth:verify_session(Accounts, Token).
%%
%% It is chosen in the configuration, and is never what is used when a server of identity does not answer. It is not an
%% authorization server: there are no tokens for other programs.
%%
%% Four things together: the rows (kylix_local_store), the work of the passwords (kylix_password), the sessions (kylix_session), and
%% here the rules. Who
%% manages the accounts gives the principal of the caller, and each change is made with its note, or is not made.
-module(kylix_local_auth).
-behaviour(kylix_authenticator).
-include("kylix_session.hrl").

-export([init/1, close/1, capabilities/1, authenticate/3, names/1, web/1, logout/2]).
-export([bootstrap_admin/4, bootstrap_terminal/1, needs_bootstrap/1]).
-export([login/4, verify_login/3, verify_login/4, limited/4, change_password/4]).
-export([create_session/2, verify_session/2, rotate_session/2, revoke_session/2, revoke_user_sessions/3]).
-export([get_user/2, get_user_by_id/2, list_users/2, create_user/3, disable_user/3, enable_user/3, set_password/4, set_display_name/4, rename_user/4]).
-export([list_groups/2, set_membership/4, set_roles/4, set_permissions/4, list_audit/3, backup/3]).
-export_type([accounts/0, options/0, login/0]).

%% driver: sqlite, with the path of its file, or memory, that is for tests: the accounts end with the program.
%% kdf_iterations: of PBKDF2-HMAC-SHA256. kdf_workers and kdf_queue: how many passwords are checked at a time, and how many wait.
%% absolute_timeout and idle_timeout: seconds since the login, and since the last use.
%% session_store: where the sessions are. If nothing is said, they are with the accounts.
%% browser_login: the endpoints of kylix_login. The others are of it: login_page is the one of the application that has the form,
%% and origin the address of the browser, when a proxy changes the header Host.
-type options() :: #{
    driver := sqlite | memory | binary(),
    path => binary(),
    issuer => binary(),
    kdf_iterations => pos_integer(),
    kdf_workers => pos_integer(),
    kdf_queue => non_neg_integer(),
    password_min => pos_integer(),
    absolute_timeout => pos_integer(),
    idle_timeout => pos_integer(),
    browser_login => form | binary(),
    login_page => binary(),
    cookie_name => binary(),
    origin => binary(),
    session_store => kylix_session:store()
}.
-type accounts() :: #{store := kylix_local_store:store(), gate := kylix_password:gate(), attempts := ets:table(), sessions := kylix_session:sessions(), settings := map()}.
-type login() :: kylix_authenticator:login().
-type user() :: kylix_identity_manager:user_record().
-type caller() :: kylix_security:principal().
-type fault() :: kylix_security:identity_error().
-type conn() :: kylix_db:conn().

%% What OWASP asks for PBKDF2-HMAC-SHA256. The accounts in memory may have less, for the tests to be fast.
-define(MIN_ITERATIONS, 600000).
%% NIST SP 800-63B: the size of a password that is the only factor.
-define(DEFAULTS, #{issuer => "kylix:local", kdf_iterations => ?MIN_ITERATIONS, kdf_queue => 64, password_min => 15,
    absolute_timeout => 28800, idle_timeout => 1800, login_page => "/login", cookie_name => "kylix_session"}).
%% In a window, how many wrong passwords: of an account from one address, of an account, and from one address. The first one is
%% small. The second is not, for nobody to keep the owner of an account out of it.
-define(WINDOW_MS, 60000).
-define(MAX_PAIR, 5).
-define(MAX_ACCOUNT, 50).
-define(MAX_ORIGIN, 50).
-define(MAX_ATTEMPTS, 100000).
-define(MAX_NAME, 256).

%% ------------------------------------------------------------------
%% The provider
%% ------------------------------------------------------------------

%% The options of each section of security: in application.yaml.
-spec names(authentication | session | storage) -> [atom()].
names(authentication) -> [issuer, kdf_iterations, kdf_workers, kdf_queue, password_min, browser_login];
names(session) -> [idle_timeout, absolute_timeout, cookie_name, login_page, origin];
names(storage) -> [driver, path].

-spec init(options()) -> {ok, accounts()} | {error, {atom(), binary()}}.
init(Given) when is_map(Given) ->
    maybe
        {ok, Place} ?= place(Given),
        {ok, Settings} ?= settings(Given, Place),
        {ok, Store} ?= stored(Place),
        {ok, Sessions} ?= sessions(Settings, Place, Store),
        {ok, Gate} = kylix_password:start_link(#{workers => Settings.kdf_workers, queue => Settings.kdf_queue}),
        {ok, #{store => Store, gate => Gate, sessions => Sessions, settings => Settings,
            attempts => ets:new(kylix_local_attempts, [public, {write_concurrency, true}])}}
    end.

-spec close(accounts()) -> ok.
close(#{store := Store, gate := Gate, sessions := Sessions, attempts := Attempts}) ->
    ok = kylix_password:stop(Gate),
    ok = kylix_session:close(Sessions),
    ok = kylix_local_store:stop(Store),
    ets:delete(Attempts),
    ok.

-spec place(options()) -> {ok, kylix_local_store:place()} | {error, {atom(), binary()}}.
place(#{driver := D, path := _}) when D === memory; D === "memory" -> {error, {unused_option, "path"}};
place(#{driver := D}) when D === memory; D === "memory" -> {ok, memory};
place(#{driver := D, path := Path}) when (D === sqlite orelse D === "sqlite"), is_binary(Path), Path =/= <<>> ->
    %% It becomes a part of an address.
    binary:match(Path, ["?", "#", "%", <<0>>]) === nomatch ? {ok, {file, Path}} : {error, {invalid_option, "path"}};
place(#{driver := D, path := _}) when D === sqlite; D === "sqlite" -> {error, {invalid_option, "path"}};
place(#{driver := D}) when D === sqlite; D === "sqlite" -> {error, {missing_option, "path"}};
place(#{driver := _}) -> {error, {invalid_option, "driver"}};
place(_) -> {error, {missing_option, "driver"}}.

-spec settings(options(), kylix_local_store:place()) -> {ok, map()} | {error, {atom(), binary()}}.
settings(Given0, Place) ->
    Given = case maps:without([driver, path], Given0) of #{browser_login := "form"} = G -> G#{browser_login := form}; G -> G end,
    %% Half of the processors, for the rest of the program to go on.
    Workers = max(1, erlang:system_info(schedulers_online) div 2),
    All = maps:merge(maps:merge(#{kdf_workers => Workers}, ?DEFAULTS), Given),
    Bad = [N || N := V <- maps:iterator(All, ordered), not is_valid(N, V, Place)],
    case {[N || N := _ <- maps:iterator(Given, ordered), N not in names(authentication), N not in names(session), N =/= session_store], Bad} of
        {[Name | _], _} -> {error, {unknown_option, atom_to_binary(Name)}};
        {[], [Name | _]} -> {error, {invalid_option, atom_to_binary(Name)}};
        {[], []} when not is_map_key(browser_login, Given) ->
            case [N || N <- [cookie_name, login_page, origin], is_map_key(N, Given)] of
                [] -> {ok, All};
                [Name | _] -> {error, {option_not_used, ~f"{{Name}} without browser_login"}}
            end;
        {[], []} -> {ok, All}
    end.

-spec is_valid(atom(), binary() | integer() | map(), kylix_local_store:place()) -> boolean().
is_valid(issuer, V, _) -> is_binary(V) andalso V =/= <<>>;
is_valid(kdf_iterations, V, memory) -> is_integer(V) andalso V >= 1000 andalso V =< 10000000;
is_valid(kdf_iterations, V, _) -> is_integer(V) andalso V >= ?MIN_ITERATIONS andalso V =< 10000000;
is_valid(kdf_workers, V, _) -> is_integer(V) andalso V >= 1 andalso V =< 1024;
is_valid(kdf_queue, V, _) -> is_integer(V) andalso V >= 0 andalso V =< 10000;
is_valid(password_min, V, _) -> is_integer(V) andalso V >= 8 andalso V =< 128;
is_valid(session_store, V, _) -> is_map(V);
is_valid(browser_login, V, _) -> V === form;
is_valid(login_page, V, _) -> is_binary(V) andalso re:run(V, "^/[A-Za-z0-9_-][A-Za-z0-9/_.-]*$", [{capture, none}, dollar_endonly]) === match;
is_valid(cookie_name, V, _) -> is_binary(V) andalso re:run(V, "^[A-Za-z0-9_-]{1,64}$", [{capture, none}, dollar_endonly]) === match;
is_valid(origin, V, _) -> is_binary(V) andalso re:run(V, "^https?://[A-Za-z0-9.:\\[\\]-]+$", [{capture, none}, dollar_endonly]) === match;
is_valid(_, V, _) -> is_integer(V) andalso V > 0.

-spec stored(kylix_local_store:place()) -> {ok, kylix_local_store:store()} | {error, {atom(), binary()}}.
stored(Place) ->
    case kylix_local_store:start_link(Place) of
        {ok, Store} -> {ok, Store};
        {error, Why} -> {error, {Why, "storage"}}
    end.

%% After the accounts, that make the file only for its owner.
-spec sessions(map(), kylix_local_store:place(), kylix_local_store:store()) -> {ok, kylix_session:sessions()} | {error, {atom(), binary()}}.
sessions(#{issuer := Issuer} = Settings, Place, Store) ->
    WithAccounts = case Place of
        memory -> #{provider => "memory"};
        %% Called by its name: it is how kylix build knows that this provider goes in the executable.
        {file, Path} -> #{durable := true} = kylix_kv_sqlite:capabilities(), #{provider => "sqlite", url => ~f"sqlite://{{Path}}"}
    end,
    Given = maps:get(session_store, Settings, #{}),
    Limits = (maps:with([idle_timeout, absolute_timeout], Settings))#{namespace => Issuer},
    case kylix_session:open(is_map_key(provider, Given) ? Given : maps:merge(WithAccounts, Given), Limits) of
        {ok, Sessions} -> {ok, Sessions};
        {error, Why} ->
            ok = kylix_local_store:stop(Store),
            {error, {invalid_session_store, Why}}
    end.

-spec capabilities(accounts()) -> kylix_security:provider_capabilities().
capabilities(_) ->
    #{bearer => false, session => true, login_flow => true, read_users => true, write_users => true, read_groups => true, write_groups => true}.

-spec web(accounts()) -> kylix_login:web() | none.
web(#{settings := #{browser_login := form, login_page := Page, cookie_name := Cookie} = Settings}) ->
    maps:merge(#{login => form, login_page => Page, cookie => Cookie}, maps:with([origin], Settings));
web(_) -> none.

-spec logout(accounts(), Token :: binary()) -> ok | {error, unavailable}.
logout(Accounts, Token) -> revoke_session(Accounts, Token).

-spec authenticate(accounts(), kylix_security:credential(), kylix_security:request_context()) -> kylix_security:authn_result() | {ok, caller(), kylix_session:bound()}.
authenticate(_, #{kind := none}, _) -> {error, missing_credentials};
authenticate(Accounts, #{kind := session, token := Token}, _) when is_binary(Token), Token =/= <<>> -> identified(Accounts, Token);
authenticate(Accounts, #{kind := basic, attributes := #{"username" := Name, "password" := Password}}, Context) when is_binary(Name), is_binary(Password) ->
    verify_login(Accounts, Name, Password, Context);
authenticate(_, _, _) -> {error, unsupported_credential}.

%% ------------------------------------------------------------------
%% The first account
%% ------------------------------------------------------------------

-spec needs_bootstrap(accounts()) -> {ok, boolean()} | {error, unavailable}.
needs_bootstrap(#{store := Store}) -> kylix_local_store:read(Store, Conn -> kylix_local_store:count(Conn) === 0).

%% The one that makes the others. Only while there is no account at all, and of two at the same time only one is made.
-spec bootstrap_admin(accounts(), Username :: binary(), Password :: binary(), DisplayName :: binary()) -> {ok, user()} | {error, fault()}.
bootstrap_admin(#{store := Store} = Accounts, Username, Password, DisplayName) ->
    maybe
        {ok, true} ?= needs_bootstrap(Accounts),
        {ok, Account} ?= new_account(Accounts, #{username => Username, password => Password, display_name => DisplayName}),
        kylix_local_store:change(Store, Conn ->
            case kylix_local_store:count(Conn) of
                0 -> inserted(Conn, "bootstrap", Account, #{group => ["admins"], role => ["admin"], permission => ["identity:admin"]});
                _ -> {error, already_exists}
            end)
    else
        {ok, false} -> {error, already_exists};
        {error, _} = Err -> Err
    end.

%% Asks for the name and for the password in the terminal. A program gives it a command of its own:
%%     main(["create-admin"]) -> {ok, _} = kylix_local_auth:bootstrap_terminal(Accounts).
-spec bootstrap_terminal(accounts()) -> {ok, user()} | {error, fault() | no_terminal | different_passwords | weak_password}.
bootstrap_terminal(#{settings := Settings} = Accounts) ->
    maybe
        {ok, true} ?= needs_bootstrap(Accounts),
        Typed = io:get_line("Username: "),
        true ?= is_list(Typed) orelse is_binary(Typed),
        Username = string:trim(unicode:characters_to_binary(Typed)),
        {ok, First} ?= kylix_password:ask(~f"Password ({{Settings.password_min}} characters or more): "),
        true ?= kylix_password:is_acceptable(First, Settings.password_min) orelse weak_password,
        {ok, Second} ?= kylix_password:ask("The same password again: "),
        true ?= First === Second orelse different_passwords,
        bootstrap_admin(Accounts, Username, First, Username)
    else
        {ok, false} -> {error, already_exists};
        false -> {error, no_terminal};
        Why when is_atom(Why) -> {error, Why};
        {error, _} = Err -> Err
    end.

%% ------------------------------------------------------------------
%% Login
%% ------------------------------------------------------------------

%% The password, and a session for who has it. The context is of the server: remote_addr is the address of the connection, and
%% never what a header says.
-spec login(accounts(), Username :: binary(), Password :: binary(), kylix_security:request_context()) -> {ok, login()} | {error, kylix_security:authn_error()}.
login(Accounts, Username, Password, Context) ->
    maybe
        {ok, Account} ?= checked(Accounts, Username, Password, Context),
        %% As it was before the password was checked: one that changed in the meantime ends this session too.
        {ok, Session} ?= new_session(Accounts, Account, "login"),
        {ok, Session}
    else
        {error, not_found} -> {error, invalid_credentials};
        {error, _} = Err -> Err
    end.

-spec verify_login(accounts(), binary(), binary()) -> kylix_security:authn_result().
verify_login(Accounts, Username, Password) -> verify_login(Accounts, Username, Password, #{}).

%% Only the password, for who does not want a session.
-spec verify_login(accounts(), binary(), binary(), kylix_security:request_context()) -> kylix_security:authn_result().
verify_login(#{store := Store} = Accounts, Username, Password, Context) ->
    maybe
        {ok, #{id := Id}} ?= checked(Accounts, Username, Password, Context),
        %% As it is now: the check took its time.
        {ok, {ok, #{enabled := true} = Account, Grants}} ?= kylix_local_store:read(Store, Conn -> with_grants(Conn, Id)),
        principal(Accounts, Account, Grants)
    else
        {error, Why} when Why =/= not_found -> {error, Why};
        _ -> {error, invalid_credentials}
    end.

%% The same limits of wrong passwords, for one that another one checks, as a directory. It is not asked when there were too many.
-spec limited(accounts(), Username :: binary(), kylix_security:request_context(), fun(() -> {ok, T} | {error, invalid_credentials | unavailable})) ->
    {ok, T} | {error, invalid_credentials | unavailable}.
limited(Accounts, Username, Context, Check) ->
    case is_name(Username) andalso attempted(Accounts, Username, Context) of
        {ok, Attempt} ->
            case Check() of
                {ok, Found} -> forgiven(Accounts, Attempt), {ok, Found};
                {error, unavailable} -> refused(Accounts, Attempt);
                {error, _} -> {error, invalid_credentials}
            end;
        _ -> {error, invalid_credentials}
    end.

%% The answer is the same, and takes the same work, whatever is wrong: the name, the password, or the account being disabled.
-spec checked(accounts(), binary(), binary(), kylix_security:request_context()) -> {ok, kylix_local_store:account()} | {error, invalid_credentials | unavailable}.
checked(#{store := Store, gate := Gate, settings := Settings} = Accounts, Username, Password, Context) ->
    maybe
        true ?= is_name(Username) andalso is_binary(Password),
        %% Counted before the work, so that many at the same time do not pass by together.
        {ok, Attempt} ?= attempted(Accounts, Username, Context),
        {ok, Found} ?= kylix_local_store:read(Store, Conn -> kylix_local_store:find(Conn, Username)),
        case Found of
            {ok, #{enabled := true, password_hash := Kept} = Account} ->
                case kylix_password:verify(Gate, Password, Kept) of
                    {ok, true} ->
                        forgiven(Accounts, Attempt),
                        upgraded(Accounts, Account, Password),
                        {ok, Account};
                    {ok, false} -> {error, invalid_credentials};
                    {error, busy} -> refused(Accounts, Attempt)
                end;
            _ ->
                case kylix_password:waste(Gate, Password, Settings.kdf_iterations) of
                    ok -> {error, invalid_credentials};
                    {error, busy} -> refused(Accounts, Attempt)
                end
        end
    else
        {error, unavailable} -> {error, unavailable};
        _ -> {error, invalid_credentials}
    end.

%% Nothing was checked, so that it does not count.
-spec refused(accounts(), [tuple()]) -> {error, unavailable}.
refused(Accounts, Attempt) ->
    forgiven(Accounts, Attempt),
    {error, unavailable}.

%% The number of iterations grew since the password was kept.
-spec upgraded(accounts(), kylix_local_store:account(), binary()) -> ok.
upgraded(#{store := Store, gate := Gate, settings := #{kdf_iterations := Iterations}}, #{id := Id, password_hash := Kept}, Password) ->
    case kylix_password:needs_rehash(Kept, Iterations) of
        false -> ok;
        true ->
            %% When there is no time for it now, there is in the next login.
            case kylix_password:hash(Gate, Password, Iterations) of
                {ok, New} -> _ = kylix_local_store:change(Store, Conn -> kylix_local_store:replace_password(Conn, Id, Kept, New)), ok;
                {error, busy} -> ok
            end
    end.

%% The owner changes it, with the one of now. Every session ends, the one of who asks too: a new login is made after it.
-spec change_password(accounts(), Username :: binary(), Now :: binary(), New :: binary()) -> ok | {error, fault() | kylix_security:authn_error()}.
change_password(#{store := Store} = Accounts, Username, Old, New) ->
    maybe
        {ok, #{id := Id, password_hash := Kept}} ?= checked(Accounts, Username, Old, #{}),
        {ok, Hash} ?= new_hash(Accounts, New),
        {ok, _} ?= kylix_local_store:change(Store, Conn ->
            case kylix_local_store:find_id(Conn, Id) of
                %% It was not changed, and the account not disabled, in the meantime. The hash may be newer, of the same password.
                {ok, #{enabled := true, password_hash := Same}} ->
                    case Same === Kept orelse kylix_password:verify(Old, Same) of
                        true -> new_password(Conn, Id, Hash, Id, "change-password");
                        false -> {error, conflict}
                    end;
                _ -> {error, conflict}
            end),
        ok
    end.

-spec new_password(conn(), Id :: binary(), Hash :: binary(), Actor :: binary(), Action :: binary()) -> ok.
new_password(Conn, Id, Hash, Actor, Action) ->
    kylix_local_store:set_password(Conn, Id, Hash, now_s()),
    kylix_local_store:drop_sessions(Conn, Id),
    noted(Conn, Actor, Action, Id, "").

%% ------------------------------------------------------------------
%% How many wrong passwords
%% ------------------------------------------------------------------

-spec attempted(accounts(), binary(), kylix_security:request_context()) -> {ok, [tuple()]} | {error, locked}.
attempted(#{attempts := Table}, Username, Context) ->
    Now = erlang:monotonic_time(millisecond),
    Name = string:casefold(Username),
    Origin = maps:get(remote_addr, Context, <<>>),
    Limits = [{{pair, Name, Origin}, ?MAX_PAIR}, {{account, Name}, ?MAX_ACCOUNT}] ++ [{{origin, Origin}, ?MAX_ORIGIN} || Origin =/= <<>>],
    ets:info(Table, size) < ?MAX_ATTEMPTS orelse ets:select_delete(Table, [{{'_', '_', '$1'}, [{'=<', '$1', Now}], [true]}]),
    case ets:info(Table, size) < ?MAX_ATTEMPTS of
        true ->
            Counts = [{counted(Table, Key, Now), Max} || {Key, Max} <- Limits],
            Keys = [K || {K, _} <- Limits],
            case lists:all({Count, Max} -> Count =< Max, Counts) of
                true -> {ok, Keys};
                false ->
                    %% One that was refused is not one more: it would never open again.
                    [uncounted(Table, K) || K <- Keys],
                    {error, locked}
            end;
        false -> {error, locked}
    end.

-spec counted(ets:table(), tuple(), integer()) -> pos_integer().
counted(Table, Key, Now) ->
    case ets:lookup(Table, Key) of
        [{_, _, Until}] when Until =< Now -> ets:match_delete(Table, {Key, '_', Until});
        _ -> true
    end,
    ets:update_counter(Table, Key, {2, 1}, {Key, 0, Now + ?WINDOW_MS}).

-spec uncounted(ets:table(), tuple()) -> true.
uncounted(Table, Key) ->
    try ets:update_counter(Table, Key, {2, -1, 0, 0}) catch error:badarg -> 0 end,
    true.

%% The right password is not an attempt. The wrong ones before it stay until the window ends: who has an account cannot clear
%% with it what was tried on the others.
-spec forgiven(accounts(), [tuple()]) -> ok.
forgiven(#{attempts := Table}, Keys) ->
    [uncounted(Table, K) || K <- Keys],
    ok.

%% ------------------------------------------------------------------
%% Sessions. They are with kylix_session, and what there is of them in the accounts is a number, that grows when all of the sessions
%% of an account end: with the change of the password, in the same transaction, and wherever the sessions are.
%% ------------------------------------------------------------------

-spec create_session(accounts(), Username :: binary()) -> {ok, login()} | {error, not_found | unavailable}.
create_session(#{store := Store} = Accounts, Username) ->
    case kylix_local_store:read(Store, Conn -> kylix_local_store:find(Conn, Username)) of
        {ok, {ok, Account}} -> new_session(Accounts, Account, "session");
        {ok, error} -> {error, not_found};
        {error, _} = Err -> Err
    end.

-spec new_session(accounts(), kylix_local_store:account(), Action :: binary()) -> {ok, login()} | {error, not_found | unavailable}.
new_session(#{store := Store, sessions := Sessions, settings := Settings} = Accounts, #{id := Id, sessions_from := From}, Action) ->
    case kylix_session:create(Sessions, kylix_security:subject(Settings.issuer, Id), #{sessions_from => From}) of
        {ok, #{token := Token, session := #session{expires_at = Until}}} ->
            Noted = kylix_local_store:change(Store, Conn ->
                case with_grants(Conn, Id) of
                    {ok, #{enabled := true, sessions_from := From} = Account, Grants} -> noted(Conn, Id, Action, Id, ""), {Account, Grants};
                    _ -> {error, not_found}
                end),
            maybe
                {ok, {Account, Grants}} ?= Noted,
                {ok, Principal} = principal(Accounts, Account, Grants),
                {ok, #{token => Token, principal => Principal, expires_at => Until div 1000}}
            else
                {error, _} = Err -> _ = kylix_session:drop(Sessions, Token), Err
            end;
        {error, _} -> {error, unavailable}
    end.

-spec verify_session(accounts(), Token :: binary()) -> kylix_security:authn_result().
verify_session(Accounts, Token) ->
    case identified(Accounts, Token) of {ok, Principal, _} -> {ok, Principal}; {error, Why} -> {error, Why} end.

%% The groups and roles are the ones of now, and not the ones of the login.
-spec identified(accounts(), Token :: binary()) -> {ok, caller(), kylix_session:bound()} | {error, kylix_security:authn_error()}.
identified(#{store := Store, sessions := Sessions} = Accounts, Token) ->
    maybe
        {ok, #{session := #session{subject = #{id := Id}}, private := #{sessions_from := From}, bound := Bound}} ?= kylix_session:find(Sessions, Token),
        {ok, {ok, #{enabled := true, sessions_from := From} = Account, Grants}} ?= kylix_local_store:read(Store, Conn -> with_grants(Conn, Id)),
        {ok, Principal} ?= principal(Accounts, Account, Grants),
        {ok, Principal, Bound}
    else
        {error, unavailable} -> {error, unavailable};
        _ -> {error, invalid_credentials}
    end.

%% Another token for the same session, that ends when it would. The one before stops working.
-spec rotate_session(accounts(), Token :: binary()) -> {ok, binary()} | {error, kylix_security:authn_error()}.
rotate_session(#{sessions := Sessions} = Accounts, Token) ->
    maybe
        {ok, _, _} ?= identified(Accounts, Token),
        {ok, New} ?= kylix_session:rotate(Sessions, Token),
        {ok, New}
    else
        {error, Why} -> {error, Why in [invalid_credentials, not_found] ? invalid_credentials : unavailable}
    end.

-spec revoke_session(accounts(), Token :: binary()) -> ok | {error, unavailable}.
revoke_session(#{sessions := Sessions}, Token) ->
    case kylix_session:drop(Sessions, Token) of {error, Why} -> {error, Why}; _ -> ok end.

-spec revoke_user_sessions(accounts(), caller(), Username :: binary()) -> ok | {error, fault()}.
revoke_user_sessions(Accounts, Caller, Username) ->
    managed(Accounts, Caller, Username, "revoke-sessions", "", (Conn, #{id := Id}) -> kylix_local_store:drop_sessions(Conn, Id)).

%% ------------------------------------------------------------------
%% Who manages the accounts
%% ------------------------------------------------------------------

-spec get_user(accounts(), Username :: binary()) -> {ok, user()} | {error, fault()}.
get_user(Accounts, Username) -> user_by(Accounts, Conn -> kylix_local_store:find(Conn, Username)).

%% By the id, that is the one of the subject of the principal.
-spec get_user_by_id(accounts(), Id :: binary()) -> {ok, user()} | {error, fault()}.
get_user_by_id(Accounts, Id) -> user_by(Accounts, Conn -> kylix_local_store:find_id(Conn, Id)).

-spec user_by(accounts(), fun((conn()) -> {ok, kylix_local_store:account()} | error)) -> {ok, user()} | {error, fault()}.
user_by(#{store := Store}, Find) ->
    Found = kylix_local_store:read(Store, Conn ->
        case Find(Conn) of
            {ok, #{id := Id} = Account} -> {ok, user(Account, kylix_local_store:grants(Conn, Id))};
            error -> {error, not_found}
        end),
    case Found of
        {ok, Answer} -> Answer;
        {error, _} = Err -> Err
    end.

-spec list_users(accounts(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, fault()}.
list_users(#{store := Store}, Options) ->
    Users = kylix_local_store:read(Store, Conn -> [user(A, kylix_local_store:grants(Conn, A.id)) || A <- kylix_local_store:all(Conn)]),
    paged(Users, U -> U.username, Options).

-spec create_user(accounts(), caller(), #{atom() => kylix_security:sec_val()}) -> {ok, user()} | {error, fault()}.
create_user(#{store := Store} = Accounts, Caller, Given) ->
    maybe
        %% Before the work of the password, that is not for everybody to ask for.
        {ok, _} ?= allowed(Accounts, Caller),
        {ok, Grants} ?= given_grants(Given),
        {ok, Account} ?= new_account(Accounts, Given),
        kylix_local_store:change(Store, Conn ->
            maybe
                {ok, Actor} ?= is_allowed(Accounts, Conn, Caller),
                error ?= kylix_local_store:find(Conn, Account.username),
                inserted(Conn, Actor, Account, Grants)
            else
                {ok, _} -> {error, already_exists};
                {error, _} = Err -> Err
            end)
    end.

%% A person that cannot come in any more: the sessions end too. The last one that manages the accounts stays.
-spec disable_user(accounts(), caller(), Username :: binary()) -> ok | {error, fault()}.
disable_user(Accounts, Caller, Username) ->
    managed(Accounts, Caller, Username, "disable", "", (Conn, #{id := Id}) ->
        maybe
            ok ?= kylix_local_store:set_enabled(Conn, Id, false, now_s()),
            ok ?= still_managed(Conn),
            kylix_local_store:drop_sessions(Conn, Id)
        end).

-spec enable_user(accounts(), caller(), Username :: binary()) -> ok | {error, fault()}.
enable_user(Accounts, Caller, Username) ->
    managed(Accounts, Caller, Username, "enable", "", (Conn, #{id := Id}) -> kylix_local_store:set_enabled(Conn, Id, true, now_s())).

-spec set_display_name(accounts(), caller(), Username :: binary(), DisplayName :: binary()) -> ok | {error, fault()}.
set_display_name(Accounts, Caller, Username, Name) ->
    is_name(Name) ? managed(Accounts, Caller, Username, "set-display-name", "", (Conn, #{id := Id}) -> kylix_local_store:set_name(Conn, Id, Name, now_s())) : {error, invalid_argument}.

%% The id, that the others know it by, stays.
-spec rename_user(accounts(), caller(), Username :: binary(), New :: binary()) -> ok | {error, fault()}.
rename_user(Accounts, Caller, Username, New) ->
    is_name(New) ? managed(Accounts, Caller, Username, "rename", New, (Conn, #{id := Id}) -> kylix_local_store:set_username(Conn, Id, New, now_s())) : {error, invalid_argument}.

%% For who lost it. The sessions end.
-spec set_password(accounts(), caller(), Username :: binary(), New :: binary()) -> ok | {error, fault()}.
set_password(Accounts, Caller, Username, New) ->
    maybe
        {ok, _} ?= allowed(Accounts, Caller),
        {ok, Hash} ?= new_hash(Accounts, New),
        managed(Accounts, Caller, Username, "set-password", "", (Conn, #{id := Id}) ->
            maybe
                ok ?= kylix_local_store:set_password(Conn, Id, Hash, now_s()),
                kylix_local_store:drop_sessions(Conn, Id)
            end)
    end.

-spec set_membership(accounts(), caller(), Username :: binary(), Groups :: [binary()]) -> ok | {error, fault()}.
set_membership(Accounts, Caller, Username, Groups) -> set_grants(Accounts, Caller, Username, group, Groups).

-spec set_roles(accounts(), caller(), Username :: binary(), Roles :: [binary()]) -> ok | {error, fault()}.
set_roles(Accounts, Caller, Username, Roles) -> set_grants(Accounts, Caller, Username, role, Roles).

-spec set_permissions(accounts(), caller(), Username :: binary(), Permissions :: [binary()]) -> ok | {error, fault()}.
set_permissions(Accounts, Caller, Username, Permissions) -> set_grants(Accounts, Caller, Username, permission, Permissions).

-spec set_grants(accounts(), caller(), binary(), kylix_local_store:grant(), [binary()]) -> ok | {error, fault()}.
set_grants(Accounts, Caller, Username, Type, Names) ->
    case is_list(Names) andalso lists:all(fun is_name/1, Names) of
        true ->
            managed(Accounts, Caller, Username, ~f"set-{{Type}}s", iolist_to_binary(lists:join(",", Names)), (Conn, #{id := Id}) ->
                maybe
                    ok ?= kylix_local_store:set_grants(Conn, Id, Type, Names, now_s()),
                    still_managed(Conn)
                end);
        false -> {error, invalid_argument}
    end.

-spec list_groups(accounts(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, fault()}.
list_groups(#{store := Store}, Options) ->
    Members = kylix_local_store:read(Store, Conn ->
        [{G, A.username} || A <- kylix_local_store:all(Conn), G <- (kylix_local_store:grants(Conn, A.id)).group]),
    Groups = case Members of
        {ok, Pairs} ->
            Named = maps:groups_from_list(fun({G, _}) -> G end, fun({_, U}) -> U end, Pairs),
            {ok, [#{id => G, name => G, members => Us} || {G, Us} <- lists:sort(maps:to_list(Named))]};
        {error, _} = Err -> Err
    end,
    paged(Groups, G -> G.name, Options).

%% What was done, by whom and to whom, the newest first. The ids are the ones of the accounts.
-spec list_audit(accounts(), caller(), #{limit => pos_integer(), offset => non_neg_integer()}) -> {ok, [kylix_local_store:note()]} | {error, fault()}.
list_audit(#{store := Store} = Accounts, Caller, Options) ->
    maybe
        {ok, _} ?= allowed(Accounts, Caller),
        kylix_local_store:read(Store, Conn -> kylix_local_store:notes(Conn, min(1000, maps:get(limit, Options, 50)), maps:get(offset, Options, 0)))
    end.

%% A copy of the database with the program running. It has the hashes of the passwords.
-spec backup(accounts(), caller(), Path :: binary()) -> ok | {error, fault()}.
backup(#{store := Store} = Accounts, Caller, Path) ->
    maybe
        {ok, Actor} ?= allowed(Accounts, Caller),
        {ok, ok} ?= kylix_local_store:read(Store, Conn -> kylix_db_owner:backup(Conn, Path)),
        as_ok(kylix_local_store:read(Store, Conn -> noted(Conn, Actor, "backup", "", Path)))
    else
        {ok, {error, _} = Err} -> Err;
        {error, _} = Err -> Err
    end.

%% ------------------------------------------------------------------
%% What they have in common
%% ------------------------------------------------------------------

%% A change to one account, by who may do it, and its note: all, or nothing.
-spec managed(accounts(), caller(), binary(), Action :: binary(), Detail :: binary(), fun((conn(), kylix_local_store:account()) -> ok | {error, fault()})) ->
    ok | {error, fault()}.
managed(#{store := Store} = Accounts, Caller, Username, Action, Detail, Change) ->
    as_ok(kylix_local_store:change(Store, Conn ->
        maybe
            {ok, Actor} ?= is_allowed(Accounts, Conn, Caller),
            {ok, #{id := Id} = Account} ?= kylix_local_store:find(Conn, Username),
            ok ?= Change(Conn, Account),
            noted(Conn, Actor, Action, Id, Detail)
        else
            error -> {error, not_found};
            {error, _} = Err -> Err
        end)).

-spec allowed(accounts(), caller()) -> {ok, binary()} | {error, forbidden | unavailable}.
allowed(#{store := Store} = Accounts, Caller) ->
    case kylix_local_store:read(Store, Conn -> is_allowed(Accounts, Conn, Caller)) of
        {ok, Answer} -> Answer;
        {error, _} = Err -> Err
    end.

%% Of an account of here, what it may do is what is kept now: the principal may be of before it lost it.
-spec is_allowed(accounts(), conn(), caller()) -> {ok, Actor :: binary()} | {error, forbidden}.
is_allowed(#{settings := #{issuer := Issuer}}, Conn, Caller) ->
    case kylix_security:is_verified_principal(Caller) andalso Caller of
        #{subject := #{issuer := Issuer, id := Id}} -> Id in kylix_local_store:admins(Conn) ? {ok, Id} : {error, forbidden};
        #{subject := #{issuer := Other, id := Id}, roles := Roles, permissions := Permissions} ->
            case "admin" in Roles orelse "identity:admin" in Permissions of
                true -> {ok, ~f"{{Other}}#{{Id}}"};
                false -> {error, forbidden}
            end;
        _ -> {error, forbidden}
    end.

-spec still_managed(conn()) -> ok | {error, conflict}.
still_managed(Conn) -> kylix_local_store:admins(Conn) === [] ? {error, conflict} : ok.

-spec new_account(accounts(), #{atom() => kylix_security:sec_val()}) -> {ok, kylix_local_store:account()} | {error, fault()}.
new_account(Accounts, #{username := Username, password := Password} = Given) ->
    maybe
        true ?= is_name(Username),
        Name = maps:get(display_name, Given, Username),
        true ?= is_name(Name),
        {ok, Kind} ?= kylix_security:parse_principal_kind(maps:get(kind, Given, user)),
        {ok, Hash} ?= new_hash(Accounts, Password),
        {ok, #{id => ~f"usr_{{kylix_jwt:encode64(crypto:strong_rand_bytes(12))}}", username => Username, display_name => Name, kind => atom_to_binary(Kind),
            enabled => true, password_hash => Hash}}
    else
        {error, unavailable} -> {error, unavailable};
        _ -> {error, invalid_argument}
    end;
new_account(_, _) -> {error, invalid_argument}.

-spec given_grants(#{atom() => kylix_security:sec_val()}) -> {ok, #{kylix_local_store:grant() => [binary()]}} | {error, invalid_argument}.
given_grants(Given) ->
    Grants = #{group => maps:get(groups, Given, []), role => maps:get(roles, Given, []), permission => maps:get(permissions, Given, [])},
    case lists:all(Names -> is_list(Names) andalso lists:all(fun is_name/1, Names), maps:values(Grants)) of
        true -> {ok, Grants};
        false -> {error, invalid_argument}
    end.

-spec inserted(conn(), Actor :: binary(), kylix_local_store:account(), #{kylix_local_store:grant() => [binary()]}) -> user().
inserted(Conn, Actor, #{id := Id} = Account, Grants) ->
    kylix_local_store:insert(Conn, Account),
    [kylix_local_store:set_grants(Conn, Id, Type, Names, now_s()) || Type := Names <- Grants],
    noted(Conn, Actor, "create", Id, Account.username),
    user(Account, kylix_local_store:grants(Conn, Id)).

-spec new_hash(accounts(), binary()) -> {ok, kylix_password:kept()} | {error, invalid_argument | unavailable}.
new_hash(#{gate := Gate, settings := Settings}, Password) ->
    case kylix_password:is_acceptable(Password, Settings.password_min) of
        false -> {error, invalid_argument};
        true ->
            case kylix_password:hash(Gate, Password, Settings.kdf_iterations) of
                {ok, Hash} -> {ok, Hash};
                {error, busy} -> {error, unavailable}
            end
    end.

-spec with_grants(conn(), Id :: binary()) -> {ok, kylix_local_store:account(), map()} | error.
with_grants(Conn, Id) ->
    case kylix_local_store:find_id(Conn, Id) of
        {ok, Account} -> {ok, Account, kylix_local_store:grants(Conn, Id)};
        error -> error
    end.

-spec noted(conn(), Actor :: binary(), Action :: binary(), Target :: binary(), Detail :: binary()) -> ok.
noted(Conn, Actor, Action, Target, Detail) ->
    kylix_local_store:note(Conn, #{at => now_s(), actor => Actor, action => Action, target => Target, detail => Detail}).

-spec principal(accounts(), kylix_local_store:account(), map()) -> kylix_security:authn_result().
principal(#{settings := #{issuer := Issuer}}, #{id := Id, kind := Kind, display_name := Name, username := Username}, Grants) ->
    {ok, KindAtom} = kylix_security:parse_principal_kind(Kind),
    case kylix_security:principal_from_claims(#{
        subject => kylix_security:subject(Issuer, Id),
        kind => KindAtom,
        groups => Grants.group,
        roles => Grants.role,
        permissions => Grants.permission,
        display_name => Name,
        attributes => #{"username" => Username}
    }, #{provider => local, source => Issuer}) of
        {ok, Principal} -> {ok, Principal};
        {error, _} -> {error, invalid_credentials}
    end.

-spec user(kylix_local_store:account(), map()) -> user().
user(#{id := Id, username := Username, display_name := Name, kind := Kind0, enabled := Enabled}, Grants) ->
    {ok, Kind} = kylix_security:parse_principal_kind(Kind0),
    #{id => Id, username => Username, display_name => Name, kind => Kind, enabled => Enabled, groups => Grants.group, roles => Grants.role}.

-spec paged({ok, [T]} | {error, fault()}, fun((T) -> binary()), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, fault()}.
paged({error, _} = Err, _, _) -> Err;
paged({ok, All}, Name, Options) ->
    Wanted = case Options of
        #{name := N} -> [I || I <- All, Name(I) === N];
        #{filter := F} -> [I || I <- All, string:find(string:casefold(Name(I)), string:casefold(F)) =/= nomatch];
        _ -> All
    end,
    Offset = maps:get(offset, Options, 0),
    Total = length(Wanted),
    Items = lists:sublist(lists:nthtail(min(Offset, Total), Wanted), maps:get(limit, Options, 50)),
    {ok, #{items => Items, total => Total, has_more => Offset + length(Items) < Total}}.

%% Of an account, a group or a role: some text, without control characters.
-spec is_name(kylix_security:sec_val()) -> boolean().
is_name(Name) when is_binary(Name), Name =/= <<>>, byte_size(Name) =< ?MAX_NAME ->
    case unicode:characters_to_list(Name) of
        Characters when is_list(Characters) -> lists:all(C -> C >= 32 andalso C =/= 127, Characters) andalso string:trim(Name) === Name;
        _ -> false
    end;
is_name(_) -> false.

-spec now_s() -> integer().
now_s() -> erlang:system_time(second).

-spec as_ok({ok, ok} | {error, fault()}) -> ok | {error, fault()}.
as_ok({ok, _}) -> ok;
as_ok({error, _} = Err) -> Err.
