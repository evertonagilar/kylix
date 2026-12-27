# kylix_service

Um programa que se instala como serviço do Linux, e que se retira. Fica em [`lib/kylix_service.ks`](../lib/kylix_service.ks), roda também no Erlang oficial e precisa do systemd. O KLink o usa no `klink service install`.

```erlang
Spec = #{name => ~"site", program => ~"site", args => [~"--port", ~"8080", ~"--data", ~"{state}"], state => true},
{ok, installed} = kylix_service:install(Spec),
~"active" = kylix_service:status(~"site"),
ok = kylix_service:remove(~"site").
```

O programa é o próprio executável, feito com `kylix build`. `install` o copia para `/usr/local/bin`, escreve a unidade em `/etc/systemd/system`, inicia o serviço e confere por dois segundos se ele continua de pé. Precisa de root; o serviço, não.

| Função | O que faz |
|---|---|
| `install(Spec)` | Instala, ou troca o que já estava. Responde `{ok, installed}`, `{ok, updated}` ou `{error, Problema}` |
| `args(Nome)` | Os argumentos com que ele foi instalado, para instalar de novo com algo a mais |
| `remove(Nome)`, `remove(Nome, #{state => true})` | Retira. Os dados em `/var/lib/NOME` só vão embora com `state => true` |
| `status(Nome)` | `not_installed` ou o que o systemd diz: `active`, `failed`... |
| `log(Nome, N)` | As últimas `N` linhas que ele escreveu |
| `unit(Spec)` | O texto da unidade, sem tocar em nada |
| `home()` | A pasta da pessoa, mesmo quando o comando veio pelo `sudo` |

## O que vai na `Spec`

| Chave | O que é |
|---|---|
| `name`, `program` | O nome do serviço e o do executável. Letras minúsculas, dígitos e `-` |
| `args` | Os argumentos. `{state}`, `{credentials}` e `{runtime}` viram as pastas do serviço |
| `state` | `true` cria `/var/lib/NOME`. Com o nome de uma pasta, começa com uma cópia dela |
| `credentials` | `#{Nome => Arquivo}`. São copiados para `/etc/NOME`, que só o root lê, e o systemd os entrega ao serviço |
| `env`, `memory`, `description` | Variáveis, o limite de memória (`~"64M"`) e a descrição |
| `low_ports` | `true` para escutar em portas abaixo de 1024 |
| `helper` | O que só o root pode fazer. Veja abaixo |

### O ajudante

Alguns serviços precisam de uma coisa que só o root faz, como pôr um nome no `/etc/hosts`. O serviço continua sem privilégios: ele escreve um pedido em `{runtime}`, e o systemd roda o mesmo programa, por um instante, como root.

```erlang
helper => #{file => ~"names", args => [~"names", ~"{runtime}"], stop => [~"names", ~"clear"],
            writes => [~"/etc"], capabilities => [~"CAP_NET_ADMIN"]}
```

`args` roda a cada vez que o serviço escreve `file`. `stop` roda quando ele termina, também se cair. O ajudante só escreve nas pastas de `writes` e só tem as permissões de `capabilities`. **Ele deve desconfiar do que lê:** quem invadir o serviço escreve o que quiser nesse arquivo.

## Garantias

- **Sem root.** O systemd cria um usuário que só existe enquanto o serviço roda (`DynamicUser`), sem acesso às pastas das pessoas e com o sistema em modo de leitura.
- **Tudo ou nada.** Se um serviço novo não fica de pé, o que foi escrito é retirado, e `{stopped, Registro}` traz o que ele disse. Se era uma mudança em um serviço que já existia, o anterior volta, com o programa, as opções e os segredos de antes.
- **Só mexe no que é seu.** A unidade tem uma marca na primeira linha. Sem ela, ou se o nome já é de um serviço da distribuição, a resposta é `{not_ours, Arquivo}`.
- **Texto não vira configuração.** Aspas, `%`, `$` e `\` são protegidos, e uma quebra de linha é recusada.

O `MemoryDenyWriteExecute` do systemd não é usado, porque o Kylix cria código de máquina enquanto roda.

`make test-service` usa uma pasta no lugar do sistema e um `systemctl` de mentira. O uso com o systemd de verdade é provado pelo KLink.
