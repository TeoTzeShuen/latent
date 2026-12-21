#!/usr/bin/env python3
"""Build the animated README banner: "Latent" wordmark + app icon. A photon flies in, hits the
middle silver halide crystal and exposes it: the crystal flashes and turns amber.

Writes banner_dark.webp and banner_light.webp (animated WebP, 2x scale) to docs/images, or to the given folder.
Requires Python 3 + NumPy + Pillow + Shapely, full Xcode (Icon Composer's ictool renders the icon),
and macOS for the SF Pro system font.

    python3 scripts/make_banner.py [out-dir]
"""
import sys
import tempfile
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont

import make_icon

ROOT = Path(__file__).resolve().parent.parent
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / 'docs/images'
FONT = '/System/Library/Fonts/SFNS.ttf'
S = 2                      # retina scale; the README displays it at half size
ICON_PX = 128 * S
TEXT_PX = 104 * S
GAP = 38 * S
PAD = 16 * S
FPS = 20
SECONDS = 5.0

# Timeline (s). Frame 0 is the finished icon, so a paused or still banner looks right.
FADE = (1.0, 1.6)          # amber drains back to silver
FLIGHT = (2.0, 2.6)        # photon crosses the icon
HIT = 2.6                  # flash, then amber develops outwards from the point of impact
DEVELOP = 0.7
GLOW_RGB = np.array([1.0, 0.80, 0.45], np.float32)


def smooth(x):
    x = np.clip(x, 0, 1)
    return x * x * (3 - 2 * x)


def render_icon(tmp, colours):
    """The icon as macOS draws it, with the middle crystal in the given colours."""
    png = make_icon.render(make_icon.write_icon(Path(tmp) / 'AppIcon.icon', colours), f'{tmp}/icon.png')
    im = Image.open(png).convert('RGBA').resize((ICON_PX, ICON_PX), Image.LANCZOS)
    return np.asarray(im).astype(np.float32) / 255


with tempfile.TemporaryDirectory() as tmp:
    exposed = render_icon(tmp, make_icon.AMBER)
    silver = render_icon(tmp, make_icon.SILVER)

alpha = exposed[..., 3:]
K = ICON_PX / 1024
yy, xx = (np.mgrid[0:ICON_PX, 0:ICON_PX].astype(np.float32) + 0.5) / K   # 1024-px icon coordinates
START, IMPACT = np.array([1010.0, 14.0]), np.array([540.0, 484.0])
dist = np.hypot(xx - IMPACT[0], yy - IMPACT[1])


def spot(p, sigma, amp):
    return amp * np.exp(-((xx - p[0]) ** 2 + (yy - p[1]) ** 2) / (2 * sigma ** 2))


def icon_frame(t):
    if t < HIT:
        m = np.full_like(xx, 1 - smooth((t - FADE[0]) / (FADE[1] - FADE[0])))
    else:
        front = 340 * smooth((t - HIT) / DEVELOP)          # radius the amber has reached
        m = smooth((front - dist) / 90 + 0.5) if t < HIT + DEVELOP else np.ones_like(xx)
    out = silver[..., :3] * (1 - m[..., None]) + exposed[..., :3] * m[..., None]
    g = np.zeros_like(xx)
    if FLIGHT[0] <= t <= FLIGHT[1]:
        f = (t - FLIGHT[0]) / (FLIGHT[1] - FLIGHT[0])
        for k in range(14):                                # bright head, tapering tail
            if f - k * 0.02 >= 0:
                g = np.maximum(g, spot(START + (IMPACT - START) * (f - k * 0.02), 24 - k, 1.6 * (1 - k / 14)))
    if t >= HIT:
        g += spot(IMPACT, 60 + 260 * (t - HIT), 1.1 * np.exp(-(t - HIT) / 0.22))
    g = g[..., None]
    out = out * (1 - np.clip(g, 0, 1)) + np.clip(g, 0, 1) * (GLOW_RGB + (1 - GLOW_RGB) * np.clip(g - 0.7, 0, 1))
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
