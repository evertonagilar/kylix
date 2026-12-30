%% A type with its own conversions, for X as kylix_refine_money:money().
-module(kylix_refine_money).
-type_helper(money).
-export([from_binary/1, from_integer/1, from_float/1, from_atom/1]).
-export_type([money/0]).

-type money() :: {money, Cents :: non_neg_integer()} where element(2, Value) < 100000.

-spec from_binary(binary()) -> {ok, money()} | {error, atom() | tuple()}.
from_binary(Text) ->
    case Text.split(".") of
        [A, <<B:2/binary>>] -> {ok, {money, binary_to_integer(A) * 100 + binary_to_integer(B)}};
        _ -> {error, not_money}
    end.

-spec from_integer(integer()) -> money().
from_integer(N) -> {money, N * 100}.

%% It gives what is not of the type.
-spec from_float(float()) -> money() | {error, atom()}.
from_float(F) -> {money, F}.

-spec from_atom(atom()) -> no_return().
from_atom(A) -> error({no_money, A}).
