%% Os nós de um cluster.
-module(estado_nos).
-export([run/0, ready_addresses/0]).

-enum node_status { ready, not_ready, unknown }.
-type node_info :: #{
    name := string,
    address := string,
    status := node_status
}.

-kv(nodes, string, node_info).

-spec ready_addresses() -> [string()].
ready_addresses() ->
    [from N in nodes
     where N.status === ready
     order by N.address
     select N.address].

-spec run() -> ok.
run() ->
    ok = kylix_kv:put(nodes, "n1", #{name => "n1", address => "10.0.0.1", status => ready}),
    ok = kylix_kv:put(nodes, "n2", #{name => "n2", address => "10.0.0.2", status => not_ready}),
    ok = kylix_kv:put(nodes, "n3", #{name => "n3", address => "10.0.0.3", status => ready}),
    io:put_chars(["nós prontos: ", lists:join(", ", ready_addresses()), "\n"]).
