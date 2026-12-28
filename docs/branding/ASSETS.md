# Artefatos do branding Kylix

## Vetores canônicos

- `identity/symbol.svg` — símbolo institucional, cópia exata da referência aprovada.
- `identity/symbol-mono-dark.svg`, `identity/symbol-mono-light.svg`, `identity/symbol-on-dark.svg` — apenas substituição de cores.
- `identity/logo-horizontal.svg` — marca mais nome institucional.
- `{kylix,kaptain,klink,kproxy,kcenter}/vector/` — aplicação do mesmo monograma a cada produto.
- `reference/kcenter-overview-logo-preview.svg` — demonstração, não alteração do KCenter.

## PNG/ICO

A fonte de verdade é vetorial. Executar o gerador reprodutível:

```bash
python -m pip install cairosvg Pillow
python docs/branding/tools/export_assets.py
```

O gerador produzirá para cada produto PNGs RGBA de 16, 24, 32, 48, 64, 128, 192, 256 e 512 pixels em `icons/`, `apple-touch-icon.png` (180 px), `favicon.ico` multirresolução e arquivo `social/github-preview.png` com marca sobre fundo claro. Não rasterizar antecipadamente a referência ou alterar o arquivo mestre. O gerador é idempotente.

Os rasterizados da versão anterior foram removidos dos caminhos ativos; estão recuperáveis no histórico Git, sem duplicação desnecessária.
