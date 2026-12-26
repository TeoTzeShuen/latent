# Physical & Modeling Limitations

Latent models analog film using 81-band curves (digitized from datasheets, except for Ektachrome E100, whose curves were written for Latent, and Liminal 640T and the films of the generated Remjet-Removed pack, invented films derived from cinema films), Beer–Lambert dye spectroscopy, Fresnel/total-internal-reflection halation, and multi-sublayer silver-halide crystal statistics. Compared against shooting the same scene on real film and scanning it, optically printing it onto Kodak 2383 or RA-4 Endura paper, or projecting an E-6 slide, the simulation is physically grounded—but several real-world optical, sensor, and chemical limits remain.

---

## 1. Metamerism (3-Channel RGB Input vs. True Light Spectra)

Even an ideal, noise-free digital RAW file only records three broadband sensor channels (R, G, B), not the continuous 380–780 nm spectrum of the scene. Latent uses a Rec.2020 table made with Jakob and Hanika's `rgb2spec` method to reconstruct *one* smooth spectrum that matches each pixel's RGB value; the real one may differ.

- **Close to real film:** Broadband daylight, tungsten, and natural reflectances (skin, foliage, sky, fabric).
- **Partially recoverable:** When the scene is lit by a single known source, the **Illuminant** preset (`--illuminant f2|f7|f11|led_warm|led_cool|led_rgb|hps|metal_halide`) swaps in a measured CIE 15 lamp SPD so the film sees the lamp's real spectral spikes.
- **Diverges from real film:** Mixed or unknown narrowband emitters (RGB LEDs, neon signage, mixed fluorescent/sodium streetlamps) and strong UV-reflecting pigments. Recovering these per pixel from a 3-channel RAW is mathematically underdetermined; eliminating metamerism entirely requires hyperspectral capture.

## 2. Digital RAW Highlight Clipping vs. Film Overexposure Headroom

Modern color negative stocks (such as Vision3 500T or Portra 400) retain 5–7+ stops of usable shoulder above 18% middle gray. Standard single-exposure digital RAWs typically clip 2.5–3.5 stops above middle gray, and only part of that range can be recovered. The app and `filmsim-cli` both do so by default, with `--highlights reconstruct`; `--highlights clip` cuts highlights off at sensor white.

- **More headroom from one RAW:** `--highlights unclip|blend|reconstruct` use LibRaw's highlight modes, and `--highlights gpu-bayer` runs Latent's GPU Bayer highlight reconstruction (2×2 Bayer sensors only; X-Trans and linear DNG files use `reconstruct` instead, without a message). Reconstructed highlights are estimates, not measured scene radiance.
- **Real headroom:** Merge an exposure bracket with `filmsim-cli merge <bracket1> <bracket2> … -o merged.tiff`, or feed an unclipped float EXR, TIFF or DNG. Merging doesn't align the frames or remove ghosts, so use a tripod and a still subject.
- With clipped single-frame input, bright specular sources (sun, bare bulbs, headlights) arrive clipped, so roll-off and halation are weaker than on real film.
- **Portra 400 has no highlight shoulder:** Its curve data ends about 6.6 stops above middle gray while still rising, so brighter light is cut off flat instead of rolling off. Its dye curves are estimated from the datasheet's neutral and D-min curves.
- **DNG BaselineExposure only counts in floating-point DNGs:** This tag asks the RAW converter to brighten or darken the photo by a fixed amount. Lightroom's HDR merges need it, because they are stored darker than they should look (a merge we tested by 1.97 EV). In all other DNGs Latent ignores it and exposes the film from the sensor values alone, so such a file can look brighter or darker than in other RAW converters (an iPhone DNG we tested carries −0.77 EV). Correct it with **Exposure** or `--ev`.
- **JPEG XL DNGs are unpacked by macOS:** LibRaw can't read them. Tested with an HDR merge from Lightroom Classic 16; other JPEG XL DNGs, such as compressed iPhone ProRAW, are untested.

## 3. Camera White Balance Pre-Neutralization

By default (`--decode-wb camera`), `RawLoader` applies the camera's white balance, which neutralizes the scene's ambient illuminant before Latent exposes the virtual film.

- On real film, shooting tungsten-balanced stock (3200 K) in daylight (5500 K) produces a strong blue shift unless filtered.
- `--decode-wb ambient` keeps the real light color in the decoded RAW, so the stock's native balance (and any on-lens conversion filter, `--filter 85b|85|80a|81ef|82c`) produces the physical mismatch. In the app, set **White Balance** to **Ambient**; turning off **Native stock balance** and setting **Scene Light** to the ambient Kelvin gives nearly the same result.

## 4. Virtual Scanner vs. Lab Scanners (Frontier / Noritsu)

Latent's `print2383` and `print_ra4` readouts (both papers are in the Kodak Starter Pack) model optical enlarger transmission through the negative onto real print paper H&D and dye curves (with optional enlarger lens blur and flare, and a simplified model of internal reflection in RA-4 paper). The `scanner` readout is a neutral physical densitometer inversion with selectable spectral responses (`--scanner status_m|apd|adx16|gaussian`).

- Commercial lab scanners (e.g., Fujifilm Frontier SP-3000, Noritsu HS-1800) apply proprietary scanner lamp/filter matrices, auto-density curves, sharpening, and operator color-timing that differ substantially from a neutral densitometric inversion. Exact matching would require scanning physical IT8/ColorChecker film targets through those machines.
- Use custom **`.cube` 3D LUT** readouts or custom print paper add-ons to match specific lab-scanner aesthetics on top of Latent's physical negative.

## 5. Simplified Optics & Development Chemistry

Several emulsion phenomena are approximated for interactive GPU execution or because manufacturers do not publish exact measurements:

- **DIR Interlayer Couplers & Edge Effects:** Latent models a 3×3 DIR inhibition matrix with intra-layer Eberhard edge effects, macro developer exhaustion (`--exhaustion`), and an optional post-grain micro-DIR term (`--micro-dir`). Kodak datasheets do not publish exact off-diagonal DIR matrices or diffusion kernels, so these values are physically motivated estimates rather than measured data.
- **Halation PSF:** The default `fresnel_fft` model computes a 2D Fresnel/total-internal-reflection halation kernel across the film base via FFT, with an optional off-centre reflection towards the corners (`--chief-ray-tilt`). The size of the halo follows the thickness of the 35 mm film base from Kodak's documents (assumed for Vision3 500T), in every format. The backing is idealized, and its strength in each layer is an estimate; real backings and anti-halation layers vary between coatings and batches.
- **Reciprocity Failure & Push/Pull:** Reciprocity failure is applied per pixel from EXIF shutter time (`--shutter`). Its values match the exposure and filter advice in Kodak's data sheets for a grey card, up to the last time each sheet lists: 100 s for Tri-X 400, 10 s for Vision3 500T, 120 s for Ektachrome E100. Longer times are extrapolated, and so is Portra 400 beyond 1 s, where Kodak gives no numbers and the values of 500T are used. For Tri-X the model follows Kodak's lens-aperture column; the adjusted times in the same table (2, 50 and 1200 s) are up to 0.7 stop shorter than the model needs, and the advice to develop long exposures less is not modelled. Push/pull (`--push-pull`, −2 to +3 stops) uses one simple model of contrast, speed and grain growth for each kind of film, not measurements of a specific developer, temperature, or agitation scheme. A custom stock can supply measured `pushPullCurves`; none of the included or generated stocks do.
- **Lens & Film-Plane MTF:** Emulsion turbidity is modeled as a scatter kernel in physical millimetres, without taking-lens aberrations, chromatic aberration, or film-gate curvature.

## 6. Microscopic Emulsion Structure

Real modern color emulsions are coated in 10–15+ discrete sublayers with tabular-grain depth scattering and slight interlayer dye diffusion. Latent models three sublayers (Fast, Mid, Slow) per color channel using 4-photon Poisson latent-image probabilities and exponential dye clouds (or soft, partly transparent silver disks for B&W).

- Grain strength is fitted to Kodak's 48 µm RMS granularity for Tri-X 400, Vision3 500T (each layer) and Ektachrome E100, at a net density of about 1 only. Portra 400 has no published RMS figure, Liminal 640T is an invented film whose grain is not fitted to anything, and generated or third-party stocks are estimates.
- Grain rises with density in every stock. Real color negative film is grainiest just above the toe and gets smoother from there.
- Grain is corrected so that it doesn't change the average brightness or colour of the picture. The microscopes leave this correction out, so a microscope view can average slightly brighter or darker than the photo around it.
- At sub-micron microscope magnification (2D and 3D Cutaway), the crystals are a statistical twin rather than a literal scan of an individual emulsion coating. Exact manufacturer sublayer formulations are unpublished trade secrets.
