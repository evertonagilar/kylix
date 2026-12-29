-module(ola).
-export([main/1]).

main(_) ->
    Nome = "Ana",
    io:put_chars(~f"Olá, {{Nome}}!\n").
