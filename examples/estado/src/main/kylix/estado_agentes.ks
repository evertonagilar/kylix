%% O estado de execução de agentes de IA. Só dados de execução: nem credenciais, nem mensagens privadas.
-module(estado_agentes).
-export([run/0, queue/2, advance/2]).

-enum agent_status { queued, running, done, failed }.
-type progress :: integer where Value >= 0 andalso Value =< 100.
-type agent_state :: #{
    status := agent_status,
    progress := progress,
    task := string
}.

-kv(agents, string, agent_state).

%% Quem chega primeiro cria. Outro que tente a mesma tarefa recebe conflict.
-spec queue(string(), string()) -> ok | {error, kylix_kv:kv_error}.
queue(Id, Task) ->
    kylix_kv:put(agents, Id, #{status => queued, progress => 0, task => Task}, #{if_absent => true}).

%% update/3 lê, calcula e grava só se ninguém mudou o valor no meio.
-spec advance(string(), 0..100) -> {ok, agent_state()} | {error, kylix_kv:kv_error}.
advance(Id, By) ->
    kylix_kv:update(agents, Id, State -> moved(State, min(100, State.progress + By))).

-spec moved(agent_state(), 0..100) -> agent_state().
moved(State, 100) -> State#{status := done, progress := 100};
moved(State, Progress) -> State#{status := running, progress := Progress}.

-spec run() -> ok.
run() ->
    ok = queue("resumo", "resumir o relatório"),
    {error, conflict} = queue("resumo", "outra tarefa"),
    ok = queue("busca", "achar as fontes"),
    {ok, _} = advance("resumo", 60),
    {ok, #{status := done}} = advance("busca", 100),
    Running = [from A in agents where A.status === running select ~f"{{A.task}} ({{A.progress}}%)"],
    io:put_chars(["em execução: ", lists:join(", ", Running), "\n"]).
