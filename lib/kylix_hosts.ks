%% Names that a program gives to addresses, in the /etc/hosts of the machine, so that all the other programs know them:
%%
%%     ok = kylix_hosts:put(~"klink", [{~"127.80.0.1", [~"casa.klink", ~"casa"]}]),
%%     ok = kylix_hosts:put(~"klink", []).
%%
%% Only a block with the name of its owner is written. The rest of the file is of others and stays byte by byte, and a name
%% that is already there is left out of the block: what a person wrote wins.
-module(kylix_hosts).
-export([put/2, put/3, text/3]).
-export_type([entry/0]).

-type entry() :: {Address :: binary(), Names :: [binary(), ...]}.

-spec put(Owner :: binary(), [entry()]) -> ok | {error, file:posix() | badarg | bad_entry}.
put(Owner, Entries) -> put(Owner, Entries, "/etc/hosts").

%% At once, by a new file in the place of the old one: who reads sees one of the two, whole.
-spec put(Owner :: binary(), [entry()], file:name_all()) -> ok | {error, file:posix() | badarg | bad_entry}.
put(Owner, Entries, File) ->
    maybe
        true ?= lists:all(fun is_entry/1, Entries) orelse {error, bad_entry},
        {ok, Old} ?= file:read_file(File),
        New = text(Owner, Entries, Old),
        false ?= New === Old andalso ok,
        Next = unicode:characters_to_list([File, ".", Owner]),
        ok ?= file:write_file(Next, New),
        ok ?= file:change_mode(Next, 8#644),
        file:rename(Next, File)
    end.

%% What the file would be
-spec text(Owner :: binary(), [entry()], Old :: binary()) -> binary().
text(Owner, Entries, Old) ->
    Rest = without(Owner, Old),
    Taken = [string:lowercase(N) || Line <- binary:split(Rest, "\n", [global]), [_ | Names] <- [words(hd(binary:split(Line, "#")))], N <- Names],
    Free = [{A, [N || N <- Names, not lists:member(N, Taken)]} || {A, Names} <- Entries],
    case [[A, $\s, lists:join($\s, Names), $\n] || {A, [_ | _] = Names} <- Free] of
        [] -> Rest;
        Lines -> iolist_to_binary([Rest, ends_line(Rest), first(Owner), $\n, Lines, last(Owner), $\n])
    end.

-spec first(binary()) -> binary().
first(Owner) -> ~f"# {{Owner}}: begin. This part is written by a program".

-spec last(binary()) -> binary().
last(Owner) -> ~f"# {{Owner}}: end".

-spec without(binary(), binary()) -> binary().
without(Owner, Text) ->
    case binary:split(Text, <<(first(Owner))/binary, "\n">>) of
        [Before, After] ->
            case binary:split(After, <<(last(Owner))/binary, "\n">>) of
                [_, Rest] -> <<Before/binary, Rest/binary>>;
                %% Someone took the end away: only what is surely ours goes.
                [_] -> <<Before/binary, After/binary>>
            end;
        [_] -> Text
    end.

-spec ends_line(binary()) -> binary().
ends_line("") -> "";
ends_line(Text) -> binary:last(Text) === $\n ? "" : "\n".

-spec words(binary()) -> [binary()].
words(Line) -> [W || W <- re:split(Line, "[ \t\r]+"), W !== ""].

%% Nothing here may begin another line.
-spec is_entry(T) -> boolean() when T :: term().
is_entry({Address, [_ | _] = Names}) ->
    is_binary(Address) andalso element(1, inet:parse_strict_address(binary_to_list(Address))) === ok andalso lists:all(fun is_name/1, Names);
is_entry(_) -> false.

-spec is_name(T) -> boolean() when T :: term().
is_name(N) -> is_binary(N) andalso re:run(N, "^[a-z0-9_]([a-z0-9._-]{0,251}[a-z0-9_])?$", [{capture, none}, dollar_endonly]) === match.
