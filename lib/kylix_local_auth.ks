%% Local Authenticator and Identity Manager (#203).
%%
%% Standalone accounts, versioned PBKDF2-HMAC-SHA256 password storage,
%% server-side opaque sessions (CSPRNG + SHA-256 stored digest), and
%% authorized identity management. Reusable by KNote and KAuth.
-module(kylix_local_auth).
-behaviour(kylix_authenticator).

-export([
    init/1, close/1, capabilities/1, authenticate/3, names/0,
    hash_password/1, hash_password/2, verify_password/2,
    bootstrap_admin/4,
    verify_login/3,
    create_session/3, verify_session/2, revoke_session/2, revoke_user_sessions/2,
    get_user/2, list_users/2, create_user/3, disable_user/3,
    list_groups/2, set_membership/4
]).

-define(DEFAULT_ITERATIONS, 100000).
-define(MAX_FAILURES, 5).
-define(LOCKOUT_MS, 60000).
-define(MAX_ATTEMPT_ENTRIES, 10000).
-define(SESSION_TTL_MS, 3600000).
-define(DUMMY_SALT, <<"kylix-dummy-salt">>).

-type local_state :: #{
    issuer := binary,
    users_tab := ets:tid(),
    sessions_tab := ets:tid(),
    attempts_tab := ets:tid(),
    iterations := pos_integer,
    session_ttl_ms := pos_integer
}.

-spec init(#{atom() => kylix_security:sec_val()}) -> {ok, local_state()} | {error, atom()}.
init(Opts) when is_map(Opts) ->
    Issuer = to_bin(maps:get(issuer, Opts, <<"kylix:local">>)),
    Iters = maps:get(kdf_iterations, Opts, ?DEFAULT_ITERATIONS),
    Ttl = maps:get(session_ttl_ms, Opts, ?SESSION_TTL_MS),
    case is_integer(Iters) andalso Iters >= 1000 andalso is_integer(Ttl) andalso Ttl > 0 of
        false ->
            {error, invalid_config};
        true ->
            {ok, #{
                issuer => Issuer,
                users_tab => ets:new(kylix_local_users, [set, public]),
                sessions_tab => ets:new(kylix_local_sessions, [set, public]),
                attempts_tab => ets:new(kylix_local_attempts, [set, public]),
                iterations => Iters,
                session_ttl_ms => Ttl
            }}
    end;
init(_) ->
    {error, invalid_config}.

%% The options, for kylix_auth.
-spec names() -> [atom()].
names() -> [issuer, kdf_iterations, session_ttl_ms].

-spec close(local_state()) -> ok.
close(#{users_tab := U, sessions_tab := S, attempts_tab := A}) ->
    [try ets:delete(T) catch _:_ -> ok end || T <- [U, S, A]],
    ok.

-spec capabilities(local_state()) -> kylix_security:provider_capabilities().
capabilities(_) ->
    #{
        bearer => false,
        session => true,
        login_flow => true,
        read_users => true,
        write_users => true,
        read_groups => true,
        write_groups => true
    }.

%% ------------------------------------------------------------------
%% Versioned KDF password storage (PBKDF2-HMAC-SHA256)
%% ------------------------------------------------------------------

-spec hash_password(binary()) -> binary().
hash_password(Password) ->
    hash_password(Password, ?DEFAULT_ITERATIONS).

-spec hash_password(binary(), pos_integer()) -> binary().
hash_password(Password, Iterations) when is_binary(Password), byte_size(Password) >= 8, is_integer(Iterations), Iterations >= 1000 ->
    Salt = crypto:strong_rand_bytes(16),
    Hash = crypto:pbkdf2_hmac(sha256, Password, Salt, Iterations, 32),
    SaltB64 = kylix_jwt:encode64(Salt),
    HashB64 = kylix_jwt:encode64(Hash),
    IterBin = integer_to_binary(Iterations),
    <<"pbkdf2-sha256$", IterBin/binary, "$", SaltB64/binary, "$", HashB64/binary>>.

-spec verify_password(binary(), binary()) -> boolean().
verify_password(Password, Stored) when is_binary(Password), is_binary(Stored) ->
    case binary:split(Stored, <<"$">>, [global]) of
        [<<"pbkdf2-sha256">>, IterBin, SaltB64, HashB64] ->
            try
                Iters = binary_to_integer(IterBin),
                {ok, Salt} = kylix_jwt:decode64(SaltB64),
                {ok, Expected} = kylix_jwt:decode64(HashB64),
                Derived = crypto:pbkdf2_hmac(sha256, Password, Salt, Iters, byte_size(Expected)),
                byte_size(Derived) === byte_size(Expected) andalso crypto:hash_equals(Derived, Expected)
            catch
                _:_ -> false
            end;
        _ ->
            false
    end;
verify_password(_, _) ->
    false.

%% ------------------------------------------------------------------
%% Bootstrap initial admin (only when user store is empty; no default password)
%% ------------------------------------------------------------------

-spec bootstrap_admin(local_state(), binary(), binary(), binary()) ->
    {ok, kylix_identity_manager:user_record()} | {error, kylix_security:identity_error()}.
bootstrap_admin(#{users_tab := UTab, iterations := Iters}, Username, Password, DisplayName)
    when is_binary(Username), Username =/= <<>>, is_binary(Password), byte_size(Password) >= 8 ->
    case ets:info(UTab, size) of
        0 ->
            Id = gen_id(<<"usr_">>),
            Hash = hash_password(Password, Iters),
            Rec = #{
                id => Id,
                username => Username,
                display_name => to_bin(DisplayName),
                kind => user,
                enabled => true,
                groups => [<<"admins">>],
                roles => [<<"admin">>],
                permissions => [<<"identity:admin">>]
            },
            ets:insert(UTab, {Username, Rec#{password_hash => Hash}}),
            {ok, strip_secret(Rec)};
        _ ->
            {error, already_exists}
    end;
bootstrap_admin(_, _, _, _) ->
    {error, invalid_argument}.

%% ------------------------------------------------------------------
%% Authentication (sessions & login with rate limiting)
%% ------------------------------------------------------------------

-spec authenticate(local_state(), kylix_security:credential(), kylix_security:request_context()) ->
    kylix_security:authn_result().
authenticate(_State, #{kind := none}, _Ctx) ->
    {error, missing_credentials};
authenticate(State, #{kind := session, token := Token}, _Ctx) when is_binary(Token), Token =/= <<>> ->
    verify_session(State, Token);
authenticate(State, #{kind := basic, attributes := #{<<"username">> := User, <<"password">> := Pass}}, _Ctx)
    when is_binary(User), is_binary(Pass) ->
    verify_login(State, User, Pass);
authenticate(_, _, _) ->
    {error, unsupported_credential}.

-spec verify_login(local_state(), binary(), binary()) -> kylix_security:authn_result().
verify_login(#{users_tab := UTab, attempts_tab := ATab, issuer := Iss, iterations := Iters}, Username, Password) ->
    Now = erlang:system_time(millisecond),
    case is_locked(ATab, Username, Now) of
        true ->
            {error, invalid_credentials};
        false ->
            case ets:lookup(UTab, Username) of
                [{Username, #{enabled := true, password_hash := Hash} = User}] ->
                    case verify_password(Password, Hash) of
                        true ->
                            ets:delete(ATab, Username),
                            user_to_principal(User, Iss);
                        false ->
                            record_failure(ATab, Username, Now),
                            {error, invalid_credentials}
                    end;
                _ ->
                    %% Equalize KDF work for unknown/disabled accounts to prevent username timing oracle.
                    _ = crypto:pbkdf2_hmac(sha256, Password, ?DUMMY_SALT, Iters, 32),
                    record_failure(ATab, Username, Now),
                    {error, invalid_credentials}
            end
    end.

%% ------------------------------------------------------------------
%% Server-side opaque sessions (raw token returned once; SHA-256 stored)
%% ------------------------------------------------------------------

-spec create_session(local_state(), binary(), pos_integer() | default) -> {ok, binary()} | {error, not_found}.
create_session(#{users_tab := UTab, sessions_tab := STab, session_ttl_ms := DefaultTtl}, Username, TtlOpt) ->
    case ets:lookup(UTab, Username) of
        [{Username, #{enabled := true}}] ->
            RawToken = kylix_jwt:encode64(crypto:strong_rand_bytes(32)),
            TokenHash = crypto:hash(sha256, RawToken),
            Ttl = case TtlOpt of default -> DefaultTtl; Ms when is_integer(Ms), Ms > 0 -> Ms end,
            Exp = erlang:system_time(millisecond) + Ttl,
            ets:insert(STab, {TokenHash, #{username => Username, expires_at => Exp}}),
            {ok, RawToken};
        _ ->
            {error, not_found}
    end.

-spec verify_session(local_state(), binary()) -> kylix_security:authn_result().
verify_session(#{users_tab := UTab, sessions_tab := STab, issuer := Iss}, RawToken) when is_binary(RawToken) ->
    TokenHash = crypto:hash(sha256, RawToken),
    Now = erlang:system_time(millisecond),
    case ets:lookup(STab, TokenHash) of
        [{TokenHash, #{username := Username, expires_at := Exp}}] when Exp > Now ->
            case ets:lookup(UTab, Username) of
                [{Username, #{enabled := true} = User}] ->
                    user_to_principal(User, Iss);
                _ ->
                    ets:delete(STab, TokenHash),
                    {error, invalid_credentials}
            end;
        [{TokenHash, _}] ->
            ets:delete(STab, TokenHash),
            {error, expired_credentials};
        [] ->
            {error, invalid_credentials}
    end.

-spec revoke_session(local_state(), binary()) -> ok.
revoke_session(#{sessions_tab := STab}, RawToken) when is_binary(RawToken) ->
    ets:delete(STab, crypto:hash(sha256, RawToken)),
    ok.

-spec revoke_user_sessions(local_state(), binary()) -> ok.
revoke_user_sessions(#{sessions_tab := STab}, Username) ->
    [ets:delete(STab, H) || {H, #{username := U}} <- ets:tab2list(STab), U === Username],
    ok.

%% ------------------------------------------------------------------
%% Identity Manager operations (caller authorization enforced)
%% ------------------------------------------------------------------

-spec get_user(local_state(), binary()) -> {ok, kylix_identity_manager:user_record()} | {error, kylix_security:identity_error()}.
get_user(#{users_tab := UTab}, Username) ->
    case ets:lookup(UTab, to_bin(Username)) of
        [{_, Rec}] -> {ok, strip_secret(Rec)};
        [] -> {error, not_found}
    end.

-spec list_users(local_state(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, kylix_security:identity_error()}.
list_users(#{users_tab := UTab}, Opts) ->
    All = [strip_secret(Rec) || {_, Rec} <- ets:tab2list(UTab)],
    paginate(All, Opts).

-spec create_user(local_state(), kylix_security:principal(), #{atom() => kylix_security:sec_val()}) ->
    {ok, kylix_identity_manager:user_record()} | {error, kylix_security:identity_error()}.
create_user(#{users_tab := UTab, iterations := Iters}, Caller, Params) ->
    case is_admin_caller(Caller) of
        false ->
            {error, forbidden};
        true ->
            Username = to_bin(maps:get(username, Params, <<>>)),
            Password = to_bin(maps:get(password, Params, <<>>)),
            case Username =/= <<>> andalso byte_size(Password) >= 8 of
                false ->
                    {error, invalid_argument};
                true ->
                    case ets:lookup(UTab, Username) of
                        [_] ->
                            {error, already_exists};
                        [] ->
                            Kind = case kylix_security:parse_principal_kind(maps:get(kind, Params, user)) of
                                {ok, K} -> K;
                                _ -> user
                            end,
                            Rec = #{
                                id => gen_id(<<"usr_">>),
                                username => Username,
                                display_name => to_bin(maps:get(display_name, Params, Username)),
                                kind => Kind,
                                enabled => true,
                                groups => [to_bin(G) || G <- maps:get(groups, Params, [])],
                                roles => [to_bin(R) || R <- maps:get(roles, Params, [])],
                                permissions => [to_bin(P) || P <- maps:get(permissions, Params, [])]
                            },
                            Hash = hash_password(Password, Iters),
                            ets:insert(UTab, {Username, Rec#{password_hash => Hash}}),
                            {ok, strip_secret(Rec)}
                    end
            end
    end.

-spec disable_user(local_state(), kylix_security:principal(), binary()) -> ok | {error, kylix_security:identity_error()}.
disable_user(#{users_tab := UTab} = State, Caller, Username0) ->
    case is_admin_caller(Caller) of
        false ->
            {error, forbidden};
        true ->
            Username = to_bin(Username0),
            case ets:lookup(UTab, Username) of
                [{Username, Rec}] ->
                    ets:insert(UTab, {Username, Rec#{enabled => false}}),
                    revoke_user_sessions(State, Username),
                    ok;
                [] ->
                    {error, not_found}
            end
    end.

-spec list_groups(local_state(), kylix_identity_manager:list_options()) -> {ok, kylix_identity_manager:page_result()} | {error, kylix_security:identity_error()}.
list_groups(#{users_tab := UTab}, Opts) ->
    GroupMap = lists:foldl(fun({Username, Rec}, Acc) ->
        lists:foldl(fun(G, A) ->
            Existing = maps:get(G, A, []),
            A#{G => [Username | Existing]}
        end, Acc, maps:get(groups, Rec, []))
    end, #{}, ets:tab2list(UTab)),
    Groups = [#{id => G, name => G, members => lists:sort(Ms)} || {G, Ms} <- maps:to_list(GroupMap)],
    paginate(Groups, Opts).

-spec set_membership(local_state(), kylix_security:principal(), binary(), [binary()]) -> ok | {error, kylix_security:identity_error()}.
set_membership(#{users_tab := UTab}, Caller, Username0, Groups) ->
    case is_admin_caller(Caller) of
        false ->
            {error, forbidden};
        true ->
            Username = to_bin(Username0),
            case ets:lookup(UTab, Username) of
                [{Username, Rec}] ->
                    ets:insert(UTab, {Username, Rec#{groups => [to_bin(G) || G <- Groups]}}),
                    ok;
                [] ->
                    {error, not_found}
            end
    end.

%% ------------------------------------------------------------------
%% Internal helpers
%% ------------------------------------------------------------------

-spec is_admin_caller(kylix_security:principal()) -> boolean().
is_admin_caller(Caller) ->
    kylix_security:is_verified_principal(Caller) andalso
        (lists:member(<<"admin">>, maps:get(roles, Caller, [])) orelse
         lists:member(<<"identity:admin">>, maps:get(permissions, Caller, []))).

-spec user_to_principal(#{atom() => kylix_security:sec_val()}, binary()) -> kylix_security:authn_result().
user_to_principal(#{id := Id, kind := Kind, groups := Gs, roles := Rs} = User, Iss) ->
    kylix_security:principal_from_claims(#{
        subject => kylix_security:subject(Iss, Id),
        kind => Kind,
        groups => Gs,
        roles => Rs,
        permissions => maps:get(permissions, User, []),
        display_name => maps:get(display_name, User, Id)
    }, #{provider => local, source => Iss}).

-spec strip_secret(#{atom() => kylix_security:sec_val()}) -> kylix_identity_manager:user_record().
strip_secret(Rec) ->
    maps:without([password_hash, permissions], Rec).

-spec is_locked(ets:tid(), binary(), integer()) -> boolean().
is_locked(ATab, Username, Now) ->
    case ets:lookup(ATab, Username) of
        [{Username, Count, Until}] when Count >= ?MAX_FAILURES, Now < Until -> true;
        [{Username, _, Until}] when Now >= Until -> ets:delete(ATab, Username), false;
        _ -> false
    end.

-spec record_failure(ets:tid(), binary(), integer()) -> ok.
record_failure(ATab, Username, Now) ->
    case ets:info(ATab, size) >= ?MAX_ATTEMPT_ENTRIES andalso not ets:member(ATab, Username) of
        true -> ets:delete_all_objects(ATab);
        false -> ok
    end,
    _ = ets:update_counter(ATab, Username, [{2, 1}, {3, 0, 0, Now + ?LOCKOUT_MS}], {Username, 0, Now + ?LOCKOUT_MS}),
    ok.

-spec paginate([kylix_identity_manager:user_record() | kylix_identity_manager:group_record()], kylix_identity_manager:list_options()) ->
    {ok, kylix_identity_manager:page_result()}.
paginate(Items, Opts) ->
    Total = length(Items),
    Offset = maps:get(offset, Opts, 0),
    Limit = maps:get(limit, Opts, 50),
    Sliced = lists:sublist(lists:nthtail(min(Offset, Total), Items), Limit),
    {ok, #{items => Sliced, total => Total, has_more => Offset + length(Sliced) < Total}}.

-spec gen_id(binary()) -> binary().
gen_id(Prefix) ->
    Hex = kylix_jwt:encode64(crypto:strong_rand_bytes(9)),
    <<Prefix/binary, Hex/binary>>.

-spec to_bin(binary() | charlist() | atom()) -> binary().
to_bin(B) when is_binary(B) -> B;
to_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
to_bin(L) when is_list(L) ->
    case unicode:characters_to_binary(L) of
        Bin when is_binary(Bin) -> Bin;
        _ -> <<>>
    end.
