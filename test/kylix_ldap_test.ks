%% A directory (kylix_ldap), with a real OpenLDAP that `make test-ldap` starts for this test and throws away. The people are made up.
%% What there is of Active Directory here, the GUID and the flags, is only made with this OpenLDAP: no Active Directory was tested.
-module(kylix_ldap_test).
-export([certificate/1, run/3]).

-define(PEOPLE, "ou=people,dc=example,dc=test").

%% The certificate of the directory, for localhost, before it starts.
-spec certificate(Folder :: charlist()) -> no_return().
certificate(Folder) ->
    Hash = [{digest, sha256}, {key, {namedCurve, secp256r1}}],
    #{server_config := Own, client_config := Theirs} = public_key:pkix_test_data(#{
        server_chain => #{root => Hash, intermediates => [], peer => Hash ++ [{extensions, [{'Extension', {2, 5, 29, 17}, false, [{dNSName, ~s"localhost"}]}]}]},
        client_chain => #{root => Hash, intermediates => [], peer => Hash}}),
    {Kind, Key} = proplists:get_value(key, Own),
    Pem = fun(Name, Entries) -> ok = file:write_file(filename:join(Folder, Name), public_key:pem_encode(Entries)) end,
    Pem("ldap.key", [{Kind, Key, not_encrypted}]),
    Pem("ldap.crt", [{'Certificate', proplists:get_value(cert, Own), not_encrypted}]),
    Pem("ca.crt", [{'Certificate', D, not_encrypted} || D <- proplists:get_value(cacerts, Theirs)]),
    halt(0).

-spec run(Plain :: inet:port_number(), Tls :: inet:port_number(), Ca :: binary()) -> no_return().
run(Plain, Tls, Ca) ->
    {ok, _} = application:ensure_all_started(ssl),
    ok = logger:set_primary_config(level, none),
    Options = #{url => ~f"ldaps://localhost:{{Tls}}", cacertfile => Ca, base_dn => "dc=example,dc=test", bind_dn => "cn=reader,dc=example,dc=test", bind_password => "reader-of-the-test"},
    ok = up(Options, 50),
    Tests = [
        {"the options", () -> options(Options)},
        {"a password", () -> password(Options)},
        {"what is typed is only a value", () -> adversarial(Options)},
        {"groups inside of groups", () -> groups(Options)},
        {"the id stays when the name changes", () -> renamed(Options)},
        {"TLS", () -> tls(Options, Plain, Ca)},
        {"Active Directory, simulated", () -> active_directory(Options)},
        {"a directory that does not answer", () -> down(Options)}
    ],
    Failed = [N || {N, F} <- Tests, not passed(N, F)],
    io:format("ldap: ~w of ~w passed~n", [length(Tests) - length(Failed), length(Tests)]),
    halt(Failed === [] ? 0 : 1).

-spec passed(binary(), fun(() -> ok)) -> boolean().
passed(Name, F) ->
    try F() of ok -> io:format("  ok ~ts~n", [Name]), true
    catch C:R:Stack -> io:format("FAIL ~ts: ~p:~0p~n~p~n", [Name, C, R, lists:sublist(Stack, 4)]), false
    end.

-spec up(map(), non_neg_integer()) -> ok.
up(Options, N) when N > 0 -> case kylix_ldap:status(opened(Options)) of ok -> ok; {error, _} -> timer:sleep(200), up(Options, N - 1) end.

-spec opened(map()) -> kylix_ldap:directory().
opened(Options) -> {ok, Dir} = kylix_ldap:open(Options), Dir.

-spec options(map()) -> ok.
options(Options) ->
    Refused = fun(Change) -> {error, Why} = kylix_ldap:open(maps:merge(Options, Change)), Why end,
    [{missing_option, K} = begin {error, Why} = kylix_ldap:open(maps:remove(binary_to_atom(K), Options)), Why end || K <- ["url", "base_dn", "bind_dn", "bind_password"]],
    {unknown_option, "host"} = Refused(#{host => "x"}),
    {insecure_option, "url"} = Refused(#{url => "ldap://ldap.example.com"}),
    [{invalid_option, "url"} = Refused(#{url => U}) || U <- ["https://localhost", "ldaps://", "ldaps://me:x@localhost", "ldaps://localhost/dc=x", "x"]],
    {invalid_option, "url"} = Refused(#{start_tls => true}),
    {invalid_option, "start_tls"} = Refused(#{start_tls => "yes"}),
    {invalid_option, "base_dn"} = Refused(#{base_dn => "example"}),
    {invalid_option, "cacertfile"} = Refused(#{cacertfile => "/no/such/file"}),
    {invalid_option, "timeout"} = Refused(#{timeout => 0}),
    {ok, "cn=devs,ou=g+st=x,dc=a"} = kylix_ldap:canonical_dn("CN=Devs, ST=x+OU=G,dc=A"),
    {ok, "cn=a\\, b,dc=c"} = kylix_ldap:canonical_dn("CN=A\\, B, DC=c"),
    [error = kylix_ldap:canonical_dn(D) || D <- ["", "devs", "=x"]],
    ok.

-spec password(map()) -> ok.
password(Options) ->
    Dir = opened(Options),
    {ok, #{id := Id, username := "ana", name := "Ana Lima", enabled := true, dn := "uid=ana,ou=people,dc=example,dc=test"} = Ana} = kylix_ldap:authenticate(Dir, "ana", "password-of-ana"),
    36 = byte_size(Id),
    {ok, Ana} = kylix_ldap:authenticate(Dir, "ANA", "password-of-ana"),
    {ok, Ana} = kylix_ldap:find(Dir, Id),
    {ok, #{name := "Bruno Sá"}} = kylix_ldap:authenticate(Dir, "bruno", "password-of-bruno"),
    %% An empty one would be a bind of nobody, that this directory lets in.
    [{error, invalid_credentials} = kylix_ldap:authenticate(Dir, N, P) || {N, P} <- [{"ana", "x"}, {"ana", ""}, {"ana", "password-of-bruno"}, {"nobody", "x"}, {"nobody", ""}, {"", "x"}]],
    {error, not_found} = kylix_ldap:find(Dir, "00000000-0000-0000-0000-000000000000"),
    %% Two with the same name are nobody.
    {error, unavailable} = kylix_ldap:authenticate(Dir, "twin", "password-of-twin"),
    ok.

-spec adversarial(map()) -> ok.
adversarial(Options) ->
    Dir = opened(Options),
    [{error, invalid_credentials} = kylix_ldap:authenticate(Dir, N, "password-of-ana") || N <- ["*", "a*", "ana)(uid=*", "*)(objectClass=*", "ana,ou=people", "uid=ana,ou=people,dc=example,dc=test", "ana\0", "(|(uid=ana))", <<255, 254>>]],
    [{error, not_found} = kylix_ldap:find(Dir, I) || I <- ["*", "", "hex:zz", "*)(uid=ana"]],
    ok.

-spec groups(map()) -> ok.
groups(Options) ->
    Dir = opened(Options),
    Group = fun(N) -> <<"cn=", N/binary, ",ou=groups,dc=example,dc=test">> end,
    Of = [Group(N) || N <- ["admins", "circle", "devs", "engineering"]],
    {ok, #{groups := Of}} = kylix_ldap:authenticate(Dir, "ana", "password-of-ana"),
    Less = [Group("admins")],
    {ok, #{groups := Less}} = kylix_ldap:authenticate(Dir, "bruno", "password-of-bruno"),
    {ok, #{groups := []}} = kylix_ldap:authenticate(opened(Options#{group_base_dn => ?PEOPLE}), "bruno", "password-of-bruno"),
    ok.

-spec renamed(map()) -> ok.
renamed(Options) ->
    Dir = opened(Options),
    {ok, #{id := Id}} = kylix_ldap:authenticate(Dir, "bruno", "password-of-bruno"),
    Change = fun(Work) ->
        {ok, C} = eldap:open([~s"localhost"], [{port, port(Options)}, {ssl, true}, {sslopts, [{verify, verify_peer}, {cacertfile, binary_to_list(Options.cacertfile)}]}]),
        ok = eldap:simple_bind(C, ~s"cn=root,dc=example,dc=test", ~s"root-of-the-test"),
        ok = Work(C),
        eldap:close(C)
    end,
    Change(fun(C) -> eldap:modify_dn(C, ~s"uid=bruno," ++ binary_to_list(?PEOPLE), ~s"uid=bruno.sa", true, ~s"") end),
    {error, invalid_credentials} = kylix_ldap:authenticate(Dir, "bruno", "password-of-bruno"),
    {ok, #{id := Id, username := "bruno.sa"}} = kylix_ldap:authenticate(Dir, "bruno.sa", "password-of-bruno"),
    {ok, #{username := "bruno.sa"}} = kylix_ldap:find(Dir, Id),
    Change(fun(C) -> eldap:delete(C, ~s"uid=bruno.sa," ++ binary_to_list(?PEOPLE)) end),
    {error, not_found} = kylix_ldap:find(Dir, Id),
    ok.

-spec port(map()) -> inet:port_number().
port(#{url := Url}) -> #{port := Port} = uri_string:parse(Url), Port.

-spec tls(map(), inet:port_number(), binary()) -> ok.
tls(Options, Plain, Ca) ->
    Start = (maps:without([url], Options))#{url => ~f"ldap://localhost:{{Plain}}", start_tls => true},
    {ok, #{username := "ana"}} = kylix_ldap:authenticate(opened(Start), "ana", "password-of-ana"),
    {ok, _} = kylix_ldap:authenticate(opened(maps:without([start_tls, cacertfile], Start)), "ana", "password-of-ana"),
    %% Another authority, and another name. The password does not go out.
    Other = filename:join(filename:dirname(Ca), "ldap.crt"),
    [{error, unavailable} = kylix_ldap:authenticate(opened(O), "ana", "password-of-ana") || O <- [Options#{cacertfile => Other}, Start#{cacertfile => Other},
        Options#{url => ~f"ldaps://127.0.0.1:{{port(Options)}}"}, Start#{url => ~f"ldap://127.0.0.1:{{Plain}}"}, Options#{url => ~f"ldaps://localhost:{{Plain}}"}]],
    ok.

%% With other attributes, as they are called there. The ids that are not text are written in another way, and found by it.
-spec active_directory(map()) -> ok.
active_directory(Options) ->
    {ok, #{id := "hex:416e61204c696d61", username := "Lima"}} = {ok, Ana} = kylix_ldap:authenticate(opened(Options#{login_attribute => "sn", id_attribute => "CN", object_class => "inetOrgPerson"}), "lima", "password-of-ana"),
    {ok, Ana} = kylix_ldap:find(opened(Options#{login_attribute => "sn", id_attribute => "cn"}), Ana.id),
    ok.

-spec down(map()) -> ok.
down(Options) ->
    {ok, Silent} = gen_tcp:listen(0, [{ip, {127, 0, 0, 1}}]),
    {ok, Port} = inet:port(Silent),
    Since = erlang:monotonic_time(millisecond),
    {error, unavailable} = kylix_ldap:authenticate(opened(Options#{url => ~f"ldaps://localhost:{{Port}}", timeout => 300}), "ana", "password-of-ana"),
    true = erlang:monotonic_time(millisecond) - Since < 2000,
    ok = gen_tcp:close(Silent),
    {error, unavailable} = kylix_ldap:status(opened(Options#{url => ~f"ldaps://localhost:{{Port}}"})),
    {error, unavailable} = kylix_ldap:authenticate(opened(Options#{bind_password => "wrong"}), "ana", "password-of-ana"),
    %% Nobody is left behind.
    0 = length([P || P <- processes(), {current_function, {eldap, _, _}} <- [process_info(P, current_function)]]),
    ok.
