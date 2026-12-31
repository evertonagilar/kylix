# kylix_flash

O `kylix_flash` é um microframework web no estilo do Flask. Fica em [`lib/kylix_flash.ks`](../lib/kylix_flash.ks), na aplicação `kylix`, e também funciona no Erlang oficial. O servidor HTTP é o Cowboy. O Kylix não o inclui: o `kylix build` o baixa e compila sozinho ([DEPENDENCIAS.md](DEPENDENCIAS.md)), e nos outros casos o seu projeto precisa trazê-lo. O [kylix_voting_app](https://github.com/evertonagilar/kylix_voting_app) é um exemplo completo.

```erlang
-module(hello).
-route({"/", [get], index}).
-route({"/item/<int:id>", [get, delete], item}).
-export([index/1, item/1]).

-templates("templates").
-static("static").

-spec index(request()) -> response().
index(Req) -> Req.render(index, #{name => "Ana"}).

-spec item(request()) -> response().
item(#{method := M, args := #{id := Id}}) -> #{method => M, id => Id}.
```

```erlang
{ok, 8080} = kylix_flash:run(hello, #{port => 8080, secret => Chave}).
```

## Rotas

As rotas são declaradas exclusivamente no cabeçalho do módulo com o atributo `-route({Caminho, Métodos, Função}).` (ou `-route([...]).`), antes das definições de funções (`#187`). A função deve existir com aridade `1` e estar em `-export`.

```erlang
-module(api).
-route({"/", [get, post], index}).
-route({"/healthz", [get], healthz}).
-route({"/livez", [get], healthz}).
-route({"/readyz", [get], healthz}).
-route({"/item/<int:id>", [get, delete], item}).
-export([index/1, healthz/1, item/1]).

-spec index(request()) -> response().
index(#{method := "GET"} = Req) -> ...;
index(#{method := "POST"} = Req) -> ... .

-spec healthz(request()) -> response().
healthz(_) -> "ok".
```

- O compilador valida `-route` em tempo de compilação: posição no cabeçalho, sintaxe do caminho, lista não vazia de métodos válidos, handler existente/exportado de aridade 1 e conflitos de rotas duplicadas no mesmo módulo.
- São aceitos `get`, `post`, `put`, `patch`, `delete`, `head`, `options` e `socket` (`socket` não pode ser combinado com outros métodos na mesma rota).
- `kylix_flash:routes(Módulo)` lista as rotas.
- A antiga sintaxe inline (`index(Req) get "/" -> ...`) foi removida; o compilador rejeita seu uso e orienta a migração para `-route`.

| Parte do caminho | Aceita | Valor em `args` |
|---|---|---|
| `texto` | esse texto | |
| `<nome>` | um trecho, sem `/` | binário |
| `<int:nome>` | só algarismos | inteiro |
| `<path:nome>` | o resto do caminho, com `/` | binário |

- Vale a rota mais exata: texto, depois `int`, `nome` e `path`. A ordem no arquivo não importa.
- `HEAD` e `OPTIONS` são automáticos. Em um `HEAD`, a função do `get` recebe `method` como `GET`, e o corpo não é enviado. Método errado dá 405 com `Allow`.
- Se só existe `/dir/`, um pedido a `/dir` é redirecionado para lá.
- `-errorhandler({404, Função})` troca a página de um erro.
- `Req.url_for(Função, #{id => 3})` monta o endereço. O que não faz parte do caminho vai para a consulta. Para arquivos, `Req.url_for(static, #{filename => <<"a.css">>})`.

## O pedido

É um mapa com `method`, `path`, `args`, `query` (a consulta) e `environ`. O resto vem por métodos, e o corpo só é lido quando pedido:

| Método | Devolve |
|---|---|
| `Req.header(Nome)`, `Req.cookie(Nome)` | binário ou `undefined` |
| `Req.form()` | mapa dos campos de um formulário. Só `application/x-www-form-urlencoded`: envio de arquivos não é suportado |
| `Req.json()` | o valor do JSON |
| `Req.json(voto())` | o valor convertido para o tipo |
| `Req.body()` | o corpo |
| `Req.incoming()` | o corpo [em pedaços](#em-pedaços) |
| `Req.session()` | mapa da sessão |

**O corpo com um tipo.** O que não serve recebe 400, com o caminho do erro, e a função nem continua:

```erlang
-route({"/voto", [post], votar}).
-type voto() :: #{opcao := gatos | cachorros, peso => 1..10}.

-spec votar(request()) -> response().
votar(Req) -> Voto = Req.json(voto()), gravar(Voto.opcao, Voto?.peso ?? 1), {201, "ok"}.
```

```text
{"opcao": "peixes"}   →   400 {"error":"badtype","path":["opcao"],"type":"gatos | cachorros"}
```

Uma chave que falta vem com `"missing":true`, e uma que o tipo não tem, com `"unknown":true`. O valor recebido não é repetido na resposta. O que cada tipo aceita está em [Converter](REFINAMENTOS.md#converter-as).

Um módulo com `-route` já tem estes métodos e os da resposta, e `request()`/`response()` servem nos `-spec` sem declarar nada. Um módulo sem rotas os pede com `-use_helper([kylix_request, kylix_response])`.

**Uma função do próprio módulo tem preferência.** Se ele tiver uma `session/1`, `Req.session()` a chama, e o compilador avisa.

Em um `.erl`, as mesmas funções estão no `kylix_flash`, com o pedido por último: `header(Nome, Req)`, `cookie(Nome, Req)`, `form(Req)`, `json_body(Req)`, `body(Req)` e `session(Req)`.

Um corpo maior que `max_content_length` (1 MB) dá 413; um tipo errado, 415; um corpo inválido, 400.

## A resposta

| A função devolve | Resposta |
|---|---|
| `{safe, Html}`, como o de `~h"..."` em um [arquivo `.ks`](ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang) | HTML |
| texto (binário ou lista) | texto puro (`text/plain`). O navegador não o lê como HTML, então um valor do usuário não vira `<script>` |
| `Req.render(Nome, Valores)` | o template `Nome.html`. Veja [Templates](#templates) |
| mapa, ou `{json, Valor}` | JSON. Uma lista precisa do `{json, ...}`, porque também pode ser um texto |
| `Req.reply(Status, Resposta)` | a mesma, pronta para receber os métodos abaixo |
| `{Status, Resposta}`, `{Status, Cabeçalhos, Resposta}` | a mesma, com esse status |
| `Req.redirect(Endereço)` | 302 |
| `{stream, Fluxo}`, `{events, Fluxo}` | dados [em pedaços](#em-pedaços) |
| `kylix_flash:stream(Next)`, `kylix_flash:events(Passo, Estado)` | o mesmo sem o `kylix_stream`: `Next()` devolve `{Dados, Next}` ou `done`, e `Passo(Estado)` devolve `{Dados, Estado}` ou `stop` |

`Req.abort(Status)` sai da função na hora.

Uma resposta feita por `reply`, `render` ou `redirect` tem métodos, e cada um devolve outra:

```erlang
Req.render(vote, Valores).status(503).set_session(#{voter_id => Id}).add_header("Cache-Control", "no-store").
```

São `status`, `add_header`, `set_cookie`, `delete_cookie` e `set_session`. As funções de mesmo nome do `kylix_flash` recebem qualquer resposta: `kylix_flash:add_header(Resposta, Nome, Valor)`.

Um erro no programa vira 500, sem detalhes para o cliente, e vai para o log.

## Em pedaços

Um [fluxo do `kylix_stream`](STREAM.md) envia ou recebe dados de qualquer tamanho sem guardá-los na memória.

```erlang
-route({"/pods/<name>/log", [get], logs}).
-route({"/placar", [get], placar}).
-route({"/arquivos/<name>", [put], enviar}).

%% Para o cliente: um log que continua
logs(#{args := #{name := Nome}}) -> {stream, [{follow, arquivo(Nome)}]}.

%% Para o navegador: cada item vira um evento do EventSource
placar(_) -> {events, [{shared, votos:placar()}]}.

%% Do cliente: um arquivo de qualquer tamanho
enviar(Req) ->
    {ok, F} = file:open(destino(Req), [write, raw]),
    defer file:close(F),
    ok = kylix_stream:each(Req.incoming(), Pedaco -> ok = file:write(F, Pedaco)),
    {201, ""}.
```

| Forma | Efeito |
|---|---|
| `{stream, Fluxo}` | Os itens, que são textos ou bytes, um depois do outro. É texto puro, a não ser que os cabeçalhos digam outra coisa: `{200, [{"Content-Type", "video/mp4"}], {stream, Fluxo}}` |
| `{events, Fluxo}` | *Server-sent events*. Um item é um texto, ou um mapa, que vai como JSON. Depois de 15 segundos sem nada, sai um comentário que o navegador ignora, para a conexão não ser fechada no caminho |
| `Req.incoming()` | O corpo do pedido como a fonte de um fluxo. Aceita passos: `Req.incoming() ++ [lines]` |

- **O lado lento dita o ritmo.** Um cliente que lê devagar faz a fonte esperar, e uma função lenta faz quem envia esperar.
- O fluxo é fechado no fim, ou quando o cliente desiste.
- Uma falha depois do primeiro byte corta a conexão, e `close` recebe `{error, Motivo}`. Uma falha antes dele ainda é um 500.
- `incoming` não tem o limite de `max_content_length`. A partir dela, o `timeout` do servidor também não conta. Conte os bytes na sua função e devolva a sua resposta quando passar do que aceita; `{timeout, Ms}`, um passo do fluxo, limita a espera.
- Use `body()`, `form()` e `json()`, ou então `incoming()`. O corpo só pode ser lido de um jeito.

## Eventos

Um evento de uma rota tem o nome da função, um ponto e o nome do evento. Os do módulo inteiro são atributos.

```
-before → healthz.before → healthz → healthz.after → -after → envio → healthz.close
```

```erlang
-route({"/conta", [get], conta}).
-before(autorizar).
-export([autorizar/1, conta/1]).

autorizar(Req) -> Req.session()?."user" === undefined ? {401, "entre primeiro"} : ok.

conta(Req) -> Req.render(conta, Req.dados).
conta.before(Req) -> {ok, Req#{dados => contas:ler(Req.session()."user")}}.
conta.after(Resposta, _) -> Resposta.add_header("Cache-Control", "no-store").
```

| Evento | Recebe | Devolve |
|---|---|---|
| `f.before(Req)`, `-before(g)` | o pedido | `ok`, `{ok, Req}` com dados a mais, ou uma resposta. Com uma resposta, nem a função nem os outros `before` rodam |
| `f.after(Resposta, Req)`, `-after(g)` | a resposta, que já tem os métodos acima, e o pedido | a resposta, alterada ou não |
| `f.close(Motivo, Req)` | `done`, `gone` (o cliente desistiu) ou `{error, E}` | nada |

- `-before` roda em todo pedido, também nos arquivos estáticos e nos que não têm rota.
- `after` roda sempre, inclusive depois de um 401 ou de um 500, e antes do primeiro byte sair. O `f.after` só roda se o pedido chegou à rota `f`.
- `close` roda quando o corpo terminou de sair. Se o cliente desistiu, ela roda em outro processo: o do pedido já não existe.
- Os eventos não precisam estar no `-export`. As funções de `-before` e `-after` precisam.
- Em um `.erl`, o evento é a função `'conta.before'/1`, exportada, e o atributo é `-'after'(g)`.

Cada pedido já roda em um processo seu, criado pelo Cowboy, e os eventos são chamadas em sequência nele. O que vários pedidos compartilham fica em uma tabela ETS ou em um `gen_server` seu.

## WebSocket

Uma função com o método `socket` abre uma conexão que fica, com um processo e um estado seus, como em um `gen_server`. O que chega são os eventos dela.

```erlang
-route({"/salas/<int:id>/chat", [socket], conversa}).

conversa(#{args := #{id := Id}}) -> salas:entrar(Id, self()), {ok, Id}.

conversa.text(Texto, Id) -> salas:dizer(Id, Texto), {ok, Id}.
conversa.info({sala, Texto}, Id) -> {send, Texto, Id}.
conversa.close(_, Id) -> salas:sair(Id, self()).
```

| Evento | Quando |
|---|---|
| `f(Req)` | A conexão abriu. O estado nasce aqui |
| `f.text(Texto, Estado)`, `f.binary(Bytes, Estado)` | Chegou uma mensagem do cliente |
| `f.info(Mensagem, Estado)` | Chegou uma mensagem de outro processo |
| `f.timeout(Estado)` | Nada aconteceu no tempo pedido. Sem esta função, a conexão é encerrada |
| `f.close(Motivo, Estado)` | A conexão acabou: `done`, `gone` ou `{error, E}` |

| Resposta | Efeito |
|---|---|
| `{ok, Estado}` | Continua |
| `{send, Mensagem, Estado}` | Envia. A mensagem é um texto, um mapa, que vai como JSON, ou `{binary, Bytes}` |
| `{ok, Estado, Ms}`, `{send, Mensagem, Estado, Ms}` | O mesmo, e chama `timeout` se nada acontecer em `Ms` |
| `{stream, Fluxo, Estado}` | Envia os itens do fluxo aos poucos, e continua recebendo. No fim vem `info({stream, done}, Estado)`, ou `info({stream, {error, E}}, Estado)` |
| `{close, Estado}`, `{close, Mensagem, Estado}` | Encerra, depois de enviar a mensagem |

- **Quem envia rápido demais espera.** A próxima mensagem só é lida quando o evento anterior termina, e a memória não cresce.
- **Parar de ouvir:** quando o evento só repassa a mensagem a outro processo, e ele não dá conta, `kylix_flash:pause()` faz o cliente esperar, e `kylix_flash:resume()` volta a ouvir. As duas são chamadas dentro de um evento. O envio continua, e o que já tinha chegado ainda vem.
- **Recusar:** `f.before` e `-before` rodam antes de a conexão abrir, e podem devolver uma resposta comum, como `{403, "não"}`. Nesse caso `close` não é chamada.
- **Outros sites:** o navegador envia os cookies do usuário também quando a conexão é pedida por uma página de outro site. Por isso só é aceito o `Origin` do próprio endereço. Para aceitar outros, use a opção `origins => ["https://outro.com"]`, ou `any`. Atrás de um proxy que troca o `Host`, ela também é necessária.
- **Subprotocolo:** `Req.protocols()` dá os que o cliente oferece. Para escolher um, `f.before` devolve `{ok, Req#{protocol => P}}`.
- Uma conexão quieta não cai: a cada 25 segundos o servidor pergunta se o cliente ainda está lá. Ele tem 60 segundos para dar algum sinal.
- **Compressão:** desligada por padrão, porque gasta processador e memória. Com `compress => true`, o limite de tamanho vale para a mensagem já aberta.
- Uma mensagem pode ter até 1 MB, ou o que disser a opção `max_message`, em bytes. Um erro no programa encerra a conexão com o código 1011, sem detalhes, e vai para o log.
- O mesmo endereço pode ter uma função `get`, que é a página, e uma `socket`. Um `socket` não aceita outros métodos.
- Cada conexão aberta ocupa menos de 11 KB, medidos com 400 delas.

## O outro lado de um WebSocket

`kylix_flash:connect(Endereço, fun Módulo:função/1, Opções)` abre uma conexão com qualquer servidor de WebSocket. Os eventos e as respostas são os mesmos da seção anterior.

```erlang
-export([canal/1]).

iniciar(Token) ->
    kylix_flash:connect("wss://central.exemplo.com/agentes", fun ?MODULE:canal/1,
        #{headers => [{"Authorization", ["Bearer ", Token]}], retry => 5000}).

canal(_) -> {send, #{ola => node()}, pronto}.
canal.text(Texto, E) -> executar(Texto.from_json()), {ok, E}.
canal.info({resultado, R}, E) -> {send, R, E}.
canal.close(Motivo, _) -> logger:info("a conexão acabou: ~p", [Motivo]).
```

A função recebe `path`, `headers`, com os cabeçalhos da resposta do servidor, `protocol` e `args`.

| Opção | Efeito |
|---|---|
| `headers`, `protocols` | O que vai no pedido: cabeçalhos, e os subprotocolos que você aceita |
| `args` | Um valor seu, que a função recebe |
| `tls` | Opções do `ssl`, como `cacertfile`, ou `certfile` e `keyfile` para se identificar com um certificado |
| `retry => Ms` | Abre de novo, depois de `Ms`, sempre que a conexão cair ou não abrir. A função roda outra vez, com um estado novo. Só para quando um evento devolve `close` |
| `timeout => Ms` | O tempo para abrir. O padrão é 10 segundos |
| `ping => Ms` | De quanto em quanto tempo pergunta se o servidor ainda está lá. O padrão é 25 segundos. Sem nada de volta até a pergunta seguinte, a conexão é encerrada com `gone` |
| `max_message` | O tamanho da maior mensagem, em bytes. O padrão é 1 MB |
| `compress => true` | Comprime as mensagens, se o servidor aceitar |

- Devolve `{ok, Pid}` com a conexão aberta, ou `{error, Motivo}`; `{error, {status, 403}}` é uma recusa do servidor. Com `retry`, devolve `{ok, Pid}` logo, sem esperar, e as tentativas que falham vão para o log.
- O processo é ligado a quem chamou. O resto do programa fala com ele por mensagens, que chegam em `info`. `Pid ! {resultado, R}`, no exemplo.
- O certificado do servidor é conferido com as autoridades do sistema, a não ser que `tls` diga outra coisa.
- O lado lento dita o ritmo também aqui. No teste, 32 MB passam em cada sentido, com um lado que ouve devagar, e os dados na memória não chegam a 20 MB somando os dois lados.
- Precisa do [Gun](https://github.com/ninenines/gun), 2.9.0 ou mais novo, entre as dependências do programa. Só o `connect` o usa.

**Por dentro:** o Gun cuida da rede em um processo dele, e os eventos rodam em outro. Os dois lados do WebSocket usam as mesmas funções do `kylix_flash`, que transformam a resposta de um evento em comandos. O Gun só lê a mensagem seguinte depois do evento da anterior. Como ele recebe por mensagem o que deve enviar, o processo dos eventos espera por ele a cada 64 KB.

## O servidor

`kylix_flash:run(Módulo, Opções)` devolve `{ok, Porta}`, e `kylix_flash:stop(Nome)` encerra.

Uma aplicação grande pode ter vários módulos: `kylix_flash:run([api, terminal], Opções)`. É como se tudo estivesse em um só: `-before`, `-after` e `-errorhandler` de um valem para as rotas de todos, e os `before` rodam na ordem da lista. Se dois têm o mesmo `-errorhandler`, vale o primeiro.

| Opção | Efeito |
|---|---|
| `prefix => "/klink"` | Onde um proxy mostra o site. Todo endereço de `url_for` começa por ele. O pedido pode chegar com o prefixo ou já sem ele |
| `templates`, `static` | Pastas, no lugar das que o módulo declara |
| `port`, `ip`, `name` | Padrões: 8080, todos os endereços e `kylix_flash` |
| `tls => #{cert => Arquivo, key => Arquivo}` | HTTPS, com HTTP/2 para o navegador que o aceitar. O cookie da sessão passa a ser `Secure`. O mapa aceita outras opções do `ssl`. Se `key` for `{Tipo, Der}`, `cert` e `key` são o conteúdo, e não arquivos |
| `timeout => Ms` | Responde 503 ao pedido que não teve resposta nesse tempo, e encerra o processo dele. O envio do corpo não conta |
| `origins => [Origem]` ou `any` | Os outros sites que podem abrir um [WebSocket](#websocket) |
| `compress => true` | Comprime as mensagens de WebSocket (`permessage-deflate`) com o cliente que aceitar |
| `cowboy`, `handlers` | Opções do protocolo do Cowboy, e módulos seus dele |

Sem `timeout`, não há limite. Com ele, há um pequeno processo a mais por pedido em andamento. O `before` não roda para o 503, porque já rodou ou é ele que demora. O `after` e a página de `-errorhandler` rodam.

## Templates

São os do Jinja, a linguagem de templates do Flask: `{{ valor }}`, `{% if %}`, `{% for %}`, `{% extends %}`, `{% include %}`, macros e filtros. A linguagem, a segurança e as diferenças para o original estão em [TEMPLATES.md](TEMPLATES.md).

O módulo diz onde estão os templates e os arquivos do site:

```erlang
-route({"/", [get], index}).
-route({"/admin/users", [get], users}).
-templates("frontend/templates").
-static("frontend/static").

index(Req) -> Req.render(devices, #{devices => devices()}).
users(Req) -> Req.render("admin/users.html", #{users => users()}).
```

```html
{% extends "base.html" %}
{% block content %}
  <img src="{{ url_for('static', filename='img/logo.svg') }}">
  {% for d in devices %}<a href="{{ url_for('show', id=d.id) }}">{{ d.name }}</a>{% endfor %}
{% endblock %}
```

- `Req.render(devices, Valores)` mostra `devices.html`. Um template em outra pasta vai como texto: `"admin/users.html"`.
- Nos templates `.html`, todo valor é escapado. Os outros saem como são, com o tipo da extensão, e nunca como HTML.
- Todo template vê `url_for` e `request` (`method`, `path`, `args`, os da consulta, e `endpoint`, o nome da função que atende).
- `url_for('show', id=3)` procura a função nas rotas. Se dois módulos têm uma `show`, escreva `url_for('devices.show', id=3)`; no Erlang, `Req.url_for({devices, show}, #{id => 3})`.
- Uma aplicação tem uma pasta de cada tipo. Com vários módulos, só um deles a declara.
- Quem prefere pode passar as pastas em `run`: `#{templates => Pasta, static => Pasta}`.

**Enquanto você escreve o programa**, as pastas são lidas do disco, a partir de onde ele foi iniciado. A página seguinte já tem o que você mudou, e um erro aparece no log com o arquivo, a linha e a coluna.

**No [`kylix build`](EXECUTAVEL.md)**, os templates são compilados e os arquivos de `static` entram no executável. Ele roda em uma pasta vazia, sem os fontes e sem o compilador. Um template errado é um erro do build. Sem o `kylix build`, `kylix_flash:compile_templates(Pasta, shop_templates, Ebin)` grava o módulo dos templates do módulo `shop`, e é ele que o Flash usa quando existe.

Os arquivos de `static` saem em `/static/`, com o tipo da extensão, `nosniff` e um `ETag`: o navegador pergunta a cada vez, e só recebe de novo o que mudou. Um caminho com `..` recebe 404. Se ao lado de `x.css` houver um `x.css.gz`, que não seja mais antigo, ele é o que sai para quem aceita gzip (`Accept-Encoding`), com o seu próprio `ETag`. O `kylix build` cria o `.gz` dos arquivos de texto de 1 KB ou mais, quando ficam menores; fora dele, crie com `gzip -k`. Nada é comprimido durante o pedido. As páginas nunca são comprimidas: elas têm dados da sessão, e o tamanho da resposta ajudaria a adivinhá-los (o ataque BREACH).

## Sessão em um cookie

Esta sessão (`Req.session()`) fica no navegador, em um cookie assinado com HMAC-SHA256, com data e validade.

- **Assinada, não cifrada.** O usuário consegue ler o conteúdo, mas não alterar. Não guarde segredos nela.
- **Chave:** a opção `secret`, com 16 bytes ou mais. Uma lista permite trocar de chave: a primeira assina, e as outras ainda são aceitas.
- O cookie é `HttpOnly` e `SameSite=Lax`. Com HTTPS, use `cookie_secure => true`.
- A validade é de 31 dias, ou `session_lifetime` em segundos. Não há como cancelar uma sessão antes disso, a não ser trocando a chave.
- As chaves do mapa voltam como binários, pois o conteúdo é JSON.

`sign/3` e `unsign/4` assinam outros dados do mesmo jeito.

Esta sessão guarda dados do programa, e não diz quem é a pessoa. O login, com contas próprias ou com um servidor de identidade, está em [SECURITY.md](SECURITY.md#login-pelo-navegador-202): com ele, `Req.principal()` é quem entrou, [`session`](SECURITY.md#sessões-255) guarda dados no servidor e pode ser encerrada, e as rotas `/auth/login`, `/auth/callback`, `/auth/session` e `/auth/logout` são do framework.

## WSGI

Entre a aplicação e o servidor vale o contrato do WSGI 1.0 ([PEP 3333](https://peps.python.org/pep-3333/)), escrito em Erlang. Ele não executa programas Python.

```erlang
App = fun(Environ, StartResponse) ->
    StartResponse(<<"200 OK">>, [{<<"Content-Type">>, <<"text/plain">>}], undefined),
    [<<"ola\n">>]
end.
```

| Python | Aqui |
|---|---|
| `environ`, um `dict` | um mapa com as mesmas chaves, em binários |
| `start_response(status, headers, exc_info=None)` | `StartResponse/3`; `exc_info` é `undefined` ou `{Classe, Motivo, Pilha}` |
| `write` devolvido por ela | um fun de um argumento |
| um iterável de `bytes` | uma lista de binários, ou `{Next, Close}` |
| `wsgi.input`, `wsgi.errors` | mapas de funções: `read`, `readline`, `readlines`, `next`; `write`, `writelines`, `flush` |

- `kylix_flash:wsgi(Módulo, Opções)` faz de um módulo com rotas uma aplicação dessas. `run/2` aceita as duas formas.
- `run/2` com `handlers => [{Caminho, Módulo, Estado}]` atende esses caminhos com módulos do Cowboy, antes da aplicação. É o que um WebSocket usa, porque o contrato WSGI só tem pedido e resposta.
- Um *middleware* é uma função que recebe uma aplicação e devolve outra.
- `Close` é chamada uma vez, mesmo se o cliente for embora no meio.
- `validator(App)` fica entre o servidor e a aplicação e falha com `{wsgi, Texto}` se um dos dois quebrar uma regra, como o `wsgiref.validate` do Python.
- `request(App, Método, Caminho, Cabeçalhos, Corpo)` faz um pedido sem rede, para testes.

Se a resposta falhar depois de começar, a conexão é derrubada, para o cliente saber que ela não está completa.

## Testes

`kylix_request:new` faz um pedido sem servidor, e a função é chamada como qualquer outra:

```erlang
{201, _} = vote:index(kylix_request:new(post, "/", #{form => #{"vote" => "a"}})).
```

As opções são `form`, `json`, `body`, `headers`, `session`, `args`, `module` (o das rotas, para `url_for`) e as do `run`.

`make test-flash` e `make test-web` testam a biblioteca no Kylix e no Erlang oficial. O primeiro roda com e sem o Cowboy, e o segundo cuida das rotas junto da função, dos métodos, dos eventos e do WebSocket.

