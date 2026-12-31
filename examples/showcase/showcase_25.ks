-module(showcase_25).
-export([main/1, place_order/1]).

-type pedido :: #{id := integer, item := string}.
-type situacao :: #{texto := string}.

-spec place_order(pedido()) -> situacao() | {error, atom(), string()}.
place_order(#{item := ""}) ->
    {error, invalid_argument, "falta o item"};
place_order(#{id := Id}) ->
    #{texto => ~f"pedido {{Id}} aceito"}.

-spec main([charlist()]) -> ok.
main([]) ->
    main([~s"examples/showcase/loja.proto"]);
main([Proto]) ->
    {ok, Schema} = kylix_protobuf:load(Proto),
    {ok, _} = kylix_grpc:serve([{Schema, ?MODULE}],
        #{ip => {127, 0, 0, 1}, port => 50051}),
    timer:sleep(infinity).
