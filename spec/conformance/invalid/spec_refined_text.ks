-module(spec_refined_text).
-export([run/0]).

-type short() :: string() where byte_size(Value) < 4.

-spec run() -> [short()].
run() ->
    [keep("ana"),
     keep("maria")].

-spec keep(short()) -> short().
keep(Name) -> Name.
