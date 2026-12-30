-module(showcase_25).
-export([main/1, place_order/1]).

main([Proto]) ->
    {ok, Schema} = kylix_protobuf:load(Proto),
    kylix_grpc:serve([{Schema, ?MODULE}],
        #{ip => {127,0,0,1}, port => 50051}),
    timer:sleep(infinity).

place_order(#{item := ~""}) ->
    {error, invalid_argument, ~"falta o item"};
place_order(#{id := Id}) ->
    #{texto => ~f"pedido {{Id}} aceito"}.
