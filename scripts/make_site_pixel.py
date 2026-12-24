#!/usr/bin/env python3
"""Follow one pixel of the website's clock tower photo through the engine's calculations.

    swift build -c release
    python3 scripts/make_site_pixel.py <DSC02594.ARW> <website folder> <work folder> [--search]

Writes data/pixel.json, img/patch-out.png and img/patch-mid.webp into the website folder, and compares the result with
filmsim-cli's own renders (crosscheck.log in the work folder). The CLI renders are cached in the work folder: use a new
one after an engine change. --search prints candidate pixels and stops.
Requires Python 3 with NumPy, SciPy, Pillow and tifffile.

The formulas are ports of FilmPipeline.swift, FilmStock.swift and the Metal shaders; the JSON numbers come from these
ports, the CLI only supplies the linear input (passthrough) and the check. The working space is sRGB, as for the photo
on the site (make_site_images.py).
"""
import json
import math
import subprocess
import sys
from pathlib import Path

import numpy as np
import tifffile
from PIL import Image
from scipy.interpolate import PchipInterpolator
from scipy.ndimage import convolve1d, map_coordinates, uniform_filter
from scipy.signal import fftconvolve

if len(sys.argv) < 4:
    sys.exit(__doc__)
ROOT = Path(__file__).resolve().parent.parent
RAW, OUT, SCRATCH = (Path(a).resolve() for a in sys.argv[1:4])
import make_methodology_figures as mf  # noqa: E402
from make_site_images import crop_box, FRAMES  # noqa: E402

LOG = SCRATCH / "crosscheck.log"
CLI = ROOT / ".build/release/filmsim-cli"
EV, SHUTTER = 1.3, 1 / 100  # --ev of the frame; EXIF shutter (inside the range without reciprocity failure)
GAUGE_MM, SEED = 36.0, 42
HALF = 768  # half size of the simulated crop: the halo reaches 392 px, DIR about 60 more
# Full-frame pixel (column, row), chosen with --search: on a thin dark bar of the left dial's tracery, lit warmly by
# its own colour and a little more by the halo of the bright glass around it (red halo share 0.56), even over 3 x 3 px.
# The flat stone outside the dial does not qualify: there the halo is about 0.9 of the red exposure.
PIXEL = (2361, 4298)
PATCH_UM = 18.0

stock = json.loads((ROOT / "Sources/FilmSimCore/Profiles/liminal_640t.json").read_text())
optics, grain, dirc = stock["optics"], stock["grain"], stock["dirCouplers"]
MID = stock["midGrayLogE"]
table = lambda name: mf.load_swift_array(name)


def render(name, *flags):
    """A cached full-frame filmsim-cli render as linear float32 (H, W, 4)."""
    path = SCRATCH / f"{name}.tif"
    if not path.exists():
        space = () if "--space" in flags else ("--space", "srgb")
        subprocess.run([CLI, "render", RAW, "-o", path, "--format", "tiff32", "--highlights", "gpu-bayer", "--ev", str(EV),
                        "--grain-mode", "none", "--addons-dir", ROOT / "Packs/KodakStarterPack", *space, *flags], check=True)
    return tifffile.memmap(path, mode="r")


# ---------------------------------------------------------------- stock preparation (FilmStock.swift, Spectral.swift)
cie_x, cie_y, cie_z = table("cieX"), table("cieY"), table("cieZ")
light = mf.planckian_spd(stock["balancedKelvin"], cie_y)  # scene light = the stock's balance, 3200 K
sens = np.array(stock["sensitivity"])
d_cl = 2.5 / (1 + np.exp((mf.WL - 492) / 11))
yellow = 10.0 ** -d_cl
t_base = mf.carey_lea_base_trans()  # yellow filter times the depth term
cal = 1 / (0.18 * light * sens).sum(1)
halo_str = np.array(optics["halationStrength"])
base_gain = halo_str * (0.18 * light * sens).sum(1) / (0.18 * light * sens * t_base).sum(1)
weighted = light * sens * cal[:, None]  # sum(R * weighted) = E
base_weighted = light * sens * t_base * (cal * base_gain)[:, None]
rgb2spec = mf.load_rgb2spec_rec2020()
to2020 = (table("xyzToRec2020").reshape(3, 3) @ table("srgbToXYZ").reshape(3, 3))

base_d = np.array(stock["baseDensity"])
dye_d = np.array(stock["dyeDensity"])
status_m = np.array([table(f"statusM{c}") for c in ("Red", "Green", "Blue")])
hd_data = [PchipInterpolator(stock["hdLogE"][c], stock["hdDensity"][c]) for c in range(3)]


class HD:
    """BakedHDTable: 3 x 512 samples, linear lookup."""

    def __init__(self, xs, ys, dmin=None):
        lo, hi = min(x[0] for x in xs), max(x[-1] for x in xs)
        self.x = np.linspace(lo, hi, 512)
        self.v = np.array([PchipInterpolator(xs[c], ys[c])(np.clip(self.x, xs[c][0], xs[c][-1])) for c in range(3)])
        self.dmin = np.array([min(y) for y in ys]) if dmin is None else dmin

    def __call__(self, c, log_e):
        return np.interp(log_e, self.x, self.v[c])


def bake_analytical(raw):
    """FilmStockLibrary.bakeAnalyticalHD: dye amounts whose Status M re-measurement gives the datasheet's net densities."""
    s0 = status_m @ 10.0 ** -np.maximum(base_d, 0)
    out, prev = np.zeros((3, 512)), np.zeros(3)
    for i in range(512):
        net = np.maximum(raw.v[:, i] - raw.dmin, 0)
        if net.max() < 1e-9:
            prev = np.zeros(3)
            continue
        target, c = -np.log10(s0) + net, prev.copy()
        for _ in range(22):
            d = base_d + c @ dye_d
            t = 10.0 ** -np.maximum(d, 0)
            s = np.maximum(status_m @ t, 1e-15)
            f = -np.log10(s) - target
            if np.abs(f).max() < 1e-8:
                break
            jac = (status_m * (t * (d > 0))) @ dye_d.T / s[:, None]
            step = np.linalg.solve(jac, f)
            free = ~((c <= 1e-12) & (step > 0))
            if not free.all():
                step = np.zeros(3)
                step[free] = np.linalg.solve(jac[np.ix_(free, free)], f[free])
            nxt = np.maximum(c - step, 0)
            done = np.abs(nxt - c).max() < 1e-9
            c = nxt
            if done:
                break
        prev = out[:, i] = np.maximum(c, prev)
    table_ = HD.__new__(HD)
    table_.x, table_.v, table_.dmin = raw.x, out, np.zeros(3)
    return table_


def precompensate(raw):
    """bakeDIRPrecompensatedHD: the curve shifted by the neutral inhibition."""
    matrix = np.array(dirc["matrix"], np.float32)
    xs, ys = [[], [], []], [[], [], []]
    for x in np.linspace(raw.x[0], raw.x[-1], 256, dtype=np.float32):
        d = np.array([raw(c, x) for c in range(3)], np.float32)
        for c in range(3):
            u = x - matrix[c] @ np.maximum(d - raw.dmin[c], 0)
            if not xs[c] or u > xs[c][-1] + 1e-5:
                xs[c].append(float(u))
                ys[c].append(float(d[c]))
    return HD(xs, ys, raw.dmin)


hd_raw = bake_analytical(HD(stock["hdLogE"], stock["hdDensity"]))
hd_pre = precompensate(hd_raw)
d_max = hd_raw.v.max(1)


def transmit(dyes):
    """Spectral transmittance of the negative, dyes[..., 3] -> [..., 81]."""
    return 10.0 ** -np.maximum(base_d + dyes @ dye_d, 0)


def status_density(dyes):
    return -np.log10(np.maximum(transmit(dyes) @ status_m.T / (transmit(np.zeros(3)) @ status_m.T), 1e-7))


mid_net = np.array([hd_raw(c, MID) for c in range(3)])
mid_dens = status_density(mid_net)
gamma = np.maximum((status_density(np.array([hd_raw(c, MID + 0.30103) for c in range(3)]))
                    - status_density(np.array([hd_raw(c, MID - 0.30103) for c in range(3)]))) / 0.60206, 0.25)


def scan(dyes):
    """Scanner readout: dye amounts -> linear positive."""
    x = 0.18 * 10.0 ** np.clip((status_density(dyes) - mid_dens) / gamma, -6, 4)
    over = np.maximum(x - 0.85, 0)
    return np.minimum(x, 0.85) + 0.15 * over / (over + 0.15)


view = table("cieD65")
cmf = view * np.array([cie_x, cie_y, cie_z])
xyz_to_srgb = table("xyzToSRGB").reshape(3, 3)


def negative(dyes):
    """Negative readout on a D65 light table (the Bradford adaptation D65 -> D65 is the identity)."""
    return np.maximum(transmit(dyes) @ cmf.T @ xyz_to_srgb.T, 0)


# ---------------------------------------------------------------- the macro passes on a crop (FilmMacro.metal)
def coefficients(rec):
    """Jakob-Hanika polynomial coefficients and max channel of rec2020[..., 3]."""
    m = rec.max(-1)
    face = np.where((rec[..., 0] >= rec[..., 1]) & (rec[..., 0] >= rec[..., 2]), 0,
                    np.where(rec[..., 1] >= rec[..., 2], 1, 2))
    n = rec / np.maximum(m, 1e-8)[..., None]
    fx = np.clip(np.where(face == 0, n[..., 1], n[..., 0]), 0, 1) * 31
    fy = np.clip(np.where(face == 2, n[..., 1], n[..., 2]), 0, 1) * 31
    x0, y0 = fx.astype(int), fy.astype(int)
    x1, y1 = np.minimum(x0 + 1, 31), np.minimum(y0 + 1, 31)
    tx, ty = (fx - x0)[..., None], (fy - y0)[..., None]
    lut = rgb2spec[..., :3]
    c = ((lut[face, y0, x0] * (1 - tx) + lut[face, y0, x1] * tx) * (1 - ty)
         + (lut[face, y1, x0] * (1 - tx) + lut[face, y1, x1] * tx) * ty)
    return c, m


def expose(rgb):
    """spectral_expose: working-space input -> (E, B) per layer, already split."""
    h, w = rgb.shape[:2]
    rec = np.maximum(rgb.reshape(-1, 3) @ to2020.T, 0)
    t = (np.arange(81) / 80).astype(np.float32)
    ws, wb = weighted.T.astype(np.float32), base_weighted.T.astype(np.float32)
    E, B = np.zeros((len(rec), 3)), np.zeros((len(rec), 3))
    for i in range(0, len(rec), 1 << 16):
        c, m = coefficients(rec[i:i + (1 << 16)])
        c = c.astype(np.float32)
        p = (c[:, :1] * t + c[:, 1:2]) * t + c[:, 2:]
        refl = (0.5 + 0.5 * p / np.sqrt(1 + p * p)) * (2 * m.astype(np.float32))[:, None]
        refl[m <= 1e-8] = 0
        E[i:i + len(m)], B[i:i + len(m)] = refl @ ws, refl @ wb
    share = E / np.maximum(E + B, 1e-20)
    return (E * share).reshape(h, w, 3), (B * share).reshape(h, w, 3)


def box(a, n):
    h, w = a.shape[0] // n, a.shape[1] // n
    return a[:h * n, :w * n].reshape(h, n, w, n, 3).mean((1, 3))


def gauss(a, sigmas):
    """Separable Gaussian with one radius, ceil(3 * max sigma), for all channels and clamped edges."""
    radius = math.ceil(3 * max(sigmas))
    out = np.empty_like(a)
    for c in range(3):
        k = np.exp(-np.arange(-radius, radius + 1) ** 2 / (2 * sigmas[c] ** 2))
        k /= k.sum()
        out[..., c] = convolve1d(convolve1d(a[..., c], k, 1, mode="nearest"), k, 0, mode="nearest")
    return out


def upsample(a, scale, shape):
    """Linear sampling of a low-resolution texture at the full-resolution pixel centres."""
    pos = [(np.arange(n) + 0.5) / scale - 0.5 for n in shape]
    grid = np.meshgrid(*pos, indexing="ij")
    return np.stack([map_coordinates(a[..., c], grid, order=1, mode="nearest") for c in range(3)], -1)


class Frame:
    def __init__(self, width, height):
        self.W, self.H = width, height
        self.px_per_mm = max(width, height) / GAUGE_MM
        self.um = 1000 / self.px_per_mm
        # encodeFresnelFFTHalation: quarter resolution, halved until the padded picture fits 2048 points.
        w, h, self.scale = (width + 3) // 4, (height + 3) // 4, 4
        r = optics["halationRadiusMm"] * self.px_per_mm * 0.25
        pad = lambda r: min(max(8, math.ceil(4.2 * r)), 256)
        while (w + 2 * pad(r) > 2048 or h + 2 * pad(r) > 2048 or r > 60) and w > 16 and h > 16:
            w, h, self.scale, r = (w + 1) // 2, (h + 1) // 2, self.scale * 2, r * 0.5
        self.radius_px, self.pad = r, pad(r)  # the FFT sizes here leave the padding uncut
        # buildFresnelHalationPSF: smoothed radial profile and its discrete 2-D normalisation.
        rs, k, _, _ = mf.build_fresnel_psf(r, optics["halationBounceDecay"], self.pad, 512)
        d = np.arange(-self.pad, self.pad + 1)
        dist = np.hypot(*np.meshgrid(d, d))
        psf = np.where(dist < self.pad, np.interp(dist, rs, k), 0)
        self.psf, self.radial = psf / psf.sum(), k / k.max()

    def simulate(self, linear, cx, cy):
        """All macro stages on a crop of the passthrough image around (cx, cy)."""
        x0 = min(max((cx - HALF) // 8 * 8, 0), self.W - 2 * HALF)
        y0 = min(max((cy - HALF) // 8 * 8, 0), self.H - 2 * HALF)
        rgb = np.array(linear[y0:y0 + 2 * HALF, x0:x0 + 2 * HALF, :3], np.float64)
        shape = rgb.shape[:2]
        E, B = expose(rgb)
        core = gauss(E, [s * self.px_per_mm for s in optics["mtfCoreSigmaMmRGB"]])
        flare = upsample(gauss(box(E, 2), [s * self.px_per_mm * 0.5 for s in optics["mtfFlareSigmaMmRGB"]]), 2, shape)
        w_core = optics["mtfScatterWeight"]
        w_flare = np.array(optics["mtfFlareWeightRGB"])
        direct = E * np.maximum(1 - w_core - w_flare, 0) + core * w_core + flare * w_flare
        low = box(box(B, 4), self.scale // 4)
        low = np.pad(low, ((self.pad, self.pad), (self.pad, self.pad), (0, 0)), mode="edge")
        low = np.stack([fftconvolve(low[..., c], self.psf, mode="valid") for c in range(3)], -1)
        halo = upsample(np.maximum(low, 0), self.scale, shape)
        total = direct + halo

        # hd_initial_density, then two damped DIR iterations.
        log_e = np.log10(np.maximum(total, 1e-7)) + MID
        curve = lambda hd, x: np.stack([np.maximum(hd(c, x[..., c]) - hd.dmin[c], 0) for c in range(3)], -1)
        dyes = curve(hd_raw, log_e)
        m = np.array(dirc["matrix"])
        intra_diag, inter = np.diag(m), m - np.diag(np.diag(m))
        for omega in (1.0, 0.75):
            blur_inter = gauss(dyes, [dirc["diffusionSigmaMm"] * self.px_per_mm] * 3)
            sigma, scale, small = dirc["intraDiffusionSigmaMm"] * self.px_per_mm, 1, dyes
            while sigma > 7.5:
                small, sigma, scale = box(small, 4), sigma * 0.25, scale * 4
            if sigma > 3.5:
                small, sigma, scale = box(small, 2), sigma * 0.5, scale * 2
            blur_intra = upsample(gauss(small, [sigma] * 3), scale, shape)
            log_eff = log_e - (blur_inter @ inter.T + intra_diag * blur_intra)
            new = curve(hd_pre, log_eff)
            dyes = new if omega == 1.0 else dyes + omega * (new - dyes)
        return dict(x0=x0, y0=y0, rgb=rgb, E=E, B=B, direct=direct, halo=halo, total=total,
                    log_e=log_e, log_eff=log_eff, dyes=dyes)


# ---------------------------------------------------------------- crystals (CrystalCommon.metal, SilverHalide.metal)
def pcg(state):
    word = (((state >> ((state >> 28) + 4)) ^ state) * 277803737) & 0xFFFFFFFF
    return (word >> 22) ^ word


def pcg_hash(v):
    return pcg((v * 747796405 + 2891336453) & 0xFFFFFFFF)


def pcg_next(state):
    state = (state * 747796405 + 2891336453) & 0xFFFFFFFF
    return state, pcg(state)


def rand01(state):
    state, v = pcg_next(state)
    return state, (v >> 8) / 16777216


def seed_cell(cx, cy, s, ch):
    h = pcg_hash((cx & 0xFFFFFFFF) ^ ((SEED * 0x9E3779B9) & 0xFFFFFFFF))
    h = pcg_hash(h ^ (cy & 0xFFFFFFFF))
    return pcg_hash(h ^ ((s << 4) | ch)) | 1


def cell_sites(cx, cy, s, ch, lam):
    """The crystal sites of one hash cell: (u_dev, x, y in cells, area multiplier)."""
    rng = seed_cell(cx, cy, s, ch)
    limit, p, n = np.exp(np.float32(-lam)), np.float32(1), 0  # drawPoisson (Knuth, lambda <= 14)
    assert lam <= 14
    while True:
        rng, v = pcg_next(rng)
        n += 1
        p *= max(np.float32((v >> 8) / 16777216), np.float32(1e-7))
        if not (p > limit and n < 64):
            break
    for k in range(n - 1):
        crng = pcg_hash(rng ^ ((k * 0x9E3779B9) & 0xFFFFFFFF))
        u_dev = (crng >> 8) / 16777216
        crng, jx = rand01(crng)
        crng, jy = rand01(crng)
        crng, u = rand01(crng)
        u = max(u, 1e-4) / max(1 - u, 1e-4)
        z = min(max(math.log(u) * 0.55, -2.8), 2.8)
        sigma = grain["sizeSpread"]
        yield u_dev, cx + jx, cy + jy, math.exp(sigma * z - 0.5 * sigma * sigma)


sub_w = np.array(grain["sublayerWeights"]) / sum(grain["sublayerWeights"])
n_sub = np.array(grain["crystalsPerSqUm"], np.float32)
cell_um = np.clip(np.sqrt(np.float32(5.5) / n_sub), 1, 4).astype(float)
ch_n, ch_r = np.array(grain["channelCrystalScale"]), np.array(grain["channelRadiusScale"])
per_um2 = ch_n[:, None] * n_sub.astype(float)[None]
radius = ch_r[:, None] * np.array(grain["cloudRadiusUm"])[None]
qs, prob_lut = mf.bake_sublayer_prob_lut(grain["sublayerWeights"], grain["sublayerSpeeds"])


def probabilities(q):
    return np.array([np.interp(np.clip(q, 0, 1), qs, prob_lut[:, s]) for s in range(3)])


def crystals(frame, sim, x_um, y_um, half_um):
    """Every site within half_um of (x_um, y_um), with its cell's development probability and coupler compensation."""
    dmap = sim["dyes"]
    found = [[], [], []]
    for ch in range(3):
        span, pool = max(d_max[ch], 0.1), grain["couplerPoolRatio"]
        for s in range(3):
            cell, n, r = cell_um[s], per_um2[ch, s], radius[ch, s]
            sub_dmax = sub_w[s] * span
            for cy in range(math.floor((y_um - half_um) / cell), math.floor((y_um + half_um) / cell) + 1):
                for cx in range(math.floor((x_um - half_um) / cell), math.floor((x_um + half_um) / cell) + 1):
                    at = [[(cy + 0.5) * cell / frame.um - 0.5 - sim["y0"]], [(cx + 0.5) * cell / frame.um - 0.5 - sim["x0"]]]
                    d = max(map_coordinates(dmap[..., ch], at, order=1)[0], 0)
                    p = probabilities(d / span)[s] if d > 1e-6 else 0.0
                    # couplerComp with the microscope's cloud area
                    comp, c_pool = 1.0, pool * sub_dmax
                    m = sub_dmax * p
                    if m > 1e-6:
                        eta = math.exp(grain["sizeSpread"] ** 2) / max(n * p * 4 * math.pi * r * r * 0.732615, 0.25)
                        alpha = -math.log(1 - min(m / c_pool, 0.94))
                        disc = min(2 * eta * alpha, 0.72)
                        u = (1 - math.sqrt(1 - disc)) / max(eta, 1e-6) if disc > 1e-4 else alpha * (1 + 0.5 * eta * alpha)
                        comp = c_pool * u / m
                    for u_dev, gx, gy, area in cell_sites(cx, cy, s, ch, np.float32(n) * np.float32(cell) ** 2):
                        gx, gy = gx * cell, gy * cell
                        if abs(gx - x_um) <= half_um and abs(gy - y_um) <= half_um:
                            found[ch].append((gx, gy, s, area, int(u_dev < p), comp))
    return found


def microscope_check(frame, sim, px, py, x_um, y_um):
    """Draw the patch's dye clouds as crystal_microscope does and correlate them with filmsim-cli microscope."""
    size, fov = 512, 50.0
    path = SCRATCH / f"micro_{px}_{py}.tif"
    if not path.exists():
        subprocess.run([CLI, "microscope", RAW, "-o", path, "--format", "tiff32", "--space", "srgb", "--highlights", "gpu-bayer",
                        "--ev", str(EV), "--addons-dir", ROOT / "Packs/KodakStarterPack", "--x", f"{(px + 0.5) / frame.W:.7f}",
                        "--y", f"{(py + 0.5) / frame.H:.7f}", "--fov-mm", "0.05", "--size", str(size)], check=True)
    theirs = np.array(tifffile.memmap(path, mode="r")[..., :3])
    pitch = fov / size
    ox, oy = x_um - fov / 2, y_um - fov / 2
    n = int(PATCH_UM / pitch)
    i0 = (size - n) // 2
    xs = ox + (i0 + np.arange(n) + 0.5) * pitch
    ys = oy + (i0 + np.arange(n) + 0.5) * pitch
    sigma = grain["sizeSpread"]
    max_scale = math.sqrt(math.exp(2.8 * sigma - 0.5 * sigma * sigma))
    reach = PATCH_UM / 2 + 2.6 * radius.max() * max_scale
    found = crystals(frame, sim, x_um, y_um, reach)
    dyes = np.zeros((n, n, 3))
    for ch in range(3):
        demand = np.zeros((3, n, n))
        for gx, gy, s, area, developed, comp in found[ch]:
            if not developed:
                continue
            r = radius[ch, s] * math.sqrt(area)
            cut = min(2.6 * r, 2.6 * radius[ch, s] * max_scale)
            i = slice(*np.searchsorted(xs, [gx - cut, gx + cut]))
            j = slice(*np.searchsorted(ys, [gy - cut, gy + cut]))
            dist = np.hypot(xs[i][None, :] - gx, ys[j][:, None] - gy)
            vol = sub_w[s] * d_max[ch] / per_um2[ch, s] * comp * area
            demand[s, j, i] += np.where(dist < cut, vol / (2 * math.pi * r * r * 0.732615) * np.exp(-dist / r), 0)
        pool = (grain["couplerPoolRatio"] * sub_w * d_max[ch])[:, None, None]
        dyes[..., ch] = (pool * (1 - np.exp(-demand / pool))).sum(0)
    ours = scan(dyes)
    theirs = theirs[i0:i0 + n, i0:i0 + n]
    corr = [float(np.corrcoef(ours[..., c].ravel(), theirs[..., c].ravel())[0, 1]) for c in range(3)]
    pair = np.concatenate([ours, np.ones((n, 8, 3)), theirs], 1)
    Image.fromarray(np.round(mf.linear_to_srgb(pair) * 255).astype(np.uint8)).resize(((2 * n + 8) * 3, n * 3), 0).save(
        SCRATCH / "microscope-ours-vs-cli.png")
    diff = np.abs(ours - theirs).mean() / theirs.mean()
    return corr, float(diff)


# ---------------------------------------------------------------- pixel choice
def search(frame, linear):
    sim = frame.simulate(linear, 2416, 4310)
    inner = slice(HALF - 290, HALF + 290)
    rgb, total, halo = (sim[k][inner, inner] for k in ("rgb", "total", "halo"))
    out = np.concatenate([scan(sim["dyes"][inner, inner][i:i + 20]) for i in range(0, 580, 20)])
    srgb = mf.linear_to_srgb(out) * 255
    rough = np.sqrt(np.maximum(uniform_filter(srgb ** 2, (3, 3, 1)) - uniform_filter(srgb, (3, 3, 1)) ** 2, 0)).max(-1)
    share = halo[..., 0] / total[..., 0]
    good = ((rgb.min(-1) > 0.02) & (rgb[..., 0] > rgb[..., 1]) & (rgb[..., 1] > rgb[..., 2]) & (share > 0.35) & (share < 0.65)
            & (srgb[..., 0] > 190) & (srgb[..., 0] < 245) & (srgb[..., 0] - srgb[..., 2] > 80))
    print(f"{good.sum()} candidates")
    taken = []
    for j, i in sorted(zip(*np.nonzero(good)), key=lambda p: rough[p]):
        if all(abs(i - a) + abs(j - b) > 40 for a, b in taken):
            taken.append((i, j))
            x, y = i + inner.start + sim["x0"], j + inner.start + sim["y0"]
            print(f"({x}, {y}) rough {rough[j, i]:.3f} share {share[j, i]:.2f} sRGB {srgb[j, i].round()} in {rgb[j, i].round(4)}")
        if len(taken) == 15:
            break


# ---------------------------------------------------------------- main
def sig(v):
    if isinstance(v, dict):
        return {k: sig(x) for k, x in v.items()}
    if isinstance(v, (list, tuple, np.ndarray)):
        return [sig(x) for x in v]
    if isinstance(v, (float, np.floating)):
        return float(f"{v:.5g}")
    return int(v) if isinstance(v, np.integer) else v


def hex_srgb(linear):
    return "#%02x%02x%02x" % tuple(int(v) for v in np.round(mf.linear_to_srgb(np.asarray(linear)) * 255))


def main():
    SCRATCH.mkdir(parents=True, exist_ok=True)
    linear = render("pass_srgb", "--stock", "passthrough")
    frame = Frame(linear.shape[1], linear.shape[0])
    if "--search" in sys.argv:
        return search(frame, linear)
    px, py = PIXEL
    sim = frame.simulate(linear, px, py)
    cli_scan = render("scanner", "--stock", "liminal_640t", "--readout", "scanner")
    cli_neg = render("negative", "--stock", "liminal_640t", "--readout", "negative")

    log = [f"Frame {frame.W}x{frame.H}, {frame.um:.4f} um/px; halation at 1/{frame.scale} resolution, "
           f"PSF radius {frame.pad} px. Working space sRGB. Linear values: script / filmsim-cli / difference."]
    def compare(name, x, y):
        i, j = x - sim["x0"], y - sim["y0"]
        assert abs(i - (px - sim["x0"])) <= 290 and abs(j - (py - sim["y0"])) <= 290, name
        worst = 0.0
        log.append(f"{name} ({x}, {y})")
        for label, ours, theirs in (("scanner ", scan(sim["dyes"][j, i]), cli_scan[y, x, :3]),
                                    ("negative", negative(sim["dyes"][j, i]), cli_neg[y, x, :3])):
            diff = 100 * (ours - theirs) / theirs
            worst = max(worst, np.abs(diff).max())
            log.append(f"  {label} " + "   ".join(f"{c} {a:.5f} / {b:.5f} / {d:+.2f}%" for c, a, b, d in zip("RGB", ours, theirs, diff)))
        return worst

    others = [("dial centre", 2416, 4310), ("dial face", 2370, 4270), ("dial face", 2450, 4380), ("dial rim", 2416, 4178),
              ("near", px - 8, py), ("near", px, py + 12), ("near", px - 30, py + 25), ("stone", px - 80, py + 60),
              ("dark wall", px - 150, py + 150), ("dark wall", px + 60, py + 220), ("outer stone", 2640, 4300)]
    worst = [compare("CHOSEN", px, py)] + [compare(*o) for o in others]
    log.append(f"Worst difference: chosen pixel {worst[0]:.2f}%, all {len(worst)} pixels {max(worst):.2f}%")

    i, j = px - sim["x0"], py - sim["y0"]
    rgb_in = sim["rgb"][j, i]
    rec = np.maximum(to2020 @ rgb_in, 0)
    coeffs, m = coefficients(rec[None])
    refl = mf.upsample_rgb2spec(rgb2spec, rec)
    E = refl @ weighted.T
    B = refl @ base_weighted.T
    assert np.allclose(E * E / (E + B), sim["E"][j, i], rtol=1e-4)
    total, direct, halo, dyes = (sim[k][j, i] for k in ("total", "direct", "halo", "dyes"))
    assert 1e-4 <= SHUTTER <= 1.0  # no reciprocity term

    on_curve = [float(np.interp(dyes[c], *np.unique(hd_raw.v[c], return_index=True)[:1], hd_raw.x[np.unique(hd_raw.v[c], return_index=True)[1]]))
                for c in range(3)]
    density = [float(hd_data[c](on_curve[c]) - min(stock["hdDensity"][c])) for c in range(3)]
    curves = [{"x": np.linspace(x[0], x[-1], 64), "d": hd_data[c](np.linspace(x[0], x[-1], 64))} for c, x in enumerate(stock["hdLogE"])]

    q = dyes / np.maximum(d_max, 0.1)
    p = np.array([probabilities(q[c]) for c in range(3)])
    x_um, y_um = (px + 0.5) * frame.um, (py + 0.5) * frame.um
    patch = crystals(frame, sim, x_um, y_um, PATCH_UM / 2)
    inside = [[c for c in layer if math.floor(c[0] / frame.um) == px and math.floor(c[1] / frame.um) == py] for layer in patch]
    corr, mad = microscope_check(frame, sim, px, py, x_um, y_um)
    log.append(f"Microscope, central {PATCH_UM:.0f} um, script's clouds vs filmsim-cli: correlation R {corr[0]:.4f} G {corr[1]:.4f} "
               f"B {corr[2]:.4f}, mean absolute difference {100 * mad:.2f}% of the mean")

    out_lin = scan(dyes)
    neg_lin = negative(dyes)
    t_neg = transmit(dyes)
    w_sum = status_m.sum(1)
    T, Tb = t_neg @ status_m.T / w_sum, transmit(np.zeros(3)) @ status_m.T / w_sum
    D = -np.log10(T / Tb)
    crop = FRAMES["liminal"][1][1]
    left, top, right, bottom = crop_box((frame.W, frame.H), crop)
    max_mm = frame.pad * frame.scale / frame.px_per_mm
    r_mm = np.linspace(0, max_mm, 512)
    r_crit = 0.54 * optics["halationRadiusMm"]

    data = {
        "photo": {"file": "liminal-2", "width": frame.W, "height": frame.H, "x": px, "y": py,
                  "cropX": (px + 0.5 - left) / (right - left), "cropY": (py + 0.5 - top) / (bottom - top), "pixelUm": frame.um},
        "input": {"rgb2020": rec, "srgb": hex_srgb(rgb_in)},
        "spectrum": {"coeffs": coeffs[0].astype(float), "R": refl},
        "light": {"name": f"{stock['balancedKelvin']:.0f} K", "L": light},
        "layers": {"S": sens, "weighted": weighted, "E": E, "yellowFilter": yellow, "Tbase": t_base, "residual": refl * light * t_base},
        "halation": {"thetaC": math.degrees(math.asin(1 / 1.49)), "dMm": 0.5 * r_crit * math.sqrt(1.49 ** 2 - 1), "rcMm": r_crit,
                     "peakMm": r_mm[np.argmax(frame.radial)], "strength": halo_str,
                     "psf": {"maxMm": max_mm, "k": np.interp(np.linspace(0, max_mm, 128), r_mm, frame.radial)},
                     # the pixel's own light, split by spectral_expose, before emulsion scatter and the PSF move it
                     "own": {"direct": sim["E"][j, i], "base": sim["B"][j, i]},
                     "Edirect": direct, "Ehalo": halo, "Etotal": total, "share": halo / total},
        "development": {"logE": sim["log_e"][j, i], "logEeff": sim["log_eff"][j, i], "midGrayLogE": MID, "curves": curves,
                        "onCurveLogE": on_curve, "density": density, "dyes": dyes},
        "grain": {"q": q, "p": p, "perUm2": per_um2, "radiusUm": radius,
                  "inPixel": [len(c) for c in inside], "developedInPixel": [sum(k[4] for k in c) for c in inside],
                  "expectedInPixel": (per_um2 * p).sum(1) * frame.um ** 2, "expectedSitesInPixel": per_um2.sum(1) * frame.um ** 2,
                  "patchUm": PATCH_UM,
                  "crystals": [[v for gx, gy, s, area, dev, _ in layer for v in
                                (round(gx - x_um, 2), round(gy - y_um, 2), s, round(math.sqrt(area), 3), dev)] for layer in patch]},
        "scan": {"lampNote": "The scanner readout has no separate lamp: it weighs the negative's transmittance with the ISO 5-3 "
                             "Status M responses.",
                 "Tneg": t_neg, "Tbase": transmit(np.zeros(3)), "W": status_m / status_m.max(1)[:, None], "T": T, "Tb": Tb, "D": D,
                 "Dmid": mid_dens, "deltaD": D - mid_dens, "gamma": gamma, "linear2020orWorking": out_lin,
                 "space": "linear sRGB (the render's working space)", "srgb": hex_srgb(out_lin), "negSrgb": hex_srgb(neg_lin)},
        # for drawing only: the colour of a wavelength, and of the lamp after each layer
        "draw": {"cie": [mf.load_swift_array(f"cie{c}") for c in "XYZ"], "dyes": stock["dyeDensity"], "base": stock["baseDensity"]},
        "check": {"pixels": len(worst), "worstPercent": float(max(worst)), "chosenWorstPercent": float(worst[0]),
                  "scanner": {"script": out_lin, "cli": cli_scan[py, px, :3].astype(float)},
                  "negative": {"script": neg_lin, "cli": cli_neg[py, px, :3].astype(float)},
                  "microscopeCorrelation": corr},
    }
    (OUT / "data").mkdir(exist_ok=True)
    (OUT / "data/pixel.json").write_text(json.dumps(sig(data), separators=(",", ":")))
    # The scan without grain around the pixel at full resolution: 64 px lossless, 720 px for the way there
    for half, name, options in ((32, "patch-out.png", {}), (360, "patch-mid.webp", {"quality": 86, "method": 6})):
        near = np.array(cli_scan[py - half:py + half, px - half:px + half, :3], np.float64)
        Image.fromarray(np.round(mf.linear_to_srgb(near) * 255).astype(np.uint8)).save(OUT / "img" / name, **options)
    LOG.write_text("\n".join(log) + "\n")
    print("\n".join(log))
    short = {"E": E, "share": halo / total, "total": total, "logE": sim["log_e"][j, i], "logEeff": sim["log_eff"][j, i],
             "density": density, "dyes": dyes, "D": D, "p": p, "inPixel": data["grain"]["inPixel"],
             "developed": data["grain"]["developedInPixel"], "expected": data["grain"]["expectedInPixel"], "rec2020": rec, "own": [sim["E"][j, i], sim["B"][j, i]], "direct": direct, "halo": halo,
             "in": hex_srgb(rgb_in), "out": hex_srgb(out_lin), "neg": hex_srgb(neg_lin), "crop": (data["photo"]["cropX"], data["photo"]["cropY"])}
    for k, v in short.items():
        print(k, sig(v))


if __name__ == "__main__":
    main()
