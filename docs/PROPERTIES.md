# Kylix Typed Properties (`#185`)

**Typed Properties** permitem declarar `getter/1`, `setter/2` e propriedades calculadas (virtuais) diretamente em tipos de mapa (`-type`) e records (`-record`) em arquivos `.ks`, mantendo 100% da imutabilidade, representação nativa de mapas/records e interoperabilidade com Erlang/OTP — **sem classes, sem herança, sem objetos proxy em runtime e sem mudanças na VM**.

---

## 1. Propriedades armazenadas em mapas (`:=` e `=>`)

Em um `-type` de mapa (com ou sem parênteses `()`), qualquer campo armazenado pode declarar um bloco `{ ... }` com `setter/2`, `getter/1` ou ambos, inclusive com múltiplas cláusulas e guardas:

```erlang
-type nome() :: string()
    where byte_size(Value) in 1..200.

-type contato() :: #{
    name := nome() {
        setter(_, NewValue) -> NewValue.trim()
    },
    phone := string() {
        setter(_, NewValue) -> NewValue.trim()
    },
    nickname => string() {
        setter(_, NewValue) -> NewValue.trim();
        getter(Value) -> ~f"@{{Value}}"
    }
}.
```

Uso:

```erlang
C  = #{name => "  Ana Silva  ", phone => "  99999-1234  "} as contato(),
"Ana Silva" = C.name,
undefined   = C?.nickname,

C2 = C#{name := "  Carlos  "},
"Carlos"    = C2.name,
"Ana Silva" = C.name,                %% imutável

C3 = C2#{nickname => "  Carlao  "},
"@Carlao"   = C3.nickname,           %% passa pelo getter/1
"Carlao"    = maps:get(nickname, C3). %% valor raw canônico armazenado
```

### Ordem do pipeline de inicialização (`as`) e escrita

```text
entrada raw
   │
   ▼  conversão para tipo-base (sem aplicar `where` prematuramente)
   │
   ▼  setter(OldValue, ConvertedValue)   (OldValue = undefined na inicialização)
   │
   ▼  validação canônica do retorno contra o tipo declarado + `where`
   │
   ▼  validação do `where` composto (se houver no tipo de mapa)
   │
   ▼  mapa/record nativo imutável de valores canônicos
```

- Se o valor de entrada for `"   "`, o `setter` produz `""` e a validação pós-setter rejeita contra `nome()` (`byte_size(Value) in 1..200`) com `{badtype, #{path => [name], hook => setter, ...}}`.
- `as` **nunca** pula setters mesmo quando o valor raw já passa no teste estrutural do mapa.
- `--checks off` / `-checks(off).` **não** desabilita setters, getters nem validação explícita de `as` (eles fazem parte da semântica da operação).
- `X is T` / `X is not T` continuam testes não-modificadores: **nunca** executam setters ou getters.

---

## 2. Propriedades calculadas (virtuais) com `::`

Propriedades calculadas usam `::` e exigem um `getter(Self)`:

```erlang
-type contato() :: #{
    name  := nome() { setter(_, V) -> V.trim() },
    phone := string(),
    display :: string() {
        getter(Self) -> ~f"{{Self.name}} <{{Self.phone}}>"
    },
    shout :: string() {
        getter(Self) -> Self.display.upper()
    }
}.
```

Garantias:
- **Somente leitura na v1:** definir `setter/2`, atribuir em `X#{display := ...}` ou enviar a chave virtual no input de `as` é rejeitado (em compilação para `setter`/escrita, e em runtime com `computed_property_read_only` no `as`).
- **Nunca materializada:** `maps:is_key(display, C)` é `false`, `map_size(C)` conta apenas campos armazenados, `=:=`, `term_to_binary/1` e ETS veem exatamente o mapa Erlang nativo.
- **Detecção estática de ciclos:** dependências cíclicas diretas (`c -> c`) ou indiretas (`x -> y -> x`) entre propriedades calculadas falham em tempo de compilação.

---

## 3. Propriedades em records (`-record`)

Funciona tanto na sintaxe moderna (`-record state { ... }.`) quanto na tradicional (`-record(state, { ... }).`):

```erlang
-record state {
    name: string = "default" {
        setter(_, NewValue) -> NewValue.trim()
    },
    rv: non_neg_integer = 0 {
        setter(undefined, NewValue) -> NewValue;
        setter(OldValue, NewValue) when NewValue >= OldValue -> NewValue;
        setter(_, _) -> error(invalid_resource_version)
    },
    label :: string {
        getter(Self) -> ~f"{{Self.name}}@v{{Self.rv}}"
    }
}.
```

- **Layout nativo preservado:** `label :: string` não adiciona elemento à tupla (`tuple_size(S0) =:= 3`, `{state, <<"node-1">>, 1}`).
- **Atualizações:** `S0{rv += 1}` e `S1#state{rv = 5}` passam `OldValue` raw para `setter/2`, avaliam o receptor uma única vez e rejeitam regressões (`S2{rv = 3}` levanta `error(invalid_resource_version)`).

---

## 4. Atualizações aninhadas, `?.`, índices literais e Query

- **Caminhos aninhados:** `Config#{server.host := "  0.0.0.0  ", server.port := 9090}` propaga o tipo estático de `server` (`server_config`), executa o setter de `host` e valida o refinement `port_num` de `port` atomicamente.
- **Navegação segura (`?.`):** em `contato() | undefined`, `None?.display` retorna `undefined` sem chamar o getter, e `Some?.nickname` retorna `undefined` quando a chave opcional está ausente; porém erros reais levantados por um getter **não** são silenciados como `undefined`.
- **Índice literal (`X[key]`):** em contexto tipado, `C[nickname]` e `C[display]` invocam os getters da propriedade estática reconhecida (sem bypass acidental).
- **Kylix Query (`from` e `lazy from`):** `[from C in Agenda order by C.name select C.display]` e `lazy from C in Agenda select C.shout` propagam o tipo dos elementos da coleção e invocam getters normalmente.

---

## 5. Propagação cross-module (inclusive contra `.beam` stripped)

Quando um módulo exporta um tipo via `-export_type([remote_contact/0])`, o compilador:
1. Emite o atributo `-kylix_props([...]).` no `.beam` (preservado mesmo sem `debug_info`).
2. Exporta automaticamente as funções auxiliares de getter/setter do tipo público.

Módulos consumidores resolvem `as mod:tipo()`, `.campo`, `?.campo` e `#{campo := ...}` diretamente pelo `.beam`, mesmo sem o arquivo `.ks` original no diretório.

---

## 6. Limites do modelo funcional e segurança

Typed Properties são açúcar estático de compilação sobre mapas e records Erlang nativos:

- **Operações raw são bypass explícito:** `maps:get/2`, `maps:put/3`, pattern matching nativo, código `.erl` puro ou mensagens externas manipulam o mapa/record raw sem chamar getters/setters.
- **Não substitui fronteiras de segurança:** nunca use getter de apresentação para redaction de segredos ou controle de acesso — serialização raw não executa getters.
- **Invariantes dependentes de `OldValue`:** em fluxos PUT/PATCH, atualize sempre a partir do valor anterior persistido (`Old#{... := New}`), pois `Raw as T` é inicialização (`OldValue = undefined`).
- **Efeitos colaterais:** hooks devem ser puros e determinísticos; I/O, rede e persistência pertencem aos serviços.

---

## 7. Benchmark medido (Kylix VM 1.0.5, 100.000 ops)

Executado com `make test-properties` (`kylix_properties_test:bench/0`):

| Operação | Tempo total (100k ops) | Custo médio |
|---|---:|---:|
| `maps:get/2` (raw) | 1.115 µs | 0,011 µs/op |
| Stored getter (`~f"@{{Value}}"`) | 6.258 µs | 0,063 µs/op |
| Computed getter (`~f"{{Self.name}} <{{Self.phone}}>"`) | 8.232 µs | 0,082 µs/op |
| `maps:put/3` (raw) | 3.457 µs | 0,035 µs/op |
| Update com setter (`trim` + `where` refinement) | 24.911 µs | 0,249 µs/op |

Veja os testes completos (incluindo os 4 exemplos adaptados de KCenter, Kaptain, KProxy e KLink) em [test/kylix_properties_test.ks](../test/kylix_properties_test.ks) e [test/kylix_properties_mod.ks](../test/kylix_properties_mod.ks).
