%% The official conformance of HTTP/2, h2spec, against the server of kylix_flash. It needs Docker, and the image
%% summerwind/h2spec. Not in `make test`.
-module(kylix_h2spec).
-route({"/", [get, post], index}).
-export([run/0, index/1]).

-spec index(request()) -> response().
index(_) -> "hello world".

-spec run() -> no_return().
run() ->
    logger:set_primary_config(level, none),
    ok = kylix_http2_test:certificates(),
    {ok, Port} = kylix_flash:run(?MODULE, #{port => 0, ip => {127, 0, 0, 1}, tls => #{cert => "h2_cert.pem", key => "h2_key.pem"}}),
    %% It ends with 1 when a case fails: what it wrote says which ones.
    Me = self(),
    _ = kylix_stream:each([{program, os:find_executable(~s"docker"), ["run", "--rm", "--network", "host", "summerwind/h2spec:latest", "-h", "127.0.0.1", "-p", integer_to_list(Port), "-t", "-k", "--timeout", "1"]}, lines],
        L -> begin L.contains("×") andalso io:format("~ts~n", [L]), L.contains(" tests, ") andalso (Me ! {last, L}) end),
    Last = receive {last, L} -> L after 0 -> "it did not run" end,
    io:format("h2spec: ~ts~n", [Last]),
    halt(Last.contains(" 0 failed") ? 0 : 1).
