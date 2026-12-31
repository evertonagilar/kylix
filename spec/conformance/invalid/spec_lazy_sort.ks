-module(spec_lazy_sort).
-export([run/1]).
-spec run([integer()]) -> [integer()].
run(L) -> lazy from X in L orderby X select X.
