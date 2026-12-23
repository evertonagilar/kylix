%% Round-trip against the actual local unb_servicos.war without reading a database.
-module(kylix_jinterface_test).
-export([main/1]).

main([]) ->
    true = erlang:is_alive(),
    Peer = 'br_unb_pessoal_facade_PessoaFacade@127.0.0.1',
    pong = net_adm:ping('ems_bus@127.0.0.1'),
    pong = net_adm:ping(Peer),
    true = lists:member(Peer, nodes()),
    pang = net_adm:ping('kylix_missing_node@127.0.0.1'),
    probe(Peer, 7101, 'br.unb.pessoal.facade.PessoaFacade',
          <<"kylixLocalProbe">>, 404, <<"method_not_found">>),
    Example = 'br_unb_administrativo_facade_questionario_QuestionarioExemploServicoFacade@127.0.0.1',
    pong = net_adm:ping(Example),
    probe(Example, 7102, 'br.unb.administrativo.facade.questionario.QuestionarioExemploServicoFacade',
          <<"exemploComboServico">>, 200, <<"Opcao 3">>),
    io:format("JInterface round-trip OK\n").

probe(Peer, Rid, Module, Method, Expected, Match) ->
    Req = {Rid, <<"/local/probe">>, "GET", #{}, #{}, <<>>, <<"application/json">>,
           atom_to_binary(Module, utf8), Method,
           <<"{}">>, <<"{}">>, #{}, {<<>>, <<>>}, erlang:system_time(millisecond), 5000},
    {Module, Peer} ! {Req, self()},
    receive
        {Expected, Rid, {_, Body}} ->
            {_, _} = binary:match(iolist_to_binary(Body), Match),
            ok;
        {Code, OtherRid, _} -> error({unexpected_response, Code, OtherRid})
    after 6000 -> error(no_reply)
    end.
