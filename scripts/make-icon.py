#!/usr/bin/env python3
"""Cut the Ember icon from its master at every Mac size, plus the site icons.

The master, `design/icon/ember.png`, is full-bleed art made with Gemini image
generation: a glowing ember inside a drop of red glass. The prompt is in
`brand/logo-v2/PROMPT.md`.

    uv run --no-project --with pillow scripts/make-icon.py
"""

import subprocess
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter

ROOT = Path(__file__).resolve().parents[1]
MASTER = ROOT / "design/icon/ember.png"
SET = ROOT / "Ember/Assets.xcassets/AppIcon.appiconset"
SITE = ROOT / "site"
CANVAS = 1024
TILE = 824  # the macOS icon grid


def tile_mask() -> Image.Image:
    """Rounded like its neighbours in the Dock."""
    ss = 4
    mask = Image.new("L", (TILE * ss, TILE * ss))
    ImageDraw.Draw(mask).rounded_rectangle((0, 0, TILE * ss - 1, TILE * ss - 1), radius=0.24 * TILE * ss, fill=255)
    return mask.resize((TILE, TILE), Image.Resampling.LANCZOS)


def mac_icon(art: Image.Image) -> Image.Image:
    tile = art.resize((TILE, TILE), Image.Resampling.LANCZOS).convert("RGBA")
    tile.putalpha(tile_mask())
    inset = (CANVAS - TILE) // 2
    alpha = Image.new("L", (CANVAS, CANVAS))
    alpha.paste(tile.getchannel("A"), (inset, inset + 12))
    shadow = Image.new("RGBA", (CANVAS, CANVAS))
    shadow.putalpha(alpha.filter(ImageFilter.GaussianBlur(12)).point(lambda p: int(p * 0.42)))
    shadow.alpha_composite(tile, (inset, inset))
    return shadow


def main() -> None:
    art = Image.open(MASTER).convert("RGB")
    icon = mac_icon(art)

    # 256 colors look the same and take a third of the space, which every installed copy pays for.
    def save(size: int, path: Path) -> None:
        icon.resize((size, size), Image.Resampling.LANCZOS).save(path, "PNG")
        subprocess.run(["pngquant", "--quality=80-100", "--speed=1", "--strip", "--force", "-o", path, path], check=True)

    for points in (16, 32, 128, 256, 512):
        save(points, SET / f"icon_{points}.png")
        save(points * 2, SET / f"icon_{points}@2x.png")
    save(1024, SET / "icon_1024.png")
    icon.resize((512, 512), Image.Resampling.LANCZOS).save(SITE / "assets/icon.webp", "WEBP", quality=90, method=6)
    # No margin in a browser tab, where every pixel counts.
    small = art.resize((TILE, TILE), Image.Resampling.LANCZOS).convert("RGBA")
    small.putalpha(tile_mask())
    small.resize((64, 64), Image.Resampling.LANCZOS).save(SITE / "favicon.png", "PNG", optimize=True)
    # iOS masks its own corners, so the touch icon fills the square.
    art.resize((180, 180), Image.Resampling.LANCZOS).save(SITE / "apple-touch-icon.png", "PNG", optimize=True)
    print("icons written")


if __name__ == "__main__":
    main()
