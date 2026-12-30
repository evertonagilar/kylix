%% The Erlang code of the VM itself. Everything else comes from OTP.
-module(kylix_boot).
-export([main/0, start/1, apply/3]).
-compile({no_auto_import,[apply/3]}).


%% The -main option: run a program and stop, with its error in stderr. In a process of its own:
%% the one of init that calls this traps exits.
-spec main() -> pid().
main() ->
    [M | Args] = init:get_plain_arguments(),
    spawn(fun() ->
        try (list_to_atom(M)):main(Args) of
            _ -> init:stop()
        catch
            Class:Reason:Stack ->
                io:format(standard_error, "kylix_vm runtime error: ~ts:~tp~n~tp~n", [Class, Reason, Stack]),
                halt(1)
        end
    end).

%% A program made by kylix build --start: it ends if the application does.
-spec start([atom()]) -> ok.
start([App]) ->
    case application:ensure_all_started(App, permanent) of
        {ok, _} -> ok;
        {error, Reason} -> io:format(standard_error, "~ts did not start: ~tp~n", [App, Reason]), halt(1)
    end.

%% Where the VM starts a process whose initial function is a BIF or undefined.
-spec apply(module(), atom(), [Arg]) -> Result when Arg :: term(), Result :: term().
apply(M, F, Args) -> erlang:apply(M, F, Args).
