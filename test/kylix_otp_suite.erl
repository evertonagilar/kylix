%% Each isolated case gets two fresh runtime instances with independent scratch directories.
%% Kylix starts them (main), and the official VM compares the results (report), so that a
%% defect of Kylix cannot hide itself. Raw application or environment data is never printed.
-module(kylix_otp_suite).
-export([main/1, oracle/0, report/0]).
-define(ROOT, "/kylix/build").
-define(WORKERS, 12).

main(_) ->
    {ok,Bin} = file:read_file("exports.etf"),
    case lists:any(fun({M,_,_}) -> selected(M) end, binary_to_term(Bin)) of
        true -> ok;
        false ->
            io:format(standard_error, "Unknown OTP_MODULE~n", []),
            halt(1)
    end,
    Ids = [integer_to_list(N) || {N,_} <- calls()],
    Workers = [spawn_monitor(fun worker/0) || _ <- lists:seq(1, ?WORKERS)],
    serve(Ids, length(Workers)),
    Report = open_port({spawn_executable,os:find_executable("erl", path())}, [binary, exit_status, {env,env()},
        {args,["+S","2","-noshell","-pa",?ROOT "/oracle","-s","kylix_otp_suite","report"]}]),
    halt(copy(Report)).

%% A VM puts its own programs first in the PATH, so "erl" would be Kylix again.
path() ->
    lists:append(lists:join(":", [D || D <- string:lexemes(os:getenv("PATH"), ":"), not lists:prefix(?ROOT, D)])).

env() ->
    [{"PATH",path()} | [{V,false} || V <- ["ROOTDIR","BINDIR","EMU","PROGNAME"]]].

official() ->
    false = lists:prefix(?ROOT, code:root_dir()).

%% One case at a time to each worker that asks.
serve(_, 0) -> ok;
serve(Ids, Running) ->
    receive
        {next,Pid} when Ids =:= [] -> Pid ! stop, serve([], Running);
        {next,Pid} -> Pid ! {run,hd(Ids)}, serve(tl(Ids), Running);
        {'DOWN',_,process,_,normal} -> serve(Ids, Running - 1);
        {'DOWN',_,process,_,Reason} -> error({worker,Reason})
    end.

worker() ->
    {parent,Coordinator} = process_info(self(), parent),
    worker(Coordinator).

worker(Coordinator) ->
    Coordinator ! {next,self()},
    receive
        stop -> ok;
        {run,Id} ->
            Out = "/tmp/" ++ Id,
            ok = file:make_dir(Out),
            run(Out, "otp", Id, ["erl","+S","1:1","+A","1","+SDio","1","+SDcpu","1","-noshell",
                                 "-pa",?ROOT "/oracle","-s","kylix_otp_suite","oracle","-extra"]),
            run(Out, "vm", Id, [?ROOT "/kylix_vm","-pa",?ROOT,"-main","kylix_otp_probe"]),
            worker(Coordinator)
    end.

%% Both sides see the same path, renamed when they end.
run(Out, Side, Id, Command) ->
    Work = Out ++ "/work",
    ok = file:make_dir(Work),
    ok = file:write_file(Work ++ "/sample.txt", "fixture.\n"),
    ok = file:make_dir(Work ++ "/empty"),
    %% The shell is only for the redirections, which ports do not have.
    Port = open_port({spawn_executable,"/bin/sh"}, [exit_status, {cd,Work}, {env,env()},
        {args,["-c","exec timeout -k 1s 3s \"$@\" </dev/null >/dev/null 2>&1","sh"
               | Command ++ [?ROOT "/vectors/" ++ Id, Out ++ "/" ++ Side ++ ".etf"]]}]),
    Status = receive {Port,{exit_status,S}} -> S end,
    ok = file:rename(Work, Out ++ "/" ++ Side),
    ok = file:write_file(Out ++ "/" ++ Side ++ ".exit", integer_to_list(Status)).

copy(Port) ->
    receive
        {Port,{data,Data}} -> io:put_chars(Data), copy(Port);
        {Port,{exit_status,Status}} -> Status
    end.

oracle() ->
    official(),
    [Input,Output] = init:get_plain_arguments(),
    kylix_otp_probe:main([Input,Output]),
    halt(0).

selected(M) ->
    case os:getenv("OTP_MODULE", "") of
        "" -> true;
        Name -> atom_to_list(M) =:= Name
    end.

calls() ->
    {ok,Bin} = file:read_file("isolated.etf"),
    [{N,Call} || {N,{M,_,_}=Call} <- lists:enumerate(binary_to_term(Bin)), selected(M)].

report() ->
    official(),
    {ok,Base} = file:read_file("coverage.tsv"),
    Outcomes = lists:foldl(fun({N,{M,F,Args}},Acc) ->
        Key = {M,F,length(Args)},
        Expected = result(N,"otp"),
        Actual = result(N,"vm"),
        Outcome = {compare(Expected,Actual),summary(Expected),summary(Actual),integer_to_list(N)},
        maps:update_with(Key,fun(Old) -> combine(Old,Outcome) end,Outcome,Acc)
    end,#{},calls()),
    [Header|Rows] = binary:split(Base,<<"\n">>,[global,trim]),
    io:put_chars([Header,"\totp\tkylix\tvector\n"]),
    lists:foreach(fun(Row) ->
        [M,F,A,E,B,Initial] = binary:split(Row,<<"\t">>,[global]),
        Key = {binary_to_atom(M),binary_to_atom(F),binary_to_integer(A)},
        case selected(element(1,Key)) of
            false -> ok;
            true ->
                {Status,Otp,Vm,Id} = maps:get(Key,Outcomes,{binary_to_atom(Initial),"-","-","batch"}),
                io:put_chars([lists:join("\t",[M,F,A,E,B,atom_to_list(Status),Otp,Vm,Id]),"\n"])
        end
    end,Rows),
    halt(0).

result(N,Side) ->
    Prefix = "/tmp/" ++ integer_to_list(N) ++ "/" ++ Side,
    case file:read_file(Prefix ++ ".exit") of
        {ok,<<"0">>} ->
            case file:read_file(Prefix ++ ".etf") of
                {ok,B} -> try binary_to_term(B) catch error:_ -> invalid end;
                _ -> missing
            end;
        {ok,<<"124">>} -> timeout;
        {ok,<<"137">>} -> killed;
        _ -> crashed
    end.

summary({ok,{error,_}}) -> "error_tuple";
summary({ok,T}) when is_atom(T) -> "atom";
summary({ok,T}) when is_list(T) -> "list";
summary({ok,T}) when is_map(T) -> "map";
summary({ok,T}) when is_tuple(T) -> "tuple";
summary({ok,T}) when is_binary(T) -> "binary";
summary({ok,T}) when is_number(T) -> "number";
summary({ok,_}) -> "return";
summary(T) when is_tuple(T), element(1, T) =:= ok -> "return";
summary({fixture_error,_,_}) -> "fixture_error";
summary({Class,R}) when R =:= undef; R =:= badarg; R =:= function_clause;
                         R =:= noproc; R =:= badarith; R =:= badmatch ->
    atom_to_list(Class) ++ ":" ++ atom_to_list(R);
summary({Class,_}) -> atom_to_list(Class);
summary(Status) -> atom_to_list(Status).

compare({fixture_error,_,_},_) -> fixture_error;
compare(_,{fixture_error,_,_}) -> fixture_error;
compare(timeout,_) -> otp_timeout;
compare(_,timeout) -> vm_timeout;
compare(X,_) when is_atom(X) -> otp_incomplete;
compare(_,X) when is_atom(X) -> vm_incomplete;
compare({error,undef},_) -> otp_undef;
compare(_,{error,undef}) -> vm_undef;
compare({ok,{error,R}},{ok,{error,R}}) -> same_error;
compare({ok,V},{ok,V}) -> pass;
compare(T,T) when is_tuple(T), element(1, T) =:= ok -> pass;
compare({Class,R},{Class,R}) when Class =:= error; Class =:= exit; Class =:= throw ->
    same_exception;
compare(_,_) -> diff.

combine({pass,_,_,_},New) -> New;
combine(Old,{pass,_,_,_}) -> Old;
combine({same_exception,_,_,_},New) -> New;
combine({same_error,_,_,_},New) -> New;
combine(Other,_) -> Other.
