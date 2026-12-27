# `-proto`: records com o lugar de cada bit

Protocolos de rede, avisos do Linux e formatos de arquivo começam por um cabeçalho de tamanho fixo. Com `-proto`, o cabeçalho é declarado uma vez, com o tamanho de cada campo, e depois é usado como um record.

```erlang
-proto(http2_header, {
    length    :: bits(24),
    type      :: u8(),
    flags = 0 :: u8(),
    _         :: bits(1),       % reservado: 0 ao escrever, ignorado ao ler
    stream_id :: bits(31)
}).

%% Ler: só os campos citados saem dos bytes
quadro(<<#http2_header{type = 0, length = N}/proto, Dados:N/binary, Resto/binary>>) -> {dados, Dados, Resto};
quadro(<<H:http2_header/proto, _/binary>>) -> {outro, H#http2_header.type};
quadro(_) -> incompleto.

%% Escrever: um valor que não cabe no campo é um erro
ping(Dados) -> <<#http2_header{length = byte_size(Dados), type = 6, stream_id = 0}/proto, Dados/binary>>.
```

Só existe em arquivos `.ks`. O resultado é Erlang comum, que roda também no Erlang oficial.

## Declarar

`-proto(nome, {campos}).` ou `-proto(nome, {campos}, native).`

| Tipo | Valor |
|---|---|
| `u8()`, `u16()`, `u32()`, `u64()`, `byte()` | Inteiro sem sinal |
| `i8()`, `i16()`, `i32()`, `i64()` | Inteiro com sinal |
| `bits(N)` | Inteiro sem sinal de N bits, de 1 a 65536 |
| `f32()`, `f64()`, `float()` | Número com vírgula |
| `<<_:N>>` | Exatamente N bits, sem interpretar: um endereço MAC é `<<_:48>>` |
| `#outro{}` | Outro proto |
| `porta()` | Um tipo seu, se for igual a um destes: `-type porta() :: u16().` |

- **Ordem dos bytes:** a da rede, *big-endian*. O terceiro argumento, `little` ou `native`, muda a de todo o proto, e `u16(little)` a de um campo. As estruturas do Linux pedem `native`.
- **Nenhum espaço é acrescentado** entre os campos. O que o protocolo reserva é escrito, como `_ :: bits(1)`.
- **Valor padrão** é como em um record: `flags = 0 :: u8()`.
- **Um campo sem tamanho fixo é recusado** ao compilar: `integer()`, `binary()`, `boolean()`. A parte variável fica fora do proto, no mesmo padrão ou em um record.
- `u8()` e os outros também valem em `-spec`, `-type` e `-record` de qualquer `.ks`: `u8()` é `0..255`.

## Usar

| Forma | Onde | Efeito |
|---|---|---|
| `<<#p{id = Id, tipo = 1}/proto, R/binary>>` | Padrão | Tira `Id` e compara `tipo`. O resto dos campos é ignorado |
| `<<P:p/proto, R/binary>>` | Padrão | `P` é o record inteiro |
| `<<_:p/proto, R/binary>>` | Padrão | Pula o cabeçalho |
| `<<#p{id = 7}/proto, Dados/binary>>` | Expressão | Escreve. Um campo sem valor nem padrão é erro ao compilar |
| `<<P:p/proto>>`, `<<P#p{id = 7}/proto>>` | Expressão | Escreve `P`, com ou sem mudanças |
| `proto_info(size, p)`, `bits`, `fields` | Qualquer lugar | Bytes, bits, e a lista de `{Campo, Início, Bits}` |

Os padrões funcionam em cabeças de função, `case`, `receive`, `fun`, `=`, `?=`, compreensões e funções curtas. A guarda pode usar o record, e o tamanho da parte seguinte também:

```erlang
<<H:inotify/proto, Nome:(H#inotify.len)/binary, Resto/binary>> = Bytes
```

Um proto dentro de outro é escrito no lugar ou posto em uma variável:

```erlang
<<#dns_header{id = Id, flags = #dns_flags{qr = 1, rcode = Codigo}}/proto, _/binary>> = Resposta
```

**Fora de `<< >>`, um proto é um record comum**, porque é um. `is_record`, `element/2`, ETS, mensagens, `term_to_binary/1` e comparações não têm regra nova. Pelo mesmo motivo, `P#p{id = 300}` em um campo de 8 bits só falha quando `P` é escrito.

**Erros ao escrever:** `{badproto, Proto, Campo, Valor}`. Nada é cortado para caber. Um número escrito no código é conferido ao compilar.

Para usar os protos de outro módulo:

```erlang
-use_proto([meu_protocolo]).
```

O módulo é procurado na pasta do arquivo e depois entre os instalados. Se um proto contém o de outro módulo, declare os dois. Os valores padrão deles não podem ter macros.

Um campo pode ter um tipo com condição, como `bits(4) where Value === 4`. A largura é a do tipo base, e a leitura não confere a condição: veja [REFINAMENTOS.md](REFINAMENTOS.md#com--proto).

### O que não dá

- `<<P:p/proto>> = B` precisa ter algo depois dele no mesmo corpo, porque `P` é criado em seguida.
- `P` tem de ser uma variável nova. Para comparar com um valor que já existe, use uma guarda.
- Dentro de `~f"{{...}}"` não há `/proto`. Ponha o valor em uma variável antes.
- Não casam com `f32()` e `f64()` os bytes que não são um número, como na sintaxe de bits do Erlang.

## Como foi feito

O `lib/kylix_ks.ks` troca cada forma pela sintaxe de bits que se escreveria à mão, com `protos/2`, antes dos outros açúcares:

```erlang
<<#dns_header{id = Id, flags = #dns_flags{rcode = C}, ancount = An}/proto, _/binary>>
%% vira
<<Id:16, _:12, C:4, _:16, An:16, _:32, _/binary>>
```

- O `-proto` vira um `-record` com os tipos em Erlang, na mesma linha.
- `<<P:p/proto>>` em um padrão tira cada campo para uma variável, e o record é montado no começo do corpo. Em uma guarda, `P#p.id` já é a variável do campo.
- Ao escrever, o teste de cada campo fica no próprio lugar, e não em uma função. Em um cabeçalho HTTP/2, a chamada custava 31 ns, e assim custa 17.

### Por que a VM não ganhou um tipo novo

A [issue 113](https://github.com/evertonagilar/kylix/issues/113) propunha guardar o proto compacto na VM, com uma visão que lê cada campo quando é pedido. A tradução dá esses dois ganhos sem isso:

- **A forma compacta já existe: é o binário.** Um cabeçalho DNS ocupa 47 bytes como binário em uma lista, e 176 como record. Para guardar milhares, guarde os bytes.
- **A visão é o padrão.** `<<#p{id = Id}/proto>>` lê só `id`, sem criar nada além dele.

Um tipo novo precisaria de regras para igualdade, ETS, distribuição e `element/2`, custaria um teste a mais em cada operação da VM, e o código não rodaria no Erlang oficial.

## Medidas

Tempo por cabeçalho, com o laço, em 26/12/2026:

| | Kylix, à mão | Kylix, `-proto` | Oficial, à mão | Oficial, `-proto` |
|---|---:|---:|---:|---:|
| DNS, ler 2 campos | 8 ns | 7 ns | 7 ns | 7 ns |
| DNS, ler tudo para um record | 40 ns | 41 ns | 15 ns | 15 ns |
| HTTP/2, ler tudo | 16 ns | 16 ns | 6 ns | 6 ns |
| HTTP/2, escrever | 15 ns | 17 ns | 4 ns | 4 ns |
| DNS, ler, mudar e escrever | 34 ns | 88 ns | 10 ns | 11 ns |

Na última linha, o código à mão não confere nenhum valor, e o `-proto` confere cada um que não é constante e passa todos pelo record. É o único caso em que o Kylix ainda paga por isso.

`make test-proto` confere os bytes de DNS, HTTP/2, WebSocket, inotify e netlink, todos os tipos nos seus limites, os erros, e 300 protos sorteados contra outro codificador, no Kylix e no Erlang oficial.

## Onde usar

| Formato | Parte fixa, em `-proto` | Parte que fica fora |
|---|---|---|
| DNS | Cabeçalho (12 bytes), fim da pergunta (4) e do registro (10) | Nomes, compressão e dados |
| HTTP/2 | Cabeçalho do quadro (9) | Conteúdo, HPACK, controle de fluxo |
| WebSocket | Prefixo (2) | Tamanho estendido, máscara |
| inotify e netlink, com `native` | Cabeçalho (16) | Nome, atributos, alinhamento entre mensagens |
| Registro de mudanças em disco | Tamanho, versão e soma | Conteúdo, `fsync` e recuperação |
| PNG, PCAP, MQTT, telemetria | O cabeçalho de cada bloco | Dados, tamanhos variáveis |

Um proto não confere somas nem regras do protocolo. Tamanho máximo, estados e valores permitidos continuam no código de quem lê.
