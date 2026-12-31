%% Types with where, for kylix_refine_test: they are of another module there.
-module(kylix_refine_types).
-export([listen/1, both/2, save/1, is_address/1]).
-export_type([port_number/0, pair/1, config/0, address/0, private_address/0]).
-include("kylix_refine.hrl").

-type port_number() :: u16() where Value > 0.
-type pair(T) :: {T, T}.
-type config() :: #{port := port_number(), name => small()}.
%% The function is of here, whoever uses the type.
-type address() :: string() where is_address(Value).
-type private_address() :: string() where is_private(Value).
%% It is not exported.
-type hidden() :: integer() where Value > 5.

-spec is_address(string()) -> boolean().
is_address(S) -> kylix_string:contains(S, "://").

-spec is_private(string()) -> boolean().
is_private(S) -> is_address(S) andalso kylix_string:starts_with(S, "local").

-spec listen(port_number()) -> {ok, port_number()}.
listen(P) -> {ok, P}.

-spec both(hidden(), small()) -> ok.
both(_, _) -> ok.

%% For one that calls from another module: f(#{...}) is seen there.
-spec save(json()) -> ok.
save(Doc) -> true = is_binary(Doc), ok.
