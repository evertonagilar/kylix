# Kylix

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/branding/identity/symbol-on-dark.svg">
    <img src="docs/branding/identity/symbol.svg" width="128" alt="Monograma do Kylix">
  </picture>
</p>

**Kylix é uma linguagem e uma máquina virtual para criar programas que cabem em um único executável Linux.**

Na **linguagem Kylix** (`.ks`), você pode consultar coleções com `from` e `select`, trocar mensagens entre processos e definir uma rota HTTP na própria função que atende o pedido.

A **VM Kylix** acompanha o programa e suas bibliotecas. Copie o executável para outro Linux compatível e rode sem instalar o ambiente de desenvolvimento. A VM usa um núcleo e tem limite de memória configurável, com 8 MB por padrão e apoio em disco.

## Cinco programas em Kylix

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/imagens/exemplo-site.svg">
  <img src="docs/imagens/exemplos.svg" width="940" alt="Cinco exemplos de Kylix com suas saídas. Os links abaixo abrem o código completo de cada programa.">
</picture>

[01 · Texto](examples/ola.ks)　 [02 · Consultas](examples/pedidos.ks)　 [03 · Campos opcionais](examples/perfil.ks)　 [04 · Processos](examples/mensagem.ks)　 [05 · Site e API](examples/site.ks)

## Início rápido

Em Linux x86-64 com glibc 2.34 ou mais recente, Git, Make e Docker, compile o Kylix e adicione os comandos ao caminho deste terminal.

```sh
git clone --recurse-submodules https://github.com/evertonagilar/kylix
cd kylix
make vm
export PATH="$PWD/build/otp/bin:$PATH"
```

### Consultar uma lista de pedidos

Na raiz do repositório, compile o [segundo exemplo](examples/pedidos.ks). Ele seleciona as compras de pelo menos R$ 100 e lista os clientes em ordem decrescente de valor.

```sh
kylix build examples/pedidos.ks
./pedidos
```

A saída traz `Lia` e `Ana`, uma por linha. Para testar outro programa, troque `pedidos` pelo nome do arquivo escolhido nos dois comandos.

### Publicar uma página e uma API local

O [quinto exemplo](examples/site.ks) usa duas funções para servir HTML e JSON. A rota da soma recebe dois inteiros pela URL.

```erlang
inicio(_) get "/" -> ~h"<h1>Olá, Kylix!</h1>".
soma(Req) get "/soma/<int:a>/<int:b>" ->
    #{soma => Req.args.a + Req.args.b}.
```

```sh
kylix build examples/site.ks
./site
```

A primeira compilação pode precisar de internet para baixar as dependências. Abra [a página inicial](http://127.0.0.1:8090/) e [a soma de 2 e 3](http://127.0.0.1:8090/soma/2/3). A API responde `{"soma":5}`. Pressione Ctrl+C para encerrar o servidor.

## Arquitetura

O comando `kylix build` compila o código, reúne as dependências e inclui a VM no arquivo que você distribui.

```mermaid
flowchart TB
    fonte["Programa Kylix · .ks"] --> compilador["Compilador Kylix"]
    compilador --> codigo["Bytecode · .beam"]
    libs["Bibliotecas do projeto e do OTP"] --> pacote
    codigo --> pacote["kylix build"]
    vm["VM Kylix"] --> pacote
    pacote --> app["Executável único"]
    app --> linux["Linux x86-64"]
    classDef destaque fill:#A91B32,color:#FFFFFF,stroke:#A91B32
    classDef base fill:#24282C,color:#FFFFFF,stroke:#24282C
    class fonte,vm,app destaque
    class compilador,codigo,libs,pacote,linux base
```

**Compatibilidade com Erlang/OTP.** A VM Kylix executa bytecode BEAM, inclusive módulos compilados pelo `erlc` oficial. Assim, você pode combinar arquivos `.ks` e `.erl` no mesmo projeto e aproveitar bibliotecas e supervisores do ecossistema OTP. Confira os [limites de compatibilidade](docs/USO.md#limites-conhecidos) e a [arquitetura interna](docs/ARQUITETURA.md).

## Limites atuais

A VM roda em um núcleo e tem como alvo Linux x86-64. Alguns recursos, como `crypto`, TLS e `zstd`, dependem de bibliotecas do sistema; consulte os [limites conhecidos](docs/USO.md#limites-conhecidos) antes de escolher o ambiente de destino.

## Feito com o Kylix

- [Kaptain](https://github.com/evertonagilar/kaptain) executa clusters locais com [kcri](https://github.com/evertonagilar/kcri) e [kcni](https://github.com/evertonagilar/kcni). O [KCenter](https://github.com/evertonagilar/kcenter) acompanha vários clusters em uma tela.
- [KLink](https://github.com/evertonagilar/klink) conecta serviços TCP entre redes. [KProxy](https://github.com/evertonagilar/kproxy) encaminha requisições HTTP.
- [kutils](https://github.com/evertonagilar/kutils) oferece comandos de terminal. O [Voting App](https://github.com/evertonagilar/kylix_voting_app) mostra uma aplicação completa com RabbitMQ e CouchDB.

## Documentação

[Guia de uso](docs/USO.md) · [Sintaxe de `.ks`](docs/SINTAX_SUGAR.md) · [Aplicações web](docs/FLASH.md) · [Distribuição](docs/EXECUTAVEL.md) · [Todos os guias](docs/)

## Licença

[Apache License 2.0](LICENSE).

As bibliotecas do Erlang/OTP e os dados Unicode têm licenças próprias. Ao redistribuir a imagem, mantenha os avisos de `/opt/kylix/licenses/OTP/`.
