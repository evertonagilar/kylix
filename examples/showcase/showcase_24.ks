-module(showcase_24).
-export([main/1]).

main(_) ->
    Spec = #{name => ~"site",
             program => ~"site",
             description => ~"Minha API",
             args => [~"--port", ~"8080"],
             memory => ~"64M",
             state => true},
    io:put_chars(kylix_service:unit(Spec)).
