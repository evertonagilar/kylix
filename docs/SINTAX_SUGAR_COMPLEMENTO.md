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

### Sem conflito com Erlang
- No Erlang, `..` só existe dentro de definições de tipo (`-type`, `-spec`), nunca em expressões ou *guards*.
- `in` só aparece dentro de `[from ... in ...]` ou logo antes de `A..B` / `A...B`, sem conflitar com o átomo `in` isolado.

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

## 3. Critérios de design (o que ficou de fora de propósito)

Para manter o `.ks` legível, previsível e fiel ao Erlang, registramos também o que foi avaliado e **descartado**:

| Ideia avaliada | Motivo da recusa |
| :--- | :--- |
| **Macros arbitrárias estilo Elixir (`defmacro`/`quote`)** | Exige dependências de tempo de compilação, higiene de escopo e quebra a simplicidade do compilador em 3 arquivos e a tradução texto→texto do `kylix_ks`. Os casos úteis já são cobertos por açúcares fixos, atributos (`-route`, `-grammar_file`), Type Helpers e `parse_transform`. |
| **OOP tradicional (classes mutáveis + herança)** | Estado mutável quebra o modelo de concorrência da BEAM; herança profunda adiciona complexidade sem ganho. Dados imutáveis + Type Helpers + processos OTP (`gen_server`) entregam encapsulamento, encadeamento e polimorfismo de forma mais limpa. |
| **Operadores `&&`, `\|\|` e `<=`** | Conflitam com sintaxe válida do OTP 29 (`&&` em *zip generators*, `\|\|` em *comprehensions*, `<=` em geradores binários). Manter `andalso`, `orelse` e `=<` preserva simetria e compatibilidade total. |
| **Pipe `\|>` com placeholder `_`** | Menos natural para quem vem de Java/C# do que `.metodo(...)` com lambdas `P -> Expr`. |
| **Atalho implícito de chaves em mapas (`#{nome:, idade:}`)** | Pouco expressivo: esconde a ligação entre o átomo `nome` e a variável `Nome`. Escrever `#{nome => Nome, idade => Idade}` deixa o código claro de ler à primeira vista. |
| **Sufixos `?` e `!` em métodos (estilo Ruby `empty?`, `save!`)** | Conflitam diretamente com macros (`?MAX`) e envio de mensagem (`Pid ! Msg`) do Erlang. |
