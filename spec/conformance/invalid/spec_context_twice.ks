-module(spec_context_twice).
-export([main/1]).
-type app_config :: #{server := #{port := pos_integer}}.
-configfile(config, app_config). -configfile(config, app_config, "other.yaml").
-spec main([charlist()]) -> ok.
main(_) -> ok.
