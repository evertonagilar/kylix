%% Programs started by a plan: a list of calls to the Linux kernel that a new process makes before
%% it becomes the program. This is how a program gets its own view of the system: another root,
%% namespaces, limits, fewer rights. The VM only makes the calls; which ones is decided here.
%%
%%     P = kylix_plan:open([
%%         kylix_plan:call(unshare, [NewUts]),
%%         fork,                                       the rest is done by a child
%%         kylix_plan:call(sethostname, [~"box", 3]),
%%         kylix_plan:exec(~"/bin/sh", [~"-c", ~"hostname"], [])
%%     ], [binary, exit_status]).
%%
%% P is a port like the ones of open_port/2. A call that fails ends the plan, and open/2 raises
%% {plan, What, Errno}, where What is the name of the call and its arguments.
%% docs/PLANO.md has the rest.
-module(kylix_plan).

-export([open/2, end_of_input/1, window/3, more/2, run/1, replace/1, call/2, attempt/2, named/2, exec/3, default_signals/0, write/2, file/3, strings/1]).
-export_type([plan/0, step/0, step_name/0, argument/0, option/0]).

%% With a tuple, the names of many steps of the same kind: {tree, 1}
-type step_name() :: atom() | reference() | binary() | integer() | {atom(), atom() | binary() | integer()}.
-type argument() :: integer() | binary() | {result, step_name()} | {struct, [binary() | {at, binary()}]}.
-type ready_arg() :: integer() | binary() | {result, pos_integer()} | {struct, [binary() | {at, binary()}]}.
-type step() :: fork | {call | attempt, atom(), [argument()]} | {named, step_name(), step()}.
-type plan() :: [step() | plan()].
%% stderr      the error output comes apart, as {P, {stderr, Binary}}
%% {pty, File}  the program gets a terminal, made by this ptmx, usually /dev/ptmx
%% {active, N}  only N messages come, and then as many as more/2 says. A program that has more to say waits
-type option() :: stderr | {pty, file:name_all()} | {active, non_neg_integer()} | replace | binary | stream | exit_status | eof | in | out | stderr_to_stdout | {packet, 1 | 2 | 4} | {line, pos_integer()}.

%% --- Steps ---

%% A call that has to go well. A binary argument is the address of its bytes, and a zero follows them.
-spec call(atom(), [argument()]) -> step().
call(Name, Args) -> {call, Name, Args}.

%% A call that may fail.
-spec attempt(atom(), [argument()]) -> step().
attempt(Name, Args) -> {attempt, Name, Args}.

%% The result of the step is {result, Name} for the ones after it.
-spec named(step_name(), step()) -> step().
named(Name, Step) -> {named, Name, Step}.

%% The process becomes this program. It gets the arguments and the environment ("NAME=value") given here
%% and nothing else. It is the last step.
-spec exec(binary(), [binary()], [binary()]) -> step().
exec(File, Args, Env) -> call(execve, [File, strings([File | Args]), strings(Env)]).

%% What the process ignores, and what it does not take now, goes on in the program that it becomes. A shell makes what it
%% starts with & ignore Ctrl+C, and so would do every program of who was started like that.
%% Not 9 and 19, that cannot change, nor 11: the VM uses it, and it is never ignored.
-spec default_signals() -> plan().
default_signals() ->
    [call(rt_sigprocmask, [2, <<0:64>>, 0, 8]) | [call(rt_sigaction, [N, <<0:256>>, 0, 8]) || N <- lists:seq(1, 64) -- [9, 11, 19]]].

%% The list of strings of C.
-spec strings([binary()]) -> argument().
strings(L) -> {struct, [{at, B} || B <- L] ++ [<<0:64>>]}.

%% Writes to a file that exists, in one call, as the files of /proc and /sys want.
-spec write(binary(), binary()) -> plan().
write(Path, Data) -> put(Path, 8#1, 0, Data).

%% Makes a file, or replaces what it has.
-spec file(binary(), non_neg_integer(), binary()) -> plan().
file(Path, Mode, Data) -> put(Path, 8#1101, Mode, Data).

-spec put(binary(), non_neg_integer(), non_neg_integer(), binary()) -> plan().
put(Path, Flags, Mode, Data) ->
    Fd = make_ref(),
    [named(Fd, call(openat, [-100, Path, Flags bor 8#2000000, Mode])),
     call(write, [{result, Fd}, Data, byte_size(Data)]),
     call(close, [{result, Fd}])].

%% --- Starting ---

-spec open(plan(), [option()]) -> port().
open(Plan, Options) ->
    Steps = lists:flatten(Plan),
    Numbers = names(Steps, 1, #{}),
    Table = numbers(),
    Ready = [ready(Step, Table, Numbers) || Step <- Steps],
    %% The official type of open_port/2 does not have {plan, _}, that is only of Kylix.
    try apply(erlang, open_port, [{plan, Ready}, Options])
    catch error:{plan, N, Why} -> error({plan, lists:nth(N, Steps), Why})
    end.

%% The program reads the end of its input, after all that was sent, and its output still comes.
-spec end_of_input(port()) -> ok.
end_of_input(P) -> control(P, 1, []).

%% The size of the terminal, of the option pty.
-spec window(port(), Rows :: non_neg_integer(), Columns :: non_neg_integer()) -> ok.
window(P, Rows, Columns) -> control(P, 2, <<Rows:16, Columns:16>>).

%% With {active, _}: N more messages may come.
-spec more(port(), pos_integer()) -> ok.
more(P, N) -> control(P, 3, <<N:32>>).

%% Who still has messages of the program to read cannot know that it ended, so that is no error.
-spec control(port(), pos_integer(), iodata()) -> ok.
control(P, What, Data) ->
    try erlang:port_control(P, What, Data) of _ -> ok
    catch error:badarg -> erlang:port_info(P, id) === undefined orelse error(badarg), ok
    end.

%% Does the plan and waits for its end, for the ones that do not become a program that stays.
-spec run(plan()) -> {non_neg_integer(), Output :: binary()}.
run(Plan) ->
    Port = open(Plan, [binary, exit_status, stderr_to_stdout]),
    (fun Loop(Out) ->
        receive
            {Port, {data, Data}} -> Loop([Out | Data]);
            {Port, {exit_status, Code}} -> {Code, iolist_to_binary(Out)}
        end
    end)([]).

%% The plan takes the place of this VM: it is the same process, with the same terminal, and the last step
%% is the program that it becomes. Nothing of this VM ends in order, so call it before anything starts.
%% A step that fails is told in the error output, and the process ends with 127.
-spec replace(plan()) -> no_return().
replace(Plan) -> open(Plan, [replace]), error(replaced).

-spec names([step()], pos_integer(), #{step_name() => pos_integer()}) -> #{step_name() => pos_integer()}.
names([], _, Acc) -> Acc;
names([{named, Name, _} | Rest], N, Acc) -> names(Rest, N + 1, Acc#{Name => N});
names([_ | Rest], N, Acc) -> names(Rest, N + 1, Acc).

-spec ready(step(), #{atom() => non_neg_integer()}, #{step_name() => pos_integer()}) ->
    fork | {syscall | 'try', non_neg_integer(), [ready_arg()]}.
ready(fork, _, _) -> fork;
ready({named, _, Step}, Table, Names) -> ready(Step, Table, Names);
ready({Kind, Name, Args}, Table, Names) ->
    {Kind === call ? syscall : 'try', maps:get(Name, Table), [argument(A, Names) || A <- Args]}.

-spec argument(argument(), #{step_name() => pos_integer()}) -> ready_arg().
argument({result, Name}, Names) -> {result, maps:get(Name, Names)};
argument(A, _) -> A.

%% The numbers of the calls, that are not the same in all the processors.
-spec numbers() -> #{atom() => non_neg_integer()}.
numbers() ->
    Column = case erlang:system_info(system_architecture) of
        [$x, $8, $6, $_, $6, $4 | _] -> 2;
        [$a, $a, $r, $c, $h, $6, $4 | _] -> 3
    end,
    #{element(1, Row) => element(Column, Row) || Row <- [
        {read, 0, 63}, {write, 1, 64}, {close, 3, 57}, {openat, 257, 56}, {dup3, 292, 24}, {fcntl, 72, 25}, {ioctl, 16, 29},
        {chdir, 80, 49}, {fchdir, 81, 50}, {chroot, 161, 51}, {pivot_root, 155, 41}, {mount, 165, 40}, {umount2, 166, 39},
        {mkdirat, 258, 34}, {mknodat, 259, 33}, {symlinkat, 266, 36}, {unlinkat, 263, 35}, {fchmodat, 268, 53}, {fchownat, 260, 54}, {umask, 95, 166}, {lsetxattr, 189, 6}, {utimensat, 280, 88},
        {unshare, 272, 97}, {setns, 308, 268}, {sethostname, 170, 161}, {setsid, 112, 157}, {prctl, 157, 167}, {prlimit64, 302, 261},
        {capset, 126, 91}, {setgroups, 116, 159}, {setresgid, 119, 149}, {setresuid, 117, 147}, {seccomp, 317, 277},
        {socket, 41, 198}, {bind, 49, 200}, {listen, 50, 201}, {connect, 42, 203}, {sendto, 44, 206}, {recvfrom, 45, 207}, {setsockopt, 54, 208},
        {kill, 62, 129}, {rt_sigaction, 13, 134}, {rt_sigprocmask, 14, 135}, {open_tree, 428, 428}, {move_mount, 429, 429}, {fsopen, 430, 430}, {fsconfig, 431, 431}, {fsmount, 432, 432}, {mount_setattr, 442, 442}, {pidfd_open, 434, 434}, {pidfd_getfd, 438, 438}, {pidfd_send_signal, 424, 424},
        {nanosleep, 35, 101}, {wait4, 61, 260}, {execve, 59, 221}]}.
