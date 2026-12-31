-module(showcase_22).
-export([main/1, ver/1]).

-type busca :: #{item := string}.
-type estoque :: #{item := string, resta := non_neg_integer}.

-spec ver(#{binary() => binary()}) -> estoque().
ver(P) ->
    #{item := Item} = P as busca(),
    #{item => Item, resta => 3}.

-spec main([charlist()]) -> ok.
main(_) ->
    {ok, 8080} = kylix_rpc:run(#{
        methods => #{"estoque.ver" => fun ?MODULE:ver/1}
    }, #{ip => {127,0,0,1}, port => 8080}),
    timer:sleep(infinity).
