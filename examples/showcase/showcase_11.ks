-module(showcase_11).
-export([main/1]).

-spec amostras(Inicio :: integer(), Fim :: integer() ?= Inicio + 60,
               Passo :: pos_integer() ?= 10) -> [integer()].
amostras(Inicio, Fim, Passo) ->
    lists:seq(Inicio, Fim, Passo).

-spec main([charlist()]) -> ok.
main(_) ->
    Default = amostras(0),
    Custom = amostras(0, Passo := 15),
    [0, 10, 20, 30, 40, 50, 60] = Default,
    [0, 15, 30, 45, 60] = Custom,
    io:format("default: ~p~ncustom: ~p~n", [Default, Custom]).
