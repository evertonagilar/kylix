-module(ola).
-export([main/1]).

-spec main([string()]) -> ok.
main(_) ->
    Nome = "Ana",
    io:put_chars(~f"Olá, {{Nome}}!\n").
