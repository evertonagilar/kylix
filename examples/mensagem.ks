-module(mensagem).
-export([main/1]).

main(_) ->
    Pai = self(),
    spawn(fun() -> Pai ! {pronto, 6 * 7} end),
    receive
        {pronto, N} -> io:put_chars(~f"Resultado: {{N}}\n")
    end.
