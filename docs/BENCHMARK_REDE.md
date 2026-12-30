# Benchmark da stack de rede e streaming (`#112`)

Medições reais e reproduzíveis executadas com [`test/kylix_netbench.ks`](../test/kylix_netbench.ks) (eco de 100 bytes com 50 clientes concorrentes, 3 s por protocolo após 500 ms de warmup, e teste de backpressure com 20 clientes lentos pedindo 100 MB cada).

## 1. Ambiente e comando

- **Sistema:** Linux `7.0.0-56-generic` (`x86_64`), 16 CPUs, 60 GiB RAM.
- **VM / Runtime:** `Kylix VM 1.0.5 (Rust BEAM OTP 29)`, `KYLIX_TARGET=256MB`.
- **Comando:**
  ```bash
  export PATH="$PWD/build/otp/bin:$PATH"
  ./build/otp/bin/kylix erl -o build/test test/kylix_http2_test.ks test/kylix_netbench.ks
  ./build/otp/bin/erlc -o build/test build/test/kylix_http2_test.erl build/test/kylix_netbench.erl
  cd build/test
  echo "Kylix $OLDPWD/build/otp/bin/erl" | ERL_LIBS=../../build/deps KYLIX_TARGET=256MB ../otp/bin/erl -noshell -s kylix_netbench run 3
  ```

## 2. Resultados brutos (2026-12-30)

PSS inicial do servidor: **17,3 MB**.

| Protocolo | calls/s | p50 (ms) | p95 (ms) | p99 (ms) | CPU (µs/call) | PSS (MB) |
|---|---:|---:|---:|---:|---:|---:|
| HTTP/1.1 | 14.816 | 3,33 | 3,70 | 4,26 | 67,5 | 21,4 |
| HTTP/1.1 TLS | 11.224 | 4,50 | 5,05 | 5,51 | 91,2 | 25,7 |
| HTTP/2 | 10.587 | 4,66 | 5,38 | 5,63 | 94,8 | 26,5 |
| HTTP/2 TLS | 7.316 | 6,89 | 7,95 | 8,61 | 139,9 | 27,6 |
| WebSocket | 104.714 | 0,44 | 0,82 | 0,87 | 9,6 | 27,8 |
| WebSocket TLS | 64.812 | 0,77 | 0,90 | 0,99 | 15,8 | 27,9 |
| gRPC | 10.680 | 4,66 | 5,12 | 5,71 | 93,9 | 28,0 |
| gRPC TLS | 7.136 | 7,06 | 8,31 | 8,85 | 143,9 | 28,3 |

## 3. Backpressure e fairness (streaming)

- **Cenário:** 20 clientes requisitando 100 MB cada via `GET /slow` (`kylix_stream` com `unfold`) sem ler o socket.
- **Resultado:** PSS do servidor subiu apenas de **28,3 MB para 31,0 MB** (+2,7 MB para 2 GB potenciais em espera), mantendo `p99 = 5,59 ms` para os demais clientes HTTP/1.1 concorrentes.

## 4. Custo separado do TLS (calculado sobre a tabela)

| Protocolo | Δ throughput com TLS | Δ CPU (µs/call) |
|---|---:|---:|
| HTTP/1.1 | -24,2% | +23,7 (+35,1%) |
| HTTP/2 | -30,9% | +45,1 (+47,6%) |
| WebSocket | -38,1% | +6,2 (+64,6%) |
| gRPC | -33,2% | +50,0 (+53,2%) |

## 5. Correções no script de benchmark

Durante a execução foram corrigidas 3 chamadas `.ks` → Erlang/OTP em `test/kylix_netbench.ks` que passavam binários UTF-8 para APIs que exigem `charlist()` (`string:lexemes/2`, `gen_tcp:connect/3`, `ssl:connect/3`), além de `iolist_to_binary/1` em `cpu/1` e `pss/1`.

## 6. Limitações (não medido nesta execução)

- Loopback local apenas (sem perda simulada de pacotes, latência WAN ou reconexão).
- Comparação direta lado a lado com o Erlang/OTP oficial não executada neste ambiente (sem `erl` oficial no `PATH`).
- Túnel sintético do KLink não incluído nesta execução.
