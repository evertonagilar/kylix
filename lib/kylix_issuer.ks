%% An authorization server, seen by who trusts it: its metadata (RFC 8414 and OpenID Connect Discovery) and its keys, kept
%% here and brought again when they get old or when a token comes with a key that is not known.
%%
%%     {ok, Issuer} = kylix_issuer:start_link(#{issuer => "https://sso.example.com/realms/loja"}),
%%     {ok, Keys} = kylix_issuer:keys(Issuer, "key-1").
%%
%% Only addresses of the configuration, and the ones that the metadata of that issuer gives, are asked for: nothing that comes
%% in a token. All of them by TLS with the name and the authority verified; plain HTTP only from an issuer of this machine.
%%
%% The requests for the keys run in the process of the issuer, one at a time, however many tokens are waiting. Who only reads
%% does not pass by it.
-module(kylix_issuer).
-behaviour(gen_server).
-export([start_link/1, stop/1, connect/1, keys/2, endpoint/2, says/2, lists/2, post/4, ask/5, program_token/4, forget/2, recall/2, keep/4, check_metadata/2, is_allowed/2]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([issuer/0, options/0, metadata/0, fault/0]).

%% jwks_uri: for a server without discovery. refresh: after how many seconds the keys are asked for again. max_age: after how many
%% they are not used any more, when the server does not answer. wait: milliseconds between two requests, that a token with an
%% invented key cannot shorten. with_keys: false for who only needs the metadata. cacertfile: the authority of the server, in the place of the ones of the system.
-type options() :: #{
    issuer := binary(),
    jwks_uri => binary(),
    with_keys => boolean(),
    cacertfile => binary(),
    timeout => pos_integer(),
    refresh => pos_integer(),
    max_age => pos_integer(),
    wait => non_neg_integer()
}.
-type issuer() :: #{pid := pid(), table := ets:table(), options := options()}.
%% unavailable: it may work later. The others are of the configuration, or of a server that is not what it should be.
-type fault() :: unavailable | issuer_mismatch | invalid_discovery | invalid_endpoint.
%% Of the client of HTTP, for the log.
-type why() :: atom() | tuple() | charlist().
-type metadata() :: #{binary() => kylix_jwt:json()}.
-type state() :: #{table := ets:table(), options := options(), tried := integer(), result := ok | {error, fault()}}.

-define(MAX_BYTES, 262144).
-define(MAX_KEPT, 10000).
-define(DEFAULTS, #{with_keys => true, timeout => 5000, refresh => 300, max_age => 3600, wait => 10000}).

-spec start_link(options()) -> {ok, issuer()} | {error, fault()}.
start_link(#{issuer := Issuer} = Given) ->
    Options = maps:merge(?DEFAULTS, Given),
    case lists:all(U -> is_allowed(U, Issuer), [Issuer | [U || #{jwks_uri := U} <- [Options]]]) of
        true ->
            %% ssl by its name, so that kylix build has it too.
            ok = ssl:start(),
            {ok, _} = application:ensure_all_started(inets),
            {ok, Pid} = gen_server:start_link(?MODULE, Options, []),
            {ok, #{pid => Pid, table => gen_server:call(Pid, table), options => Options}};
        false -> {error, invalid_endpoint}
    end.

-spec stop(issuer()) -> ok.
stop(#{pid := Pid}) -> gen_server:stop(Pid).

%% Asks the server now, to know at the start if the configuration is right.
-spec connect(issuer()) -> ok | {error, fault()}.
connect(Issuer) -> refreshed(Issuer, erlang:monotonic_time(millisecond)).

%% The keys of the server that may have this name. A name that is not known makes them be brought again, once in a while.
-spec keys(issuer(), Kid :: binary() | none) -> {ok, [kylix_jwt:key()]} | {error, fault()}.
keys(#{table := Table, pid := Pid, options := Options} = Issuer, Kid) ->
    Now = erlang:monotonic_time(millisecond),
    case ets:lookup(Table, keys) of
        [{keys, Keys, At}] when Now - At < map_get(max_age, Options) * 1000 ->
            case Kid === none orelse lists:any(K -> K.kid === Kid, Keys) of
                true ->
                    Now - At < Options.refresh * 1000 orelse gen_server:cast(Pid, {refresh, Now}),
                    {ok, Keys};
                false -> brought(Issuer, Now)
            end;
        _ -> brought(Issuer, Now)
    end.

-spec brought(issuer(), integer()) -> {ok, [kylix_jwt:key()]} | {error, fault()}.
brought(#{table := Table} = Issuer, Now) ->
    case refreshed(Issuer, Now) of
        ok -> [{keys, Keys, _}] = ets:lookup(Table, keys), {ok, Keys};
        Error -> Error
    end.

-spec refreshed(issuer(), integer()) -> ok | {error, fault()}.
refreshed(#{pid := Pid, options := Options}, Since) ->
    %% Two requests, of the metadata and of the keys, and the one that may be running.
    try gen_server:call(Pid, {refresh, Since}, 5 * Options.timeout) catch exit:_ -> {error, unavailable} end.

%% The address that the metadata has under a name, as "introspection_endpoint".
-spec endpoint(issuer(), binary()) -> {ok, binary()} | {error, fault() | missing}.
endpoint(#{table := Table} = Issuer, Name) ->
    case ets:lookup(Table, metadata) of
        [{metadata, #{Name := Url}}] when is_binary(Url) -> is_allowed(Url, Issuer.options.issuer) ? {ok, Url} : {error, invalid_endpoint};
        [{metadata, _}] -> {error, missing};
        [] ->
            case refreshed(Issuer, erlang:monotonic_time(millisecond)) of
                ok -> ets:member(Table, metadata) ? endpoint(Issuer, Name) : {error, missing};
                Error -> Error
            end
    end.

%% If the metadata says true to it.
-spec says(issuer(), binary()) -> boolean().
says(#{table := Table}, Name) -> case ets:lookup(Table, metadata) of [{metadata, #{Name := true}}] -> true; _ -> false end.

%% A list of texts of the metadata, as "scopes_supported".
-spec lists(issuer(), binary()) -> {ok, [binary()]} | none.
lists(#{table := Table}, Name) ->
    case ets:lookup(Table, metadata) of
        [{metadata, #{Name := List}}] when is_list(List) -> {ok, [T || T <- List, is_binary(T)]};
        _ -> none
    end.

%% A form to an address of the server, by who called: it does not wait for the others.
-spec post(issuer(), Url :: binary(), Form :: [{binary(), binary()}], Headers :: [{binary(), binary()}]) -> {ok, 100..599, metadata()} | {error, unavailable}.
post(#{options := Options}, Url, Form, Headers) ->
    case request(post, Url, Headers, {"application/x-www-form-urlencoded", iolist_to_binary(uri_string:compose_query(Form))}, Options) of
        {ok, Status, Body} -> try json:decode(Body) of #{} = Map -> {ok, Status, Map}; _ -> {ok, Status, #{}} catch error:_ -> {ok, Status, #{}} end;
        {error, _} -> {error, unavailable}
    end.

%% JSON to an address of the server that is not of OAuth 2.0, as its API of administration, with an access token.
-spec ask(issuer(), get | post | put | patch, Url :: binary(), Token :: binary(), Body :: kylix_jwt:json() | none) -> {ok, 100..599, kylix_jwt:json()} | {error, unavailable | invalid_endpoint}.
ask(#{options := Options}, Method, Url, Token, Body) ->
    Sent = Body === none ? "" : iolist_to_binary(json:encode(Body)),
    maybe
        true ?= is_allowed(Url, Options.issuer) orelse {error, invalid_endpoint},
        {ok, Status, Text} ?= request(Method, Url, [{"authorization", <<"Bearer ", Token/binary>>}], {"application/json", Sent}, Options),
        {ok, Status, try json:decode(Text) catch error:_ -> null end}
    else
        {error, {unavailable, _}} -> {error, unavailable};
        {error, _} = Error -> Error
    end.

%% The answer with the access token of the program itself, by client_credentials, that is kept under this name until a little before
%% it expires. forbidden: the server does not know this credential.
-spec program_token(issuer(), Name :: binary(), {Id :: binary(), Secret :: binary()}, Form :: [{binary(), binary()}]) -> {ok, metadata()} | {error, unavailable | forbidden}.
program_token(Issuer, Name, {Id, Secret}, Form) ->
    case recall(Issuer, Name) of
        {ok, #{"access_token" := _} = Kept} -> {ok, Kept};
        _ ->
            Basic = base64:encode(<<(uri_string:quote(Id))/binary, ":", (uri_string:quote(Secret))/binary>>),
            maybe
                {ok, Url} ?= endpoint(Issuer, "token_endpoint"),
                {ok, 200, #{"access_token" := Token} = Answer} ?= post(Issuer, Url, [{"grant_type", "client_credentials"} | Form], [{"authorization", <<"Basic ", Basic/binary>>}]),
                true ?= is_binary(Token),
                Seconds = case Answer of #{"expires_in" := N} when is_integer(N) -> N; _ -> 0 end,
                ok = keep(Issuer, Name, Answer, erlang:monotonic_time(second) + Seconds - 10),
                {ok, Answer}
            else
                {ok, Status, _} when Status === 400; Status === 401 -> {error, forbidden};
                _ -> {error, unavailable}
            end
    end.

-spec forget(issuer(), Name :: binary()) -> ok.
forget(Issuer, Name) -> keep(Issuer, Name, #{}, 0).

%% What a server answered, by who asked, until a time in the monotonic seconds. It is lost with the process.
-spec keep(issuer(), Name :: binary(), Value :: metadata(), Until :: integer()) -> ok.
keep(#{table := Table}, Name, Value, Until) ->
    ets:info(Table, size) < ?MAX_KEPT orelse begin
        ets:select_delete(Table, [{{{kept, '_'}, '_', '$1'}, [{'=<', '$1', erlang:monotonic_time(second)}], [true]}]),
        ets:info(Table, size) < ?MAX_KEPT orelse ets:match_delete(Table, {{kept, '_'}, '_', '_'})
    end,
    ets:insert(Table, {{kept, Name}, Value, Until}),
    ok.

-spec recall(issuer(), Name :: binary()) -> {ok, metadata()} | none.
recall(#{table := Table}, Name) ->
    case ets:lookup(Table, {kept, Name}) of
        [{_, Value, Until}] -> Until > erlang:monotonic_time(second) ? {ok, Value} : none;
        [] -> none
    end.

%% The metadata must say the very same issuer, as text, or it is of another one.
-spec check_metadata(metadata(), Issuer :: binary()) -> ok | {error, fault()}.
check_metadata(#{"issuer" := Issuer} = Metadata, Issuer) ->
    case Metadata of
        #{"jwks_uri" := Url} when is_binary(Url) -> is_allowed(Url, Issuer) ? ok : {error, invalid_endpoint};
        #{"jwks_uri" := _} -> {error, invalid_discovery};
        _ -> ok
    end;
check_metadata(#{"issuer" := Other}, _) when is_binary(Other) -> {error, issuer_mismatch};
check_metadata(_, _) -> {error, invalid_discovery}.

%% HTTPS, or HTTP of this machine when the issuer is of this machine too.
-spec is_allowed(Url :: binary(), Issuer :: binary()) -> boolean().
is_allowed(Url, Issuer) ->
    case uri_string:parse(Url) of
        #{userinfo := _} -> false;
        #{fragment := _} -> false;
        #{scheme := "https", host := Host} -> Host !== "";
        #{scheme := "http", host := Host} -> is_local(Host) andalso is_local_http(Issuer);
        _ -> false
    end.

-spec is_local_http(binary()) -> boolean().
is_local_http(Url) -> case uri_string:parse(Url) of #{scheme := "http", host := Host} -> is_local(Host); _ -> false end.

-spec is_local(binary()) -> boolean().
is_local(Host) -> Host in ["127.0.0.1", "::1", "[::1]", "localhost"].

%% ------------------------------------------------------------------
%% The process
%% ------------------------------------------------------------------

-spec init(options()) -> {ok, state()}.
init(Options) ->
    Table = ets:new(?MODULE, [public, {read_concurrency, true}]),
    {ok, #{table => Table, options => Options, tried => erlang:monotonic_time(millisecond) - Options.wait - 1, result => {error, unavailable}}}.

-spec handle_call(table | {refresh, integer()}, gen_server:from(), state()) -> {reply, ets:table() | ok | {error, fault()}, state()}.
handle_call(table, _, S) -> {reply, S.table, S};
handle_call({refresh, Since}, _, S) ->
    S1 = refresh(Since, S),
    {reply, S1.result, S1}.

-spec handle_cast({refresh, integer()}, state()) -> {noreply, state()}.
handle_cast({refresh, Since}, S) -> {noreply, refresh(Since, S)}.

%% What is left of a request that took too long.
-spec handle_info(Msg, state()) -> {noreply, state()} when Msg :: why().
handle_info(_, S) -> {noreply, S}.

%% Who asked before the last answer has it already, and between two requests there is a wait.
-spec refresh(integer(), state()) -> state().
refresh(Since, #{table := Table, options := Options, tried := Tried} = S) ->
    case Tried > Since orelse erlang:monotonic_time(millisecond) - Tried < Options.wait of
        true -> S;
        false ->
            Result = brought_all(Table, Options),
            Result === ok orelse logger:warning("kylix_issuer: ~ts: ~0tp", [Options.issuer, Result]),
            S#{tried := erlang:monotonic_time(millisecond), result := case Result of {error, {Fault, _}} -> {error, Fault}; _ -> Result end}
    end.

-spec brought_all(ets:table(), options()) -> ok | {error, fault() | {fault(), why()}}.
brought_all(Table, Options) ->
    maybe
        {ok, Url} ?= jwks_uri(Table, Options),
        ok ?= case Url of
            none -> ets:insert(Table, {keys, [], erlang:monotonic_time(millisecond)}), done;
            _ -> ok
        end,
        {ok, 200, Body} ?= request(get, Url, [], none, Options),
        #{"keys" := List} = Set ?= object(Body),
        true ?= is_list(List),
        ets:insert(Table, {keys, kylix_jwt:keys(Set), erlang:monotonic_time(millisecond)}),
        ok
    else
        done -> ok;
        {ok, Status, _} -> {error, {unavailable, {jwks_status, Status}}};
        {error, _} = Error -> Error;
        _ -> {error, invalid_discovery}
    end.

%% The metadata is asked for each time too: the address of the keys may change. A server of opaque tokens has no keys.
-spec jwks_uri(ets:table(), options()) -> {ok, binary() | none} | {error, fault() | {fault(), why()}}.
jwks_uri(_, #{with_keys := true, jwks_uri := Url}) -> {ok, Url};
jwks_uri(Table, #{issuer := Issuer} = Options) ->
    maybe
        {ok, Metadata} ?= discovered(well_known(Issuer), Options),
        ok ?= check_metadata(Metadata, Issuer),
        ets:insert(Table, {metadata, Metadata}),
        {ok, Options.with_keys ? maps:get("jwks_uri", Metadata, none) : none}
    end.

%% OpenID Connect puts its name after the path of the issuer, and RFC 8414 before it.
-spec well_known(binary()) -> [binary()].
well_known(Issuer) ->
    #{path := Path} = Parsed = uri_string:parse(Issuer),
    Base = string:trim(Path, trailing, ~s"/"),
    [unicode:characters_to_binary(uri_string:recompose(Parsed#{path := P}))
     || P <- [<<Base/binary, "/.well-known/openid-configuration">>, <<"/.well-known/oauth-authorization-server", Base/binary>>]].

-spec discovered([binary()], options()) -> {ok, metadata()} | {error, fault() | {fault(), why()}}.
discovered([], _) -> {error, invalid_discovery};
discovered([Url | More], Options) ->
    case request(get, Url, [], none, Options) of
        {ok, 200, Body} -> case object(Body) of #{} = Metadata -> {ok, Metadata}; error -> {error, invalid_discovery} end;
        {ok, 404, _} -> discovered(More, Options);
        {ok, Status, _} -> {error, {unavailable, {status, Status}}};
        Error -> Error
    end.

-spec object(binary()) -> metadata() | error.
object(Body) -> try json:decode(Body) of #{} = Map -> Map; _ -> error catch error:_ -> error end.

%% ------------------------------------------------------------------
%% HTTP: no redirect, a limit of time for the whole answer and of bytes
%% ------------------------------------------------------------------

-spec request(get | post | put | patch, binary(), [{binary(), binary()}], {Type :: binary(), binary()} | none, options()) -> {ok, 100..599, binary()} | {error, {unavailable, why()}}.
request(Method, Url, Headers, Body, #{timeout := Timeout} = Options) ->
    Hs = [{K.to_charlist(), V.to_charlist()} || {K, V} <- [{"accept", "application/json"} | Headers]],
    Asked = case Body of
        _ when Method === get -> {Url.to_charlist(), Hs};
        {Type, Text} -> {Url.to_charlist(), Hs, Type.to_charlist(), Text}
    end,
    try httpc:request(Method, Asked, [{autoredirect, false}, {timeout, Timeout}, {connect_timeout, Timeout} | tls(Url, Options)], [{sync, false}, {stream, {self, once}}, {body_format, binary}]) of
        {ok, Id} -> answer(Id, erlang:monotonic_time(millisecond) + Timeout);
        {error, Why} -> {error, {unavailable, Why}}
    catch error:{failed_load_cacerts, _} -> {error, {unavailable, no_cacerts}}
    end.

-spec tls(binary(), options()) -> [{ssl, [ssl:tls_client_option()]}].
tls("https:" ++ _, Options) ->
    Ssl = httpc:ssl_verify_host_options(true),
    case Options of
        #{cacertfile := File} -> [{ssl, [{cacertfile, File.to_charlist()} | lists:keydelete(cacerts, 1, Ssl)]}];
        _ -> [{ssl, Ssl}]
    end;
tls(_, _) -> [].

-spec answer(reference(), integer()) -> {ok, 100..599, binary()} | {error, {unavailable, why()}}.
answer(Id, Until) ->
    receive
        {http, {Id, stream_start, _, Pid}} -> body(Id, Pid, Until, []);
        {http, {Id, {{_, Status, _}, _, Body}}} -> {ok, Status, Body};
        {http, {Id, {error, Why}}} -> {error, {unavailable, Why}}
    after max(0, Until - erlang:monotonic_time(millisecond)) -> given_up(Id, timeout)
    end.

-spec body(reference(), pid(), integer(), [binary()]) -> {ok, 200, binary()} | {error, {unavailable, why()}}.
body(Id, Pid, Until, Parts) ->
    ok = httpc:stream_next(Pid),
    receive
        {http, {Id, stream, Part}} -> iolist_size(Parts) + byte_size(Part) > ?MAX_BYTES ? given_up(Id, too_large) : body(Id, Pid, Until, [Parts, Part]);
        {http, {Id, stream_end, _}} -> {ok, 200, iolist_to_binary(Parts)};
        {http, {Id, {error, Why}}} -> {error, {unavailable, Why}}
    after max(0, Until - erlang:monotonic_time(millisecond)) -> given_up(Id, timeout)
    end.

-spec given_up(reference(), timeout | too_large) -> {error, {unavailable, timeout | too_large}}.
given_up(Id, Why) ->
    _ = httpc:cancel_request(Id),
    receive {http, Late} when element(1, Late) === Id -> {error, {unavailable, Why}} after 0 -> {error, {unavailable, Why}} end.
