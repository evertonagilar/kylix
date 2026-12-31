-module(spec_removed_tilde_str).
-export([run/0]).
-spec run() -> binary().
run() -> ~"abc".
