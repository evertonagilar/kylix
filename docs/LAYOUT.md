# Kylix Standard Project Layout (`#183`) e `kylix new` (`#184`)

O Kylix adota *convention over configuration* inspirado em Maven/Spring Boot, empacotando código, recursos privados e assets web diretamente no VFS do executável Linux gerado por `kylix build`, mantendo 100% de compatibilidade com projetos legados.

---

## 1. Estrutura padrão de diretórios

Um projeto é reconhecido automaticamente no layout padrão pela presença de `src/main/kylix/`:

```text
meu_projeto/
├── src/
│   ├── main/
│   │   ├── kylix/
│   │   │   ├── meu_projeto.ks
│   │   │   ├── meu_projeto.app.src
│   │   │   ├── controllers/
│   │   │   ├── services/
│   │   │   └── models/
│   │   ├── resources/
│   │   │   ├── application.yaml
│   │   │   ├── static/
│   │   │   ├── templates/
│   │   │   └── db/migration/
│   │   └── frontend/              # opcional (não entra no VFS)
│   └── test/
│       ├── kylix/                 # nunca compilado nem embarcado em produção
│       └── resources/
├── build/                         # saída padrão: build/<nome> (ignorado no Git)
├── docs/
├── kylix.lock
├── env.example.yaml               # opcional, sem segredos
├── .gitignore
└── README.md
```

### Regras de empacotamento (`kylix build`)

| Origem | Destino no executável (VFS) | Observações |
|---|---|---|
| `src/main/kylix/**/*.{ks,erl}` | `lib/<app>/ebin/*.beam` | Subpastas são organização física; não alteram `-module`. |
| `src/main/kylix/<app>.app.src` | `lib/<app>/ebin/<app>.app` | Se ausente e houver `resources/`, um `.app` mínimo é gerado automaticamente. |
| `src/main/resources/**` | `lib/<app>/priv/**` | Acessível via `code:priv_dir(App)` e `kylix_config:load(App)` mesmo rodando o binário em diretório vazio. Placeholders `${...}` em `application.yaml` são preservados até o runtime. |
| `src/main/resources/static/**` + `build/generated-resources/static/**` | `static/**` (+ `.gz`) | Apenas `static/` é exposto em `/static/...` pelo Flash; colisão com conteúdo diferente falha no build. |
| `src/main/resources/templates/**` | `kylix_project_templates.beam` | Pré-compilado no build quando nenhum módulo declara `-templates(...)`; templates inválidos falham no build e não exigem compilador em runtime. |
| `src/test/**`, `src/main/frontend/**`, `docs/**` | **Nunca embarcados** | Isolados do build de produção. |

- **Saída padrão:** `build/<app>` (override com `-o <caminho>`).
- **Conflito de layouts:** arquivos `.ks`/`.erl` soltos diretamente em `src/` junto com `src/main/kylix/` geram erro de build acionável.
- **Symlinks:** symlinks dentro de `src/main/resources/` são rejeitados no build.
- **Dependências Git:** dependências que adotam o layout padrão são compiladas de `src/main/kylix/` com `src/main/resources/` copiado para `priv/`, sem `src/test/`.

---

## 2. Criando projetos com `kylix new` (`#184`)

```sh
# Projeto CLI mínimo
kylix new hello
cd hello
kylix build
./build/hello

# Projeto Web (Kylix Flash + Jinja + static + Kylix Config + Typed Properties)
kylix new mysite --template=web
cd mysite
kylix build
./build/mysite
# ou com envfile opcional:
./build/mysite --envfile=env.example.yaml
```

Opções suportadas:
- `--template=cli` (padrão) ou `--template=web`
- `--dir <caminho>` para criar em outro diretório pai
- `--help` / `-h` para listar templates e opções

Validações de segurança:
- O nome deve ser um identificador de módulo válido (`[a-z][a-z0-9_]*`, não reservado).
- Geração atômica via diretório temporário de staging + rename; nunca sobrescreve diretórios existentes.

Veja os testes end-to-end com executáveis reais em [test/kylix_layout_test.ks](../test/kylix_layout_test.ks) (`make test-layout`).
