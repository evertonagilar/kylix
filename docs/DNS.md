# kylix_dns

Um servidor de DNS, em UDP e em TCP. O programa diz o que cada nome é, e o módulo cuida do protocolo. Fica em [`lib/kylix_dns.ks`](../lib/kylix_dns.ks) e roda também no Erlang oficial. O Kaptain o usa para os nomes dos Services.

```erlang
Maquinas = kylix_dns:hosts(~"""
    10.20.0.10  intranet.trabalho.lab  intranet
    10.20.0.11  git.trabalho.lab
    """, ~"trabalho.lab"),
{ok, _} = kylix_dns:start_link(#{port => 5353, find => Maquinas}).
```

```sh
dig +short -p 5353 @127.0.0.1 intranet.trabalho.lab     # 10.20.0.10
dig +short -p 5353 @127.0.0.1 -x 10.20.0.10             # intranet.trabalho.lab.
```

## Opções

| Opção | Efeito | Padrão |
|---|---|---|
| `find` | Uma função que recebe o nome e diz o que ele é | obrigatória |
| `outside` | Para onde vai a pergunta que não é daqui | recusa |
| `ip`, `port` | Onde escuta. Com a porta 0, o sistema escolhe e `port(Servidor)` diz qual | `{127, 0, 0, 1}`, 53 |
| `ttl` | Por quantos segundos quem perguntou pode guardar a resposta | 5 |
| `connections` | Conexões TCP ao mesmo tempo | 100 |

## De onde vêm os nomes

`find` recebe o nome em minúsculas, sem o ponto final, e devolve tudo o que ele tem, de qualquer tipo. O módulo escolhe o que foi pedido:

| Resposta de `find` | O que o cliente recebe |
|---|---|
| `{ok, [{a, {10, 0, 0, 1}}, {txt, ["v=1"]}]}` | Os registros do tipo pedido. Se não houver nenhum, uma resposta vazia, que não é erro |
| `{ok, [{cname, "outro.nome"}]}` | O apelido e os registros do outro nome, até 8 apelidos seguidos |
| `not_found` | O nome não existe (`NXDOMAIN`) |
| `outside` | O que a função `outside` responder |

Tipos: os que o `inet_dns` do Erlang escreve, como `a`, `aaaa`, `cname`, `ptr`, `txt`, `mx` e `srv`.

`hosts(Texto, Domínio)` faz um `find` a partir de um texto no formato do `/etc/hosts`, com o nome de cada endereço (`dig -x`). Todos os nomes do domínio estão no texto: um que falta não existe. Os de outros domínios são `outside`.

## Passar a pergunta adiante

```erlang
Trabalho = kylix_dns:forward([{tcp, {127, 0, 0, 1}, 5354}]),    % por um túnel, que só leva TCP
Geral    = kylix_dns:forward([{{10, 0, 0, 2}, 53}, {{10, 0, 0, 3}, 53}]),
#{find => Maquinas, outside => kylix_dns:route([{~"trabalho.lab", Trabalho}], Geral)}
```

`forward` usa o primeiro servidor que responder, e avisa a falha (`SERVFAIL`) quando nenhum responde. `route` escolhe pelo domínio, e o mais preciso vale.

`answer(Pergunta, Find, Outside)` responde sem abrir porta, para quem recebe as perguntas de outro jeito. É assim que os pods do Kaptain são atendidos.

## Como se comporta

- **O que não cabe em UDP** é avisado, e o cliente pergunta de novo por TCP. O limite é de 512 bytes, ou o que o cliente informar (EDNS), até 1232.
- **Cada pergunta tem o seu processo.** Uma que demora, ou uma função que falha, não para as outras.
- **O que não é uma pergunta** é ignorado ou recebe o erro do protocolo. O teste envia 20 mil perguntas estragadas.

## O que não faz

Não guarda respostas, não procura na Internet a partir da raiz, não confere DNSSEC, não transfere zonas e não envia o registro `SOA` com o "não existe". Para um domínio público, use um servidor completo.

`make test-dns` roda os 30 testes, no Kylix e no Erlang oficial.
