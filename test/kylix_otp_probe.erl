%% Same test calls compiled independently for OTP and Kylix.
-module(kylix_otp_probe).
-export([main/1,outcome/3,check_exports/2,init/1,start/2]).

init([]) ->
    {ok, {#{strategy => one_for_one, intensity => 1, period => 5}, []}}.

start(_, _) ->
    supervisor:start_link(?MODULE, []).

main([Input,Output]) ->
    boot_kernel_services(),
    {ok,Bin} = file:read_file(Input),
    {M,F,Args} = binary_to_term(Bin),
    Result = outcome(M,F,Args),
    ok = file:write_file(Output,term_to_binary(Result));
main([]) ->
    boot_one(file_server_2, fun() -> file_server:start_link() end),
    ok = application:start(crypto),
    {error,{not_started,public_key}} = application:start(ssl),
    {error,{not_started,public_key}} = application:start(ssl),
    {ok,Manifest} = file:read_file("exports.etf"),
    {ok,Vectors} = file:read_file("calls.etf"),
    Exports = maps:from_list([{M,check_exports(M,E)}
                              || {M,_,E} <- binary_to_term(Manifest)]),
    Results = [outcome(M,F,A) || {M,F,A} <- binary_to_term(Vectors)],
    ok = file:write_file("actual.etf", term_to_binary({Exports,Results})).

outcome(M,F,A) ->
    try [arg(X) || X <- A] of
        Args -> invoke(M,F,Args)
    catch Class:Reason -> {fixture_error,Class,Reason} end.

invoke(M,F,Args) ->
    try apply(M,F,Args) of
        Info when F =:= module_info, Args =:= [] ->
            %% Paths, compiler stamps and hashes are expected to differ.
            {ok,proplists:get_value(module,Info),lists:sort(proplists:get_value(exports,Info))};
        Pattern when M =:= binary, F =:= compile_pattern ->
            {ok,binary:matches(<<"xxabcabc">>,Pattern)};
        Iter when M =:= maps, F =:= iterator, length(Args) =:= 1 ->
            {ok,lists:sort(iterator_items(maps:next(Iter)))};
        Iter when M =:= maps, F =:= iterator ->
            {ok,iterator_items(maps:next(Iter))};
        Next when M =:= maps, F =:= next ->
            {ok,iterator_items(Next)};
        L when M =:= maps, (F =:= keys orelse F =:= values orelse F =:= to_list) ->
            {ok,lists:sort(L)};
        L when M =:= proplists, F =:= get_keys, is_list(L) ->
            {ok,lists:sort(L)};
        Bytes when M =:= crypto, F =:= strong_rand_bytes, is_binary(Bytes) ->
            {ok,byte_size(Bytes)};
        {N, S} when M =:= crypto, F =:= rand_plugin_next, is_integer(N) ->
            {ok,{int,scrub(S)}};
        {B, S} when M =:= crypto, F =:= rand_plugin_bytes, is_binary(B) ->
            {ok,{byte_size(B),scrub(S)}};
        {N, S} when M =:= crypto, F =:= rand_plugin_uniform, is_number(N) ->
            {ok,{num,scrub(S)}};
        _State when M =:= crypto, F =:= hash_init ->
            {ok,hash_state};
        {ok, {file_info, Size, Type, Access, _, _, _, _, _, _, _, _, _, _}} when M =:= file ->
            {ok, {file_info, Size, Type, Access}};
        {log_header, Kind, Vsn, {Tag, Node1, {M1, S1, U1}}, Node2, {M2, S2, U2}}
          when M =:= mnesia_log, is_integer(M1), is_integer(S1), is_integer(U1),
               is_integer(M2), is_integer(S2), is_integer(U2) ->
            {ok, {log_header, Kind, Vsn, {Tag, Node1, '$ts'}, Node2, '$ts'}};
        S when M =:= peer, F =:= random_name, is_list(S) ->
            {ok, peer_random_name};
        B when M =:= dtls_v1, F =:= cookie_secret, is_binary(B) ->
            {ok, byte_size(B)};
        N when M =:= dtls_v1, F =:= cookie_timeout, is_integer(N) ->
            {ok, N > 0};
        {Sid, State} when M =:= ssl_session, F =:= server_select_session, is_binary(Sid) ->
            {ok, {byte_size(Sid), scrub(State)}};
        Bin when M =:= mnesia_lib, F =:= mkcore, is_binary(Bin) ->
            {ok, is_list(binary_to_term(Bin))};
        {ok, {Port, {Ip, PNum}}} when M =:= inet_epmd_dist, F =:= listen_port, is_port(Port), is_integer(PNum) ->
            {ok, {ok, {'$port', {Ip, '$port_num'}}}};
        N when M =:= http_util, F =:= timestamp, is_integer(N) ->
            {ok, N > 0};
        S when M =:= inets_lib, F =:= formated_timestamp, is_list(S) ->
            {ok, length(S) >= 19};
        B when M =:= ssl_cipher, F =:= random_bytes, is_binary(B) ->
            {ok, byte_size(B)};
        B when M =:= ssl_server_session_cache, F =:= new_session_id, is_binary(B) ->
            {ok, byte_size(B)};
        N when M =:= ssl_config, F =:= get_internal_active_n, is_integer(N) ->
            {ok, N >= 1 andalso N =< 100};
        L when M =:= edlin_expand, F =:= get_exports, is_list(L) ->
            {ok, lists:sort(L)};
        L when M =:= shell_default, F =:= memory, is_list(L) ->
            {ok, [K || {K, V} <- L, is_atom(K), is_integer(V)]};
        {error, {combine_error, {N, Node}, Rest}}
          when (M =:= mnesia orelse M =:= mnesia_checkpoint), is_integer(N) ->
            {ok, {error, {combine_error, {'$id', Node}, Rest}}};
        Bytes when M =:= rand, F =:= bytes, is_binary(Bytes) ->
            {ok,byte_size(Bytes)};
        X when M =:= rand, F =:= uniform, Args =:= [], is_float(X) ->
            {ok, X >= 0.0 andalso X < 1.0};
        X when M =:= rand, F =:= uniform_real, is_float(X) ->
            {ok, X > 0.0 andalso X < 1.0};
        X when M =:= rand, F =:= normal, is_float(X) ->
            {ok, is_float(X)};
        X when M =:= rand, F =:= mwc59_seed, is_integer(X) ->
            {ok, X > 0};
        L when M =:= rand, F =:= shuffle, is_list(L) ->
            {ok, lists:sort(L)};
        T when M =:= rand, F =:= jump, is_tuple(T) ->
            {ok, tuple_size(T)};
        {ok, Pid} when is_pid(Pid) ->
            {ok, pid};
        {ok, {Pid, Ref}} when is_pid(Pid), is_reference(Ref) ->
            {ok, {pid, ref}};
        {ok, {Tref, _}} when M =:= timer, is_reference(Tref) ->
            {ok, tref};
        {ok, {Kind, Tref}} when M =:= timer, is_atom(Kind), is_reference(Tref) ->
            {ok, {Kind, tref}};
        Info when M =:= digraph, F =:= info, is_list(Info) ->
            {ok, proplists:get_value(cyclicity, Info), proplists:get_value(protection, Info)};
        Info when M =:= ets, F =:= info, length(Args) =:= 1, is_list(Info) ->
            {ok, proplists:get_value(name, Info), proplists:get_value(size, Info)};
        L when M =:= ets, F =:= all, is_list(L) ->
            {ok, is_list(L)};
        {Matches, _Cont} when M =:= ets, (F =:= match orelse F =:= match_object orelse F =:= select orelse F =:= select_reverse), length(Args) =:= 3, is_list(Matches) ->
            {ok, Matches, cont};
        L when M =:= c, F =:= memory, is_list(L) ->
            {ok, lists:sort([K || {K, _} <- L])};
        [[Mod, $:, Name], $/, Arity] when M =:= erl_error, F =:= format_fun,
                                          is_list(Mod), is_list(Name), is_list(Arity) ->
            {ok, {Mod, Arity}};
        N when M =:= release_handler_1, F =:= get_current_vsn, is_integer(N) ->
            {ok, N > 0};
        P when M =:= code, F =:= which, is_list(P) ->
            {ok, filename:basename(P)};
        {file, P} when M =:= code, F =:= is_loaded, is_list(P) ->
            {ok, {file, filename:basename(P)}};
        {Mod, <<"FOR1", _/binary>>, P} when M =:= code, F =:= get_object_code, is_atom(Mod), is_list(P) ->
            {ok, {Mod, beam, filename:basename(P)}};
        L when M =:= code, (F =:= all_loaded orelse F =:= all_available orelse F =:= module_status orelse F =:= get_path),
               is_list(L), L =/= [] ->
            {ok, nonempty_list};
        {ok, {st, [], [{pa, [_]}, {pz, []}, N, Bin], Tmo, Map}, Tmo}
          when M =:= erl_compile_server, F =:= init ->
            {ok, {st, pa_ok, N, Bin, Tmo, Map}};
        [FPath] when M =:= mnesia_lib, F =:= dist_coredump, is_list(FPath) ->
            {ok, lists:prefix("MnesiaCore.", filename:basename(FPath))};
        FPath when M =:= mnesia_lib, F =:= core_file, is_list(FPath) ->
            {ok, lists:prefix("MnesiaCore.", filename:basename(FPath))};
        L when M =:= application_controller, F =:= prep_config_change, is_list(L) ->
            {ok, lists:sort([{A, lists:sort(Env)} || {A, Env} <- L])};
        S when M =:= os, F =:= getpid, is_list(S) ->
            {ok, is_integer(list_to_integer(S))};
        N when M =:= os, (F =:= system_time orelse F =:= perf_counter), is_integer(N) ->
            {ok, is_integer(N)};
        N when M =:= logger, F =:= timestamp, is_integer(N) ->
            {ok, is_integer(N)};
        {A, B, C} when M =:= os, F =:= timestamp, is_integer(A), is_integer(B), is_integer(C) ->
            {ok, timestamp};
        {{Y, Mo, D}, {H, Mi, S}} when (M =:= calendar andalso (F =:= local_time orelse F =:= universal_time))
                                      orelse (M =:= filelib andalso F =:= last_modified),
                                      is_integer(Y), Y >= 2020, is_integer(Mo), is_integer(D),
                                      is_integer(H), is_integer(Mi), is_integer(S) ->
            {ok, datetime};
        L when M =:= os, (F =:= getenv orelse F =:= env), Args =:= [], is_list(L) ->
            {ok, is_list(L)};
        N when M =:= erts_debug, (F =:= size orelse F =:= flat_size orelse F =:= interpreter_size), is_integer(N) ->
            {ok, N >= 0};
        L when M =:= erts_debug, F =:= instructions, is_list(L) ->
            {ok, L =/= []};
        Tab when M =:= ets, (F =:= new orelse F =:= rename) ->
            {ok,ets:info(Tab,name),ets:info(Tab,size)};
        G when M =:= digraph, F =:= new ->
            {ok,digraph:no_vertices(G),digraph:no_edges(G)};
        G when (M =:= digraph_utils andalso (F =:= condensation orelse F =:= subgraph))
                    orelse (M =:= sofs andalso F =:= family_to_digraph) ->
            {ok,lists:sort(digraph:vertices(G)),digraph:no_edges(G)};
        L when (M =:= graph orelse M =:= digraph orelse M =:= digraph_utils),
               (F =:= components orelse F =:= strong_components orelse F =:= cyclic_strong_components) ->
            {ok,lists:sort([lists:sort(C) || C <- L])};
        L when (M =:= graph orelse M =:= digraph),
               (F =:= vertices orelse F =:= edges orelse F =:= vertices_with_labels
                orelse F =:= fold_vertices orelse F =:= sink_vertices orelse F =:= source_vertices) ->
            {ok,lists:sort(L)};
        Value -> {ok,scrub(Value)}
    catch
        error:{badarg, {File, Line}, Msg} when is_list(File), is_integer(Line), is_list(Msg) -> {error, badarg};
        error:{Tag, Info, _} when M =:= crypto, is_map(Info), (Tag =:= badarg orelse Tag =:= error) -> {error, badarg};
        Class:Reason -> {Class,scrub(Reason)}
    end.

scrub(P) when is_pid(P) -> '$pid';
scrub(R) when is_reference(R) -> '$ref';
scrub(P) when is_port(P) -> '$port';
scrub(F) when is_function(F) -> {'$fun', element(2, erlang:fun_info(F, arity))};
scrub({file_info, _Size, Type, Access, _, _, _, _, _, _, _, _, _, _}) ->
    {file_info, Type, Access};
scrub({file_descriptor, prim_file, _}) ->
    {file_descriptor, prim_file, '$prim_file'};
scrub({alert, Level, Desc, #{file := F} = Info, Where, Role}) when is_list(F) ->
    {alert, Level, Desc, scrub(Info#{file := filename:basename(F)}), scrub(Where), scrub(Role)};
scrub({register, Name, Port, Fam}) when is_atom(Name), is_integer(Port), is_atom(Fam) ->
    {register, Name, '$port_num', Fam};
scrub({cookie, {{M, S, U}, Node}}) when is_integer(M), is_integer(S), is_integer(U), is_atom(Node) ->
    {cookie, {'$ts', Node}};
scrub({Tag, Class, Reason, [{M, F, A, Info} | _]})
  when is_atom(Class), is_atom(M), is_atom(F), (is_integer(A) orelse is_list(A)), is_list(Info) ->
    {scrub(Tag), Class, scrub(Reason), '$stacktrace'};
scrub({Reason, [{M, F, A, Info} | _]})
  when is_atom(M), is_atom(F), (is_integer(A) orelse is_list(A)), is_list(Info) ->
    {scrub(Reason), '$stacktrace'};
scrub(T) when is_tuple(T) -> list_to_tuple([scrub(E) || E <- tuple_to_list(T)]);
scrub(L) when is_list(L) ->
    case (try lists:suffix(".BUPTMP", L) catch _:_ -> false end) of
        true -> "$buptmp";
        false -> scrub_list(L)
    end;
scrub(M) when is_map(M) -> maps:from_list([{scrub(K), scrub(V)} || {K, V} <- maps:to_list(M)]);
scrub(X) -> X.

scrub_list([H|T]) -> [scrub(H)|scrub_list(T)];
scrub_list([]) -> [];
scrub_list(T) -> scrub(T).

boot_kernel_services() ->
    %% Match erl -s (init process), which runs with trap_exit = true.
    process_flag(trap_exit, true),
    boot_one(application_controller, fun() ->
        application_controller:start(
            {application, kernel, [
                {description, "ERTS  CXC 138 10"},
                {vsn, "11.0.6"},
                {modules, []},
                {registered, []},
                {applications, []},
                {env, [
                    {shell_docs_ansi, auto},
                    {net_ticktime, 60},
                    {logger_level, notice},
                    {shell_history_drop, []},
                    {prevent_overlapping_partitions, true},
                    {net_tickintensity, 4},
                    {connect_all, true},
                    {logger_sasl_compatible, false}
                ]},
                {mod, {?MODULE, []}}
            ]})
    end),
    catch application_controller:start_application(kernel, permanent),
    catch application_controller:set_env([
        {kernel, [
            {shell_docs_ansi, auto},
            {net_ticktime, 60},
            {logger_level, notice},
            {shell_history_drop, []},
            {prevent_overlapping_partitions, true},
            {net_tickintensity, 4},
            {connect_all, true},
            {logger_sasl_compatible, false}
        ]}
    ], []),
    catch application_controller:load_application(
        {application, stdlib, [
            {description, "ERTS  CXC 138 10"},
            {vsn, "8.1.3"},
            {modules, [lists]},
            {registered, []},
            {applications, [kernel]},
            {env, []}
        ]}),
    catch application_controller:start_application(stdlib, permanent),
    boot_one(kernel_sup, fun() -> supervisor:start_link({local, kernel_sup}, ?MODULE, []) end),
    boot_one(kernel_safe_sup, fun() -> supervisor:start_link({local, kernel_safe_sup}, ?MODULE, []) end),
    boot_one(inet_db, fun() -> inet_db:start_link() end),
    catch inet_config:init(),
    catch inet_db:add_host({127,0,0,1}, ["localhost"]),
    catch inet_db:set_lookup([file, native]),
    boot_one(inet_gethost_native, fun() -> inet_gethost_native:start_link() end),
    boot_one(logger, fun() -> logger_server:start_link() end),
    boot_one(logger_sup, fun() -> logger_sup:start_link() end),
    catch logger:internal_init_logger(),
    catch logger:add_handlers(kernel),
    catch logger:set_primary_config(level, notice),
    boot_one(logger_handler_watcher, fun() -> logger_handler_watcher:start_link() end),
    boot_one(kernel_refc, fun() -> kernel_refc:start_link() end),
    boot_one(error_logger, fun() -> gen_event:start_link({local, error_logger}) end),
    boot_one(erl_signal_server, fun() -> gen_event:start_link({local, erl_signal_server}) end),
    boot_one(standard_error, fun() -> standard_error:start_link() end),
    boot_one(user, fun() ->
        P = spawn(fun user_stub_loop/0),
        register(user, P),
        {ok, P}
    end),
    boot_one(global_name_server, fun() -> global:start_link() end),
    boot_one(global_group, fun() -> global_group:start_link() end),
    boot_one(dets_server, fun() -> dets_server:start_link() end),
    boot_one(disk_log_server, fun() -> disk_log_server:start_link() end),
    boot_one(file_server_2, fun() -> file_server:start_link() end),
    boot_one(timer_server, fun() -> timer:start_link() end),
    boot_one(rex, fun() -> rpc:start_link() end),
    persistent_term:put(code_server, interactive),
    case ets:whereis(code_server) of
        undefined ->
            ets:new(code_server, [named_table, public, set]),
            ets:insert(code_server, [
                {lists, "/usr/local/lib/erlang/lib/stdlib-8.1.3/ebin/lists.beam"},
                {{sticky, lists}, true}
            ]);
        _ -> ok
    end,
    flush_exits(),
    ok.

boot_one(Name, StartFun) ->
    case whereis(Name) of
        undefined ->
            try StartFun() of
                {ok, P} -> unlink(P);
                _ -> ok
            catch _:_ -> ok end;
        _ -> ok
    end.

flush_exits() ->
    receive {'EXIT', _, _} -> flush_exits() after 0 -> ok end.

user_stub_loop() ->
    receive _ -> user_stub_loop() end.

iterator_items(none) -> [];
iterator_items({K,V,Iter}) -> [{K,V}|iterator_items(maps:next(Iter))].

arg({fixture,even}) -> fun(X) -> X rem 2 =:= 0 end;
arg({fixture,sum}) -> fun(X,Y) -> X+Y end;
arg({fixture,inc}) -> fun(X) -> X+1 end;
arg({fixture,double}) -> fun(_,V) -> V*2 end;
arg({fixture,positive}) -> fun(_,V) -> V>0 end;
arg({fixture,sum_values}) -> fun(_,X,Y) -> X+Y end;
arg({fixture,le}) -> fun(X,Y) -> X =< Y end;
arg({fixture,singleton}) -> fun(X) -> [X] end;
arg({fixture,mapfold}) -> fun(X,Y) -> {X*2,X+Y} end;
arg({fixture,array_mapfold}) -> fun(_,X,Y) -> {X*2,X+Y} end;
arg({fixture,generate}) -> fun(0) -> done; (N) -> {N,N-1} end;
arg({fixture,array}) -> array:from_list([2,4,6]);
arg({fixture,arrays}) -> [array:from_list([2,4]),array:from_list([6])];
arg({fixture,dict}) -> dict:from_list([{a,1},{b,2}]);
arg({fixture,ordsets}) -> [1,2,3];
arg({fixture,ordsets2}) -> [2,4];
arg({fixture,ordsets_list}) -> [[1,2,3],[2,4]];
arg({fixture,sets}) -> sets:from_list([1,2,3]);
arg({fixture,sets2}) -> sets:from_list([2,4]);
arg({fixture,sets_list}) -> [sets:from_list([1,2,3]),sets:from_list([2,4])];
arg({fixture,gb_sets}) -> gb_sets:from_list([1,2,3]);
arg({fixture,gb_sets2}) -> gb_sets:from_list([2,4]);
arg({fixture,gb_sets_list}) -> [gb_sets:from_list([1,2,3]),gb_sets:from_list([2,4])];
arg({fixture,gb_iter}) -> gb_sets:iterator(gb_sets:from_list([1,2,3]));
arg({fixture,map_iterator}) -> maps:iterator(#{a=>1});
arg({fixture,sofs_value}) -> sofs:from_term(1);
arg({fixture,sofs_set}) -> sofs:set([1,2,3]);
arg({fixture,sofs_set2}) -> sofs:set([2,4]);
arg({fixture,sofs_odd}) -> fun(X) -> sofs:to_external(X) rem 2 =:= 1 end;
arg({fixture,sofs_projection}) -> fun(X) -> sofs:from_term(sofs:no_elements(X)) end;
arg({fixture,nonempty}) -> fun(X) -> not sofs:is_empty_set(X) end;
arg({fixture,relation}) -> sofs:relation([{1,2},{2,3},{3,1}]);
arg({fixture,relation_list}) -> [arg({fixture,relation}),arg({fixture,relation})];
arg({fixture,relation_pair}) -> list_to_tuple(arg({fixture,relation_list}));
arg({fixture,set_list}) -> [arg({fixture,sofs_set}),arg({fixture,sofs_set2})];
arg({fixture,set_pair}) -> list_to_tuple(arg({fixture,set_list}));
arg({fixture,set_of_sets}) -> sofs:from_sets(arg({fixture,set_list}));
arg({fixture,family}) -> sofs:family([{1,[2,3]},{2,[3]}]);
arg({fixture,rel_family}) -> sofs:family([{1,[{1,2},{2,3}]}]);
arg({fixture,ets_sum}) -> fun({_,V},Acc) -> V+Acc end;
arg({fixture,collect_vertex}) -> fun(V,_,Acc) -> [V|Acc] end;
arg({fixture,graph}) ->
    G = lists:foldl(fun(V,G0) -> graph:add_vertex(G0,V) end,graph:new(),[a,b,c]),
    graph:add_edge(graph:add_edge(G,a,b),b,c);
arg({fixture,digraph}) ->
    G = digraph:new(),
    lists:foreach(fun(V) -> digraph:add_vertex(G,V) end,[a,b,c]),
    ab = digraph:add_edge(G,ab,a,b,[]),
    bc = digraph:add_edge(G,bc,b,c,[]),
    G;
arg({fixture,file}) ->
    {ok,F} = file:open("sample.txt",[read,write,binary]), F;
arg({fixture,ets}) ->
    T = ets:new(kylix_test,[ordered_set]),
    true = ets:insert(T,[{a,1},{b,2}]),
    T;
arg({fixture,Name}) -> error({unknown_fixture,Name});
arg(X) -> X.

%% Probe every exported function without running arbitrary side effects.
check_exports(M,Expected) ->
    Exports = erlang:get_module_info(M,exports),
    lists:foreach(fun({F,A}) ->
        true = erlang:function_exported(M,F,A),
        Fun = erlang:make_fun(M,F,A),
        {arity,A} = erlang:fun_info(Fun,arity),
        Args = case A of 0 -> [unexpected]; _ -> [] end,
        try apply(Fun,Args) of
            _ -> erlang:error({accepted_badarity,M,F,A})
        catch error:{badarity,{Fun,Args}} -> ok end
    end, Expected),
    Exports.
