%% The sessions of an application, for every way to come in: a server of identity (#202) and the local accounts (#203). There is
%% one service, and the entries are in a provider of kylix_kv_provider, that the section session of security: chooses (#253, #255).
%%
%%     {ok, Sessions} = kylix_session:open(#{provider => "memory"}, #{idle_timeout => 1800, absolute_timeout => 28800, namespace => "loja"}),
%%     {ok, #{token := Token}} = kylix_session:create(Sessions, Subject, Private),
%%     {ok, #{session := #session{}, private := Private}} = kylix_session:find(Sessions, Token).
%%
%% Who has the token has the session. The provider gets the SHA-256 of the token, and a text that only the token opens: who copies
%% the database has neither the tokens of the server of identity nor what the application keeps, and cannot come in.
%%
%% An application never calls these. It has session.id and session.data.theme while it answers a request (kylix_ks), and changes
%% the data with kylix_session:update(#{theme => "dark"}), that the compiler makes a call of change/2.
-module(kylix_session).
-export([open/2, close/1, names/0, create/3, find/2, renew/4, rotate/2, drop/2, new_token/0]).
%% Of the session of this request
-export([seen/2, change/2, revoke/0]).
-export_type([sessions/0, store/0, limits/0, session/0, found/0, bound/0, session_error/0]).

-include("kylix_session.hrl").

-type session() :: #session{}.
%% Seconds since the last use, and since the beginning.
-type limits() :: #{idle_timeout := pos_integer(), absolute_timeout := pos_integer(), namespace := binary()}.
%% Where they are: the memory, if nothing is said. The names are the ones of a store of -kv (docs/KV.md).
-type store() :: #{provider => binary(), namespace => binary(), url => binary(), username => binary(), password => binary(), timeout => pos_integer(), max_entries => pos_integer()}.
%% In milliseconds
-opaque sessions() :: #{store := kylix_kv:opened(), idle := pos_integer(), absolute := pos_integer()}.
%% What the way to come in keeps, and the application does not see.
-type private() :: map().
%% For kylix_flash: the session as the application sees it, and how to change it.
-opaque bound() :: {session(), place()}.
-type found() :: #{session := session(), private := private(), renewed := non_neg_integer(), bound := bound()}.
-type place() :: #{sessions := sessions(), hash := binary(), key := binary()}.
-type kept() :: #{session := session(), private := private(), renewed := non_neg_integer()}.
-type login() :: #{token := binary(), session := session()}.

%% unavailable: nothing was changed. timeout: nobody knows whether it was.
-enum session_error { not_found, unavailable, timeout, full, too_large, invalid_data }.

%% Of the same person. The oldest ends.
-define(MAX_SESSIONS, 20).
-define(MAX_DATA, 65536).
-define(FORMAT, 1).
%% Only one asks the server of identity for new tokens, in all of the programs.
-define(LOCK_MS, 30000).
-define(WAIT_MS, 60000).
-define(TRIES, 100).

%% ------------------------------------------------------------------
%% The service
%% ------------------------------------------------------------------

%% The options that say where the sessions are.
-spec names() -> [atom()].
names() -> [provider, url, username, password, timeout, max_entries, namespace].

-spec open(Where :: store(), limits()) -> {ok, sessions()} | {error, Why :: binary()}.
open(Where, #{idle_timeout := Idle, absolute_timeout := Absolute, namespace := Default}) ->
    Config = maps:merge(#{provider => "memory", namespace => Default}, Where),
    case kylix_kv:connected(Config#{namespace := <<"session/", (Config.namespace)/binary>>}) of
        {ok, Store} -> {ok, #{store => Store, idle => Idle * 1000, absolute => Absolute * 1000}};
        {error, Why} -> {error, Why}
    end.

-spec close(sessions()) -> ok.
close(#{store := #{provider := Provider, state := State}}) -> Provider:close(State).

-spec new_token() -> binary().
new_token() -> kylix_jwt:encode64(crypto:strong_rand_bytes(32)).

-spec create(sessions(), kylix_security:subject(), private()) -> {ok, login()} | {error, session_error()}.
create(#{absolute := Absolute} = Sessions, Subject, Private) ->
    Now = now_ms(),
    Session = #session{id = kylix_jwt:encode64(crypto:strong_rand_bytes(16)), subject = Subject, created_at = Now, expires_at = Now + Absolute, last_accessed = Now},
    written(Sessions, #{session => Session, private => Private, renewed => 0}, none).

%% The session of a new token. Replaced: the one that it takes the place of.
-spec written(sessions(), kept(), Replaced :: binary() | none) -> {ok, login()} | {error, session_error()}.
written(Sessions, #{session := Session} = Kept, Replaced) ->
    Token = new_token(),
    #{hash := Hash} = Place = place(Sessions, Token),
    maybe
        ok ?= stored(Place, Kept, absent),
        ok ?= listed(Sessions, Session, Hash, Replaced),
        {ok, #{token => Token, session => Session}}
    else
        {error, Why} ->
            %% Nobody has the token.
            _ = erased(Sessions, Hash),
            {error, Why}
    end.

%% What there is with this token, and that it was used now. One that ended and one that never was are the same.
-spec find(sessions(), Token :: binary()) -> {ok, found()} | {error, not_found | unavailable}.
find(Sessions, Token) ->
    Place = place(Sessions, Token),
    case kept(Place) of
        {ok, #{session := Session} = Kept, Version} ->
            Seen = touched(Place, Kept, Version, now_ms()),
            {ok, Kept#{session := Session#session{last_accessed = Seen}, bound => {Session#session{last_accessed = Seen}, Place}}};
        {error, not_found} -> {error, not_found};
        {error, _} -> {error, unavailable}
    end.

%% Not in every request: a minute, or less when a session ends soon. If somebody else changed it now, it was used.
-spec touched(place(), kept(), kylix_kv_provider:version(), Now :: integer()) -> integer().
touched(#{sessions := #{idle := Idle}} = Place, #{session := #session{last_accessed = Seen} = Session} = Kept, Version, Now) ->
    case Now - Seen < min(60000, Idle div 10) of
        true -> Seen;
        false -> _ = stored(Place, Kept#{session := Session#session{last_accessed = Now}}, {version, Version}), Now
    end.

%% Another token for the same session, that ends when it would. The one before stops working.
-spec rotate(sessions(), Token :: binary()) -> {ok, binary()} | {error, session_error()}.
rotate(Sessions, Token) ->
    #{hash := Old} = Place = place(Sessions, Token),
    maybe
        {ok, Kept, _} ?= kept(Place),
        {ok, #{token := New}} ?= written(Sessions, Kept, Old),
        case erased(Sessions, Old) of
            ok -> {ok, New};
            {error, Why} ->
                _ = drop(Sessions, New),
                {error, Why}
        end
    end.

%% Ends it, and gives what the way to come in kept. After an error the session may be there.
-spec drop(sessions(), Token :: binary()) -> {ok, private()} | none | {error, unavailable}.
drop(Sessions, Token) ->
    #{hash := Hash} = Place = place(Sessions, Token),
    Found = kept(Place),
    case {erased(Sessions, Hash), Found} of
        {ok, {ok, #{private := Private}, _}} -> {ok, Private};
        {ok, {error, not_found}} -> none;
        {ok, {error, _}} -> none;
        {{error, _}, _} -> {error, unavailable}
    end.

%% Change gives what is kept from now on, and it runs once however many ask for it at the same time, here or in another program: all
%% of them have its answer. Who saw an older one gets the one of now. ended: the session is not good any more. unavailable: it stays
%% as it is. It goes on when who asked for it gives up: the server may have changed the token already.
-spec renew(sessions(), Token :: binary(), found(), fun((private()) -> {ok, private()} | {error, ended | unavailable})) ->
    {ok, private()} | {error, not_found | unavailable}.
renew(Sessions, Token, #{renewed := Renewed}, Change) ->
    Place = place(Sessions, Token),
    {_, Worker} = spawn_monitor(fun() -> exit({renewed, renewed(Place, Renewed, Change, now_ms() + ?WAIT_MS)}) end),
    receive
        {'DOWN', Worker, process, _, {renewed, Answer}} -> Answer;
        {'DOWN', Worker, process, _, Why} ->
            logger:error("kylix_session: ~0tp", [is_tuple(Why) andalso tuple_size(Why) === 2 ? element(1, Why) : crashed]),
            {error, unavailable}
    end.

-spec renewed(place(), non_neg_integer(), fun((private()) -> {ok, private()} | {error, ended | unavailable}), Until :: integer()) ->
    {ok, private()} | {error, not_found | unavailable}.
renewed(#{sessions := Sessions, hash := Hash} = Place, Renewed, Change, Until) ->
    maybe
        {ok, #{renewed := Renewed}, _} ?= kept(Place),
        Lock = {put, <<>>, absent, {set, ?LOCK_MS}},
        {ok, Mine} ?= changed(Sessions, <<"l", Hash/binary>>, Lock),
        try changed_by(Place, Renewed, Change)
        after changed(Sessions, <<"l", Hash/binary>>, {delete, {version, Mine}})
        end
    else
        {ok, #{private := Private}, _} -> {ok, Private};
        {error, conflict} ->
            case now_ms() < Until of
                true -> timer:sleep(20 + rand:uniform(30)), renewed(Place, Renewed, Change, Until);
                false -> {error, unavailable}
            end;
        {error, not_found} -> {error, not_found};
        {error, _} -> {error, unavailable}
    end.

%% With the lock. Who had it before may have done the work.
-spec changed_by(place(), non_neg_integer(), fun((private()) -> {ok, private()} | {error, ended | unavailable})) -> {ok, private()} | {error, not_found | unavailable}.
changed_by(#{sessions := Sessions, hash := Hash} = Place, Renewed, Change) ->
    case kept(Place) of
        {ok, #{renewed := Renewed, private := Private}, _} ->
            case Change(Private) of
                {ok, New} ->
                    %% The data may have been changed in the meantime.
                    case rewritten(Place, Kept -> {ok, Kept#{private := New, renewed := Renewed + 1}}, ?TRIES) of
                        {ok, _} -> {ok, New};
                        {error, not_found} -> {error, not_found};
                        {error, _} -> {error, unavailable}
                    end;
                {error, ended} -> _ = erased(Sessions, Hash), {error, not_found};
                {error, unavailable} -> {error, unavailable}
            end;
        {ok, #{private := Private}, _} -> {ok, Private};
        {error, not_found} -> {error, not_found};
        {error, _} -> {error, unavailable}
    end.

%% ------------------------------------------------------------------
%% The session of this request
%% ------------------------------------------------------------------

%% What was kept with another type of -session, by an older program, is not of this one: the data begins empty again.
-spec seen(Is :: fun((dynamic()) -> boolean()), session()) -> dynamic().
seen(Is, #session{data = Data} = Session) -> Is(Data) ? Session : Session#session{data = #{}}.

%% The keys of Patch take the place of the ones that are there, and the others stay: of two requests at the same time, each one with
%% its key, both are kept. This process sees the new data; the other ones, in their next request.
-spec change(Is :: fun((dynamic()) -> boolean()), Patch :: map()) -> ok | {error, session_error()}.
change(Is, Patch) when is_map(Patch) ->
    {_, Place} = kylix_context:bound(),
    Merged = fun(#{session := Session} = Kept) ->
        #session{data = Data} = seen(Is, Session),
        new_data(Is, maps:merge(Data, Patch), Session, Kept)
    end,
    Changed = rewritten(Place, Merged, ?TRIES),
    case Changed of
        {ok, #{session := New}} -> kylix_context:rebind({New, Place});
        {error, Why} -> {error, Why}
    end.

-spec new_data(fun((dynamic()) -> boolean()), map(), session(), kept()) -> {ok, kept()} | {error, session_error()}.
new_data(Is, Data, Session, Kept) ->
    case {Is(Data), erlang:external_size(Data) =< ?MAX_DATA} of
        {true, true} -> {ok, Kept#{session := Session#session{data = Data}}};
        {false, _} -> {error, invalid_data};
        {true, false} -> {error, too_large}
    end.

%% Ends it: the next request with this cookie is of nobody. This one goes on.
-spec revoke() -> ok | {error, unavailable}.
revoke() ->
    {_, #{sessions := Sessions, hash := Hash}} = kylix_context:bound(),
    case erased(Sessions, Hash) of ok -> ok; {error, _} -> {error, unavailable} end.

%% ------------------------------------------------------------------
%% The entries: s and the hash of the token is a session, l and the hash is who renews it, u and the hash of a subject is the list
%% of its sessions, the newest first.
%% ------------------------------------------------------------------

-spec place(sessions(), Token :: binary()) -> place().
place(Sessions, Token) -> #{sessions => Sessions, hash => crypto:hash(sha256, Token), key => crypto:mac(hmac, sha256, Token, "kylix_session")}.

-spec kept(place()) -> {ok, kept(), kylix_kv_provider:version()} | {error, session_error()}.
kept(#{sessions := #{store := #{provider := Provider, state := State}}, hash := Hash, key := Key}) ->
    Now = now_ms(),
    case Provider:read(State, <<"s", Hash/binary>>) of
        {ok, #{value := Text, version := Version}} ->
            case opened(Text, Key, Hash) of
                {ok, #{session := #session{expires_at = Until}} = Kept} when Until > Now -> {ok, Kept, Version};
                _ -> {error, not_found}
            end;
        {error, not_found} -> {error, not_found};
        {error, Why} -> {error, as_error(Why)}
    end.

%% It stays until it is not used for the idle time, and never after its end.
-spec stored(place(), kept(), kylix_kv_provider:condition()) -> ok | {error, session_error() | conflict}.
stored(#{sessions := #{idle := Idle} = Sessions, hash := Hash, key := Key}, #{session := #session{expires_at = Until, last_accessed = Seen}} = Kept, Condition) ->
    Left = min(Until, Seen + Idle) - now_ms(),
    maybe
        true ?= Left > 0 orelse {error, not_found},
        {ok, _} ?= changed(Sessions, <<"s", Hash/binary>>, {put, closed(Kept, Key, Hash), Condition, {set, Left}}),
        ok
    end.

%% Without losing what another one changes.
-spec rewritten(place(), fun((kept()) -> {ok, kept()} | {error, session_error()}), Left :: non_neg_integer()) -> {ok, kept()} | {error, session_error()}.
rewritten(_, _, 0) -> {error, unavailable};
rewritten(Place, Change, Left) ->
    maybe
        {ok, Kept, Version} ?= kept(Place),
        {ok, New} ?= Change(Kept),
        case stored(Place, New, {version, Version}) of
            ok -> {ok, New};
            {error, conflict} -> timer:sleep(rand:uniform(3) - 1), rewritten(Place, Change, Left - 1);
            {error, Why} -> {error, Why}
        end
    end.

-spec erased(sessions(), Hash :: binary()) -> ok | {error, session_error()}.
erased(Sessions, Hash) ->
    case changed(Sessions, <<"s", Hash/binary>>, {delete, any}) of
        {ok, _} -> ok;
        {error, conflict} -> {error, unavailable};
        {error, Why} -> {error, Why}
    end.

%% The sessions of a person, for them not to be without end. The ones that go out of the list end.
-spec listed(sessions(), session(), Hash :: binary(), Replaced :: binary() | none) -> ok | {error, session_error()}.
listed(#{store := #{provider := Provider, state := State}, absolute := Absolute} = Sessions, #session{subject = Subject, expires_at = Until} = Session, Hash, Replaced) ->
    #{issuer := Issuer, id := Id} = Subject,
    Key = <<"u", (crypto:hash(sha256, <<(byte_size(Issuer)):32, Issuer/binary, Id/binary>>))/binary>>,
    {Found, Condition} = case Provider:read(State, Key) of
        {ok, #{value := Text, version := Version}} -> {[{H, U} || <<H:32/binary, U:64>> <= Text], {version, Version}};
        {error, not_found} -> {[], absent};
        {error, Why} -> {{error, as_error(Why)}, absent}
    end,
    maybe
        true ?= is_list(Found) orelse Found,
        Now = now_ms(),
        {Stay, Out} = split([{Hash, Until} | [E || {H, U} = E <- Found, U > Now, H =/= Replaced]], ?MAX_SESSIONS),
        case changed(Sessions, Key, {put, <<<<H/binary, U:64>> || {H, U} <- Stay>>, Condition, {set, Absolute}}) of
            {ok, _} ->
                [_ = erased(Sessions, H) || {H, _} <- Out],
                ok;
            {error, Lost} when Lost === conflict; Lost === not_found -> listed(Sessions, Session, Hash, Replaced);
            {error, Failed} -> {error, Failed}
        end
    end.

-spec split([T], non_neg_integer()) -> {[T], [T]}.
split(List, N) -> length(List) > N ? lists:split(N, List) : {List, []}.

-spec changed(sessions(), Key :: binary(), kylix_kv_provider:change()) -> {ok, kylix_kv_provider:version()} | {error, session_error() | conflict}.
changed(#{store := #{provider := Provider, state := State}}, Key, Change) ->
    case Provider:change(State, Key, Change) of
        {ok, Version} -> {ok, Version};
        {error, conflict} -> {error, conflict};
        {error, Why} -> {error, as_error(Why)}
    end.

-spec as_error(kylix_kv_provider:reason()) -> session_error().
as_error(Why) when Why === not_found; Why === timeout; Why === full; Why === too_large -> Why;
as_error(_) -> unavailable.

%% The key is of the token, that is not in the provider, and the hash says of which entry the text is.
-spec closed(kept(), Key :: binary(), Hash :: binary()) -> binary().
closed(Kept, Key, Hash) ->
    Iv = crypto:strong_rand_bytes(12),
    {Text, Tag} = crypto:crypto_one_time_aead(aes_256_gcm, Key, Iv, term_to_binary(Kept), Hash, true),
    <<?FORMAT, Iv/binary, Tag/binary, Text/binary>>.

-spec opened(binary(), Key :: binary(), Hash :: binary()) -> {ok, dynamic()} | error.
opened(<<?FORMAT, Iv:12/binary, Tag:16/binary, Text/binary>>, Key, Hash) ->
    case crypto:crypto_one_time_aead(aes_256_gcm, Key, Iv, Text, Hash, Tag, false) of
        %% It was made here: nobody without the token can.
        Bytes when is_binary(Bytes) -> {ok, binary_to_term(Bytes)};
        error -> error
    end;
opened(_, _, _) -> error.

-spec now_ms() -> integer().
now_ms() -> erlang:system_time(millisecond).
