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

# Especificação da linguagem

- Consulte [spec/README.md](spec/README.md), [gramática EBNF](spec/kylix.ebnf) e regras semânticas antes de propor sintaxe, escrever exemplos ou alterar o compilador. A edição 0.1 é a referência normativa do perfil implementado; a matriz de compatibilidade e os testes identificam as lacunas e propostas que ainda exigem validação.
- Código novo `.ks` usa a sintaxe moderna e contratos obrigatórios; não use formas legadas para contornar tipos/diagnósticos. Declare enums simbólicos fechados. `.erl` mantém a sintaxe Erlang.
- Persistência em `.ks`: SQL de aplicação usa declarações `-sql` (`kylix_db:query/2,3`, `kylix_db:exec/2,3`) ou Kylix Query (`kylix_db:table/2,3`). Migrações versionadas `.sql` usam `kylix_db_migration`, e configuração/backup/restore/diagnóstico usam as APIs tipadas de `kylix_db`. Não concatenar SQL nem tentar chamar as removidas `query_sql/3` e `exec_sql/3`.
- Mudou sintaxe ou semântica? No mesmo PR, atualize a regra da spec (EBNF se pertinente), implementação, casos válidos/inválidos, documentação e Semantic Engine quando aplicável. Rode `make test-spec` e as suítes afetadas; não declare funcionalidade pendente como implementada.
- Havendo divergência entre implementação e spec, registre um caso mínimo e peça decisão ao mantenedor; não invente a regra nem crie parser paralelo.

# Issues divididas entre agentes

As issues com a etiqueta `gemini` são do Gemini. As outras são do Claude ou ainda não têm dono: não comece uma delas sem pedir. Para ver as suas, em todos os repositórios:

```sh
gh search issues --owner evertonagilar --label gemini --state open
```

1. Pegue uma de cada vez, na ordem de prioridade escrita na issue (`Prioridade: 1` primeiro). Comente "Comecei" nela, para ninguém repetir o trabalho.
2. Trabalhe em um clone ou `git worktree` seu, em um branch `issue-N` criado do branch principal atualizado (`main` no Kylix e nos outros projetos; conferir o HEAD atualizado antes de criar o branch). Não use a pasta de trabalho do usuário: outra pessoa edita nela, e pode haver um cluster rodando sobre o `build/otp`.
3. Nada de `make otp`, `make vm`, `make local` ou `make bin` fora do seu clone.
4. Um commit por assunto, com teste. Rode as suítes que a issue pede, e diga no pull request o que rodou e o que não rodou.
5. Abra um pull request e pare aí. Quem revisa integra e fecha a issue.
6. Achou outro defeito? Abra uma issue sem etiqueta, com um exemplo pequeno.
7. Dúvida sobre o que foi pedido: pergunte na issue e passe para a próxima.
