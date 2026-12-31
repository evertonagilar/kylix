-module(spec_guard_safe).
-export([f/1]).
-spec f(boolean()) -> integer().
f(B) when (B ? 1 : 0) =:= 1 -> 1;
f(_) -> 0.
