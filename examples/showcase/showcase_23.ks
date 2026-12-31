-module(showcase_23).
-export([main/1]).

-spec main([charlist()]) -> ok.
main(_) ->
    Template = "<h1>{{ title }}</h1>",
    Data = #{title => "<em>Untrusted</em>"},
    {ok, Html} = kylix_template:render(Template, Data, #{autoescape => true}),
    "<h1>&lt;em&gt;Untrusted&lt;/em&gt;</h1>" = iolist_to_binary(Html),
    io:put_chars([Html, "\n"]).
