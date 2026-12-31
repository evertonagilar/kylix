-module(spec_context_no_start).
-export([port/0]).
-type app_config :: #{server := #{port := pos_integer}}.
-configfile(config, app_config).
-spec port() -> pos_integer().
port() -> config.server.port.
