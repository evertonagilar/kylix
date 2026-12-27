# Especificação dos artefatos

Para cada projeto: signature/logo.png (original), logo.webp e logo.jpg; vector/logo.svg, logo-horizontal.svg, symbol.svg, monochrome-white.svg, monochrome-black.svg; transparent/logo-2048.png, logo-1024.png, logo-512.png; icons/favicon.ico, favicon.svg, icon-512.png, icon-192.png, apple-touch-icon.png; social/github-preview.png (1280×640).

Preservar também a composição 2×2 aprovada em reference/approved-grid.png. A arte raster original não ganha detalhe ao ser ampliada; 4096 e 2048 são alvos para futuras renderizações, não resolução nativa. SVG deve conter caminhos e formas reais, sem PNG incorporado. ICO deve incluir 16, 32, 48 e 256 px. PNG transparente deve possuir canal alfa. WebP/JPEG destinados à arte de fundo fixo. Validar visualmente versões derivadas e contraste.

Estrutura: docs/branding/{kylix,klink,kproxy,kaptain}/{signature,vector,transparent,icons,social}/. Não publicar variantes não aprovadas como marcas definitivas.

## Importação
Extrair o pacote local na raiz do checkout da branch identidade_visual, conferir git status, adicionar docs/branding e realizar commit/push. Não sobrescrever as diretrizes sem revisão. A disponibilidade de upload binário no conector é limitada.
