# Website: Spec

Status: second version built 2026-12-25, not published yet.

The site itself is in the `teotzeshuen.github.io` repo, folder `latent/`, and is published at `teotzeshuen.github.io/latent/`. This repo keeps the
spec and the two scripts that need `filmsim-cli`.

## 1. Goal

One static page that makes a photographer want to try Latent, and shows what sets it apart: it calculates what the film does, it doesn't apply
a filter.

## 2. Decisions (user, 2026-12-24 and 25)

1. The title screen is a light table with one strip of negatives and a loupe that shows the print. The loupe's instructions are printed on its rim.
2. The text there is the README's first sentence.
3. No other film screens. After the title, scrolling follows a beam of light through Latent's calculations.
4. Plain text. Headings are the names of the steps. No slogans.
5. The site lives in the existing Pages repo, not here.

A first version with six light table screens (halation, prints, slides, silver) was replaced by this one.

## 3. The page

One pixel of the clock tower photo, followed without a cut, in the engine's order. The numbers shown are that pixel's.

| Screen | What happens |
| :--- | :--- |
| Title | Light table, loupe, download |
| Spectrum | Three numbers become 81 bands |
| Exposure | Yellow filter, three layers, one exposure each |
| Halation | Total reflection beyond 42.2°, the ring in the red layer |
| Development | The characteristic curves turn exposure into density |
| Grain | Each crystal in the pixel develops or doesn't |
| Scan | A second light, 81 bands through the dyes, three responses, the pixel |
| Download | The pixel in the finished photo, first-launch steps, licences |

## 4. Rules

- The numbers come from `scripts/make_site_pixel.py`, which compares itself with `filmsim-cli` (12 pixels, at most 0.5% off). Never edit them by
  hand; run it again when the engine changes.
- Photos come from `scripts/make_site_images.py`. No people in any photo, checked at full size: the crops leave some out.
- Every claim matches [METHODOLOGY.md](../../METHODOLOGY.md).
- No build step. three.js and the fonts are in the site's folder, and the page makes no request to another host.
- Without WebGL, or with reduced motion: the same text with still images.
- Photos are the author's and not under the MIT License; the footer says so.
