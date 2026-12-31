-module(showcase_15).
-export([main/1]).

-spec main([charlist()]) -> ok.
main(_) ->
    Hosts = kylix_dns:hosts("""
        10.20.0.10  api.lab
        10.20.0.11  git.lab
        """, "lab"),
    {ok, _} = kylix_dns:start_link(#{
        ip => {127, 0, 0, 1},
        port => 5353, find => Hosts, ttl => 60}),
    timer:sleep(infinity).
