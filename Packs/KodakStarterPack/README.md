# Kodak Starter Pack for Latent

Optional add-on pack containing 4 classic film stocks and 2 optical print papers:

- **Stocks (`Stocks/`):**
  - `vision3_500t.latentstock` — Kodak Vision3 500T (5219)
  - `portra_400.latentstock` — Kodak Portra 400
  - `ektachrome_e100.latentstock` — Kodak Ektachrome E100 (E-6 Color Reversal Slide)
  - `trix_400.latentstock` — Kodak Tri-X 400 (D-76 7 min)
- **Print Papers (`Papers/`):**
  - `kodak_2383.latentpaper` — Kodak Vision 2383 Cinema Print
  - `ra4_endura.latentpaper` — Kodak Endura Premier (RA-4)

## How to Install

- **Drag & drop** this entire `KodakStarterPack` folder (or individual `.latentstock` / `.latentpaper` files) directly onto the **Latent** window, or
- Use **File → Import Add-on…** (`⇧⌘I`) in Latent, or
- Copy the contents of `Stocks/` into `~/Library/Application Support/Latent/Addons/Stocks/` and the contents of `Papers/` into `~/Library/Application Support/Latent/Addons/Papers/`, then choose **Reload Add-ons** from the **…** menu in the Darkroom toolbar.

## Data and Licence

See [ATTRIBUTION.md](ATTRIBUTION.md) for where the curves come from, and keep it and [LICENSE-spectral_film_lut.txt](LICENSE-spectral_film_lut.txt) with the pack when you share it. Two things to know:

- Portra 400's dye curves are estimated from its datasheet's neutral and D-min curves, and its exposure curves have no highlight shoulder.
- Ektachrome E100 uses curves written for Latent, not Kodak's datasheet curves.
