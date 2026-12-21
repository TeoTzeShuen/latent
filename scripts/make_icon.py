#!/usr/bin/env python3
"""Build Latent's Liquid Glass app icon: silver halide crystals, one of them exposed.

    python3 scripts/make_icon.py

Writes, all committed so that building the app needs no Xcode:
  Assets/AppIcon.icon                         layered source, opens in Icon Composer
  Assets/Assets.car                           compiled icon that macOS draws (default, dark, clear, tinted)
  Sources/Latent/Resources/AppIcon.{icns,png} flat versions, for places that cannot use the layered one

Needs Python 3 + Shapely + Pillow and full Xcode 26 or later. It overwrites edits made to AppIcon.icon in Icon Composer.
Rerun scripts/make_banner.py afterwards: the README header shows the icon.
"""
import json
import math
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

from PIL import Image
from shapely import affinity
from shapely.geometry import Polygon
from shapely.ops import unary_union

ROOT = Path(__file__).resolve().parent.parent
XCODE = Path(os.environ.get("XCODE", "/Applications/Xcode.app")) / "Contents"
ICTOOL = XCODE / "Applications/Icon Composer.app/Contents/Executables/ictool"
AMBER, SILVER, BACKGROUND = ("#FFC765", "#F2AB40"), ("#FFFFFF", "#D3D6E2"), ("#3A3942", "#0D0D10")   # top, bottom
Q = 48  # arc segments per quarter circle


def rounded(poly, r):
    return poly.buffer(-r, quad_segs=Q).buffer(r, quad_segs=Q)


def ngon(cx, cy, r, n, rot=-90):
    return Polygon([(cx + r * math.cos(math.radians(rot + 360 * i / n)), cy + r * math.sin(math.radians(rot + 360 * i / n))) for i in range(n)])


def crystals():
    """Crystal outlines on the 1024 canvas, placed so their combined centre of area is the icon's centre. Returns (exposed, others)."""
    grey = [rounded(ngon(284, 306, 164, 6, 12), 26), rounded(ngon(706, 244, 172, 3, 20), 30), rounded(ngon(238, 692, 184, 3, -100), 32),
            rounded(ngon(756, 744, 150, 6, 38), 26), rounded(ngon(486, 868, 104, 4, 20), 20), rounded(ngon(846, 484, 84, 6, 0), 16),
            rounded(ngon(490, 140, 76, 3, 60), 14)]
    hot = rounded(ngon(512, 514, 210, 6, -14), 34)
    grey = [g.difference(hot.buffer(22)) for g in grey]
    c = unary_union(grey + [hot]).centroid
    move = lambda g: affinity.translate(g, 512 - c.x, 512 - c.y)
    return move(hot), [move(g) for g in grey]


def svg(geom, colours):
    polys = [geom] if geom.geom_type == "Polygon" else geom.geoms
    d = "".join("M" + "L".join(f"{x:.2f} {y:.2f}" for x, y in list(p.exterior.coords)[:-1]) + "Z" for p in polys)
    return (f'<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><defs>'
            f'<linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="{colours[0]}"/>'
            f'<stop offset="1" stop-color="{colours[1]}"/></linearGradient></defs><path fill="url(#g)" d="{d}"/></svg>')


def srgb(h):
    return "srgb:" + ",".join(f"{int(h[i:i+2], 16) / 255:.5f}" for i in (1, 3, 5)) + ",1.00000"


def write_icon(path, exposed_colours=AMBER):
    """Write the .icon document; macOS adds the rounded-square mask, glass, highlights and shadows."""
    shutil.rmtree(path, ignore_errors=True)
    (path / "Assets").mkdir(parents=True)
    exposed, others = crystals()
    groups = []   # front to back
    for name, geom, colours, translucency, shadow, blur in (
            ("exposed", exposed, exposed_colours, .3, .7, None),
            ("crystals", unary_union(others), SILVER, .35, .5, .5)):
        (path / "Assets" / f"{name}.svg").write_text(svg(geom, colours))
        groups.append({"layers": [{"name": name, "image-name": f"{name}.svg", "glass": True}],
                       "shadow": {"kind": "neutral", "opacity": shadow}, "specular": True, "blur-material": blur,
                       "translucency": {"enabled": True, "value": translucency}})
    (path / "icon.json").write_text(json.dumps({
        "fill": {"linear-gradient": [srgb(c) for c in BACKGROUND],
                 "orientation": {"start": {"x": .5, "y": 0}, "stop": {"x": .5, "y": 1}}},
        "groups": groups, "supported-platforms": {"squares": ["macOS"]}}, indent=2) + "\n")
    return path


def render(icon, png, size=1024, rendition="Default"):
    """Draw a .icon the way macOS does."""
    subprocess.run([ICTOOL, icon, "--export-image", "--output-file", png, "--platform", "macOS", "--rendition", rendition,
                    "--width", str(size), "--height", str(size), "--scale", "1"], check=True, stdout=subprocess.DEVNULL)
    return png


if __name__ == "__main__":
    icon = write_icon(ROOT / "Assets/AppIcon.icon")
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["xcrun", "actool", icon, "--compile", tmp, "--app-icon", "AppIcon", "--platform", "macosx",
                        "--minimum-deployment-target", "26.0", "--output-partial-info-plist", f"{tmp}/partial.plist"],
                       check=True, env={**os.environ, "DEVELOPER_DIR": str(XCODE / "Developer")}, stdout=subprocess.DEVNULL)
        shutil.copy(f"{tmp}/Assets.car", ROOT / "Assets/Assets.car")
        shutil.copy(f"{tmp}/AppIcon.icns", ROOT / "Sources/Latent/Resources/AppIcon.icns")
        tile = Image.open(render(icon, f"{tmp}/icon.png")).convert("RGBA").resize((824, 824), Image.LANCZOS)
    flat = Image.new("RGBA", (1024, 1024))   # the standard macOS margin around the icon
    flat.paste(tile, (100, 100))
    flat.save(ROOT / "Sources/Latent/Resources/AppIcon.png", optimize=True)
    print("Wrote Assets/AppIcon.icon, Assets/Assets.car and Sources/Latent/Resources/AppIcon.{icns,png}")
