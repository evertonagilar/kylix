-module(spec_context_open_type).
-export([main/1]).
-type app_config :: #{server := map()}.
-configfile(config, app_config).
-spec main([charlist()]) -> ok.
main(_) -> ok.
