# A rede em números

Quanto custa levar 100 bytes e trazê-los de volta, por protocolo. Para escolher um protocolo, e para saber o que uma mudança no Kylix ganhou ou perdeu. Repita com `make bench-net`.

**Em resumo:** com um núcleo, o Kylix faz 14 mil pedidos HTTP por segundo com 24 MB. O Erlang oficial, também com um núcleo, faz 34 mil com 60 MB. O WebSocket é o mais barato: de cinco a nove vezes menos processador por mensagem que o HTTP.

## Resultados

Em 27/12/2026, com 50 clientes ao mesmo tempo, cada um com uma pergunta por vez, por 3 segundos.

**Kylix, com `KYLIX_TARGET=64MB`.** Ao começar, usa 19,9 MB.

| Protocolo | Por segundo | p50 (ms) | p99 (ms) | Processador por chamada (µs) | Memória (MB) |
|---|---:|---:|---:|---:|---:|
| HTTP/1.1 | 14.144 | 3,52 | 3,94 | 70,7 | 24,0 |
| HTTP/1.1 com TLS | 11.328 | 4,36 | 5,30 | 90,3 | 28,3 |
| HTTP/2 | 10.695 | 4,61 | 5,53 | 94,1 | 29,1 |
| HTTP/2 com TLS | 7.310 | 6,96 | 8,31 | 140,4 | 30,2 |
| WebSocket | 130.886 | 0,37 | 0,60 | 7,6 | 30,3 |
| WebSocket com TLS | 64.180 | 0,78 | 0,96 | 16,0 | 30,4 |
| gRPC | 10.883 | 4,56 | 5,77 | 92,2 | 30,5 |
| gRPC com TLS | 7.067 | 7,13 | 8,77 | 145,3 | 30,8 |

**Erlang oficial 29, com um núcleo.** Ao começar, usa 55,5 MB.

| Protocolo | Por segundo | p50 (ms) | p99 (ms) | Processador por chamada (µs) | Memória (MB) |
|---|---:|---:|---:|---:|---:|
| HTTP/1.1 | 33.983 | 1,47 | 1,73 | 30,4 | 59,6 |
| HTTP/1.1 com TLS | 28.326 | 1,78 | 2,37 | 35,7 | 68,3 |
| HTTP/2 | 20.213 | 2,48 | 2,84 | 43,2 | 66,5 |
| HTTP/2 com TLS | 12.796 | 3,89 | 4,55 | 54,7 | 70,6 |
| WebSocket | 156.805 | 0,27 | 0,56 | 5,9 | 70,6 |
| WebSocket com TLS | 79.004 | 0,64 | 0,84 | 8,6 | 71,0 |
| gRPC | 13.086 | 3,84 | 4,05 | 46,6 | 70,6 |
| gRPC com TLS | 9.510 | 5,26 | 5,92 | 55,0 | 78,6 |

Com todos os núcleos do PC, o Erlang oficial chega a 102 mil pedidos HTTP/1.1 por segundo e usa de 80 a 105 MB. O Kylix usa um núcleo.

## Com 8 MB

O padrão do Kylix é guardar 8 MB na memória e o resto em um arquivo. Sem TLS, isso basta: 13 mil pedidos HTTP/1.1 por segundo, com 12,9 MB no total. Com TLS e 50 clientes ao mesmo tempo, não: o que está em uso não cabe em 8 MB, e o Kylix passa a maior parte do tempo trocando páginas.

| Protocolo | 8 MB, por segundo | 64 MB, por segundo |
|---|---:|---:|
| HTTP/1.1 | 13.206 | 14.144 |
| HTTP/1.1 com TLS | 1.052 | 11.328 |
| HTTP/2 | 3.734 | 10.695 |
| HTTP/2 com TLS | 546 | 7.310 |
| gRPC | 8.529 | 10.883 |
| gRPC com TLS | 447 | 7.067 |

**Um servidor com TLS e dezenas de clientes ao mesmo tempo deve ter `KYLIX_TARGET=64MB`.** Ele usa só o que precisa: aqui, cerca de 30 MB.

## Clientes que não leem

Vinte clientes pedem 100 MB cada um e não leem nada, enquanto outros continuam usando o servidor.

| | Antes (MB) | Durante (MB) | p99 dos outros (ms) |
|---|---:|---:|---:|
| Kylix, 8 MB | 13,2 | 13,2 | 29,89 |
| Kylix, 64 MB | 30,8 | 33,6 | 5,67 |
| Erlang, um núcleo | 78,6 | 88,4 | 2,06 |

## Um programa real: o KLink

O KLink leva conexões TCP entre dois dispositivos por um servidor, sobre gRPC com TLS. Aqui são três programas no mesmo PC, e os dados fazem o caminho inteiro nos dois sentidos: cliente, agente, servidor, agente, serviço e volta.

| | `KYLIX_TARGET=8MB` | `KYLIX_TARGET=64MB` |
|---|---:|---:|
| Uma transferência de 50 MB de ida e 50 de volta | 63 MB/s | 73 MB/s |
| Quatro ao mesmo tempo, somadas | 45 MB/s | 79 MB/s |
| Memória do servidor | 10 MB | 27 MB |
| Memória de cada agente | 10 MB | 24 MB |

O limite é o processador do servidor, que decifra e cifra tudo de novo em um núcleo. Foi uma medida só de cada caso, feita à mão, e não faz parte do `make bench-net`.

## Como foi medido

- Servidor e cliente em programas separados, no mesmo PC e no mesmo contêiner. **A rede não entra na conta**, então os tempos são só dos programas.
- O cliente é sempre o Kylix, e o Cowboy é o mesmo para os dois servidores.
- O processador e a memória são os do servidor, lidos em `/proc`. A memória é a PSS, que divide as páginas compartilhadas.
- **No HTTP/2, no gRPC e no WebSocket o limite é o cliente**, que também usa um núcleo. Para comparar os servidores nesses casos, use a coluna do processador, e não a de chamadas por segundo.
- São medidas de 3 segundos. Duas execuções seguidas diferiram em até 5% com 64 MB, e em até 20% com 8 MB.

Falta medir entre máquinas diferentes, com mensagens grandes e com milhares de conexões.
