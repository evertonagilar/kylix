-module(spec_refinement).
-export([run/0]).
-type port_num :: integer where Value in 1..65535.
-spec check(integer()) -> {boolean(), boolean()}.
check(N) -> {N is port_num(), N is not port_num()}.
-spec run() -> {{boolean(), boolean()}, {boolean(), boolean()}, [integer()]}.
run() -> {check(443), check(70000), [1, 2] as [integer()]}.
