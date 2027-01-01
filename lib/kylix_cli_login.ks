%% The login of a person in a program of the terminal (kaptain#37), as RFC 8252 says: the page of the server of identity opens in the
%% browser, and the code comes back to a port of this machine that is open only for it. The client is public: it has no secret, and
%% PKCE is what proves who asks. The password never passes here.
%%
%%     {ok, Login} = kylix_cli_login:login(#{issuer => Issuer, client_id => "loja-cli"}, fun(Url) -> io:put_chars([Url, "\n"]) end),
%%     ok = kylix_cli_login:save(File, Login),
%%     {ok, #{token := Token}} = kylix_cli_login:token(File).
%%
%% The file has the tokens, in the folder of who ran the program, and only that user of the machine may read it. It is not in the
%% keyring of the system: who is that user, or root, has it.
-module(kylix_cli_login).
-export([login/2, save/2, read/1, token/1, logout/1]).
-export_type([login/0, options/0]).

-include_lib("kernel/include/file.hrl").

%% wait: the seconds that the person has to come in
-type options() :: #{issuer := binary(), client_id := binary(), scope => binary(), cacertfile => binary(), wait => pos_integer()}.
%% more: what the program wants to keep with it
-type login() :: #{options := options(), tokens => kylix_oidc:tokens(), more => #{binary() => kylix_jwt:json()}}.
-type fault() :: unavailable | invalid_server | denied | refused | late.

-define(ALGORITHMS, ["RS256", "ES256", "PS256"]).
-define(SCOPE, "openid profile").
%% A token with fewer seconds than this is renewed.
-define(MARGIN, 30).
-define(LOCK_TIME, 60).

%% Open gets the address of the page: to show it, and to start a browser.
-spec login(options(), fun((Url :: binary()) -> ok)) -> {ok, login()} | {error, fault()}.
login(Options, Open) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {ip, {127, 0, 0, 1}}, {active, false}, {packet, http_bin}, {packet_size, 16384}]),
    {ok, Port} = inet:port(Listen),
    try
        with_client(Options, ~f"http://127.0.0.1:{{Port}}/auth/callback", Client ->
            maybe
                {ok, Url, Sealed} ?= kylix_oidc:login_url(Client, "/"),
                #{"state" := State} = query(Url),
                ok = Open(Url),
                came_back(Listen, State, erlang:monotonic_time(millisecond) + maps:get(wait, Options, 300) * 1000, Query -> kylix_oidc:callback(Client, Query, Sealed))
            end)
    of
        {ok, Tokens} -> {ok, #{options => maps:remove(wait, Options), tokens => dated(Tokens)}};
        {error, Why} -> {error, Why}
    after gen_tcp:close(Listen) end.

%% The process of the issuer lives only for this.
-spec with_client(options(), binary(), fun((kylix_oidc:client()) -> T)) -> T | {error, unavailable | invalid_server}.
with_client(#{issuer := Name} = Options, Redirect, F) ->
    maybe
        {ok, Issuer} ?= kylix_issuer:start_link(maps:with([issuer, cacertfile], Options)),
        try
            maybe
                ok ?= kylix_issuer:connect(Issuer),
                {ok, Client} ?= kylix_oidc:started(Issuer, #{issuer => Name, client_id => Options.client_id, redirect_uri => Redirect, scope => maps:get(scope, Options, ?SCOPE), clock_skew => 60}, ?ALGORITHMS),
                F(Client)
            else
                {error, unavailable} -> {error, unavailable};
                {error, _} -> {error, invalid_server}
            end
        after kylix_issuer:stop(Issuer) end
    else
        {error, _} -> {error, invalid_server}
    end.

%% --- The way back ---

%% A browser opens connections that it may not use, so that none of them waits for another.
-spec came_back(gen_tcp:socket(), binary(), integer(), fun((#{binary() => binary()}) -> {ok, kylix_oidc:tokens(), binary()} | {error, atom()})) -> {ok, kylix_oidc:tokens()} | {error, fault()}.
came_back(Listen, State, Until, Callback) ->
    receive
        {came_back, From, Query} ->
            {Answer, Text} = case Callback(Query) of
                {ok, Tokens, _} -> {{ok, Tokens}, "You are signed in. Close this page and go back to the terminal."};
                {error, denied} -> {{error, denied}, "The sign in was not completed. Go back to the terminal."};
                {error, unavailable} -> {{error, unavailable}, "The server of identity did not answer. Go back to the terminal and try again."};
                {error, _} -> {{error, refused}, "The sign in was refused. Go back to the terminal."}
            end,
            Ref = monitor(process, From),
            From ! {page, Text},
            receive {'DOWN', Ref, _, _, _} -> Answer after 5000 -> Answer end
    after 0 ->
        case erlang:monotonic_time(millisecond) < Until of
            false -> {error, late};
            true ->
                Me = self(),
                case gen_tcp:accept(Listen, 200) of
                    {ok, Socket} ->
                        Pid = spawn(fun() -> receive go -> served(Socket, State, Me) end end),
                        ok = gen_tcp:controlling_process(Socket, Pid),
                        Pid ! go;
                    {error, _} -> ok
                end,
                came_back(Listen, State, Until, Callback)
        end
    end.

%% Only the page that has the state of this login is the way back: another program of this machine, or a page, does not end it.
-spec served(gen_tcp:socket(), binary(), pid()) -> ok.
served(Socket, State, Main) ->
    case gen_tcp:recv(Socket, 0, 30000) of
        {ok, {http_request, 'GET', {abs_path, <<"/auth/callback?", _/binary>> = Path}, _}} ->
            ok = headers(Socket),
            case query(Path) of
                #{"state" := State} = Query ->
                    Main ! {came_back, self(), Query},
                    receive {page, Text} -> answered(Socket, "200 OK", Text) after 60000 -> ok end;
                _ -> answered(Socket, "400 Bad Request", "This is not of the sign in that is waiting.")
            end;
        {ok, _} -> answered(Socket, "404 Not Found", "");
        {error, _} -> ok
    end,
    gen_tcp:close(Socket).

-spec headers(gen_tcp:socket()) -> ok.
headers(Socket) -> case gen_tcp:recv(Socket, 0, 5000) of {ok, {http_header, _, _, _, _}} -> headers(Socket); _ -> ok end.

-spec answered(gen_tcp:socket(), binary(), binary()) -> ok.
answered(Socket, Status, Text) ->
    _ = gen_tcp:send(Socket, ["HTTP/1.1 ", Status, "\r\ncontent-type: text/plain; charset=utf-8\r\ncontent-length: ", integer_to_binary(byte_size(Text)),
        "\r\ncache-control: no-store\r\nreferrer-policy: no-referrer\r\nx-content-type-options: nosniff\r\nconnection: close\r\n\r\n", Text]),
    ok.

-spec query(binary()) -> #{binary() => binary()}.
query(Url) ->
    [_, Query] = binary:split(Url, "?"),
    case uri_string:dissect_query(Query) of
        Pairs when is_list(Pairs) -> #{K => V || {K, V} <- Pairs, is_binary(V)};
        _ -> #{}
    end.

%% --- The file ---

%% Never, not even for an instant, with the rights that other users may have.
-spec save(File :: binary(), login()) -> ok | {error, file:posix()}.
save(File, #{options := Options} = Login) ->
    Texts = fun(Map) -> #{atom_to_binary(K) => V || K := V <- Map} end,
    Json = json:encode(#{"options" => Texts(Options), "tokens" => Texts(maps:get(tokens, Login, #{})), "more" => maps:get(more, Login, #{})}),
    Dir = filename:dirname(File),
    Part = <<File/binary, ".", (os_pid())/binary, ".part">>,
    maybe
        ok ?= filelib:ensure_path(Dir),
        ok ?= file:change_mode(Dir, 8#700),
        ok ?= file:write_file(Part, ""),
        ok ?= file:change_mode(Part, 8#600),
        ok ?= file:write_file(Part, Json),
        file:rename(Part, File)
    end.

-spec os_pid() -> binary().
os_pid() -> list_to_binary(os:getpid()).

-spec read(File :: binary()) -> {ok, login()} | {error, not_found | unsafe_file | invalid_file}.
read(File) ->
    maybe
        {ok, #file_info{mode = Mode}} ?= file:read_file_info(File),
        true ?= Mode band 8#077 === 0 orelse {error, unsafe_file},
        {ok, Text} ?= file:read_file(File),
        #{"options" := #{"issuer" := Issuer, "client_id" := Id} = O, "tokens" := T, "more" := More} ?= try json:decode(Text) catch error:_ -> none end,
        true ?= is_binary(Issuer) andalso is_binary(Id) andalso is_map(T) andalso is_map(More),
        Options = texts([{scope, "scope"}, {cacertfile, "cacertfile"}], O),
        Login = #{options => Options#{issuer => Issuer, client_id => Id}, more => More},
        {ok, case T of #{"access" := _} -> Login#{tokens => tokens(T)}; _ -> Login end}
    else
        {error, enoent} -> {error, not_found};
        {error, unsafe_file} -> {error, unsafe_file};
        _ -> {error, invalid_file}
    end.

-spec tokens(#{binary() => kylix_jwt:json()}) -> kylix_oidc:tokens().
tokens(#{"access" := Access} = T) when is_binary(Access) ->
    Texts = texts([{id, "id"}, {refresh, "refresh"}, {sub, "sub"}], T),
    Until = case T of #{"until" := U} when is_integer(U) -> U; _ -> 0 end,
    Texts#{access => Access, until => Until}.

-spec texts([{atom(), binary()}], #{binary() => kylix_jwt:json()}) -> #{atom() => binary()}.
texts(Names, From) -> #{K => map_get(N, From) || {K, N} <- Names, is_map_key(N, From), is_binary(map_get(N, From))}.

%% What the server did not say is in the token, when it can be read. If not, it is asked for again soon.
-spec dated(kylix_oidc:tokens()) -> kylix_oidc:tokens().
dated(#{until := _} = Tokens) -> Tokens;
dated(#{access := Access} = Tokens) ->
    case kylix_jwt:decode(Access) of
        {ok, #{claims := #{"exp" := Until}}} when is_integer(Until) -> Tokens#{until => Until};
        _ -> Tokens#{until => erlang:system_time(second) + 60}
    end.

%% --- The token of now ---

%% A short one is renewed. Many programs may ask at the same time, as kubectl does, and a refresh token is used only once: one of them
%% asks the server, and the others wait for the file.
-spec token(File :: binary()) -> {ok, #{token := binary(), until := integer()}} | {error, not_found | unsafe_file | invalid_file | ended | unavailable | invalid_server | busy}.
token(File) ->
    case read(File) of
        {ok, #{tokens := Tokens}} -> is_good(Tokens, ?MARGIN) ? good(Tokens) : locked(File, fun() -> renewed(File) end);
        {ok, _} -> {error, ended};
        {error, Why} -> {error, Why}
    end.

-spec is_good(kylix_oidc:tokens(), integer()) -> boolean().
is_good(Tokens, Margin) -> maps:get(until, Tokens, 0) > erlang:system_time(second) + Margin.
-spec good(kylix_oidc:tokens()) -> {ok, #{token := binary(), until := integer()}}.
good(#{access := Access} = Tokens) -> {ok, #{token => Access, until => maps:get(until, Tokens, 0)}}.

-spec renewed(binary()) -> {ok, #{token := binary(), until := integer()}} | {error, atom()}.
renewed(File) ->
    case read(File) of
        {ok, #{tokens := Tokens, options := Options} = Login} ->
            case is_good(Tokens, ?MARGIN) ? {ok, Tokens} : with_client(Options, "http://127.0.0.1/auth/callback", Client -> kylix_oidc:refreshed(Client, Tokens)) of
                {ok, Tokens} -> good(Tokens);
                {ok, Brought} ->
                    New = dated(Brought),
                    case save(File, Login#{tokens := New}) of ok -> good(New); {error, _} -> {error, invalid_file} end;
                %% What does not serve any more does not stay.
                {error, ended} -> _ = save(File, maps:remove(tokens, Login)), {error, ended};
                %% The one that there is may still have some seconds.
                {error, Why} -> is_good(Tokens, 0) ? good(Tokens) : {error, Why}
            end;
        {ok, _} -> {error, ended};
        {error, Why} -> {error, Why}
    end.

%% Here, and in the server if it has where (RFC 7009). until: a token that somebody copied before is good until then, for who does not
%% ask the server about it.
-spec logout(File :: binary()) -> {ok, Until :: integer()} | {error, not_found | unsafe_file | invalid_file | ended | busy}.
logout(File) ->
    locked(File, fun() ->
        case read(File) of
            {ok, #{tokens := Tokens, options := Options} = Login} ->
                case save(File, maps:remove(tokens, Login)) of
                    ok ->
                        _ = with_client(Options, "http://127.0.0.1/auth/callback", Client -> kylix_oidc:revoked(Client, Tokens)),
                        {ok, maps:get(until, Tokens, 0)};
                    {error, _} -> {error, invalid_file}
                end;
            {ok, _} -> {error, ended};
            {error, Why} -> {error, Why}
        end
    end).

-spec locked(binary(), fun(() -> T)) -> T | {error, busy | invalid_file}.
locked(File, F) ->
    Lock = <<File/binary, ".lock">>,
    case taken(Lock, 400) of
        ok -> try F() after file:delete(Lock) end;
        Error -> Error
    end.

-spec taken(binary(), non_neg_integer()) -> ok | {error, busy | invalid_file}.
taken(_, 0) -> {error, busy};
taken(Lock, Left) ->
    case file:open(Lock, [write, exclusive, raw]) of
        {ok, Device} -> file:close(Device);
        {error, eexist} ->
            %% Of a program that was killed in the middle
            case file:read_file_info(Lock, [{time, posix}]) of
                {ok, #file_info{mtime = At}} when is_integer(At) -> erlang:system_time(second) - At > ?LOCK_TIME andalso file:delete(Lock);
                _ -> ok
            end,
            timer:sleep(100),
            taken(Lock, Left - 1);
        {error, _} -> {error, invalid_file}
    end.
