# Réplicas com os mesmos dados (`provider: distributed`)

Com `provider: distributed`, uma [store](KV.md) ou as [sessões](SECURITY.md#sessões-255) ficam na memória de **todas** as réplicas da aplicação. Uma réplica pode cair, sair ou ser trocada, e nada se perde enquanto a maioria estiver lá. Não há banco nem Redis para instalar.

O programa não muda. A aplicação diz *o que* é distribuído:

```yaml
kv:
  carts:
    provider: distributed
security:
  session:
    provider: distributed
```

Quem a instala diz *com quem*, no ambiente. Sem essas variáveis, o programa é um grupo de um só: tudo funciona, e acaba com ele.

O exemplo completo, com o manifesto do Kubernetes, está em [`examples/grupo`](../examples/grupo).

## 1. Quando usar

| Serve para | Não serve para |
|---|---|
| Sessões, carrinhos, locks, contadores, deduplicação, o estado de um controlador | Dados que precisam continuar depois que **todas** as réplicas param |
| Até 128 MB por grupo | Mais do que cabe na memória de cada réplica |
| Réplicas próximas, em uma rede de poucos milissegundos | Réplicas em continentes diferentes: toda escrita espera a maioria |

Os dados estão só na memória. Parar todas as réplicas apaga tudo. Para guardar, use `sqlite` ou `redis`.

## 2. No Kubernetes

O grupo é o conjunto dos pods de um Deployment ou StatefulSet. Cada pod precisa de:

- uma conta que leia e grave um ConfigMap e consulte pods, no namespace dela;
- um segredo aleatório, igual para todos;
- o próprio nome, UID e IP, que o Kubernetes informa.

```bash
kubectl create secret generic grupo --from-literal=segredo="$(openssl rand -base64 48)"
kubectl apply -f examples/grupo/kubernetes.yaml
```

O [manifesto do exemplo](../examples/grupo/kubernetes.yaml) tem tudo isso. Ao adaptar para outra aplicação, mantenha:

| No manifesto | Por quê |
|---|---|
| `resourceNames: [kylix-cluster-NOME]` | A conta só grava o ConfigMap do grupo dela. `NOME` é o `KYLIX_CLUSTER_NAME` |
| `readinessProbe` com `kylix_cluster:is_ready()` | O Kubernetes só manda pedidos a quem já tem tudo, e uma troca de versão espera o novo receber os dados |
| `maxSurge: 1, maxUnavailable: 0` | Um novo entra antes de um antigo sair |
| `terminationGracePeriodSeconds: 30` | O pod sai do grupo antes de acabar, o que leva até 8 segundos |

**Use três réplicas.** Com três, uma pode cair. Com cinco, duas.

Não apague pods com `--force`. O grupo confia no Kubernetes para saber que um pod acabou, e `--force` diz isso sem conferir.

## 3. Com uma lista fixa

Fora do Kubernetes, todos recebem a mesma lista:

```bash
KYLIX_CLUSTER=static
KYLIX_CLUSTER_NAME=loja
KYLIX_CLUSTER_MEMBER=a
KYLIX_CLUSTER_MEMBERS=a=10.0.0.1:7946,b=10.0.0.2:7946,c=10.0.0.3:7946
KYLIX_CLUSTER_SECRET_FILE=/etc/loja/segredo
```

Só `KYLIX_CLUSTER_MEMBER` muda de uma máquina para outra. O grupo começa quando a maioria da lista está no ar, e nunca funciona com menos do que ela. Mudar a lista pede que todos recomecem com a nova.

## 4. As variáveis

Um nome desconhecido ou um que não é deste modo é um erro, antes de o programa começar.

| Variável | Modo | Valor |
|---|---|---|
| `KYLIX_CLUSTER` | | `static` ou `kubernetes` |
| `KYLIX_CLUSTER_NAME` | os dois | O nome do grupo: letras minúsculas, dígitos e `-` |
| `KYLIX_CLUSTER_MEMBER` | os dois | O nome deste membro. No Kubernetes, o do pod |
| `KYLIX_CLUSTER_SECRET_FILE` | os dois | O arquivo do segredo, com 32 caracteres ou mais |
| `KYLIX_CLUSTER_SECRET` | os dois | O segredo, no lugar do arquivo. Assim ele não pode ser trocado sem reiniciar |
| `KYLIX_CLUSTER_PORT` | os dois | A porta. Padrão: a da lista, ou 7946 |
| `KYLIX_CLUSTER_LISTEN` | os dois | O IP desta máquina em que a porta abre. Padrão: todos |
| `KYLIX_CLUSTER_MEMBERS` | `static` | A lista, com até 15 nomes |
| `KYLIX_CLUSTER_UID` | `kubernetes` | `metadata.uid` |
| `KYLIX_CLUSTER_ADDRESS` | `kubernetes` | `status.podIP` |
| `KYLIX_CLUSTER_ACCOUNT` | `kubernetes` | A pasta da conta. Padrão: a que o Kubernetes monta |

Todas as stores e sessões distribuídas do programa usam o mesmo grupo. A única opção da store é `max-entries` (100000).

Um segundo programa com o mesmo ambiente, como um comando executado por `kubectl exec` no mesmo pod, tenta abrir a mesma porta e falha. Separe o cliente do servidor em dois executáveis.

## 5. O que é garantido

- **Uma leitura vê tudo o que já foi respondido**, em qualquer réplica. Sair em uma encerra a sessão em todas, na hora.
- **Uma escrita respondida está na maioria das réplicas.** A queda de uma minoria não a perde.
- **Cada chave muda por inteiro**, e `compare_and_set`, `if_absent` e `increment` valem entre réplicas. Não há transação de várias chaves.
- **Sem a maioria, a resposta é `unavailable`**, também para ler. Uma réplica isolada não sabe se a sessão foi encerrada, e não diz que ela vale.
- **Nunca há dois grupos.** Na dúvida, um programa que começa espera.

`timeout` continua a significar que ninguém sabe se a mudança foi feita.

### O que acontece quando algo falha

| Situação | O que se vê |
|---|---|
| Uma réplica comum cai | Nada |
| Quem lidera cai | Os pedidos esperam a eleição, em geral de 2 a 3 segundos, e seguem |
| Quem lidera sai em ordem | Os pedidos seguem: a liderança é passada antes |
| Uma réplica fica isolada | Ela responde `unavailable`; as outras seguem |
| A maioria cai ao mesmo tempo | `unavailable` nas que ficaram |
| Todas caem | Um grupo novo e vazio. O log diz `what they had is lost` |

**Se a maioria foi perdida de vez**, as réplicas que ficaram não recomeçam sozinhas, porque as outras podem estar só isoladas. Quando tiver certeza de que acabaram, reinicie as que ficaram: um grupo vazio começa. No Kubernetes, `kubectl delete pod` nas que restam.

**Com duas réplicas** no Kubernetes, a queda da que não lidera não interrompe nada, e a da que lidera interrompe. Com uma lista de duas, qualquer queda interrompe. Por isso, três.

## 6. Acompanhar

`kylix_cluster:is_ready()` diz se este membro pode responder agora. `kylix_cluster:status()` responde `none`, se o programa não tem nada distribuído, ou um mapa:

| Campo | O que é |
|---|---|
| `state` | `seeking` (procura o grupo), `joining` (pediu para entrar), `learner` (recebe os dados), `voter` (conta para a maioria) |
| `is_leader`, `leader`, `members` | Quem lidera e quem está no grupo |
| `redundancy` | Quantas réplicas podem cair **agora** sem parar o grupo. É o número para vigiar: em 0, a próxima queda para tudo |
| `applied`, `last` | Até onde este membro chegou, e até onde vai o log |
| `entries`, `entry_bytes`, `log_bytes` | O que está guardado |
| `counters` | Desde o início: bytes, escritas e o tempo delas, leituras, conflitos, `unavailable`, eleições |

```mermaid
stateDiagram-v2
    [*] --> seeking
    seeking --> joining: achou o grupo
    seeking --> voter: começou um grupo
    joining --> learner: quem lidera aceitou
    learner --> voter: recebeu tudo
    voter --> [*]: sai em ordem
    voter --> seeking: o grupo seguiu sem ele
```

## 7. Segurança

- Os membros falam por TLS 1.3, e os dois lados mostram um certificado. A autoridade vem do segredo e do nome do grupo: não há certificado para gerar nem renovar.
- Quem tem outro segredo, ou o mesmo segredo em outro grupo ou namespace, não passa do TLS.
- **Quem tem o segredo lê e muda tudo.** Ele vale tanto quanto os dados. Guarde-o em um Secret ou em um arquivo que só o programa leia, e feche a porta 7946 para o resto da rede.
- Os valores ficam sem cifra na memória. As sessões são cifradas com uma chave que só está no cookie.
- A distribuição do Erlang não é usada: um membro não executa código do outro.

**Trocar o segredo sem parar.** O arquivo pode ter dois, um por linha. O primeiro é o deste membro, e os demais ainda são aceitos. O arquivo é relido a cada 10 segundos.

1. `antigo` e `novo`, em todos;
2. `novo` e `antigo`, em todos;
3. só `novo`, em todos.

Espere cada passo chegar a todas as réplicas. No Kubernetes, um Secret montado leva cerca de um minuto.

## 8. Como funciona

Os membros usam o Raft. Um deles lidera e dá uma ordem a todas as mudanças, e uma mudança vale quando a maioria a tem.

| Módulo | O que faz |
|---|---|
| `kylix_consensus` | O Raft: uma função sem efeitos, que recebe o que aconteceu e diz o que fazer |
| `kylix_cluster_data` | As entradas, e como cada mudança as altera |
| `kylix_cluster_link` | TLS entre os membros |
| `kylix_cluster_join`, `kylix_cluster_kubernetes` | Achar o grupo, ou provar que pode começar um |
| `kylix_cluster` | O processo que junta tudo |
| `kylix_kv_distributed` | O provider |

- **Por que o Raft.** Uma sessão encerrada não pode voltar, e um `compare_and_set` precisa de uma só resposta. Um protocolo que junta versões depois, como os de *gossip* ou CRDT, aceitaria as duas. O preço é não responder sem a maioria.
- **Um processo que recomeça é outro membro.** Ele perdeu a memória, e com ela os votos que deu. Se voltasse com o mesmo nome, poderia votar duas vezes. Ele entra como `learner`, recebe tudo e só então conta.
- **Ler** pergunta a quem lidera, que confirma com a maioria que ainda lidera. Muitas leituras ao mesmo tempo usam uma só pergunta.
- **Os votantes mudam um de cada vez**, e são no máximo 7. Os demais recebem tudo e não votam.
- **Quem passa a liderança** para de aceitar mudanças, espera o sucessor ter tudo e só então o chama. Sem isso o sucessor perderia a votação.
- **Começar um grupo** pede uma prova. Na lista fixa, a maioria promete ser daquele grupo, e cada um promete uma vez. No Kubernetes, um ConfigMap guarda os votantes; outro grupo só começa quando o servidor da API confirma que os pods de todos acabaram.
- **O relógio dos prazos** é o de quem lidera, e não anda para trás. Os relógios das máquinas podem discordar.

Os testes do consenso simulam centenas de grupos com mensagens perdidas, repetidas e fora de ordem, quedas e partições, e conferem que ninguém discorda. Os do provider usam processos reais, com `kill -9`, `SIGSTOP` e cortes de rede. Os do [Kaptain](https://github.com/evertonagilar/kaptain) usam pods.

```bash
make test-cluster                                   # aqui
make -C test/projects/kaptain test-cluster          # em pods
make bench-cluster                                  # as medidas abaixo
```

## 9. Medidas

Três membros no mesmo computador (Ryzen 7 9700X), sem o custo de uma rede, com valores pequenos, em 31/12/2026:

| Operação | Por vez | Por segundo | p50 | p99 |
|---|---|---|---|---|
| Gravar, em quem lidera | 1 | 3.900 | 0,24 ms | 0,60 ms |
| Gravar, em quem lidera | 50 | 30.400 | 1,60 ms | 2,31 ms |
| Gravar, em outro | 50 | 22.600 | 2,13 ms | 4,95 ms |
| Ler, em quem lidera | 50 | 102.000 | 0,34 ms | 4,67 ms |
| Ler, em outro | 1 | 7.300 | 0,12 ms | 0,31 ms |
| Ler, em outro | 50 | 108.000 | 0,45 ms | 0,75 ms |

Cada membro usou de 18 a 25 MB. Um que entra em um grupo com 30.000 entradas, enquanto os outros as mudam, conta para a maioria em menos de um segundo.

Em uma rede, some a cada operação o tempo de ida e volta até a maioria.

## 10. Limites

- 128 MB por grupo, somando as chaves e os valores; acima disso, `full`.
- Um valor tem até 1 MB, e uma chave até 1 KB, como em toda store.
- Os membros de um grupo precisam de versões do Kylix com o mesmo formato de dados. Hoje só há um, o 1.
- Tudo passa por quem lidera: mais réplicas dão mais segurança, e não mais escritas por segundo.
