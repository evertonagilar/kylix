%% Types with where, for kylix_refine_test: they are of another module there.
-module(kylix_refine_types).
-export([listen/1, both/2, save/1]).
-export_type([port_number/0, pair/1, config/0]).
-include("kylix_refine.hrl").

-type port_number() :: u16() where Value > 0.
-type pair(T) :: {T, T}.
-type config() :: #{port := port_number(), name => small()}.
%% It is not exported.
-type hidden() :: integer() where Value > 5.

-spec listen(port_number()) -> {ok, port_number()}.
listen(P) -> {ok, P}.

-spec both(hidden(), small()) -> ok.
both(_, _) -> ok.

%% For one that calls from another module: f(#{...}) is seen there.
-spec save(json()) -> ok.
save(Doc) -> true = is_binary(Doc), ok.
