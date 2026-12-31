%% The configuration of a database, for kylix_db:connect/1. An application includes it, instead of declaring its own:
%%     -include_lib("kylix/include/kylix_db.hrl").
%% It is not a connection: that is what connect/1 returns. The driver comes from the url.
-record(datasource, {
    url :: kylix_db:db_url(),
    username :: kylix_db:credential() | undefined,
    password :: kylix_db:credential() | undefined,
    %% Only what SQLite has. A url of another database with it is an error.
    sqlite = #{} :: kylix_db:sqlite_options(),
    %% What a query of a remote source may do here.
    policy = #{} :: kylix_query_provider:policy(),
    %% Only for an extension or a test: who talks to the database, in the place of the driver of the url.
    adapter :: kylix_db:adapter() | undefined
}).
