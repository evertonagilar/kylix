# kylix_events

O kernel avisa quando um arquivo muda, e o aviso chega como mensagem. Nenhum processo precisa olhar de tempos em tempos. Fica em [`lib/kylix_events.ks`](../lib/kylix_events.ks), funciona só no Linux e só na VM do Kylix.

```erlang
{ok, Ref} = kylix_events:watch(~"/etc/app", [close_write, moved_to]),
receive
    {file_event, Ref, _, ~"/etc/app/app.conf"} -> recarregar()
end.
```

| Função | Efeito |
|---|---|
| `watch(Caminho, Eventos)` | `{ok, Ref}`, e os avisos vão para quem chamou. `{error, enoent}` se não existe |
| `unwatch(Ref)` | Depois dela não chega mais nada, nem o que estava a caminho |

A inscrição acaba sozinha quando o processo que a fez termina.

| Evento | Quando |
|---|---|
| `modify`, `close_write` | Algo foi escrito; quem escreveu fechou o arquivo |
| `create`, `delete` | Algo entrou ou saiu da pasta |
| `moved_from`, `moved_to` | Troca de nome: o nome antigo e o novo |
| `attrib` | Permissões, dono, datas |
| `delete_self`, `move_self` | O próprio arquivo observado |
| `overflow` | Sempre pode chegar: o kernel perdeu avisos. Olhe tudo de novo |
| `gone` | Sempre pode chegar, e é o último: o arquivo não existe mais |

## O que saber antes de usar

- **Um aviso é um sinal para olhar o arquivo, e não um histórico.** O kernel junta avisos iguais seguidos e pode perder alguns. Leia o estado atual, como faz o [`kylix_reconcile`](RECONCILE.md).
- **Para um arquivo de configuração, observe a pasta.** Editores e o Kubernetes gravam um arquivo novo e trocam o nome; quem observa o arquivo antigo recebe `gone`.
- **Subpastas não entram.** Cada uma precisa da própria inscrição.
- **Mudanças feitas por outra máquina** em um disco de rede não são avisadas.
- `/sys/fs/cgroup` funciona: `cgroup.events` e `memory.events` avisam por `modify` quando os programas de um grupo terminam ou estouram a memória. O resto de `/sys` e `/proc` não.

## Como foi feito

A VM tem uma só espera (`poll`) para sockets, programas, terminal e tempos. O `inotify` entra nela como mais um descritor: `open_port({events, inotify}, [binary])` devolve uma porta cujos dados são os avisos do kernel, sem tradução. Dois pedidos de `port_control` acrescentam e retiram arquivos. Isso é tudo o que está em Rust.

O resto é um processo em Kylix, que nasce na primeira inscrição. Um descritor basta para todos os arquivos, porque o Linux dá só 128 por usuário. Pedidos para o mesmo arquivo dividem a mesma observação do kernel, e cada um recebe o que pediu.

Com nada mudando, o custo é zero: a VM não acorda. O teste confere.

## O que não entrou, e por quê

| Fonte | Situação |
|---|---|
| `pidfd` | Já é como o fim de um programa chega (`exit_status`) |
| `timerfd`, `eventfd`, `signalfd` | A espera da VM já trata tempos, threads e sinais. Seriam mais descritores para o mesmo efeito |
| `netlink` | Virá com o módulo `socket` ([#92](https://github.com/evertonagilar/kylix/issues/92)) |
| Pressão de memória (PSI) | Precisa de outro tipo de espera (`POLLPRI`). Entra quando o Kaptain fizer pods dormirem |
| `epoll` | Só compensa com milhares de descritores, e o ganho não foi medido |
| `io_uring`, `fanotify` | Sem uso que justifique o código |
