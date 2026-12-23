# Methodology: Simulating analog film and scanning physics

Analog photography turns scene light into a finished photograph through a sequence of optical, photochemical, and microscopic stages: light exposes overlapping silver-halide emulsion layers, scatters through gelatin and reflects off the film base, develops along nonlinear sensitometric curves shaped by diffusing chemical inhibitors, leaves behind discrete dye clouds or metallic silver grains, and is finally read out by a scanner, optical enlarger, or slide projector.

Latent replicates this chain on Apple Silicon GPUs by splitting the simulation across two spatial scales in Metal:

1. **Macro optical and chemical passes** (`rgba16Float` textures) handle 81-band spectral exposure, emulsion turbidity, 2D Fresnel halation, Hurter–Driffield (H&D) sensitometry, reciprocity failure, push/pull development, DIR chemical diffusion, and 81-band Beer–Lambert readout. RAW files are decoded before that, on the CPU by LibRaw or by the GPU Bayer reconstructor.
2. **Micro silver-halide crystal fields** (zero persistent crystal DRAM) evaluate billions of individual crystals deterministically in GPU registers and 12 to 17 KB of threadgroup SRAM, driving full-frame grain, the 2D Grain Microscope, and the live 3D Emulsion Cutaway from the same spatial crystal hash.

```mermaid
flowchart TB
    A["RAW / HDR<br/>LibRaw · GPU Bayer<br/>Bracket Merge"] --> B["1. Spectral<br/>81-band rgb2spec<br/>Lamps · Filters"]
    B --> C["2. Optics<br/>Scatter MTF<br/>Fresnel-TIR FFT"]
    C --> D["3. Develop<br/>PCHIP H&D · RLF<br/>DIR · Eberhard"]
    D --> E["4. Crystals<br/>PCG32 hash<br/>4-ph Poisson · Clouds"]
    E --> F["Scanner<br/>Status M / APD / LUT"]
    E --> G["Optical Print<br/>2383 · RA-4"]
    E --> H["Slide / Neg<br/>E-6 D50 · Raw Neg"]
```

The chain ends in a scan, an optical print, or a slide or negative on a light table. For what this model approximates, see [Approximations and limits](#approximations-and-limits) below; for where it still diverges from shooting physical film, see [LIMITATIONS.md](LIMITATIONS.md).

## 1. Scene light, linear input, and spectral exposure

### What happens in physical film

Light entering a camera lens has a continuous spectral power distribution $L(\lambda)$ shaped by the light source, the spectral reflectance $R(\lambda)$ of objects in the scene, and any glass filter mounted in front of the lens. Unlike a digital sensor with a colour filter array, colour photographic film coats three silver-halide ($\text{AgX}$) emulsion layers stacked on top of each other: a blue-sensitive layer on top, a green-sensitive layer in the middle, and a red-sensitive layer at the bottom. Each layer integrates the incoming spectrum against its own dye-sensitized spectral sensitivity $S_c(\lambda)$:

$$E_c = \int_{380\text{ nm}}^{780\text{ nm}} L(\lambda) R(\lambda) F_{\text{lens}}(\lambda) S_c(\lambda) \thinspace d\lambda$$

Because all silver-halide crystals are intrinsically sensitive to blue and ultraviolet light, colour film has a yellow filter, classically Carey Lea colloidal silver, directly beneath the top blue-sensitive layer. That yellow filter absorbs blue light below roughly 495 nm before it can reach the green- and red-sensitive layers underneath or pass through to the film base.

### How Latent replicates it

#### Linear RAW decoding and highlight headroom

Film negative stocks preserve 5 to 7+ stops of highlight roll-off above 18% middle grey, whereas a single digital RAW frame typically clips 2.5 to 3.5 stops above middle grey. [`RawLoader.swift`](Sources/FilmSimCore/RawLoader.swift) decodes camera RAWs strictly linearly (gamma 1.0, auto-brightening disabled) and offers three ways to feed more physical headroom into the film shoulder:

- Standard LibRaw unclip/blend/reconstruct modes (`--highlights unclip|blend|reconstruct`), rescaled by `max(pre_mul) / min(pre_mul)` so midtones stay anchored while linear values extend above 1.0. One-channel (monochrome) RAWs always decode with Clip, since there is no second channel to recover from.
- A pure-Metal GPU Bayer highlight reconstructor (`--highlights gpu-bayer` in [`BayerHDR.metal`](Sources/FilmSimCore/Shaders/BayerHDR.metal)) that runs a 5×5 Malvar–He–Cutler (2004) gradient-corrected demosaic, spreads valid unclipped chromaticity ratios at 4× downsampling, recovers 1- and 2-channel clipped highlights in opponent-ratio space, and fills 3-channel clipped specular cores with a smooth guided dome.
- Multi-frame exposure bracket merging (`filmsim-cli merge`), which finds clipped pixels in the sensor data and gives every frame the white balance of the middle exposure, and native float OpenEXR, TIFF and DNG input for unclipped scene radiance.

By default (`--decode-wb camera`), LibRaw neutralizes camera white balance. Switching to `--decode-wb ambient` preserves the original ambient light chromaticity using the camera's daylight calibration multipliers, so a tungsten-balanced stock (3200 K) shot in daylight (5500 K) shows its physical blue colour shift unless corrected with a filter.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/methodology/highlight_headroom_dark.webp">
    <img src="docs/images/methodology/highlight_headroom_light.webp" alt="Animated comparison of clipped RAW and unclipped bracket or float HDR highlights on Portra 400's H&D curves, shown as flat scans" width="840">
  </picture>
</p>

#### 81-band spectral upsampling

A decoded RGB pixel only has three numbers, so [`FilmMacro.metal`](Sources/FilmSimCore/Shaders/FilmMacro.metal) (`spectral_expose`) converts each pixel into linear Rec.2020 and reconstructs a smooth 81-band spectrum (380 to 780 nm in 5 nm steps) using Jakob & Hanika (2019) 3-face $32 \times 32$ polynomial-sigmoid tables (`rgb2spec_rec2020_32.bin`, solved at $\max = 0.5$):

$$p(t) = c_0 t^2 + c_1 t + c_2, \qquad R(\lambda) = 2\max(R, G, B)\left(\frac{1}{2} + \frac{1}{2}\frac{p(t)}{\sqrt{1 + p(t)^2}}\right)$$

The bracket is a reflectance between 0 and 1. Scaled by the pixel's brightness, $R(\lambda)$ is a relative radiance and can exceed 1.

#### Scene illuminants and on-lens conversion filters

Before launching the GPU pass, [`Spectral.swift`](Sources/FilmSimCore/Spectral.swift) constructs an 81-band scene illuminant $L(\lambda)$ normalized to unit CIE $Y$: a Planckian blackbody at $\le 4000\text{ K}$, a CIE D-series daylight spectrum ($S_0, S_1, S_2$) at $\ge 4500\text{ K}$, a Hermite blend between 4000 and 4500 K, or one of eight measured CIE 15:2018 lamp SPDs (fluorescent F2/F7/F11, phosphor and RGB LEDs, high-pressure sodium, metal halide). Optional CIE 1960 $\Delta uv$ green/magenta tint solves a maximum-entropy exponential tilt $L(\lambda) = L_0(\lambda)\exp(a\bar{x}(\lambda) + b\bar{z}(\lambda))$ via Newton iteration. On-lens Wratten filters (`85b`, `85`, `80a`, `81ef`, `82c`) multiply $L(\lambda)$ by Wien/Planck mired-shift transmittance (plus an amber gelatin UV cutoff below 405 nm for Wratten 85/85B) with photopic TTL exposure normalization.

#### Layer integration and calibration

The GPU multiplies $R(\lambda)$ against pre-weighted `sensWeighted[81]` buffers and normalizes by `calGain`, computed so that a flat 18% neutral reflector under the stock's native balance (`balancedKelvin`) integrates to $E_c = 1.0$ (mapping to `midGrayLogE`). A second buffer, `baseWeighted[81]`, integrates the light each layer gets back from the film base in the same loop (section 2).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/methodology/spectral_exposure_dark.png">
    <img src="docs/images/methodology/spectral_exposure_light.png" alt="Jakob-Hanika spectral upsampling, scene illuminants, and Portra 400 spectral sensitivity" width="840">
  </picture>
</p>

## 2. Emulsion turbidity and Fresnel-TIR halation

### What happens in physical film

Gelatin emulsion packed with silver-halide crystals is optically turbid. As light penetrates the stack, crystals scatter photons sideways, reducing acutance (Modulation Transfer Function, or MTF). Because blue light exposes the top layer immediately while green and red light travel deeper through overlying crystal layers, lateral scatter widens with depth ($\sigma_R > \sigma_G > \sigma_B$).

Light that is not absorbed by the emulsion passes into the transparent base (refractive index $n \approx 1.49$ for cellulose acetate). Motion-picture stocks like Kodak Vision3 500T coat a black carbon remjet layer on the back of the base to absorb this stray light (Kodak is replacing it with an undercoat); still films use an undercoat or a dyed base. When a stock has no working anti-halation layer (as in Cinestill 800T, whose remjet is removed before C-41 processing, or Latent's built-in `liminal_640t`), rays hitting the rear base–air interface beyond the critical angle

$$\theta_c = \arcsin\left(\frac{1}{n_{\text{base}}}\right) \approx 42.2^\circ$$

undergo 100% Total Internal Reflection (TIR). Only light that the crystals have scattered travels that obliquely: light refracted straight in from the air always stays below $\theta_c$, and most of it leaves through the back (Mees). The reflected rays travel back up through the base and re-enter the bottom red-sensitive layer (and faintly the green layer) around a ring of radius $r_c = 2 d \thinspace \tan\theta_c$, centred on the image point. Bright point sources therefore acquire a red-orange halo whose intensity peaks near the TIR ring rather than decaying like a plain blur.

### How Latent replicates it

#### Emulsion scatter (MTF)

In [`FilmPipeline.swift`](Sources/FilmSimCore/FilmPipeline.swift) and [`FilmMacro.metal`](Sources/FilmSimCore/Shaders/FilmMacro.metal) (`separable_blur_*_rgb`, `combine_optics`), each layer's spread is a sum of two Gaussians around a share of light that is not scattered, inspired by Frieser (1960). Every stock defines per-channel core scatter radii ($\sigma_{\text{core}, RGB}$ in physical millimetres) and wide turbidity flare radii ($\sigma_{\text{flare}, RGB}$), scaled to pixel coordinates from the selected film gauge (`half` = 24 mm, `35mm` = 36 mm, `120` = 56 mm, `4x5` = 120 mm). In the bundled stocks 72–85% of the exposure is not scattered, 13–22% goes into the core and 2–6% into the flare, which runs at 2× downsampling when $\sigma > 1.8\text{ px}$.

#### 2D Fresnel-TIR halation via in-SRAM Metal FFT

[`FilmPipeline.buildFresnelHalationPSF`](Sources/FilmSimCore/FilmPipeline.swift) builds a radial 512-point PSF from the geometry of the base and Fresnel reflection (an idea inspired by DePalma & Gasper 1972, not their method), summing $k = 1, 2, 3$ internal bounces:

$$K_{\text{raw}}(r) = \sum_{k=1}^{3} \delta^{k-1} R_F(\theta_k)^k \frac{\cos^4\theta_k}{(2 k d)^2} \exp\left(-\frac{2 k d \mu_{\text{abs}}}{\cos\theta_k}\right), \qquad \tan\theta_k = \frac{r}{2 k d}$$

Here $R_F(\theta)$ is the unpolarized Fresnel reflectance at the acetate–air boundary ($R_F = 1$ for $\theta \ge \theta_c$) and $\delta$ is the bounce decay. The raw profile is smoothed along the radius with a narrow Gaussian ($\sigma_{\text{Mie}} \approx 0.12 r_{\text{char}}$) that stands for scatter in the emulsion, Hann-tapered to compact support, and normalized so that its discrete 2D sum is 1.

The size of the halo follows from the thickness $d$ of the film base. Stock files hold it as $r_{\text{char}} = 2 d \thinspace \tan\theta_c / 0.54 \approx 3.353 d$ (`halationRadiusMm`), so that $r_c = 0.54 r_{\text{char}}$; $\mu_{\text{abs}} = 0.14 / r_{\text{char}}$. The smoothing puts the brightest part of the ring at about $1.19 r_c$. The bundled stocks use the base of their 35 mm film:

| Stock | Base $d$ | $r_{\text{char}}$ | $r_c$ | Source of $d$ |
| :--- | :--- | :--- | :--- | :--- |
| **Portra 400** | 0.100 mm | 0.335 mm | 0.181 mm | Kodak E-4050 (2025) |
| **Ektachrome E100** | 0.125 mm (4.92 mil) | 0.419 mm | 0.226 mm | Kodak E100 FAQ (2024) |
| **Tri-X 400** | 0.127 mm (5 mil) | 0.426 mm | 0.230 mm | Kodak F-4017 (2002) |
| **Vision3 500T** | 0.125 mm | 0.42 mm | 0.227 mm | Assumed: Kodak only says acetate |
| **Liminal 640T** | 0.125 mm | 0.42 mm | 0.227 mm | Invented film |

Reflected light exposes each layer through that layer's own sensitivity. For layer $c$, `spectral_expose` computes

$$B_c = h_c g_c \int L(\lambda) R(\lambda) T_{\text{base}}(\lambda) S_c(\lambda) d\lambda$$

where $T_{\text{base}}$ is the transmittance of the emulsion down to the base (the yellow filter, set to $D \approx 2.5$ below 450 nm and half that at 492 nm, times a depth term that favours red), $h_c$ is the stock's halation strength times the Halation setting, and $g_c$ makes the integral 1 for an 18% neutral at the film's balance. A white lamp gets a red-orange halo because $h_R > h_G > h_B$, a green lamp gets a mostly green one, and a blue lamp gets almost none.

A characteristic curve is measured on patches much larger than the halo, so it already includes this light. The calibrated exposure $E_c$ is therefore split, not added to:

$$E_{\text{direct}, c} = \frac{E_c^2}{E_c + B_c}, \qquad E_{\text{halo}, c} = \frac{E_c B_c}{E_c + B_c}$$

Only the halo part is spread by the PSF. In an even area the two add up to $E_c$ again, whatever the colour, the scene light or the halation strength, so halation changes edges and lights but not flat areas. For a neutral at the film's balance, the halo carries the share $h_c / (1 + h_c)$ of the light.

[`HalationFFT.metal`](Sources/FilmSimCore/Shaders/HalationFFT.metal) convolves the halo part of the three layers with this 2D PSF at quarter resolution (an eighth or less when the padded picture would exceed 2048 points, from about 38 megapixels for Portra 400 on 35mm) using three fused radix-2 FFT passes inside Apple Silicon's 32 KB threadgroup SRAM (up to $2048 \times 2048$, padded with clamp-to-edge guard bands so frame borders neither wrap nor darken). The PSF is symmetric, so one complex transform carries red and green together; blue takes a second transform, run only for stocks whose blue layer halates. A classic 3-bounce Gaussian pyramid (`--halation-model gaussian`) is also available for comparison. It uses $r_{\text{char}}$ as the sigma of the first bounce, which gives the whole halo about the same spread as the Fresnel model (RMS radius 1.8 against 1.6 $r_{\text{char}}$ for Liminal 640T) but no ring.

`--chief-ray-tilt` (off by default) adds the one part of the halo that depends on the lens. Light that the emulsion did not scatter crosses the base as a beam, at the angle $\phi$ in the base (Snell's law), and a weak mirror reflection of it lands $2 d \thinspace \tan\phi$ further from the centre of the picture. The ring is made by scattered light and stays centred. With $f_c$ the share of light the stock's MTF scatters in layer $c$, the mirror reflection's share of the halo is

$$q_c = \frac{(1 - f_c) R_0}{(1 - f_c) R_0 + f_c \bar{R}}, \qquad R_0 = \left(\frac{n_{\text{base}} - 1}{n_{\text{base}} + 1}\right)^2 \approx 0.039, \qquad \bar{R} \approx 0.59$$

where $\bar{R}$ is the Fresnel reflectance averaged over all directions of scattered light, total reflection included. For Liminal 640T $q_R$ is 0.14. That share moves from the ring to a sharp copy of the light, so the total stays the same. $\phi$ comes from the 35 mm equivalent focal length in the EXIF data, or else from the real one (35 mm if there is none).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/methodology/emulsion_halation_dark.webp">
    <img src="docs/images/methodology/emulsion_halation_light.webp" alt="Animated colour film cross-section showing scattered light totally reflected at the back of the base, and the radial profile of the halo" width="840">
  </picture>
</p>

On a night street scene, removing the carbon remjet backing turns specular light sources from clean points (Vision3 500T) into red-orange halation rings (Liminal 640T), while leaving deep-blue light sources almost unaffected because of the yellow filter:

![Remjet-free halation: Digital RAW vs Vision3 500T vs Liminal 640T](docs/images/spread_halation.jpg)

*Rendered at +1.5 EV with Highlights set to GPU Bayer HDR (`--highlights gpu-bayer`). The app's default, Reconstruct, looks nearly the same here; with Clip, halation is weaker.*

## 3. Sensitometry, reciprocity, push/pull, and chemical development

### What happens in physical film

During chemical development, latent exposure $\log_{10} E$ is mapped to optical density $D$ through the stock's Hurter–Driffield (H&D) characteristic curve: a clear base-plus-fog floor ($D_{\mathrm{min}}$), a soft shadow toe, a roughly linear midtone region of slope $\gamma$, and a compressing highlight shoulder that prevents abrupt clipping. In colour negative film (C-41 / ECN-2), density increases with exposure; in E-6 reversal slide film, a first black-and-white developer turns the exposed silver halide into silver and a second colour developer builds dye from the silver halide that remains, inverting the curve so density *decreases* with exposure.

Three chemical effects bend this baseline curve in practice:

- **Reciprocity failure.** At long shutter speeds (by Kodak's data sheets, beyond 1/10 s for Tri-X 400, about 1 s for Portra 400 and Vision3 500T and 10 s for Ektachrome E100), isolated photoelectrons recombine before enough silver atoms accumulate to stabilize a latent speck, reducing effective exposure. Shadows lose more exposure than highlights, and the loss differs across the R, G, and B layers, causing colour shifts. A smaller high-intensity failure occurs at very short exposures (below 1/10,000 s for colour film, 1/1000 s for Tri-X).
- **Push and pull processing.** Extending development time (pushing +1 to +3 stops) increases speed and midtone contrast ($\gamma$), raises the chemical fog, and lets dye clouds and silver clumps grow coarser. Shortening time (pulling) softens contrast.
- **DIR couplers and edge effects.** Modern films incorporate Development Inhibitor Releasing (DIR) couplers that release mobile inhibitor molecules in proportion to local development. Short-range diffusion across layers ($\sim 8\text{–}15\text{ μm}$) suppresses unwanted neighbouring dye formation, boosting colour purity. Wider lateral diffusion within the same layer ($\sim 25\text{–}50\text{ μm}$) lets bright-side edges develop with less inhibition from the adjacent dark region, raising density right along the bright side of an edge and depressing it on the dark side (Mackie lines; a small area becomes denser as a whole, the Eberhard effect), which pushes film's mid-frequency MTF above 100%. At larger scales ($\sim 1\text{ mm}$), exhausted developer around dense areas acts as a natural highlight compressor (stand development).

### How Latent replicates it

#### Monotone PCHIP curves and analytical dye inversion

Film stock profiles store digitized H&D knots interpolated onto 512-point tables with monotone cubic Hermite splines (Fritsch–Butland slopes, `PCHIP1D` in [`FilmStock.swift`](Sources/FilmSimCore/FilmStock.swift)), which never overshoot the knots. Beyond the last knot the density stays constant. For Portra 400 that is 6.6 stops above middle grey, where the published curve ends while still rising, so its profile has no shoulder; its dye spectra are estimated from the datasheet's neutral and D-min curves. Manufacturer datasheets report *integral* Status M (negative) or Status A (slide) densities, which already include the secondary spectral absorptions of overlapping cyan, magenta, and yellow dyes. If those numbers were fed directly into an 81-band Beer–Lambert dye model, secondary absorptions would be counted twice. [`FilmStockLibrary.bakeAnalyticalHD`](Sources/FilmSimCore/FilmStock.swift) solves a 22-iteration active-set Newton system on CPU at stock load time to recover non-negative *analytical* dye concentrations $(c_C, c_M, c_Y)$ whose 81-band Status M/A re-measurement reproduces the datasheet curves within 0.002 D (about $10^{-7}$ D where no dye is held at its limit).

#### Power-law reciprocity failure

[`FilmMacro.metal`](Sources/FilmSimCore/Shaders/FilmMacro.metal) (`applyReciprocity`) reads shutter speed from RAW EXIF (or `--shutter`) and lowers each pixel's $\log_{10} E$ by a power law in time in the spirit of Schwarzschild (1900), with an added term that makes shadows lose more than highlights. For a shutter time $t$ longer than the onset $t_0$:

$$\Delta_c = \frac{p_c}{2}\left(\xi_c + \sqrt{\xi_c^2 + 0.04}\right) \min\left(1, \frac{\log_{10}(t / t_0)}{\log_{10} 2}\right), \qquad \xi_c = \log_{10}\frac{t}{t_0} - \alpha \log_{10} E_c$$

Here $E_c$ is relative to middle grey and its logarithm is limited to $\pm 2.5$. Without the $\alpha$ term and the smoothing, this is an effective exposure proportional to $t^{1 - p}$.

The onsets and slopes are set so that a grey card needs the extra exposure Kodak's data sheets list:

| Film | $t_0$ | $p_{RGB}$ | $\alpha$ | Data sheet | Model, at the same times |
|---|---|---|---|---|---|
| Tri-X 400 | 0.1 s | 0.335 | 0.35 | +1, +2, +3 stops at 1, 10, 100 s | +1.01, +2.00, +2.99 |
| Vision3 500T | 1 s | 0.332, 0.214, 0.214 | 0.35 | +1 stop with a CC10R filter at 10 s | red +1.00, green and blue +0.67 |
| Ektachrome E100 | 10 s | 0.0945, 0, 0 | 0.30 | CC10R filter at 120 s | red +0.33, green and blue 0 |
| Portra 400 | 1 s | as 500T | 0.35 | nothing up to 1 s, "make tests" beyond | 0 up to 1 s |

A CC10R filter holds green and blue light back by 0.10 D (1/3 stop), so the red layer is the one that loses most. Liminal 640T uses the values of 500T, and any other stock without its own values uses those of the Kodak film of its kind. Beyond the last listed time the same line is extended, and $\alpha$ is an estimate.

Very short exposures get a loss of the same form, with highlights losing more: from 1/1000 s for Tri-X (+1/2 stop at 1/10,000 s and +1 stop at 1/100,000 s, as listed), and from 1/10,000 s for colour film, where the slopes of 0.04 to 0.07 are estimates.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/methodology/reciprocity_failure_dark.webp">
    <img src="docs/images/methodology/reciprocity_failure_light.webp" alt="Animated power-law reciprocity failure from 1/125 s to 60 s: a grey wedge turning darker and more cyan, and the exposure each layer loses" width="840">
  </picture>
</p>

#### Empirical push/pull fit

[`FilmStockLibrary.applyPushPullKinetics`](Sources/FilmSimCore/FilmStock.swift) interpolates multi-development-time datasheet curves when a stock supplies them. No bundled stock does, so it applies an empirical fit whose contrast factor $g$ is a straight line in the push $s$ (in stops):

$$g = 1 + k s, \qquad D_0 = D_{\text{normal}}(\log_{10} E + v s), \qquad D = \frac{g D_0}{1 + 0.45 (g - 1) D_0 / D_{\text{span}}}$$

with $k = 0.14$ and $v = 0.22$ for colour negative ($k = 0.18$ for black-and-white), where $D_{\text{span}} = D_{\mathrm{max}} - D_{\mathrm{min}}$. A pull is plain $D = g D_0$. Slides use $k = 0.12$, $v = 0.28$ and $D = D_{\text{span}} (D_0 / D_{\text{span}})^g$, times $1 - 0.035 s$ when pushed.

The development time ratio $\tau = 1.35^s$ drives the rest: `resolveGrainParams` scales crystal cloud radii by $\tau^{0.28}$ and RMS grain by $\tau^{0.22}$, and pushed negatives gain a fog $F$ of about $0.018 (\tau - 1)$ ($0.025$ for black-and-white). It is added as $F (1 - D / D_{\text{grey}})^2$ up to the density $D_{\text{grey}}$ of a grey card on normally developed film, and not above it: unexposed film gets all of it, and a grey card none. That shape is a choice. Scanner and enlarger timing remain anchored to the clear base and grey card of normal ($N = 0$) development, so the change in contrast and the lifted blacks are not cancelled out downstream.

#### 2-step damped fixed-point DIR and Eberhard solver

To preserve datasheet neutral tone curves on flat grey patches while still activating full inter-layer saturation and edge acutance, [`FilmStockLibrary.bakeDIRPrecompensatedHD`](Sources/FilmSimCore/FilmStock.swift) shifts the H&D knots by the steady-state neutral inhibition $M_{\text{DIR}} d_{\text{neutral}}$. On GPU, `hd_initial_density` evaluates a first density $d_0$ from the datasheet curve, which already includes neutral inhibition, followed by two iterations of `hd_dir_develop` (damping $\omega = 1.0$, then $\omega = 0.75$):

$$\log_{10} E_{\text{eff}} = \log_{10} E - M_{\text{inter}} (D * G_{\sigma_{\text{inter}}}) - \mathrm{diag}(M_{\text{intra}}) (D * G_{\sigma_{\text{intra}}}) - 0.45 \alpha_{\text{exh}} \max\left(D * G_{1.2\text{ mm}} - D_{\text{mid}}, 0\right)$$

The last term, developer exhaustion, is off unless `--exhaustion` is set. Inter-layer diffusion ($\sigma_{\text{inter}} \approx 8\text{–}12\text{ μm}$ in the colour stocks) and wider intra-layer Eberhard diffusion ($\sigma_{\text{intra}} \approx 28\text{–}42\text{ μm}$) have separate radii, so colour correction and edge overshoot can be set apart; both are estimates. On E-6 reversal stocks, the inhibition source is replaced by first-developer silver $(D_{\mathrm{max}} - D_{\text{dye}})$, since that is where E-6 interimage effects arise.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/methodology/sensitometry_dir_dark.png">
    <img src="docs/images/methodology/sensitometry_dir_light.png" alt="Portra 400 and Ektachrome E100 H&D curves, the empirical push fit, and the DIR edge effect (Mackie lines) in Liminal 640T" width="840">
  </picture>
</p>

## 4. Microscopic silver-halide crystal fields and grain

### What happens in physical film

Film grain comes from the discrete silver-halide crystals suspended in the emulsion. Each colour layer is coated as a blend of fast (large, high-sensitivity), mid, and slow (small, low-sensitivity) crystal populations. A crystal becomes developable only after absorbing at least ~4 photons within a brief window to form a stable $\text{Ag}_4^0$ latent speck.

In shadows, only the sparse, coarse fast grains cross threshold. Through midtones, fast and mid crystals fire together, and in dense areas many fine slow crystals fill in the gaps while overlapping dye clouds compete for a finite local supply of dye-forming coupler molecules. In modern colour negative film the RMS granularity therefore peaks at low density, just above the toe, and falls from there: Kodak's curves for Vision3 500T do. In black-and-white emulsions, there is no coupler pool and no bleaching step: the developed opaque metallic silver filaments stay directly in the gelatin, and granularity keeps rising with density.

### How Latent replicates it

#### Zero-DRAM deterministic crystal fields

A full 35mm frame ($36 \times 24\text{ mm} = 8.64 \times 10^8\text{ μm}^2$) of Portra 400 contains roughly 43 billion crystals across its three channels and nine sublayers, far too large to store in memory. Instead, [`CrystalCommon.metal`](Sources/FilmSimCore/Shaders/CrystalCommon.metal) and [`SilverHalide.metal`](Sources/FilmSimCore/Shaders/SilverHalide.metal) (`crystal_tiled_develop`) partition physical film coordinates (in microns) into small hash cells seeded by a stateless 32-bit PCG hash (`seedCell(cx, cy, sublayer, channel, globalSeed)`). Each `16 × 16` pixel threadgroup cooperatively generates only the crystals overlapping its physical footprint inside 12 KB of threadgroup SRAM (a `32 × 32` sub-pixel grid, 2×2 sub-pixels per output pixel; fast mode and Micro-DIR add a border, up to 17 KB) and discards them once the tile finishes. Zero persistent crystal DRAM is allocated, and one seed always gives the same crystals, whatever the picture or magnification.

#### 4-photon Poisson sublayer calibration

[`FilmStockLibrary.bakeSublayerProbLUT`](Sources/FilmSimCore/FilmStock.swift) precomputes a 256-entry lookup table mapping normalized macro net density $q = D_{\text{macro}} / (D_{\mathrm{max}} - D_{\mathrm{min}}) \in [0, 1]$ to sublayer development probabilities $(p_{\text{fast}}, p_{\text{mid}}, p_{\text{slow}})$ under a 4-photon Poisson threshold:

$$p_s(\mu) = P\left(\text{Poisson}(\mu a_s) \ge 4\right) = 1 - e^{-\mu a_s}\left(1 + \mu a_s + \frac{(\mu a_s)^2}{2} + \frac{(\mu a_s)^3}{6}\right)$$

Monotone bisection solves for the latent exposure parameter $\mu$ at each $q$ such that $\sum_{s} w_s p_s(\mu) = q$. For E-6 reversal stocks, the first developer turns the exposed crystals into silver, and the rest, $p_{\text{dye}, s}(q) = 1 - p_s(1 - q)$, form positive dye clouds.

#### How strong the grain is

The crystal counts of the Kodak stocks are fitted so that a render, read through a round 48 µm aperture at a net density of about 1, has the RMS granularity (1000 times the standard deviation of density) of Kodak's data sheet:

| Stock | Kodak | Latent (crystal mode) |
|---|---|---|
| Tri-X 400 | 17 | 16.7 |
| Vision3 500T, Status M red / green / blue | about 6 / 7.5 / 20, read off the graph | 5.9 / 7.5 / 19.3 |
| Ektachrome E100, visual density of the slide | 8 | 8.1 |

Kodak publishes no RMS figure for Portra 400, and Liminal 640T is an invented film, so neither is fitted. Only this one density is fitted. In the model granularity rises with density all the way, because crystal sites are Poisson-scattered and the coupler pool saturates too weakly to offset that. For black-and-white film that is the right direction. For colour negative film it is not: 500T comes out too smooth in the low densities and too grainy in the high ones.

#### Polymorphism, dye clouds, and coupler-pool saturation

Each micro-cell draws its crystal site count from a Poisson distribution ($\lambda_{\text{cell}} = n_s \cdot \text{cellSize}^2$). Each crystal passing $u_{\text{dev}} < p_s$ receives an approximately log-normal area multiplier (mean 0.997 to 0.999), then deposits density into the `32 × 32` SRAM grid:

- **Colour stocks** deposit truncated exponential dye clouds, $w(r) = \exp(-r / k)$ for $r \le 2.4k$ ($2.6k$ in the microscopes), followed by local finite coupler-pool saturation:

  $$D_{\text{sub}} = C_{\text{pool}}\left(1 - e^{-D_{\text{demand}} / C_{\text{pool}}}\right)$$

  Because concave saturation introduces Jensen's-inequality density sag on coarse stocks, `couplerComp` applies a 2nd-order cumulant pre-compensation solving $u - \frac{1}{2}\eta u^2 = -\ln(1 - m / C_{\text{pool}})$ where $\eta = e^{\sigma_{\text{size}}^2} / N_{\text{eff}}$ is the compound Poisson relative variance.
- **Black-and-white stocks** deposit soft, partly transparent silver disks ($r \le 1.35 r_c$) whose densities add, with no coupler pool ($C_{\text{pool}} = 0$).
- **Micro-DIR suppression** (`--micro-dir`, colour stocks only) is a smoothing step, not a published model. It blends only the high-frequency grain residual ($D_{\text{sub}} - D_{\text{macro}}$) across a 3×3 sub-pixel neighbourhood in SRAM, reducing perceived graininess without softening underlying macro edges.

Finally, each output pixel averages its $2 \times 2$ sub-pixels in physical transmittance space, $D_{\text{eff}} = -\log_{10}\left(\frac{1}{4}\sum 10^{-D_{\text{sub}}}\right)$, matching how a real scanner or enlarger aperture integrates light over sub-pixel crystal structure.

#### Grain leaves brightness and colour alone

Scanners, prints and slides turn density into light along a curve, so the average of a noisy area is not the light of its average density. A scan of coarse grain would come out too bright, by a quarter of a stop for Tri-X at 42 megapixels, and one coarse layer would tint the picture. The noise is known in advance, so [`GrainTone.swift`](Sources/FilmSimCore/GrainTone.swift) corrects for it before the readout:

1. It develops a small step wedge, 17 even densities, with the same grain kernel, film and pixel size as the picture, and takes the spread of the pixel densities in each layer.
2. It runs the actual readout on those spreads and solves for the shift $\delta(D_{\text{macro}})$ of each layer's density at which the average light equals that of the film without grain. All layers are solved together, because each channel sees a little of every dye.
3. The readout adds $\delta$ to the density of each pixel, looked up from the density before grain.

The shift depends on the film, pixel size, grain settings and readout, never on the rendered picture, and it is the same for all pixels of the same macro density, so the grain keeps its strength. Even greys stay within 0.03 stops of the film without grain in scans, and within 0.05 in prints, negatives and slides. The microscopes show the crystals without this shift.

#### Fast mode, full crystal mode, and unified microscopes

`--grain-mode crystal` evaluates every individual crystal. Where sub-pixels are too coarse to show a cloud's shape, its density is spread over a square with the cloud's own second moment, so the grain is as strong as in the microscope averaged to the same pixels. `--grain-mode fast` replaces per-crystal loops in dense cells with a variance-matched Binomial draw distributed by exact 2D box-overlap area weights plus an in-SRAM 3×3 or 5×5 dye-cloud filter. It draws different crystals from crystal mode, with similar statistics. Because [`crystal_microscope`](Sources/FilmSimCore/Shaders/SilverHalide.metal) (2D sub-micron crop) and [`Microscope3D.metal`](Sources/FilmSimCore/Shaders/Microscope3D.metal) (instanced 3D crystals and volumetric dye billboards) include the same `CrystalCommon.metal` spatial hash, inspecting a 0.15 mm patch shows the same crystals as a full-frame render in crystal mode.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/methodology/crystal_development_dark.webp">
    <img src="docs/images/methodology/crystal_development_light.webp" alt="Animated 22-micron patch of one Liminal 640T layer, its crystals turning into dye clouds coloured by sublayer, with the matching 4-photon Poisson probabilities" width="840">
  </picture>
</p>

Below is a full-frame render, 100% crop, and 0.15 mm Grain Microscope views comparing colour dye clouds (Liminal 640T) against the model's silver disks (Tri-X 400), which look light on dark because the view shows the positive:

![Crystal grain at full frame, 100% crop, and under the Grain Microscope](docs/images/spread_grain.jpg)

In the native app, the live 3D Emulsion Cutaway renders the same PCG32 crystal sites in each stock's crystal habit (tabular T-grains with a hash-picked mix of hexagonal, triangular and truncated-triangle plates for colour stocks; cubic grains for conventional B&W like Tri-X, overridable per stock with `grainHabit`), with tabular plates lying nearly parallel to the film (median tilt about 17°), volumetric dye clouds, translucent gelatin and Carey Lea filter slabs, and animated TIR halation rays:

![Latent 3D Emulsion Cutaway showing Liminal 640T layers, crystals, dye clouds, and halation bounce rays](docs/images/methodology/emulsion_cutaway_3d.jpg)

## 5. Spectral readout: scanning, optical printing, and projection

### What happens in physical film

A developed colour negative looks orange because real cyan and magenta chromogenic dyes absorb unwanted blue and green light in addition to their primary bands. To cancel those cross-absorptions when optically printed, manufacturers colour some of the unused couplers themselves: one for the magenta dye is yellowish, one for the cyan dye reddish. Wherever dye forms, the mask disappears roughly in proportion, leaving a nearly uniform orange cast across the entire negative that an enlarger or scanner can divide out.

From the same physical negative, the final image depends heavily on how light reads it:

- **Densitometric film scanning** shines a calibrated light source through the negative onto a sensor with set red, green, and blue responses (such as ISO 5-3 Status M or SMPTE's Academy Printing Density), divides out the clear orange-mask base, and inverts the density back into scene-referred linear light.
- **Optical cinema printing** (e.g., Kodak Vision 2383) shines tungsten light, split into red, green, and blue beams that are each set by a light valve, through the negative onto a second positive film stock, which contributes its own spectral sensitivity, steep S-curve H&D response, and projection dyes.
- **Reflective RA-4 paper printing** (e.g., Kodak Endura) exposes reflective photographic paper coated with CMY dyes over a diffuse white base. Viewing light reflects off the glossy gelatin surface ($r_1 \approx 0.044$ at normal incidence), passes *down* through the dyes, diffuses off the white paper base $R_g(\lambda)$, and passes *up* through the dyes a second time; roughly 60% of the upward diffuse light reflects back down at the gelatin–air interface (57% lies past the critical angle at $n = 1.53$) for additional dye-absorbing passes (Williams & Clapper 1953). That adds density and raises contrast most in the highlights.
- **E-6 slide viewing** bypasses negative inversion entirely: the positive transparency is illuminated on a D50 (5000 K) light table or projected onto a screen.

### How Latent replicates it

Every readout mode in [`FilmMacro.metal`](Sources/FilmSimCore/Shaders/FilmMacro.metal) (`readout_spectral`) starts by evaluating the negative's 81-band Beer–Lambert spectral transmittance using `negBaseDye` premultiplied by $\log_2(10)$ so $10^{-D}$ executes as a single GPU `exp2` instruction:

$$D_{\text{neg}}(\lambda_i) = D_{\text{base}}(\lambda_i) + c_C D_C(\lambda_i) + c_M D_M(\lambda_i) + c_Y D_Y(\lambda_i), \qquad T_{\text{neg}}(\lambda_i) = 10^{-\max(D_{\text{neg}}(\lambda_i), 0)}$$

For black-and-white negatives illuminated by a directional condenser enlarger or scanner (`--callier`), metallic silver scatters light out of the optical beam and raises effective density (the Callier effect). The effect is strongest at low densities, which are made of the largest, most sensitive grains. Latent uses

$$D_{\text{eff}} = D\left(1 + s \frac{1.1}{1 + 0.75 D}\right)$$

where $s \in [0, 1]$ smoothly interpolates between diffuser ($s = 0$) and condenser ($s = 1$) illumination while keeping mid-grey exposure anchored. The numbers are fitted to Streiffert's (1947) curve for a fast camera negative, Super-XX developed to a gamma of 0.65 (his fig. 3), after subtracting the film base as he does in figs. 8 and 9: at net densities of 0.2, 0.6 and 1.3 the factor is 1.96, 1.76 and 1.56, against 1.96, 1.77 and 1.59 measured. He measured no higher densities.

From $T_{\text{neg}}(\lambda)$, [`FilmPipeline.swift`](Sources/FilmSimCore/FilmPipeline.swift) and `readout_spectral` branch into four physical readout paths:

1. **Virtual scanner (`--readout scanner`, optional `.cube` LUT):** Integrates $T_{\text{neg}}(\lambda)$ against ISO 5-3 Status M (`status_m`), SMPTE ST 2065-2 Academy Printing Density (`apd` / `adx16`), or Gaussian RGB filter responses, divides by unexposed base transmittance $T_{\text{base}}$ (removing the orange mask physically), and computes the density in that response above calibrated mid-grey:

   $$\Delta D_c = -\log_{10}\left(\frac{\sum_i W_c(\lambda_i) T_{\text{neg}}(\lambda_i)}{T_{\text{base}, c}}\right) - D_{\text{mid}, c}$$

   In `adx16` mode, $\Delta D$ passes through the channel scales (1.00, 0.92, 0.95) and the channel-dependent to channel-independent (CDD→CID) matrix of the Academy's ADX-to-ACES transform. Converting $\Delta D_c / \gamma_{\text{eff}, c}$ back to linear light, where $\gamma_{\text{eff}, c}$ is the stock's own slope within a stop of mid-grey, yields a neutral densitometric scan $x$. Below 0.85 it is left alone; above, a hyperbolic shoulder $y = 0.85 + 0.15 \cdot \frac{x - 0.85}{x - 0.7}$ continues with the same slope and approaches 1.0 without reaching it. Nothing in the scan is brighter than 1.0, so a 16-bit file holds the same highlights as the screen: Portra 400 grey at +3, +4 and +6 EV scans to 0.970, 0.990 and 0.998. The shoulder works on each channel separately, so very bright saturated colours move towards white. The Cineon and ADX10 LUT inputs are taken from density, before this shoulder. When a 3D `.cube` LUT is attached (`lut:<id>`), Latent encodes the scan into sRGB, Kodak Cineon 10-bit Log, SMPTE ADX10, or linear space before sampling the 3D texture at texel centres.

2. **Optical enlarger print (`--readout print2383`, `--readout print_ra4`, or custom `.latentpaper`):** Multiplies $T_{\text{neg}}(\lambda)$ by the paper's 3200 K enlarger lamp and paper spectral sensitivities, balanced automatically by one gain per channel (`enlargerBalance`) so a mid-grey negative maps to the paper's neutral `midGrayLogE`. When `--enlarger-mtf` or `--enlarger-flare` is active, a split pass (`enlarger_expose_paper` → `readout_print_from_irradiance`) applies enlarger lens blur and wide veiling flare in fp16-centred irradiance units before evaluating the paper's analytical H&D curves (solved in Status A, through the reflection formula below for reflective papers).
   - **Transmissive print (Kodak 2383):** Evaluates single-pass transmittance $10^{-D_p(\lambda)}$ against the viewing illuminant and CIE 1931 2° colour matching functions.
   - **Reflective print (RA-4 Endura):** Solves the bare diffuse base reflectance $R_g(\lambda)$ from the paper's `baseDensity` and evaluates a Clapper–Yule-type internal reflection formula for a fully inked surface ($r_1 = 0.044$, $r_2 = 0.600$, $r_{\text{spec}} = r_1 f_{\text{spec}}$, with $f_{\text{spec}} = 0$ unless the paper sets it):

     $$R(\lambda) = r_{\text{spec}} + \frac{(1 - r_1)(1 - r_2) R_g(\lambda) 10^{-2 D_p(\lambda)}}{1 - r_2 R_g(\lambda) 10^{-2 D_p(\lambda)}}$$

     Every pass through the dyes counts as $D_p$, whatever its angle, and $r_2$ is a constant. Williams & Clapper's fuller model integrates over the angles.

   Viewing XYZ tristimulus values are normalized to paper white ($Y = 1.0$) and chromatically adapted from the viewing illuminant to D65 using the linearised 3×3 Bradford transform (ICC.1 Annex E) before converting to the working colour space (`srgb`, `p3`, or `rec2020`).

3. **E-6 reversal projection:** Integrates $10^{-D_{\text{slide}}(\lambda)}$ directly against a D50 (5000 K) viewing light table (overridable via `--view-wb`), normalizes to clear transparency base white, and adapts via Bradford CAT to D65. The Contrast setting then raises $x / 0.18$ to that power, which moves clear film from 1.0 to $w = 0.18 \cdot (1 / 0.18)^{\text{contrast}}$. When $w > 1$, the brightest channel $m$ of a pixel rolls off above 0.5 as $0.5 + \frac{t}{1 + t (2 - 1 / (w - 0.5))}$ with $t = m - 0.5$, which brings clear film back to exactly 1.0, and the other channels are scaled along with it to keep the hue.

   Bright saturated colours of slides and prints can lie outside the working colour space, with one channel up to about 1.1. They are darkened slightly, all channels alike: that channel may use 80% of the room between the pixel's luminance and 1.0, and above that a hyperbola approaches 1.0. Greys are not changed, and no readout exceeds 1.0.

4. **Physical uninverted negative (`--readout negative`):** Integrates $T_{\text{neg}}(\lambda)$ directly against a D65 light table, showing the raw orange-masked negative as it appears on a lightbox.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/methodology/spectral_readout_dark.png">
    <img src="docs/images/methodology/spectral_readout_light.png" alt="Portra 400 orange mask, estimated dye spectra, Status M and APD filters, and a schematic of the Clapper–Yule-type internal reflection in RA-4 paper" width="840">
  </picture>
</p>

Reading the exact same Portra 400 negative through three physical readouts shows how much of "the film look" comes from the printing medium rather than the negative alone:

![Scanner vs Vision 2383 vs RA-4 Endura](docs/images/spread_print.jpg)

Running one daylight RAW through three different chemistries (C-41 colour negative, E-6 positive reversal slide, and metallic-silver B&W negative) shows how each film architecture responds to the same scene radiance:

![Digital RAW vs Portra 400, Ektachrome E100 and Tri-X 400](docs/images/spread_stocks.jpg)

## Approximations and limits

- **Estimated numbers.** Halation strengths, scatter radii, and DIR strengths and radii are estimates per stock, not measurements.
- **Halo size.** It follows the base of the 35 mm film whatever format is chosen, although sheet film has a thicker base. The refractive index is that of acetate for every stock, but Portra 400 now has a polyester base.
- **Chief-ray tilt.** The strength of the mirror reflection depends on the stock's scatter weights, which are estimates.
- **Reciprocity.** The constants meet Kodak's advice at the listed times. Beyond them, and for Portra 400 beyond 1 s, the loss is extrapolated.
- **Push processing.** One fit per kind of film; contrast, speed, fog and the 3.5% of highest density a slide loses per stop are estimates.
- **Callier effect.** One film's curve, read off a printed graph, stands for all black-and-white stocks. In reality the factor depends on grain size and development.
- **RA-4 paper.** The constant-path formula makes print colours slightly too clean.
- **Neutral scan.** Dividing each channel by the stock's own slope removes most of its contrast and colour crossover.
- **ADX16.** Only the channel scales and the matrix are applied, so this is not a full ACES ADX decode.
- **Slides.** They bypass the scanner response, and `.cube` LUTs get sRGB input even when Cineon or ADX10 is chosen.
- **Grain.** It is fitted at one density and rises with density in every stock. All photos share one crystal pattern unless the seed is changed.
- **Highlights.** `gpu-bayer` works on 2×2 Bayer sensors only; other files fall back to `reconstruct` without a message.
- **Colours and exposure.** Colours outside Rec.2020 are clipped to it, and the DNG BaselineExposure tag is ignored except in floating-point DNGs.

## Summary of pipeline stages and implementation

| Stage | Physical phenomenon | Latent implementation | Primary files |
| :--- | :--- | :--- | :--- |
| **Input & HDR** | Scene radiance & highlight headroom | Linear LibRaw decode, Malvar–He–Cutler + opponent-ratio GPU Bayer HDR, bracket merge | [`RawLoader.swift`](Sources/FilmSimCore/RawLoader.swift), [`BayerHDR.metal`](Sources/FilmSimCore/Shaders/BayerHDR.metal) |
| **Spectral exposure** | Continuous light, filters, 3-layer sensitivity, Carey Lea filter | 81-band Jakob–Hanika `rgb2spec` (Rec.2020), Planckian / CIE D / CIE 15 lamps, Wratten mired filters | [`Spectral.swift`](Sources/FilmSimCore/Spectral.swift), [`FilmMacro.metal`](Sources/FilmSimCore/Shaders/FilmMacro.metal) |
| **Emulsion optics** | Depth-dependent MTF turbidity & base TIR halation | Per-channel Gaussian core + flare blur; 3-pass in-SRAM 2D Metal FFT with Fresnel-TIR PSF | [`FilmPipeline.swift`](Sources/FilmSimCore/FilmPipeline.swift), [`HalationFFT.metal`](Sources/FilmSimCore/Shaders/HalationFFT.metal) |
| **Development** | H&D curve, reciprocity, push/pull, DIR & Eberhard edges | Active-set analytical PCHIP H&D, pixel-wise power-law reciprocity failure, empirical push/pull fit, 2-step damped DIR + intra-layer edge effect + optional developer exhaustion | [`FilmStock.swift`](Sources/FilmSimCore/FilmStock.swift), [`FilmMacro.metal`](Sources/FilmSimCore/Shaders/FilmMacro.metal) |
| **Grain structure** | Sublayer silver-halide crystals, dye clouds & silver clumps | Stateless PCG32 cells in 12–17 KB SRAM/tile, 4-photon Poisson sublayer LUT, log-normal polymorphism, exponential dye clouds + Jensen-compensated coupler pool, soft B&W disks, micro-DIR | [`CrystalCommon.metal`](Sources/FilmSimCore/Shaders/CrystalCommon.metal), [`SilverHalide.metal`](Sources/FilmSimCore/Shaders/SilverHalide.metal), [`Microscope3D.metal`](Sources/FilmSimCore/Shaders/Microscope3D.metal) |
| **Optical readout** | Orange mask removal, scanning, optical printing, slide viewing | 81-band Beer–Lambert transmission, Status M / APD / ADX16, Callier factor, highlight roll-off, enlarger MTF/flare, Clapper–Yule-type RA-4 reflection, linearised Bradford CAT | [`FilmPipeline.swift`](Sources/FilmSimCore/FilmPipeline.swift), [`FilmMacro.metal`](Sources/FilmSimCore/Shaders/FilmMacro.metal) |

## References

- **Spectral upsampling:** W. Jakob & J. Hanika, *"A Low-Dimensional Function Space for Efficient Spectral Upsampling"*, Computer Graphics Forum 38(2), 2019, doi:10.1111/cgf.13626.
- **Colorimetry & illuminants:** CIE 15:2018 (*Colorimetry*); D. B. Judd, D. L. MacAdam & G. Wyszecki, *"Spectral Distribution of Typical Daylight as a Function of Correlated Color Temperature"*, JOSA 54(8), 1964; ICC.1:2010, Annex E (linearised Bradford transform).
- **RAW demosaicing:** H. S. Malvar, L. He & R. Cutler, *"High-Quality Linear Interpolation for Demosaicing of Bayer-Patterned Color Images"*, IEEE ICASSP 2004.
- **Emulsion turbidity & halation:** C. E. K. Mees, *The Fundamentals of Photography*, ch. XI "Halation"; Eastman Kodak, talking points on its anti-halation undercoat (AHU), which replaces remjet. Inspiration only: H. Frieser, *"Spread Function and Contrast Transfer Function of Photographic Layers"*, Photographic Science and Engineering 4(6), 1960; J. J. DePalma & J. Gasper, *"Determining the Optical Properties of Photographic Emulsions by the Monte Carlo Method"*, Photographic Science and Engineering 16(3), 1972.
- **Sensitometry & development:** T. H. James (ed.), *The Theory of the Photographic Process*, 4th ed., Macmillan, 1977 (general background); F. N. Fritsch & J. Butland, *"A Method for Constructing Local Monotone Piecewise Cubic Interpolants"*, SIAM J. Sci. Stat. Comput. 5(2), 1984, doi:10.1137/0905021; K. Schwarzschild, *"On the Deviations from the Law of Reciprocity for Bromide of Silver Gelatine"*, Astrophysical Journal 11, 1900, doi:10.1086/140669.
- **Dye clouds (background, not the source of the profile used here):** J. R. Jarvis, *"Modelling the Image Quality of Colour Negative Films with Extended Dye Cloud Diffusion"*, Imaging Science Journal 45(1), 1997, doi:10.1080/13682199.1997.11736363.
- **Kodak data sheets (reciprocity, granularity):** E-4050 (Portra 400), H-1-5219t (Vision3 500T), F-4017 (Tri-X 400), E-4000 (Ektachrome E100).
- **Densitometry:** ISO 5-3:2009 (*Photography and graphic technology — Density measurements — Part 3: Spectral conditions*, Status M & Status A); SMPTE ST 2065-2:2020 (*Academy Printing Density*); SMPTE ST 2065-3:2012 (*Academy Density Exchange Encoding*, ADX10); Academy of Motion Picture Arts and Sciences, *ADX16 to ACES* transform, aces-dev v1.3 (CDD→CID matrix); J. G. Streiffert, *"Callier Q of Various Motion Picture Emulsions"*, J. SMPE 49(6), 1947.
- **Reflective prints:** F. R. Clapper & J. A. C. Yule, *"The Effect of Multiple Internal Reflections on the Densities of Half-tone Prints on Paper"*, JOSA 43(7), 1953, doi:10.1364/JOSA.43.000600; F. C. Williams & F. R. Clapper, *"Multiple Internal Reflections in Photographic Color Prints"*, JOSA 43(7), 1953, doi:10.1364/JOSA.43.000595; M. Hébert & R. D. Hersch, *"Classical Print Reflection Models: A Radiometric Approach"*, J. Imaging Sci. Technol. 48(4), 2004.
