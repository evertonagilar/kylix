-module(spec_peg).
-grammar(pin, { code <- <[0-9]{4}> ; }).
-export([run/0]).
-spec run() -> {boolean(), boolean(), {ok, binary()}}.
run() -> {match(pin, "1234"), match(pin, "12ab"), parse(pin, "1234")}.
