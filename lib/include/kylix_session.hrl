%% Who came in, and what the application keeps of them, while the session lasts (kylix_session, #255). In a .ks of an application
%% the compiler gives this record, with the type of its -session in data. Times are in milliseconds since 1970.
%%
%% The id is only a name, for a log: it is not the token, and opens nothing. A record that a program makes gives no right.
-record(session, {
    id :: binary(),
    subject :: kylix_security:subject(),
    created_at :: non_neg_integer(),
    expires_at :: non_neg_integer(),
    last_accessed :: non_neg_integer(),
    data = #{} :: map()
}).
