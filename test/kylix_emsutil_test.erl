%%%-------------------------------------------------------------------
%%% Kylix Conformance Test: ems-bus Modules (15 production modules)
%%% 3-way differential verification:
%%%   1. Official `erlc` + `erl` (Oracle)
%%%   2. Kylix compiler (`kylix_beam`) + official BEAM (`erl`)
%%%   3. Kylix compiler (`kylix_beam`) + Kylix VM (`./build/kylix_vm`)
%%% Every check compares strict =:= equality (values & exceptions).
%%%-------------------------------------------------------------------
-module(kylix_emsutil_test).
-export([run/0, main/1, run_all_groups/0]).

-include("test/projects/erlangms/ems-bus/include/ems_config.hrl").
-include("test/projects/erlangms/ems-bus/include/ems_schema.hrl").
-include("test/projects/erlangms/ems-bus/include/LDAP.hrl").

run() ->
    io:format("~n=== Kylix Conformance Test: ems-bus 15 Modules (erlc+erl vs kylix+BEAM vs kylix+kylix_vm) ===~n~n"),
    BaseDir = "build/emsutil_test",
    ErlcDir = filename:join(BaseDir, "erlc"),
    KylixDir = filename:join(BaseDir, "kylix"),
    ok = filelib:ensure_dir(filename:join(ErlcDir, "x")),
    ok = filelib:ensure_dir(filename:join(KylixDir, "x")),

    EmsRoot = "test/projects/erlangms/ems-bus",
    IncDir = filename:join(EmsRoot, "include"),
    Sources = [
        "src/util/sha1.erl",
        "src/util/ems_util.erl",
        "src/api_query/ems_api_query_db2_parse.erl",
        "src/api_query/ems_api_query_postgresql_parse.erl",
        "src/api_query/ems_api_query_sqlserver_parse.erl",
        "src/api_query/ems_api_query_mnesia_parse.erl",
        "src/auth/oauth2/src/oauth2_priv_set.erl",
        "src/auth/oauth2/src/oauth2_response.erl",
        "src/ldap/LDAP.erl",
        "src/auth/client/ems_client.erl",
        "src/auth/user/ems_user_email.erl",
        "src/auth/user/ems_user_endereco.erl",
        "src/auth/user/ems_user_telefone.erl",
        "src/auth/user/ems_user_dados_funcionais.erl",
        "src/util/ems_tarpit.erl"
    ],
    SelfSrc = "test/kylix_emsutil_test.erl",

    ErlcOpts = [{i, EmsRoot}, {i, IncDir}, {outdir, ErlcDir}],
    KylixOpts = [{i, EmsRoot}, {i, IncDir}, {outdir, KylixDir}],

    lists:foreach(fun(Rel) ->
        Full = filename:join(EmsRoot, Rel),
        {ok, _} = compile:file(Full, ErlcOpts),
        {ok, _} = kylix_beam:compile_file(Full, KylixOpts)
    end, Sources),

    {ok, ?MODULE} = compile:file(SelfSrc, [{i, "."}, {outdir, ErlcDir}]),
    {ok, ?MODULE} = kylix_beam:compile_file(SelfSrc, [{i, "."}, {outdir, KylixDir}]),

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
    io:format("~n=== ems-bus 15-Module 3-Way Conformance: ~p passed, ~p failed ===~n", [Pass, Fail]),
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
            io:format("  [PASS] ems:~-20s (~p/~p exact 3-way =:=)~n",
                      [atom_to_list(Name), Total, Total]),
            compare_3way(TO, TB, TV, P + Total, F);
        _ ->
            io:format("  [FAIL] ems:~-20s (~p/~p mismatched)~n",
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
        {sha1,            grp_sha1()},
        {crypto_json_jwt, grp_crypto_json_jwt()},
        {validators,      grp_validators()},
        {strings_lists,   grp_strings_lists()},
        {dates_months,    grp_dates_months()},
        {network_cidr,    grp_network_cidr()},
        {parsers,         grp_parsers()},
        {routing_misc,    grp_routing_misc()},
        {query_db2,       grp_query_db2()},
        {query_pg,        grp_query_pg()},
        {query_sqlsrv,    grp_query_sqlsrv()},
        {query_mnesia,    grp_query_mnesia()},
        {oauth2_priv_set, grp_oauth2_priv_set()},
        {oauth2_response, grp_oauth2_response()},
        {ldap_ber_codec,  grp_ldap_ber_codec()},
        {entities_tarpit, grp_entities_tarpit()}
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

grp_crypto_json_jwt() ->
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
        safe(fun() -> ems_util:url_mask_str(<<"/api/v1/test">>) end),
        safe(fun() -> ems_util:json_encode(#{<<"a">> => 1, <<"b">> => true, <<"c">> => <<"hi">>}) end),
        safe(fun() -> ems_util:json_encode([1, 2, 3]) end),
        safe(fun() -> ems_util:json_encode([]) end),
        safe(fun() -> ems_util:json_decode(<<"{\"x\":42,\"y\":\"ok\",\"z\":false}">>) end),
        safe(fun() -> ems_util:json_decode_as_map(<<"{\"id\":7,\"name\":\"Kylix\",\"tags\":[\"a\",\"b\"]}">>) end),
        safe(fun() -> ems_util:jwt_encode(#{<<"sub">> => <<"kylix_user">>, <<"iat">> => 1700000000}, <<"super_secret">>) end)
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

%% --- SQL & Mnesia API Query Parsers ---
sql_query_cases(Mod) ->
    DS = #service_datasource{table_name = "users", primary_key = "id", sql = undefined},
    DSSql = #service_datasource{table_name = "users", primary_key = "id", sql = "select id, name from users"},
    [
        safe(fun() -> Mod:generate_dynamic_query(42, "", DS) end),
        safe(fun() -> Mod:generate_dynamic_query(42, "id,name", DS) end),
        safe(fun() -> Mod:generate_dynamic_query(0, "", DS) end),
        safe(fun() -> Mod:generate_dynamic_delete(42, DS) end),
        safe(fun() -> Mod:generate_dynamic_query(<<>>, "", DS, 10, 1, "") end),
        safe(fun() -> Mod:generate_dynamic_query(<<>>, "id,name", DS, 20, 5, "name asc, id desc") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"id\":10}">>, "id,name", DS, 10, 1, "id asc") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"age__gte\":18,\"age__lt\":65}">>, "", DS, 50, 1, "") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"name__ilike\":\"Ali\",\"bio__icontains\":\"dev\"}">>, "id,name", DS, 10, 1, "") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"code__like\":\"UNB\",\"tag__contains\":\"ok\",\"active\":true}">>, "", DS, 10, 1, "") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"deleted__isnull\":false,\"status__ne\":0}">>, "", DS, 10, 1, "") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"id__gt\":5}">>, "id,name", DSSql, 10, 1, "id desc") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"id__lte\":100}">>, "id", DSSql, 10, 2, "") end),
        safe(fun() -> Mod:generate_dynamic_query(<<>>, "", DS, 0, 1, "") end),
        safe(fun() -> Mod:generate_dynamic_query(<<>>, "", DS, 10, 1, "id sideways") end),
        safe(fun() -> Mod:generate_dynamic_query(<<"{\"id__badop\":1}">>, "", DS, 10, 1, "") end)
    ].

grp_query_db2()    -> sql_query_cases(ems_api_query_db2_parse).
grp_query_pg()     -> sql_query_cases(ems_api_query_postgresql_parse).
grp_query_sqlsrv() -> sql_query_cases(ems_api_query_sqlserver_parse).

grp_query_mnesia() ->
    DS1 = #service_datasource{fields = ["id", "name", "age"], remap_fields = undefined},
    DS2 = #service_datasource{fields = ["id", "name", "age"], remap_fields = #{<<"uid">> => <<"id">>, <<"full_name">> => <<"name">>}},
    [
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(1, "", DS1) end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(1, "id,name", DS1) end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(1, "uid,full_name", DS2) end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(<<>>, "", DS1, 10, 0, "") end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(<<"{\"id\":5,\"age__gte\":18,\"age__lte\":60}">>, "id,name", DS1, 25, 0, "") end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(<<"{\"uid__gt\":1,\"full_name__ne\":\"root\"}">>, "uid,full_name", DS2, 10, 5, "") end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(<<"{\"id__lt\":99}">>, "", DS1, 10, 0, "") end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(<<"{\"id__bad\":1}">>, "", DS1, 10, 0, "") end),
        safe(fun() -> ems_api_query_mnesia_parse:generate_dynamic_query(<<>>, "", DS1, 0, 0, "") end)
    ].

%% --- OAuth2 Privilege Sets & Responses ---
grp_oauth2_priv_set() ->
    S1 = oauth2_priv_set:new(<<"a.b.c">>),
    S2 = oauth2_priv_set:new([<<"a.b.c">>, <<"a.b.d">>, <<"x.y">>]),
    SWild = oauth2_priv_set:new(<<"a.*">>),
    SAll = oauth2_priv_set:new(<<"*">>),
    [
        safe(fun() -> S1 end),
        safe(fun() -> S2 end),
        safe(fun() -> SWild end),
        safe(fun() -> oauth2_priv_set:union(S1, oauth2_priv_set:new(<<"a.b.e">>)) end),
        safe(fun() -> oauth2_priv_set:union(S1, SAll) end),
        safe(fun() -> oauth2_priv_set:is_member(<<"a.b.c">>, S2) end),
        safe(fun() -> oauth2_priv_set:is_member(<<"a.b.z">>, S2) end),
        safe(fun() -> oauth2_priv_set:is_member(<<"a.b.c.d">>, SWild) end),
        safe(fun() -> oauth2_priv_set:is_member(<<"x.y">>, SWild) end),
        safe(fun() -> oauth2_priv_set:is_subset(S1, S2) end),
        safe(fun() -> oauth2_priv_set:is_subset(S2, S1) end),
        safe(fun() -> oauth2_priv_set:is_subset(S1, SWild) end),
        safe(fun() -> oauth2_priv_set:is_subset(S2, SAll) end),
        safe(fun() -> oauth2_priv_set:is_subset([], S1) end)
    ].

grp_oauth2_response() ->
    R1 = oauth2_response:new(<<"tok_abc">>),
    R2 = oauth2_response:new(<<"tok_abc">>, 3600),
    R6 = oauth2_response:new(<<"tok_abc">>, 3600, #{<<"id">> => 1}, #{<<"cid">> => 2}, <<"read">>, <<"st1">>),
    R8 = oauth2_response:new(<<"tok_abc">>, 3600, owner, client, <<"read write">>, <<"st2">>, <<"ref_xyz">>, 7200),
    R9 = oauth2_response:new(undefined, 600, owner, client, <<"openid">>, <<"st3">>, undefined, undefined, <<"code_999">>),
    [
        safe(fun() -> oauth2_response:access_token(R1) end),
        safe(fun() -> oauth2_response:token_type(R1) end),
        safe(fun() -> oauth2_response:expires_in(R2) end),
        safe(fun() -> oauth2_response:access_token(oauth2_response:access_token(R1, <<"tok_new">>)) end),
        safe(fun() -> oauth2_response:expires_in(oauth2_response:expires_in(R2, 1800)) end),
        safe(fun() -> oauth2_response:scope(oauth2_response:scope(R6, <<"admin">>)) end),
        safe(fun() -> oauth2_response:resource_owner(R6) end),
        safe(fun() -> oauth2_response:refresh_token(R8) end),
        safe(fun() -> oauth2_response:refresh_token_expires_in(R8) end),
        safe(fun() -> oauth2_response:access_code(R9) end),
        safe(fun() -> oauth2_response:to_proplist(R8) end),
        safe(fun() -> oauth2_response:to_map(R8) end),
        safe(fun() -> oauth2_response:to_map(R9) end)
    ].

%% --- LDAPv3 ASN.1 BER Codec ('LDAP.erl') ---
ldap_roundtrip(Msg) ->
    {ok, Bin} = 'LDAP':encode('LDAPMessage', Msg),
    {ok, Dec} = 'LDAP':decode('LDAPMessage', Bin),
    {Bin, Dec}.

grp_ldap_ber_codec() ->
    BindReq = #'LDAPMessage'{
        messageID = 1,
        protocolOp = {bindRequest, #'BindRequest'{
            version = 3,
            name = <<"uid=admin,dc=unb,dc=br">>,
            authentication = {simple, <<"kylix_ldap_pass">>}
        }},
        controls = asn1_NOVALUE
    },
    BindRespOk = #'LDAPMessage'{
        messageID = 1,
        protocolOp = {bindResponse, #'BindResponse'{
            resultCode = success,
            matchedDN = <<"uid=admin,dc=unb,dc=br">>,
            diagnosticMessage = <<>>,
            referral = asn1_NOVALUE,
            serverSaslCreds = asn1_NOVALUE
        }},
        controls = asn1_NOVALUE
    },
    BindRespErr = #'LDAPMessage'{
        messageID = 2,
        protocolOp = {bindResponse, #'BindResponse'{
            resultCode = invalidCredentials,
            matchedDN = <<>>,
            diagnosticMessage = <<"bad password">>,
            referral = asn1_NOVALUE,
            serverSaslCreds = asn1_NOVALUE
        }},
        controls = asn1_NOVALUE
    },
    UnbindReq = #'LDAPMessage'{
        messageID = 3,
        protocolOp = {unbindRequest, 'NULL'},
        controls = asn1_NOVALUE
    },
    SearchReq = #'LDAPMessage'{
        messageID = 4,
        protocolOp = {searchRequest, #'SearchRequest'{
            baseObject = <<"dc=unb,dc=br">>,
            scope = wholeSubtree,
            derefAliases = neverDerefAliases,
            sizeLimit = 10,
            timeLimit = 30,
            typesOnly = false,
            filter = {'and', [
                {equalityMatch, #'AttributeValueAssertion'{
                    attributeDesc = <<"uid">>,
                    assertionValue = <<"kylix_user">>
                }},
                {present, <<"objectClass">>}
            ]},
            attributes = [<<"cn">>, <<"mail">>]
        }},
        controls = asn1_NOVALUE
    },
    SearchEntry = #'LDAPMessage'{
        messageID = 4,
        protocolOp = {searchResEntry, #'SearchResultEntry'{
            objectName = <<"uid=kylix_user,dc=unb,dc=br">>,
            attributes = [
                #'PartialAttribute'{type = <<"cn">>, vals = [<<"Kylix User">>]},
                #'PartialAttribute'{type = <<"mail">>, vals = [<<"kylix@unb.br">>]}
            ]
        }},
        controls = asn1_NOVALUE
    },
    SearchDone = #'LDAPMessage'{
        messageID = 4,
        protocolOp = {searchResDone, #'LDAPResult'{
            resultCode = success,
            matchedDN = <<>>,
            diagnosticMessage = <<>>,
            referral = asn1_NOVALUE
        }},
        controls = asn1_NOVALUE
    },
    [
        safe(fun() -> ldap_roundtrip(BindReq) end),
        safe(fun() -> ldap_roundtrip(BindRespOk) end),
        safe(fun() -> ldap_roundtrip(BindRespErr) end),
        safe(fun() -> ldap_roundtrip(UnbindReq) end),
        safe(fun() -> ldap_roundtrip(SearchReq) end),
        safe(fun() -> ldap_roundtrip(SearchEntry) end),
        safe(fun() -> ldap_roundtrip(SearchDone) end)
    ].

%% --- Entity Converters & Tarpit ---
grp_entities_tarpit() ->
    Conf = #config{
        rest_base_url = <<"http://localhost:2301">>,
        rest_auth_url = <<"http://localhost:2301/authorize">>,
        sufixo_email_institucional = "@unb.br"
    },
    ClientRec = #client{id = 1, name = <<"kylix_app">>, description = <<"Test">>, active = true, json_cache = undefined},
    ClientCached = #client{id = 1, name = <<"x">>, description = <<"y">>, active = false, json_cache = <<"{\"cached\":true}">>},
    [
        safe(fun() -> ems_client:get_table(db) end),
        safe(fun() -> ems_client:get_table(fs) end),
        safe(fun() -> ems_client:to_json(undefined) end),
        safe(fun() -> ems_client:to_json(ClientRec) end),
        safe(fun() -> ems_client:to_json(ClientCached) end),
        safe(fun() ->
            {ok, C} = ems_client:new_from_map(#{<<"id">> => 10, <<"name">> => <<"app1">>, <<"secret">> => <<"sec">>, <<"active">> => true}, Conf),
            C#client{ctrl_hash = 0}
        end),
        safe(fun() -> {ems_user_email:get_table(db), ems_user_email:get_table(fs)} end),
        safe(fun() ->
            {ok, E1} = ems_user_email:new_from_map(#{<<"id">> => 1, <<"codigo">> => 100, <<"email">> => <<"aluno@unb.br">>}, Conf),
            {ok, E2} = ems_user_email:new_from_map(#{<<"id">> => 2, <<"codigo">> => 100, <<"email">> => <<"aluno@gmail.com">>}, Conf),
            {E1#user_email{ctrl_hash = 0}, E2#user_email{ctrl_hash = 0}}
        end),
        safe(fun() -> {ems_user_endereco:get_table(db), ems_user_endereco:get_table(fs)} end),
        safe(fun() ->
            {ok, End} = ems_user_endereco:new_from_map(#{<<"id">> => 1, <<"codigo">> => 100, <<"endereco">> => <<"Campus Darcy">>, <<"complemento">> => <<"ICC">>, <<"cidade">> => <<"Brasilia">>, <<"bairro">> => <<"Asa Norte">>, <<"uf">> => <<"DF">>, <<"cep">> => <<"70910900">>, <<"type">> => 1}, Conf),
            End#user_endereco{ctrl_hash = 0}
        end),
        safe(fun() -> {ems_user_telefone:get_table(db), ems_user_telefone:get_table(fs)} end),
        safe(fun() ->
            {ok, Tel} = ems_user_telefone:new_from_map(#{<<"id">> => 1, <<"codigo">> => 100, <<"numero">> => <<"31070000">>, <<"ramal">> => <<"123">>, <<"ddd">> => <<"61">>, <<"type">> => 1}, Conf),
            Tel#user_telefone{ctrl_hash = 0}
        end),
        safe(fun() -> {ems_user_dados_funcionais:get_table(db), ems_user_dados_funcionais:get_table(fs)} end),
        safe(fun() ->
            {ok, DF} = ems_user_dados_funcionais:new_from_map(#{<<"id">> => 1, <<"type">> => 2, <<"subtype">> => 3, <<"active">> => <<"true">>, <<"user_id">> => 99}, Conf),
            DF#user_dados_funcionais{ctrl_hash = 0}
        end),
        safe(fun() -> ems_tarpit:init() end)
    ].
