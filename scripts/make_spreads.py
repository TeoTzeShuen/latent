#!/usr/bin/env python3
"""Rebuild the four spreads in docs/images (halation, stocks, print, grain) from the author's RAW files.

    swift build -c release
    python3 scripts/make_spreads.py <night street .ARW> <flowers .ARW> <coast .DNG> <overcast iPhone .dng> [work folder]

The panels and their settings are listed in docs/images/README.md. The licence plate boxes and
the coast crop below belong to those photos; the crop leaves out a sailor at the right edge. Look at the result at full size
before publishing it: no readable plates, no people.
Requires macOS (San Francisco font), Python 3 and Pillow built with 16-bit PNG support.
"""
import subprocess
import sys
import tempfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFilter, ImageFont

ROOT = Path(__file__).resolve().parent.parent
BACKGROUND, TITLE, SUBTITLE, AMBER = (18, 18, 18), (240, 240, 240), (150, 150, 150), (245, 176, 20)
PLATES = [(2925, 2412, 3120, 2490), (3450, 2314, 3546, 2350)]
COAST = (0, 0, 3980, 2985)


def render(work: Path, name: str, source: str, *flags: str, command: str = "render") -> Image.Image:
    out = work / f"{name}.png"
    subprocess.run([ROOT / ".build/release/filmsim-cli", command, source, "-o", out, "--format", "png16", "--space", "srgb",
                    "--addons-dir", ROOT / "Packs/KodakStarterPack", *flags], check=True)
    return Image.open(out).convert("RGB")


def spread(rows: list[list[tuple[Image.Image, str, str]]], path: Path):
    """Rows of (panel, title, subtitle), 8 px apart, with 92 px under each row for the captions."""
    font = "/System/Library/Fonts/SFNS.ttf"
    title_font, subtitle_font = ImageFont.truetype(font, 26), ImageFont.truetype(font, 19)
    width = max(8 + sum(panel.width + 8 for panel, _, _ in row) for row in rows)
    sheet = Image.new("RGB", (width, sum(row[0][0].height + 92 for row in rows)), BACKGROUND)
    draw, y = ImageDraw.Draw(sheet), 8
    for row in rows:
        x = 8
        for panel, title, subtitle in row:
            sheet.paste(panel, (x, y))
            draw.text((x + panel.width / 2, y + panel.height + 24), title, font=title_font, fill=TITLE, anchor="mm")
            draw.text((x + panel.width / 2, y + panel.height + 55), subtitle, font=subtitle_font, fill=SUBTITLE, anchor="mm")
            x += panel.width + 8
        y += row[0][0].height + 92
    sheet.save(path, quality=90)  # a new image, so no metadata from the photos
    print(f"Wrote {path} ({path.stat().st_size // 1024} KB, {sheet.width}x{sheet.height})")


def halation(night: str, work: Path):
    raised = ("--highlights", "gpu-bayer", "--ev", "1.5")
    street = [
        (render(work, "raw", night, *raised, "--stock", "passthrough", "--grain-mode", "none"), "Digital RAW", "+1.5 EV, no film"),
        (render(work, "500t", night, *raised, "--stock", "vision3_500t"), "Vision3 500T", "remjet backing: halation suppressed"),
        (render(work, "liminal", night, *raised, "--stock", "liminal_640t"), "Liminal 640T", "remjet-free: red-orange halation glow"),
    ]
    spread([
        [(im.resize((600, round(600 * im.height / im.width)), Image.LANCZOS), title, sub) for im, title, sub in street],
        [(im.crop((1900, 2600, 4000, 4700)).resize((600, 600), Image.LANCZOS), "Detail", "clock tower & window lights") for im, _, _ in street],
    ], ROOT / "docs/images/spread_halation.jpg")


def stocks(flowers: str, work: Path):
    panels = [
        (render(work, "flowers-raw", flowers, "--stock", "passthrough", "--grain-mode", "none"), "Digital RAW", "no film"),
        (render(work, "portra", flowers, "--stock", "portra_400"), "Portra 400", "colour negative, scanned"),
        (render(work, "e100", flowers, "--stock", "ektachrome_e100"), "Ektachrome E100", "E-6 slide"),
        (render(work, "trix", flowers, "--stock", "trix_400", "--contrast", "1.6"), "Tri-X 400", "B&W, scanned, contrast 1.6"),
    ]
    spread([[(im.resize((450, round(450 * im.height / im.width)), Image.LANCZOS), title, sub) for im, title, sub in panels]],
           ROOT / "docs/images/spread_stocks.jpg")


def prints(coast: str, work: Path):
    portra = ("--stock", "portra_400", "--ev", "1.0", "--readout")
    panels = [
        (render(work, "scanner", coast, *portra, "scanner"), "Scanner", "neutral densitometric scan"),
        (render(work, "print2383", coast, *portra, "print2383"), "Vision 2383", "optical cinema print"),
        (render(work, "print_ra4", coast, *portra, "print_ra4"), "RA-4 Endura", "optical paper print"),
    ]
    spread([[(im.crop(COAST).resize((600, 450), Image.LANCZOS), title, sub) for im, title, sub in panels]],
           ROOT / "docs/images/spread_print.jpg")


def grain(phone: str, work: Path):
    frame = render(work, "grain", phone, "--stock", "liminal_640t", "--grain-mode", "crystal")
    for box in PLATES:
        frame.paste(frame.crop(box).filter(ImageFilter.GaussianBlur(22)), box)
    left, top = round(0.45 * frame.width) - 240, round(0.5 * frame.height) - 240
    crop = frame.crop((left, top, left + 480, top + 480))
    small = frame.resize((640, 480), Image.LANCZOS)
    scale = 640 / frame.width
    ImageDraw.Draw(small).rectangle([left * scale, top * scale, (left + 480) * scale, (top + 480) * scale], outline=AMBER, width=2)
    patch = ("--x", "0.45", "--y", "0.5", "--fov-mm", "0.15", "--size", "1200")
    colour = render(work, "clouds", phone, *patch, "--stock", "liminal_640t", command="microscope").resize((480, 480), Image.LANCZOS)
    silver = render(work, "silver", phone, *patch, "--stock", "trix_400", command="microscope").resize((480, 480), Image.LANCZOS)
    spread([[
        (small, "Liminal 640T", "crystal grain, full frame"),
        (crop, "100% crop", "amber box"),
        (colour, "Microscope: Liminal 640T", "dye clouds, 0.15 mm of film"),
        (silver, "Microscope: Tri-X 400", "silver grains, 0.15 mm of film"),
    ]], ROOT / "docs/images/spread_grain.jpg")


if __name__ == "__main__":
    if len(sys.argv) not in (5, 6):
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as temporary:
        work = Path(sys.argv[5] if len(sys.argv) == 6 else temporary)
        work.mkdir(parents=True, exist_ok=True)
        for build, photo in zip((halation, stocks, prints, grain), sys.argv[1:5]):
            build(photo, work)
