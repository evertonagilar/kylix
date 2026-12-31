%% The contexts of the applications, and who is asking (#251). The names are made by the compiler: a program writes config.server.port
%% and principal.subject.id, and never calls this module.
%%
%% In the VM of Kylix the functions are in Rust, and what is below does not run: a context is a value of the program, that all of
%% the processes read with no copy, no table and no message, and that nothing can change after it is installed. Only kylix_config
%% installs, only kylix_flash says who asks, and only kylix_session changes the session. The two are in the process itself: they are
%% not in its dictionary, in process_info/1 nor in the processes that it starts.
%%
%% In the official Erlang, that judges the tests, it is a persistent_term and the dictionary of the process.
-module(kylix_context).
-export([value/2, install/2, remove/1, is_installed/1, principal/0, session/0, bind/2, unbind/0, bound/0, rebind/1]).

-spec value(App :: atom(), Name :: atom()) -> dynamic().
value(App, Name) ->
    case persistent_term:get({?MODULE, App}, #{}) of
        #{Name := Value} -> Value;
        _ -> error({no_context, {App, Name}})
    end.

%% All of the contexts of an application, once.
-spec install(App :: atom(), [{Name :: atom(), dynamic()}]) -> ok.
install(App, Values) ->
    is_installed(App) andalso error(installed),
    persistent_term:put({?MODULE, App}, maps:from_list(Values)).

-spec remove(App :: atom()) -> ok.
remove(App) -> _ = persistent_term:erase({?MODULE, App}), ok.

-spec is_installed(App :: atom()) -> boolean().
is_installed(App) -> persistent_term:get({?MODULE, App}, none) !== none.

-spec principal() -> dynamic().
principal() ->
    case get({?MODULE, principal}) of
        undefined -> error({no_context, principal});
        Principal -> Principal
    end.

%% As the application sees it (#255).
-spec session() -> dynamic().
session() -> element(1, bound()).

%% Session: what kylix_session gave when it found the session, or none.
-spec bind(kylix_security:principal(), kylix_session:bound() | none) -> ok.
bind(Principal, Session) ->
    _ = put({?MODULE, principal}, Principal),
    _ = case Session of none -> erase({?MODULE, session}); _ -> put({?MODULE, session}, Session) end,
    ok.

%% The session as it is now, for the next part of the same request.
-spec unbind() -> kylix_session:bound() | none.
unbind() ->
    _ = erase({?MODULE, principal}),
    erase({?MODULE, session}) ?? none.

%% Only for kylix_session: with where the session is.
-spec bound() -> dynamic().
bound() ->
    case get({?MODULE, session}) of
        undefined -> error({no_context, session});
        Session -> Session
    end.

-spec rebind(kylix_session:bound()) -> ok.
rebind(Session) -> _ = put({?MODULE, session}, Session), ok.
