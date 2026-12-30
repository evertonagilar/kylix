# <picture><source media="(prefers-color-scheme: dark)" srcset="docs/imagens/kylix-readme-symbol-dark.png"><img src="docs/imagens/kylix-readme-symbol-light.png" width="64" align="middle" alt=""></picture> Kylix

**Uma linguagem para a internet, com a simplicidade de um único executável.**

A distribuição de um serviço de software costuma exigir mais do que o próprio código. É preciso preparar o ambiente de execução, instalar bibliotecas e garantir que as versões sejam compatíveis. O Kylix parte de outra proposta: reunir o programa, suas bibliotecas e a máquina virtual em um mesmo arquivo executável para Linux.

De código aberto, o projeto combina um compilador, uma linguagem baseada em Erlang e uma [máquina virtual escrita em Rust](docs/ARQUITETURA.md). Foi concebido para o desenvolvimento de serviços de rede, aplicações web e ferramentas de infraestrutura, com atenção especial à expressividade do código e à simplicidade da distribuição.

## Uma linguagem que aproxima o código do problema

Quem desenvolve sistemas distribuídos trabalha diariamente com informações que chegam de diferentes fontes, protocolos de rede e serviços que precisam responder a eventos. No Kylix, parte dessa complexidade encontra lugar na própria linguagem.

Uma consulta a uma coleção de pods, por exemplo, pode cruzar informações com os nós do cluster usando `join` e agrupar os resultados com `group by`. Uma função pode declarar sua rota HTTP e o tipo de JSON que aceita. O cabeçalho de um protocolo binário pode ser descrito com o tamanho exato de seus campos, sem repetir o layout toda vez que os dados forem lidos ou escritos.

<table>
  <tr><td align="center"><a href="docs/showcase/25.md" title="Anterior: 25"><img src="docs/imagens/showcase/nav/prev.svg" width="31" height="30" alt="Anterior: 25"></a><a href="README.md" title="Exemplo selecionado"><img src="docs/imagens/showcase/nav/01-active.svg" width="25" height="30" alt="Exemplo 01, atual"></a><a href="docs/showcase/02.md" title="Exemplo 02"><img src="docs/imagens/showcase/nav/02.svg" width="25" height="30" alt="Exemplo 02"></a><a href="docs/showcase/03.md" title="Exemplo 03"><img src="docs/imagens/showcase/nav/03.svg" width="25" height="30" alt="Exemplo 03"></a><a href="docs/showcase/04.md" title="Exemplo 04"><img src="docs/imagens/showcase/nav/04.svg" width="25" height="30" alt="Exemplo 04"></a><a href="docs/showcase/05.md" title="Exemplo 05"><img src="docs/imagens/showcase/nav/05.svg" width="25" height="30" alt="Exemplo 05"></a><a href="docs/showcase/06.md" title="Exemplo 06"><img src="docs/imagens/showcase/nav/06.svg" width="25" height="30" alt="Exemplo 06"></a><a href="docs/showcase/07.md" title="Exemplo 07"><img src="docs/imagens/showcase/nav/07.svg" width="25" height="30" alt="Exemplo 07"></a><a href="docs/showcase/08.md" title="Exemplo 08"><img src="docs/imagens/showcase/nav/08.svg" width="25" height="30" alt="Exemplo 08"></a><a href="docs/showcase/09.md" title="Exemplo 09"><img src="docs/imagens/showcase/nav/09.svg" width="25" height="30" alt="Exemplo 09"></a><a href="docs/showcase/10.md" title="Exemplo 10"><img src="docs/imagens/showcase/nav/10.svg" width="25" height="30" alt="Exemplo 10"></a><a href="docs/showcase/11.md" title="Exemplo 11"><img src="docs/imagens/showcase/nav/11.svg" width="25" height="30" alt="Exemplo 11"></a><a href="docs/showcase/12.md" title="Exemplo 12"><img src="docs/imagens/showcase/nav/12.svg" width="25" height="30" alt="Exemplo 12"></a><a href="docs/showcase/13.md" title="Exemplo 13"><img src="docs/imagens/showcase/nav/13.svg" width="25" height="30" alt="Exemplo 13"></a><a href="docs/showcase/14.md" title="Exemplo 14"><img src="docs/imagens/showcase/nav/14.svg" width="25" height="30" alt="Exemplo 14"></a><a href="docs/showcase/15.md" title="Exemplo 15"><img src="docs/imagens/showcase/nav/15.svg" width="25" height="30" alt="Exemplo 15"></a><a href="docs/showcase/16.md" title="Exemplo 16"><img src="docs/imagens/showcase/nav/16.svg" width="25" height="30" alt="Exemplo 16"></a><a href="docs/showcase/17.md" title="Exemplo 17"><img src="docs/imagens/showcase/nav/17.svg" width="25" height="30" alt="Exemplo 17"></a><a href="docs/showcase/18.md" title="Exemplo 18"><img src="docs/imagens/showcase/nav/18.svg" width="25" height="30" alt="Exemplo 18"></a><a href="docs/showcase/19.md" title="Exemplo 19"><img src="docs/imagens/showcase/nav/19.svg" width="25" height="30" alt="Exemplo 19"></a><a href="docs/showcase/20.md" title="Exemplo 20"><img src="docs/imagens/showcase/nav/20.svg" width="25" height="30" alt="Exemplo 20"></a><a href="docs/showcase/21.md" title="Exemplo 21"><img src="docs/imagens/showcase/nav/21.svg" width="25" height="30" alt="Exemplo 21"></a><a href="docs/showcase/22.md" title="Exemplo 22"><img src="docs/imagens/showcase/nav/22.svg" width="25" height="30" alt="Exemplo 22"></a><a href="docs/showcase/23.md" title="Exemplo 23"><img src="docs/imagens/showcase/nav/23.svg" width="25" height="30" alt="Exemplo 23"></a><a href="docs/showcase/24.md" title="Exemplo 24"><img src="docs/imagens/showcase/nav/24.svg" width="25" height="30" alt="Exemplo 24"></a><a href="docs/showcase/25.md" title="Exemplo 25"><img src="docs/imagens/showcase/nav/25.svg" width="25" height="30" alt="Exemplo 25"></a><a href="docs/showcase/02.md" title="Próximo: 02"><img src="docs/imagens/showcase/nav/next.svg" width="31" height="30" alt="Próximo: 02"></a><a href="docs/showcase/auto.md" title="Reprodução automática"><img src="docs/imagens/showcase/nav/auto.svg" width="64" height="30" alt="Reprodução automática"></a><a href="docs/EXEMPLOS.md" title="Índice e arquivos-fonte"><img src="docs/imagens/showcase/nav/index.svg" width="56" height="30" alt="Índice e arquivos-fonte"></a></td></tr>
  <tr><td align="center"><a href="docs/showcase/02.md" title="Avançar para o exemplo 02"><img src="docs/imagens/showcase/01.svg" width="940" alt="Exemplo 01 de 25: código, resultado esperado e comandos"></a></td></tr>
</table>

Essas extensões convivem com características do Erlang, como processos leves, troca de mensagens, supervisão e pattern matching. Arquivos `.ks` e `.erl` podem fazer parte de um mesmo projeto, e a VM executa bytecode BEAM, inclusive o produzido pelo compilador oficial do Erlang. Assim, o Kylix procura ampliar a experiência de desenvolvimento sem abandonar o modelo de concorrência que tornou o Erlang conhecido.

[Explore a linguagem](docs/SINTAX_SUGAR.md) · [Tipos e validação](docs/REFINAMENTOS.md) · [Desenvolvimento web](docs/FLASH.md) · [Streaming](docs/STREAM.md) · [Protocolos](docs/PROTO.md)

## Do código ao executável

O compilador gera bytecode BEAM. O comando `kylix build` reúne esse código, as bibliotecas necessárias e a máquina virtual em um arquivo que pode ser executado em outro Linux compatível, sem instalar Kylix ou Erlang no destino.

Em uma [medição documentada em 25 de dezembro de 2026](docs/EXECUTAVEL.md), um programa simples ocupou 5,6 MB e iniciou em 0,1 segundo. A aplicação de votação do projeto, que utiliza Cowboy e um cliente RabbitMQ, gerou um executável de 10 MB. São resultados de exemplos específicos, não garantias para qualquer aplicação.

A VM foi projetada para operar com um orçamento de memória configurável, de 8 MB por padrão, e pode recorrer ao disco quando os dados excedem esse orçamento. Atualmente, tem como alvo Linux x86-64 com glibc 2.34 ou posterior e executa em um núcleo. Algumas funcionalidades, como criptografia, TLS e zstd, dependem de bibliotecas do sistema. A [documentação de uso](docs/USO.md#limites-conhecidos) descreve os limites de compatibilidade.

## Uma linguagem colocada à prova

O Kylix serve de base para projetos que enfrentam problemas concretos de infraestrutura. Em vez de avaliar a linguagem apenas com pequenos programas, seu ecossistema reúne aplicações que exercitam a rede, a concorrência, os protocolos e a distribuição de executáveis.

O [Kaptain](https://github.com/evertonagilar/kaptain) permite executar clusters locais compatíveis com parte da API do Kubernetes e utiliza os projetos [kcri](https://github.com/evertonagilar/kcri) e [kcni](https://github.com/evertonagilar/kcni) para contêineres e rede. O [KCenter](https://github.com/evertonagilar/kcenter) acompanha os recursos e a conectividade desses clusters em uma interface central.

Na área de redes, o [KLink](https://github.com/evertonagilar/klink) conecta serviços TCP entre máquinas e o [KProxy](https://github.com/evertonagilar/kproxy) encaminha requisições HTTP. O ecossistema inclui ainda o [kutils](https://github.com/evertonagilar/kutils), com utilitários de terminal, e o [Voting App](https://github.com/evertonagilar/kylix_voting_app), uma aplicação web integrada a RabbitMQ e CouchDB.

## Início rápido

Para experimentar o Kylix, prepare um Linux x86-64 com glibc 2.34 ou mais recente, Git, Make e Docker.

```sh
git clone --recurse-submodules https://github.com/evertonagilar/kylix
cd kylix
make vm
export PATH="$PWD/build/otp/bin:$PATH"
```

O primeiro exemplo consulta uma coleção de pedidos, selecionando compras de pelo menos R$ 100 e ordenando os clientes pelo valor:

```sh
kylix build examples/pedidos.ks
./pedidos
```

A saída apresenta `Lia` e `Ana`, uma por linha. Para explorar o desenvolvimento web, o [exemplo de site e API](examples/site.ks) atende requisições HTML e JSON:

```erlang
inicio(_) get "/" -> ~h"<h1>Olá, Kylix!</h1>".
soma(Req) get "/soma/<int:a>/<int:b>" ->
    #{soma => Req.args.a + Req.args.b}.
```

```sh
kylix build examples/site.ks
./site
```

Abra [a página inicial](http://127.0.0.1:8090/) ou [a API de soma](http://127.0.0.1:8090/soma/2/3), que responde `{"soma":5}`. Na primeira compilação, poderá ser necessário acesso à internet para baixar as dependências. Encerre o servidor com Ctrl+C.

## Documentação

[Guia de uso](docs/USO.md) · [Linguagem](docs/SINTAX_SUGAR.md) · [Arquitetura](docs/ARQUITETURA.md) · [Executáveis](docs/EXECUTAVEL.md) · [Todos os guias](docs/)

## Licença

[Apache License 2.0](LICENSE).

As bibliotecas do Erlang/OTP e os dados Unicode têm licenças próprias. Ao redistribuir a imagem, mantenha os avisos de `/opt/kylix/licenses/OTP/`.
