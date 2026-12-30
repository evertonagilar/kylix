%% What kylix_named_test calls by name from another module: beside it as a .ks, and later only as a .beam.
-module(kylix_named_calls).
-export([connect/3, connect/2, connect/1, open/3, wrap/2, plain/2, trace/1, risky/3]).

-type port() :: u16() where Value > 0.

%% 'connect/3' is made for this one: connect(Host, Secure := true).
-spec connect(Host :: binary(), Port :: port() ?= 443, Secure :: boolean() ?= Port === 443) -> {binary(), port(), boolean()}.
connect(Host, Port, Secure) -> {Host, Port, Secure}.

%% open/1 and open/2 are not exported, so open(File) goes by name too.
-spec open(atom() | binary() | charlist(), atom(), integer()) -> {atom() | binary() | charlist(), atom(), integer()}.
open(File, Mode ?= read, Size ?= trace({size,
    10})) -> {File, Mode, Size}.

-spec wrap(Value :: T, Times :: integer()) -> [T] when T :: term().
wrap(V, N) -> lists:duplicate(N, V).

-spec plain(A, B) -> {A, B} when A :: term(), B :: term().
plain(A, B) -> {A, B}.

-spec risky(A, B, C) -> {ok, {A, B, C}} | {error, atom() | tuple()} when A :: term(), B :: term(), C :: term().
risky(A, B ?= error(no_b), C ?= 1) safecall -> {A, B, C}.

%% Tells the order in which things are evaluated.
-spec trace(T) -> T when T :: term().
trace(X) -> put(trace, [X | case get(trace) of undefined -> []; L -> L end]), X.
