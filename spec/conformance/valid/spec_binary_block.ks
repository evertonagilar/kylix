-module(spec_binary_block).
-export([run/0]).
-spec run() -> {binary(), binary()}.
run() -> {binary { "OK", 13, 10 }, binary {}}.
