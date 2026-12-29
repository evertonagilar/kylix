-module(perfil).
-export([main/1]).

main(_) ->
    Perfil = #{nome => "Ana"},
    Cidade = Perfil?.cidade ?? "Recife",
    io:put_chars(~f"{{Perfil.nome}} mora em {{Cidade}}.\n").
