-module(showcase_22).
-export([main/1, ver/1]).

-type busca() :: #{item := binary()}.

main(_) ->
    kylix_rpc:run(#{
        methods => #{~"estoque.ver" =>
                         fun ?MODULE:ver/1}
    }, #{ip => {127,0,0,1}, port => 8080}),
    timer:sleep(infinity).

ver(P) ->
    #{item := Item} = P as busca(),
    #{item => Item, resta => 3}.
