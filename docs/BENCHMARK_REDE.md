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

## 2. Resultados brutos com fairness explícita (2026-12-30, 50 clientes)

PSS inicial do servidor: **18,6 MB**. O índice de fairness de Jain ($J = (\sum x_i)^2 / (n \sum x_i^2)$) mede a equidade de chamadas entregues entre os 50 clientes concorrentes (`1.0000` = equidade perfeita).

| Protocolo | calls/s | p50 (ms) | p95 (ms) | p99 (ms) | CPU (µs/call) | PSS (MB) | Jain | min/max (por cliente) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| HTTP/1.1 | 15.117 | 3,29 | 3,44 | 3,87 | 66,4 | 22,7 | 1,0000 | 905 / 908 |
| HTTP/1.1 TLS | 11.318 | 4,42 | 4,97 | 5,33 | 90,4 | 27,0 | 1,0000 | 676 / 684 |
| HTTP/2 | 10.629 | 4,64 | 5,40 | 5,67 | 94,4 | 27,8 | 0,9999 | 623 / 652 |
| HTTP/2 TLS | 7.456 | 6,75 | 7,86 | 8,35 | 137,7 | 29,0 | 0,9999 | 440 / 456 |
| WebSocket | 102.129 | 0,45 | 0,82 | 0,92 | 9,8 | 29,2 | 0,9709 | 4.307 / 8.566 |
| WebSocket TLS | 65.705 | 0,76 | 0,92 | 1,09 | 15,6 | 29,3 | 0,9992 | 3.764 / 4.241 |
| gRPC | 10.815 | 4,62 | 5,19 | 6,15 | 92,5 | 29,4 | 1,0000 | 643 / 653 |
| gRPC TLS | 7.165 | 7,03 | 8,28 | 8,79 | 143,7 | 29,7 | 1,0000 | 423 / 434 |

*Observação:* em WebSocket sem TLS, a dispersão `min/max` entre os 50 clientes foi `4.307 / 8.566` (`Jain = 0,9709`), enquanto todos os demais protocolos ficaram em `Jain >= 0,9992`.

## 3. Backpressure e fairness (streaming)

- **Cenário:** 20 clientes requisitando 100 MB cada via `GET /slow` (`kylix_stream` com `unfold`) sem ler o socket.
- **Resultado:** PSS do servidor subiu apenas de **29,7 MB para 32,4 MB** (+2,7 MB para 2 GB potenciais em espera), mantendo `p99 = 5,10 ms` e **Jain = 1,0000** (zero starvation) para os demais clientes HTTP/1.1 concorrentes.

## 4. Comparação lado a lado com OTP oficial

`test/kylix_netbench.ks` aceita argumentos extras por servidor no `stdin`, permitindo comparar Kylix com OTP oficial 1 núcleo (`+S 1`) e todos os núcleos na mesma execução:

```bash
printf "Kylix-256MB %s/build/otp/bin/erl\nOTP29-1core /usr/bin/erl +S 1\nOTP29-all /usr/bin/erl\n" "$PWD" \
  | ERL_LIBS=build/deps KYLIX_TARGET=256MB ./build/otp/bin/erl -pa build/test -noshell -s kylix_netbench run 5
```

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
- O túnel do KLink é medido no projeto dele, com `make bench` e `make bench-wan` (distância simulada, queda e volta da ligação): [O que custa](https://github.com/evertonagilar/klink/blob/main/docs/ARQUITETURA.md#o-que-custa).
