-module(kylix_properties_mod).

-export([make_remote/2, read_full/1]).
-export_type([remote_contact/0]).

-type non_empty_name() :: string()
    where byte_size(Value) in 1..100.

-type remote_contact() :: #{
    first := non_empty_name() {
        setter(_, NewValue) -> NewValue.trim()
    },
    last := non_empty_name() {
        setter(_, NewValue) -> NewValue.trim()
    },
    tag => string() {
        setter(_, NewValue) -> NewValue.trim().lower();
        getter(Value) -> ~f"[{{Value}}]"
    },
    full_name :: string() {
        getter(Self) -> ~f"{{Self.first}} {{Self.last}}"
    }
}.

-spec make_remote(string(), string()) -> remote_contact().
make_remote(First, Last) ->
    #{first => First, last => Last} as remote_contact().

-spec read_full(remote_contact()) -> string().
read_full(C) ->
    C.full_name.
