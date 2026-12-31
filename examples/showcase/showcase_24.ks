-module(showcase_24).
-export([main/1]).

-spec main([charlist()]) -> ok.
main(_) ->
    Spec = #{name => "site",
             program => "site",
             description => "Minha API",
             args => ["--port", "8080"],
             memory => "64M",
             state => true},
    Unit = kylix_service:unit(Spec),
    true = binary:match(Unit, "MemoryMax=64M") =/= nomatch,
    true = binary:match(Unit, "DynamicUser=yes") =/= nomatch,
    io:put_chars(Unit).
