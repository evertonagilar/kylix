-module(spec_context).
-export([run/0, main/1]).
-type app_config :: #{server := #{host := string, port := pos_integer}}.
-configfile(config, app_config, "application.yaml").
-spec 'config.loaded'(app_config()) -> ok.
config.loaded(#{server := #{port := Port}}) when Port > 0 -> ok.
-spec port() -> pos_integer().
port() -> config.server.port.
-spec main([charlist()]) -> pos_integer().
main(_) -> port().
-spec run() -> {not_started, atom(), #{atom() => atom()}}.
run() ->
    {try port(), started catch error:{no_context, _} -> not_started end, 'config', #{config => atom}}.
