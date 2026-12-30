# Templates

O Kylix traz a linguagem de templates do [Jinja 3.1](https://jinja.palletsprojects.com/en/3.1.x/templates/), a mesma do Flask. Não há Python: o template vira código Erlang, dentro do programa.

```html
<h1>{{ title }}</h1>
{% for device in devices if device.enabled %}
  <li>{{ device.name }}: {{ "no ar" if device.online else "parado" }}</li>
{% else %}
  <p>Nenhum dispositivo.</p>
{% endfor %}
```

```erlang
{ok, Html} = kylix_template:render(Texto, #{title => "Rede", devices => [#{name => "casa", enabled => true, online => true}]}).
```

Quem escreve um site usa os templates pelo [Flash](FLASH.md#templates). Este documento mostra a linguagem, a API e o que é diferente do original.

## Páginas com partes

Uma página estende a base e preenche os blocos dela. Um macro é uma função que escreve HTML.

```html
{# base.html #}
<title>{% block title %}KLink{% endblock %}</title>
{% include "partials/sidebar.html" %}
<main>{% block content %}{% endblock %}</main>
```

```html
{# partials/cards.html #}
{% macro card(title, value) %}<article><h2>{{ title }}</h2><strong>{{ value }}</strong></article>{% endmacro %}
```

```html
{# devices.html #}
{% extends "base.html" %}
{% from "partials/cards.html" import card %}
{% block title %}Dispositivos | {{ super() }}{% endblock %}
{% block content %}{{ card("Dispositivos", devices|length) }}{% endblock %}
```

O nome de um template é o caminho a partir da pasta deles, também dentro de um `include`: `partials/cards.html`, e nunca `../cards.html`.

## API

| Função | Uso |
|---|---|
| `render(Texto, Valores, Opções)` | Um texto usado uma vez: `{ok, Iodata}` ou `{error, Erro}` |
| `prepare(Texto, Opções)` | Lê o texto uma vez e devolve `{ok, Fun}`. `Fun(Valores)` dá a página |
| `prepare(Arquivos, Opções)` | O mesmo para vários templates: `Fun(Nome, Valores)` |
| `files(Pasta)` | Os templates de uma pasta e das que estão dentro dela: `#{"base.html" => Texto}` |
| `load(Módulo, Arquivos, Opções)` | Cria e carrega um módulo com `render(Nome, Valores)`. É cerca de 20 vezes mais rápido que `prepare` |
| `compile(Módulo, Arquivos, Opções)` | O mesmo, mas devolve o `.beam`, para gravar |
| `format(Erro)` | O erro para pessoas, com o arquivo, a linha e a coluna |
| `vars(Texto, Nomes)` | Outra coisa: textos com `$nome`, como os do nginx. Veja [Gramáticas](GRAMATICA.md#textos-com-nome) |

As opções, todas opcionais:

| Opção | Efeito |
|---|---|
| `autoescape` | `true`, `false` ou `by_name`: só nos templates `.html`, `.htm`, `.xhtml`, `.xml` e `.svg`. O padrão é `false` para um texto solto e `by_name` para arquivos |
| `trim_blocks`, `lstrip_blocks`, `keep_trailing_newline` | As do Jinja, para o espaço em volta das tags |
| `filters`, `tests` | Os do programa: `#{"money" => {shop, money}}`. `{{ x\|money(2) }}` chama `shop:money(X, 2)` |

### Os valores

| Kylix | No template |
|---|---|
| `"texto"` (binário UTF-8) e átomos | texto. `online` é igual a `"online"` |
| inteiro, `float`, `true`, `false` | o mesmo |
| `null`, `none` | `none` |
| `undefined` | um nome que não existe |
| lista e tupla | o mesmo. Em `.ks`, `"abc"` já é texto UTF-8 (use `~s"abc"` para lista de códigos) |
| mapa | dicionário. `d.nome` procura a chave `nome` e depois `"nome"`; com as duas, vale o átomo |
| `{safe, Html}` | HTML pronto, que não é escapado |
| função | função. `{function, fun(Args, Nomes) -> … end}` recebe também os argumentos com nome |

Nenhum átomo é criado com dados: uma chave que chega de fora continua binário.

### Os erros

Um template mal escrito é um valor, `{error, #{line, column, message, …}}`:

```
devices.html:12:9: expected an expression, found "%}"
    {% if %}
          ^
```

O que dá errado com os valores é uma exceção: `error:{template, 'UndefinedError', "'dict object' has no attribute 'b'"}`. O nome é o que o Jinja usa. Em um template compilado, o rastro mostra o arquivo e a linha dele.

## Segurança

- **Template é código do programa.** Nunca monte um template com o que um usuário enviou. Os valores, sim, podem vir de qualquer lugar.
- **O escape vale para HTML e para atributos entre aspas:** `<a title="{{ x }}">`. Sem aspas, `<a title={{ x }}>`, um espaço no valor cria outro atributo.
- **Endereços:** o escape não impede `javascript:` em `<a href="{{ x }}">`. Confira no programa o endereço que veio de fora.
- **Dentro de `<script>`**, use `{{ dados|tojson }}`, que escreve `<`, `>`, `&` e `'` como códigos. Nunca `{{ x }}` sozinho.
- **`safe` e `{safe, _}`** são só para HTML do próprio programa.
- Um template não chama módulos Erlang. Ele vê os valores que recebeu, os filtros e as funções deste documento.
- `files/1` não segue um link que sai da pasta, e ignora arquivos com nome começado por ponto.
- Templates que se chamam sem fim param com `RecursionError`, depois de 400 níveis. Um laço grande não tem limite: confira o tamanho dos dados.

## Conformidade com o Jinja

O juiz é o Jinja 3.1.6 original, com MarkupSafe 3.0.3, em um contêiner usado só nos testes. São 855 casos em [`test/jinja/cases`](../test/jinja/cases), e o resultado é comparado byte a byte, também nos espaços e nas classes de erro. Cada caso roda duas vezes, interpretado e compilado, no Kylix e no Erlang oficial.

```sh
make test-template                 # o Kylix responde como está nos casos
make jinja-cases CHECK=--check     # os casos são mesmo o que o Jinja original responde
```

Hoje **849 são idênticos** e 6 são diferentes de propósito. O motivo de cada um está em [`known.json`](../test/jinja/known.json), e a suíte falha se aparecer outra diferença ou se uma destas deixar de existir.

| Recurso | Situação | Casos |
|---|---|---|
| Textos, números, listas, dicionários, tuplas, todos os operadores, fatias, `if` em linha | Suportado | `literals`, `operators`, `access`, `corners` |
| `if`, `for` com `else`, filtro, `recursive` e todos os campos de `loop` | Suportado | `if`, `for`, `corners` |
| `set`, `set` em bloco, `with`, `namespace`, escopo | Suportado | `set`, `scope` |
| Espaços: `-`, `+`, `trim_blocks`, `lstrip_blocks`; `raw`; comentários | Suportado | `whitespace`, `raw` |
| `extends` (também com um valor, ou dentro de `if`), `block`, `scoped`, `required`, `super`, `self` | Suportado | `inheritance`, `pages` |
| `include` com lista, `ignore missing` e `without context`; `import` e `from` | Suportado | `include`, `pages` |
| `macro`, `call`, `caller`, `varargs`, `kwargs`; `filter`; `autoescape`; `print` | Suportado | `macros`, `corners`, `escape` |
| Os 54 filtros da documentação | Suportado. `random` só tem teste próprio, porque muda a cada vez | `filters_*`, `corners` |
| Os 39 testes, com os nomes alternativos | Suportado | `tests`, `corners` |
| `range`, `dict`, `namespace`, `cycler`, `joiner`, `lipsum` | Suportado | `corners` |
| Métodos do Python em textos, listas e dicionários | Parcial: os que não mudam o valor, como `x.split(",")`, `d.items()` e `"{}".format(x)`. `lista.append(x)` é um erro que mostra a alternativa | `corners` |
| `%` e `.format` | Parcial: os formatos usuais, sem `*` na largura | `corners` |
| Extensões: `do`, `trans`, `break` e `continue`, `debug` | Pendente. São opcionais também no Jinja | — |
| Outros delimitadores, comandos por linha, `StrictUndefined`, templates assíncronos | Pendente | — |

O que é diferente:

- **A ordem de um dicionário é a das chaves**, e não a de criação: um mapa do Erlang não guarda essa ordem. Se ela importa, use uma lista de pares.
- **`{{ d.items }}`** dá a chave `items`, se houver. No Jinja seria o método, e o laço falharia. `d.items()` é igual nos dois.
- `{{ range(3) }}` mostra a lista `[0, 1, 2]`.
- Não há infinito nos números: a página para com `OverflowError`.
- Uma palavra reservada como nome, `{{ and }}`, é erro de sintaxe.
- `attr` dá as chaves de um dicionário, e não os métodos de um texto.
- `{{ "<a>"|safe ~ x }}` continua seguro também quando tudo é constante. O Jinja esquece isso no caso das constantes.

## Do Flask para o Kylix

| Flask | Kylix |
|---|---|
| `render_template("devices.html", devices=d)` | `Req.render(devices, #{devices => d})` |
| `render_template("admin/users.html")` | `Req.render("admin/users.html")` |
| pasta `templates/` | `-templates("templates").` no módulo |
| `url_for("static", filename="css/a.css")` | o mesmo, no template |
| `url_for("users.show", id=3)`, com *blueprint* | `url_for("users.show", id=3)`, com o módulo |
| `request.path`, `request.args`, `request.method`, `request.endpoint` | os mesmos. `endpoint` é o nome da função que atende, sem o do módulo. Os outros campos não existem |
| `session`, `g`, `get_flashed_messages` | não existem: passe o que a página precisa |
| `@app.template_filter` | opção `filters` do `kylix_template` |

## Tamanho e tempo

Uma página com 100 linhas de tabela, um laço, um `if` e um filtro por linha, em um núcleo:

| | µs por página |
|---|---|
| Kylix, compilado | 192 |
| Kylix, interpretado | 4.700 |
| Jinja 3.1.6 original, em CPython | 175 |

O original escapa os textos com uma extensão em C. `kylix_template_test:speed()` repete a medida.
