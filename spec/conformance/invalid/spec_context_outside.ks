-module(spec_context_outside).
-export([main/1]).
-type app_config :: #{server := #{port := pos_integer}}.
-configfile(config, app_config, "../secret.yaml").
-spec main([charlist()]) -> ok.
main(_) -> ok.
