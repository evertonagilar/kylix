%% O estado de agentes, de nós e as preferências, em stores de chave e valor com tipos (docs/KV.md).
-module(estado).
-export([main/1]).

-type app_config :: #{kv := kylix_kv:config()}.
-configfile(config, app_config).

-spec main([charlist()]) -> ok.
main(_) ->
    ok = estado_agentes:run(),
    ok = estado_nos:run(),
    {ok, Vezes} = estado_preferencias:started(),
    io:put_chars(~f"tema {{estado_preferencias:theme()}}, partida número {{Vezes}}\n").
