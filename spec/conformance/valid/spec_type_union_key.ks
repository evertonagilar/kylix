-module(spec_type_union_key).
-export([run/0]).

%% The names in a union are types, also in the key of a map. Alone, #{atom => T} has the key atom.
-type session :: #{binary | atom => integer}.
-type named :: #{atom => integer}.

-spec run() -> [boolean()].
run() -> [#{a => 1, "b" => 2} is session(), #{1 => 2} is session(), #{atom => 1} is named(), #{a => 1} is named()].
