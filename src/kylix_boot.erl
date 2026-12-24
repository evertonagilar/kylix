%% The Erlang code of the VM itself. Everything else comes from OTP.
-module(kylix_boot).
-export([main/0, apply/3]).
-compile({no_auto_import,[apply/3]}).

%% The -main option: run a program and stop, with its error in stderr. In a process of its own:
%% the one of init that calls this traps exits.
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

%% Where the VM starts a process whose initial function is a BIF or undefined.
apply(M, F, Args) -> erlang:apply(M, F, Args).
