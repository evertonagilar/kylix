-module(spec_context_guard).
-export([main/1]).
-type app_config :: #{server := #{port := pos_integer}}.
-configfile(config, app_config).
-spec main([charlist()]) -> ok.
main(_) when config.server.port > 0 -> ok.
