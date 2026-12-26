# kylix_flash

O `kylix_flash` é um microframework web no estilo do Flask. Fica em [`lib/kylix_flash.ks`](../lib/kylix_flash.ks), na aplicação `kylix`, e também funciona no Erlang oficial. O servidor HTTP é o Cowboy. O Kylix não o inclui: o `kylix build` o baixa e compila sozinho ([DEPENDENCIAS.md](DEPENDENCIAS.md)), e nos outros casos o seu projeto precisa trazê-lo. O [kylix_voting_app](https://github.com/evertonagilar/kylix_voting_app) é um exemplo completo.

```erlang
-module(hello).
-export([index/1, item/1]).
-route({"/", [get], index}).
-route({"/item/<int:id>", [get, delete], item}).

index(_Req) -> kylix_flash:render(index, #{name => <<"Ana">>}).
item(#{method := M, args := #{id := Id}}) -> #{method => M, id => Id}.
```

```erlang
{ok, 8080} = kylix_flash:run(hello, #{port => 8080, templates => "templates", static => "static", secret => Chave}).
```

## Rotas

`-route({Caminho, Métodos, Função})` é um atributo comum do Erlang. A função é exportada e recebe um argumento, o pedido.

| Parte do caminho | Aceita | Valor em `args` |
|---|---|---|
| `texto` | esse texto | |
| `<nome>` | um trecho, sem `/` | binário |
| `<int:nome>` | só algarismos | inteiro |
| `<path:nome>` | o resto do caminho, com `/` | binário |

- Vale a rota mais exata: texto, depois `int`, `nome` e `path`. A ordem no arquivo não importa.
- `HEAD` e `OPTIONS` são automáticos. Método errado dá 405 com `Allow`.
- Se só existe `/dir/`, um pedido a `/dir` é redirecionado para lá.
- `-errorhandler({404, Função})` troca a página de um erro.
- `url_for(Função, #{id => 3})` monta o endereço. O que não faz parte do caminho vai para a consulta. Para arquivos, `url_for(static, #{filename => <<"a.css">>})`.

## O pedido

É um mapa com `method`, `path`, `args`, `query` (a consulta) e `environ`. O resto vem por funções, e o corpo só é lido quando pedido:

| Função | Devolve |
|---|---|
| `header(Nome, Req)`, `cookie(Nome, Req)` | binário ou `undefined` |
| `form(Req)` | mapa dos campos de um formulário. Só `application/x-www-form-urlencoded`: envio de arquivos não é suportado |
| `json_body(Req)` | o valor do JSON |
| `body(Req)` | o corpo |
| `session(Req)` | mapa da sessão |

Um corpo maior que `max_content_length` (1 MB) dá 413; um tipo errado, 415; um corpo inválido, 400.

## A resposta

| A função devolve | Resposta |
|---|---|
| `{safe, Html}`, como o de `~h"..."` em um [arquivo `.ks`](ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang) | HTML |
| texto (binário ou lista) | texto puro (`text/plain`). O navegador não o lê como HTML, então um valor do usuário não vira `<script>` |
| `render(Nome, Valores)` | o template `Nome.html` |
| mapa, ou `json(Valor)` | JSON |
| `{Status, Resposta}`, `{Status, Cabeçalhos, Resposta}` | a mesma, com esse status |
| `redirect(Endereço)` | 302 |
| `stream(Next)` | em partes: `Next()` devolve `{Dados, Next}` ou `done`. É texto puro, a não ser que os cabeçalhos digam outra coisa |
| `events(Passo, Estado)` | *server-sent events*: `Passo(Estado)` devolve `{Dados, Estado}` ou `stop` |

`abort(Status)` sai da função na hora. `add_header`, `set_cookie`, `delete_cookie` e `set_session` recebem uma resposta e devolvem outra. Um erro no programa vira 500, sem detalhes para o cliente, e vai para o log.

## Templates

São os do [`kylix_template`](GRAMATICA.md#templates), com uma diferença: **todo valor é escapado para HTML**. Para inserir HTML pronto, use `{safe, Html}`; o resultado de `render` já é assim, e um template pode entrar em outro.

```html
<ul>{{ {safe, [["<li>", kylix_template:html(I)] || I <- Items]} }}</ul>
```

Com a opção `templates`, os arquivos são lidos na partida. Para produção, `compile_templates(Pasta, Saída)` gera um módulo `nome_html` de cada um, e o programa dispensa os arquivos e o compilador.

## Sessão

A sessão fica no navegador, em um cookie assinado com HMAC-SHA256, com data e validade.

- **Assinada, não cifrada.** O usuário consegue ler o conteúdo, mas não alterar. Não guarde segredos nela.
- **Chave:** a opção `secret`, com 16 bytes ou mais. Uma lista permite trocar de chave: a primeira assina, e as outras ainda são aceitas.
- O cookie é `HttpOnly` e `SameSite=Lax`. Com HTTPS, use `cookie_secure => true`.
- A validade é de 31 dias, ou `session_lifetime` em segundos. Não há como cancelar uma sessão antes disso, a não ser trocando a chave.
- As chaves do mapa voltam como binários, pois o conteúdo é JSON.

`sign/3` e `unsign/4` assinam outros dados do mesmo jeito.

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

`make test-flash` roda no Kylix e no Erlang oficial, com e sem o Cowboy.
