%%%-------------------------------------------------------------------
%%% Kylix Conformance Test: ems-bus `ems_util` & `sha1`
%%% 3-way differential verification:
%%%   1. Official `erlc` + `erl` (Oracle)
%%%   2. Kylix compiler (`kylix_beam`) + official BEAM (`erl`)
%%%   3. Kylix compiler (`kylix_beam`) + Kylix VM (`./build/kylix_vm`)
%%% Every check compares strict =:= equality (values & exceptions).
%%%-------------------------------------------------------------------
-module(kylix_emsutil_test).
-export([run/0, main/1, run_all_groups/0]).

run() ->
    io:format("~n=== Kylix Conformance Test: ems-bus `sha1` & `ems_util` (erlc+erl vs kylix+BEAM vs kylix+kylix_vm) ===~n~n"),
    BaseDir = "build/emsutil_test",
    ErlcDir = filename:join(BaseDir, "erlc"),
    KylixDir = filename:join(BaseDir, "kylix"),
    ok = filelib:ensure_dir(filename:join(ErlcDir, "x")),
    ok = filelib:ensure_dir(filename:join(KylixDir, "x")),

    EmsRoot = "test/projects/ems-bus",
    IncDir = filename:join(EmsRoot, "include"),
    Sha1Src = filename:join(EmsRoot, "src/util/sha1.erl"),
    UtilSrc = filename:join(EmsRoot, "src/util/ems_util.erl"),
    SelfSrc = "test/kylix_emsutil_test.erl",

    %% 1. Compile with official erlc
    ErlcOpts = [{i, EmsRoot}, {i, IncDir}, {outdir, ErlcDir}],
    {ok, sha1} = compile:file(Sha1Src, ErlcOpts),
    {ok, ems_util} = compile:file(UtilSrc, ErlcOpts),
    {ok, ?MODULE} = compile:file(SelfSrc, [{outdir, ErlcDir}]),

    %% 2. Compile with Kylix compiler
    KylixOpts = [{i, EmsRoot}, {i, IncDir}, {outdir, KylixDir}],
    {ok, sha1} = kylix_beam:compile_file(Sha1Src, KylixOpts),
    {ok, ems_util} = kylix_beam:compile_file(UtilSrc, KylixOpts),
    {ok, ?MODULE} = kylix_beam:compile_file(SelfSrc, [{outdir, KylixDir}]),

    %% 3. Run Oracle (erlc + erl), Kylix + BEAM (erl), Kylix + Kylix VM
    OracleOut = filename:absname(filename:join(BaseDir, "oracle.etf")),
    BeamOut   = filename:absname(filename:join(BaseDir, "kylix_beam.etf")),
    VmOut     = filename:absname(filename:join(BaseDir, "kylix_vm.etf")),

    run_erl(filename:absname(ErlcDir), OracleOut, "erlc+erl"),
    run_erl(filename:absname(KylixDir), BeamOut, "kylix+BEAM"),
    run_vm(filename:absname(KylixDir), VmOut),

    {ok, BinO} = file:read_file(OracleOut),
    {ok, BinB} = file:read_file(BeamOut),
    {ok, BinV} = file:read_file(VmOut),

    Oracle = binary_to_term(BinO),
    BeamRes = binary_to_term(BinB),
    VmRes = binary_to_term(BinV),

    {Pass, Fail} = compare_3way(Oracle, BeamRes, VmRes, 0, 0),
    io:format("~n=== ems_util & sha1 3-Way Conformance: ~p passed, ~p failed ===~n", [Pass, Fail]),
    case Fail of
        0 -> halt(0);
        _ -> halt(1)
    end.

run_erl(PaDir, OutFile, Label) ->
    Cmd = lists:flatten(io_lib:format(
        "timeout 30 erl -pa \"~s\" -noshell -eval 'kylix_emsutil_test:main([\"~s\"]), halt(0).' 2>&1; echo \"EXIT=$?\"",
        [PaDir, OutFile])),
    Log = os:cmd(Cmd),
    case string:find(Log, "EXIT=0") of
        nomatch ->
            io:format("  [FAIL] ~s crashed:~n~s~n", [Label, Log]),
            halt(1);
        _ -> ok
    end.

run_vm(PaDir, OutFile) ->
    VmBin = filename:absname("build/kylix_vm"),
    Cmd = lists:flatten(io_lib:format(
        "timeout 30 \"~s\" -pa \"~s\" -main kylix_emsutil_test \"~s\" 2>&1; echo \"EXIT=$?\"",
        [VmBin, PaDir, OutFile])),
    Log = os:cmd(Cmd),
    case string:find(Log, "EXIT=0") of
        nomatch ->
            io:format("  [FAIL] kylix+kylix_vm crashed:~n~s~n", [Log]),
            halt(1);
        _ -> ok
    end.

main([OutFile]) ->
    Res = run_all_groups(),
    ok = file:write_file(OutFile, term_to_binary(Res, [{minor_version, 2}, deterministic])),
    ok.

compare_3way([], [], [], P, F) -> {P, F};
compare_3way([{Name, OList} | TO], [{Name, BList} | TB], [{Name, VList} | TV], P, F) ->
    Mismatches = diff_3way(1, OList, BList, VList, []),
    Total = length(OList),
    case Mismatches of
        [] ->
            io:format("  [PASS] ems:~-18s (~p/~p exact 3-way =:=)~n",
                      [atom_to_list(Name), Total, Total]),
            compare_3way(TO, TB, TV, P + Total, F);
        _ ->
            io:format("  [FAIL] ems:~-18s (~p/~p mismatched)~n",
                      [atom_to_list(Name), length(Mismatches), Total]),
            lists:foreach(fun({Idx, O, B, V}) ->
                io:format("         #~p:~n           erlc+erl: ~p~n           kylix+VM: ~p~n           kylix+BM: ~p~n",
                          [Idx, O, V, B])
            end, lists:sublist(Mismatches, 6)),
            compare_3way(TO, TB, TV, P + Total - length(Mismatches), F + length(Mismatches))
    end.

diff_3way(_, [], [], [], Acc) -> lists:reverse(Acc);
diff_3way(I, [O | TO], [B | TB], [V | TV], Acc) ->
    case (O =:= B) andalso (O =:= V) of
        true -> diff_3way(I + 1, TO, TB, TV, Acc);
        false -> diff_3way(I + 1, TO, TB, TV, [{I, O, B, V} | Acc])
    end.

safe(F) ->
    try {ok, F()}
    catch C:R -> {exc, C, R}
    end.

run_all_groups() ->
    [
        {sha1,          grp_sha1()},
        {crypto_hex,    grp_crypto_hex()},
        {validators,    grp_validators()},
        {strings_lists, grp_strings_lists()},
        {dates_months,  grp_dates_months()},
        {network_cidr,  grp_network_cidr()},
        {parsers,       grp_parsers()},
        {routing_misc,  grp_routing_misc()}
    ].

grp_sha1() ->
    [
        safe(fun() -> sha1:binstring("") end),
        safe(fun() -> sha1:binstring("a") end),
        safe(fun() -> sha1:binstring("abc") end),
        safe(fun() -> sha1:binstring("message digest") end),
        safe(fun() -> sha1:binstring("abcdefghijklmnopqrstuvwxyz") end),
        safe(fun() -> sha1:binstring("The quick brown fox jumps over the lazy dog") end),
        safe(fun() -> sha1:binstring("The quick brown fox jumps over the lazy cog") end),
        safe(fun() -> sha1:binstring(lists:duplicate(55, $a)) end),
        safe(fun() -> sha1:binstring(lists:duplicate(56, $a)) end),
        safe(fun() -> sha1:binstring(lists:duplicate(63, $b)) end),
        safe(fun() -> sha1:binstring(lists:duplicate(64, $b)) end),
        safe(fun() -> sha1:binstring(lists:duplicate(65, $c)) end),
        safe(fun() -> sha1:binstring(lists:duplicate(128, $x)) end),
        safe(fun() -> sha1:binstring("kylix_pass") end),
        safe(fun() -> sha1:binstring("erlangMS/ems-bus@2026!") end)
    ].

grp_crypto_hex() ->
    [
        safe(fun() -> ems_util:criptografia_sha1(<<"">>) end),
        safe(fun() -> ems_util:criptografia_sha1(<<"abc">>) end),
        safe(fun() -> ems_util:criptografia_sha1(<<"kylix_pass">>) end),
        safe(fun() -> ems_util:criptografia_sha1("kylix_pass") end),
        safe(fun() -> ems_util:criptografia_md5(<<"">>) end),
        safe(fun() -> ems_util:criptografia_md5(<<"abc">>) end),
        safe(fun() -> ems_util:criptografia_md5("hello world") end),
        safe(fun() -> ems_util:binary_to_hex(<<>>) end),
        safe(fun() -> ems_util:binary_to_hex(<<0, 1, 15, 16, 171, 205, 255>>) end),
        safe(fun() -> ems_util:binary_to_hex(sha1:binstring("abc")) end),
        safe(fun() -> ems_util:url_mask_str("/users/123") end),
        safe(fun() -> ems_util:url_mask_str(<<"/api/v1/test">>) end)
    ].

grp_validators() ->
    [
        safe(fun() -> ems_util:is_cpf_valid("12345678901") end),
        safe(fun() -> ems_util:is_cpf_valid(<<"12345678901">>) end),
        safe(fun() -> ems_util:is_cpf_valid("123") end),
        safe(fun() -> ems_util:is_cpf_valid("00000000000") end),
        safe(fun() -> ems_util:is_cnpj_valid("1234567890123") end),
        safe(fun() -> ems_util:is_cnpj_valid(<<"1234567890123">>) end),
        safe(fun() -> ems_util:is_cnpj_valid("12345") end),
        safe(fun() -> ems_util:is_email_valido("user@unb.br") end),
        safe(fun() -> ems_util:is_email_valido(<<"user.name@unb.br">>) end),
        safe(fun() -> ems_util:is_email_valido("invalid-email") end),
        safe(fun() -> ems_util:is_email_valido(<<>>) end),
        safe(fun() -> ems_util:is_url_valido("http://localhost:2301/api") end),
        safe(fun() -> ems_util:is_url_valido(<<"https://servicos.unb.br/test">>) end),
        safe(fun() -> ems_util:is_url_valido("not a url") end),
        safe(fun() -> ems_util:is_valid_url_path("/api/v1/users") end),
        safe(fun() -> ems_util:is_valid_url_path("/api/-bad") end),
        safe(fun() -> ems_util:is_valid_url_path("/api/123/test") end),
        safe(fun() -> ems_util:is_number("") end),
        safe(fun() -> ems_util:is_number("0123456789") end),
        safe(fun() -> ems_util:is_number("123a45") end),
        safe(fun() -> ems_util:is_letter("a") end),
        safe(fun() -> ems_util:is_letter("Z") end),
        safe(fun() -> ems_util:is_letter("5") end),
        safe(fun() -> ems_util:is_letter($a) end),
        safe(fun() -> ems_util:is_letter($Z) end),
        safe(fun() -> ems_util:is_letter($5) end),
        safe(fun() -> ems_util:is_range_valido(5, 1, 10) end),
        safe(fun() -> ems_util:is_range_valido(0, 1, 10) end),
        safe(fun() -> ems_util:is_range_valido(10, 1, 10) end),
        safe(fun() -> ems_util:check_type_email("@unb.br", <<"aluno@unb.br">>) end),
        safe(fun() -> ems_util:check_type_email("@unb.br", <<"aluno@gmail.com">>) end),
        safe(fun() -> ems_util:check_type_email("", <<"aluno@unb.br">>) end),
        safe(fun() -> ems_util:is_email_institucional("@unb.br", <<"prof@unb.br">>) end),
        safe(fun() -> ems_util:is_email_institucional("@unb.br", <<"prof@other.org">>) end),
        safe(fun() -> ems_util:detect_payload_is_json(<<>>) end),
        safe(fun() -> ems_util:detect_payload_is_json(<<"{\"a\":1}">>) end),
        safe(fun() -> ems_util:detect_payload_is_json(<<"[1,2,3]">>) end),
        safe(fun() -> ems_util:detect_payload_is_json(<<"<xml/>">>) end)
    ].

grp_strings_lists() ->
    [
        safe(fun() -> ems_util:name_case("everton") end),
        safe(fun() -> ems_util:modernize("hello world") end),
        safe(fun() -> ems_util:remove_quoted_str("\"hello\"") end),
        safe(fun() -> ems_util:remove_quoted_str("plain") end),
        safe(fun() -> ems_util:remove_ult_backslash_url("/api/v1/") end),
        safe(fun() -> ems_util:remove_ult_backslash_url("/api/v1") end),
        safe(fun() -> ems_util:remove_ult_backslash_url("/") end),
        safe(fun() -> ems_util:remove_ult_backslash_url_binary(<<"/api/v1/">>) end),
        safe(fun() -> ems_util:remove_ult_backslash_url_binary(<<"/">>) end),
        safe(fun() -> ems_util:str_trim("  hello world  ") end),
        safe(fun() -> ems_util:str_trim(<<"  abc  ">>) end),
        safe(fun() -> ems_util:to_lower_and_remove_backslash(undefined) end),
        safe(fun() -> ems_util:to_lower_and_remove_backslash(<<"/">>) end),
        safe(fun() -> ems_util:to_lower_and_remove_backslash(<<"/API/Users/">>) end),
        safe(fun() -> ems_util:to_lower_and_remove_backslash("/API/Test/") end),
        safe(fun() -> ems_util:normalize_url(<<"http://localhost:2301/api/">>) end),
        safe(fun() -> ems_util:normalize_url(undefined) end),
        safe(fun() -> ems_util:json_field_strip_and_escape([]) end),
        safe(fun() -> ems_util:json_field_strip_and_escape(<<>>) end),
        safe(fun() -> ems_util:json_field_strip_and_escape(undefined) end),
        safe(fun() -> ems_util:json_field_strip_and_escape(<<"hello \"world\"">>) end),
        safe(fun() -> ems_util:hd_or_empty([10, 20]) end),
        safe(fun() -> ems_util:hd_or_empty([]) end),
        safe(fun() -> ems_util:join_binlist([], ",") end),
        safe(fun() -> ems_util:join_binlist([<<"a">>, <<"b">>, <<"c">>], ", ") end),
        safe(fun() -> ems_util:list_to_binlist([]) end),
        safe(fun() -> ems_util:list_to_binlist(["a", <<"b">>, 123, ok]) end),
        safe(fun() -> ems_util:binlist_to_list([<<"foo">>, <<"bar">>]) end),
        safe(fun() -> ems_util:binlist_to_atomlist([<<"alpha">>, <<"beta">>]) end),
        safe(fun() -> ems_util:atomlist_to_binlist([alpha, beta]) end),
        safe(fun() -> ems_util:tuple_to_binlist({<<"x">>, "y", 42}) end),
        safe(fun() -> ems_util:add_spaces_all_elements_list(["a", "b"], 2) end),
        safe(fun() -> ems_util:replace_all_vars(<<"hello {{name}} from {{org}}">>, [{<<"name">>, <<"Kylix">>}, {<<"org">>, <<"UnB">>}]) end),
        safe(fun() -> ems_util:replace_all_vars(<<>>, []) end),
        safe(fun() -> ems_util:replace_vars_with("path/{{var}}/end", "VALUE") end)
    ].

grp_dates_months() ->
    DT = {{2026, 12, 22}, {18, 30, 45}},
    [
        safe(fun() -> [ems_util:mes_extenso(M) || M <- lists:seq(1, 12)] end),
        safe(fun() -> ems_util:mes_extenso(13) end),
        safe(fun() -> [ems_util:mes_abreviado(M) || M <- lists:seq(1, 12)] end),
        safe(fun() -> ems_util:mes_abreviado(0) end),
        safe(fun() -> ems_util:date_to_string(DT) end),
        safe(fun() -> ems_util:date_to_string(invalid) end),
        safe(fun() -> ems_util:date_to_binary(DT) end),
        safe(fun() -> ems_util:date_to_binary(invalid) end),
        safe(fun() -> ems_util:timestamp_str(DT) end),
        safe(fun() -> ems_util:timestamp_str(invalid) end),
        safe(fun() -> ems_util:timestamp_binary(DT) end),
        safe(fun() -> ems_util:timestamp_binary({{2026, 1, 5}, {9, 4, 3}}) end),
        safe(fun() -> ems_util:timestamp_binary(invalid) end),
        safe(fun() -> ems_util:date_add_minute(DT, 45) end),
        safe(fun() -> ems_util:date_dec_minute(DT, 45) end)
    ].

grp_network_cidr() ->
    [
        safe(fun() -> ems_util:parse_cidr(<<"164.41.0.0/16">>) end),
        safe(fun() -> ems_util:parse_cidr("10.0.0.0/8") end),
        safe(fun() -> ems_util:parse_cidr(<<"192.168.1.5/32">>) end),
        safe(fun() -> ems_util:match_cidr({164, 41, 12, 34}, {{164, 41, 0, 0}, 16}) end),
        safe(fun() -> ems_util:match_cidr({164, 42, 12, 34}, {{164, 41, 0, 0}, 16}) end),
        safe(fun() -> ems_util:match_cidr({10, 20, 30, 40}, {10, 0, 0, 0}, 8) end),
        safe(fun() -> ems_util:match_cidr({11, 20, 30, 40}, {10, 0, 0, 0}, 8) end),
        safe(fun() -> ems_util:mask_ipaddress_to_tuple(<<"192.168.*.*">>) end),
        safe(fun() -> ems_util:mask_ipaddress_to_tuple("*.*.*.*") end),
        safe(fun() -> ems_util:allow_ip_address({127, 0, 0, 1}, []) end),
        safe(fun() -> ems_util:allow_ip_address({10, 1, 2, 3}, all) end),
        safe(fun() -> ems_util:allow_ip_address({192, 168, 1, 10}, [{192, 168, '*', '*'}]) end),
        safe(fun() -> ems_util:allow_ip_address({10, 0, 0, 1}, [{192, 168, '*', '*'}]) end),
        safe(fun() -> ems_util:ntoa({127, 0, 0, 1}) end),
        safe(fun() -> ems_util:ntoa(<<"10.0.0.1">>) end),
        safe(fun() -> ems_util:ntoa("192.168.0.1") end),
        safe(fun() -> ems_util:extract_domain_from_origin(<<"https://servicos.unb.br:443">>) end),
        safe(fun() -> ems_util:extract_domain_from_origin(<<"http://localhost:2301/path">>) end),
        safe(fun() -> ems_util:check_domain_match(<<"servicos.unb.br">>, <<".unb.br">>) end),
        safe(fun() -> ems_util:check_domain_match(<<"unb.br">>, <<".unb.br">>) end),
        safe(fun() -> ems_util:check_domain_match(<<"evilunb.br">>, <<".unb.br">>) end),
        safe(fun() -> ems_util:matches_any_domain(<<"api.unb.br">>, [<<".gov.br">>, <<".unb.br">>]) end),
        safe(fun() -> ems_util:matches_any_domain(<<"anything.io">>, <<"*">>) end),
        safe(fun() -> ems_util:allow_user_agent(<<"curl/8.0">>, [<<"badbot">>]) end),
        safe(fun() -> ems_util:allow_user_agent(<<"badbot/1.0">>, [<<"badbot">>]) end),
        safe(fun() -> ems_util:check_url_denylist(<<"/api/v1/users">>) end),
        safe(fun() -> ems_util:check_url_denylist(<<"/wp-admin/install.php">>) end)
    ].

grp_parsers() ->
    BasicHdr = <<"Basic ", (base64:encode(<<"alice:s3cr3t">>))/binary>>,
    [
        safe(fun() -> [ems_util:parse_bool(X) || X <- [true, false, 1, 0, <<"true">>, <<"1">>, "true", "1", "no", undefined]] end),
        safe(fun() -> [ems_util:boolean_to_binary(X) || X <- [true, false, 1, 0, <<"true">>, <<"1">>, other]] end),
        safe(fun() -> [ems_util:value_to_boolean(X) || X <- [true, 1, <<"true">>, <<"1">>, "1", "true", false, 0]] end),
        safe(fun() -> [ems_util:parse_authorization_type(X) || X <- [<<"Basic">>, <<"oauth2">>, <<"public">>, "OAuth2", <<>>, 0, 1, 2]] end),
        safe(fun() -> ems_util:parse_authorization_type(<<"invalid">>) end),
        safe(fun() -> ems_util:parse_basic_authorization_header(BasicHdr) end),
        safe(fun() -> ems_util:parse_basic_authorization_header(<<"Invalid">>) end),
        safe(fun() -> ems_util:parse_bearer_authorization_header(<<"Bearer my_token_123">>) end),
        safe(fun() -> ems_util:parse_bearer_authorization_header(<<"Other xyz">>) end),
        safe(fun() -> [ems_util:parse_type_service(X) || X <- [<<"GET">>, <<"POST">>, "PUT", "DELETE", 0, 1, 2, 5]] end),
        safe(fun() -> ems_util:parse_type_service(<<"INVALID">>) end),
        safe(fun() -> [ems_util:parse_lang(X) || X <- [<<"erlang">>, <<"java">>, "erlang", 0, 1, <<"other">>]] end),
        safe(fun() -> [ems_util:parse_tcp_port(X) || X <- [undefined, <<"2301">>, "8080", 443]] end),
        safe(fun() -> ems_util:parse_range(50, 1, 100) end),
        safe(fun() -> ems_util:parse_range(200, 1, 100) end),
        safe(fun() -> ems_util:parse_range(200, 1, 100, my_custom_err) end),
        safe(fun() -> ems_util:parse_email(<<"USER@UnB.BR">>) end),
        safe(fun() -> ems_util:parse_ldap_name(<<"uid=admin,dc=unb,dc=br">>) end),
        safe(fun() -> ems_util:parse_ldap_name(<<"cn=kylix_user,ou=people,dc=unb,dc=br">>) end),
        safe(fun() -> ems_util:parse_content_type(<<"application/json; charset=utf-8">>) end),
        safe(fun() -> ems_util:parse_ldap_attributes([<<"cn">>, <<"mail">>, <<"uid">>]) end),
        safe(fun() -> ems_util:parse_allowed_address_t([<<"192.168.*.*">>, <<"10.0.*.*">>]) end),
        safe(fun() -> ems_util:parse_url_service(<<"/">>) end),
        safe(fun() -> ems_util:parse_url_service(<<"/users/:id">>) end),
        safe(fun() -> ems_util:parse_name_service(<<"my_service_1">>) end),
        safe(fun() -> ems_util:parse_name_querystring(<<"access_token">>) end),
        safe(fun() -> ems_util:parse_result_cache(30000) end),
        safe(fun() -> ems_util:parse_integer(<<"42">>) end),
        safe(fun() -> ems_util:parse_to_integer("123") end)
    ].

grp_routing_misc() ->
    [
        safe(fun() -> ems_util:hashsym_and_params("/users/42/profile") end),
        safe(fun() -> ems_util:hashsym_and_params(<<"/api/items/100">>) end),
        safe(fun() -> ems_util:make_rowid("/users/:id") end),
        safe(fun() -> ems_util:make_rowid(<<"/api/v1/test">>) end),
        safe(fun() -> ems_util:make_rowid(undefined) end),
        safe(fun() -> ems_util:make_rowid(null) end),
        safe(fun() -> [ems_util:mime_type(E) || E <- [".html", ".json", ".css", ".js", ".png", ".ico", ".unknown"]] end),
        safe(fun() -> ems_util:method_to_string(get) end),
        safe(fun() -> ems_util:method_to_string("POST") end),
        safe(fun() -> ems_util:tuple_to_maps_with_keys({1, <<"Alice">>, null}, [<<"id">>, <<"name">>, <<"opt">>]) end),
        safe(fun() -> ems_util:list_map_to_list_tuple([#{<<"a">> => 1, <<"b">> => 2}]) end),
        safe(fun() -> ems_util:list_tuple_to_list_map([{<<"a">>, 1}, {<<"b">>, 2}]) end),
        safe(fun() -> ems_util:list_to_integer_def("42", 0) end),
        safe(fun() -> ems_util:list_to_integer_def("bad", 99) end),
        safe(fun() -> ems_util:binary_to_list_def(<<"abc">>, "def") end),
        safe(fun() -> ems_util:binary_to_list_def(undefined, "def") end),
        safe(fun() -> ems_util:binary_to_integer_def(<<"77">>, 0) end),
        safe(fun() -> ems_util:binary_to_integer_def(<<"nope">>, -1) end),
        safe(fun() -> ems_util:integer_to_list_def(123, "0") end),
        safe(fun() -> ems_util:integer_to_list_def(undefined, "0") end),
        safe(fun() -> ems_util:integer_to_binary_def(456, <<"0">>) end),
        safe(fun() -> ems_util:integer_to_binary_def(undefined, <<"0">>) end)
    ].
