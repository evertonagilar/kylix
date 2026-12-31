-module(spec_context_unknown_path).
-export([main/1]).
-type app_config :: #{server := #{port := pos_integer}}.
-configfile(config, app_config).
-spec main([charlist()]) -> ok.
main(_) -> _ = config.server.prt, ok.
