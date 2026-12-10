"""Renders the iOS app icon + in-app logo from the desktop icon's own drawing (assets/make_icon.py).

iOS masks the icon into its squircle itself, so the icon is full-bleed (no rounded corners, no alpha);
the in-app logo keeps the desktop icon's rounded metal tile.
Run:  python ios/tools/make_ios_icon.py
"""
import os
import sys

from PIL import Image, ImageDraw, ImageFilter

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "assets"))
import make_icon as mi                                     # noqa: E402

ASSETS = os.path.join(ROOT, "ios", "Focal", "Assets.xcassets")


def render_full_bleed(px):
    """make_icon.render() without the rounded mask: metal + gloss fill the whole square."""
    S = px * 2
    base = mi._metal(S)
    base.alpha_composite(mi._gloss(S))
    cx = cy = S // 2
    Rg = int(0.30 * S)
    d = ImageDraw.Draw(base)
    off = round(0.012 * S)
    mi._circle(d, cx, cy + off, int(1.37 * Rg), fill=(8, 12, 16, 90))
    mi._circle(d, cx, cy, int(1.35 * Rg), fill=(58, 61, 66, 255))
    mi._circle(d, cx, cy, int(1.275 * Rg), fill=(23, 25, 28, 255))
    mi._circle(d, cx, cy, int(1.10 * Rg), fill=(10, 11, 13, 255))
    base.alpha_composite(mi._glass(S, cx, cy, Rg))
    d = ImageDraw.Draw(base)
    mi._circle(d, cx, cy, int(0.20 * Rg), fill=(5, 6, 10, 255))
    mi._circle(d, cx, cy, int(0.75 * Rg), outline=(42, 216, 255, 95), width=max(1, round(0.02 * Rg)))
    hl = Image.new("RGBA", (S, S), (0, 0, 0, 0))
    hd = ImageDraw.Draw(hl)
    hx = cx - int(0.32 * Rg)
    hy = cy - int(0.38 * Rg)
    hd.ellipse([hx - int(0.5 * Rg), hy - int(0.28 * Rg), hx + int(0.5 * Rg), hy + int(0.28 * Rg)],
               fill=(255, 255, 255, 72))
    base.alpha_composite(hl.filter(ImageFilter.GaussianBlur(radius=max(1, int(0.10 * Rg)))))
    d = ImageDraw.Draw(base)
    mi._circle(d, cx + int(0.30 * Rg), cy - int(0.35 * Rg), int(0.10 * Rg), fill=(255, 255, 255, 225))
    mi._circle(d, cx + int(0.50 * Rg), cy + int(0.50 * Rg), int(0.060 * Rg), fill=(42, 216, 255, 150))
    mi._circle(d, cx + int(0.62 * Rg), cy + int(0.58 * Rg), int(0.045 * Rg), fill=(120, 235, 255, 110))
    mi._circle(d, cx - int(0.10 * Rg), cy - int(0.10 * Rg), int(0.05 * Rg), fill=(106, 200, 224, 180))
    return base.resize((px, px), Image.LANCZOS).convert("RGB")


def main():
    icon_dir = os.path.join(ASSETS, "AppIcon.appiconset")
    logo_dir = os.path.join(ASSETS, "Logo.imageset")
    os.makedirs(icon_dir, exist_ok=True)
    os.makedirs(logo_dir, exist_ok=True)
    render_full_bleed(1024).save(os.path.join(icon_dir, "icon-1024.png"))
    mi.render(288).save(os.path.join(logo_dir, "logo.png"))
    print("wrote", icon_dir, logo_dir)


if __name__ == "__main__":
    main()
