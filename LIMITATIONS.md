# Physical & Modeling Limitations

Latent models analog film using digitized 81-band Kodak datasheet curves, Beer–Lambert dye spectroscopy, multi-bounce exposure-space halation, and multi-sublayer silver-halide crystal statistics. Compared against shooting the same scene on real film and optically printing it onto Kodak 2383 or RA-4 Endura paper, the simulation is physically grounded—but several real-world optical, sensor, and chemical limits remain.

---

## 1. Metamerism (3-Channel RGB Input vs. True Light Spectra)

Even an ideal, noise-free digital RAW file only records three broadband sensor channels (R, G, B), not the continuous 380–780 nm spectrum of the scene. Latent uses a clean-room Jakob–Hanika `rgb2spec` table to reconstruct the *smoothest* reflectance spectrum matching each pixel's RGB value.

- **Close to real film:** Broadband daylight, tungsten, and natural reflectances (skin, foliage, sky, fabric).
- **Diverges from real film:** Spiky narrowband light sources (RGB LEDs, neon signage, fluorescent tubes, sodium/mercury vapor streetlamps) and strong UV-reflecting pigments, where real emulsion spectral peaks respond differently than a smooth upsampled spectrum. Eliminating metamerism entirely requires hyperspectral capture.

## 2. Digital RAW Highlight Clipping vs. Film Overexposure Headroom

Modern color negative stocks (such as Vision3 500T or Portra 400) retain 5–7+ stops of usable shoulder above 18% middle gray. Standard single-exposure digital RAWs typically clip 2.5–3.5 stops above middle gray, and `RawLoader` currently decodes with hard highlight clipping (`libraw_set_highlight(lr, 0)`).

- Bright specular sources (sun, bare bulbs, car headlights) arrive clipped before entering the emulsion model.
- As a result, highlight shoulder roll-off and physical halation bloom are weaker on single-frame digital RAWs than on real film unless fed HDR headroom (e.g., exposure-bracketed merges or unclipped HDR inputs).

## 3. Camera White Balance Pre-Neutralization

`RawLoader` applies `use_camera_wb = 1` by default, which neutralizes the scene's ambient illuminant before Latent exposes the virtual film.

- On real film, shooting tungsten-balanced stock (3200 K) in daylight (5500 K) produces a strong blue shift unless filtered.
- In Latent, disabling **Native Stock Balance** and setting **Scene Light** to the actual ambient Kelvin re-introduces that physical color-temperature mismatch.

## 4. Virtual Scanner vs. Lab Scanners (Frontier / Noritsu)

Latent's `print2383` and `print_ra4` readouts directly model optical enlarger transmission through the negative onto real print paper H&D and dye curves. By contrast, the built-in `scanner` mode is a clean, neutral physical densitometer inversion.

- Commercial lab scanners (e.g., Fujifilm Frontier SP-3000, Noritsu HS-1800) apply proprietary scanner lamp/filter matrices, auto-density curves, sharpening, and operator color-timing that differ substantially from a neutral densitometric inversion.
- Use custom **`.cube` 3D LUT** readouts or custom print paper add-ons to match specific lab-scanner aesthetics on top of Latent's physical negative.

## 5. Simplified Optics & Development Chemistry

Several emulsion phenomena are approximated for interactive Apple Silicon GPU execution or because manufacturers do not publish exact measurements:

- **DIR Interlayer Couplers:** Kodak datasheets do not publish exact 3×3 DIR inhibition matrices or lateral diffusion kernels. Latent uses physically motivated estimates and does not model developer exhaustion or agitation-dependent Eberhard edge effects.
- **Halation PSF:** Modeled as three isotropic Gaussian bounces driven by a weighted base luminance (`0.55 R + 0.35 G + 0.10 B`), rather than wavelength- and angle-dependent Fresnel reflection across the 125 µm film base (which varies slightly with lens exit-pupil angle).
- **Reciprocity Failure & Push/Pull Chemistry:** Exposure adjustments shift cleanly along the stock's base H&D curve. Multi-second Schwarzschild reciprocity failure (low-intensity color crossover) and chemical push/pull changes in contrast gamma and grain clumping are not separately modeled.
- **Lens & Film-Plane MTF:** Emulsion turbidity is modeled as an isotropic Gaussian scatter kernel (`mtfCoreSigmaMm`) without lens aberrations, chromatic aberration, or film-gate curvature.

## 6. Microscopic Emulsion Structure

Real modern color emulsions are coated in 10–15+ discrete sublayers with tabular-grain depth scattering and slight interlayer dye diffusion. Latent models three calibrated sublayers (Fast, Mid, Slow) per color channel using 4-photon Poisson latent-image probabilities and Jarvis exponential dye clouds (or Nutting metallic silver disks for B&W).

- Macro granularity statistics (48 µm RMS scaling, tone-dependent grain peak, and gauge scaling across Half / 35mm / 120 / 4×5) closely track physical behavior.
- At sub-micron microscope magnification (2D and 3D Cutaway), the crystals are a physically calibrated statistical twin rather than a literal scan of an individual emulsion coating.
