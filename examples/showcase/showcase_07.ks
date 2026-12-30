-module(showcase_07).
-export([main/1]).

main(_) ->
    io:format("~p~n", [run()]).

run() ->
    Base = #{port => 8080, timeout => 5000},
    Env = #{host => "api.lab", token => "demo"},
    Tls = #{tls => true},

    Config = #{Base, Tls, Env[host],
               port => 443},
    Public = #{Env[~token]},
    {Config, Public}.
