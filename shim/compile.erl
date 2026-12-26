%%%-------------------------------------------------------------------
%%% Drop-in OTP `compile` module shim backed 100% by Kylix Stage 2.
%%% Placed ahead of OTP's lib/compiler via ERL_AFLAGS so rebar3, erlc,
%%% erlang.mk, mix, and qlc_pt compile exclusively with Kylix.
%%%-------------------------------------------------------------------
-module(compile).
-export([file/1, file/2, noenv_file/2, forms/1, forms/2, noenv_forms/2,
         env_compiler_options/0, format_error/1, output_generated/1,
         options/0, iofile/1]).

file(File) ->
    file(File, [report_errors, report_warnings]).

file(File, Opts) when is_list(Opts) ->
    noenv_file(File, Opts ++ env_compiler_options());
file(File, Opt) ->
    file(File, [Opt]).

noenv_file(File, Opts) ->
    kylix_beam:erl_file(File, Opts).

forms(Forms) ->
    forms(Forms, [report_errors, report_warnings]).

forms(Forms, Opts) when is_list(Opts) ->
    noenv_forms(Forms, Opts ++ env_compiler_options());
forms(Forms, Opt) ->
    forms(Forms, [Opt]).

noenv_forms(Forms, Opts) ->
    kylix_beam:erl_forms(Forms, Opts).

env_compiler_options() ->
    case os:getenv("ERL_COMPILER_OPTIONS") of
        false -> [];
        "" -> [];
        Text ->
            %% As the official one: a term, and one that is wrong only gives a warning.
            try {ok, Tokens, _} = erl_scan:string(Text ++ "."), {ok, Term} = erl_parse:parse_term(Tokens), if is_list(Term) -> Term; true -> [Term] end
            catch _:_ -> io:format("Ignoring bad term in ERL_COMPILER_OPTIONS~n", []), []
            end
    end.

format_error(Reason) ->
    kylix_beam:format_error(Reason).

output_generated(Opts) when is_list(Opts) ->
    not lists:any(fun(O) ->
        O =:= strong_validation orelse O =:= 'P' orelse O =:= 'E' orelse O =:= 'S'
    end, Opts);
output_generated(_) -> true.

options() ->
    io:format("Kylix drop-in Erlang/OTP 29 compiler~n"),
    ok.

iofile(File) when is_atom(File) ->
    iofile(atom_to_list(File));
iofile(File) when is_list(File) ->
    {filename:dirname(File), filename:basename(File)}.
