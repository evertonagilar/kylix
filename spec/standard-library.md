# Biblioteca padrão
A gramática não replica contratos de cada API mutável. Módulo e specs públicas no commit-base são referência; detalhes nas docs.
| Família | Referência | Testes |
| --- | --- | --- |
| String/JSON | [SINTAX_SUGAR](../docs/SINTAX_SUGAR.md) / kylix_string, kylix_json | test-string, test-json |
| Tipos/propriedades | [TIPOS](../docs/TIPOS.md), [PROPERTIES](../docs/PROPERTIES.md) | test-types, test-properties |
| Query/streams | [QUERY](../docs/QUERY.md), [QUERY_PROVIDERS](../docs/QUERY_PROVIDERS.md), [STREAM](../docs/STREAM.md) | test-query-provider/test-stream |
| PEG/proto | [GRAMATICA](../docs/GRAMATICA.md), [PROTO](../docs/PROTO.md) | test-grammar/test-proto |
| Sessões | [Security](../docs/SECURITY.md#sessões-255) | test-session/test-session-redis |
| Chave e valor | [KV](../docs/KV.md) | test-kv/test-kv-redis |
| Réplicas com os mesmos dados | [Cluster](../docs/CLUSTER.md) | test-cluster |
| Config | [CONFIG](../docs/CONFIG.md) | test-config/test-layout |
| Web | [FLASH](../docs/FLASH.md) | test-flash/test-web |
| DB/deps | [DATABASE](../docs/DATABASE.md) / kylix_db, kylix_db_migration, kylix_native_deps | test-db/test-sqlite/test-sql/test-native-deps |
| Semantic Engine | [SEMANTIC_ENGINE](../docs/SEMANTIC_ENGINE.md), [DIAGNOSTICOS](../docs/DIAGNOSTICOS.md) | test-semantic |
SEM-LIB-001: Config application.yaml interno, ambiente processo > envfile opcional > default; as valida. Query provider não altera gramática por fonte. Não presumir suporte de driver/IdP pelas interfaces/catálogos.
