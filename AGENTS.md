# Regras para quem desenvolve este projeto

**Prioridade: tudo em Kylix.** Vale para o código, os testes, os scripts e as ferramentas: escreva em `.ks` (ou Erlang puro em `.erl`), nunca em shell, Python ou outra linguagem. Os projetos em `test/projects` existem para validar o Kylix.

- Makefile e Dockerfile só chamam os programas em Kylix.
- Faltou um recurso no Kylix? Não contorne com outra linguagem: abra uma issue no repositório do Kylix e implemente o suporte lá, com teste.
- Arquivos `.erl` têm só a sintaxe do Erlang. As facilidades do Kylix ficam nos `.ks`.
- Exceções: a VM, em Rust, só nos arquivos `vm/kylix_vm.rs` e `vm/kylix_bif.rs` e sem crates; o Erlang oficial, como juiz dos testes; e os códigos originais do ems-bus e do unb-servicos, que não são alterados.
