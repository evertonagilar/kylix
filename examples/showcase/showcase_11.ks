-module(showcase_11).
-export([main/1]).

amostras(Inicio, Fim ?= Inicio + 60,
         Passo ?= 10) ->
    lists:seq(Inicio, Fim, Passo).

main(_) ->
    io:format("~p~n", [amostras(0, Passo := 15)]).
