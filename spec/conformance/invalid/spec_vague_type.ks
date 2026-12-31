-module(spec_vague_type).
-export([run/1]).
-spec run(term()) -> integer().
run(_) -> 0.
