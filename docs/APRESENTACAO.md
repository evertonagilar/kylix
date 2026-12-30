# Apresentação do Kylix

O Kylix é uma linguagem de código aberto baseada em Erlang, com uma máquina virtual escrita em Rust. Foi criado para desenvolver serviços de rede, aplicações web e ferramentas de infraestrutura e distribuí-los em um único executável Linux, reunindo código, bibliotecas e ambiente de execução.

[Arquivos-fonte e instruções dos 25 exemplos](EXEMPLOS.md).

Kylix preserva processos leves, troca de mensagens, supervisão e pattern matching do Erlang. Arquivos `.ks` e `.erl` podem coexistir no mesmo projeto, e a VM executa bytecode BEAM.

[Consultas e sintaxe](SINTAX_SUGAR.md) · [Tipos e validação](REFINAMENTOS.md) · [Web](FLASH.md) · [Streaming](STREAM.md) · [Protocolos](PROTO.md)

## Do código ao executável

O comando `kylix build` gera executáveis que dispensam a instalação do Kylix e do Erlang no destino. Em [medições documentadas](EXECUTAVEL.md), um programa simples ocupou 5,6 MB e iniciou em 0,1 segundo; a aplicação web de votação gerou um executável de 10 MB. São resultados de exemplos específicos.

A VM usa um orçamento de memória configurável (8 MB por padrão) e pode recorrer ao disco. O alvo atual é Linux x86-64 com glibc 2.34 ou posterior, em um núcleo. Algumas funcionalidades exigem bibliotecas do sistema. Consulte os [limites conhecidos](USO.md#limites-conhecidos).

## Ecossistema

O Kylix já é utilizado em projetos de infraestrutura e aplicações web:

- [Kaptain](https://github.com/evertonagilar/kaptain) — clusters locais compatíveis com parte da API Kubernetes, com [kcri](https://github.com/evertonagilar/kcri) e [kcni](https://github.com/evertonagilar/kcni) para contêineres e rede.
- [KCenter](https://github.com/evertonagilar/kcenter) — acompanhamento de recursos e conectividade dos clusters.
- [KLink](https://github.com/evertonagilar/klink) e [KProxy](https://github.com/evertonagilar/kproxy) — conectividade entre máquinas e encaminhamento HTTP.
- [kutils](https://github.com/evertonagilar/kutils) e [Voting App](https://github.com/evertonagilar/kylix_voting_app) — utilitários de terminal e uma aplicação web integrada a RabbitMQ e CouchDB.

## Experimente

Em Linux x86-64 com glibc 2.34 ou posterior, Git, Make e Docker:

```sh
git clone --recurse-submodules https://github.com/evertonagilar/kylix
cd kylix
make vm
export PATH="$PWD/build/otp/bin:$PATH"
kylix build examples/pedidos.ks
./pedidos
```

O programa imprime `Lia` e `Ana`, uma por linha. Para desenvolvimento web, experimente também o [exemplo de site e API](../examples/site.ks) com `kylix build examples/site.ks` e `./site` (porta 8090; encerre com Ctrl+C). A primeira compilação pode precisar de internet para baixar dependências.

## Documentação

[Guia de uso](USO.md) · [Linguagem](SINTAX_SUGAR.md) · [Arquitetura](ARQUITETURA.md) · [Executáveis](EXECUTAVEL.md) · [Todos os guias](./)

## Licença

[Apache License 2.0](../LICENSE). As bibliotecas Erlang/OTP e os dados Unicode têm licenças próprias. Ao redistribuir a imagem, mantenha os avisos de `/opt/kylix/licenses/OTP/`.

