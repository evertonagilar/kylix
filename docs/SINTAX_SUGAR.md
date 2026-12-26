# Propostas de Açúcar Sintático para `.ks` e `-grammar`

Documento de exploração para evoluir a ergonomia dos arquivos `.ks` (ver [ARQUITETURA.md, seção 4.4](ARQUITETURA.md#44-fontes-ks-açúcares-que-viram-erlang)) e do construto `-grammar` (ver [GRAMATICA.md](GRAMATICA.md)), mantendo o Kylix fiel ao modelo do Erlang.

## Princípios guia

Qualquer açúcar novo no `.ks` deve respeitar quatro regras que já definem o projeto:

1. **`.erl` continua Erlang puro.** Nenhuma extensão entra no compilador principal; tudo vive em [`lib/kylix_ks.erl`](../lib/kylix_ks.erl) e traduz para Erlang válido em OTP 27+.
2. **Tradução local e previsível.** Quem lê `.ks` consegue deduzir o `.erl` gerado sem precisar de macros arbitrárias nem expansão de AST estilo Elixir.
3. **Linhas preservadas.** A tradução não acrescenta nem remove quebras de linha, para que erros e *stack traces* continuem apontando para a linha exata do `.ks`.
4. **Zero conflito com sintaxe Erlang válida.** Se um operador novo exige heurística frágil para não quebrar código Erlang existente, melhor não adotar (ou adotar uma forma inequívoca).

---

## 1. Operadores de comparação e lógicos

Os operadores `=/=`, `=:=`, `/=` e `andalso` são uma das maiores barreiras visuais do Erlang — além de confundirem fácil quem vem (ou volta) de outras linguagens.

### Relembrando o significado de cada operador no Erlang

**Igualdade e diferença (exata vs. numérica):**

| Operador | Significado | Exemplo | Resultado |
| :--- | :--- | :--- | :--- |
| `=:=` | **Exatamente igual** (mesmo valor e mesmo tipo) | `1 =:= 1.0` | `false` |
| `=/=` | **Exatamente diferente** (negação de `=:=`) | `1 =/= 1.0` | `true` |
| `==` | **Igual com conversão numérica** (`integer` e `float` se equivalem) | `1 == 1.0` | `true` |
| `/=` | **Diferente com conversão numérica** (negação de `==`) | `1 /= 1.0` | `false` |

Na prática, em Erlang quase sempre queremos **igualdade exata** (`=:=` e `=/=`), porque evita surpresas com `1 == 1.0` (e em *pattern matching* `1` não casa com `1.0`). O `==` e `/=` só fazem sentido quando você quer de propósito tratar inteiros e floats como iguais.

**Ordenação:**

| Operador | Significado | Observação |
| :--- | :--- | :--- |
| `=<` | Menor ou igual | Em Erlang é `=<`, e não `<=` (porque `<=` é usado em *binary comprehensions*) |
| `>=` | Maior ou igual | Igual às outras linguagens |

**Lógicos (com curto-circuito vs. sem curto-circuito):**

| Operador | Significado | Curto-circuito? | Exemplo seguro? |
| :--- | :--- | :--- | :--- |
| `andalso` | **E lógico** | **Sim** (só avalia a direita se a esquerda for `true`) | `is_map(X) andalso map_size(X) > 0` (seguro) |
| `orelse` | **OU lógico** | **Sim** (só avalia a direita se a esquerda for `false`) | `X =:= undefined orelse X > 0` (seguro) |
| `and` | **E lógico** | **Não** (avalia os dois lados sempre!) | `is_map(X) and map_size(X) > 0` (**crasha** se `X` não for mapa!) |
| `or` | **OU lógico** | **Não** (avalia os dois lados sempre!) | `X =:= undefined or X > 0` (avalia os dois lados) |

Por isso, em Erlang moderno a regra de ouro é usar **`andalso` / `orelse`** quase sempre (e evitar `and` / `or`).

### Proposta

| `.ks` | `.erl` gerado | Significado | Conflito com Erlang? |
| :--- | :--- | :--- | :--- |
| `A === B` | `A =:= B` | Exatamente igual (valor e tipo) | Nenhum |
| `A !== B` | `A =/= B` | Exatamente diferente (valor ou tipo) | Nenhum |
| `A != B` | `A =/= B` *(ou `/=`, ver nota)* | Diferente | Nenhum (`=` não é unário após `!`) |

### Exemplo concreto

**Em `.ks`:**
```erlang
validar(User) when User.ativo andalso User.papel !== visitante ->
    case User.status != bloqueado andalso User.tentativas < 5 of
        true  -> ok;
        false -> {error, negado}
    end;
validar(_) ->
    {error, invalido}.
```

**Gerado em `.erl`:**
```erlang
validar(User) when map_get(ativo, User) andalso map_get(papel, User) =/= visitante ->
    case map_get(status, User) =/= bloqueado andalso map_get(tentativas, User) < 5 of
        true  -> ok;
        false -> {error, invalido}.
    end;
validar(_) ->
    {error, invalido}.
```

### Decisões e cuidados

- **`!=` deve virar `=/=` ou `/=`?**
  - Se virar `=/=` (igualdade exata), `1 != 1.0` é `true` — que é o comportamento esperado em quase todo código Erlang idiomático (onde `=:=` e `=/=` são a regra e `==`/`/=` são exceção numérica).
  - Se virar `/=` (como no Elixir), fica simétrico com `==`, mas induz o usuário a escrever comparações numéricas sem querer.
  - **Sugestão:** `!=` → `=/=` (ou oferecer apenas `===` / `!==` se quiser evitar qualquer surpresa com `==`).
- **Por que manter `andalso` / `orelse` (sem `&&` e `||`) e não incluir `<=`?**
  - `||` já é o separador de *comprehensions* (`[X || X <- L]`).
  - `&&` já é o separador de *zip generators* no OTP 28+ (`[A + B || A <- L1 && B <- L2]`).
  - `<=` já é o gerador de *binary comprehensions* (`<<X || <<X>> <= Bin>>`).
  - Manter `andalso` e `orelse` preserva a simetria entre os dois operadores lógicos e elimina qualquer conflito com a sintaxe do OTP 29.

---

## 2. Encadeamento estilo Java (`.metodo(...)`)

Em vez de aninhar chamadas (`string:uppercase(string:trim(S))`), criar variáveis intermediárias (`S1`, `S2`) ou adotar o operador `|>` do Elixir, o `.ks` pode usar **encadeamento com ponto**, no estilo do Java (e de *Uniform Function Call Syntax* em D/Nim).

Não há conflito com o acesso a mapas que o `.ks` já possui:
- `P.campo` (sem parênteses) continua sendo `map_get(campo, P)`.
- `P.metodo(...)` (com parênteses `(` logo após o nome) vira chamada encadeada.

### Exemplo concreto

**Em `.ks`:**
```erlang
resumo_pedidos(Pedidos) ->
    Pedidos
        .filter(P -> P.status === pago)
        .map(P -> P.total)
        .sum()
        .formatar_reais().

normalizar(Texto) ->
    Texto.trim().uppercase().
```

**Gerado em `.erl`:**
```erlang
resumo_pedidos(Pedidos) ->
    formatar_reais(
        lists:sum(
            lists:map(fun(P) -> map_get(total, P) end,
                lists:filter(fun(P) -> map_get(status, P) =:= pago end,
                    Pedidos)))).

normalizar(Texto) ->
    string:uppercase(string:trim(Texto)).
```

### Como funciona o despacho + verificação de tipos do Kylix

1. **Catálogo curto da stdlib do OTP** (traduzido já na ordem certa de argumentos):
   - **Listas / coleções:** `.filter(F)`, `.map(F)`, `.flatmap(F)`, `.fold(Acc, F)`, `.sort()`, `.sort(F)`, `.reverse()`, `.sum()`, `.take(N)`, `.any(F)`, `.all(F)`
   - **Texto:** `.trim()`, `.uppercase()`, `.lowercase()`, `.split(Sep)`, `.replace(A, B)`
   - **Polimórficos (via helper tipado de 2 linhas, como `'~f'/1`):** `.size()` (lista, mapa, binário, tupla) e `.filter`/`.map` (lista e mapa).
2. **Funções do próprio usuário e de qualquer módulo:**
   - `X.formatar_reais()` → `formatar_reais(X)` (função local do módulo)
   - `X.meu_mod:converter(brl)` → `meu_mod:converter(X, brl)` (função de outro módulo)
3. **Integração com o verificador de tipos do Kylix e Type Helpers:**
   - Como o `.erl` gerado chama diretamente `string:trim/1`, `lists:sum/1`, `lists:filter/2` (ou helpers com `-spec`), o verificador de tipos do próprio Kylix acusa **em tempo de compilação** se alguém chamar `.sum()` em um mapa, `.trim()` em um inteiro ou passar uma lambda com aridade errada.
   - A [seção 7](#7-type-helpers-oop-imutável-e-extensível) mostra como generalizar esse mecanismo com **Type Helpers** — eliminando o catálogo fixo e permitindo adicionar métodos tanto a tipos nativos quanto a tipos do usuário.

---

## 3. Evolução do acesso a mapas (`P.campo`)

> **Nota rápida sobre mapas no Erlang atual:** em 2014 (OTP 17) os mapas estavam recém-chegados. Desde o OTP 21 existe a BIF `map_get(Chave, Mapa)`, que funciona inclusive dentro de *guards* (`when map_get(idade, P) >= 18`) e lança `{badkey, Chave}` se a chave não existir. Já `maps:get(Chave, Mapa, Padrao)` devolve `Padrao` quando a chave falta (mas não pode ser usada em *guards*).

O `.ks` já oferece `P.endereco.cidade` → `map_get(cidade, map_get(endereco, P))`. Na prática, há três dores imediatas que aparecem logo depois disso:

### 3.1 Chaves binárias (`json:decode/1`)

A própria documentação avisa que `json:decode/1` devolve chaves binárias, fazendo `P.nome` falhar com `{badkey, nome}`.

**Em `.ks`:**
```erlang
%% Chave átomo (já existe)
Cidade = User.endereco.cidade,

%% Chave binária UTF-8 (proposta)
Nome = Payload."user"."name",
```

**Gerado em `.erl`:**
```erlang
Cidade = map_get(cidade, map_get(endereco, User)),
Nome = map_get(<<"name"/utf8>>, map_get(<<"user"/utf8>>, Payload)),
```

### 3.2 Valor padrão com `??`

Evita repetir `maps:get(chave, Mapa, Padrao)` e funciona bem em *guards* não sendo necessário — só em expressões.

**Em `.ks`:**
```erlang
Porta = Config.porta ?? 8080,
Host  = Payload."host" ?? ~"localhost",
```

**Gerado em `.erl`:**
```erlang
Porta = maps:get(porta, Config, 8080),
Host  = maps:get(<<"host"/utf8>>, Payload, <<"localhost"/utf8>>),
```

*(E para qualquer expressão que possa ser `undefined`: `Expr ?? Padrao` → `case Expr of undefined -> Padrao; '_ks_v' -> '_ks_v' end`, ou usando uma função auxiliar `'~??'/2` injetada no módulo como `'~f'/1`.)*

### 3.3 Acesso encadeado seguro (`?.`)

Quando um mapa aninhado pode não ter uma chave intermediária:

**Em `.ks`:**
```erlang
Cidade = User?.endereco?.cidade ?? ~"Desconhecida".
```

**Gerado em `.erl`:**
```erlang
Cidade = '~??'('~get'(cidade, '~get'(endereco, User)), <<"Desconhecida"/utf8>>).
```

Com um helper minúsculo injetado só quando usado (mesmo padrão de `'~f'/1` e `'~h'/1`):
```erlang
'~get'(K, M) when is_map(M) -> maps:get(K, M, undefined);
'~get'(_, _) -> undefined.

'~??'(undefined, Def) -> Def;
'~??'(V, _) -> V.
```

---

## 4. Lambdas curtas (estilo Java)

Em código funcional com `.filter(...)`, `.map(...)`, `.fold(...)` ou `lists:sort/2`, escrever `fun(X) -> ... end` o tempo todo gera muito ruído visual.

### Proposta principal — Seta estilo Java (`P -> Expr` e `(A, B) -> Expr`)

Dentro de argumentos de função (ou entre parênteses), uma variável ou tupla de parâmetros seguida de `->` e uma expressão única traduz diretamente para `fun(...) -> ... end`:

```erlang
%% .ks
Dobros = Numeros.map(X -> X * 2),
Pares  = Numeros.filter(X -> X rem 2 === 0),
Soma   = Numeros.fold(0, (X, Acc) -> X + Acc).

%% .erl gerado
Dobros = lists:map(fun(X) -> X * 2 end, Numeros),
Pares  = lists:filter(fun(X) -> X rem 2 =:= 0 end, Numeros),
Soma   = lists:foldl(fun(X, Acc) -> X + Acc end, 0, Numeros).
```

- **Sem conflito com Erlang:** em argumentos de função, `Var -> Expr` não existe em Erlang (a seta `->` só aparece dentro de `fun`, `case`, `if`, `receive`, `try` e cabeças de função).
- **Para lambdas com várias linhas ou múltiplas cláusulas:** continua usando o `fun(...) -> ... end` tradicional do Erlang.

*(Alternativa mais curta, caso queira algo ainda mais compacto para 1 argumento: captura `&(_ * 2)` → `fun('_ks_1') -> '_ks_1' * 2 end`.)*

---

## 5. Consultas estilo LINQ (`[from ... select ...]`) no lugar das compreensões

A sintaxe de compreensões do Erlang (`||`, `<-`, `<=`, `:=`) coloca o resultado antes da fonte dos dados e acumula símbolos pouco intuitivos — especialmente em mapas e binários. Além disso, operações rotineiras sobre coleções (`let`, ordenação, agrupamento, limite) obrigam a sair da compreensão e escrever `lists:sort`, `lists:foldl` e `lists:sublist` na mão.

Inspirado no **LINQ do C#**, o `.ks` pode usar uma única sintaxe declarativa com os próprios delimitadores do Erlang (`[ ]`, `#{ }`, `<< >>`), na **ordem natural de leitura** (fonte → filtros/transformações → projeção final). Ela **paga só pelo que usa**: nos casos simples, traduz 1:1 para uma compreensão nativa do Erlang sem nenhum *overhead*.

### Exemplos concretos

**Lista simples (substitui a compreensão comum — zero overhead):**
```erlang
%% .ks
[from X in Lista where X > 0 select X * 2]

%% .erl gerado
[X * 2 || X <- Lista, X > 0]
```

**Consulta completa com `let`, `orderby` e `limit`:**
```erlang
%% .ks
top_pedidos(Pedidos) ->
    [from P in Pedidos
     where P.status === pago
     let Total = P.subtotal + P.frete
     where Total >= 100
     orderby Total desc
     limit 10
     select #{cliente => P.cliente, total => Total}].

%% .erl gerado
top_pedidos(Pedidos) ->
    begin
        '_ks_q1' = [
            {Total, #{cliente => map_get(cliente, P), total => Total}}
            || P <- Pedidos,
               map_get(status, P) =:= pago,
               Total <- [map_get(subtotal, P) + map_get(frete, P)],
               Total >= 100
        ],
        '_ks_q2' = lists:sort(fun({A, _}, {B, _}) -> A >= B end, '_ks_q1'),
        [Item || {_, Item} <- lists:sublist('_ks_q2', 10)]
    end.
```

*(Nota: `Total <- [Expr]` é um truque padrão do Erlang que cria uma variável local dentro de uma compreensão e funciona em qualquer versão do OTP, permitindo usar `Total` nos `where` seguintes, no `orderby` e no `select`.)*

**Múltiplos `from` (produto cartesiano / *join*):**
```erlang
%% .ks
[from P in Pedidos, C in Clientes
 where P.cliente_id === C.id
 select {C.nome, P.total}]

%% .erl gerado
[{map_get(nome, C), map_get(total, P)}
 || P <- Pedidos, C <- Clientes, map_get(cliente_id, P) =:= map_get(id, C)]
```

**Agrupamento (`groupby`):**
Em Erlang puro, agrupar uma lista por chave exige escrever um `lists:foldl` com `maps:update_with`. Com `groupby`:
```erlang
%% .ks
#{from P in Pedidos
  where P.status === pago
  groupby P.categoria
  select P.total}

%% .erl gerado (usando helper '~group'/1 ou lists:foldl)
%% Resultado: #{eletronicos => [500, 1200], livros => [80, 45]}
lists:foldr(
    fun({K, V}, Acc) -> maps:update_with(K, fun(L) -> [V | L] end, [V], Acc) end,
    #{},
    [{map_get(categoria, P), map_get(total, P)} || P <- Pedidos, map_get(status, P) =:= pago]
)
```

**Mapa:**
```erlang
%% .ks
#{from K => V in Mapa where V > 0 select K => V * 2}

%% .erl gerado
#{K => V * 2 || K := V <- Mapa, V > 0}
```

**Binário:**
```erlang
%% .ks
<<from <<C>> in Bin where C >= $a andalso C =< $z select <<(C - 32)>>>>

%% .erl gerado
<< <<(C - 32)>> || <<C>> <= Bin, C >= $a andalso C =< $z >>
```

### Evolução futura: consultas sobre ETS

Como tabelas ETS são onipresentes em serviços Erlang/Kylix, a mesma sintaxe pode evoluir naturalmente para aceitar fontes ETS (traduzindo para `ets:foldl` ou `ets:select` com *match spec* quando o `where` usar apenas expressões de *guard*):

```erlang
[from {Id, P} in ets(pedidos)
 where P.status === pago
 orderby P.total desc
 limit 10
 select {Id, P.total}]
```

### Regras e cuidados

- **Sem conflito com listas normais:** `[from, bar]` continua sendo uma lista de átomos — o açúcar só dispara quando `from` logo após `[`, `#{` ou `<<` é seguido por `Padrão in Fonte`.
- **Sem conflito com `if ... end`:** filtros usam `where`, evitando qualquer colisão com palavras reservadas do Erlang.
- **Cláusulas suportadas:** `from` (1 ou mais), `where` (0 ou mais), `let` (0 ou mais), `orderby Expr [asc | desc]` (opcional), `groupby Expr` (opcional, em `#{...}`), `limit N` / `offset M` (opcionais) e `select Expr` (obrigatório).
- **Preservação de linhas:** em consultas de uma linha, o código gerado fica na mesma linha. Em consultas multilinha, como o `select` se move para a esquerda do `||` na compreensão gerada, é preciso cuidado com o mapeamento de linhas (via `-file` ou mantendo a correspondência por cláusula).

---

## 6. Repensando o `-grammar`

Hoje uma gramática no Kylix é escrita dentro de uma string tripla (ver [GRAMATICA.md](GRAMATICA.md)):

```erlang
-module(conf).
-compile({parse_transform, kylix_grammar}).
-grammar("""
conf      <- _ Ds:directive* => Ds ;
directive <- N:name As:arg* B:(";" _ => none / "{" _ Ds:directive* "}" _ => Ds) => node(N, As, B) ;

name "the name of a directive" <- <[a-z_]+> _ ;
arg "an argument"              <- <[^ \t\r\n;{}]+> _ ;
_                              <- ([ \t\r\n] / "#" [^\n]*)* ;
""").
```

### Problemas do formato atual

1. **Tudo vira uma string opaca:** editores não destacam sintaxe, não casam parênteses `(...)` nem verificam o código Erlang das ações `=> ...`.
2. **Escapes duplicados:** escrever aspas, contrabarras ou classes de caracteres (`[\n\r\t\\"]`) dentro de uma string Erlang é fácil de errar e difícil de ler.
3. **Validação tardia e acoplada:** erros na gramática só aparecem quando o `parse_transform` roda, e não há como validar ou testar a gramática de forma isolada.
4. **Boilerplate obrigatório:** todo módulo precisa repetir `-compile({parse_transform, kylix_grammar}).`.

Abaixo estão **três alternativas** — da mais integrada ao `.ks` até a mais modular.

---

### Alternativa A: Bloco `grammar ... end.` nativo no `.ks` (sem aspas)

O `kylix_ks` reconhece um bloco `grammar ... end.` diretamente no arquivo `.ks`, injeta `-compile({parse_transform, kylix_grammar}).` automaticamente e traduz o bloco para `-grammar(...)` preservando cada linha.

**Em `.ks`:**
```erlang
-module(conf).

grammar
    conf <- _ Ds:directive* => Ds;

    directive <- N:name As:arg* B:block => node(N, As, B);

    block <- ";" _                 => none
           / "{" _ Ds:directive* "}" _ => Ds;

    name "the name of a directive" <- <[a-z_]+> _;
    arg  "an argument"             <- <[^ \t\r\n;{}]+> _;
    _                              <- ([ \t\r\n] / "#" [^\n]*)*;
end.

node(N, As, none)  -> {N, As};
node(N, As, Block) -> {N, As, Block}.
```

**O que o `kylix erl` gera:**
- Injeta `-compile({parse_transform, kylix_grammar}).` na linha do cabeçalho.
- Emite `-grammar("...")` escapando automaticamente aspas e contrabarras, mantendo exatamente a mesma quebra de linha de cada regra.
- O próprio `kylix_ks` pode chamar a validação de `kylix_grammar` durante a tradução, acusando regra inexistente, recursão à esquerda ou ação inválida **na linha exata do `.ks`**.

**Prós:** zero escapes de string, elimina o `-compile(...)`, mantém gramática e ações juntas no mesmo arquivo, 100% compatível com o `kylix_grammar` atual.
**Contras:** editores genéricos de Erlang ainda não reconhecem sintaxe PEG dentro de `grammar ... end.`.

---

### Alternativa B: Arquivo dedicado `.kg` + referência `-grammar_file(...)`

Para gramáticas médias ou grandes (como JSON, SQL, `nginx.conf`), tirar a gramática do código Erlang e colocá-la em um arquivo `.kg` resolve a legibilidade e a validação de uma vez:

**`conf.kg`:**
```text
% Gramática de arquivo de configuração
conf      <- _ Ds:directive* => Ds ;
directive <- N:name As:arg* B:block => node(N, As, B) ;

block <- ";" _                     => none
       / "{" _ Ds:directive* "}" _ => Ds ;

name "the name of a directive" <- <[a-z_]+> _ ;
arg  "an argument"             <- <[^ \t\r\n;{}]+> _ ;
_                              <- ([ \t\r\n] / "#" [^\n]*)* ;
```

**`conf.ks` (ou `conf.erl`):**
```erlang
-module(conf).
-grammar_file("conf.kg").

node(N, As, none)  -> {N, As};
node(N, As, Block) -> {N, As, Block}.
```

**Ganhos imediatos:**
- Funciona tanto em `.ks` quanto em `.erl` (basta `kylix_grammar` suportar o atributo `-grammar_file("...")`, resolvendo o caminho relativo ao arquivo fonte).
- Zero aspas extras, zero escape duplo.
- Permite criar um comando dedicado de validação e teste rápido sem compilar o projeto inteiro:
  ```bash
  kylix grammar check conf.kg
  kylix grammar test conf.kg "server { listen 80; }"
  ```
- Facilita criar uma gramática TextMate/VS Code pequena só para `.kg`, dando *syntax highlighting* limpo para PEG.

---

### Alternativa C: Regras tipadas com ações separadas (sem misturar Erlang na regra)

Um incômodo sutil do formato atual é misturar código Erlang inline (`=> node(N, As, B)`) dentro das regras PEG. Uma melhoria complementar (que funciona tanto na Alternativa A quanto na B) é permitir **ações por convenção** ou **referência a função**:

```text
% Se uma regra chama uma função com a aridade das capturas nomeadas/posicionais:
directive <- name arg* block => node/3 ;
```

Ou até **ações implícitas por nome da regra** (opcional): se a regra `directive` não tem `=> ...` e o módulo define `directive/3`, o compilador liga automaticamente — mantendo a gramática 100% declarativa e todo o código Erlang dentro de funções normais (com *highlighting*, checagem de tipos do Kylix e testes unitários diretos!).

**Exemplo:**
```erlang
-module(conf).
-grammar_file("conf.kg").

%% Ações são funções Erlang comuns — checadas pelo verificador de tipos do Kylix!
-spec directive(binary(), [binary()], none | list()) -> tuple().
directive(N, As, none)  -> {N, As};
directive(N, As, Block) -> {N, As, Block}.
```

```text
%% conf.kg — gramática limpa, sem código Erlang embutido
conf      <- _ directive* ;
directive <- name arg* block => directive/3 ;
block     <- ";" _ => none
           / "{" _ Ds:directive* "}" _ => Ds ;

name "the name of a directive" <- <[a-z_]+> _ ;
arg  "an argument"             <- <[^ \t\r\n;{}]+> _ ;
_                              <- ([ \t\r\n] / "#" [^\n]*)* ;
```

---

### Recomendação para `-grammar`

Combinar as **Alternativas A + B + `=> fun/arity`**:
1. **Gramáticas pequenas (5–15 linhas):** bloco `grammar ... end.` no `.ks` (sem aspas, sem `-compile(...)`).
2. **Gramáticas maiores:** `-grammar_file("arquivo.kg").` (funciona em `.ks` e `.erl`, fácil de validar com `kylix grammar check`).
3. **Ações limpas:** suportar `=> nome/aridade` além de `=> Expressão`, incentivando manter a lógica em funções Erlang reais — onde o verificador de tipos do Kylix já atua.

---

## 7. Type Helpers: OOP imutável e extensível

O Kylix já possui o conceito de **Helpers** ([ARQUITETURA.md, seção 8.6](ARQUITETURA.md#86-helpers-trocar-funções-de-um-módulo-compilado)): módulos com `-helper(alvo)` que estendem ou substituem funções de outro módulo, com suporte a `inherited(...)`.

A evolução natural — inspirada diretamente nos *Type Helpers* do Delphi/Kylix (`TStringHelper`, `TIntegerHelper`), *Extension Methods* do C# e *Traits/Impl* do Rust — são os **Type Helpers** (`-type_helper(Tipo)`): módulos que adicionam **métodos a tipos**, entregando ergonomia de OOP **sem abrir mão da imutabilidade e da concorrência do Erlang**.

Em vez de a seção 2 depender de um catálogo fixo de métodos (`.filter`, `.trim`), **qualquer método passa a vir de um Type Helper** — inclusive os da biblioteca padrão e os do domínio da aplicação.

---

### 7.1 Estendendo tipos nativos (`list`, `binary`, `integer`, `map`)

Em todo Type Helper, o **primeiro parâmetro (`Self`)** recebe o valor sobre o qual o método foi chamado.

**Helper de listas (`list_helper.ks`):**
```erlang
-module(list_helper).
-type_helper(list).
-export([filter/2, map/2, flatmap/2, fold/3, sum/1, first/1, is_empty/1, join/2]).

filter(Self, Fun)       -> lists:filter(Fun, Self).
map(Self, Fun)          -> lists:map(Fun, Self).
flatmap(Self, Fun)      -> lists:flatmap(Fun, Self).
fold(Self, Acc, Fun)    -> lists:foldl(Fun, Acc, Self).
sum(Self)               -> lists:sum(Self).
first([H | _])          -> H;
first([])               -> undefined.
is_empty([])            -> true;
is_empty(_)             -> false.
join(Self, Sep)         -> iolist_to_binary(lists:join(Sep, Self)).
```

**Helper de strings binárias (`binary_helper.ks`):**
```erlang
-module(binary_helper).
-type_helper(binary).
-export([trim/1, uppercase/1, lowercase/1, split/2, contains/2, starts_with/2]).

trim(Self)             -> string:trim(Self).
uppercase(Self)        -> string:uppercase(Self).
lowercase(Self)        -> string:lowercase(Self).
split(Self, Sep)       -> string:split(Self, Sep, all).
contains(Self, Sub)    -> binary:match(Self, Sub) !== nomatch.
starts_with(Self, Pre) -> string:prefix(Self, Pre) !== nomatch.
```

**Helper de inteiros (`integer_helper.ks`):**
```erlang
-module(integer_helper).
-type_helper(integer).
-export([is_even/1, is_odd/1, clamp/3, to_binary/1, times/2]).

is_even(Self)          -> Self rem 2 === 0.
is_odd(Self)           -> Self rem 2 !== 0.
clamp(Self, Min, _) when Self < Min -> Min;
clamp(Self, _, Max) when Self > Max -> Max;
clamp(Self, _, _)      -> Self.
to_binary(Self)        -> integer_to_binary(Self).
times(Self, Fun)       -> [Fun(I) || I <- lists:seq(1, Self)].
```

**Helper de mapas (`map_helper.ks`):**
```erlang
-module(map_helper).
-type_helper(map).
-export([keys/1, values/1, merge/2, without/2, has_key/2]).

keys(Self)          -> maps:keys(Self).
values(Self)        -> maps:values(Self).
merge(Self, Outro)  -> maps:merge(Self, Outro).
without(Self, Ks)   -> maps:without(Ks, Self).
has_key(Self, K)    -> maps:is_key(K, Self).
```

**Uso no dia a dia (`.ks`):**
```erlang
%% Strings
Email = ~"  Ana@Exemplo.COM  ".trim().lowercase(),
Valido = Email.contains(~"@") andalso Email.starts_with(~"ana"),

%% Inteiros
Nota = 120.clamp(0, 100),             %% 100
Texto = Nota.to_binary(),             %% <<"100">>
Pares = [1, 2, 3, 4, 5, 6].filter(N -> N.is_even()),

%% Listas + Strings
Csv = [~"ana", ~"joao", ~"bia"].map(N -> N.uppercase()).join(~", "),
%% <<"ANA, JOAO, BIA">>

%% Mapas
Limpo = Config.without([senha, token]).merge(#{env => prod}).
```

---

### 7.2 Tipos do usuário: OOP imutável (estilo Builder / Entidade)

Um Type Helper pode mirar em um **tipo do usuário** — seja um *record* (`#pedido{}` / Native Record do OTP 29) ou um **mapa tipado** com chave `'__type__' => pedido` (similar a *structs* do Elixir).

```erlang
-module(pedido_helper).
-type_helper(pedido).          %% casa com #{'__type__' := pedido} ou #pedido{}
-export([novo/2, adicionar_item/3, aplicar_desconto/2, subtotal/1, total/1, esta_pago/1, pagar/1]).

%% Construtor
novo(Cliente, Frete) ->
    #{'__type__' => pedido,
      cliente    => Cliente,
      frete      => Frete,
      desconto   => 0.0,
      itens      => [],
      status     => aberto}.

%% Métodos "mutadores" são imutáveis: devolvem o novo valor
adicionar_item(Self, Nome, Preco) ->
    Self#{itens => [#{nome => Nome, preco => Preco} | Self.itens]}.

aplicar_desconto(Self, Valor) when Valor >= 0 ->
    Self#{desconto => Self.desconto + Valor}.

pagar(Self) when Self.status === aberto ->
    Self#{status => pago}.

%% Métodos de consulta
subtotal(Self) ->
    Self.itens.map(I -> I.preco).sum().

total(Self) ->
    max(0.0, Self.subtotal() + Self.frete - Self.desconto).

esta_pago(Self) ->
    Self.status === pago.
```

**Uso fluente (`.ks`):**
```erlang
-module(loja).
-use_helper([pedido_helper]).
-export([exemplo/0]).

exemplo() ->
    Pedido = pedido_helper:novo(~"Ana", 25.0)
        .adicionar_item(~"Teclado", 300.0)
        .adicionar_item(~"Mouse", 120.0)
        .aplicar_desconto(20.0)
        .pagar(),

    ~f"Cliente: {{Pedido.cliente}} | Total: R$ {{Pedido.total():.2f}} | Pago: {{Pedido.esta_pago()}}".
    %% <<"Cliente: Ana | Total: R$ 425.00 | Pago: true">>
```

Repare que `Pedido` continua sendo um mapa imutável comum do Erlang: pode ser enviado em mensagens entre processos, guardado em ETS e inspecionado com `io:format("~p", [Pedido])` sem nenhuma mágica escondida.

---

### 7.3 Polimorfismo (vários tipos com os mesmos métodos)

Como o despacho pode olhar o tipo do valor (`'__type__'` ou tag do record), tipos diferentes podem implementar os **mesmos métodos** — sem precisar de herança nem hierarquia de classes:

```erlang
-module(fatura_helper).
-type_helper(fatura).
-export([nova/2, total/1, descricao/1]).

nova(Numero, Valor) ->
    #{'__type__' => fatura, numero => Numero, valor => Valor}.

total(Self)     -> Self.valor.
descricao(Self) -> ~f"Fatura #{{Self.numero}}".
```

```erlang
-module(assinatura_helper).
-type_helper(assinatura).
-export([nova/3, total/1, descricao/1]).

nova(Plano, Mensalidade, Meses) ->
    #{'__type__' => assinatura, plano => Plano, mensalidade => Mensalidade, meses => Meses}.

total(Self)     -> Self.mensalidade * Self.meses.
descricao(Self) -> ~f"Assinatura {{Self.plano}} ({{Self.meses}}x)".
```

**Consumindo uma lista heterogênea (`.ks`):**
```erlang
-module(financeiro).
-use_helper([pedido_helper, fatura_helper, assinatura_helper]).
-export([fechar_mes/1]).

fechar_mes(Cobrancas) ->
    %% Cobrancas pode misturar pedidos, faturas e assinaturas na mesma lista!
    TotalGeral = Cobrancas.map(C -> C.total()).sum(),
    Linhas     = Cobrancas.map(C -> ~f"- {{C.descricao()}}: R$ {{C.total():.2f}}").join(~"\n"),
    ~f"{{Linhas}}\nTotal: R$ {{TotalGeral:.2f}}".
```

---

### 7.4 Estendendo ou substituindo métodos com `inherited`

Reaproveitando o mecanismo de `-helper` que o Kylix já tem, é possível customizar um Type Helper sem alterar o módulo original (por exemplo, regra de negócio de cliente VIP ou auditoria):

```erlang
-module(pedido_vip_helper).
-helper(pedido_helper).
-replace([total/1, pagar/1]).
-export([total/1, pagar/1]).

%% Frete grátis para pedidos acima de R$ 200
total(Self) ->
    Base = inherited(Self),
    case Self.subtotal() >= 200.0 of
        true  -> Base - Self.frete;
        false -> Base
    end.

%% Registra log antes de concluir o pagamento
pagar(Self) ->
    io:format("Pagando pedido de ~ts~n", [Self.cliente]),
    inherited(Self).
```

---

### 7.5 Como funciona a tradução (`.ks` → `.erl`) e o despacho

Há dois casos — e o compilador pode combinar os dois (**despacho híbrido**):

#### Caso 1: Tipo conhecido em tempo de compilação (custo ZERO)
Quando o verificador de tipos do Kylix (ou um `-spec`) conhece o tipo da variável ou expressão:
```erlang
%% .ks
-spec dobrar([integer()]) -> [integer()].
dobrar(Nums) -> Nums.map(N -> N * 2).

%% Compilado diretamente (zero overhead em runtime):
dobrar(Nums) -> list_helper:map(Nums, fun(N) -> N * 2 end).
```
Se alguém tentar chamar `Nums.trim()`, o verificador de tipos acusa **erro de compilação** (`list_helper` não exporta `trim/1`).

#### Caso 2: Tipo dinâmico em runtime (listas mistas, `receive`, `json:decode`)
Quando o tipo não pode ser provado estaticamente (como `C` em `fechar_mes/1` acima), o `.ks` gera uma chamada para um despachante leve em Erlang puro (`kylix_type_helper`), mantendo compatibilidade inclusive com o Erlang oficial:

```erlang
%% .ks
C.total()

%% .erl gerado
kylix_type_helper:call(C, total, [])
```

Por baixo dos panos, `kylix_type_helper:call/3` é simples e previsível:
```erlang
type_of(#{'__type__' := T}) when is_atom(T) -> T;
type_of(M) when is_map(M)                   -> map;
type_of(L) when is_list(L)                  -> list;
type_of(B) when is_binary(B)                -> binary;
type_of(I) when is_integer(I)               -> integer;
type_of(F) when is_float(F)                 -> float;
type_of(T) when is_tuple(T), tuple_size(T) >= 1, is_atom(element(1, T)) ->
    element(1, T);   %% records tradicionais (#pedido{})
type_of(T) when is_tuple(T)                 -> tuple.
```
A partir do átomo do tipo, ele consulta a tabela de helpers ativos (ou o mapa de helpers declarados via `-use_helper([...])` no módulo) e invoca `HelperMod:Metodo(Valor, Args...)`. Na Kylix VM, isso ainda pode ganhar um *inline cache* por instrução no futuro.

### Ativação explícita (sem surpresas)

Seguindo a mesma regra de segurança do `-helper` atual do Kylix:
- **Helpers padrão** (`list`, `binary`, `integer`, `map`) ficam disponíveis por padrão em `.ks`.
- **Helpers do usuário** entram por declaração explícita no módulo (`-use_helper([pedido_helper, fatura_helper]).`) ou ativação global da aplicação (`kylix_helper:load(pedido_helper)`). Assim nenhuma biblioteca externa altera o comportamento de tipos do seu código sem você saber.

---

## 8. Resumo: esforço vs. impacto

| Proposta | Complexidade | Impacto no dia a dia | Risco de ambiguidade |
| :--- | :--- | :--- | :--- |
| `===`, `!==`, `!=` | Muito baixa (troca de tokens em `kylix_ks`) | Alto | Baixo (só definir `!=` → `=/=` vs `/=`) |
| `P."chave"` (chave binária) | Baixa (extensão de `P.campo`) | Alto (JSON) | Nenhum |
| `??` e `?.` em mapas | Baixa (helper `'~get'`/`'~??'`) | Alto | Nenhum |
| Encadeamento estilo Java `.metodo(...)` | Média (`kylix_ks` + despacho) | Muito alto | Nenhum (`(` diferencia de `P.campo`) |
| Lambda estilo Java `P -> Expr` / `(A, B) -> Expr` | Média (em `kylix_ks`) | Muito alto | Baixo (dentro de argumentos/parênteses) |
| Consultas estilo LINQ `[from ... select ...]` | Média/Alta (cláusulas `where`/`let`/`orderby`/`groupby`/`limit`) | Muito alto | Baixo (só após `[`, `#{`, `<<`) |
| `-grammar_file("x.kg")` | Baixa (em `kylix_grammar.erl`) | Alto | Nenhum |
| Bloco `grammar ... end.` | Média (em `kylix_ks.erl`, antes do `erl_scan`) | Alto | Baixo (só no nível de topo do módulo) |
| Ação `=> func/N` na gramática | Baixa (em `kylix_grammar.erl`) | Médio/Alto | Nenhum |
| Type Helpers (`-type_helper(Tipo)`) | Média (`kylix_type_helper` + integração opcional com verificador de tipos) | Transformador (OOP imutável) | Nenhum (`-use_helper` explícito) |
