# README Example Images

Each spread is assembled from `filmsim-cli` renders of the author's own photos (source RAWs are not in the repo). All renders use `--addons-dir Packs/KodakStarterPack --space srgb`; panels marked "crystal" use `--grain-mode crystal`, and "Digital RAW" panels use `--stock passthrough --grain-mode none`.

| Image | Source | Panels and flags |
| :--- | :--- | :--- |
| `spread_halation.jpg` | Sony ARW, night street | All panels `--highlights gpu-bayer --ev 1.5`. Vision3 500T: `--stock vision3_500t`. Liminal 640T: `--stock liminal_640t`. Bottom row is a crop of the same renders. |
| `spread_stocks.jpg` | Sony ARW, daylight | Portra 400: `--stock portra_400`. Ektachrome E100: `--stock ektachrome_e100`. Tri-X 400: `--stock trix_400 --contrast 1.6`. |
| `spread_print.jpg` | iPhone DNG, sunset | All panels `--stock portra_400 --ev 1.0`, with `--readout scanner`, `--readout print2383` and `--readout print_ra4`. |
| `spread_grain.jpg` | iPhone DNG, overcast | Full frame and 100% crop: `--stock liminal_640t`. Microscope panels: `filmsim-cli microscope --x 0.45 --y 0.5 --fov-mm 0.15 --size 1200` with `--stock liminal_640t` and `--stock trix_400`. Licence plates blurred after rendering. |

Default settings apply to everything not listed (scanner readout, 35mm gauge, seed 42).
