%% Passwords: how they are kept, and how many are being checked at a time (#203).
%%
%% PBKDF2-HMAC-SHA256 of crypto (OpenSSL), with a salt for each password. The number of iterations is kept with the hash, so
%% that it can grow: needs_rehash says which ones are old, and who has the password in hand makes them again.
%%
%%     {ok, Gate} = kylix_password:start_link(#{workers => 2, queue => 64}),
%%     {ok, true} = kylix_password:verify(Gate, Password, Kept).
%%
%% A check is work on purpose, and anyone may ask for it: the gate lets a few run and a few wait, and says busy to the others.
%% The work runs in the process that asked for it. The gate only counts, so a process that dies leaves its place.
-module(kylix_password).
-behaviour(gen_server).
-export([start_link/1, stop/1, hash/3, verify/3, waste/3, hash/2, verify/2, needs_rehash/2, is_acceptable/2, ask/1]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2]).
-export_type([gate/0, options/0, kept/0]).

-type gate() :: pid().
%% workers: how many at a time. queue: how many wait for them.
-type options() :: #{workers := pos_integer(), queue := non_neg_integer()}.
%% pbkdf2-sha256$ITERATIONS$SALT$HASH, the last two in base64url.
-type kept() :: binary().
-type state() :: #{options := options(), running := #{reference() => pid()}, waiting := [{gen_server:from(), reference()}]}.

-define(SALT_BYTES, 16).
-define(HASH_BYTES, 32).
%% A hash that was changed by hand cannot ask for hours of work.
-define(MAX_ITERATIONS, 10000000).
%% More than this is not a password. PBKDF2 would accept it.
-define(MAX_PASSWORD, 1024).
-define(WAIT_MS, 10000).

-spec start_link(options()) -> {ok, gate()} | {error, atom()}.
start_link(Options) -> gen_server:start_link(?MODULE, Options, []).

-spec stop(gate()) -> ok.
stop(Gate) -> gen_server:stop(Gate).

%% ------------------------------------------------------------------
%% With the gate
%% ------------------------------------------------------------------

-spec hash(gate(), binary(), Iterations :: pos_integer()) -> {ok, kept()} | {error, busy}.
hash(Gate, Password, Iterations) -> through(Gate, () -> hash(Password, Iterations)).

-spec verify(gate(), binary(), kept()) -> {ok, boolean()} | {error, busy}.
verify(Gate, Password, Kept) -> through(Gate, () -> verify(Password, Kept)).

%% The same work of a verify, for the account that does not exist: the time of the answer does not say which ones do.
-spec waste(gate(), binary(), Iterations :: pos_integer()) -> ok | {error, busy}.
waste(Gate, Password, Iterations) ->
    case through(Gate, () -> derived(Password, <<0:128>>, Iterations, ?HASH_BYTES)) of
        {ok, _} -> ok;
        {error, busy} -> {error, busy}
    end.

-spec through(gate(), fun(() -> R)) -> {ok, R} | {error, busy}.
through(Gate, Work) ->
    case enter(Gate) of
        {ok, Place} ->
            defer gen_server:cast(Gate, {leave, Place}),
            {ok, Work()};
        {error, busy} -> {error, busy}
    end.

-spec enter(gate()) -> {ok, reference()} | {error, busy}.
enter(Gate) ->
    try gen_server:call(Gate, enter, ?WAIT_MS)
    catch exit:{timeout, _} ->
        %% The place that may still come is given back.
        gen_server:cast(Gate, {forget, self()}),
        {error, busy}
    end.

%% ------------------------------------------------------------------
%% Without the gate
%% ------------------------------------------------------------------

-spec hash(binary(), Iterations :: pos_integer()) -> kept().
hash(Password, Iterations) when is_binary(Password), Iterations > 0, Iterations =< ?MAX_ITERATIONS ->
    Salt = crypto:strong_rand_bytes(?SALT_BYTES),
    Hash = derived(Password, Salt, Iterations, ?HASH_BYTES),
    ~f"pbkdf2-sha256${{Iterations}}${{kylix_jwt:encode64(Salt)}}${{kylix_jwt:encode64(Hash)}}".

-spec verify(binary(), kept()) -> boolean().
verify(Password, Kept) when is_binary(Password), byte_size(Password) =< ?MAX_PASSWORD ->
    case parts(Kept) of
        {ok, Iterations, Salt, Hash} -> crypto:hash_equals(derived(Password, Salt, Iterations, byte_size(Hash)), Hash);
        error -> false
    end;
verify(_, _) -> false.

-spec needs_rehash(kept(), Iterations :: pos_integer()) -> boolean().
needs_rehash(Kept, Iterations) ->
    case parts(Kept) of
        {ok, Used, _, _} -> Used < Iterations;
        error -> true
    end.

%% Characters, and not bytes. The size is what the guide of OWASP asks for: no rules of digits and symbols.
-spec is_acceptable(binary(), Min :: pos_integer()) -> boolean().
is_acceptable(Password, Min) when is_binary(Password), byte_size(Password) =< ?MAX_PASSWORD ->
    case unicode:characters_to_list(Password) of
        Characters when is_list(Characters) -> length(Characters) >= Min;
        _ -> false
    end;
is_acceptable(_, _) -> false.

%% From the terminal, without showing it. Never from the arguments of the command, that every process of the machine can read.
-spec ask(string()) -> {ok, binary()} | {error, no_terminal}.
ask(Prompt) ->
    %% io:get_password only works when what is typed comes at once.
    case shell:start_interactive({noshell, raw}) of
        ok ->
            defer shell:start_interactive({noshell, cooked}),
            ok = io:put_chars(Prompt),
            Typed = io:get_password(),
            ok = io:nl(),
            is_list(Typed) ? {ok, unicode:characters_to_binary(Typed)} : {error, no_terminal};
        {error, _} -> {error, no_terminal}
    end.

-spec derived(binary(), binary(), pos_integer(), pos_integer()) -> binary().
derived(Password, Salt, Iterations, Size) -> crypto:pbkdf2_hmac(sha256, Password, Salt, Iterations, Size).

-spec parts(kept()) -> {ok, pos_integer(), binary(), binary()} | error.
parts(Kept) ->
    maybe
        ["pbkdf2-sha256", Count, Salt64, Hash64] ?= binary:split(Kept, "$", [global]),
        {Iterations, <<>>} ?= string:to_integer(Count),
        true ?= Iterations > 0 andalso Iterations =< ?MAX_ITERATIONS,
        {ok, Salt} ?= kylix_jwt:decode64(Salt64),
        {ok, Hash} ?= kylix_jwt:decode64(Hash64),
        true ?= byte_size(Hash) === ?HASH_BYTES,
        {ok, Iterations, Salt, Hash}
    else
        _ -> error
    end.

%% ------------------------------------------------------------------
%% The gate
%% ------------------------------------------------------------------

-spec init(options()) -> {ok, state()}.
init(Options) -> {ok, #{options => Options, running => #{}, waiting => []}}.

-spec handle_call(enter, gen_server:from(), state()) -> {reply, {ok, reference()} | {error, busy}, state()} | {noreply, state()}.
handle_call(enter, {Pid, _} = From, #{options := Options, running := Running, waiting := Waiting} = S) ->
    if
        map_size(Running) < Options.workers ->
            Place = monitor(process, Pid),
            {reply, {ok, Place}, S#{running := Running#{Place => Pid}}};
        length(Waiting) < Options.queue ->
            {noreply, S#{waiting := Waiting ++ [{From, monitor(process, Pid)}]}};
        true -> {reply, {error, busy}, S}
    end.

-spec handle_cast({leave, reference()} | {forget, pid()}, state()) -> {noreply, state()}.
handle_cast({leave, Place}, S) ->
    demonitor(Place, [flush]),
    {noreply, left([Place], S)};
handle_cast({forget, Pid}, #{running := Running, waiting := Waiting} = S) ->
    Places = [P || P := Who <- Running, Who === Pid] ++ [P || {{Who, _}, P} <- Waiting, Who === Pid],
    [demonitor(P, [flush]) || P <- Places],
    {noreply, left(Places, S)}.

-spec handle_info({'DOWN', reference(), process, pid(), Why}, state()) -> {noreply, state()} when Why :: atom() | tuple().
handle_info({'DOWN', Place, process, _, _}, S) -> {noreply, left([Place], S)};
handle_info(_, S) -> {noreply, S}.

%% Who waits is served in the order of arrival.
-spec left([reference()], state()) -> state().
left(Places, #{options := Options, running := Running, waiting := Waiting} = S) ->
    Still = maps:without(Places, Running),
    {Next, Rest} = lists:split(min(length(Waiting), Options.workers - map_size(Still)), [W || {_, P} = W <- Waiting, P not in Places]),
    [gen_server:reply(From, {ok, P}) || {From, P} <- Next],
    S#{running := maps:merge(Still, #{P => Pid || {{Pid, _}, P} <- Next}), waiting := Rest}.
