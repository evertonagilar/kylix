-module(showcase_07).
-export([main/1]).

-type port_number :: integer where Value in 1..65535.
-type server_config :: #{
    host := string { setter(_, V) -> V.trim() },
    port := port_number,
    tls := boolean,
    timeout := pos_integer,
    endpoint :: string { getter(Self) -> ~f"{{Self.host}}:{{Self.port}}" }
}.

-spec main([charlist()]) -> ok.
main(_) ->
    Base = #{port => 8080, timeout => 5000},
    Env = #{host => "  api.lab  ", token => "demo"},
    Tls = #{tls => true},

    Config = #{Base, Tls, Env[host], port => 443} as server_config(),
    Public = #{Env[~token]},
    "api.lab" = Config.host,
    443 = Config.port,

    %% A new immutable configuration; setter normalizes the new value.
    Next = Config#{host := "  api-v2.lab  "},
    "api-v2.lab" = Next.host,
    "api.lab:443" = Config.endpoint,
    "api-v2.lab:443" = Next.endpoint,
    io:format("~ts -> ~ts~npublic: ~p~n", [Config.endpoint, Next.endpoint, Public]).
