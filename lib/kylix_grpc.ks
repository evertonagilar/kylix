%% gRPC, client and server, over HTTP/2 and with the .proto files of kylix_protobuf.
%%
%%     {ok, S} = kylix_protobuf:load(~"shop.proto"),
%%     {ok, Port} = kylix_grpc:serve([{S, shop}], #{port => 50051})
%%
%% Each method is a function of the module, with its name in lower case: PlaceOrder is place_order/1, or place_order/2 to get
%% the context too. It gets a map and gives a map, or {error, not_found, ~"a text"}. Where the .proto says `stream`, it gets
%% or gives a pipeline of kylix_stream:
%%
%%     place_order(#{id := Id}) -> #{status => ~"ok", id => Id}.
%%     watch(#{id := Id}) -> {stream, [{unfold, fun next_change/1, Id}]}.
%%
%%     {ok, C} = kylix_grpc:connect(~"http://localhost:50051", S),
%%     {ok, #{status := ~"ok"}} = kylix_grpc:call(C, ~"shop.Shop/PlaceOrder", #{id => 7}, #{timeout => 1000})
-module(kylix_grpc).
-depends([
    {ranch, "https://github.com/ninenines/ranch", "2.5.0"},
    {cowlib, "https://github.com/ninenines/cowlib", "2.23.0"},
    {cowboy, "https://github.com/ninenines/cowboy", "2.22.0"}
]).
-export([serve/2, handlers/2, stop/0, stop/1, connect/2, connect/3, close/1, call/3, call/4, open/2, open/3, send/2, finish/1, next/1, messages/1, cancel/1]).
-export([init/2]).
-export_type([client/0, call/0, status/0, context/0, answer/0]).

%% The biggest message that is taken, and how much goes at a time to the reader of a long body
-define(MOST, 4194304).

-type status() :: cancelled | unknown | invalid_argument | deadline_exceeded | not_found | already_exists | permission_denied | resource_exhausted
    | failed_precondition | aborted | out_of_range | unimplemented | internal | unavailable | data_loss | unauthenticated.
-type metadata() :: #{binary() => binary()}.
%% What a method may ask about its call. deadline: of erlang:monotonic_time(millisecond)
-type context() :: #{metadata := metadata(), method := binary(), peer := {inet:ip_address(), inet:port_number()}, deadline := integer() | infinity}.
-type answer() :: map() | {ok, map()} | {ok, map(), metadata()} | {stream, kylix_stream:pipeline()} | {error, status()} | {error, status(), unicode:chardata()}
    | {error, {status(), unicode:chardata()}}.
-type client() :: #{connection := kylix_http2:connection(), schema := kylix_protobuf:schema(), max := pos_integer(), metadata := map()}.
%% One call that goes on. `next/1` gives a new one.
-type call() :: #{stream := kylix_http2:stream(), schema := kylix_protobuf:schema(), in := binary(), out := binary(), max := pos_integer(), deadline := integer() | infinity,
    buffer := binary(), encoding := none | binary(), compress := boolean()}.
-type failure() :: {error, {status(), Text :: binary()}}.

-spec codes() -> [ok | status()].
codes() -> [ok, cancelled, unknown, invalid_argument, deadline_exceeded, not_found, already_exists, permission_denied, resource_exhausted, failed_precondition,
    aborted, out_of_range, unimplemented, internal, unavailable, data_loss, unauthenticated].
-spec code(ok | status()) -> 0..16.
code(Status) -> code(Status, codes(), 0).
-spec code(ok | status(), [ok | status()], non_neg_integer()) -> 0..16.
code(S, [S | _], N) -> N;
code(S, [_ | T], N) -> code(S, T, N + 1);
code(_, [], _) -> 2.
-spec status(integer()) -> ok | status().
status(N) when N in 0..16 -> lists:nth(N + 1, codes());
status(_) -> unknown.

%% ---- The server

%% Options: port (0 is any), ip, tls => #{cert, key}, name (to stop it), max_message (4 MB), compress => true to send with
%% gzip to who takes it, and health => fun/0, that tells whether it can work. The health check of gRPC, that Kubernetes
%% uses, answers by itself.
-type server_name() :: atom() | tuple().
-spec serve([{kylix_protobuf:schema(), module()}], #{port => inet:port_number(), ip => inet:ip_address(), tls => map(), name => server_name(), max_message => pos_integer(),
    compress => boolean(), health => () -> boolean}) -> {ok, inet:port_number()}.
serve(Services, Options) ->
    {ok, _} = application:ensure_all_started([crypto, cowboy]),
    State = state(Services, Options),
    Name = Options?.name ?? ?MODULE,
    Socket = [{port, Options?.port ?? 50051} | [{ip, Ip} || #{ip := Ip} <- [Options]]],
    %% As in kylix_flash: what is small has to come at once, and who reads late waits alone.
    Protocol = #{env => #{dispatch => cowboy_router:compile([{'_', [{'_', ?MODULE, State}]}])}, reset_idle_timeout_on_send => true, stream_window_data_threshold => 0, stream_handlers => [kylix_flow, cowboy_stream_h], connection_window_margin_size => 1048576,
        max_stream_buffer_size => 65536, max_connection_buffer_size => 6553600, max_received_frame_rate => {1000000, 10000}, idle_timeout => infinity},
    {ok, _} = case Options of
        #{tls := #{cert := Cert, key := Key} = Tls} ->
            {ok, _} = application:ensure_all_started(ssl),
            cowboy:start_tls(Name, Socket ++ [{certfile, Cert}, {keyfile, Key} | maps:to_list(maps:without([cert, key], Tls))], Protocol);
        _ -> cowboy:start_clear(Name, Socket, Protocol)
    end,
    {ok, ranch:get_port(Name)}.

%% The same services inside the server of kylix_flash:run/2, in its port, with its option handlers. A call that has to last
%% more than a minute in silence needs cowboy => #{idle_timeout => infinity} there.
-spec handlers([{kylix_protobuf:schema(), module()}], #{max_message => pos_integer(), compress => boolean(), health => () -> boolean}) -> [{iodata(), module(), map()}].
handlers(Services, Options) ->
    #{services := All} = State = state(Services, Options),
    [{<<"/", Name/binary, "/[...]">>, ?MODULE, State} || Name := _ <- All].

-spec state([{kylix_protobuf:schema(), module()}], map()) -> #{services := map(), max := pos_integer(), compress := boolean()}.
state(Services, Options) ->
    Health = Options?.health ?? fun() -> true end,
    Own = #{Name => {S, M, Methods} || {S, M} <- Services, Name := Methods <- kylix_protobuf:services(S)},
    [_ = code:ensure_loaded(M) || {_, M} <- Services],
    {ok, H} = kylix_protobuf:schema(health()),
    Known = maps:keys(Own),
    Check = fun(#{service := Name}) ->
        case Name === "" orelse lists:member(Name, Known) of true -> #{status => Health() ? 'SERVING' : 'NOT_SERVING'}; false -> {error, not_found, "unknown service"} end
    end,
    All = maps:merge(#{N => {H, Check, Ms} || N := Ms <- kylix_protobuf:services(H)}, Own),
    #{services => All, max => Options?.max_message ?? ?MOST, compress => Options?.compress ?? false}.

-spec stop(Name :: server_name()) -> ok | {error, not_found}.
stop(Name ?= ?MODULE) -> cowboy:stop_listener(Name).

-spec health() -> binary().
health() -> """
    syntax = "proto3";
    package grpc.health.v1;
    message HealthCheckRequest { string service = 1; }
    message HealthCheckResponse {
      enum ServingStatus { UNKNOWN = 0; SERVING = 1; NOT_SERVING = 2; SERVICE_UNKNOWN = 3; }
      ServingStatus status = 1;
    }
    service Health { rpc Check(HealthCheckRequest) returns (HealthCheckResponse); }
    """.

%% The handler of Cowboy. A process of its own does the call: this one waits for it until the deadline, and ends it if the
%% client gives up, when Cowboy ends this one.
-spec init(cowboy_req:req(), #{atom() => module() | map() | pos_integer() | tuple()}) -> {ok, cowboy_req:req(), #{atom() => module() | map() | pos_integer() | tuple()}}.
init(#{method := Method, version := Version} = Req, State) ->
    Type = cowboy_req:header("content-type", Req, ""),
    case Type of
        <<"application/grpc", _/binary>> when Method === "POST", Version === 'HTTP/2' -> {ok, serve_call(Req, State), State};
        _ -> {ok, cowboy_req:reply(Version === 'HTTP/2' ? 415 : 505, #{}, "", Req), State}
    end.

-spec serve_call(cowboy_req:req(), #{services := map(), max := pos_integer(), compress := boolean()}) -> cowboy_req:req().
serve_call(Req, State) ->
    process_flag(trap_exit, true),
    Me = self(),
    Deadline = case cowboy_req:header("grpc-timeout", Req) of undefined -> infinity; T -> until(duration(T)) end,
    Pid = spawn_link(fun() -> do_call(Me, Req, State, Deadline) end),
    waits(Pid, Req, Deadline, false).

-spec waits(pid(), cowboy_req:req(), integer() | infinity, boolean()) -> cowboy_req:req().
waits(Pid, Req, Deadline, HasBegun) ->
    receive
        {Pid, begun} -> waits(Pid, Req, Deadline, true);
        {'EXIT', Pid, normal} -> Req;
        {'EXIT', Pid, Why} ->
            {Status, Text} = failure(Why),
            Status === internal andalso logger:error("kylix_grpc: ~ts failed: ~0tp", [maps:get(path, Req), Why]),
            HasBegun1 = begun(Pid, HasBegun),
            ended(Status, Text, Req, HasBegun1), Req;
        {'EXIT', _, Why} -> exit(Pid, kill), exit(Why)
    after left(Deadline) ->
        unlink(Pid),
        Ref = monitor(process, Pid),
        exit(Pid, kill),
        receive {'DOWN', Ref, _, _, _} -> ok end,
        ended(deadline_exceeded, "the deadline passed", Req, begun(Pid, HasBegun)),
        Req
    end.

-spec begun(pid(), boolean()) -> boolean().
begun(Pid, HasBegun) -> receive {Pid, begun} -> true after 0 -> HasBegun end.

%% What the message of a call that failed says to the other side: of a defect, only that there was one.
-spec failure(tuple() | atom()) -> {status(), unicode:chardata()}.
failure({?MODULE, Status, Text}) -> {Status, Text};
failure({Why, [_ | _]}) -> failure(Why);
failure({badmatch, {error, {Status, Text}}}) when is_atom(Status) -> Status in codes() ? {Status, Text} : {internal, "internal error"};
failure(_) -> {internal, "internal error"}.

-spec fails(status(), unicode:chardata()) -> no_return().
fails(Status, Text) -> exit({?MODULE, Status, Text}).

-spec ended(ok | status(), unicode:chardata(), cowboy_req:req(), boolean()) -> ok | cowboy_req:req().
ended(Status, Text, Req, HasBegun) ->
    Trailers = #{"grpc-status" => integer_to_binary(code(Status)), "grpc-message" => quoted(Text)},
    case HasBegun of
        true -> cowboy_req:stream_trailers(Trailers, Req#{has_sent_resp => headers});
        %% With no body, the headers are the last ones too.
        false -> _ = cowboy_req:reply(200, Trailers#{"content-type" => "application/grpc"}, Req), ok
    end.

-spec do_call(pid(), cowboy_req:req(), #{services := map(), max := pos_integer(), compress := boolean()}, integer() | infinity) -> ok | cowboy_req:req().
do_call(Parent, #{path := Path} = Req, #{services := Services, max := Max, compress := Compress}, Deadline) ->
    {S, Where, #{function := F, in := In, out := Out, client_stream := Many, server_stream := Gives}} = case binary:split(Path, "/", [global]) of
        [_, Service, Name] ->
            case Services of
                #{Service := {S0, W, #{Name := M}}} -> {S0, W, M};
                _ -> fails(unimplemented, ["no method ", Path])
            end;
        _ -> fails(unimplemented, ["no method ", Path])
    end,
    Reader = {fun(R) -> body(R) end, Req, "", cowboy_req:header("grpc-encoding", Req), Max},
    Pipe = [{unfold, fun(R) -> case message(R) of {ok, B, R1} -> {decoded(S, In, B), R1}; done -> done end end, Reader}],
    Argument = case Many of
        true -> Pipe;
        false -> only(message(Reader), S, In)
    end,
    Context = #{metadata => metadata(cowboy_req:headers(Req)), method => Path, peer => cowboy_req:peer(Req), deadline => Deadline},
    Result = case is_function(Where) of
        true -> Where(Argument);
        false ->
            case {erlang:function_exported(Where, F, 2), erlang:function_exported(Where, F, 1)} of
                {true, _} -> Where:F(Argument, Context);
                {_, true} -> Where:F(Argument);
                _ -> fails(unimplemented, ["no method ", Path])
            end
    end,
    IsZipped = Compress andalso binary:match(cowboy_req:header("grpc-accept-encoding", Req, ""), "gzip") !== nomatch,
    Begin = fun(More) ->
        Parent ! {self(), begun},
        cowboy_req:stream_reply(200, maps:merge(#{K => coded(K, V) || K := V <- More}, #{"content-type" => "application/grpc", "grpc-encoding" => IsZipped ? "gzip" : "identity",
            "grpc-accept-encoding" => "gzip,identity"}), Req)
    end,
    Put = fun(Map, R) -> cowboy_req:stream_body(framed(kylix_protobuf:encode(S, Out, Map), IsZipped), nofin, R), R end,
    case Result of
        {stream, Items} when Gives ->
            %% Few: each one may have megabytes, and the client may be slow.
            case kylix_stream:fold(Items, fun(Map, R) -> Put(Map, R === none ? Begin(#{}) : R) end, none, #{ahead => 8}) of
                {ok, R} -> ended(ok, "", R === none ? Req : R, R !== none);
                {error, Why} -> exit(Why)
            end;
        {error, {Status, Text}} -> fails(Status, Text);
        {error, Status} when is_atom(Status) -> fails(Status, "");
        {error, Status, Text} -> fails(Status, Text);
        {ok, Map, More} when not Gives -> ended(ok, "", Put(Map, Begin(More)), true);
        {ok, Map} when not Gives -> ended(ok, "", Put(Map, Begin(#{})), true);
        Map when is_map(Map), not Gives -> ended(ok, "", Put(Map, Begin(#{})), true)
    end.

-spec only({ok, binary(), tuple()} | done, kylix_protobuf:schema(), binary()) -> map().
only({ok, Bytes, Reader}, S, Type) -> case message(Reader) of done -> decoded(S, Type, Bytes); _ -> fails(internal, "more than one message") end;
only(done, _, _) -> fails(internal, "no message").

-spec body(cowboy_req:req()) -> done | {binary(), cowboy_req:req()}.
body(Req) ->
    case cowboy_req:read_body(Req, #{length => 1, period => 5000}) of
        {ok, "", _} -> done;
        {ok, Data, R} -> {Data, R};
        {more, Data, R} -> {Data, R}
    end.

%% ---- Messages in a body: a byte that tells whether it is compressed, 4 of its size, and the bytes

%% From {Read, State, Buffer, Encoding, Max}. Read(State) gives {Data, State} or done.
-spec message({fun(), cowboy_req:req() | kylix_http2:stream(), binary(), none | undefined | binary(), pos_integer()}) -> done | {ok, binary(), tuple()}.
message({Read, State, Buffer, Encoding, Max}) ->
    case Buffer of
        <<_, N:32, _/binary>> when N > Max -> fails(resource_exhausted, io_lib:format("a message of ~w bytes, and the most is ~w", [N, Max]));
        <<Zipped, N:32, Data:N/binary, Rest/binary>> -> {ok, plain(Zipped, Encoding, Data, Max), {Read, State, Rest, Encoding, Max}};
        _ ->
            case Read(State) of
                {Data, More} -> message({Read, More, <<Buffer/binary, Data/binary>>, Encoding, Max});
                done when Buffer === "" -> done;
                done -> fails(internal, "the body ended in the middle of a message")
            end
    end.

-spec plain(0..255, none | undefined | binary(), binary(), pos_integer()) -> binary().
plain(0, _, Data, _) -> Data;
plain(1, "gzip", Data, Max) ->
    Z = zlib:open(),
    try
        ok = zlib:inflateInit(Z, 31),
        inflated(Z, zlib:safeInflate(Z, Data), [], 0, Max)
    catch error:_ -> fails(internal, "bad gzip")
    after zlib:close(Z)
    end;
plain(_, _, _, _) -> fails(unimplemented, "only gzip and identity").

%% A few bytes may become very many: it stops at the most.
-spec inflated(zlib:zstream(), {continue | finished, iodata()}, iodata(), non_neg_integer(), pos_integer()) -> binary().
inflated(Z, Step, Done, Size, Max) ->
    {Tag, Data} = Step,
    Size1 = Size + iolist_size(Data),
    if
        Size1 > Max -> fails(resource_exhausted, "a message that is too big");
        Tag === finished -> iolist_to_binary([Done, Data]);
        true -> inflated(Z, zlib:safeInflate(Z, []), [Done, Data], Size1, Max)
    end.

-spec framed(binary(), boolean()) -> iodata().
framed(Data, IsZipped) when IsZipped, byte_size(Data) > 200 -> Z = zlib:gzip(Data), [<<1, (byte_size(Z)):32>>, Z];
framed(Data, _) -> [<<0, (byte_size(Data)):32>>, Data].

-spec decoded(kylix_protobuf:schema(), binary(), binary()) -> map().
decoded(S, Type, Bytes) ->
    case kylix_protobuf:decode(S, Type, Bytes) of
        {ok, Map} -> Map;
        {error, Why} -> fails(internal, io_lib:format("not a ~ts: ~0tp", [Type, Why]))
    end.

%% ---- The client

%% Options: the ones of kylix_http2:connect/2, max_message, and metadata for all the calls.
-spec connect(unicode:chardata(), kylix_protobuf:schema(), map()) -> {ok, client()} | {error, atom() | tuple()}.
connect(Url, Schema, Options ?= #{}) ->
    case kylix_http2:connect(Url, maps:without([max_message, metadata], Options)) of
        {ok, C} -> {ok, #{connection => C, schema => Schema, max => Options?.max_message ?? ?MOST, metadata => Options?.metadata ?? #{}}};
        Error -> Error
    end.

-spec close(client()) -> ok.
close(#{connection := C}) -> kylix_http2:close(C).

%% One message goes and one comes. Options: timeout, that the server knows of too, metadata, and compress => true.
-spec call(client(), binary(), map(), #{timeout => timeout(), metadata => map(), compress => boolean()}) -> {ok, map()} | failure().
call(Client, Method, Map, Options ?= #{}) ->
    case open(Client, Method, Options) of
        {ok, Call} ->
            %% The server may refuse it before it has all: what it says is what counts.
            _ = send(Call, Map) === ok andalso finish(Call),
            Answer = case next(Call) of
                {ok, M, Call1} -> case next(Call1) of done -> {ok, M}; {ok, _, _} -> {error, {internal, "more than one message"}}; Error -> Error end;
                done -> {error, {internal, "no message"}};
                Error -> Error
            end,
            cancel(Call),
            Answer;
        Error -> Error
    end.

%% A call where one of the sides, or both, have many messages.
-spec open(client(), binary(), #{timeout => timeout(), metadata => map(), compress => boolean()}) -> {ok, call()} | failure().
open(#{connection := C, schema := S, max := Max, metadata := Fixed}, Method, Options ?= #{}) ->
    [Service, Name] = binary:split(Method, "/"),
    #{in := In, out := Out} = case kylix_protobuf:method(S, Service, Name) of {ok, M} -> M; none -> error({no_method, Method}) end,
    Deadline = until(Options?.timeout ?? infinity),
    Compress = Options?.compress ?? false,
    Headers = [{"content-type", "application/grpc"}, {"te", "trailers"}, {"grpc-accept-encoding", "gzip,identity"}]
        ++ [{"grpc-encoding", "gzip"} || Compress]
        ++ [{"grpc-timeout", timeout_text(left(Deadline))} || Deadline !== infinity]
        ++ [{K, coded(K, V)} || K := V <- maps:merge(Fixed, Options?.metadata ?? #{})],
    case kylix_http2:open(C, "POST", ["/", Method], Headers) of
        {ok, Stream} -> {ok, #{stream => Stream, schema => S, in => In, out => Out, max => Max, deadline => Deadline, buffer => "", encoding => none, compress => Compress}};
        {error, Why} -> lost(Why)
    end.

%% It returns when there is room for more. An error here only says that the server does not want more: next/1 tells why.
-spec send(call(), map()) -> ok | failure().
send(#{stream := Stream, schema := S, in := In, compress := Compress}, Map) ->
    case kylix_http2:send(Stream, framed(kylix_protobuf:encode(S, In, Map), Compress)) of ok -> ok; {error, Why} -> lost(Why) end.

%% There is nothing more to send. The answers still come.
-spec finish(call()) -> ok | failure().
finish(#{stream := Stream}) -> case kylix_http2:finish(Stream) of ok -> ok; {error, Why} -> lost(Why) end.

%% The next message of the server.
-spec next(call()) -> {ok, map(), call()} | done | failure().
next(#{stream := Stream, encoding := none, deadline := Deadline} = Call) ->
    case kylix_http2:answer(Stream, left(Deadline)) of
        {ok, 200, #{"grpc-status" := _} = Hs} -> result(Hs);
        {ok, 200, Hs} -> next(Call#{encoding := Hs?."grpc-encoding" ?? "identity"});
        {ok, Status, _} -> cancel(Call), {error, {case Status of 400 -> internal; 401 -> unauthenticated; 403 -> permission_denied; 404 -> unimplemented;
            _ when Status in [429, 502, 503, 504] -> unavailable; _ -> unknown end, iolist_to_binary(["HTTP status ", integer_to_binary(Status)])}};
        {error, Why} -> late(Why, Call)
    end;
next(#{stream := Stream, schema := S, out := Out, max := Max, buffer := Buffer, encoding := Encoding, deadline := Deadline} = Call) ->
    Read = fun(_) -> case kylix_http2:next(Stream, left(Deadline)) of {ok, D} -> {D, more}; done -> done; {error, Why} -> throw({?MODULE, Why}) end end,
    try message({Read, more, Buffer, Encoding, Max}) of
        {ok, Bytes, {_, _, Rest, _, _}} -> {ok, decoded(S, Out, Bytes), Call#{buffer := Rest}};
        done -> result(kylix_http2:trailers(Stream))
    catch
        throw:{?MODULE, Why} -> late(Why, Call);
        exit:{?MODULE, Status, Text} -> cancel(Call), {error, {Status, unicode:characters_to_binary(Text)}}
    end.

%% The messages of the server, as the source of a kylix_stream. If the call fails, so does the stream, with {Status, Text}.
-spec messages(call()) -> kylix_stream:pipeline().
messages(Call) -> [{unfold, fun(C) -> case next(C) of {ok, M, C1} -> {M, C1}; done -> done; {error, Why} -> exit(Why) end end, Call}].

%% Nobody wants the rest: the server stops too.
-spec cancel(call()) -> ok.
cancel(#{stream := Stream}) -> kylix_http2:cancel(Stream).

-spec result(map()) -> done | failure().
result(#{"grpc-status" := "0"}) -> done;
result(#{"grpc-status" := N} = Hs) -> {error, {try status(binary_to_integer(N)) catch error:_ -> unknown end, plain_text(Hs?."grpc-message" ?? "")}};
result(_) -> {error, {unknown, "the server gave no status"}}.

-spec late(timeout | atom() | tuple(), call()) -> failure().
late(timeout, Call) -> cancel(Call), {error, {deadline_exceeded, "the deadline passed"}};
late(Why, _) -> lost(Why).
-spec lost(atom() | tuple()) -> failure().
lost(Why) -> {error, {unavailable, unicode:characters_to_binary(io_lib:format("~0tp", [Why]))}}.

%% ---- Headers

%% What is of the application, with the bytes of the names that end in -bin
-spec metadata(metadata()) -> metadata().
metadata(Headers) -> #{K => (is_binary_name(K) ? unbase(V) : V) || K := V <- Headers, not own(K)}.
-spec own(binary()) -> boolean().
own(<<"grpc-", _/binary>>) -> true;
own(K) -> K in ["content-type", "te"].
-spec is_binary_name(binary()) -> boolean().
is_binary_name(K) -> byte_size(K) > 4 andalso binary:part(K, byte_size(K), -4) === "-bin".
-spec coded(iodata(), iodata()) -> binary().
coded(K, V) -> is_binary_name(iolist_to_binary(K)) ? base64:encode(V, #{padding => false}) : iolist_to_binary(V).
-spec unbase(binary()) -> binary().
unbase(V) -> try base64:decode(V, #{padding => false}) catch error:_ -> try base64:decode(V) catch error:_ -> V end end.

-spec quoted(unicode:chardata()) -> binary().
quoted(Text) -> binary { from C in (unicode:characters_to_binary(Text)).bytes() select C >= 32 andalso C =< 126 andalso C !== $% ? <<C>> : <<$%, (binary:encode_hex(<<C>>))/binary>> }.
-spec plain_text(binary()) -> binary().
plain_text(<<$%, H:2/binary, T/binary>>) -> try <<(binary:decode_hex(H))/binary, (plain_text(T))/binary>> catch error:_ -> <<$%, H/binary, (plain_text(T))/binary>> end;
plain_text(<<C, T/binary>>) -> <<C, (plain_text(T))/binary>>;
plain_text(<<>>) -> <<>>.

-spec until(timeout()) -> integer() | infinity.
until(infinity) -> infinity;
until(Ms) -> erlang:monotonic_time(millisecond) + Ms.
-spec left(integer() | infinity) -> non_neg_integer() | infinity.
left(infinity) -> infinity;
left(Deadline) -> max(0, Deadline - erlang:monotonic_time(millisecond)).

%% At most 8 digits and a unit
-spec timeout_text(non_neg_integer()) -> binary().
timeout_text(Ms) when Ms < 100000000 -> <<(integer_to_binary(Ms))/binary, "m">>;
timeout_text(Ms) -> <<(integer_to_binary(min(Ms div 1000, 99999999)))/binary, "S">>.
-spec duration(binary()) -> non_neg_integer() | infinity.
duration(T) ->
    try
        {Digits, Unit} = split_binary(T, byte_size(T) - 1),
        N = binary_to_integer(Digits),
        case Unit of "H" -> N * 3600000; "M" -> N * 60000; "S" -> N * 1000; "m" -> N; "u" -> N div 1000; "n" -> N div 1000000 end
    catch error:_ -> infinity
    end.
