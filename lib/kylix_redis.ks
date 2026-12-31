%% A connection with a server that speaks the protocol of Redis (RESP2), for kylix_kv_redis. One process uses it at a time.
%%
%%     {ok, Conn} = kylix_redis:connect("redis://127.0.0.1:6379/0", #{timeout => 5000}),
%%     {ok, ["OK", "1"], Conn1} = kylix_redis:ask(Conn, [["SET", "a", "1"], ["GET", "a"]]).
%%
%% After an {error, _} of ask/2 the connection is closed: an answer that comes late would be taken for the one of the next command.
-module(kylix_redis).
-export([connect/2, ask/2, close/1]).
-export_type([conn/0, reply/0]).

%% socket: of the module
-type conn() :: #{module := gen_tcp | ssl, socket := dynamic(), timeout := pos_integer(), rest := binary()}.
-type options() :: #{timeout := pos_integer(), username => string(), password => string()}.
-type reply() :: binary() | integer() | null | [reply()] | {failed, Code :: binary()}.
-type command() :: [iodata()].

-define(MAX_REPLY, 67108864).

%% The address is redis://host:port/number, or rediss:// with TLS, whose certificate has to be good for the host.
-spec connect(string(), options()) -> {ok, conn()} | {error, Why :: string()}.
connect(Url, #{timeout := Timeout} = Options) ->
    maybe
        {ok, Secure, Host, Port, Database, Given} ?= address(Url),
        {ok, Conn} ?= opened(Secure, Host, Port, Timeout),
        case greeted(Conn, maps:merge(Given, maps:with([username, password], Options)), Database) of
            {ok, Ready} -> {ok, Ready};
            {error, Why} -> close(Conn), {error, Why}
        end
    end.

-spec address(string()) -> {ok, boolean(), Host :: string(), 0..65535, Database :: string(), #{username => string(), password => string()}} | {error, string()}.
address(Url) ->
    case uri_string:parse(Url) of
        #{scheme := Scheme, host := Host} = Parts when Scheme in ["redis", "rediss"], Host =/= "" ->
            Database = case string:trim(Parts.path, both, ~s"/") of "" -> "0"; Path -> Path end,
            Who = case binary:split(maps:get(userinfo, Parts, ""), ":") of
                [""] -> #{};
                ["", Password] -> #{password => uri_string:percent_decode(Password)};
                [User, Password] -> #{username => uri_string:percent_decode(User), password => uri_string:percent_decode(Password)};
                [User] -> #{username => uri_string:percent_decode(User)}
            end,
            {ok, Scheme === "rediss", Host, maps:get(port, Parts, 6379), Database, Who};
        _ -> {error, "url: an address as redis://127.0.0.1:6379/0, or rediss:// with TLS"}
    end.

-spec opened(boolean(), string(), 0..65535, pos_integer()) -> {ok, conn()} | {error, string()}.
opened(Secure, Host, Port, Timeout) ->
    Name = Host.to_charlist(),
    Family = case inet:parse_ipv6strict_address(Name) of {ok, _} -> [inet6]; _ -> [] end,
    Common = [binary, {active, false}, {packet, raw}, {nodelay, true}, {keepalive, true}],
    Module = Secure ? ssl : gen_tcp,
    Connected = case Secure of
        false -> gen_tcp:connect(Name, Port, Common ++ Family, Timeout);
        true ->
            {ok, _} = application:ensure_all_started(ssl),
            try ssl:connect(Name, Port, Common ++ Family ++ [{verify, verify_peer}, {cacerts, public_key:cacerts_get()}, {depth, 5},
                {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}], Timeout)
            catch error:_ -> {error, no_certificates}
            end
    end,
    case Connected of
        {ok, Socket} -> {ok, #{module => Module, socket => Socket, timeout => Timeout, rest => <<>>}};
        {error, Why} -> {error, ~f"{{Host}}:{{Port}} does not answer: {{is_atom(Why) ? Why : tls}}"}
    end.

-spec greeted(conn(), #{username => string(), password => string()}, string()) -> {ok, conn()} | {error, string()}.
greeted(Conn, Who, Database) ->
    Auth = case Who of
        #{username := User, password := Password} when User =/= "" -> [["AUTH", User, Password]];
        #{password := Password} when Password =/= "" -> [["AUTH", Password]];
        _ -> []
    end,
    case ask(Conn, Auth ++ [["SELECT", Database], ["PING"]]) of
        {ok, Replies, Ready} ->
            case [Code || {failed, Code} <- Replies] of
                [] -> {ok, Ready};
                [Code | _] -> {error, ~f"the server refused: {{Code}}"}
            end;
        {error, Why} -> {error, ~f"the server does not answer: {{Why}}"}
    end.

-spec close(conn()) -> ok.
close(#{module := Module, socket := Socket}) ->
    _ = Module:close(Socket),
    ok.

%% The commands go together, and there is one reply for each. unsent: the server got none of them.
-spec ask(conn(), [command()]) -> {ok, [reply()], conn()} | {error, unsent | timeout | closed | protocol}.
ask(#{module := Module, socket := Socket, timeout := Timeout} = Conn, Commands) ->
    case Module:send(Socket, [command(C) || C <- Commands]) of
        ok ->
            Until = erlang:monotonic_time(millisecond) + Timeout,
            try replies(length(Commands), Conn, Until, [])
            catch throw:{redis, Why} -> close(Conn), {error, Why}
            end;
        {error, _} -> close(Conn), {error, unsent}
    end.

-spec command(command()) -> iodata().
command(Parts) -> [$*, integer_to_binary(length(Parts)), "\r\n" | [[$$, integer_to_binary(iolist_size(P)), "\r\n", P, "\r\n"] || P <- Parts]].

-spec replies(non_neg_integer(), conn(), integer(), [reply()]) -> {ok, [reply()], conn()}.
replies(0, Conn, _, Acc) -> {ok, lists:reverse(Acc), Conn};
replies(N, Conn, Until, Acc) ->
    {Reply, Conn1} = reply(Conn, Until),
    replies(N - 1, Conn1, Until, [Reply | Acc]).

-spec reply(conn(), integer()) -> {reply(), conn()}.
reply(Conn, Until) ->
    {<<Kind, Text/binary>>, Conn1} = line(Conn, Until),
    case Kind of
        $+ -> {Text, Conn1};
        %% Only its first word: the rest may have what was sent.
        $- -> {{failed, hd(binary:split(Text, " "))}, Conn1};
        $: -> {number(Text), Conn1};
        $$ ->
            case number(Text) of
                -1 -> {null, Conn1};
                Size when Size >= 0, Size =< ?MAX_REPLY ->
                    #{rest := <<Value:Size/binary, "\r\n", Rest/binary>>} = Conn2 = filled(Conn1, Size + 2, Until),
                    {Value, Conn2#{rest := Rest}};
                _ -> throw({redis, protocol})
            end;
        $* ->
            case number(Text) of
                -1 -> {null, Conn1};
                Count when Count >= 0, Count =< ?MAX_REPLY -> {ok, Items, Conn2} = replies(Count, Conn1, Until, []), {Items, Conn2};
                _ -> throw({redis, protocol})
            end;
        _ -> throw({redis, protocol})
    end.

-spec number(binary()) -> integer().
number(Text) -> try binary_to_integer(Text) catch error:badarg -> throw({redis, protocol}) end.

-spec line(conn(), integer()) -> {binary(), conn()}.
line(#{rest := Rest} = Conn, Until) ->
    case binary:split(Rest, "\r\n") of
        ["", _] -> throw({redis, protocol});
        [Line, More] -> {Line, Conn#{rest := More}};
        [_] when byte_size(Rest) > 65536 -> throw({redis, protocol});
        [_] -> line(filled(Conn, byte_size(Rest) + 1, Until), Until)
    end.

-spec filled(conn(), Size :: non_neg_integer(), integer()) -> conn().
filled(#{rest := Rest} = Conn, Size, _) when byte_size(Rest) >= Size -> Conn;
filled(#{rest := Rest} = Conn, Size, Until) ->
    #{module := Module, socket := Socket} = Conn,
    case Module:recv(Socket, 0, max(0, Until - erlang:monotonic_time(millisecond))) of
        {ok, More} when is_binary(More) -> filled(Conn#{rest := <<Rest/binary, More/binary>>}, Size, Until);
        {error, timeout} -> throw({redis, timeout});
        {error, _} -> throw({redis, closed})
    end.
