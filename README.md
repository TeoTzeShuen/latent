<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/banner_dark.webp">
    <img src="docs/images/banner_light.webp" alt="Latent" width="493">
  </picture>
</p>

<p align="center">A physically-based analog film and silver halide crystal simulator for Apple Silicon Macs.<br>Built with <b>Swift + Metal + LibRaw</b>.</p>

![Remjet-free halation: Digital RAW vs Vision3 500T vs Liminal 640T](docs/images/spread_halation.jpg)

*Rendered at +1.5 EV with Highlights set to GPU Bayer HDR (`--highlights gpu-bayer`). The app's default, Reconstruct, looks nearly the same here; with Clip, halation is weaker.*

## Architecture

Instead of LUT filters or baked grain overlays, the engine models physical photographic emulsion on Apple Silicon GPUs using a two-scale Metal compute pipeline:

1. **Macro Optical & Chemical Passes** (`rgba16Float` textures) — Linear scene-referred RAW decoding (`LibRaw`), 81-band spectral upsampling (`380–780 nm`), emulsion MTF turbidity, 2D Fresnel/total-internal-reflection halation (including remjet-removed cinema stocks), monotone PCHIP H&D curves with reciprocity failure and push/pull development, DIR couplers with Eberhard edge effects, and Beer–Lambert dye transmittance (`scanner` with Status M / APD / ADX16 responses, optical print papers, E-6 slide projection, `.cube` 3D LUTs, or uninverted `negative`).
2. **Micro Silver-Halide Crystal Fields** (zero persistent crystal DRAM) — Deterministic hash-seeded multi-sublayer crystals evaluated on-the-fly in GPU registers and threadgroup SRAM, powering full-res crystal development, a live 2D Grain Microscope, and a real-time 3D Emulsion Cutaway window.

See [METHODOLOGY.md](METHODOLOGY.md) for the full optical, chemical, and microscopic film and scanning methodology behind each stage, and [LIMITATIONS.md](LIMITATIONS.md) for a breakdown of physical approximations and differences versus shooting real film.

## Examples

### Stocks
The same RAW frame through three film stocks from the Kodak Starter Pack: Portra 400 colour negative, Ektachrome E100 slide, and Tri-X 400 black and white.

![Digital RAW vs Portra 400, Ektachrome E100 and Tri-X 400](docs/images/spread_stocks.jpg)

### Print Readouts
One Portra 400 negative read out three ways: a neutral densitometric scan, an optical print onto Vision 2383 cinema print stock, and an optical print onto RA-4 Endura paper.

![Scanner vs Vision 2383 vs RA-4 Endura](docs/images/spread_print.jpg)

### Grain
Grain is built from simulated silver-halide crystals. The app's Develop and export simulate every crystal, as does `--grain-mode crystal`; the CLI's default, `fast`, draws from the same crystal statistics instead. The Grain Microscope shows the same crystal field down to sub-micron scale: dye clouds in colour stocks, metallic silver grains in black and white.

![Crystal grain at full frame, 100% crop, and under the Grain Microscope](docs/images/spread_grain.jpg)

*Exact render flags for each image are listed in [docs/images/README.md](docs/images/README.md).*

## Built-in Stock & Add-on Packs

Latent ships with **1 built-in film stock**, `liminal_640t`: an invented tungsten film without remjet, derived from the Kodak Vision3 500T data in [`JanLohse/spectral_film_lut`](https://github.com/JanLohse/spectral_film_lut) (see [Licence and data sources](#licence-and-data-sources)). Drop-in add-ons bring more stocks, print papers, 3D LUTs, and darkroom recipes.

### Supported Add-on Formats

| Format | Extension | What it adds |
| :--- | :--- | :--- |
| **Film Stock** | `.latentstock` / `.json` | Full 81-band spectral sensitivity, H&D curves, dye spectra, optics/halation, DIR couplers, and grain profile |
| **Print Paper** | `.latentpaper` / `.json` | Optical enlarger print paper sensitivity, H&D curves, and dye absorption spectra (e.g., Kodak 2383, RA-4 Endura, Fuji Crystal Archive) |
| **3D Print / Scanner LUT** | `.cube` | Standard Adobe/DaVinci 3D LUT (`2³–65³`) applied on top of Latent's physical scanner readout on GPU |
| **Darkroom Recipe** | `.latentrecipe` | Shareable preset saving the stock, readout, and film settings (exposure, scene light, filters, halation, DIR, reciprocity, push/pull, scanner, grain, seed, …), but not the RAW white balance, highlight mode, or crop |

### Installing Packs

- **Drag & drop** an entire pack folder (such as [Packs/KodakStarterPack](Packs/KodakStarterPack)) or individual `.latentstock` / `.latentpaper` / `.cube` / `.latentrecipe` files directly onto the **Latent** window, or
- Use **Stock → Import Add-on (Stock / Paper / LUT / Recipe)…** (`⇧⌘I`), or
- Drop files directly into `~/Library/Application Support/Latent/Addons/` (`Stocks/`, `Papers/`, `LUTs/`, `Recipes/`) and choose **Reload Add-ons** from the **Stock** menu or the toolbar's **…** menu.
- Right-click any stock in the film strip below the photo and choose **Export as `.latentstock` Template…** to create your own custom stock.

Importing a stock, paper or recipe again replaces the installed one with the same `id`. A different LUT whose file name is taken is kept next to the first one, as `name_2`.

**Stock → Manage Stocks…** opens a window where you turn films off that you don't use: they leave the film strip and the film menu, but their files stay, and photos that use them look and export as before. It is also where you choose the default film, the one photos without a film get. A panel beside the list shows the selected film on your photo, its grain, description, data and curves.

A red **RJ** badge with a slash, in the film strip and in this window, marks films whose remjet was removed, such as Liminal 640T: bright lights get a red-orange glow.

### Generating Additional MIT Packs

[scripts/generate_packs.py](scripts/generate_packs.py) converts MIT-licensed digitized datasheets from [`JanLohse/spectral_film_lut`](https://github.com/JanLohse/spectral_film_lut) into drop-in packs (69 profiles across `ColorNegativePack`, `CinemaPack`, `MonochromePack`, `PrintPapersPack`, and `RemjetRemovedPack`; requires Python 3 + NumPy). It checks every profile against the app's main limits before writing. For 24 of the 35 color negatives upstream has no separate dye curves, so their dyes are estimated from the published neutral and D-min curves, as upstream does; each of those profiles says so in its description. `RemjetRemovedPack` has five invented films: cinema films from `CinemaPack` without their remjet, like Liminal 640T. Their halation, speed and contrast are Latent's estimates. How each film looks is described in [scripts/stock_descriptions.json](scripts/stock_descriptions.json), written from measured renders. Each pack includes the upstream licence text:

```bash
# Generate all 5 MIT packs into Packs/Generated/
python3 scripts/generate_packs.py --out Packs/Generated

# Or list available upstream stocks & papers without writing files
python3 scripts/generate_packs.py --list
```

> **Trademark Disclaimer:** Film, paper, and manufacturer names used in optional add-on packs are trademarks of their respective owners and are used solely for nominative identification of simulated photographic materials. Latent is not affiliated with or endorsed by any manufacturer.

## Install

Latent needs macOS 26 or later on Apple Silicon (M1 or later), and nothing else.

1. Download the zip from [Releases](https://github.com/TeoTzeShuen/latent/releases), unpack it and move **Latent** to Applications.
2. Open it. macOS blocks it the first time, because the app isn't notarized by Apple.
3. Go to **System Settings > Privacy & Security**, scroll down to the message about Latent and click **Open Anyway**.

You can also build it yourself, as described below.

## Building from Source

- macOS 26+ on Apple Silicon (M1 or later)
- Swift 6.2+ (Xcode Command Line Tools — **full Xcode is not required**; Metal shaders compile at runtime via `MTLCompilerService` and cache with `MTLBinaryArchive`)
- `libraw` & `pkg-config`:
  ```bash
  brew install libraw pkg-config
  ```

  They are only needed for building and for `filmsim-cli`. `bundle-app.sh` downloads Homebrew's macOS 26 builds of LibRaw and the libraries it needs, and puts them into the app. It stops if your installed `libraw` is another version than the one it bundles.

## The App

Latent has three tabs.

The **Light Table** (`G`) is a grid for choosing photos: add files or folders, flag (`P`/`X`) and rate (`1`–`5`) them, add a comment, look closer with `Space`, sort them into rolls, and apply a film to the whole selection at once. Flags and stars can be read from Lightroom Classic catalogs when you add photos.

The **Darkroom** (`D`) edits one photo. `R` crops and tilts it (ratios, 90° turns, or drag a line along the horizon to level it). The film is developed on the whole frame first, so the look and the grain don't change with the crop, and the crop can always be changed or removed. `B` puts a white border around the photo, to judge it against white as on paper; it is not part of the edit or the export. `⇧⌘E` exports the open photo.

The **Export** tab (`⇧⌘E` on the Light Table) develops all selected photos at full resolution and saves them to a folder. It can save two versions of each at once, such as a TIFF and a small JPEG. You can keep editing meanwhile: **Develop** goes first, and later edits don't change the running export. Existing files are only replaced if you say so, and photos that failed are listed with the reason and can be tried again.

Both ways of exporting write TIFF (16-bit or 32-bit float), 16-bit PNG or JPEG, at full size or scaled down to a long edge, in Display P3 or sRGB. Capture details are kept, the GPS location only on request. Latent doesn't touch your original files.

## AI Agents

An AI agent can make the first pass over a shoot: look at the photos, pick and reject, give stars, write its reason in each photo's comment and choose films, for you to review. It works through `latent-mcp`, a [Model Context Protocol](https://modelcontextprotocol.io) server inside the app bundle. Turn on **Allow agents to use Latent** in Settings (off by default), select photos in the Light Table and allow agent edits (`A` or the inspector), then connect your agent. For Claude Code:

```bash
claude mcp add --scope user latent -- /Applications/Latent.app/Contents/MacOS/latent-mcp
```

Previews of your photos go to the agent's model. While an agent works, the window is locked and **Stop** ends its session. It can only change allowed photos, never changes your comments, and can't remove, import or export anything. Allowed photos close again when the session ends if anything changed (**Allow Again** reopens them for another round), and **Undo Agent Edits** restores your version per photo.

## Quick Start

```bash
git clone https://github.com/TeoTzeShuen/latent.git && cd latent

# Build & run all unit tests
swift test

# Build & package the native macOS app (zero Xcode required)
./scripts/bundle-app.sh            # add --install to also copy it to /Applications, --zip for a release zip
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

# Recover highlight headroom: GPU Bayer reconstruction, or merge an exposure bracket (use a tripod: frames aren't aligned)
swift run filmsim-cli render photo.dng -o out/hdr.tiff --highlights gpu-bayer
swift run filmsim-cli merge under.dng normal.dng over.dng -o out/merged.tiff

# Grain Microscope: a 0.35 mm film patch at sub-micron resolution
swift run filmsim-cli microscope photo.dng -o out/micro.tiff --fov-mm 0.35 --size 1024
```

### Key CLI Options

Run `swift run filmsim-cli --help` for the full list.

| Option | What it does |
| :--- | :--- |
| `--readout scanner\|print2383\|print_ra4\|lut:<id>\|negative` | Scan the negative, print it optically (`print2383` and `print_ra4` need the Kodak Starter Pack), apply a `.cube` LUT, or view the raw negative |
| `--scanner status_m\|apd\|adx16\|gaussian` | Virtual scanner spectral response |
| `--decode-wb camera\|auto\|ambient` | RAW white balance; `ambient` keeps the real light color for the film to react to |
| `--highlights clip\|unclip\|blend\|reconstruct\|gpu-bayer` | RAW highlight headroom mode (default: `reconstruct`, like the app) |
| `--wb`, `--duv`, `--illuminant`, `--filter` | Scene light and on-lens conversion filters. The light is either a Kelvin value with a tint, or a measured CIE lamp with `--illuminant`, not both. `--wb raw` takes the photo's as-shot light and can't be used with `--decode-wb ambient` |
| `--halation-model fresnel_fft\|gaussian`, `--chief-ray-tilt`, `--no-chief-ray-tilt` | Halation PSF model |
| `--dir`, `--no-dir` | DIR interlayer couplers on (default) or off |
| `--shutter`, `--push-pull` | Reciprocity failure (auto from EXIF) and push/pull development |
| `--grain-mode none\|fast\|crystal`, `--grain-scale`, `--seed` | Grain simulation (default: `fast`; the app develops and exports with `crystal`, and `microscope` always uses it) |
| `--gauge half\|35mm\|120\|4x5` | Physical film format for optics and grain scaling |
| `--space srgb\|p3\|rec2020`, `--format tiff16\|tiff32\|png16` | Working color space and output format. Without `--format`, a `.png` file gets `png16` and a `.tif` or `.tiff` file `tiff16`; `merge` always writes a 32-bit float TIFF |
| `--recipe <id\|path>` | Apply a saved `.latentrecipe`, then override with other flags (`--wb` and `--duv` replace the recipe's lamp; `--wb auto` and `--wb raw` also drop its tint) |

E-6 reversal stocks (such as `ektachrome_e100` in the Kodak Starter Pack) render as a projected slide, with no negative inversion. Printed on paper (`print2383`, `print_ra4`), they come out as a negative, because both papers are made for negatives.

## Licence and Data Sources

Latent is under the [MIT License](LICENSE). Liminal 640T and most of the Kodak Starter Pack are derived from [`JanLohse/spectral_film_lut`](https://github.com/JanLohse/spectral_film_lut) (MIT License, Copyright (c) 2026 Jan Lohse), whose licence text is in [LICENSE-spectral_film_lut.txt](Sources/FilmSimCore/Profiles/LICENSE-spectral_film_lut.txt) and in each pack. The lamp spectra match those in [`colour-science`](https://github.com/colour-science/colour) ([BSD licence](Sources/FilmSimCore/Profiles/LICENSE-colour-science.txt)). What comes from where: [built-in data](Sources/FilmSimCore/Profiles/ATTRIBUTION.md), [Kodak Starter Pack](Packs/KodakStarterPack/ATTRIBUTION.md).

The app contains [LibRaw](https://www.libraw.org) (used under the LGPL 2.1), [Little CMS](https://www.littlecms.com) (MIT), [libjpeg-turbo](https://libjpeg-turbo.org) (IJG, BSD and zlib licences) and LLVM's OpenMP runtime (Apache 2.0 with LLVM exceptions). Their licence texts are in `Latent.app/Contents/Resources/Licenses`. This software is based in part on the work of the Independent JPEG Group.
