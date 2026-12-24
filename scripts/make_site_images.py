#!/usr/bin/env python3
"""Rebuild the website's photos and their manifest from the author's RAW files.

    swift build -c release
    python3 scripts/make_site_images.py <folder with the RAWs, searched recursively> <output folder> [work folder]

The crops belong to these photos: several of them leave out people, so check a changed
crop at full size before publishing it. All variants of a frame share its settings. The images are new files, without
metadata from the photos.
Requires Python 3 and Pillow built with WebP and 16-bit PNG support.
"""
import json
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from PIL import Image, ImageFilter, ImageStat

ROOT = Path(__file__).resolve().parent.parent
SIZE, MICRO_SIZE, FOV_MM = (1440, 960), 640, 0.15
QUALITY, MICRO_QUALITY = 80, 80

FILMS = {
    "liminal": ("Liminal 640T", "liminal_640t"),
    "portra": ("Portra 400", "portra_400"),
    "e100": ("Ektachrome E100", "ektachrome_e100"),
    "trix": ("Tri-X 400", "trix_400"),
}
VARIANTS = {
    "liminal": {"neg": ("--readout", "negative"), "pos": (), "alt500": ("--stock", "vision3_500t")},
    "portra": {"neg": ("--readout", "negative"), "scan": (), "p2383": ("--readout", "print2383"), "ra4": ("--readout", "print_ra4")},
    "e100": {"pos": ()},
    "trix": {"neg": ("--readout", "negative"), "pos": ()},
}
BAYER = ("--highlights", "gpu-bayer")

# Source, crop (left, top, right as fractions of the upright picture; the height follows from 3:2), settings,
# microscope point and loupe focus (both as fractions of the crop), alt text.
FRAMES = {
    "liminal": [
        ("IMG_9895.DNG", (0, 0.25, 1), ("--ev", "2.0"), (0.471, 0.812), (0.61, 0.34),
         "A tree-lined path at night, lit by one bright street lamp"),
        ("DSC02594.ARW", (0.13, 0.27, 0.97), (*BAYER, "--ev", "1.3"), (0.413, 0.735), (0.46, 0.71),
         "An old clock tower with two glowing dials, in front of an office block with lit windows"),
        ("IMG_1163.DNG", (0, 0.07, 1), ("--ev", "2.0"), (0.429, 0.838), (0.36, 0.77),
         "Double street lanterns along the yellow wall of a narrow old street"),
        ("DSC02511.ARW", (0.287, 0.358, 1), (*BAYER, "--ev", "1.0"), (0.287, 0.475), (0.32, 0.60),
         "A tiered glass-rod chandelier glowing in a dark hall"),
        ("IMG_0445.DNG", (0, 0.09, 1), ("--ev", "1.5"), (0.463, 0.650), (0.50, 0.46),
         "A city skyline at night, reflected in a dark harbour"),
    ],
    "portra": [
        ("IMG_9999.DNG", (0, 0.08, 1), ("--ev", "1.7"), (0.171, 0.475), (0.50, 0.40),
         "The sea under a pastel evening sky, seen from a grassy headland"),
        ("DSC02230.ARW", (0, 0.27, 1), ("--decode-wb", "auto", "--ev", "1.1"), (0.146, 0.275), (0.42, 0.33),
         "Sandstone cliffs rising out of pale mist"),
        ("DSC02537.ARW", (0.05, 0.24, 0.52), ("--ev", "1.7"), (0.846, 0.562), (0.66, 0.52),
         "Bare vines, a round tree and a pond under a clear blue sky"),
        ("DSC02103.ARW", (0.015, 0.03, 0.985), ("--ev", "1.8"), (0.646, 0.812), (0.40, 0.58),
         "Surf running up a beach between mossy rocks"),
    ],
    "e100": [
        ("IMG_9845.DNG", (0, 0.10, 1), ("--ev", "0.4"), (0.113, 0.450), (0.50, 0.50),
         "A gothic sandstone tower against a deep blue sky"),
        ("DSC02509.ARW", (0, 0.415, 0.9), ("--ev", "0.5"), (0.121, 0.400), (0.55, 0.42),
         "Rows of oak barrels in warm cellar light"),
        ("DSC02383.ARW", (0.50, 0.12, 1), ("--ev", "0.8"), (0.679, 0.700), (0.73, 0.62),
         "Bare branches against an orange and blue horizon after sunset"),
    ],
    "trix": [
        ("IDG_20261205_124038_731.dng", (0, 0.25, 1), ("--ev", "0.3", "--contrast", "1.4"), (0.171, 0.650), (0.80, 0.42),
         "Basalt columns on a headland, with surf at their foot"),
        ("DSC02000.ARW", (0, 0.20, 1), ("--ev", "0.9", "--contrast", "1.4"), (0.504, 0.287), (0.51, 0.35),
         "A twisted glass tower between bare winter trees"),
        ("IDG_20261205_150848_306.dng", (0.24, 0.055, 1), ("--ev", "0.4", "--contrast", "1.3"), (0.696, 0.600), (0.62, 0.58),
         "A waterfall dropping over a cliff of rock columns"),
        ("IMG_0277.DNG", (0, 0.05, 1), ("--ev", "0.8", "--contrast", "1.4"), (0.304, 0.662), (0.50, 0.70),
         "Open sea swell filling the whole frame"),
    ],
}

# Blurred after rendering, in pixels of the upright picture: a carved relief with small figures over a door.
BLUR = {"IMG_1163.DNG": (1070, 2132, 1152, 2226)}


def cli(command: str, source: Path, out: Path, *flags: str) -> Image.Image:
    subprocess.run([ROOT / ".build/release/filmsim-cli", command, source, "-o", out, "--format", "png16", "--space", "srgb",
                    "--addons-dir", ROOT / "Packs/KodakStarterPack", *flags], check=True, stdout=subprocess.DEVNULL)
    image = Image.open(out).convert("RGB")
    out.unlink()
    return image


def crop_box(size: tuple[int, int], crop: tuple[float, float, float]) -> tuple[int, int, int, int]:
    left, top, right = round(crop[0] * size[0]), round(crop[1] * size[1]), round(crop[2] * size[0])
    return left, top, right, top + round((right - left) * 2 / 3)


def build(job: tuple) -> str:
    name, variant, group, source, crop, settings, micro, out, work = job
    stock, png, path = ("--stock", FILMS[group][1]), work / f"{name}-{variant}.png", out / f"{name}-{variant}.webp"
    image = cli("render", source, png, *stock, *settings, "--grain-mode", "crystal", *VARIANTS[group][variant])
    if source.name in BLUR:
        area = BLUR[source.name]
        image.paste(image.crop(area).filter(ImageFilter.GaussianBlur(14)), area)
    box = crop_box(image.size, crop)
    image.crop(box).resize(SIZE, Image.LANCZOS).save(path, quality=QUALITY, method=6)
    if variant in ("pos", "scan"):  # the picture's size is known now: turn the crop's point into the full picture's
        x = (box[0] + micro[0] * (box[2] - box[0])) / image.width
        y = (box[1] + micro[1] * (box[3] - box[1])) / image.height
        patch = ("--x", f"{x:.5f}", "--y", f"{y:.5f}", "--fov-mm", str(FOV_MM), "--size", str(2 * MICRO_SIZE))
        cli("microscope", source, png, *stock, *settings, *patch).resize((MICRO_SIZE, MICRO_SIZE), Image.LANCZOS).save(
            out / f"{name}-micro.webp", quality=MICRO_QUALITY, method=6)
    return path.name


def base_colour(group: str, source: Path, work: Path) -> str:
    """The film where no light reached it, as the negative readout shows it."""
    image = cli("render", source, work / f"{group}-base.png", "--stock", FILMS[group][1], "--readout", "negative", "--ev", "-20",
                "--grain-mode", "none")
    return "#%02x%02x%02x" % tuple(ImageStat.Stat(image).median)


def main(source: Path, out: Path, work: Path):
    out.mkdir(parents=True, exist_ok=True)
    work.mkdir(parents=True, exist_ok=True)
    raws = {path.name: path for path in source.rglob("*")}
    jobs, manifest = [], {}
    for group, frames in FRAMES.items():
        entries = []
        for number, (raw, crop, settings, micro, focus, alt) in enumerate(frames, 1):
            name = f"{group}-{number}"
            jobs += [(name, variant, group, raws[raw], crop, settings, micro, out, work) for variant in VARIANTS[group]]
            entries.append({"id": name, "alt": alt, "variants": [*VARIANTS[group], "micro"],
                            "micro": {"x": micro[0], "y": micro[1], "fovMm": FOV_MM}, "focus": {"x": focus[0], "y": focus[1]}})
        manifest[group] = {"film": FILMS[group][0], "base": base_colour(group, raws[frames[0][0]], work), "frames": entries}
    with ThreadPoolExecutor(2) as pool:  # two renders fill the memory of a 16 GB Mac
        for name in pool.map(build, jobs):
            print(name, flush=True)
    (out / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"{sum(path.stat().st_size for path in out.glob('*.webp')) / 1e6:.2f} MB")


if __name__ == "__main__":
    if len(sys.argv) not in (3, 4):
        sys.exit(__doc__)
    with tempfile.TemporaryDirectory() as temporary:
        main(Path(sys.argv[1]), Path(sys.argv[2]),
             Path(sys.argv[3] if len(sys.argv) > 3 else temporary))
