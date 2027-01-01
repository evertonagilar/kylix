{application, kylix, [
    {description, "Libraries of Kylix: grammars, templates, web applications and executables"},
    {vsn, "1.0.5"},
    {modules, [kylix_grammar, kylix_template, kylix_jinja, kylix_jinja_run, kylix_jinja_filters, kylix_flash, kylix_request, kylix_response, kylix_reconcile, kylix_plan, kylix_events, kylix_stream, kylix_flow, kylix_http2, kylix_protobuf, kylix_grpc, kylix_rpc, kylix_dns, kylix_service, kylix_hosts, kylix_cert, kylix_ks, kylix_string, kylix_vfs, kylix_new, kylix_build, kylix_query_provider, kylix_yaml, kylix_json, kylix_csv, kylix_http_query, kylix_k8s_query, kylix_db_port, kylix_db, kylix_db_migration, kylix_native_deps, kylix_context, kylix_kv, kylix_kv_provider, kylix_kv_memory, kylix_kv_sqlite, kylix_kv_redis, kylix_kv_distributed, kylix_cluster, kylix_cluster_data, kylix_cluster_join, kylix_cluster_kubernetes, kylix_cluster_link, kylix_consensus, kylix_redis, kylix_duration, kylix_env, kylix_config, kylix_security, kylix_authenticator, kylix_authorizer, kylix_identity_manager, kylix_keycloak, kylix_kauth, kylix_ldap, kylix_jwt, kylix_issuer, kylix_oauth2, kylix_password, kylix_db_owner, kylix_oauth2_server, kylix_local_store, kylix_local_auth, kylix_auth, kylix_session, kylix_oidc, kylix_login, kylix_cli_login, kylix_diag, kylix_check, kylix_semantic, kylix_semantic_provider, kylix_semantic_cli, kylix_semantic_mcp, kylix_effects, kylix_contracts, kylix_mailbox]},
    {registered, []},
    {applications, [kernel, stdlib, compiler]},
    %% Only for kylix_grammar:load and kylix_template:load. See uses_compiler in kylix_build.
    {optional_applications, [compiler]}
]}.
