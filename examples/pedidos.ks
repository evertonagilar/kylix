-module(pedidos).
-export([main/1]).

main(_) ->
    Compras = [#{cliente => "Ana", total => 120},
               #{cliente => "João", total => 80},
               #{cliente => "Lia", total => 150}],
    Nomes = [from C in Compras where C.total >= 100
             order by C.total desc select C.cliente],
    Nomes.foreach(N -> io:put_chars(~f"{{N}}\n")).
