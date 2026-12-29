#!/usr/bin/env python3
"""Export deterministic raster assets from the approved institutional SVG.

Requirements: pip install cairosvg Pillow
Run from any directory: python docs/branding/tools/export_assets.py
"""
from __future__ import annotations
from io import BytesIO
from pathlib import Path
import json

try:
    import cairosvg
    from PIL import Image, ImageDraw, ImageFont
except ImportError as exc:
    raise SystemExit("Install dependencies: python -m pip install cairosvg Pillow") from exc

ROOT = Path(__file__).resolve().parents[1]
MASTER = ROOT / "identity" / "symbol.svg"
PRODUCTS = ("kylix", "kaptain", "klink", "kproxy", "kcenter")
SIZES = (16, 24, 32, 48, 64, 128, 192, 256, 512)
BASE = MASTER.read_bytes()
assert b'viewBox="0 0 1254 1254"' in BASE
assert b"#A91B32" in BASE and b"#24282C" in BASE

def render(size: int) -> Image.Image:
    raw = cairosvg.svg2png(bytestring=BASE, output_width=size, output_height=size)
    return Image.open(BytesIO(raw)).convert("RGBA")

images = {size: render(size) for size in SIZES}
for product in PRODUCTS:
    target = ROOT / product
    icons = target / "icons"
    icons.mkdir(parents=True, exist_ok=True)
    for size, asset in images.items():
        asset.save(icons / f"icon-{size}.png", optimize=True)
    render(180).save(icons / "apple-touch-icon.png", optimize=True)
    images[256].save(icons / "favicon.ico", format="ICO", sizes=[(16, 16), (32, 32), (48, 48), (64, 64), (128, 128), (256, 256)])
    social = Image.new("RGB", (1280, 640), "#F7F7F6")
    symbol = render(330)
    social.paste(symbol, (100, 150), symbol)
    drawer = ImageDraw.Draw(social)
    name = {"kylix": "Kylix", "kaptain": "Kaptain", "klink": "KLink", "kproxy": "KProxy", "kcenter": "KCenter"}[product]
    try:
        font = ImageFont.truetype("DejaVuSans.ttf", 108)
    except OSError:
        font = ImageFont.load_default()
    drawer.text((500, 250), name, font=font, fill="#24282C")
    out = target / "social"
    out.mkdir(parents=True, exist_ok=True)
    social.save(out / "github-preview.png", optimize=True)
print("Exported institutional K raster assets for", ", ".join(PRODUCTS))
