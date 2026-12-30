# ADR: QUIC, HTTP/3 e WebTransport no Kylix (`#111`)

- **Status:** Proposto (somente estudo arquitetural — nenhuma fase implementada sem aprovação)
- **Issue:** [kylix#111](https://github.com/evertonagilar/kylix/issues/111)
- **Referência:** [klink `docs/ARQUITETURA.md`](https://github.com/evertonagilar/klink/blob/main/docs/ARQUITETURA.md)

## 1. Contexto e objetivo

Avaliar a adoção incremental de:
- **QUIC** (RFC 9000, transporte sobre UDP com TLS 1.3 RFC 9001 e datagramas RFC 9221),
- **HTTP/3** (RFC 9114 e QPACK RFC 9204),
- **WebTransport** sobre HTTP/3 (draft IETF, streams bidirecionais/unidirecionais e datagramas com controle de fluxo e cancelamento),

sem comprometer as restrições do projeto (`AGENTS.md`): zero crates externos em `vm/kylix_vm.rs` e `vm/kylix_bif.rs`, zero criptografia própria, interoperabilidade com Erlang/OTP oficial e binário pequeno.

## 2. Alternativas avaliadas

| Alternativa | Linguagem / Licença | TLS 1.3 | Impacto em `vm/` | Tamanho extra estimado | Avaliação |
|---|---|---|---|---|---|
| **Implementação própria em `.ks`/Erlang** | Kylix / Erlang | Exige integrar RFC 9001 com `ssl`/OTP | Nenhum | Pequeno | **Rejeitada** — risco alto de segurança e conformidade (controle de congestionamento, recovery, TLS 1.3 key schedule). |
| **Rust `quinn` + `h3` direto em `vm/`** | Rust (Apache-2.0/MIT) | `rustls` (ring/aws-lc-rs) | **Viola `AGENTS.md`** (crates em `vm/`) | +3–6 MB | **Rejeitada** para o núcleo da VM; viável apenas como **processo/sidecar opcional** externo. |
| **Rust `quiche` (Cloudflare) via NIF/porta** | Rust/C (BSD-2) | BoringSSL | Exige build C/CMake | +4–8 MB | Complexidade de cross-compilação e ABI; não recomendado como padrão. |
| **`msquic` / `quicer` (emqx)** | C (MIT) | OpenSSL/Schannel | NIF C externa | +3–5 MB | Boa interoperabilidade no OTP oficial, porém acoplada ao ABI NIF (não ao runtime puro Kylix). |
| **Sidecar/módulo opcional externo via `open_port` / `kylix_native_deps`** | Rust (`quinn`/`h3`) | `rustls` | **Zero alteração em `vm/`** | 0 MB em apps sem HTTP/3 | **Recomendada** (alinhada com `#166` e `kylix_native_deps`). |

## 3. Decisão recomendada

1. **Não embutir QUIC/HTTP/3 na VM Kylix (`vm/kylix_vm.rs`/`vm/kylix_bif.rs`).** Manter o binário base mínimo e zero dependências externas na VM.
2. **Adotar arquitetura opcional desacoplada**, reutilizando o resolver genérico [`kylix_native_deps`](NATIVE_DEPS.md) (`#166`) e o contrato [`kylix_stream`](STREAM.md):
   - Aplicações sem HTTP/3/QUIC não ganham nenhum byte nem dependência.
   - O transporte QUIC/HTTP/3 fica atrás de um processo/adaptador opcional que fala frames simples sobre pipe/socket local (`kylix_plan` / `open_port`), nunca bloqueando o escalonador da VM Rust.
3. **Não implementar criptografia própria** — reutilizar exclusivamente TLS 1.3 consolidado (`rustls` no adaptador opcional ou `ssl` OTP quando aplicável).

## 4. Plano incremental (somente após aprovação)

| Fase | Escopo | Critério de saída |
|---|---|---|
| **Fase 0 (este ADR)** | Avaliação de RFCs, licenças, impacto no scheduler e tamanho binário | Aprovação do desenho |
| **Fase 1 — QUIC (RFC 9000/9221)** | Streams bidirecionais/unidirecionais, datagramas, controle de fluxo e cancelamento mapeados em `kylix_stream` | Testes de interoperabilidade e benchmark vs TCP/TLS (`#112`) |
| **Fase 2 — HTTP/3 (RFC 9114)** | Integração opcional com `kylix_flash` (ALPN `h3`, `Alt-Svc`, QPACK) | Testes com `curl --http3` / cliente de referência |
| **Fase 3 — WebTransport** | Sessões, streams e datagramas com backpressure e encerramento limpo | Testes com Chrome/cliente WebTransport e caso sintético do KLink |

## 5. Impacto no escalonador e limitações conhecidas

- **Escalonador da VM:** cada sessão/stream multiplexada sobre UDP não pode bloquear threads do escalonador; leitura/escrita UDP e retransmiters ficam isolados no processo adaptador com `ask/2` e fila limitada em `kylix_stream`.
- **Intermediários (middleboxes/NAT/firewalls):** redes corporativas e proxies frequentemente bloqueiam UDP/443, limitam MTU/ECN ou derrubam bindings NAT curtos. **Fallback automático para HTTP/2 e HTTP/1.1 sobre TCP/TLS** é obrigatório em produção.
- **0-RTT e segurança:** replay attacks exigem restrição estrita a requisições idempotentes; manter 0-RTT desativado por padrão na fase inicial.
- **Observabilidade:** separar custo de handshake/TLS, perda/reconexão e aplicação nos benchmarks (`#112`).

## 6. Decisões pendentes para aprovação

1. Aprovar o modelo de adaptador opcional externo (zero crates em `vm/`) vs avaliar um backend NIF C (`quicer`) apenas para OTP oficial.
2. Definir se o primeiro caso alvo é o túnel **KLink** (QUIC/datagramas) ou **HTTP/3** no `kylix_flash`.
3. Definir orçamento máximo de tamanho adicional para o artefato opcional com QUIC habilitado.
