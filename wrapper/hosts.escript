#!/usr/bin/env escript
%% hosts.escript <file> on <domain> <ip> | off | show
%% Points a domain to an address in a hosts file. Lines that already name the domain are kept as
%% comments, and "off" brings them back.
-mode(compile).
-define(MARK, <<"# kylix">>).       % ends the lines written here
-define(OLD, "#kylix-off# ").       % starts the lines put aside

main([File, "on", Domain, Ip]) ->
    valid(Domain) andalso valid(Ip) orelse fail("domain or address not valid"),
    change(File, fun(Lines) -> add(Lines, list_to_binary(Domain), list_to_binary(Ip)) end);
main([File, "off"]) ->
    change(File, fun(Lines) -> Lines end);
main([File, "show"]) ->
    show(File);
main(_) ->
    fail("usage: hosts.escript <file> on <domain> <ip> | off | show").

valid(S) ->
    re:run(S, "^[A-Za-z0-9.:-]+$", [{capture,none}, dollar_endonly]) =:= match.

%% Always from the original lines, so that running it again gives the same.
change(File, Fun) ->
    {ok,Bin} = file:read_file(File),
    Lines = binary:split(Bin, <<"\n">>, [global]),
    case iolist_to_binary(lists:join("\n", Fun(lists:flatmap(fun restore/1, Lines)))) of
        Bin ->
            io:format("~ts: nothing to change~n", [File]);
        <<>> ->
            fail("empty result, " ++ File ++ " not changed");
        New ->
            Backup = File ++ ".kylix-backup",
            write(Backup, Bin),
            %% In place: the file keeps its owner and mode, and containers that mount it see the change.
            write(File, New),
            io:format("~ts changed (copy of the previous one: ~ts)~n", [File, Backup]),
            show(File)
    end.

write(File, Bin) ->
    case file:write_file(File, Bin) of
        ok -> ok;
        {error,Reason} -> fail(File ++ ": " ++ file:format_error(Reason))
    end.

restore(<<?OLD, Line/binary>>) -> [Line];
restore(Line) ->
    case binary:longest_common_suffix([Line, ?MARK]) =:= byte_size(?MARK) of
        true -> [];
        false -> [Line]
    end.

add(Lines, Domain, Ip) ->
    {Text,End} = case lists:reverse(Lines) of
        [<<>> | Rest] -> {lists:reverse(Rest), [<<>>]};
        _ -> {Lines, []}
    end,
    lists:flatmap(fun(L) -> put_aside(L, Domain) end, Text) ++ [entry(Ip, [Domain]) | End].

put_aside(Line, Domain) ->
    [Fields | _] = binary:split(Line, <<"#">>),
    case string:lexemes(Fields, " \t\r") of
        [Address | Names] ->
            case {lists:member(Domain, Names), [N || N <- Names, N =/= Domain]} of
                {false,_} -> [Line];
                {true,[]} -> [[?OLD, Line]];
                {true,Others} -> [[?OLD, Line], entry(Address, Others)]
            end;
        [] -> [Line]
    end.

entry(Address, Names) ->
    lists:join(" ", [Address | Names] ++ [?MARK]).

show(File) ->
    {ok,Bin} = file:read_file(File),
    Lines = lists:enumerate(binary:split(Bin, <<"\n">>, [global])),
    case [[integer_to_list(N), ":", L, "\n"] || {N,L} <- Lines, binary:match(L, <<"kylix">>) =/= nomatch] of
        [] -> io:format("nothing of kylix in ~ts~n", [File]);
        Found -> io:put_chars(Found)
    end.

-spec fail(string()) -> no_return().
fail(Text) ->
    io:format(standard_error, "hosts: ~ts~n", [Text]),
    halt(2).
