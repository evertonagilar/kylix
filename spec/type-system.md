# Sistema de tipos

## SEM-TYPE-001 / SEM-ENUM-001 — resolução e símbolos
```erlang
-enum principal_kind { user, service, agent, service_account }.
-type subject :: #{issuer := string, id := string}.
-type principal :: #{subject := subject, kind := principal_kind}.
-spec kind(principal()) -> principal_kind().
kind(P) -> P.kind.
```
Na declaração moderna -type nome :: ... e -opaque nome :: ..., identificador 0-ário resolve a builtin, tipo/enum local ou tipo remoto; gera referência Erlang com (). Parametrizado exige aridade. Literal desconhecido não é átomo implícito. #180: enum fechado e não vazio, membros átomos únicos; reduz a união de átomos sem classe ou alocação extra. Uso em tipos pelo nome e em valores pelo membro. Chaves de map, nomes de módulo/função e nomes de DSL declarados não são enum obrigatório. Prelúdio exato em lexical.md; literal de OTP explicitamente entre aspas simples, não usar como substituto de enum próprio.
```erlang
-type bad :: strng.                    %% desconhecido
-type bad_kind :: user | servce.       %% átomos implícitos
-enum bad {}.                          %% vazio
-enum duplicate {user, user}.          %% repetido
```
Compatibilidade `-type nome() :: ...` e `-nominal nome() :: ...` (OTP 28+) existem na base, não usar para driblar diagnóstico; a normalização sem parênteses aplica-se a `-type` e `-opaque`. Um nome sozinho como chave de mapa é um átomo (`#{atom => T}`); em uma união, `#{binary | atom => T}`, os nomes são tipos. Membros de `-enum` também aceitam palavras reservadas Erlang (convertidas em átomos com aspas simples no lowering). Specs mantêm parênteses em referências convencionais, menos em `mod:tipo`, que é sempre um tipo; tipos de função simplificados #174 aceitam referências curtas e anotações `Nome : Tipo` / `Nome :: Tipo`. Um diagnóstico de nome não prova rejeição de valores de enum em todo fluxo: testar checker separadamente.

## SEM-TYPE-002 — concreto e fronteiras
BUILTIN_TYPES em lib/kylix_ks.ks contém any, term, atom, boolean, byte, char, number, integer, neg_integer, non_neg_integer, pos_integer, float, binary, bitstring, string, charlist, json, iolist, iodata, list, nonempty_list, maybe_improper_list, nonempty_improper_list, map, tuple, pid, port, reference, function, module, mfa, arity, identifier, node, timeout, no_return, dynamic. Tipos fixos/aliases e refinamentos são expandidos em passos próprios. Não confundir disponibilidade de token com permissão em contrato. check_strict_type_form rejeita any()/term() em -spec (antes de when) e formas -type/-opaque/-nominal/-record verificadas; list()/map()/tuple() vagos geram aviso. Evitar aliases/nomes vagos para contornar. #165 ainda exige unificação/completude da inferência; não afirmar prova total.
string() binário UTF-8 válido; binary() bytes; charlist() lista; json() possui representação/lowering específico e chaves binárias quando objeto. Ver interoperabilidade.

## SEM-REFINE-001 — refinements
```erlang
-type port_num :: integer where Value in 1..65535.
-type fixed_binary(N) :: binary() where byte_size(Value) === N.
-spec valid(binary()) -> boolean().
valid(B) -> B is fixed_binary(4).
```
where restringe tipo base pelo predicado sobre Value e parâmetros de valor. Predicados aceitam operações que podem ser verificadas pelo compilador, guard-safe e casos de chamadas provadas, não efeitos arbitrários. A função de um predicado é resolvida no módulo que declara o tipo, que deve exportá-la se o tipo for usado em outro. is/is not testam sem mudar; as converte e valida, pode levantar badtype com caminho/motivo. Em expressões `is`/`is not`/`as`, tipos 0-ários devem manter parênteses (`N is port_num()`, `Xs as [integer()]`); identificadores sem `()` nessa posição são interpretados como átomos literais. Refinement, obrigatoriedade de campos, restrições de keys e retorno obedecem contrato do conversor. A prova em compile é limitada: compara constantes (átomos, inteiros e textos literais) com predicados de guarda, funções puras da biblioteca padrão e funções dos tipos da biblioteca do Kylix, e nunca executa função do programa; validação em runtime e checks on/full/off históricos de refinamento não são strict_types nem autorização para contornar tipagem. Ver REFINAMENTOS.md/#130.
## SEM-PROP-001 — propriedades #185
```erlang
-type contact :: #{
    name := string { setter(_, V) -> V.trim() },
    nickname => string { getter(V) -> ~f"@{{V}}" },
    display :: string { getter(Self) -> Self.name }
}.
```
:= obrigatório; => opcional; :: calculado com getter(Self), sem armazenamento. Stored getter/1 recebe raw, setter/2 Old/New; cláusulas/guardas. Inicialização as: converter base → setter(undefined, valor) → validar retorno/refinement → validar composto. Atualização OldValue raw do valor anterior, imutável; getter leitura tipada. Virtual read-only, ciclos estáticos rejeitados, input as com virtual falha. is não chama hooks. ?. não engole erro real getter. Record virtual não ocupa slot. BEAM export_type/kylix_props pode propagar metadata. Map/record raw, patterns, term_to_binary, .erl, mensagens externas bypass; não usar getter como fronteira de segurança/redaction. Checks off não tira hooks nem validação explícita as.
Evidência: lib/kylix_ks.ks:expand_enum_form, normalize_short_toks, check_strict_contracts, extract_properties; src/kylix_mid.ks; docs/SINTAX_SUGAR, TIPOS, PROPERTIES, REFINAMENTOS; test-ks/test-types/test-refine/test-properties.
