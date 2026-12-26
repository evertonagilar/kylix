# Kylix Proto — motivação arquitetural e aplicações

**Estado:** proposta de arquitetura, não funcionalidade implementada.  
**Issue principal:** [#113 — Kylix Proto](https://github.com/evertonagilar/kylix/issues/113).  
**Prioridade:** alta, núcleo da linguagem.

## 1. Por que uma funcionalidade core?

O ecossistema Kylix manipula protocolos de rede, interfaces binárias do Linux e formatos de armazenamento. Erlang já oferece bit syntax expressiva; portanto, -proto não é pré-requisito para implementar esses sistemas. A necessidade é evitar repetir layouts, offsets, máscaras, larguras, validações e conversões em cada consumidor, oferecendo uma abstração comum que possa também reduzir alocações e cópias.

Um proto é uma estrutura de tamanho fixo, conhecida em compilação, com tipos concretos, sem padding implícito e manipulável com a interface de records. Um record convencional continua representando dados de alto nível, inclusive dinâmicos. Os tipos semânticos Erlang são preservados; a VM escolhe representações concretas adequadas. A representação binária de um proto, ao contrário, não pode crescer nem depender do alinhamento natural da máquina.

```text
       Aplicações: kkube, KLink, kproxy
                      |
       DNS, HTTP/2, WebSocket, eventos Linux, WAL
                      |
       -proto + tipos concretos + bit syntax
                      |
       Compilador: layout, offsets, validação
                      |
       VM: acesso tipado, armazenamento, views
```

A sintaxe dos exemplos é candidata, conforme #113. Não constitui API disponível. Big-endian é o padrão proposto; formatos de ABI local exigem native endian explícito. Campos variáveis são tratados fora do proto.

## 2. DNS do kkube: evidência concreta

O arquivo [kkube_dns.ks](https://github.com/evertonagilar/kkube/blob/main/src/kkube_dns.ks), revisado no blob aa9f22af33657307d063948205a2da98b064f1b6, reúne servidor UDP, parsing, encoding e descoberta de Services. O código atual extrai o cabeçalho assim:

```erlang
answer(<<Id:16, _Flags:16, 1:16, _:48, Rest/binary>> = Packet, Find, Outside) ->
```

E constrói respostas com:

```erlang
<<Id:16, Flags:16, 1:16, (length(Ips)):16, 0:32,
  RawQuestion/binary, QType:16, QClass:16, Answers/binary>>
```

A consulta usa novamente o mesmo layout com constantes. As flags 16#8180 e 16#8183 são números mágicos para respostas. O código atual atende A records, usa TTL 5, decodifica labels simples, não segue ponteiros de compressão em perguntas, e lookup_svc retorna 127.0.0.1 quando encontra um Service. O callback Outside existe, mas o servidor local fornece uma função que retorna none. Isso é um servidor mínimo, não uma implementação DNS completa.

### 2.1 Layout declarado uma única vez

```erlang
-proto(dns_flags, {
    qr :: bits(1), opcode :: bits(4), aa :: bits(1),
    tc :: bits(1), rd :: bits(1), ra :: bits(1),
    z :: bits(1), ad :: bits(1), cd :: bits(1), rcode :: bits(4)
}).
-proto(dns_header, {
    id :: u16(), flags :: #dns_flags{},
    qdcount :: u16(), ancount :: u16(),
    nscount :: u16(), arcount :: u16()
}).
-proto(dns_question_tail, {
    qtype :: u16(), qclass :: u16()
}).
-proto(dns_rr_tail, {
    type :: u16(), class :: u16(),
    ttl :: u32(), rdlength :: u16()
}).
```

| Estrutura | Tamanho |
|---|---:|
| dns_flags | 2 bytes |
| dns_header | 12 bytes |
| dns_question_tail | 4 bytes |
| dns_rr_tail | 10 bytes |

```text
DNS header (12 bytes)
0       2       4       6       8       10      12
| ID    | Flags | QD    | AN    | NS    | AR    |
```

A seção de nomes, perguntas e respostas tem comprimento variável. NAME e RDATA não pertencem ao proto fixo; ponteiros de compressão dependem do contexto da mensagem completa.

### 2.2 Manipulação proposta

```erlang
<<Header:dns_header/proto, Rest/binary>> = Packet,
#dns_header{qdcount = 1, flags = Flags} = Header,
ResponseFlags = Flags#dns_flags{qr = 1, aa = 1, ra = 0, rcode = 0},
Response = Header#dns_header{
    flags = ResponseFlags, ancount = AnswerCount,
    nscount = 0, arcount = 0
},
Encoded = <<Response:dns_header/proto>>.
```

Exemplo parcial de resposta autoritativa para consulta válida; não é handler completo. Validar opcode, classe, contagens, flags, truncamento e política de recursão. Não copiar flags arbitrárias do cliente sem validação. O ganho imediato é expressar a intenção com nomes, em vez de repetir posições e máscaras. O ganho de memória e velocidade depende da implementação e dos benchmarks.

### 2.3 Separação de responsabilidades

Propor um único arquivo lib/kylix_dns.ks, coeso, para servidor e codec genéricos. Auditar primeiro inet_dns/inet_res e infraestrutura OTP existente para reutilizar o que for adequado. O Kylix deve oferecer UDP/TCP, parsing/encoding, validação, callbacks de resolução, tipos A/AAAA/CNAME/PTR/SRV, erros DNS, compressão segura, TTL e encaminhamento configurável em etapas. Não embutir Kubernetes no módulo.

O kkube continua responsável por Services, Pods, namespaces, ClusterIP/headless, domínio de cluster, política de resolução e integração com store/watch. Pode manter cache local atualizado por eventos com ressincronização; não é obrigação do proto. Preservar API atual quando possível e migrar com testes de regressão. Não assumir que a descoberta atual já implementa toda a semântica Kubernetes.

```text
Cliente DNS -> kylix_dns -> callback de resolução kkube
                   |                  |
             codec / transporte    Services / Pods
                   |                  |
                -proto            store / watch
```

Testar consultas reais UDP/TCP, A/AAAA, NXDOMAIN versus NODATA, flags, IDs, TTL, mensagens truncadas, compressão com ciclos e limites, encaminhamento e atualização de Services. Testar bytes contra codec manual e ferramentas DNS independentes. TCP exige prefixo de comprimento e framing; proto não resolve I/O assíncrono.

## 3. HTTP/2 — infraestrutura para KLink e kproxy

Relacionado às issues #108–112. HTTP/2 possui cabeçalho fixo de nove bytes:

```erlang
-proto(http2_header, {
    length :: bits(24), type :: u8(), flags :: u8(),
    reserved :: bits(1), stream_id :: bits(31)
}).
-record(http2_frame, {
    header :: #http2_header{}, payload :: binary()
}).
```

Offsets: length 0, type 24, flags 32, reserved 40, stream_id 41. A leitura do cabeçalho permite decidir se há payload completo antes de consumir a mensagem. Uma view pode evitar materializar campos não usados. O parser precisa validar tamanho máximo negociado, stream IDs e regras de cada frame. HPACK, flow control, multiplexação, TLS, cancelamento e backpressure permanecem no módulo HTTP/2/Async Runtime, não no compilador. Testar fragmentação/coalescência TCP, frames inválidos e comparação com implementação independente. Não confundir suporte a HTTP/2 externo do ingress com streaming upstream validado.

## 4. WebSocket e KLink

WebSocket possui prefixo fixo de dois bytes e extensões de comprimento de 16 ou 64 bits, além de chave de máscara condicional. Não cabe em um único proto fixo:

```erlang
-proto(ws_prefix, {
    fin :: bits(1), rsv :: bits(3), opcode :: bits(4),
    masked :: bits(1), length_code :: bits(7)
}).
```

O parser escolhe a estrutura subsequente e valida comprimento, masking, fragmentação e frames de controle. O KLink pode usar protos em cabeçalhos próprios de mensagens de controle se o contrato for aprovado, mas não deve inventar criptografia ou substituir protocolos estabelecidos. Identidade, autorização, limites e transporte seguro permanecem responsabilidades do KLink. Não pressupor um formato de wire ainda não decidido.

## 5. Kylix Event Engine — Linux

Relacionado às issues #104 e #106. O cabeçalho inotify tem 16 bytes:

```erlang
-proto(inotify_header, {
    wd :: i32(), mask :: u32(), cookie :: u32(), len :: u32()
}).
```

O cabeçalho Netlink nlmsghdr também tem 16 bytes:

```erlang
-proto(netlink_header, {
    len :: u32(), type :: u16(), flags :: u16(),
    seq :: u32(), pid :: u32()
}).
```

**Ambos exigem native endian explícito** na sintaxe final. Os exemplos mostram apenas os campos; não devem ser usados com o default big-endian. Nomes inotify, atributos Netlink, payload e alinhamento entre mensagens ficam no parser. Validar comprimentos mínimos, limites, overflow, mensagens múltiplas, alinhamento e overflow da fila de eventos. Syscalls, epoll, ownership de FD, cancelamento e entrega a mailboxes continuam na VM/Event Engine. Comparar layouts com headers UAPI e sizeof/offsetof em plataformas suportadas; não copiar padding de C automaticamente.

## 6. kkube WAL e Kylix Page Store

Relacionado à issue #102. O kkube possui persistência WAL/snapshots; não se propõe alterar seu formato existente sem auditoria e migração. Um cabeçalho ilustrativo para futuro formato versionado:

```erlang
-proto(wal_header, {
    magic :: u32(), version :: u16(), kind :: u16(),
    sequence :: u64(), payload_len :: u32(), checksum :: u32()
}).
```

24 bytes, endian definido e estável entre arquiteturas. Payload variável separado. Checksum deve ter algoritmo e cobertura documentados; proto não garante atomicidade, fsync, recuperação ou durabilidade. Testar corrupção, truncamento, versões desconhecidas, replay e recuperação após falha. Para Page Store implementado em Rust, investigar compartilhamento de descritores ou geração de código em etapa posterior; o pager não deve depender de execução BEAM para acessar páginas.

## 7. Outros consumidores potenciais

| Consumidor | Parte fixa | Parte externa ao proto |
|---|---|---|
| kproxy | cabeçalhos de protocolos e mensagens de controle | roteamento, TLS, I/O |
| MQTT | primeiro byte de controle | varint remaining length, payload |
| PNG | cabeçalho de chunk (length/type) | dados, CRC |
| PCAP | cabeçalhos globais e de registros | pacotes, variantes de endian |
| IoT | estruturas de telemetria fixas | transporte, autenticação |
| VM | estruturas binárias internas elegíveis | allocator, RC, semântica Erlang |

Esses são candidatos, não compromissos de implementação. Não criar codecs novos quando bibliotecas existentes forem suficientes.

## 8. Por que não apenas uma biblioteca?

Uma biblioteca pode centralizar encode/decode e é um baseline válido. O diferencial de -proto é tornar o contrato visível ao compilador: tamanho e offsets estáticos, diagnóstico de tipos inválidos, acesso direto, composição, validação de intervalos e potencial especialização na VM. Não introduzir interpretador de schemas em cada pacote.

A VM atual armazena tuplas como slots Term e Native Records com BTreeMap; nenhum desses layouts é diretamente o wire. Uma representação compacta com descritor compartilhado e view do binário pode evitar materialização. Metadados existem e devem ser contabilizados. Zero-copy não é garantido em concatenação, atualização, conversão ou retenção de buffers. A semântica de records, igualdade, ETS, distribuição e OTP precisa ser definida e testada conforme #113.

## 9. Demonstração experimental

Comparar três alternativas: bit syntax manual atual; codec gerado com record convencional; proto compacto/view. Usar os mesmos bytes, validações, hardware, versões e workloads. Medir separadamente encode/decode, acesso a um campo e a todos, update, throughput, p50/p95/p99, alocações, memória útil/metadados, RSS/PSS e retenção de buffers. DNS deve incluir benchmark isolado do codec e servidor end-to-end para não atribuir ao proto custos de rede/store. HTTP/2 deve incluir frames pequenos e grandes; Linux, lotes de eventos. Testar inputs malformados e compatibilidade antes de medir. Publicar dados brutos e comandos. Não afirmar ganhos sem resultados; bit syntax manual pode ser tão rápida ou mais em casos simples.

## 10. Sequência recomendada

1. #113: tipos fixos, contrato, semântica, baseline e representação compacta.
2. DNS como primeiro consumidor: módulo genérico único e testes independentes.
3. Migração do kkube DNS preservando descoberta e comportamento esperado.
4. HTTP/2/WebSocket e Event Engine, conforme suas issues e dependências.
5. Avaliar WAL/Page Store e demais consumidores após evidências.

DNS pode evoluir em paralelo usando bit syntax manual; não bloquear correções de protocolos ou segurança aguardando -proto. As etapas 2–5 requerem issues próprias e aprovação de escopo. Este documento não altera a arquitetura vigente nem declara funcionalidades prontas.

## Referências técnicas

- [Issue #113](https://github.com/evertonagilar/kylix/issues/113)
- [Código DNS do kkube](https://github.com/evertonagilar/kkube/blob/main/src/kkube_dns.ks)
- [VM Kylix](https://github.com/evertonagilar/kylix/blob/main/vm/kylix_vm.rs)
- RFC 1035 (DNS), RFC 7766 (DNS sobre TCP), RFC 9113 (HTTP/2), RFC 6455 (WebSocket).
- Linux UAPI: linux/inotify.h e linux/netlink.h.
- Issues Kylix #102, #104, #106, #108–112.

Referências normativas indicadas para validação durante implementação; não foram auditadas integralmente nesta revisão.
