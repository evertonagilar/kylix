# Complemento de Açúcar Sintático para `.ks`

Este documento complementa [SINTAX_SUGAR.md](SINTAX_SUGAR.md) com ideias adicionais levantadas na sequência da discussão, mantendo o arquivo original intacto para a implementação da primeira fase.

---

## 1. Ranges (`A..B`, `A...B`) e pertencimento (`in`)

Em Erlang, gerar uma sequência numérica exige `lists:seq(1, 10)` (que inclusive gera erro se `Inicio > Fim`), e testar se um número está dentro de uma faixa exige repetir a variável (`Nota >= 0 andalso Nota =< 10`).

Inspirado em Ruby (e Rust/Kotlin), o `.ks` pode oferecer **ranges** tanto em expressões quanto em *guards*.

### Sintaxe e tradução

| `.ks` | Significado | `.erl` gerado |
| :--- | :--- | :--- |
| `A..B` | Intervalo **inclusivo** (`A` até `B`) | `'~range'(A, B)` *(ou `lists:seq(A, B)` quando constantes válidas)* |
| `A...B` | Intervalo **exclusivo** (`A` até `B - 1`) | `'~range'(A, B - 1)` |
| `X in A..B` | Pertence ao intervalo inclusivo (funciona em *guards*!) | `(X >= A andalso X =< B)` |
| `X in A...B` | Pertence ao intervalo exclusivo (funciona em *guards*!) | `(X >= A andalso X < B)` |
| `X not in A..B` | Fora do intervalo | `(X < A orelse X > B)` |

### Exemplos concretos

**Em *guards* (clareza imediata):**
```erlang
%% .ks
classificar(Nota) when Nota in 9..10 -> excelente;
classificar(Nota) when Nota in 7...9 -> bom;
classificar(Nota) when Nota in 0...7 -> recuperacao;
classificar(_)                       -> invalida.

%% .erl gerado
classificar(Nota) when (Nota >= 9 andalso Nota =< 10) -> excelente;
classificar(Nota) when (Nota >= 7 andalso Nota < 9) -> bom;
classificar(Nota) when (Nota >= 0 andalso Nota < 7) -> recuperacao;
classificar(_) -> invalida.
```

**Com consultas LINQ (`[from ... select ...]`) e Type Helpers:**
```erlang
%% .ks
Quadrados = [from N in 1..10 where N.is_even() select N * N],
Paginas   = (1..TotalPaginas).map(P -> ~f"/pagina/{{P}}"),
```

**Helper `'~range'/2` (seguro quando `Inicio > Fim`):**
Diferente de `lists:seq(5, 1)` que lança `function_clause`, o helper devolve lista vazia `[]` quando `A > B`:
```erlang
'~range'(A, B) when A =< B -> lists:seq(A, B);
'~range'(_, _) -> [].
```

### Extensão do `in` para listas, mapas, binários e *guards*

O mesmo operador `in` (e `not in`) pode ir além de ranges, funcionando com listas, mapas e binários — inclusive dentro de *guards* quando a lista é literal:

**Em *guards* (onde `lists:member/2` não é permitido no Erlang!):**
```erlang
%% .ks
autorizar(Role) when Role in [admin, editor, mod] -> ok;
autorizar(_) -> {error, negado}.

%% .erl gerado
autorizar(Role) when (Role =:= admin orelse Role =:= editor orelse Role =:= mod) -> ok;
autorizar(_) -> {error, negado}.
```

**Em expressões (qualquer lista, mapa ou binário):**
```erlang
%% .ks
TemChave = host in Config,
TemErro  = ~"erro" in Mensagem,
Permitido = Id not in Bloqueados.

%% .erl gerado (usando helper '~in'/2)
TemChave = '~in'(host, Config),
TemErro  = '~in'(<<"erro"/utf8>>, Mensagem),
Permitido = not '~in'(Id, Bloqueados).
```

```erlang
'~in'(X, L) when is_list(L)   -> lists:member(X, L);
'~in'(K, M) when is_map(M)    -> maps:is_key(K, M);
'~in'(S, B) when is_binary(B) -> binary:match(B, S) =/= nomatch.
```

### Sem conflito com Erlang
- No Erlang, `..` só existe dentro de definições de tipo (`-type`, `-spec`), nunca em expressões ou *guards*.
- `in` só aparece dentro de `[from ... in ...]` ou em `Expr in Colecao/Range`, sem conflitar com o átomo `in` isolado.

---

## 2. Métodos expressivos estilo `Enumerable` (via Type Helpers)

Em vez de criar sintaxe nova para cada operação sobre coleções, o `list_helper` (ver [SINTAX_SUGAR.md, seção 7](SINTAX_SUGAR.md#7-type-helpers-oop-imutável-e-extensível)) pode incorporar os métodos mais úteis do `Enumerable` do Ruby — todos em Erlang puro, legíveis de bater o olho:

| Método | O que faz | Exemplo em `.ks` | Resultado |
| :--- | :--- | :--- | :--- |
| `.compact()` | Remove todos os `undefined` | `[1, undefined, 2, undefined].compact()` | `[1, 2]` |
| `.uniq()` | Remove duplicados mantendo a ordem | `[3, 1, 3, 2, 1].uniq()` | `[3, 1, 2]` |
| `.tally()` | Conta ocorrências em um mapa | `[a, b, a, c, a].tally()` | `#{a => 3, b => 1, c => 1}` |
| `.partition(F)` | Separa em `{Passaram, Rejeitados}` | `[1, 2, 3, 4].partition(N -> N.is_even())` | `{[2, 4], [1, 3]}` |
| `.chunk(N)` | Divide a lista em lotes de tamanho `N` | `[1, 2, 3, 4, 5].chunk(2)` | `[[1, 2], [3, 4], [5]]` |
| `.tap(F)` | Executa `F(Self)` (ex: log/debug) e devolve o próprio `Self` | `L.filter(...).tap(X -> io:format("~p~n", [X])).sum()` | Soma, imprimindo o intermediário |
| `.then(F)` | Aplica `F(Self)` e devolve o resultado | `Pedido.total().then(T -> ~f"R$ {{T:.2f}}")` | `<<"R$ 425.00">>` |

### Implementação de referência (Erlang puro)

```erlang
%% Extensões em list_helper.ks
compact(Self) ->
    [X || X <- Self, X =/= undefined].

uniq(Self) ->
    lists:uniq(Self).   %% nativo no OTP 25+

tally(Self) ->
    lists:foldl(fun(X, Acc) ->
        maps:update_with(X, fun(N) -> N + 1 end, 1, Acc)
    end, #{}, Self).

partition(Self, Fun) ->
    lists:partition(Fun, Self).

chunk([], _) -> [];
chunk(Self, N) when N > 0 ->
    {Lote, Resto} = split_at(N, Self, []),
    [Lote | chunk(Resto, N)].

split_at(0, Resto, Acc)     -> {lists:reverse(Acc), Resto};
split_at(_, [], Acc)        -> {lists:reverse(Acc), []};
split_at(N, [H | T], Acc)   -> split_at(N - 1, T, [H | Acc]).

%% Disponíveis em qualquer tipo (via any_helper ou fallback do despachante)
tap(Self, Fun) ->
    Fun(Self),
    Self.

then(Self, Fun) ->
    Fun(Self).
```

### Exemplo combinando tudo (`.ks`)

```erlang
relatorio_acessos(Logs) ->
    Logs
        .map(L -> L?.usuario?.pais)
        .compact()
        .tap(Paises -> io:format("Acessos válidos: ~p~n", [length(Paises)]))
        .tally().
%% Exemplo de saída: #{<<"BR">> => 142, <<"PT">> => 28, <<"US">> => 15}
```

---

## 3. Operador ternário (`Cond ? A : B`)

Para escolhas curtas de valor em uma linha, evita a verbosidade de `case Cond of true -> A; false -> B end` (e funciona com qualquer expressão em `Cond`, ao contrário do `if` do Erlang que só aceita *guards*).

### Exemplos concretos

```erlang
%% .ks
Rotulo = Pedido.esta_pago() ? ~"Pago" : ~"Pendente",
Taxa   = Valor > 100 ? 0.0 : 15.0,
Total  = Ativo ? lists:sum(Valores) : 0.

%% .erl gerado
Rotulo = case pedido_helper:esta_pago(Pedido) of true -> <<"Pago"/utf8>>; false -> <<"Pendente"/utf8>> end,
Taxa   = case Valor > 100 of true -> 0.0; false -> 15.0 end,
Total  = case Ativo of true -> lists:sum(Valores); false -> 0 end.
```

### Por que não conflita com macros (`?MAX`) nem com `mod:func()`?

- **Macros (`?MAX`, `?MODULE`)** aparecem sempre em posição de **prefixo** (início de expressão, depois de `=`, `(`, `,`, `+`, `->`).
- **Ternário (`?`)** aparece sempre em posição **infixa** (logo depois de uma expressão completa, onde o Erlang nunca aceita `?`).
- Como `kylix_ks` traduz `.ks` → `.erl` **antes** do pré-processador de macros, o `?` do ternário já vira `case ... end` antes de qualquer macro ser expandida.
- Quanto ao `:`, o tradutor ignora `:` pertencentes a chamadas de módulo (`Nome:Nome(`) e especificações binárias (`<<X:8>>`), reconhecendo apenas o `:` separador no nível do ternário.

---

## 4. Parâmetros com valor padrão (`Param ?= Valor`)

Em Erlang (assim como no Java com sobrecarga de métodos), oferecer valores padrão para os últimos argumentos de uma função exige escrever várias funções *wrapper* repetitivas.

### Exemplo concreto

**Em `.ks`:**
```erlang
-export([conectar/1, conectar/2, conectar/3]).

conectar(Host, Porta ?= 5432, Timeout ?= 5000) ->
    gen_tcp:connect(Host, Porta, [], Timeout).
```

**Gerado em `.erl`:**
```erlang
-export([conectar/1, conectar/2, conectar/3]).

conectar(Host) -> conectar(Host, 5432, 5000).
conectar(Host, Porta) -> conectar(Host, Porta, 5000).
conectar(Host, Porta, Timeout) ->
    gen_tcp:connect(Host, Porta, [], Timeout).
```

**Uso:**
```erlang
conectar("localhost"),               %% usa Porta=5432, Timeout=5000
conectar("localhost", 5433),         %% usa Timeout=5000
conectar("localhost", 5433, 1000).   %% tudo explícito
```

### Por que `?=` e não `=`?
Em Erlang, `conectar(Host, Porta = 5432)` já é sintaxe válida e significa *pattern matching* ("só aceite esta cláusula se o argumento passado for exatamente `5432`"). O operador `?=` deixa explícito que se trata de valor padrão quando o argumento é omitido, sem qualquer conflito com o Erlang.

---

## 5. Conjuntos literais (`#{a, b, c}`) e `set_helper` (inspirado no Delphi/Pascal)

Em Erlang puro, manipular conjuntos exige chamadas verbosas ao módulo `sets` (`sets:from_list/2`, `sets:union/2`, `sets:intersection/2`, `sets:subtract/2`, `sets:is_element/2`, `sets:is_subset/2`). Desde o OTP 24, porém, o formato padrão do `sets` (`version => 2`) **já é um mapa `#{Elem => []}`**, com busca em $O(1)$.

Em Erlang válido, `#{...}` **sem `=>` nem `:=`** nunca é sintaxe válida — então `#{a, b, c}` fica 100% livre para ser um **conjunto literal** no `.ks`, compatível direto com o `sets` do OTP 29.

### Exemplos concretos

**Criação e pertencimento $O(1)$ com `in` / `not in`:**
```erlang
%% .ks
Permissoes = #{admin, editor, viewer},
Extras     = #{editor, auditor},

PodeEditar = editor in Permissoes,
NaoEhGuest = guest not in Permissoes.

%% .erl gerado (100% compatível com `sets` v2 do OTP 29)
Permissoes = #{admin => [], editor => [], viewer => []},
Extras     = #{editor => [], auditor => []},

PodeEditar = maps:is_key(editor, Permissoes),
NaoEhGuest = not maps:is_key(guest, Permissoes).
```

**Operações de conjunto via `set_helper`:**
```erlang
%% .ks
Todas    = Permissoes.union(Extras),        %% #{admin, editor, viewer, auditor}
Comuns   = Permissoes.intersect(Extras),    %% #{editor}
Apenas   = Permissoes.diff(Extras),         %% #{admin, viewer}
Expand   = Permissoes.add(suporte),         %% #{admin, editor, viewer, suporte}
Reduzido = Permissoes.remove(viewer),       %% #{admin, editor}
Contem   = #{editor}.is_subset(Permissoes). %% true

%% .erl gerado
Todas    = sets:union(Permissoes, Extras),
Comuns   = sets:intersection(Permissoes, Extras),
Apenas   = sets:subtract(Permissoes, Extras),
Expand   = sets:add_element(suporte, Permissoes),
Reduzido = sets:del_element(viewer, Permissoes),
Contem   = sets:is_subset(#{editor => []}, Permissoes).
```

**Em *guards* (estilo Pascal/Delphi):**
```erlang
%% .ks
eh_vogal(C) when C in #{$a, $e, $i, $o, $u} -> true;
eh_vogal(_) -> false.

%% .erl gerado
eh_vogal(C) when (C =:= $a orelse C =:= $e orelse C =:= $i orelse C =:= $o orelse C =:= $u) -> true;
eh_vogal(_) -> false.
```

**Implementação de referência (`set_helper.ks`):**
```erlang
-module(set_helper).
-type_helper(set).   %% compatível com sets v2 (#{Elem => []})
-export([union/2, intersect/2, diff/2, add/2, remove/2, is_subset/2, to_list/1]).

union(Self, Outro)     -> sets:union(Self, Outro).
intersect(Self, Outro) -> sets:intersection(Self, Outro).
diff(Self, Outro)      -> sets:subtract(Self, Outro).
add(Self, Elem)        -> sets:add_element(Elem, Self).
remove(Self, Elem)     -> sets:del_element(Elem, Self).
is_subset(Self, Outro) -> sets:is_subset(Self, Outro).
to_list(Self)          -> sets:to_list(Self).
```

*(Nota: o conjunto vazio `sets:new([{version, 2}])` é idêntico a `#{}` no OTP 29. Os nomes `.union`, `.intersect`, `.diff`, `.add`, `.remove` e `.is_subset` não colidem com os métodos de `map_helper`.)*

---

## 6. Limpeza automática de recursos (`defer` e `endscope`)

Em Erlang puro, abrir dois ou mais recursos (arquivos, sockets, transações) e garantir fechamento mesmo em caso de exceção exige aninhar vários blocos `try ... after ... end`.

Há duas formas complementares de resolver isso no `.ks`:

### 6.1 `defer` (no lado de quem usa)

Inspirado no RAII do C++ e no `defer` de Go/Zig, coloca o fechamento logo abaixo da abertura, sem aninhar blocos:

```erlang
%% .ks
copiar(Origem, Destino) ->
    {ok, In} = file:open(Origem, [read]),
    defer file:close(In),
    {ok, Out} = file:open(Destino, [write]),
    defer file:close(Out),
    transferir(In, Out).

%% .erl gerado (fechamento em ordem inversa / LIFO)
copiar(Origem, Destino) ->
    {ok, In} = file:open(Origem, [read]),
    try
        {ok, Out} = file:open(Destino, [write]),
        try
            transferir(In, Out)
        after
            file:close(Out)
        end
    after
        file:close(In)
    end.
```

### 6.2 `endscope` (no lado de quem declara o recurso)

Uma ideia ainda mais direta: a própria função que **cria** o recurso declara qual função deve ser chamada automaticamente ao sair do escopo de quem a invocou — assim o chamador **nunca esquece** de fechar:

```erlang
%% Em meu_arquivo.ks — quem declara o recurso define o cleanup:
open(Path, Modes) endscope close ->
    file:open(Path, Modes).

close({ok, Fd}) -> file:close(Fd);
close(_)        -> ok.
```

```erlang
%% Em quem usa — sem try/after nem defer manual:
ler_tudo(Path) ->
    Res = meu_arquivo:open(Path, [read]),
    processar(Res).

%% .erl gerado:
ler_tudo(Path) ->
    Res = meu_arquivo:open(Path, [read]),
    try
        processar(Res)
    after
        try meu_arquivo:close(Res) catch _:_ -> ok end
    end.
```

**Detalhes importantes de implementação:**
- O `try ... catch _:_ -> ok end` em volta do `close` dentro do `after` garante que um recurso já fechado (ou um `{error, enoent}`) nunca mascare uma exceção levantada no corpo da função.
- Quem implementa `close/1` também trata o caso de o recurso já ter sido fechado explicitamente antes do fim do escopo.
- **Caso de escape:** se a função chamadora retornar o próprio recurso (ex: uma função *factory* `abrir_log() -> meu_arquivo:open(...)`) ou enviá-lo para outro processo (`Pid ! Fd`), o compilador precisa evitar fechar o recurso que escapou do escopo (ou restringir `endscope` a variáveis locais que não aparecem no retorno).

---

## 7. Diretiva `safecall` (funções de fronteira sem exceção)

Inspirada na diretiva `safecall` do Delphi (usada em fronteiras de DLL/COM para converter exceções em códigos de retorno), a diretiva `safecall` no `.ks` garante que a função nunca propague exceções, devolvendo sempre **`{ok, Valor} | {error, Reason}`**.

### Exemplos concretos

```erlang
%% .ks
-spec ler_numero(binary()) -> {ok, integer()} | {error, term()}.
ler_numero(Bin) safecall ->
    binary_to_integer(Bin).

-spec ler_config(file:filename()) -> {ok, map()} | {error, term()}.
ler_config(Path) safecall ->
    {ok, Bin} = file:read_file(Path),
    json:decode(Bin).
```

**Gerado em `.erl`:**
```erlang
-spec ler_numero(binary()) -> {ok, integer()} | {error, term()}.
ler_numero(Bin) ->
    try
        case binary_to_integer(Bin) of
            {ok, _} = Ok     -> Ok;
            {error, _} = Err -> Err;
            Valor            -> {ok, Valor}
        end
    catch
        _:Reason -> {error, Reason}
    end.
```

### Detalhes e boas práticas

- **Sem embrulhar duas vezes:** se o corpo já devolveu `{ok, X}` ou `{error, E}`, o resultado passa direto (não vira `{ok, {ok, X}}`).
- **Integração com `-spec`:** como `Reason` em uma exceção Erlang pode ser um átomo (`badarg`, `enoent`) ou uma tupla (`{badmatch, ...}`, `{badkey, ...}`), o tipo de retorno compatível com o verificador de tipos do Kylix é `{ok, Tipo} | {error, term()}`.
- **Use nas fronteiras, não em tudo:** na lógica interna de processos OTP supervisionados, vale a filosofia *"Let it crash"* do Erlang (deixar bugs derrubarem o processo para o supervisor reiniciar limpo e registrar o *stack trace*). O `safecall` é ideal para fronteiras externas: handlers HTTP (`kylix_flash`), leitura de JSON/arquivos, parsers e adaptadores externos.

---

## 8. Critérios de design (o que ficou de fora de propósito)

Para manter o `.ks` legível, previsível e fiel ao Erlang, registramos também o que foi avaliado e **descartado**:

| Ideia avaliada | Motivo da recusa |
| :--- | :--- |
| **Macros arbitrárias estilo Elixir (`defmacro`/`quote`)** | Exige dependências de tempo de compilação, higiene de escopo e quebra a simplicidade do compilador em 3 arquivos e a tradução texto→texto do `kylix_ks`. Os casos úteis já são cobertos por açúcares fixos, atributos (`-route`, `-grammar_file`), Type Helpers e `parse_transform`. |
| **OOP tradicional (classes mutáveis + herança)** | Estado mutável quebra o modelo de concorrência da BEAM; herança profunda adiciona complexidade sem ganho. Dados imutáveis + Type Helpers + processos OTP (`gen_server`) entregam encapsulamento, encadeamento e polimorfismo de forma mais limpa. |
| **Operadores `&&`, `\|\|` e `<=`** | Conflitam com sintaxe válida do OTP 29 (`&&` em *zip generators*, `\|\|` em *comprehensions*, `<=` em geradores binários). Manter `andalso`, `orelse` e `=<` preserva simetria e compatibilidade total. |
| **Pipe `\|>` com placeholder `_`** | Menos natural para quem vem de Java/C# do que `.metodo(...)` com lambdas `P -> Expr`. |
| **Atalho implícito de chaves em mapas (`#{nome:, idade:}`)** | Pouco expressivo: esconde a ligação entre o átomo `nome` e a variável `Nome`. Escrever `#{nome => Nome, idade => Idade}` deixa o código claro de ler à primeira vista. |
| **Sufixos `?` e `!` em métodos (estilo Ruby `empty?`, `save!`)** | Conflitam diretamente com macros (`?MAX`) e envio de mensagem (`Pid ! Msg`) do Erlang. |
| **Comparações encadeadas (`0 =< X < 10`, estilo Python)** | Pouco intuitiva na leitura rápida; `X in 0..10` ou `X >= 0 andalso X < 10` são mais claros. |
| **Indentação significativa / *truthiness* implícita (estilo Python)** | Quebram o modelo baseado em tokens do `kylix_ks` e a clareza de booleanos estritos (`true`/`false`) do Erlang. |
| ***Slicing* de listas `L[1:5]` / `L[-2:]` (estilo Python)** | Listas em Erlang são *1-based* e $O(n)$, enquanto binários são *0-based*. Métodos explícitos (`.take(N)`, `.drop(N)`) evitam confusão. |
| **Bloco `with` e propriedades sem `()` (estilo Delphi)** | `with` oculta de onde vem cada campo; propriedades sem `()` escondem execução de código atrás de uma sintaxe de leitura de campo. Manter `P.campo` (dado) separado de `P.metodo()` (função) é mais claro. |
| **Exportação implícita `pub` (estilo Delphi/Rust)** | Manter `-export([...])` no topo do módulo preserva o índice claro da API pública do módulo. |
| **Sobrecarga de operadores, templates e `-alias` (estilo C++)** | Sobrecarga arbitrária (`operator+`, `operator<<`) torna a leitura opaca; templates não cabem no modelo simples do Kylix; `-alias` não trouxe ganho suficiente frente à clareza do nome real do módulo. |
