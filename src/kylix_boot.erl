%% VM entry point. It follows OTP's own boot script (start.script): every
%% service, the `user` console included, comes from the original modules.
-module(kylix_boot).
-export([start/4, eval/1, apply/3]).
-compile({no_auto_import,[apply/3]}).

start(M, F, Args, {BootFile, Path, KeepAlive}) ->
    %% ERTS has these two in memory from the start.
    [M1 = M1:module_info(module) || M1 <- [prim_inet, error_handler]],
    {ok, _} = erl_prim_loader:start(),
    ok = erl_prim_loader:set_path(Path),
    {ok, Bin} = prim_file:read_file(BootFile),
    [Kernel, Stdlib] = binary_to_term(Bin),
    {ok, _} = logger_server:start_link(),
    {ok, _} = application_controller:start(Kernel),
    ok = application:load(Stdlib),
    ok = application:start_boot(kernel, permanent),
    ok = application:start_boot(stdlib, permanent),
    true = group_leader(whereis(user), self()),
    Result = erlang:apply(M, F, Args),
    %% Kernel is linked to this process, as it is to init in OTP.
    KeepAlive andalso receive after infinity -> ok end,
    %% The VM stops when this process returns; let pending log events out.
    _ = logger_std_h:filesync(default),
    Result.

%% The -eval option, as in init.
eval([Text]) ->
    {ok, Tokens, _} = erl_scan:string(Text),
    {ok, Exprs} = erl_parse:parse_exprs(case lists:last(Tokens) of
        {dot, _} -> Tokens;
        _ -> Tokens ++ [{dot, erl_anno:new(1)}]
    end),
    {value, Value, _} = erl_eval:exprs(Exprs, erl_eval:new_bindings()),
    Value.

%% Where the VM starts a process whose initial function is a BIF or undefined.
apply(M, F, Args) -> erlang:apply(M, F, Args).
