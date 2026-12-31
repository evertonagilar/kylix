-module(spec_map_text_keys).
-export([run/0]).

-type item() :: #{first := atom(), size => integer()}.
-type table() :: #{binary() => item()}.
-type labels() :: #{string() => string()}.

%% Only the keys of the first level are texts: the ones of an item are atoms.
-spec strict(table(), binary()) -> atom().
strict(T, K) -> T[K].first.

-spec optional(table(), binary()) -> integer().
optional(T, K) -> T?[K]?.size ?? 0.

-spec named(table()) -> atom().
named(T) -> T.a.first.

-spec matched(table()) -> atom().
matched(#{a.first := F}) -> F.

-spec inside(table()) -> atom().
inside(#{a := I}) -> I.first.

-spec changed(table()) -> table().
changed(T) -> T#{a.first := z}.

%% The values are texts too: the same as a JSON object.
-spec label(labels()) -> string().
label(L) -> L.app.

-spec run() -> {atom(), integer(), integer(), atom(), atom(), atom(), table(), string()}.
run() ->
    T = #{"a" => #{first => x, size => 3}, "b" => #{first => y}},
    {strict(T, "b"), optional(T, "a"), optional(T, "c"), named(T), matched(T), inside(T), changed(#{"a" => #{first => x}}), label(#{"app" => "web"})}.
