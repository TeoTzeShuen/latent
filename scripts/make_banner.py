#!/usr/bin/env python3
"""Build the animated README banner: "Latent" wordmark + app icon, with a photon
glow that travels down the amber ray and splits along the Br and e- arrows.

Writes docs/images/banner_dark.webp and banner_light.webp (animated WebP, 2x scale).
Requires Python 3 + NumPy + Pillow, and macOS for the SF Pro system font.

    python3 scripts/make_banner.py
"""
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
ICON = ROOT / 'Sources/Latent/Resources/AppIcon.png'
OUT = ROOT / 'docs/images'
FONT = '/System/Library/Fonts/SFNS.ttf'
S = 2                      # retina scale; the README displays it at half size
ICON_PX = 150 * S
TEXT_PX = 104 * S
GAP = 26 * S
PAD = 16 * S
FPS = 20
SECONDS = 4.0

# Glow paths in 1024-px icon coordinates: photon ray, then the e- and Br arrows.
RAY = [(815, 192), (490, 518)]
ELECTRON = [(490, 522), (522, 698)]
BROMINE = [(470, 540), (442, 557), (179, 410)]
GLOW_RGB = np.array([1.0, 0.86, 0.6], np.float32)


def smooth(x):
    x = np.clip(x, 0, 1)
    return x * x * (3 - 2 * x)


icon = Image.open(ICON).convert('RGBA').resize((ICON_PX, ICON_PX), Image.LANCZOS)
a = np.asarray(icon).astype(np.float32) / 255
rgb, alpha = a[..., :3], a[..., 3:]
line_mask = smooth((rgb.mean(-1, keepdims=True) - 0.30) / 0.35)   # white + amber strokes
K = ICON_PX / 1024
yy, xx = np.mgrid[0:ICON_PX, 0:ICON_PX].astype(np.float32)


def along(path, f):
    """Point at fraction f of the way along a polyline."""
    pts = np.array(path, np.float32) * K
    seg = np.linalg.norm(np.diff(pts, axis=0), axis=1)
    d = np.clip(f, 0, 1) * seg.sum()
    for p0, p1, length in zip(pts[:-1], pts[1:], seg):
        if d <= length:
            return p0 + (p1 - p0) * (d / length)
        d -= length
    return pts[-1]


def spot(p, sigma, amp):
    return amp * np.exp(-((xx - p[0]) ** 2 + (yy - p[1]) ** 2) / (2 * (sigma * K) ** 2))


def comet(path, f, amp):
    """Glow head plus a short fading tail behind it."""
    g = np.zeros_like(xx)
    for k, back in enumerate((0, 0.04, 0.08, 0.12)):
        if f - back >= 0:
            g += spot(along(path, f - back), 22, amp * (1 - 0.25 * k))
    return g


def icon_frame(t):
    g = np.zeros_like(xx)
    if 0.3 <= t <= 1.15:                                   # photon travels down the ray
        g += comet(RAY, smooth((t - 0.3) / 0.8), 1.0)
    if 1.05 <= t <= 1.6:                                   # absorption flash at the crystal
        g += spot(along(RAY, 1), 40, 0.9 * np.sin(np.pi * (t - 1.05) / 0.55))
    if 1.25 <= t <= 2.2:                                   # split into e- and Br, fade at tips
        f = smooth((t - 1.25) / 0.85)
        fade = 1 - smooth((t - 1.9) / 0.3)
        g += comet(ELECTRON, f, 1.3 * fade) + comet(BROMINE, f, 1.3 * fade)
    out = rgb + GLOW_RGB * g[..., None] * (0.75 * line_mask + 0.22)   # brighten strokes + bloom
    o = np.concatenate([np.clip(out, 0, 1), alpha], -1)
    return Image.fromarray((o * 255).astype(np.uint8), 'RGBA')


font = ImageFont.truetype(FONT, TEXT_PX)
font.set_variation_by_name('Semibold')
l, t0, r, b = font.getbbox('Latent')
tw, th = r - l, b - t0
W = PAD * 2 + tw + GAP + ICON_PX
H = PAD * 2 + max(th, ICON_PX)
icons = [icon_frame(i / FPS) for i in range(int(SECONDS * FPS))]


def render(text_color, name):
    canvas = Image.new('RGBA', (W, H), (0, 0, 0, 0))
    ImageDraw.Draw(canvas).text((PAD - l, (H - th) // 2 - t0), 'Latent', font=font, fill=text_color)
    frames = []
    for ic in icons:
        f = canvas.copy()
        f.alpha_composite(ic, (PAD + tw + GAP, (H - ICON_PX) // 2))
        frames.append(f)
    frames[0].save(OUT / name, save_all=True, append_images=frames[1:],
                   duration=1000 // FPS, loop=0, quality=90, method=6)


OUT.mkdir(parents=True, exist_ok=True)
render((240, 246, 252, 255), 'banner_dark.webp')   # GitHub dark mode text
render((31, 35, 40, 255), 'banner_light.webp')     # GitHub light mode text
print(f'Wrote {OUT}/banner_{{dark,light}}.webp ({W}x{H}, {len(icons)} frames)')
