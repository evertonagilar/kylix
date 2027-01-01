%% A directory, LDAP or Active Directory, as a source of who the people are (kauth#6): it finds a person, checks the password by
%% the directory itself, and reads the groups. It only reads. The protocol and the TLS are of eldap and ssl, of OTP.
%%
%%     {ok, Dir} = kylix_ldap:open(#{url => "ldaps://ldap.example.com", base_dn => "dc=example,dc=com", bind_dn => "cn=reader,dc=example,dc=com", bind_password => Secret}),
%%     {ok, #{id := Id, groups := Groups}} = kylix_ldap:authenticate(Dir, "ana", Password).
%%
%% What the person types is a value of the protocol, and never a part of a filter or of a DN that is put together here. The id is
%% the one that the directory never changes; the name and the DN change.
-module(kylix_ldap).
-include_lib("eldap/include/eldap.hrl").
-export([names/0, open/1, status/1, authenticate/3, find/2, canonical_dn/1]).
-export_type([directory/0, entry/0, fault/0]).

%% groups: the DN of each one, as canonical_dn/1 writes it, and of the ones that have these
-type entry() :: #{id := binary(), dn := binary(), username := binary(), name := binary(), enabled := boolean(), groups := [binary()]}.
-type directory() :: #{
    host := charlist(), port := inet:port_number(), tls := ldaps | start_tls | none, tls_options := [ssl:tls_client_option()],
    base := charlist(), group_base := charlist(), bind := {Dn :: charlist(), Password :: charlist()},
    login := charlist(), id := charlist(), name := charlist(), member := charlist(), class := charlist(),
    timeout := pos_integer(), busy := atomics:atomics_ref()
}.
%% invalid_credentials: the person is not there, is disabled, or the password is another one. unavailable: nothing is known.
-enum fault { invalid_credentials, not_found, unavailable }.
-type found() :: #{dn := charlist(), values := #{charlist() => [charlist()]}}.

-define(NAMES, [url, start_tls, base_dn, group_base_dn, bind_dn, bind_password, cacertfile, login_attribute, id_attribute, name_attribute, member_attribute, object_class, timeout]).
%% How many requests at the same time. The others are told that there is no answer now.
-define(MAX_BUSY, 16).
%% Groups inside of groups: how deep, and how many in all
-define(MAX_DEPTH, 8).
-define(MAX_GROUPS, 500).

-spec names() -> [atom()].
names() -> ?NAMES.

%% The options are checked here, and nothing is connected: a directory that does not answer now may answer later.
-spec open(#{atom() => kylix_security:sec_val()}) -> {ok, directory()} | {error, {atom(), binary()}}.
open(Given) ->
    Text = fun(Name, Default) ->
        case maps:get(Name, Given, Default) of
            T when is_binary(T), T =/= "" -> {ok, binary_to_list(T)};
            none -> {error, {missing_option, atom_to_binary(Name)}};
            _ -> {error, {invalid_option, atom_to_binary(Name)}}
        end
    end,
    Timeout = maps:get(timeout, Given, 5000),
    StartTls = maps:get(start_tls, Given, false),
    maybe
        [] ?= maps:keys(maps:without(?NAMES, Given)),
        {ok, Url} ?= Text(url, none),
        {ok, {Host, Port, Tls}} ?= place(Url, StartTls),
        {ok, Base} ?= Text(base_dn, none),
        {ok, GroupBase} ?= Text(group_base_dn, list_to_binary(Base)),
        {ok, BindDn} ?= Text(bind_dn, none),
        {ok, BindPassword} ?= Text(bind_password, none),
        {ok, Login} ?= Text(login_attribute, "uid"),
        {ok, Id} ?= Text(id_attribute, "entryUUID"),
        {ok, Name} ?= Text(name_attribute, "cn"),
        {ok, Member} ?= Text(member_attribute, "member"),
        {ok, Class} ?= Text(object_class, "person"),
        [] ?= [{invalid_option, What} || {What, Dn} <- [{"base_dn", Base}, {"group_base_dn", GroupBase}, {"bind_dn", BindDn}], canonical_dn(list_to_binary(Dn)) === error],
        true ?= (is_integer(Timeout) andalso Timeout > 0) orelse {error, {invalid_option, "timeout"}},
        {ok, TlsOptions} ?= tls_options(Tls, maps:get(cacertfile, Given, none)),
        {ok, #{host => Host, port => Port, tls => Tls, tls_options => TlsOptions, base => Base, group_base => GroupBase, bind => {BindDn, BindPassword},
            login => Login, id => Id, name => Name, member => Member, class => Class, timeout => Timeout, busy => atomics:new(1, [])}}
    else
        [Unknown | _] when is_atom(Unknown) -> {error, {unknown_option, atom_to_binary(Unknown)}};
        [Wrong | _] -> {error, Wrong};
        {error, _} = Error -> Error
    end.

%% Without TLS the passwords of everybody are on the network: only in this same machine, for a test.
-spec place(charlist(), kylix_security:sec_val()) -> {ok, {charlist(), inet:port_number(), ldaps | start_tls | none}} | {error, {atom(), binary()}}.
place(Url, StartTls) ->
    case uri_string:parse(list_to_binary(Url)) of
        #{scheme := Scheme, host := Host, path := Path} = Parts when Host =/= "", Path === "" orelse Path === "/", not is_map_key(userinfo, Parts), not is_map_key(query, Parts) ->
            Name = binary_to_list(Host),
            case {Scheme, StartTls} of
                {"ldaps", false} -> {ok, {Name, maps:get(port, Parts, 636), ldaps}};
                {"ldap", true} -> {ok, {Name, maps:get(port, Parts, 389), start_tls}};
                {"ldap", false} when Host === "127.0.0.1"; Host === "localhost" -> {ok, {Name, maps:get(port, Parts, 389), none}};
                {"ldap", false} -> {error, {insecure_option, "url"}};
                _ -> {error, {invalid_option, is_boolean(StartTls) ? "url" : "start_tls"}}
            end;
        _ -> {error, {invalid_option, "url"}}
    end.

-spec tls_options(ldaps | start_tls | none, kylix_security:sec_val()) -> {ok, [ssl:tls_client_option()]} | {error, {atom(), binary()}}.
tls_options(none, _) -> {ok, []};
tls_options(_, File) ->
    {ok, _} = application:ensure_all_started(ssl),
    Check = [{verify, verify_peer}, {depth, 10}, {versions, ['tlsv1.2', 'tlsv1.3']}, {customize_hostname_check, [{match_fun, public_key:pkix_verify_hostname_match_fun(https)}]}],
    case File of
        none -> try {ok, [{cacerts, public_key:cacerts_get()} | Check]} catch error:_ -> {error, {missing_option, "cacertfile"}} end;
        _ when is_binary(File) -> filelib:is_regular(File) ? {ok, [{cacertfile, binary_to_list(File)} | Check]} : {error, {invalid_option, "cacertfile"}};
        _ -> {error, {invalid_option, "cacertfile"}}
    end.

%% If it answers, and takes the credential of the program.
-spec status(directory()) -> ok | {error, fault()}.
status(Dir) -> case asked(Dir, fun(_) -> {ok, none} end) of {ok, _} -> ok; {error, Why} -> {error, Why} end.

%% ------------------------------------------------------------------
%% People
%% ------------------------------------------------------------------

%% The password goes only to the directory, as of the one person that has this name.
-spec authenticate(directory(), Login :: binary(), Password :: binary()) -> {ok, entry()} | {error, fault()}.
%% An empty password is a bind without a name (RFC 4513, 5.1.2): the directory would say yes.
authenticate(_, _, "") -> {error, invalid_credentials};
authenticate(#{login := Attribute} = Dir, Login, Password) ->
    Done = asked(Dir, fun(Connection) ->
        maybe
            {ok, Found} ?= one(Dir, Connection, Attribute, binary_to_list(Login)),
            {ok, Entry} ?= entry(Dir, Connection, Found),
            ok ?= by_password(Dir, Found.dn, Password),
            true ?= Entry.enabled,
            {ok, Entry}
        else
            {error, not_found} ->
                %% As much work as for somebody who is there
                _ = by_password(Dir, ~s"uid=" ++ binary_to_list(binary:encode_hex(crypto:strong_rand_bytes(8))) ++ ~s"," ++ Dir.base, Password),
                {error, invalid_credentials};
            false -> {error, invalid_credentials};
            {error, _} = Error -> Error
        end
    end),
    case Done of {error, not_found} -> {error, invalid_credentials}; _ -> Done end.

%% How the person is now, by the id.
-spec find(directory(), Id :: binary()) -> {ok, entry()} | {error, fault()}.
find(#{id := Attribute} = Dir, Id) ->
    Value = case Id of
        <<"hex:", Hex/binary>> -> try binary_to_list(binary:decode_hex(Hex)) catch error:_ -> "" end;
        _ -> binary_to_list(Id)
    end,
    asked(Dir, fun(Connection) ->
        maybe
            {ok, Found} ?= one(Dir, Connection, Attribute, Value),
            entry(Dir, Connection, Found)
        end
    end).

%% In a connection of its own: the other one goes on as the program.
-spec by_password(directory(), Dn :: charlist(), Password :: binary()) -> ok | {error, fault()}.
by_password(Dir, Dn, Password) -> with_connection(Dir, {Dn, binary_to_list(Password)}, fun(_) -> ok end, invalid_credentials).

%% Two with the same name, or the same id, are nobody: a directory that is so has to be put right.
-spec one(directory(), eldap:handle(), charlist(), charlist()) -> {ok, found()} | {error, fault()}.
one(_, _, _, []) -> {error, not_found};
one(#{base := Base, class := Class, login := Login, id := Id, name := Name} = Dir, Connection, Attribute, Value) ->
    Filter = eldap:'and'([eldap:equalityMatch(~s"objectClass", Class), eldap:equalityMatch(Attribute, Value)]),
    case search(Dir, Connection, Base, Filter, [Login, Id, Name, ~s"userAccountControl", ~s"pwdAccountLockedTime"], 2) of
        {ok, [Found]} -> {ok, Found};
        {ok, []} -> {error, not_found};
        {ok, _} -> logger:error("kylix_ldap: more than one entry has the same ~ts", [Attribute]), {error, unavailable};
        {error, _} -> {error, unavailable}
    end.

-spec entry(directory(), eldap:handle(), found()) -> {ok, entry()} | {error, fault()}.
entry(#{login := Login, id := IdName, name := Name} = Dir, Connection, #{dn := Dn, values := Values}) ->
    case {valued(Login, Values), valued(IdName, Values)} of
        {[Username | _], [Id]} ->
            maybe
                {ok, Groups} ?= groups(Dir, Connection, [Dn], #{}, 0),
                Shown = case valued(Name, Values) of [N | _] -> N; [] -> Username end,
                {ok, #{id => id(Id), dn => list_to_binary(Dn), username => list_to_binary(Username), name => list_to_binary(Shown), enabled => is_enabled(Values), groups => Groups}}
            end;
        _ -> logger:error("kylix_ldap: an entry has no ~ts, or more than one ~ts", [Login, IdName]), {error, unavailable}
    end.

%% The names of the attributes have no case.
-spec valued(charlist(), #{charlist() => [charlist()]}) -> [charlist()].
valued(Name, Values) -> maps:get(string:lowercase(Name), Values, []).

%% objectGUID of Active Directory is not a text.
-spec id(charlist()) -> binary().
id(Value) -> lists:all(C -> C > 32 andalso C < 127, Value) ? list_to_binary(Value) : <<"hex:", (binary:encode_hex(list_to_binary(Value), lowercase))/binary>>.

%% ACCOUNTDISABLE of Active Directory, and the lock without an end of the policy of passwords of OpenLDAP
-spec is_enabled(#{charlist() => [charlist()]}) -> boolean().
is_enabled(Values) ->
    Closed = case valued(~s"userAccountControl", Values) of [Flags | _] -> case string:to_integer(Flags) of {N, _} when is_integer(N) -> N band 2 =/= 0; _ -> true end; [] -> false end,
    not Closed andalso valued(~s"pwdAccountLockedTime", Values) =/= [~s"000001010000Z"].

%% ------------------------------------------------------------------
%% Groups
%% ------------------------------------------------------------------

%% Who is a member of what, and of what has that. A circle ends by itself; too many of them are an error, and not a part of them.
-spec groups(directory(), eldap:handle(), [charlist()], #{binary() => true}, non_neg_integer()) -> {ok, [binary()]} | {error, fault()}.
groups(_, _, [], Seen, _) -> {ok, lists:sort(maps:keys(Seen))};
groups(_, _, _, Seen, Depth) when Depth >= ?MAX_DEPTH; map_size(Seen) > ?MAX_GROUPS -> logger:error("kylix_ldap: too many groups inside of groups", []), {error, unavailable};
groups(#{group_base := Base, member := Member} = Dir, Connection, Of, Seen, Depth) ->
    Filter = eldap:'or'([eldap:equalityMatch(Member, Dn) || Dn <- Of]),
    case search(Dir, Connection, Base, Filter, [~s"1.1"], ?MAX_GROUPS) of
        {ok, Found} ->
            New = maps:from_list([{Key, Dn} || #{dn := Dn} <- Found, {ok, Key} <- [canonical_dn(list_to_binary(Dn))], not is_map_key(Key, Seen)]),
            groups(Dir, Connection, maps:values(New), maps:merge(Seen, maps:map((_, _) -> true, New)), Depth + 1);
        {error, _} -> {error, unavailable}
    end.

%% The same DN is always the same text: in small letters, and without the spaces that do not matter.
-spec canonical_dn(binary()) -> {ok, binary()} | error.
canonical_dn("") -> error;
canonical_dn(Dn) ->
    %% A space after a comma is how people write it, and eldap does not take it.
    try eldap:parse_dn(binary_to_list(iolist_to_binary(re:replace(Dn, "(?<!\\\\)([,+]) +", "\\1", [global])))) of
        {ok, Parts} -> {ok, string:lowercase(iolist_to_binary(lists:join(",", [lists:join("+", lists:sort([[string:trim(K), "=", string:trim(V)] || {attribute_type_and_value, K, V} <- Part])) || Part <- Parts])))};
        _ -> error
    catch _:_ -> error
    end.

%% ------------------------------------------------------------------
%% The directory
%% ------------------------------------------------------------------

%% A part of the answer is not an answer, and an address of another server is not followed.
-spec search(directory(), eldap:handle(), charlist(), eldap:filter(), [charlist()], pos_integer()) -> {ok, [found()]} | {error, unavailable}.
search(#{timeout := Timeout}, Connection, Base, Filter, Attributes, Limit) ->
    case eldap:search(Connection, [{base, Base}, {filter, Filter}, {scope, eldap:wholeSubtree()}, {attributes, Attributes}, {size_limit, Limit}, {timeout, max(1, Timeout div 1000)}]) of
        {ok, #eldap_search_result{entries = Entries}} ->
            {ok, [#{dn => Dn, values => #{string:lowercase(K) => Vs || {K, Vs} <- Given}} || #eldap_entry{object_name = Dn, attributes = Given} <- Entries]};
        %% Two are enough to know that it is not one.
        {error, sizeLimitExceeded} when Limit === 2 -> {ok, [#{dn => "", values => #{}}, #{dn => "", values => #{}}]};
        {error, noSuchObject} -> {ok, []};
        {ok, {referral, _}} -> failed("search", referral);
        {error, Why} -> failed("search", Why)
    end.

%% The name of what went wrong, and never what was sent.
-spec failed(binary(), Why) -> {error, unavailable} when Why :: atom() | tuple() | charlist().
failed(What, Why) ->
    logger:warning("kylix_ldap: ~ts: ~ts", [What, is_atom(Why) ? atom_to_binary(Why) : "the connection failed"]),
    {error, unavailable}.

%% In a process of its own, that ends with the time: eldap belongs to who opens it.
-spec asked(directory(), fun((eldap:handle()) -> {ok, T} | {error, fault()})) -> {ok, T} | {error, fault()}.
asked(#{busy := Busy, timeout := Timeout, bind := Bind} = Dir, Work) ->
    try atomics:add_get(Busy, 1, 1) =< ?MAX_BUSY of
        false -> failed("there are too many requests", busy);
        true ->
            {Pid, Ref} = spawn_monitor(fun() -> exit({answer, with_connection(Dir, Bind, Work, unavailable)}) end),
            receive
                {'DOWN', Ref, process, Pid, {answer, Answer}} -> Answer;
                {'DOWN', Ref, process, Pid, _} -> failed("the request ended", crashed)
            after Timeout * 2 ->
                exit(Pid, kill),
                receive {'DOWN', Ref, process, Pid, _} -> ok end,
                failed("the request", timeout)
            end
    after atomics:sub(Busy, 1, 1)
    end.

-spec with_connection(directory(), {charlist(), charlist()}, fun((eldap:handle()) -> T), Refused :: fault()) -> T | {error, fault()}.
with_connection(#{host := Host, port := Port, tls := Tls, tls_options := TlsOptions, timeout := Timeout}, {Dn, Password}, Work, Refused) ->
    Options = [{port, Port}, {timeout, Timeout} | (Tls === ldaps ? [{ssl, true}, {sslopts, TlsOptions}] : [])],
    maybe
        {ok, Connection} ?= eldap:open([Host], Options),
        try
            maybe
                ok ?= Tls === start_tls ? eldap:start_tls(Connection, TlsOptions, Timeout) : ok,
                ok ?= eldap:simple_bind(Connection, Dn, Password),
                Work(Connection)
            else
                {error, Why} when Refused === invalid_credentials, Why =:= invalidCredentials orelse Why =:= noSuchObject orelse Why =:= inappropriateAuthentication orelse Why =:= invalidDNSyntax
                    orelse Why =:= unwillingToPerform -> {error, invalid_credentials};
                {error, Why1} -> failed("bind", Why1);
                _ -> failed("bind", referral)
            end
        after eldap:close(Connection)
        end
    else
        {error, _} -> failed("connect", no_connection)
    end.
