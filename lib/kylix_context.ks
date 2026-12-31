%% The contexts of the applications, and who is asking (#251). The names are made by the compiler: a program writes config.server.port
%% and principal.subject.id, and never calls this module.
%%
%% In the VM of Kylix the functions are in Rust, and what is below does not run: a context is a value of the program, that all of
%% the processes read with no copy, no table and no message, and that nothing can change after it is installed. Only kylix_config
%% installs, and only kylix_flash says who asks. The principal is in the process itself: it is not in its dictionary, in
%% process_info/1 nor in the processes that it starts.
%%
%% In the official Erlang, that judges the tests, it is a persistent_term and the dictionary of the process.
-module(kylix_context).
-export([value/2, install/2, remove/1, is_installed/1, principal/0, bind/1, unbind/0]).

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

-spec bind(kylix_security:principal()) -> ok.
bind(Principal) -> _ = put({?MODULE, principal}, Principal), ok.

-spec unbind() -> ok.
unbind() -> _ = erase({?MODULE, principal}), ok.
