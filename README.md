# Latent

A physically-based analog film and silver halide crystal simulator built natively for Apple Silicon Macs using **Swift + Metal + LibRaw**.

## Architecture

Instead of LUT filters or baked grain overlays, the engine models physical photographic emulsion on Apple Silicon GPUs using a two-scale Metal compute pipeline:

1. **Macro Optical & Chemical Passes** (`rgba16Float` textures) — Linear scene-referred RAW decoding (`LibRaw`), 81-band spectral upsampling (`380–780 nm`), emulsion MTF turbidity, multi-bounce halation (including remjet-removed cinema stocks), monotone PCHIP H&D curves, lateral DIR couplers, and Beer–Lambert dye transmittance (`scanner`, optical print papers, `.cube` 3D LUTs, or uninverted `negative`).
2. **Micro Silver-Halide Crystal Fields** (zero persistent crystal DRAM) — Deterministic hash-seeded multi-sublayer crystals evaluated on-the-fly in GPU registers and threadgroup SRAM, powering full-res crystal development, a live 2D Grain Microscope, and a real-time 3D Emulsion Cutaway window.

See [LIMITATIONS.md](LIMITATIONS.md) for an honest breakdown of physical approximations and differences versus shooting real film.

## Built-in Stock & Add-on Packs

Latent ships cleanly with **1 original built-in film stock** (`liminal_640t`, a clean-room remjet-removed tungsten stock) and supports drop-in community add-ons for unlimited additional stocks, print papers, 3D LUTs, and darkroom recipes.

### Supported Add-on Formats

| Format | Extension | What it adds |
| :--- | :--- | :--- |
| **Film Stock** | `.latentstock` / `.json` | Full 81-band spectral sensitivity, H&D curves, dye spectra, optics/halation, DIR couplers, and grain profile |
| **Print Paper** | `.latentpaper` / `.json` | Optical enlarger print paper sensitivity, H&D curves, and dye absorption spectra (e.g., Kodak 2383, RA-4 Endura, Fuji Crystal Archive) |
| **3D Print / Scanner LUT** | `.cube` | Standard Adobe/DaVinci 3D LUT (`2³–65³`) applied on top of Latent's physical scanner readout on GPU |
| **Darkroom Recipe** | `.latentrecipe` | Shareable preset saving stock, readout, gauge, exposure, WB, contrast, halation, DIR, grain scale, and seed |

### Installing Packs

- **Drag & drop** an entire pack folder (such as [Packs/KodakStarterPack](Packs/KodakStarterPack)) or individual `.latentstock` / `.latentpaper` / `.cube` / `.latentrecipe` files directly onto the **Latent** window, or
- Use **File → Import Add-on…** (`⇧⌘I`), or
- Drop files directly into `~/Library/Application Support/Latent/Addons/` (`Stocks/`, `Papers/`, `LUTs/`, `Recipes/`) and click **Reload** in the Film Stock panel.
- Right-click any stock in the Inspector and choose **Export as `.latentstock` Template…** to create your own custom stock.

### Generating Additional MIT Packs

[scripts/generate_packs.py](scripts/generate_packs.py) converts MIT-licensed digitized datasheets from [`JanLohse/spectral_film_lut`](https://github.com/JanLohse/spectral_film_lut) into validated drop-in packs (64 profiles across `ColorNegativePack`, `CinemaPack`, `MonochromePack`, and `PrintPapersPack`; requires Python 3 + NumPy):

```bash
# Generate all 4 MIT packs into Packs/Generated/
python3 scripts/generate_packs.py --out Packs/Generated

# Or list available upstream stocks & papers without writing files
python3 scripts/generate_packs.py --list
```

> **Trademark Disclaimer:** Film, paper, and manufacturer names used in optional add-on packs are trademarks of their respective owners and are used solely for nominative identification of simulated photographic materials. Latent is not affiliated with or endorsed by any manufacturer.

## Prerequisites

- macOS 15+ on Apple Silicon (M1 or later)
- Swift 6+ (Xcode Command Line Tools — **full Xcode is not required**; Metal shaders compile at runtime via `MTLCompilerService` and cache with `MTLBinaryArchive`)
- `libraw` & `pkg-config`:
  ```bash
  brew install libraw pkg-config
  ```

## Quick Start

```bash
# Build & run all unit tests
swift test

# Build & package the native macOS app (zero Xcode required)
./scripts/bundle-app.sh
open dist/Latent.app

# Inspect Metal GPU capabilities & installed stocks/papers/LUTs
swift run filmsim-cli info
swift run filmsim-cli stocks

# Render a synthetic HDR test chart or real camera RAW via CLI
swift run filmsim-cli render --synthetic -o out/test.tiff --ev 0.5
swift run filmsim-cli render photo.dng -o out/photo.tiff --format tiff32

# Render using an add-on pack directory, custom print paper, .cube LUT, or recipe
swift run filmsim-cli render photo.dng -o out/print.tiff \
  --addons-dir Packs/KodakStarterPack \
  --stock vision3_500t --readout print2383 --grain-mode crystal
```
