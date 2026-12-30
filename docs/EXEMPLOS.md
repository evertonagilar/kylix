# Kylix em prática — 15 exemplos de código

Quinze situações de desenvolvimento, serviços e infraestrutura, com a sintaxe `.ks`. Os exemplos são os mesmos do slider do [README](../README.md), aqui apresentados sem animação, com dados de entrada e resultados esperados para leitura e cópia.

São **trechos ilustrativos**, não quinze programas completos: coloque as expressões no corpo de uma função e mantenha declarações, tipos, gramáticas e definições de funções no nível de módulo. Os exemplos que usam servidor, arquivo ou integração precisam dos pré-requisitos indicados. As saídas abaixo são esperadas, não um registro de nova execução.

## 01. Consultas que parecem SQL

Relacione os pods com os nós, preservando também os pods cuja referência não está no inventário.

```erlang
Pods = [#{name => "p1", node => "n1"},
        #{name => "p2", node => "n2"},
        #{name => "p3", node => "n9"}],
Nodes = [#{name => "n1", cpu => 4},
         #{name => "n2", cpu => 8}],
[from P in Pods
 left join N in Nodes
     on P.node == N.name
 select {P.name, N?.cpu ?? 0}]
```

**Resultado esperado**

```text
[{"p1",4},{"p2",8},{"p3",0}]
```

[Referência](SINTAX_SUGAR.md)

## 02. Agregações sem loops manuais

Encontre os nós cuja soma de CPU declarada ultrapassa ou iguala sete unidades. São valores de exemplo, não métricas coletadas.

```erlang
Containers = [#{node => "n1", cpu => 2},
              #{node => "n1", cpu => 5},
              #{node => "n2", cpu => 10},
              #{node => "n3", cpu => 1}],
[from C in Containers
 group by C.node into G
 having G.sum(X -> X.cpu) >= 7
 order by G.sum(X -> X.cpu) desc
 select #{node => G.key(),
          cpu => G.sum(X -> X.cpu),
          cnt => G.count()}]
```

**Resultado esperado**

```text
[#{node => "n2", cpu => 10, cnt => 1},
 #{node => "n1", cpu => 7, cnt => 2}]
```

[Referência](SINTAX_SUGAR.md)

## 03. API HTTP com tipos

Trecho de um módulo web exportando `votar/1`; `gravar/2` representa a função de persistência da aplicação. O JSON é conferido antes da gravação.

```erlang
-type voto() :: #{
    opcao := gatos | cachorros,
    peso => 1..10}.

votar(Req) post "/voto" ->
    Voto = Req.json(voto()),
    gravar(Voto.opcao, Voto?.peso ?? 1),
    {201, ~"ok"}.
```

**Resultado esperado**

```text
POST /voto  {"opcao":"peixes"}
HTTP 400  {"error":"badtype","path":["opcao"],"type":"gatos | cachorros"}
```

[Referência](FLASH.md)

## 04. Fluxos sob demanda

Conte erros em um arquivo que existe e é legível, sem montar uma lista de todas as linhas.

```erlang
{ok, N} = kylix_stream:fold(
    [{file, ~"/var/log/syslog"},
     lines,
     {filter, L ->
         binary:match(L, ~"error")
             =/= nomatch}],
    fun(_, N) -> N + 1 end, 0).
```

**Resultado esperado**

```text
N = número de linhas que contêm "error" (depende do arquivo).
```

[Referência](STREAM.md)

## 05. Protocolos no nível dos bits

Declare os seis bytes de um cabeçalho de aplicação. A expressão de codificação fica no corpo de uma função.

```erlang
-proto(packet, {
    version = 1 :: u8(),
    id          :: u32(),
    flags   = 0 :: u8()
}).

%% No corpo de uma função:
<<#packet{id = 1000,
          flags = 2}/proto>>
```

**Resultado esperado**

```text
<<1, 0, 0, 3, 232, 2>>
```

[Referência](PROTO.md)

## 06. Detectar divergências entre ambientes

Um operador de cluster pode identificar recursos ausentes e inesperados antes de reconciliar o estado.

```erlang
Desired = #{"api", "web", "worker"},
Actual  = #{"api", "web", "debug"},

#{missing => (Desired except Actual),
  unexpected => (Actual except Desired),
  present => (Desired intersect Actual)}
```

**Resultado esperado**

```text
#{missing => #{"worker" => []},
  unexpected => #{"debug" => []},
  present => #{"api" => [], "web" => []}}
```

[Referência](SINTAX_SUGAR.md)

## 07. Montar uma configuração segura

Selecione somente `host` para a configuração composta e retire `token` do mapa público. O valor `demo` é fictício; a projeção não substitui um controle de acesso.

```erlang
Base = #{port => 8080, timeout => 5000},
Env = #{host => "api.lab", token => "demo"},
Tls = #{tls => true},

Config = #{Base, Tls, Env[host],
           port => 443},
Public = #{Env[~token]},
{Config, Public}
```

**Resultado esperado**

```text
Config = #{port => 443, timeout => 5000, tls => true, host => "api.lab"}
Public = #{host => "api.lab"}
```

[Referência](SINTAX_SUGAR.md)

## 08. Inspecionar um manifesto Kubernetes

Extraia o nome de um objeto Kubernetes simplificado. Caso os campos de status e agendamento ainda não estejam presentes, o exemplo utiliza valores locais de apresentação, sem alterar o manifesto.

```erlang
Pod = #{"metadata" => #{"name" => "api-7c9"}},
#{"metadata"."name" := Name} = Pod,
Phase = Pod?."status"?."phase" ?? "Pending",
Node = Pod?."spec"?."nodeName" ??
    "não agendado",

#{name => Name, phase => Phase,
  node => Node}
```

**Resultado esperado**

```text
#{name => "api-7c9", phase => "Pending", node => "não agendado"}
```

[Referência](SINTAX_SUGAR.md)

## 09. Resumir erros de uma API

Um resumo de observabilidade a partir de requisições já coletadas, sem biblioteca externa de análise.

```erlang
Requests = [#{status => 200},
            #{status => 503},
            #{status => 500},
            #{status => 503}],

Requests.filter(R -> R.status >= 500)
        .map(R -> R.status)
        .tally()
```

**Resultado esperado**

```text
#{500 => 1, 503 => 2}
```

[Referência](SINTAX_SUGAR.md)

## 10. Validar regras de escalabilidade

Modele os limites de um escalonamento horizontal. O predicado usa somente operações permitidas em guardas.

```erlang
-type scale() :: #{
    min := non_neg_integer(),
    max := pos_integer(),
    replicas := non_neg_integer()}
    where Value.min =< Value.max
      andalso Value.replicas in
        Value.min..Value.max.

valid(C) -> C is scale().
```

**Resultado esperado**

```text
valid(#{min => 2, max => 8, replicas => 4})  → true
valid(#{min => 2, max => 8, replicas => 10}) → false
valid(#{min => 5, max => 2, replicas => 3})  → false
```

[Referência](REFINAMENTOS.md)

## 11. Argumentos que explicam a intenção

Monte os instantes de uma coleta de métricas. A chamada ignora o parâmetro intermediário e altera apenas o intervalo; a chamada deve ficar no corpo de outra função.

```erlang
amostras(Inicio, Fim ?= Inicio + 60,
         Passo ?= 10) ->
    lists:seq(Inicio, Fim, Passo).

%% No corpo de outra função:
amostras(0, Passo := 15)
```

**Resultado esperado**

```text
[0,15,30,45,60]
```

[Referência](SINTAX_SUGAR.md)

## 12. Criar uma linguagem de configuração

Em um módulo `policy.ks`, declare `-module(policy).` e a gramática. O compilador disponibiliza `parse/1` e `parse/2`.

```erlang
-module(policy).

grammar
    rule <- "limit " N:num "/min"
            => {limit, N} ;
    num  <- N:<[0-9]+>
            => binary_to_integer(N) ;
end.

%% No módulo chamado policy:
%% policy:parse("limit 120/min")
```

**Resultado esperado**

```text
policy:parse("limit 120/min") → {ok, {limit, 120}}
```

[Referência](GRAMATICA.md)

## 13. Reagir a mudanças de configuração

Requer a pasta `/etc/app` existente e acesso de leitura. Este exemplo espera um único evento; um monitor de produção também precisa tratar `overflow`, `gone` e reler o estado atual.

```erlang
esperar() ->
    {ok, Ref} = kylix_events:watch(
        "/etc/app", [close_write, moved_to]),
    defer kylix_events:unwatch(Ref),
    receive
        {file_event, Ref, Event, Path}
          when Event in [close_write, moved_to] ->
            {changed, Path}
    after 5000 -> timeout
    end.
```

**Resultado esperado**

```text
Uma tupla {changed, Path} ao receber close_write ou moved_to; caso contrário, timeout após 5 s.
```

[Referência](EVENTOS.md)

## 14. Trabalhos isolados por mensagens

O processo filho calcula e envia a resposta com uma referência exclusiva. Concorrência de processos não implica paralelismo em múltiplos núcleos na VM atual.

```erlang
Parent = self(),
Ref = make_ref(),
spawn(fun() ->
    Total = [12, 18, 30].sum(),
    Parent ! {Ref, Total}
end),
receive
    {Ref, Value} -> Value
after 1000 -> timeout
end
```

**Resultado esperado**

```text
60 se a resposta chegar dentro de 1 segundo; caso contrário, timeout.
```

[Referência](ARQUITETURA.md)

## 15. Um servidor DNS em poucas linhas

Inicie o servidor em um processo que permaneça ativo, com a porta 5353 livre. Em outro terminal execute a consulta. Os endereços são ilustrativos, e não é necessário que as máquinas existam para responder a uma consulta.

```erlang
Hosts = kylix_dns:hosts(~"""
    10.20.0.10  api.lab
    10.20.0.11  git.lab
    """, ~"lab"),

{ok, _} = kylix_dns:start_link(#{
    ip => {127, 0, 0, 1},
    port => 5353, find => Hosts}).
```

**Resultado esperado**

```text
dig +short @127.0.0.1 -p 5353 api.lab
10.20.0.10
```

[Referência](DNS.md)

