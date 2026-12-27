# Regras para quem desenvolve este projeto

**Prioridade: tudo em Kylix.** Vale para o código, os testes, os scripts e as ferramentas: escreva em `.ks` (ou Erlang puro em `.erl`), nunca em shell, Python ou outra linguagem. Os projetos em `test/projects` existem para validar o Kylix.

- Makefile e Dockerfile só chamam os programas em Kylix.
- Faltou um recurso no Kylix? Não contorne com outra linguagem: abra uma issue no repositório do Kylix e implemente o suporte lá, com teste.
- Arquivos `.erl` têm só a sintaxe do Erlang. As facilidades do Kylix ficam nos `.ks`.
- Exceções: a VM, em Rust, só nos arquivos `vm/kylix_vm.rs` e `vm/kylix_bif.rs` e sem crates; o Erlang oficial, como juiz dos testes; e os códigos originais do ems-bus e do unb-servicos, que não são alterados.

# README e Makefile

- O README.md apresenta o projeto, e o `docs/` ensina: siga [docs/INSTRUCOES_README.md](docs/INSTRUCOES_README.md).
- `make help` lista os alvos. Cada alvo novo tem a sua descrição depois de `##`.
- Mudou uma opção, um alvo ou um comando? Atualize o README no mesmo pull request e rode `make test-projects PROJECT=nome` na pasta do Kylix.

# Issues divididas entre agentes

As issues com a etiqueta `gemini` são do Gemini. As outras são do Claude ou ainda não têm dono: não comece uma delas sem pedir. Para ver as suas, em todos os repositórios:

```sh
gh search issues --owner evertonagilar --label gemini --state open
```

1. Pegue uma de cada vez, na ordem de prioridade escrita na issue (`Prioridade: 1` primeiro). Comente "Comecei" nela, para ninguém repetir o trabalho.
2. Trabalhe em um clone ou `git worktree` seu, em um branch `issue-N` criado do branch principal atualizado (`v1.0.5` no kylix, `main` nos outros). Não use a pasta de trabalho do usuário: outra pessoa edita nela, e pode haver um cluster rodando sobre o `build/otp`.
3. Nada de `make otp`, `make vm`, `make local` ou `make bin` fora do seu clone.
4. Um commit por assunto, com teste. Rode as suítes que a issue pede, e diga no pull request o que rodou e o que não rodou.
5. Abra um pull request e pare aí. Quem revisa integra e fecha a issue.
6. Achou outro defeito? Abra uma issue sem etiqueta, com um exemplo pequeno.
7. Dúvida sobre o que foi pedido: pergunte na issue e passe para a próxima.
