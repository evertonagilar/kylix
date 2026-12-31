-module(spec_removed_tilde_i).
-export([run/0]).
-spec run() -> binary().
run() -> ~i"abc".
