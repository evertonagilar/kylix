-module(showcase_23).
-export([main/1]).

main(_) ->
    Template = ~"<h1>{{ title }}</h1>",
    Data = #{title => ~"<em>Untrusted</em>"},
    {ok, Html} = kylix_template:render(
        Template, Data, #{autoescape => true}),
    io:put_chars(Html).
