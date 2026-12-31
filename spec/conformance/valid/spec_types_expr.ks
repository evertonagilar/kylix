-module(spec_types_expr).
-export([run/0]).
-type signed_small :: -10..10.
-type labelled :: {Val :: signed_small, Ok :: boolean}.
-spec apply_fn((integer) -> integer, signed_small()) -> labelled().
apply_fn(F, X) -> {F(X), X >= -10}.
-spec run() -> labelled().
run() -> apply_fn(X -> X * 2, 5).
