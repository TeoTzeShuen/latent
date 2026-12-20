#!/usr/bin/env python3
"""Generate publication-grade diagrams, scientific plots, and animations for METHODOLOGY.md.

Reads real 81-band spectral tables, Jakob-Hanika rgb2spec_rec2020_32.bin, and stock/paper
profiles directly from this repository so every curve reflects Latent's exact math.

Outputs dark and light GitHub-themed variants into docs/images/methodology/:
  - spectral_exposure_{dark,light}.png
  - emulsion_halation_{dark,light}.webp   (animated cross-section + Fresnel-TIR PSF)
  - sensitometry_dir_{dark,light}.png
  - crystal_development_{dark,light}.webp (animated 3-sublayer 4-photon Poisson + Jarvis clouds)
  - spectral_readout_{dark,light}.png

Requires Python 3 + NumPy + SciPy + Matplotlib + Pillow.
"""
import io
import json
import math
import re
from pathlib import Path

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
import matplotlib.patches as patches
from matplotlib.patches import FancyBboxPatch, FancyArrowPatch
import numpy as np
from PIL import Image, ImageDraw, ImageFont
from scipy.interpolate import PchipInterpolator

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "docs/images/methodology"
OUT.mkdir(parents=True, exist_ok=True)

WL = np.arange(380.0, 785.0, 5.0)  # 81 bands, 5 nm step

THEMES = {
    "dark": {
        "bg": "#0d1117",
        "card": "#161b22",
        "border": "#30363d",
        "grid": "#21262d",
        "fg": "#e6edf3",
        "muted": "#8b949e",
        "red": "#ff6b6b",
        "green": "#3fb950",
        "blue": "#58a6ff",
        "cyan": "#39c5cf",
        "magenta": "#f778ba",
        "yellow": "#e3b341",
        "amber": "#f5b841",
        "orange": "#f0883e",
        "purple": "#bc8cff",
        "glow_rgb": np.array([1.0, 0.86, 0.58], np.float32),
        "red_glow": np.array([1.0, 0.36, 0.24], np.float32),
        "blue_glow": np.array([0.45, 0.72, 1.0], np.float32),
        "green_glow": np.array([0.35, 0.92, 0.52], np.float32),
    },
    "light": {
        "bg": "#ffffff",
        "card": "#f6f8fa",
        "border": "#d0d7de",
        "grid": "#e8ecef",
        "fg": "#1f2328",
        "muted": "#59636e",
        "red": "#cf222e",
        "green": "#1a7f37",
        "blue": "#0969da",
        "cyan": "#0a8490",
        "magenta": "#bf3989",
        "yellow": "#b08800",
        "amber": "#c77d0a",
        "orange": "#bc4c00",
        "purple": "#8250df",
        "glow_rgb": np.array([0.95, 0.65, 0.12], np.float32),
        "red_glow": np.array([0.92, 0.22, 0.16], np.float32),
        "blue_glow": np.array([0.12, 0.45, 0.92], np.float32),
        "green_glow": np.array([0.12, 0.62, 0.28], np.float32),
    },
}

plt.rcParams.update({
    "font.family": "sans-serif",
    "font.sans-serif": ["Helvetica Neue", "Arial", "DejaVu Sans"],
    "axes.linewidth": 0.9,
    "xtick.major.width": 0.8,
    "ytick.major.width": 0.8,
})


# ---------------------------------------------------------------------------
# Repository Data Loaders
# ---------------------------------------------------------------------------
def load_swift_array(name: str) -> np.ndarray:
    src = (ROOT / "Sources/FilmSimCore/SpectralTables.swift").read_text()
    m = re.search(rf"public static let {name}:\s*\[Float\]\s*=\s*\[(.*?)\]", src, re.S)
    if not m:
        raise RuntimeError(f"Could not find {name} in SpectralTables.swift")
    vals = [float(x) for x in re.findall(r"[-+]?\d*\.?\d+(?:[eE][-+]?\d+)?", m.group(1))]
    return np.array(vals, dtype=np.float64)


def load_json(rel_path: str) -> dict:
    return json.loads((ROOT / rel_path).read_text())


def load_rgb2spec_rec2020() -> np.ndarray:
    raw = (ROOT / "Sources/FilmSimCore/Profiles/rgb2spec_rec2020_32.bin").read_bytes()
    return np.frombuffer(raw, dtype=np.float32).reshape(3, 32, 32, 4)


def upsample_rgb2spec(table: np.ndarray, rgb: tuple[float, float, float]) -> np.ndarray:
    r, g, b = [max(0.0, float(v)) for v in rgb]
    max_c = max(r, g, b)
    if max_c <= 1e-8:
        return np.zeros_like(WL)
    if r >= g and r >= b:
        face, u, v = 0, g / max_c, b / max_c
    elif g >= r and g >= b:
        face, u, v = 1, r / max_c, b / max_c
    else:
        face, u, v = 2, r / max_c, g / max_c
    fx, fy = np.clip(u, 0, 1) * 31.0, np.clip(v, 0, 1) * 31.0
    x0, y0 = int(fx), int(fy)
    x1, y1 = min(x0 + 1, 31), min(y0 + 1, 31)
    tx, ty = fx - x0, fy - y0
    c = (
        (1 - tx) * (1 - ty) * table[face, y0, x0, :3]
        + tx * (1 - ty) * table[face, y0, x1, :3]
        + (1 - tx) * ty * table[face, y1, x0, :3]
        + tx * ty * table[face, y1, x1, :3]
    )
    t = np.arange(81) / 80.0
    p = (c[0] * t + c[1]) * t + c[2]
    s = p / np.sqrt(1.0 + p * p)
    refl = (0.5 + 0.5 * s) * (2.0 * max_c)
    return refl


def planckian_spd(kelvin: float, cie_y: np.ndarray) -> np.ndarray:
    c2 = 1.438776877e-2
    lam_m = WL * 1e-9
    spd = 1.0 / (np.power(lam_m, 5.0) * (np.exp(np.minimum(c2 / (lam_m * kelvin), 700.0)) - 1.0))
    return spd / np.sum(spd * cie_y)


def wratten_85b_transmittance() -> np.ndarray:
    c2 = 1.4388e-2
    dM = 131.0
    lam_m = WL * 1e-9
    t = np.exp(-c2 * 1e-6 * dM / lam_m)
    uv_gate = 1.0 / (1.0 + np.exp(-(WL - 405.0) / 7.5))
    t *= uv_gate
    return t * (0.92 / np.max(t))


def carey_lea_base_trans() -> np.ndarray:
    d_cl = 2.5 / (1.0 + np.exp((WL - 492.0) / 11.0))
    t_cl = np.power(10.0, -d_cl)
    t_depth = 0.35 + 0.65 / (1.0 + np.exp(-(WL - 575.0) / 35.0))
    return t_cl * t_depth


def build_fresnel_psf(radius_mm: float = 0.42, decay: float = 0.50, max_r: float = 1.75, n_pts: int = 512):
    """Exact port of FilmPipeline.buildFresnelHalationPSF (DePalma & Gasper 1972)."""
    n_base = 1.49
    r_crit = 0.54 * radius_mm
    base_depth = 0.5 * r_crit * math.sqrt(n_base * n_base - 1.0)
    mu_abs = 0.14 / radius_mm

    def fresnel_r(sin_t, cos_t):
        sin_air = n_base * sin_t
        if sin_air >= 1.0:
            return 1.0
        cos_air = math.sqrt(max(0.0, 1.0 - sin_air * sin_air))
        rs = (n_base * cos_t - cos_air) / max(n_base * cos_t + cos_air, 1e-12)
        rp = (cos_t - n_base * cos_air) / max(cos_t + n_base * cos_air, 1e-12)
        return 0.5 * (rs * rs + rp * rp)

    rs = np.linspace(0.0, max_r, n_pts)
    raw = np.zeros(n_pts)
    for i, r in enumerate(rs):
        s = 0.0
        for k in (1, 2, 3):
            two_kd = 2.0 * k * base_depth
            tan_t = r / max(two_kd, 1e-9)
            cos_t = 1.0 / math.sqrt(1.0 + tan_t * tan_t)
            sin_t = tan_t * cos_t
            rf = fresnel_r(sin_t, cos_t)
            s += (decay ** (k - 1)) * (rf ** k) * ((cos_t ** 4) / (two_kd ** 2)) * math.exp(-mu_abs * two_kd / max(cos_t, 1e-4))
        raw[i] = s

    dr = max_r / (n_pts - 1)
    mie_sigma = max(0.12 * radius_mm, dr * 1.1)
    half_w = min(n_pts - 1, max(1, int(math.ceil(3.0 * mie_sigma / dr))))
    smooth = np.zeros(n_pts)
    for i in range(n_pts):
        acc, wsum = 0.0, 0.0
        for j in range(-half_w, half_w + 1):
            idx = abs(i + j)
            if idx < n_pts:
                w = math.exp(-0.5 * ((j * dr) ** 2) / (mie_sigma ** 2))
                acc += raw[idx] * w
                wsum += w
        frac = i / (n_pts - 1)
        win = 0.0 if frac >= 1.0 else (0.5 * (1.0 + math.cos(math.pi * (frac - 0.85) / 0.15)) if frac > 0.85 else 1.0)
        smooth[i] = (acc / wsum if wsum > 0 else 0.0) * win
    smooth[-1] = 0.0
    # Normalize 2D integral 2*pi*r*K(r) dr == 1
    integral = np.trapezoid(2.0 * np.pi * rs * smooth, rs)
    return rs, smooth / max(integral, 1e-12), r_crit, base_depth


def bake_sublayer_prob_lut(weights, speeds, res=256):
    """Exact port of FilmStockLibrary.bakeSublayerProbLUT (4-photon Poisson threshold)."""
    w = np.array(weights, dtype=np.float64)
    w /= np.sum(w)
    a = np.array(speeds, dtype=np.float64)

    def poisson_ge4(mu):
        if mu <= 0.0:
            return 0.0
        if mu > 60.0:
            return 1.0
        e = math.exp(-mu)
        return max(0.0, min(1.0, 1.0 - e * (1.0 + mu + 0.5 * mu * mu + (mu ** 3) / 6.0)))

    qs = np.linspace(0.0, 1.0, res)
    lut = np.zeros((res, 3), dtype=np.float64)
    hi_max = max(200.0, 65.0 / max(np.min(a), 1e-6))
    for i, q in enumerate(qs):
        if q <= 0.0:
            continue
        if q >= 1.0:
            lut[i] = 1.0
            continue
        lo, hi = 0.0, hi_max
        for _ in range(60):
            mid = 0.5 * (lo + hi)
            f = sum(w[s] * poisson_ge4(mid * a[s]) for s in range(3))
            if f < q:
                lo = mid
            else:
                hi = mid
        mu = 0.5 * (lo + hi)
        lut[i] = [poisson_ge4(mu * a[s]) for s in range(3)]
    return qs, lut


def fig_to_pil(fig, dpi=200) -> Image.Image:
    buf = io.BytesIO()
    fig.savefig(buf, format="png", dpi=dpi, facecolor=fig.get_facecolor(), edgecolor="none")
    plt.close(fig)
    buf.seek(0)
    return Image.open(buf).convert("RGBA")


def style_axes(ax, t):
    ax.set_facecolor(t["card"])
    for spine in ax.spines.values():
        spine.set_color(t["border"])
    ax.tick_params(colors=t["muted"], labelsize=8.5)
    ax.xaxis.label.set_color(t["fg"])
    ax.yaxis.label.set_color(t["fg"])
    ax.title.set_color(t["fg"])
    ax.grid(True, color=t["grid"], linewidth=0.7, alpha=0.9)


# ---------------------------------------------------------------------------
# Figure 1: Spectral Upsampling, Illuminants & Emulsion Sensitivity
# ---------------------------------------------------------------------------
def make_spectral_exposure():
    table = load_rgb2spec_rec2020()
    portra = load_json("Packs/KodakStarterPack/Stocks/portra_400.latentstock")
    cie_y = load_swift_array("cieY")
    d65 = load_swift_array("cieD65")
    f11 = load_swift_array("cieF11")
    tung = planckian_spd(3200.0, cie_y)
    w85b = wratten_85b_transmittance()
    cl_trans = carey_lea_base_trans()

    r_skin = upsample_rgb2spec(table, (0.55, 0.34, 0.24))
    r_leaf = upsample_rgb2spec(table, (0.14, 0.38, 0.12))
    r_sky = upsample_rgb2spec(table, (0.18, 0.34, 0.62))

    for theme_name, t in THEMES.items():
        fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(10.5, 4.05), dpi=200)
        fig.patch.set_facecolor(t["bg"])
        fig.subplots_adjust(left=0.07, right=0.97, top=0.84, bottom=0.15, wspace=0.26)

        # Panel A: Jakob-Hanika reflectances + illuminants
        style_axes(ax1, t)
        ax1.plot(WL, r_skin, color=t["orange"], lw=2.2, label="Skin tone (rgb2spec)")
        ax1.plot(WL, r_leaf, color=t["green"], lw=2.2, label="Foliage green (rgb2spec)")
        ax1.plot(WL, r_sky, color=t["blue"], lw=2.2, label="Cobalt sky (rgb2spec)")

        ax1_r = ax1.twinx()
        ax1_r.spines["top"].set_color(t["border"])
        ax1_r.spines["right"].set_color(t["border"])
        ax1_r.spines["left"].set_visible(False)
        ax1_r.spines["bottom"].set_visible(False)
        ax1_r.tick_params(colors=t["muted"], labelsize=8)
        ax1_r.plot(WL, d65 / d65.max(), color=t["fg"], lw=1.2, ls="--", alpha=0.55, label="CIE D65")
        ax1_r.plot(WL, tung / tung.max(), color=t["amber"], lw=1.3, ls=":", alpha=0.8, label="3200 K Planck")
        ax1_r.plot(WL, f11 / f11.max(), color=t["purple"], lw=1.2, alpha=0.7, label="CIE F11 Fluor.")
        ax1_r.set_ylabel("Normalized Lamp SPD", fontsize=8.5, color=t["muted"])
        ax1_r.set_ylim(0, 1.54)

        ax1.set_title("A. Jakob–Hanika Spectral Upsampling & Scene Illuminants", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax1.set_xlabel("Wavelength (nm)", fontsize=9)
        ax1.set_ylabel("Reconstructed Reflectance", fontsize=9)
        ax1.set_xlim(380, 780)
        ax1.set_ylim(0, 1.24)

        h1, l1 = ax1.get_legend_handles_labels()
        h2, l2 = ax1_r.get_legend_handles_labels()
        leg1 = ax1_r.legend(h1 + h2, l1 + l2, loc="upper center", fontsize=7.0, ncol=2, frameon=True,
                            facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg1.get_frame().set_alpha(0.92)
        leg1.set_zorder(20)

        # Panel B: Portra 400 sensitivity + Carey Lea + Wratten 85B
        style_axes(ax2, t)
        sens = np.array(portra["sensitivity"])
        sens_norm = sens / np.max(sens)
        ax2.fill_between(WL, 0, sens_norm[2], color=t["blue"], alpha=0.16)
        ax2.fill_between(WL, 0, sens_norm[1], color=t["green"], alpha=0.16)
        ax2.fill_between(WL, 0, sens_norm[0], color=t["red"], alpha=0.16)
        ax2.plot(WL, sens_norm[2], color=t["blue"], lw=2.0, label="Blue-sens. layer (top)")
        ax2.plot(WL, sens_norm[1], color=t["green"], lw=2.0, label="Green-sens. layer (mid)")
        ax2.plot(WL, sens_norm[0], color=t["red"], lw=2.0, label="Red-sens. layer (bottom)")
        ax2.plot(WL, cl_trans, color=t["yellow"], lw=1.8, ls="--", label="Base trans. (Carey Lea <495 nm)")
        ax2.plot(WL, w85b, color=t["orange"], lw=1.5, ls=":", label="Wratten 85B on-lens filter")

        ax2.set_title("B. Portra 400 Emulsion Sensitivity & Spectral Gates", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax2.set_xlabel("Wavelength (nm)", fontsize=9)
        ax2.set_ylabel("Relative Sensitivity / Transmittance", fontsize=9)
        ax2.set_xlim(380, 780)
        ax2.set_ylim(0, 1.46)
        leg2 = ax2.legend(loc="upper center", ncol=2, fontsize=6.9, frameon=True,
                          facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg2.get_frame().set_alpha(0.92)

        fig.savefig(OUT / f"spectral_exposure_{theme_name}.png", dpi=200, facecolor=t["bg"])
        plt.close(fig)
    print("Wrote spectral_exposure_{dark,light}.png")


# ---------------------------------------------------------------------------
# Figure 2: Sensitometry (H&D Curves, Push/Pull) & DIR / Eberhard Edge Effect
# ---------------------------------------------------------------------------
def make_sensitometry_dir():
    portra = load_json("Packs/KodakStarterPack/Stocks/portra_400.latentstock")
    ekta = load_json("Packs/KodakStarterPack/Stocks/ektachrome_e100.latentstock")
    liminal = load_json("Sources/FilmSimCore/Profiles/liminal_640t.json")

    x_grid = np.linspace(-3.5, 1.2, 400)
    # Portra Green channel PCHIP
    p_hd = PchipInterpolator(portra["hdLogE"][1], portra["hdDensity"][1])
    y_p = np.clip(p_hd(np.clip(x_grid, portra["hdLogE"][1][0], portra["hdLogE"][1][-1])), 0, None)
    dmin_p = float(np.min(portra["hdDensity"][1]))
    dspan_p = float(np.max(portra["hdDensity"][1]) - dmin_p)

    # +2 stop push using exact FilmStockLibrary.applyPushPullKinetics formula
    s_push = 2.0
    tau = 1.35 ** s_push
    gamma_scale = 1.0 + 0.14 * s_push
    shift = 0.22 * s_push
    fog = 0.018 * (tau - 1.0) * 0.85
    y_p_shifted = np.maximum(0.0, p_hd(np.clip(x_grid + shift, portra["hdLogE"][1][0], portra["hdLogE"][1][-1])) - dmin_p)
    y_p_push = dmin_p + fog + (y_p_shifted * gamma_scale) / (1.0 + (gamma_scale - 1.0) * (y_p_shifted / dspan_p) * 0.45)

    # Ektachrome E100 Green channel PCHIP
    e_hd = PchipInterpolator(ekta["hdLogE"][1], ekta["hdDensity"][1])
    x_ek = np.linspace(ekta["hdLogE"][1][0], ekta["hdLogE"][1][-1], 300)
    y_ek = e_hd(x_ek)

    # 1D DIR + Eberhard edge simulation using liminal_640t parameters
    px_per_mm = 1000.0  # 1 um per sample
    x_um = np.linspace(-180.0, 180.0, 361)  # um
    # Sharp exposure edge in logE (from shadow -2.3 to highlight -0.9 around midGray -1.69)
    l_hd = PchipInterpolator(liminal["hdLogE"][1], liminal["hdDensity"][1])
    dmin_l = float(np.min(liminal["hdDensity"][1]))
    log_e_step = np.where(x_um >= 0.0, -0.85, -2.35)
    # Build DIR-precompensated H&D for green channel (uniform total row sum)
    m_dir = np.array(liminal["dirCouplers"]["matrix"], dtype=np.float64)
    row_sum = float(np.sum(m_dir[1]))
    xs_raw = np.linspace(liminal["hdLogE"][1][0], liminal["hdLogE"][1][-1], 256)
    ys_raw = np.maximum(0.0, l_hd(xs_raw) - dmin_l)
    u_shift = xs_raw - row_sum * ys_raw
    # keep strictly increasing
    keep = np.concatenate(([True], np.diff(u_shift) > 1e-5))
    hd_precomp = PchipInterpolator(u_shift[keep], ys_raw[keep])

    def gauss_conv_1d(arr, sigma_um):
        rad = int(math.ceil(4.0 * sigma_um))
        kx = np.arange(-rad, rad + 1, dtype=np.float64)
        k = np.exp(-0.5 * (kx / sigma_um) ** 2)
        k /= np.sum(k)
        padded = np.pad(arr, rad, mode="edge")
        return np.convolve(padded, k, mode="valid")

    d0 = np.maximum(0.0, l_hd(log_e_step) - dmin_l)
    sigma_inter = liminal["dirCouplers"]["diffusionSigmaMm"] * 1000.0  # 12 um
    sigma_intra = liminal["dirCouplers"]["intraDiffusionSigmaMm"] * 1000.0  # 38 um
    w_inter = float(m_dir[1, 0] + m_dir[1, 2])
    w_intra = float(m_dir[1, 1])

    # 2-step damped fixed-point solver (omega = 1.0, then 0.75) matching FilmPipeline.swift
    d_cur = d0.copy()
    for it, omega in enumerate((1.0, 0.75)):
        d_inter = gauss_conv_1d(d_cur, sigma_inter)
        d_intra = gauss_conv_1d(d_cur, sigma_intra)
        inhib = w_inter * d_inter + w_intra * d_intra
        log_eff = np.clip(log_e_step - inhib, u_shift[keep][0], u_shift[keep][-1])
        d_new = np.maximum(0.0, hd_precomp(log_eff))
        d_cur = d_new if omega >= 0.999 else (1.0 - omega) * d_cur + omega * d_new

    for theme_name, t in THEMES.items():
        fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(10.5, 4.05), dpi=200)
        fig.patch.set_facecolor(t["bg"])
        fig.subplots_adjust(left=0.07, right=0.97, top=0.84, bottom=0.15, wspace=0.24)

        # Panel A: H&D curves
        style_axes(ax1, t)
        ax1.plot(x_grid, y_p, color=t["orange"], lw=2.3, label="Portra 400 (C-41 negative, normal)")
        ax1.plot(x_grid, y_p_push, color=t["amber"], lw=1.9, ls="--", label="Portra 400 (+2 push kinetics)")
        ax1.plot(x_ek, y_ek, color=t["cyan"], lw=2.2, label="Ektachrome E100 (E-6 reversal)")

        # Annotations on Portra curve
        ax1.axvline(portra["midGrayLogE"], color=t["muted"], lw=0.9, ls=":", alpha=0.8)
        ax1.text(portra["midGrayLogE"] + 0.05, 0.12, "18% gray", color=t["muted"], fontsize=7.5, rotation=90, va="bottom")
        ax1.annotate("Toe + $D_{\\min}$\n(base & fog)", xy=(-2.85, dmin_p + 0.04), xytext=(-3.35, 1.05),
                     fontsize=7.6, color=t["fg"],
                     arrowprops=dict(arrowstyle="->", color=t["muted"], lw=0.9))
        ax1.annotate("Shoulder\n(highlight roll-off)", xy=(0.50, float(p_hd(0.50))), xytext=(-0.05, 1.38),
                     fontsize=7.6, color=t["fg"], ha="left",
                     arrowprops=dict(arrowstyle="->", color=t["muted"], lw=0.9))
        ax1.annotate("Steeper $\\gamma$ + fog rise", xy=(-1.55, float(y_p_push[np.argmin(np.abs(x_grid + 1.55))])),
                     xytext=(-2.95, 2.05), fontsize=7.5, color=t["amber"],
                     arrowprops=dict(arrowstyle="->", color=t["amber"], lw=0.9))

        ax1.set_title("A. PCHIP H&D Curves, Push Kinetics & Reversal Polarity", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax1.set_xlabel(r"Log Exposure  ($\log_{10} E$)", fontsize=9)
        ax1.set_ylabel(r"Optical Density  ($D$)", fontsize=9)
        ax1.set_xlim(-3.5, 1.2)
        ax1.set_ylim(0.0, 3.65)
        leg1 = ax1.legend(loc="upper right", fontsize=7.4, frameon=True,
                          facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg1.get_frame().set_alpha(0.9)

        # Panel B: DIR Eberhard edge effect
        style_axes(ax2, t)
        ax2.plot(x_um, d0, color=t["muted"], lw=1.7, ls="--", label="Uninhibited step (no DIR)")
        ax2.plot(x_um, d_cur, color=t["green"], lw=2.4, label="2-step damped DIR + Eberhard CSF")
        # Shade overshoot / undershoot
        ax2.fill_between(x_um, d0, d_cur, where=(d_cur > d0), color=t["green"], alpha=0.22, label="Edge acutance boost (overshoot)")
        ax2.fill_between(x_um, d0, d_cur, where=(d_cur < d0), color=t["red"], alpha=0.18, label="Bromide drag (undershoot)")

        peak_idx = int(np.argmax(d_cur))
        ax2.annotate("Mackie line overshoot\n(less inhibitor from dark side)",
                     xy=(x_um[peak_idx], d_cur[peak_idx]), xytext=(26, d_cur[peak_idx] + 0.14),
                     fontsize=7.5, color=t["green"],
                     arrowprops=dict(arrowstyle="->", color=t["green"], lw=1.0))
        dip_idx = int(np.argmin(d_cur - d0))
        ax2.annotate("Inhibitor spillover\nfrom dense side",
                     xy=(x_um[dip_idx], d_cur[dip_idx]), xytext=(-168, d_cur[dip_idx] + 0.28),
                     fontsize=7.5, color=t["red"],
                     arrowprops=dict(arrowstyle="->", color=t["red"], lw=1.0))

        ax2.set_title("B. Chemical DIR Diffusion & Eberhard Edge Effect", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax2.set_xlabel("Position Across Exposure Edge (µm)", fontsize=9)
        ax2.set_ylabel("Net Developed Density  (ΔD)", fontsize=9)
        ax2.set_xlim(-175, 175)
        ax2.set_ylim(-0.05, float(np.max(d_cur)) + 0.34)
        leg2 = ax2.legend(loc="lower right", fontsize=7.3, frameon=True,
                          facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg2.get_frame().set_alpha(0.9)

        fig.savefig(OUT / f"sensitometry_dir_{theme_name}.png", dpi=200, facecolor=t["bg"])
        plt.close(fig)
    print("Wrote sensitometry_dir_{dark,light}.png")


# ---------------------------------------------------------------------------
# Figure 3: Dye Absorption, Orange Mask, Scanner Filters & Williams-Clapper
# ---------------------------------------------------------------------------
def make_spectral_readout():
    portra = load_json("Packs/KodakStarterPack/Stocks/portra_400.latentstock")
    sm_r = load_swift_array("statusMRed")
    sm_g = load_swift_array("statusMGreen")
    sm_b = load_swift_array("statusMBlue")
    apd_r = load_swift_array("smpteAPDRed")
    apd_g = load_swift_array("smpteAPDGreen")
    apd_b = load_swift_array("smpteAPDBlue")

    base_d = np.array(portra["baseDensity"])
    dyes = np.array(portra["dyeDensity"])

    for theme_name, t in THEMES.items():
        fig, (ax1, ax2) = plt.subplots(1, 2, figsize=(10.5, 4.15), dpi=200)
        fig.patch.set_facecolor(t["bg"])
        fig.subplots_adjust(left=0.07, right=0.97, top=0.84, bottom=0.14, wspace=0.22)

        # Panel A: Portra 400 Dye spectra + orange mask + Status M / APD
        style_axes(ax1, t)
        ax1.plot(WL, dyes[0], color=t["cyan"], lw=2.2, label=r"Cyan dye  $D_C(\lambda)$")
        ax1.plot(WL, dyes[1], color=t["magenta"], lw=2.2, label=r"Magenta dye  $D_M(\lambda)$")
        ax1.plot(WL, dyes[2], color=t["yellow"], lw=2.2, label=r"Yellow dye  $D_Y(\lambda)$")
        ax1.fill_between(WL, 0, base_d, color=t["orange"], alpha=0.18)
        ax1.plot(WL, base_d, color=t["orange"], lw=1.9, ls="--", label=r"Orange mask base  $D_{\mathrm{base}}(\lambda)$")

        # Overlay normalized Status M & APD peaks at bottom
        scale_f = 0.55
        ax1.plot(WL, (sm_r / sm_r.max()) * scale_f, color=t["red"], lw=1.2, ls=":", alpha=0.9, label="ISO Status M filters (R/G/B)")
        ax1.plot(WL, (sm_g / sm_g.max()) * scale_f, color=t["green"], lw=1.2, ls=":", alpha=0.9)
        ax1.plot(WL, (sm_b / sm_b.max()) * scale_f, color=t["blue"], lw=1.2, ls=":", alpha=0.9)
        ax1.fill_between(WL, 0, (apd_r / apd_r.max()) * 0.42, color=t["red"], alpha=0.10, label="SMPTE APD filters (shaded)")
        ax1.fill_between(WL, 0, (apd_g / apd_g.max()) * 0.42, color=t["green"], alpha=0.10)
        ax1.fill_between(WL, 0, (apd_b / apd_b.max()) * 0.42, color=t["blue"], alpha=0.10)

        ax1.set_title("A. Portra 400 Dye Spectra, Orange Mask & Scanner Filters", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax1.set_xlabel("Wavelength (nm)", fontsize=9)
        ax1.set_ylabel("Spectral Optical Density", fontsize=9)
        ax1.set_xlim(380, 780)
        ax1.set_ylim(0, 1.88)
        leg1 = ax1.legend(loc="upper right", fontsize=7.0, frameon=True,
                          facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg1.get_frame().set_alpha(0.92)

        # Panel B: Williams & Clapper (1953) Multiple Internal Reflection Schematic
        ax2.set_facecolor(t["card"])
        for spine in ax2.spines.values():
            spine.set_color(t["border"])
        ax2.set_xticks([])
        ax2.set_yticks([])
        ax2.set_xlim(0, 10)
        ax2.set_ylim(0, 6.45)
        ax2.set_title("B. RA-4 Paper: Williams–Clapper Multiple Internal Reflection", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])

        # Layers
        # Air label top-right, well clear of rays
        ax2.text(9.65, 5.95, "Air  ($n = 1.00$)", fontsize=8.1, color=t["muted"], fontweight="bold", ha="right", va="center")
        # Gelatin dye layer
        gel = patches.Rectangle((0.2, 2.2), 9.6, 2.35, facecolor=t["cyan"], alpha=0.14 if theme_name == "dark" else 0.12, edgecolor="none")
        ax2.add_patch(gel)
        ax2.plot([0.2, 9.8], [4.55, 4.55], color=t["fg"], lw=1.3, alpha=0.8)
        ax2.text(9.65, 4.18, "Gelatin + CMY Dyes\n($n \\approx 1.53$)\n$T = 10^{-D(\\lambda)}$", fontsize=7.4, color=t["fg"], ha="right", va="top")

        # Diffuse baryta / RC paper base
        paper = patches.Rectangle((0.2, 1.0), 9.6, 1.2, facecolor=t["fg"], alpha=0.12, edgecolor="none")
        ax2.add_patch(paper)
        ax2.plot([0.2, 9.8], [2.2, 2.2], color=t["fg"], lw=1.2, ls="--", alpha=0.7)
        ax2.text(9.65, 1.85, r"Diffuse White Paper Base  $R_g(\lambda)$", fontsize=7.7, color=t["fg"], ha="right", va="top", fontweight="bold")

        def arrow(p0, p1, col, lw=2.0, ls="-", alpha=1.0):
            ax2.annotate("", xy=p1, xytext=p0,
                         arrowprops=dict(arrowstyle="-|>", color=col, lw=lw, ls=ls, alpha=alpha, mutation_scale=10.5))

        # Incoming 45 deg light (all rays kept left of x = 6.9 so right-side labels stay clean)
        arrow((0.85, 5.85), (2.05, 4.55), t["amber"], lw=2.3)
        ax2.text(0.32, 4.95, "45° light", fontsize=7.5, color=t["amber"], fontweight="bold", ha="left")
        # First-surface Fresnel reflection r1 = 0.044
        arrow((2.05, 4.55), (2.75, 5.45), t["muted"], lw=1.4, ls="--", alpha=0.85)
        ax2.text(2.75, 5.95, "$r_1 = 4.4\\%$\n(Fresnel)", fontsize=7.0, color=t["muted"], ha="center", va="center")

        # Refracted ray down through dye (1 - r1) * T
        arrow((2.05, 4.55), (2.70, 2.2), t["amber"], lw=2.2)
        ax2.text(2.02, 3.28, r"$(1-r_1)\,T$", fontsize=7.4, color=t["amber"], ha="right")

        # Bounce 1 up from paper base -> exits to viewer
        arrow((2.70, 2.2), (3.55, 4.55), t["orange"], lw=2.0)
        arrow((3.55, 4.55), (4.05, 5.85), t["orange"], lw=2.0)
        ax2.text(4.35, 5.80, "To viewer\n$(1-r_2)$", fontsize=7.3, color=t["orange"], ha="left", va="center", fontweight="bold")

        # Internal TIR bounce r2 = 0.600 back down and up
        arrow((3.55, 4.55), (4.40, 2.2), t["red"], lw=1.7, alpha=0.9)
        arrow((4.40, 2.2), (5.25, 4.55), t["red"], lw=1.5, alpha=0.82)
        arrow((5.25, 4.55), (5.60, 5.65), t["orange"], lw=1.4, alpha=0.75)
        ax2.text(4.40, 3.88, "$r_2 = 60\\%$\n(TIR)", fontsize=7.1, color=t["red"], ha="center", va="center", fontweight="bold")

        # Second internal bounce (fainter, stays left of x = 6.9)
        arrow((5.25, 4.55), (5.95, 2.2), t["red"], lw=1.1, alpha=0.52)
        arrow((5.95, 2.2), (6.55, 4.55), t["red"], lw=1.0, alpha=0.45)
        arrow((6.55, 4.55), (6.82, 5.45), t["orange"], lw=1.0, alpha=0.45)
        ax2.text(6.95, 5.05, "…", fontsize=11, color=t["muted"])

        # Equation footer box
        eq_box = FancyBboxPatch((0.35, 0.14), 9.3, 0.72, boxstyle="round,pad=0.06,rounding_size=0.12",
                                facecolor=t["bg"], edgecolor=t["border"], lw=0.9)
        ax2.add_patch(eq_box)
        ax2.text(5.0, 0.50, r"$R(\lambda) = r_{\mathrm{spec}} + \frac{(1 - r_1)(1 - r_2)\, R_g(\lambda)\, 10^{-2D(\lambda)}}{1 - r_2\, R_g(\lambda)\, 10^{-2D(\lambda)}}$",
                 fontsize=9.5, color=t["fg"], ha="center", va="center")

        fig.savefig(OUT / f"spectral_readout_{theme_name}.png", dpi=200, facecolor=t["bg"])
        plt.close(fig)
    print("Wrote spectral_readout_{dark,light}.png")


# ---------------------------------------------------------------------------
# Animation 1: Emulsion Cross-Section + Fresnel TIR Halation Bounce + PSF
# ---------------------------------------------------------------------------
def smoothstep(x):
    x = np.clip(x, 0.0, 1.0)
    return x * x * (3.0 - 2.0 * x)


def point_along(pts, f):
    pts = np.asarray(pts, dtype=np.float64)
    segs = np.linalg.norm(np.diff(pts, axis=0), axis=1)
    total = np.sum(segs)
    d = np.clip(f, 0.0, 1.0) * total
    for p0, p1, L in zip(pts[:-1], pts[1:], segs):
        if d <= L or L <= 1e-9:
            return p0 + (p1 - p0) * (d / max(L, 1e-9))
        d -= L
    return pts[-1]


def add_glow_comet(canvas_f, xx, yy, pts, f, amp, color_rgb, sigma=7.5, is_dark=True):
    g = np.zeros_like(xx)
    for k, back in enumerate((0.0, 0.035, 0.07, 0.105)):
        if f - back >= 0.0:
            p = point_along(pts, f - back)
            g += (amp * (1.0 - 0.24 * k)) * np.exp(-((xx - p[0]) ** 2 + (yy - p[1]) ** 2) / (2.0 * sigma * sigma))
    if is_dark:
        canvas_f[:] = np.clip(canvas_f + color_rgb[None, None, :] * g[..., None], 0.0, 1.0)
    else:
        a = np.clip(g[..., None] * 0.92, 0.0, 1.0)
        canvas_f[:] = canvas_f * (1.0 - a) + color_rgb[None, None, :] * a


def add_glow_spot(canvas_f, xx, yy, p, amp, color_rgb, sigma=16.0, is_dark=True):
    g = amp * np.exp(-((xx - p[0]) ** 2 + (yy - p[1]) ** 2) / (2.0 * sigma * sigma))
    if is_dark:
        canvas_f[:] = np.clip(canvas_f + color_rgb[None, None, :] * g[..., None], 0.0, 1.0)
    else:
        a = np.clip(g[..., None] * 0.85, 0.0, 1.0)
        canvas_f[:] = canvas_f * (1.0 - a) + color_rgb[None, None, :] * a


def make_emulsion_halation_animation():
    rs, psf_fresnel, r_crit, _ = build_fresnel_psf(radius_mm=0.42, decay=0.50, max_r=1.65)
    # 3-bounce Gaussian comparison (matching FilmPipeline.swift gaussianMultiBounce weights 1, d, d^2)
    s = 0.42
    d = 0.50
    w0, w1, w2 = 1.0, d, d * d
    wsum = w0 + w1 + w2
    psf_gauss = (
        (w0 / wsum) * np.exp(-0.5 * (rs / s) ** 2) / (2 * np.pi * s * s)
        + (w1 / wsum) * np.exp(-0.5 * (rs / (math.sqrt(2) * s)) ** 2) / (2 * np.pi * 2 * s * s)
        + (w2 / wsum) * np.exp(-0.5 * (rs / (math.sqrt(3) * s)) ** 2) / (2 * np.pi * 3 * s * s)
    )
    # Normalize both peaks cleanly for visual profile comparison (radial energy density 2*pi*r*PSF shows ring clearly, or PSF(r) itself)
    # Show 2*pi*r*K(r) (radial flux per unit radius) so the TIR ring at r_c = 0.227 mm is unmistakably visible!
    ring_fresnel = 2.0 * np.pi * rs * psf_fresnel
    ring_gauss = 2.0 * np.pi * rs * psf_gauss

    fps = 16
    n_frames = 68  # 4.25 seconds

    for theme_name, t in THEMES.items():
        is_dark = (theme_name == "dark")
        fig = plt.figure(figsize=(10.2, 4.4), dpi=116)
        fig.patch.set_facecolor(t["bg"])
        gs = fig.add_gridspec(1, 2, width_ratios=[1.35, 1.0], left=0.03, right=0.97, top=0.87, bottom=0.13, wspace=0.18)
        ax1 = fig.add_subplot(gs[0, 0])
        ax2 = fig.add_subplot(gs[0, 1])

        # --- Left panel: Physical Emulsion Stack Cross-Section ---
        ax1.set_facecolor(t["card"])
        for spine in ax1.spines.values():
            spine.set_color(t["border"])
        ax1.set_xlim(0, 10)
        ax1.set_ylim(0, 7.0)
        ax1.set_xticks([])
        ax1.set_yticks([])
        ax1.set_title("A. Color Film Cross-Section & Fresnel-TIR Halation", fontsize=10.2, fontweight="bold", pad=10, loc="left", color=t["fg"])

        layers = [
            (5.55, 6.20, t["blue"], 0.22, r"Blue-Sens. AgX  $\rightarrow$  Yellow Dye"),
            (5.15, 5.55, t["yellow"], 0.34, "Carey Lea Yellow Filter  (<495 nm blocked)"),
            (4.45, 5.15, t["green"], 0.22, r"Green-Sens. AgX  $\rightarrow$  Magenta Dye"),
            (3.70, 4.45, t["red"], 0.22, r"Red-Sens. AgX  $\rightarrow$  Cyan Dye"),
            (1.30, 3.70, t["muted"], 0.14, "Cellulose Acetate Base  ($n = 1.49$)"),
        ]
        for y0, y1, col, alpha, label in layers:
            rect = patches.Rectangle((0.15, y0), 9.7, y1 - y0, facecolor=col, alpha=alpha, edgecolor=t["border"], lw=0.7)
            ax1.add_patch(rect)
            ax1.text(9.65, 0.5 * (y0 + y1), label, fontsize=7.6, color=t["fg"], ha="right", va="center", fontweight="medium")

        # Bottom backing interface: split Remjet-free (Air) vs Remjet carbon note
        ax1.plot([0.15, 9.85], [1.30, 1.30], color=t["fg"], lw=1.3, alpha=0.85)
        ax1.text(0.35, 0.72, r"Air interface (remjet-free, $n = 1.00$):  $\theta > \theta_c \approx 42.2^\circ \rightarrow$ 100% Total Internal Reflection",
                 fontsize=7.2, color=t["red"], fontweight="bold", va="center")
        ax1.text(0.35, 0.30, r"With Remjet carbon backing (e.g. Vision3 500T):  backscatter absorbed $\rightarrow$ minimal halation",
                 fontsize=7.0, color=t["muted"], va="center")
        ax1.text(0.35, 6.62, "Incident light from lens", fontsize=7.8, color=t["amber"], fontweight="bold")

        # Draw faint static guide paths kept left of x = 6.6 so right-aligned layer labels stay completely clear
        blue_pts_data = [(0.95, 6.32), (0.95, 5.85)]
        green_pts_data = [(1.80, 6.32), (1.80, 4.80)]
        red_down = [(2.65, 6.32), (2.65, 3.70), (3.70, 1.30)]
        red_tir1 = [(3.70, 1.30), (4.75, 3.70), (4.88, 4.08)]
        red_tir2 = [(4.75, 3.70), (5.60, 1.30), (6.45, 3.70), (6.55, 4.02)]

        for pts, col, ls in [
            (blue_pts_data, t["blue"], "--"),
            (green_pts_data, t["green"], "--"),
            (red_down, t["red"], "-"),
            (red_tir1, t["red"], "-"),
            (red_tir2, t["orange"], ":"),
        ]:
            xs, ys = zip(*pts)
            ax1.plot(xs, ys, color=col, lw=1.3, ls=ls, alpha=0.38)

        # Annotate r_c and TIR cleanly without intersecting rays
        ax1.annotate("", xy=(4.75, 3.48), xytext=(2.65, 3.48),
                     arrowprops=dict(arrowstyle="<->", color=t["amber"], lw=1.0))
        ax1.text(3.70, 3.16, r"$r_c = 2d \tan\theta_c$", fontsize=7.5, color=t["amber"], ha="center", fontweight="bold")
        ax1.annotate(r"TIR ($\theta > 42.2^\circ$)", xy=(3.64, 1.34), xytext=(1.55, 1.72),
                     fontsize=7.2, color=t["red"], ha="center", fontweight="bold",
                     arrowprops=dict(arrowstyle="->", color=t["red"], lw=0.9))

        # --- Right panel: Radial Halation Flux 2*pi*r*K(r) ---
        style_axes(ax2, t)
        ax2.fill_between(rs, 0, ring_fresnel, color=t["red"], alpha=0.16)
        ax2.plot(rs, ring_fresnel, color=t["red"], lw=2.2, label="Fresnel-TIR FFT (DePalma & Gasper)")
        ax2.plot(rs, ring_gauss, color=t["muted"], lw=1.7, ls="--", label="3-Bounce Gaussian approx.")
        ax2.axvline(r_crit, color=t["amber"], lw=1.1, ls=":", alpha=0.9)
        rc_val = float(ring_fresnel[np.argmin(np.abs(rs - r_crit))])
        ax2.annotate(f"TIR ring onset\n$r_c \\approx {r_crit:.2f}$ mm", xy=(r_crit, rc_val),
                     xytext=(0.58, rc_val * 0.92), fontsize=7.6, color=t["amber"], fontweight="bold",
                     arrowprops=dict(arrowstyle="->", color=t["amber"], lw=1.0))
        ax2.set_title(r"B. Radial Halation Flux  $2\pi r \cdot \mathrm{PSF}(r)$  (Liminal 640T)", fontsize=10.2, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax2.set_xlabel("Radial Distance on Film  $r$ (mm)", fontsize=8.8)
        ax2.set_ylabel("Normalized Radial Flux Density", fontsize=8.8)
        ax2.set_xlim(0, 1.65)
        ax2.set_ylim(0, float(np.max(ring_fresnel)) * 1.18)
        leg = ax2.legend(loc="upper right", fontsize=7.3, frameon=True,
                         facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg.get_frame().set_alpha(0.9)

        # Render static base image and transform data points to pixel coordinates
        fig.canvas.draw()
        w_px, h_px = fig.canvas.get_width_height()

        def to_px(ax, pts):
            out = []
            for x, y in pts:
                xd, yd = ax.transData.transform((x, y))
                out.append((xd, h_px - yd))
            return out

        blue_px = to_px(ax1, blue_pts_data)
        green_px = to_px(ax1, green_pts_data)
        red_down_px = to_px(ax1, red_down)
        red_tir1_px = to_px(ax1, red_tir1)
        red_tir2_px = to_px(ax1, red_tir2)
        rc_plot_px = to_px(ax2, [(r_crit, rc_val)])[0]

        base_img = fig_to_pil(fig, dpi=116)
        # Re-read exact size in case dpi scaling differed
        bw, bh = base_img.size
        sx, sy = bw / w_px, bh / h_px

        def scale_pts(pts):
            return [(p[0] * sx, p[1] * sy) for p in pts]

        blue_px = scale_pts(blue_px)
        green_px = scale_pts(green_px)
        red_down_px = scale_pts(red_down_px)
        red_tir1_px = scale_pts(red_tir1_px)
        red_tir2_px = scale_pts(red_tir2_px)
        rc_plot_px = (rc_plot_px[0] * sx, rc_plot_px[1] * sy)

        base_arr = np.asarray(base_img.convert("RGB"), dtype=np.float32) / 255.0
        yy, xx = np.mgrid[0:bh, 0:bw].astype(np.float32)

        frames = []
        for fi in range(n_frames):
            sec = fi / fps
            arr = base_arr.copy()
            # 0.15..1.10s: Blue & Green photons absorbed in their layers
            if 0.15 <= sec <= 1.15:
                f = smoothstep((sec - 0.15) / 0.85)
                fade = 1.0 - smoothstep((sec - 0.85) / 0.30)
                add_glow_comet(arr, xx, yy, blue_px, f, 0.95 * fade, t["blue_glow"], sigma=7.0, is_dark=is_dark)
                add_glow_comet(arr, xx, yy, green_px, f, 0.95 * fade, t["green_glow"], sigma=7.0, is_dark=is_dark)
            if 0.80 <= sec <= 1.45:
                flash = math.sin(math.pi * (sec - 0.80) / 0.65)
                add_glow_spot(arr, xx, yy, blue_px[-1], 0.85 * flash, t["blue_glow"], sigma=14.0, is_dark=is_dark)
                add_glow_spot(arr, xx, yy, green_px[-1], 0.85 * flash, t["green_glow"], sigma=14.0, is_dark=is_dark)

            # 0.55..1.85s: Bright red photon travels down into acetate base to rear interface
            if 0.55 <= sec <= 1.85:
                f = smoothstep((sec - 0.55) / 1.20)
                add_glow_comet(arr, xx, yy, red_down_px, f, 1.15, t["red_glow"], sigma=8.0, is_dark=is_dark)
            # 1.65..2.15s: TIR reflection flash at rear acetate-air interface
            if 1.65 <= sec <= 2.15:
                flash = math.sin(math.pi * (sec - 1.65) / 0.50)
                add_glow_spot(arr, xx, yy, red_down_px[-1], 0.95 * flash, t["glow_rgb"], sigma=16.0, is_dark=is_dark)
            # 1.80..2.75s: Reflected ray shoots back up into Red-sensitive layer
            if 1.80 <= sec <= 2.75:
                f = smoothstep((sec - 1.80) / 0.85)
                add_glow_comet(arr, xx, yy, red_tir1_px, f, 1.15, t["red_glow"], sigma=8.5, is_dark=is_dark)
            # 2.55..3.55s: Halation bloom flash inside Red emulsion + synchronized pulse on TIR PSF peak!
            if 2.55 <= sec <= 3.55:
                flash = math.sin(math.pi * (sec - 2.55) / 1.00)
                add_glow_spot(arr, xx, yy, red_tir1_px[-1], 1.10 * flash, t["red_glow"], sigma=24.0, is_dark=is_dark)
                add_glow_spot(arr, xx, yy, rc_plot_px, 0.95 * flash, t["glow_rgb"], sigma=18.0, is_dark=is_dark)
            # 2.50..3.65s: Faint 2nd bounce tail
            if 2.50 <= sec <= 3.65:
                f = smoothstep((sec - 2.50) / 1.00)
                fade = 1.0 - smoothstep((sec - 3.30) / 0.35)
                add_glow_comet(arr, xx, yy, red_tir2_px, f, 0.55 * fade, t["glow_rgb"], sigma=6.5, is_dark=is_dark)

            frames.append(Image.fromarray((np.clip(arr, 0.0, 1.0) * 255).astype(np.uint8), "RGB"))

        out_path = OUT / f"emulsion_halation_{theme_name}.webp"
        frames[0].save(
            out_path,
            save_all=True,
            append_images=frames[1:],
            duration=1000 // fps,
            loop=0,
            quality=80,
            method=5,
            minimize_size=True,
        )
        print(f"Wrote {out_path.name} ({out_path.stat().st_size // 1024} KB, {bw}x{bh}, {len(frames)} frames)")


# ---------------------------------------------------------------------------
# Animation 2: Microscopic 3-Sublayer Silver Halide Development & Dye Clouds
# ---------------------------------------------------------------------------
def make_crystal_development_animation():
    liminal = load_json("Sources/FilmSimCore/Profiles/liminal_640t.json")
    grain = liminal["grain"]
    qs, lut = bake_sublayer_prob_lut(grain["sublayerWeights"], grain["sublayerSpeeds"], res=256)

    # Generate deterministic crystal sites in a 22 um x 22 um patch using fixed RNG
    rng = np.random.default_rng(42)
    patch_um = 22.0
    # Sublayer properties: Fast (large), Mid (medium), Slow (fine)
    sub_counts = [
        int(round(grain["crystalsPerSqUm"][0] * patch_um * patch_um * 0.45)),  # ~96 fast
        int(round(grain["crystalsPerSqUm"][1] * patch_um * patch_um * 0.25)),  # ~155 mid
        int(round(grain["crystalsPerSqUm"][2] * patch_um * patch_um * 0.18)),  # ~165 slow
    ]
    crystals = []  # (x_um, y_um, sublayer, u_dev, r_um, angle)
    for s_idx, cnt in enumerate(sub_counts):
        for _ in range(cnt):
            x = rng.uniform(0.7, patch_um - 0.7)
            y = rng.uniform(0.7, patch_um - 0.7)
            u_dev = rng.uniform(0.01, 0.99)
            z = np.clip(rng.normal(0.0, 1.0), -2.2, 2.2)
            sig = grain["sizeSpread"]
            area_mult = math.exp(sig * z - 0.5 * sig * sig)
            r_cloud = grain["cloudRadiusUm"][s_idx] * math.sqrt(area_mult)
            ang = rng.uniform(0, 2 * math.pi)
            crystals.append((x, y, s_idx, u_dev, r_cloud, ang))

    # Compute the threshold q_thresh at which each crystal crosses p_sub(q) >= u_dev
    crystal_records = []
    for x, y, s_idx, u_dev, r_cloud, ang in crystals:
        p_col = lut[:, s_idx]
        idx = int(np.searchsorted(p_col, u_dev))
        q_th = qs[min(idx, len(qs) - 1)]
        crystal_records.append((x, y, s_idx, q_th, r_cloud, ang))

    fps = 16
    n_frames = 68  # 4.25s loop

    for theme_name, t in THEMES.items():
        is_dark = (theme_name == "dark")
        fig = plt.figure(figsize=(10.2, 4.4), dpi=116)
        fig.patch.set_facecolor(t["bg"])
        gs = fig.add_gridspec(1, 2, width_ratios=[1.05, 1.15], left=0.04, right=0.97, top=0.86, bottom=0.14, wspace=0.22)
        ax1 = fig.add_subplot(gs[0, 0])
        ax2 = fig.add_subplot(gs[0, 1])

        # Left panel: Microscope patch frame
        ax1.set_facecolor("#0b0f14" if is_dark else "#f2f4f7")
        for spine in ax1.spines.values():
            spine.set_color(t["border"])
        ax1.set_xlim(0, patch_um)
        ax1.set_ylim(0, patch_um)
        ax1.set_aspect("equal")
        ax1.set_xticks([])
        ax1.set_yticks([])
        ax1.set_title(r"A. 22 µm Emulsion Patch (AgX $\rightarrow$ Jarvis Dye Clouds)", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])

        # Right panel: Sublayer development probabilities from bakeSublayerProbLUT
        style_axes(ax2, t)
        ax2.plot(qs, lut[:, 0], color=t["amber"], lw=2.3, label="Fast (4.2×, large)")
        ax2.plot(qs, lut[:, 1], color=t["cyan"], lw=2.3, label="Mid (1.0×, medium)")
        ax2.plot(qs, lut[:, 2], color=t["purple"], lw=2.3, label="Slow (0.25×, fine)")
        ax2.plot(qs, qs, color=t["muted"], lw=1.2, ls="--", label=r"Sum $\sum w_s p_s = q$")

        ax2.text(0.14, 0.87, "Shadows:\nFast coarse\ngrains open", fontsize=7.2, color=t["amber"], ha="center")
        ax2.text(0.50, 0.22, "Midtones:\nPeak RMS\ngranularity", fontsize=7.2, color=t["cyan"], ha="center")
        ax2.text(0.87, 0.08, "Highlights:\nSlow fine grains\nfill & smooth", fontsize=7.2, color=t["purple"], ha="center")

        ax2.set_title("B. 4-Photon Poisson Sublayer Probabilities (Liminal 640T)", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax2.set_xlabel(r"Normalized Macro Net Density  $q = D / (D_{\max} - D_{\min})$", fontsize=8.8)
        ax2.set_ylabel(r"Crystal Development Probability  $p_s(q)$", fontsize=8.8)
        ax2.set_xlim(0.0, 1.0)
        ax2.set_ylim(-0.02, 1.34)
        ax2.set_yticks([0.0, 0.2, 0.4, 0.6, 0.8, 1.0])
        leg = ax2.legend(loc="upper center", ncol=2, fontsize=6.9, frameon=True,
                         facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg.get_frame().set_alpha(0.92)

        fig.canvas.draw()
        w_px, h_px = fig.canvas.get_width_height()
        base_img = fig_to_pil(fig, dpi=116)
        bw, bh = base_img.size
        sx, sy = bw / w_px, bh / h_px

        # Patch pixel bounds
        p0 = ax1.transData.transform((0.0, 0.0))
        p1 = ax1.transData.transform((patch_um, patch_um))
        px_x0 = int(round(p0[0] * sx))
        px_x1 = int(round(p1[0] * sx))
        px_y1 = int(round((h_px - p0[1]) * sy))
        px_y0 = int(round((h_px - p1[1]) * sy))
        pw, ph = px_x1 - px_x0, px_y1 - px_y0

        # Right plot x/y bounds for cursor line
        r0 = ax2.transData.transform((0.0, 0.0))
        r1 = ax2.transData.transform((1.0, 1.0))
        rx0, rx1 = r0[0] * sx, r1[0] * sx
        ry1, ry0 = (h_px - r0[1]) * sy, (h_px - r1[1]) * sy

        # Precompute patch coordinate grid in um
        gx = np.linspace(0.0, patch_um, pw, dtype=np.float32)
        gy = np.linspace(patch_um, 0.0, ph, dtype=np.float32)
        GXX, GYY = np.meshgrid(gx, gy)

        # Precompute each crystal's pixel-space bounding box & Jarvis exponential cloud stamp!
        um_to_px = pw / patch_um
        sub_colors_dark = [
            np.array([0.96, 0.72, 0.25], np.float32),  # Fast: warm amber-yellow
            np.array([0.22, 0.78, 0.86], np.float32),  # Mid: cyan
            np.array([0.74, 0.55, 1.00], np.float32),  # Slow: violet
        ]
        sub_colors_light = [
            np.array([0.78, 0.48, 0.04], np.float32),
            np.array([0.04, 0.52, 0.60], np.float32),
            np.array([0.46, 0.25, 0.80], np.float32),
        ]
        sub_cols = sub_colors_dark if is_dark else sub_colors_light

        stamps = []
        for x, y, s_idx, q_th, r_cloud, ang in crystal_records:
            cx_px = int(round((x / patch_um) * (pw - 1)))
            cy_px = int(round(((patch_um - y) / patch_um) * (ph - 1)))
            rad_px = max(3, int(math.ceil(2.5 * r_cloud * um_to_px)))
            x0 = max(0, cx_px - rad_px)
            x1 = min(pw, cx_px + rad_px + 1)
            y0 = max(0, cy_px - rad_px)
            y1 = min(ph, cy_px + rad_px + 1)
            dist = np.hypot(GXX[y0:y1, x0:x1] - x, GYY[y0:y1, x0:x1] - y)
            edge_val = math.exp(-2.5 / 0.78)
            cloud = np.maximum(0.0, np.exp(-dist / max(r_cloud * 0.78, 0.15)) - edge_val) / (1.0 - edge_val)
            core = np.exp(-0.5 * (dist / max(0.24 * r_cloud, 0.08)) ** 2).astype(np.float32)
            stamps.append((x0, x1, y0, y1, s_idx, q_th, cloud.astype(np.float32), core, cx_px, cy_px))

        # Draw static undeveloped crystal hexagons onto a patch base copy
        base_rgb = base_img.convert("RGB")
        patch_bg = np.asarray(base_rgb.crop((px_x0, px_y0, px_x1, px_y1)), dtype=np.float32) / 255.0

        # Pre-draw faint undeveloped AgX crystal silhouettes on patch_bg
        un_img = Image.fromarray((patch_bg * 255).astype(np.uint8), "RGB")
        udraw = ImageDraw.Draw(un_img)
        site_col = (54, 64, 78) if is_dark else (196, 203, 212)
        for x, y, s_idx, q_th, r_cloud, ang in crystal_records:
            cx_px = (x / patch_um) * (pw - 1)
            cy_px = ((patch_um - y) / patch_um) * (ph - 1)
            r_hex = max(1.6, 0.34 * r_cloud * um_to_px)
            verts = [(cx_px + r_hex * math.cos(ang + k * math.pi / 3),
                      cy_px + r_hex * math.sin(ang + k * math.pi / 3)) for k in range(6)]
            udraw.polygon(verts, outline=site_col)
        patch_bg = np.asarray(un_img, dtype=np.float32) / 255.0

        try:
            scale_font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 13)
        except Exception:
            scale_font = ImageFont.load_default()

        frames = []
        C_pool = 2.2
        for fi in range(n_frames):
            # Smooth sweep q: 0 -> 0.96 -> hold -> reset softly
            phase = fi / n_frames
            if phase < 0.72:
                q_now = 0.96 * smoothstep(phase / 0.72)
            elif phase < 0.88:
                q_now = 0.96
            else:
                q_now = 0.96 * (1.0 - smoothstep((phase - 0.88) / 0.12))

            # Accumulate per-sublayer dye demand + latent flash
            demand = np.zeros((ph, pw, 3), dtype=np.float32)
            flash_acc = np.zeros((ph, pw), dtype=np.float32)
            for x0, x1, y0, y1, s_idx, q_th, cloud, core, cx_px, cy_px in stamps:
                if q_now >= q_th:
                    grow = min(1.0, (q_now - q_th) / 0.08)
                    demand[y0:y1, x0:x1, s_idx] += cloud * (0.58 * grow)
                    # Brief latent-image amber flash right when threshold crosses
                    if q_now - q_th < 0.09 and phase < 0.78:
                        f_amp = math.sin(math.pi * (q_now - q_th) / 0.09)
                        flash_acc[y0:y1, x0:x1] += core * f_amp

            # Apply finite coupler-pool saturation C * (1 - exp(-D/C))
            sat = C_pool * (1.0 - np.exp(-demand / C_pool))
            patch = patch_bg.copy()
            for s_idx in range(3):
                a = np.clip(sat[..., s_idx:s_idx + 1] * 0.42, 0.0, 0.85)
                if is_dark:
                    patch = np.clip(patch + sub_cols[s_idx][None, None, :] * a, 0.0, 1.0)
                else:
                    patch = patch * (1.0 - a * 0.78) + sub_cols[s_idx][None, None, :] * (a * 0.78)

            # Latent silver speck flash
            fa = np.clip(flash_acc[..., None], 0.0, 1.0)
            if is_dark:
                patch = np.clip(patch + t["glow_rgb"][None, None, :] * fa * 0.95, 0.0, 1.0)
            else:
                patch = patch * (1.0 - fa * 0.8) + t["glow_rgb"][None, None, :] * (fa * 0.8)

            frame_img = base_rgb.copy()
            frame_img.paste(Image.fromarray((patch * 255).astype(np.uint8), "RGB"), (px_x0, px_y0))

            # Draw crisp 5 um scale bar pill on top of the animated patch so clouds never obscure it
            overlay = Image.new("RGBA", frame_img.size, (0, 0, 0, 0))
            odraw = ImageDraw.Draw(overlay)
            pill_bg = (13, 17, 23, 195) if is_dark else (255, 255, 255, 210)
            pill_fg = (230, 237, 243, 255) if is_dark else (31, 35, 40, 255)
            bar_w = int(round(5.0 * um_to_px))
            bx0, by0 = px_x0 + 12, px_y1 - 30
            odraw.rounded_rectangle([bx0 - 6, by0 - 4, bx0 + bar_w + 48, by0 + 20], radius=5, fill=pill_bg)
            odraw.line([(bx0, by0 + 9), (bx0 + bar_w, by0 + 9)], fill=pill_fg, width=3)
            odraw.text((bx0 + bar_w + 7, by0 + 1), "5 µm", font=scale_font, fill=pill_fg)
            frame_img = Image.alpha_composite(frame_img.convert("RGBA"), overlay).convert("RGB")

            # Draw synchronized cursor line & dots on right plot (strictly y in [0, 1], clear of top legend)
            draw = ImageDraw.Draw(frame_img)
            cx_plot = rx0 + q_now * (rx1 - rx0)
            cursor_col = (245, 184, 65) if is_dark else (199, 125, 10)
            draw.line([(cx_plot, ry0), (cx_plot, ry1)], fill=cursor_col, width=2)

            lut_idx = min(255, int(round(q_now * 255)))
            dot_cols = [
                (245, 184, 65) if is_dark else (199, 125, 10),
                (57, 197, 207) if is_dark else (10, 132, 144),
                (188, 140, 255) if is_dark else (130, 80, 223),
            ]
            for s_idx in range(3):
                py_dot = ry1 - lut[lut_idx, s_idx] * (ry1 - ry0)
                r = 5
                draw.ellipse([cx_plot - r, py_dot - r, cx_plot + r, py_dot + r],
                             fill=dot_cols[s_idx], outline=(13, 17, 23) if is_dark else (255, 255, 255), width=2)

            frames.append(frame_img)

        out_path = OUT / f"crystal_development_{theme_name}.webp"
        frames[0].save(
            out_path,
            save_all=True,
            append_images=frames[1:],
            duration=1000 // fps,
            loop=0,
            quality=78,
            method=5,
            minimize_size=True,
        )
        print(f"Wrote {out_path.name} ({out_path.stat().st_size // 1024} KB, {bw}x{bh}, {len(frames)} frames)")


# ---------------------------------------------------------------------------
# Animation 3: Clipped Single-Frame RAW vs GPU Bayer / HDR Highlight Headroom
# ---------------------------------------------------------------------------
def linear_to_srgb(x):
    x = np.clip(x, 0.0, 1.0)
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * np.power(x, 1.0 / 2.4) - 0.055)


def make_highlight_headroom_animation():
    """Animated comparison of clipped single-frame RAW vs unclipped HDR / GPU Bayer
    entering Portra 400's actual PCHIP H&D shoulder (with warm tungsten specular light)."""
    portra = load_json("Packs/KodakStarterPack/Stocks/portra_400.latentstock")
    mid_log_e = float(portra["midGrayLogE"])
    hd = [PchipInterpolator(portra["hdLogE"][c], portra["hdDensity"][c]) for c in range(3)]
    dmin = [float(np.min(portra["hdDensity"][c])) for c in range(3)]
    lo_x = [float(portra["hdLogE"][c][0]) for c in range(3)]
    hi_x = [float(portra["hdLogE"][c][-1]) for c in range(3)]

    def eval_net_d(log_e, ch):
        return np.maximum(0.0, hd[ch](np.clip(log_e, lo_x[ch], hi_x[ch])) - dmin[ch])

    # Midtone gamma & mid-gray net density for realistic scanner positive inversion
    mid_d = np.array([float(eval_net_d(mid_log_e, c)) for c in range(3)])
    gamma = np.array([
        float((eval_net_d(mid_log_e + 0.30103, c) - eval_net_d(mid_log_e - 0.30103, c)) / 0.60206)
        for c in range(3)
    ])

    def film_scan_rgb(lin_rgb):
        """Pass linear exposure RGB (0.18 = mid-gray) through Portra 400 H&D + scanner ceiling."""
        e_rel = np.maximum(lin_rgb / 0.18, 1e-6)
        log_e = np.log10(e_rel) + mid_log_e
        out = np.zeros_like(lin_rgb)
        for c in range(3):
            d = eval_net_d(log_e[..., c], c)
            stops = (d - mid_d[c]) / max(gamma[c], 0.25)
            val = 0.18 * np.power(10.0, np.clip(stops, -4.0, 3.0))
            out[..., c] = val / (1.0 + np.maximum(val - 0.85, 0.0) * 0.22)
        return linear_to_srgb(np.clip(out, 0.0, 1.0))

    # Warm golden-hour highlight ratio (R strongest -> clips first in camera sensor!)
    warm_chroma = np.array([1.00, 0.54, 0.22], dtype=np.float64)
    ev_curve = np.linspace(-2.0, 8.0, 360)
    x_log = mid_log_e + ev_curve * math.log10(2.0)

    fps = 16
    n_frames = 64  # 4.0s loop

    for theme_name, t in THEMES.items():
        is_dark = (theme_name == "dark")
        fig = plt.figure(figsize=(10.2, 4.35), dpi=116)
        fig.patch.set_facecolor(t["bg"])
        gs = fig.add_gridspec(1, 2, width_ratios=[1.12, 1.05], left=0.05, right=0.97, top=0.86, bottom=0.14, wspace=0.22)
        ax1 = fig.add_subplot(gs[0, 0])
        ax2 = fig.add_subplot(gs[0, 1])

        # Left panel: visual specular highlight dome + ramp comparison canvas
        ax1.set_facecolor(t["card"])
        for spine in ax1.spines.values():
            spine.set_color(t["border"])
        ax1.set_xlim(0, 10)
        ax1.set_ylim(0, 6.2)
        ax1.set_xticks([])
        ax1.set_yticks([])
        ax1.set_title("A. Specular Highlight Roll-Off (Portra 400 Shoulder)", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax1.text(0.35, 5.72, "Hard-Clipped RAW  (--highlights clip)", fontsize=7.6, color=t["red"], fontweight="bold", va="center")
        ax1.text(0.35, 2.88, "GPU Bayer / Bracket HDR  (unclipped radiance)", fontsize=7.6, color=t["green"], fontweight="bold", va="center")
        ax1.text(0.35, 0.24, "Same warm specular source sweeping +0 to +6.5 EV above middle gray", fontsize=7.1, color=t["muted"])

        # Right panel: Portra 400 H&D shoulder with sensor clip wall & horizontal clamped plateau
        style_axes(ax2, t)
        d_r_curve = eval_net_d(x_log, 0)
        d_g_curve = eval_net_d(x_log, 1)
        d_b_curve = eval_net_d(x_log, 2)
        clip_ev = math.log2(1.0 / 0.18)  # +2.47 EV above 18% gray
        d_clip_val = float(eval_net_d(mid_log_e + clip_ev * math.log10(2.0), 0))

        ax2.plot(ev_curve, d_r_curve, color=t["red"], lw=2.2, label="Red layer (HDR shoulder)")
        ax2.plot(ev_curve, d_g_curve, color=t["green"], lw=1.6, alpha=0.85, label="Green layer")
        ax2.plot(ev_curve, d_b_curve, color=t["blue"], lw=1.6, alpha=0.85, label="Blue layer")
        # Show the flat clamped Red density plateau when RAW clips at +2.5 EV
        ev_post = ev_curve[ev_curve >= clip_ev]
        ax2.plot(ev_post, np.full_like(ev_post, d_clip_val), color=t["red"], lw=1.8, ls="--", alpha=0.85, label="Clipped RAW ceiling (flat)")

        ax2.axvline(clip_ev, color=t["red"], lw=1.1, ls=":", alpha=0.8)
        ax2.axvspan(clip_ev, 8.0, color=t["red"], alpha=0.06)
        ax2.text(clip_ev + 0.15, 0.14, "RAW clip\n(+2.5 EV)", fontsize=7.2, color=t["red"], fontweight="bold", va="bottom")
        ax2.text(5.8, 2.52,
                 "True shoulder\nroll-off", fontsize=7.2, color=t["green"], fontweight="bold", ha="center", va="bottom")

        ax2.set_title("B. Operating Point on Portra 400 H&D Shoulder", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax2.set_xlabel("Scene Radiance Relative to 18% Middle Gray (EV)", fontsize=8.7)
        ax2.set_ylabel("Net Film Optical Density (ΔD)", fontsize=8.7)
        ax2.set_xlim(-2.0, 8.0)
        ax2.set_ylim(0.0, 3.05)
        leg = ax2.legend(loc="upper left", fontsize=7.0, frameon=True,
                         facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg.get_frame().set_alpha(0.92)

        fig.canvas.draw()
        w_px, h_px = fig.canvas.get_width_height()
        base_img = fig_to_pil(fig, dpi=116)
        bw, bh = base_img.size
        sx, sy = bw / w_px, bh / h_px

        def box_px(ax, x0, y0, x1, y1):
            p0 = ax.transData.transform((x0, y0))
            p1 = ax.transData.transform((x1, y1))
            return (
                int(round(p0[0] * sx)),
                int(round((h_px - p1[1]) * sy)),
                int(round(p1[0] * sx)),
                int(round((h_px - p0[1]) * sy)),
            )

        def pt_px(ax, x, y):
            p = ax.transData.transform((x, y))
            return (p[0] * sx, (h_px - p[1]) * sy)

        top_box = box_px(ax1, 0.35, 3.35, 9.65, 5.38)
        bot_box = box_px(ax1, 0.35, 0.62, 9.65, 2.56)
        hdr_row_y = pt_px(ax1, 9.65, 5.72)[1]
        tw, th = top_box[2] - top_box[0], top_box[3] - top_box[1]
        bw_box, bh_box = bot_box[2] - bot_box[0], bot_box[3] - bot_box[1]

        def make_strip_scene(w_s, h_s):
            yy, xx = np.mgrid[0:h_s, 0:w_s].astype(np.float64)
            u = xx / max(w_s - 1, 1)
            v = (yy / max(h_s - 1, 1)) - 0.5
            # Left 65%: smooth ramp from -2 EV up to peak; right 35%: bright specular orb
            ramp = np.power(2.0, -2.0 + 2.0 * (u / 0.64))
            cx, cy = 0.83, 0.0
            rad = np.hypot((u - cx) * (w_s / h_s), v - cy)
            orb = 0.05 + 2.4 * np.exp(-0.5 * (rad / 0.25) ** 2)
            blend = 1.0 / (1.0 + np.exp(-(u - 0.66) / 0.015))
            return (1.0 - blend) * ramp + blend * orb, u, blend

        base_field_t, u_t, blend_t = make_strip_scene(tw, th)
        base_field_b, u_b, blend_b = make_strip_scene(bw_box, bh_box)

        try:
            hud_font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 12)
            tag_font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 11)
        except Exception:
            hud_font = ImageFont.load_default()
            tag_font = hud_font

        # Filmic highlight tone-compression so HDR retains smooth warm golden-cream roll-off
        # while sensor-clipped RAW clearly breaks into a harsh yellow ring + flat white plateau.
        def film_scan_highlight_view(lin_rgb, clip_sensor):
            if clip_sensor:
                lin_rgb = np.minimum(lin_rgb, 1.0)
            e_rel = np.maximum(lin_rgb / 0.18, 1e-6)
            log_e = np.log10(e_rel) + mid_log_e
            out = np.zeros_like(lin_rgb)
            for c in range(3):
                d = eval_net_d(log_e[..., c], c)
                # Normalized optical print/scan response compressing the 6-stop shoulder into [0, 1]
                stops = (d - mid_d[c]) / max(gamma[c], 0.25)
                val = 0.18 * np.power(10.0, np.clip(stops, -4.0, 4.0))
                # Soft optical print shoulder roll-off (like 2383 / RA-4) so +6 EV stays distinguishable
                out[..., c] = val / (1.0 + 0.55 * val)
            if clip_sensor:
                # Visually highlight the hard flat-white digital clip ceiling when all channels hit 1.0
                clipped_r = lin_rgb[..., 0] >= 0.999
                clipped_g = lin_rgb[..., 1] >= 0.999
                # Hard digital clipping pulls RGB abruptly toward flat harsh white/yellow
                out[..., 0] = np.where(clipped_r, np.maximum(out[..., 0], 0.94), out[..., 0])
                out[..., 1] = np.where(clipped_g, np.maximum(out[..., 1], 0.94), out[..., 1])
                out[..., 2] = np.where(clipped_r & clipped_g & (lin_rgb[..., 2] >= 0.999), 0.97, out[..., 2])
            return linear_to_srgb(np.clip(out * 1.15, 0.0, 1.0))

        base_rgb = base_img.convert("RGB")
        frames = []
        for fi in range(n_frames):
            # Smooth sweep peak EV from +0.5 to +6.5 EV and back
            phase = fi / n_frames
            if phase < 0.60:
                ev_peak = 0.5 + 6.0 * smoothstep(phase / 0.60)
            elif phase < 0.80:
                ev_peak = 6.5
            else:
                ev_peak = 0.5 + 6.0 * (1.0 - smoothstep((phase - 0.80) / 0.20))

            gain = 2.0 ** ev_peak

            def render_strip(field, u_arr, blend_arr, clip_sensor):
                scale = (1.0 - blend_arr) * np.power(2.0, ev_peak * np.clip(u_arr / 0.64, 0.0, 1.0)) + blend_arr * gain
                lin_lum = 0.18 * field * scale
                rgb = lin_lum[..., None] * warm_chroma[None, None, :]
                return (film_scan_highlight_view(rgb, clip_sensor) * 255).astype(np.uint8)

            strip_clip = render_strip(base_field_t, u_t, blend_t, clip_sensor=True)
            strip_hdr = render_strip(base_field_b, u_b, blend_b, clip_sensor=False)

            frame = base_rgb.copy()
            frame.paste(Image.fromarray(strip_clip, "RGB"), (top_box[0], top_box[1]))
            frame.paste(Image.fromarray(strip_hdr, "RGB"), (bot_box[0], bot_box[1]))

            draw = ImageDraw.Draw(frame)
            border_c = (48, 54, 61) if is_dark else (208, 215, 222)
            draw.rectangle(top_box, outline=border_c, width=1)
            draw.rectangle(bot_box, outline=border_c, width=1)

            # Tightly fitted live EV badge right-aligned on the header row (zero overlap with strip!)
            pill_bg = (22, 27, 34) if is_dark else (255, 255, 255)
            pill_fg = (245, 184, 65) if is_dark else (188, 76, 0)
            badge = f"Peak: +{ev_peak:.1f} EV"
            bb = draw.textbbox((0, 0), badge, font=hud_font)
            bw_pill = (bb[2] - bb[0]) + 14
            bh_pill = (bb[3] - bb[1]) + 8
            px1 = top_box[2]
            py0 = int(round(hdr_row_y - bh_pill * 0.5))
            draw.rounded_rectangle([px1 - bw_pill, py0, px1, py0 + bh_pill], radius=4, fill=pill_bg, outline=border_c)
            draw.text((px1 - bw_pill + 7, py0 + 3), badge, font=hud_font, fill=pill_fg)

            # Right panel: plot moving markers on Red channel (HDR glides into shoulder; Clipped stays flat on dashed ceiling!)
            ev_hdr_r = min(7.7, ev_peak)
            d_hdr_r = float(eval_net_d(mid_log_e + ev_hdr_r * math.log10(2.0), 0))
            d_clip_r = d_clip_val if ev_hdr_r > clip_ev else d_hdr_r

            p_hdr = pt_px(ax2, ev_hdr_r, d_hdr_r)
            p_clip = pt_px(ax2, ev_hdr_r, d_clip_r)
            outline_c = (13, 17, 23) if is_dark else (255, 255, 255)
            col_hdr = (63, 185, 80) if is_dark else (26, 127, 55)
            col_clip = (255, 107, 107) if is_dark else (207, 34, 46)

            r_dot = 6
            # Vertical connector when diverged past clip_ev
            if ev_hdr_r > clip_ev + 0.15:
                draw.line([(p_hdr[0], p_hdr[1]), (p_clip[0], p_clip[1])], fill=col_clip, width=2)
            draw.ellipse([p_hdr[0] - r_dot, p_hdr[1] - r_dot, p_hdr[0] + r_dot, p_hdr[1] + r_dot],
                         fill=col_hdr, outline=outline_c, width=2)
            draw.ellipse([p_clip[0] - r_dot, p_clip[1] - r_dot, p_clip[0] + r_dot, p_clip[1] + r_dot],
                         fill=col_clip, outline=outline_c, width=2)
            if ev_hdr_r > clip_ev + 0.55:
                draw.text((p_hdr[0] - 12, p_hdr[1] - 20), "HDR", font=tag_font, fill=col_hdr)
                draw.text((p_clip[0] - 22, p_clip[1] + 9), "Clamped", font=tag_font, fill=col_clip)

            frames.append(frame)

        out_path = OUT / f"highlight_headroom_{theme_name}.webp"
        frames[0].save(
            out_path,
            save_all=True,
            append_images=frames[1:],
            duration=1000 // fps,
            loop=0,
            quality=82,
            method=5,
            minimize_size=True,
        )
        print(f"Wrote {out_path.name} ({out_path.stat().st_size // 1024} KB, {bw}x{bh}, {len(frames)} frames)")


# ---------------------------------------------------------------------------
# Animation 4: Kron-Halm Reciprocity Failure (1/125 s -> 60 s)
# ---------------------------------------------------------------------------
def make_reciprocity_animation():
    """Animated comparison of Kron-Halm low-intensity reciprocity failure across shutter time
    using Latent's exact color-negative exponents [0.18, 0.14, 0.21] and alpha = 0.35."""
    portra = load_json("Packs/KodakStarterPack/Stocks/portra_400.latentstock")
    mid_log_e = float(portra["midGrayLogE"])
    hd = [PchipInterpolator(portra["hdLogE"][c], portra["hdDensity"][c]) for c in range(3)]
    dmin = [float(np.min(portra["hdDensity"][c])) for c in range(3)]
    lo_x = [float(portra["hdLogE"][c][0]) for c in range(3)]
    hi_x = [float(portra["hdLogE"][c][-1]) for c in range(3)]

    def eval_net_d(log_e, ch):
        return np.maximum(0.0, hd[ch](np.clip(log_e, lo_x[ch], hi_x[ch])) - dmin[ch])

    mid_d = np.array([float(eval_net_d(mid_log_e, c)) for c in range(3)])
    gamma = np.array([
        float((eval_net_d(mid_log_e + 0.30103, c) - eval_net_d(mid_log_e - 0.30103, c)) / 0.60206)
        for c in range(3)
    ])

    onset = 0.5
    exps = np.array([0.18, 0.14, 0.21], dtype=np.float64)
    alpha = 0.35

    def rlf_loss_stops(ev_arr, shutter_s):
        """Exact port of FilmMacro.metal applyReciprocity, returned in EV stops lost (positive)."""
        if shutter_s <= onset:
            return np.zeros((len(ev_arr), 3), dtype=np.float64)
        low_time_log = math.log10(shutter_s / onset)
        low_ramp = min(1.0, low_time_log / 0.30103)
        log_e_rel = ev_arr * math.log10(2.0)
        xi = low_time_log - alpha * np.clip(log_e_rel, -2.5, 2.5)
        soft_xi = 0.5 * (xi + np.sqrt(xi * xi + 0.04))
        loss_log_e = soft_xi[:, None] * exps[None, :] * low_ramp
        return loss_log_e / math.log10(2.0)

    ev_steps = np.array([-3.0, -2.0, -1.0, 0.0, 1.0, 2.0, 3.0], dtype=np.float64)
    ev_curve = np.linspace(-3.5, 3.5, 200)

    fps = 16
    n_frames = 64  # 4.0s loop

    for theme_name, t in THEMES.items():
        is_dark = (theme_name == "dark")
        fig = plt.figure(figsize=(10.2, 4.35), dpi=116)
        fig.patch.set_facecolor(t["bg"])
        gs = fig.add_gridspec(1, 2, width_ratios=[1.12, 1.05], left=0.05, right=0.97, top=0.86, bottom=0.14, wspace=0.22)
        ax1 = fig.add_subplot(gs[0, 0])
        ax2 = fig.add_subplot(gs[0, 1])

        ax1.set_facecolor(t["card"])
        for spine in ax1.spines.values():
            spine.set_color(t["border"])
        ax1.set_xlim(0, 10)
        ax1.set_ylim(0, 6.2)
        ax1.set_xticks([])
        ax1.set_yticks([])
        ax1.set_title("A. Neutral 7-Stop Wedge: Reference vs. Long Exposure", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax1.text(0.35, 5.70, "Reference Exposure  (1/125 s — zero reciprocity loss)", fontsize=7.6, color=t["muted"], fontweight="bold", va="center")
        ax1.text(0.35, 3.04, "Kron–Halm Reciprocity  (shadow loss + green/cyan shift)", fontsize=7.5, color=t["cyan"], fontweight="bold", va="center")

        # Label the 7 stops below the bottom wedge
        for idx, ev in enumerate(ev_steps):
            cx = 0.35 + (idx + 0.5) * (9.30 / len(ev_steps))
            lbl = "0 EV" if ev == 0 else f"{ev:+.0f}"
            ax1.text(cx, 0.42, lbl, fontsize=7.2, color=t["muted"], ha="center")
        ax1.text(5.0, 0.08, r"Scene Tone (Shadows $\rightarrow$ Middle Gray $\rightarrow$ Highlights)", fontsize=7.3, color=t["muted"], ha="center")

        # Right panel: live loss curves in stops vs scene tone
        style_axes(ax2, t)
        ax2.set_title("B. Per-Channel Exposure Loss  (ΔEV vs. Scene Tone)", fontsize=10, fontweight="bold", pad=10, loc="left", color=t["fg"])
        ax2.set_xlabel("Scene Tone Relative to 18% Middle Gray (EV)", fontsize=8.7)
        ax2.set_ylabel("Effective Exposure Lost (EV stops)", fontsize=8.7)
        ax2.set_xlim(-3.5, 3.5)
        ax2.set_ylim(0.0, 2.35)
        # Static reference dashed lines at 60 s so axes feel grounded
        loss_60 = rlf_loss_stops(ev_curve, 60.0)
        ax2.plot(ev_curve, loss_60[:, 2], color=t["blue"], lw=1.0, ls=":", alpha=0.35)
        ax2.plot(ev_curve, loss_60[:, 0], color=t["red"], lw=1.0, ls=":", alpha=0.35)
        ax2.plot(ev_curve, loss_60[:, 1], color=t["green"], lw=1.0, ls=":", alpha=0.35)
        ax2.text(-3.35, float(loss_60[0, 2]) + 0.06, "60 s max envelope", fontsize=7.0, color=t["muted"])

        # Legend entries (fake handles matching live drawn lines)
        ax2.plot([], [], color=t["blue"], lw=2.3, label="Blue layer  ($p_B = 0.21$ — most loss)")
        ax2.plot([], [], color=t["red"], lw=2.3, label="Red layer   ($p_R = 0.18$)")
        ax2.plot([], [], color=t["green"], lw=2.3, label="Green layer ($p_G = 0.14$ — least loss)")
        leg = ax2.legend(loc="upper right", fontsize=7.1, frameon=True,
                         facecolor=t["bg"], edgecolor=t["border"], labelcolor=t["fg"])
        leg.get_frame().set_alpha(0.92)

        fig.canvas.draw()
        w_px, h_px = fig.canvas.get_width_height()
        base_img = fig_to_pil(fig, dpi=116)
        bw, bh = base_img.size
        sx, sy = bw / w_px, bh / h_px

        def box_px(ax, x0, y0, x1, y1):
            p0 = ax.transData.transform((x0, y0))
            p1 = ax.transData.transform((x1, y1))
            return (
                int(round(p0[0] * sx)),
                int(round((h_px - p1[1]) * sy)),
                int(round(p1[0] * sx)),
                int(round((h_px - p0[1]) * sy)),
            )

        def pt_px(ax, x, y):
            p = ax.transData.transform((x, y))
            return (p[0] * sx, (h_px - p[1]) * sy)

        top_box = box_px(ax1, 0.35, 3.55, 9.65, 5.38)
        bot_box = box_px(ax1, 0.35, 0.82, 9.65, 2.66)
        shutter_row_y = pt_px(ax1, 9.65, 3.04)[1]
        ax2_box = box_px(ax2, -3.5, 0.0, 3.5, 2.35)

        def patch_rgb_for_ev(ev_val, loss_ev_rgb):
            out = np.zeros(3)
            for c in range(3):
                log_e = mid_log_e + (ev_val - loss_ev_rgb[c]) * math.log10(2.0)
                d = float(eval_net_d(log_e, c))
                stops = (d - mid_d[c]) / max(gamma[c], 0.25)
                val = 0.18 * (10.0 ** max(-4.0, min(3.0, stops)))
                val = val / (1.0 + max(val - 0.85, 0.0) * 0.22)
                out[c] = val
            srgb = linear_to_srgb(np.clip(out, 0.0, 1.0))
            return tuple(int(round(v * 255)) for v in srgb)

        try:
            hud_font = ImageFont.truetype("/System/Library/Fonts/SFNS.ttf", 12)
        except Exception:
            hud_font = ImageFont.load_default()

        # Pre-draw static reference top wedge onto base_rgb
        base_rgb = base_img.convert("RGB")
        bdraw = ImageDraw.Draw(base_rgb)
        border_c = (48, 54, 61) if is_dark else (208, 215, 222)
        n_s = len(ev_steps)
        seg_w = (top_box[2] - top_box[0]) / n_s
        for idx, ev in enumerate(ev_steps):
            x0 = int(round(top_box[0] + idx * seg_w))
            x1 = int(round(top_box[0] + (idx + 1) * seg_w))
            col = patch_rgb_for_ev(ev, np.zeros(3))
            bdraw.rectangle([x0, top_box[1], x1, top_box[3]], fill=col, outline=border_c, width=1)

        col_r = (255, 107, 107) if is_dark else (207, 34, 46)
        col_g = (63, 185, 80) if is_dark else (26, 127, 55)
        col_b = (88, 166, 255) if is_dark else (9, 105, 218)

        frames = []
        for fi in range(n_frames):
            # Sweep shutter log-time smoothly from 1/125 s (0.008 s) -> 60 s -> hold -> reset
            phase = fi / n_frames
            if phase < 0.65:
                f = smoothstep(phase / 0.65)
            elif phase < 0.83:
                f = 1.0
            else:
                f = 1.0 - smoothstep((phase - 0.83) / 0.17)
            shutter = 0.008 * ((60.0 / 0.008) ** f)

            frame = base_rgb.copy()
            draw = ImageDraw.Draw(frame)

            # Bottom wedge with live reciprocity failure
            step_losses = rlf_loss_stops(ev_steps, shutter)
            for idx, ev in enumerate(ev_steps):
                x0 = int(round(bot_box[0] + idx * seg_w))
                x1 = int(round(bot_box[0] + (idx + 1) * seg_w))
                col = patch_rgb_for_ev(ev, step_losses[idx])
                draw.rectangle([x0, bot_box[1], x1, bot_box[3]], fill=col, outline=border_c, width=1)

            # Tightly fitted live shutter badge right-aligned on the header row (zero overlap with swatches!)
            if shutter < 0.5:
                s_lbl = f"1/{max(2, int(round(1.0 / shutter)))} s"
            elif shutter < 10.0:
                s_lbl = f"{shutter:.1f} s"
            else:
                s_lbl = f"{shutter:.0f} s"
            pill_bg = (22, 27, 34) if is_dark else (255, 255, 255)
            pill_fg = (57, 197, 207) if is_dark else (10, 132, 144)
            bb = draw.textbbox((0, 0), s_lbl, font=hud_font)
            bw_pill = (bb[2] - bb[0]) + 14
            bh_pill = (bb[3] - bb[1]) + 8
            px1 = bot_box[2]
            py0 = int(round(shutter_row_y - bh_pill * 0.5))
            draw.rounded_rectangle([px1 - bw_pill, py0, px1, py0 + bh_pill], radius=4, fill=pill_bg, outline=border_c)
            draw.text((px1 - bw_pill + 7, py0 + 3), s_lbl, font=hud_font, fill=pill_fg)

            # Right panel: crisp 3x supersampled antialiased live curves (skipped below onset so zero y=0 hairline!)
            if shutter > onset * 1.02:
                losses = rlf_loss_stops(ev_curve, shutter)
                ss = 3
                aw = ax2_box[2] - ax2_box[0]
                ah = ax2_box[3] - ax2_box[1]
                ov_hi = Image.new("RGBA", (aw * ss, ah * ss), (0, 0, 0, 0))
                od = ImageDraw.Draw(ov_hi)
                for c_idx, col_line in ((2, col_b), (0, col_r), (1, col_g)):
                    pts = []
                    for k in range(0, len(ev_curve), 2):
                        px, py = pt_px(ax2, ev_curve[k], losses[k, c_idx])
                        pts.append(((px - ax2_box[0]) * ss, (py - ax2_box[1]) * ss))
                    od.line(pts, fill=col_line + (255,), width=3 * ss, joint="curve")
                ov = ov_hi.resize((aw, ah), Image.LANCZOS)
                frame = frame.convert("RGBA")
                frame.alpha_composite(ov, (ax2_box[0], ax2_box[1]))
                frame = frame.convert("RGB")

            frames.append(frame)

        out_path = OUT / f"reciprocity_failure_{theme_name}.webp"
        frames[0].save(
            out_path,
            save_all=True,
            append_images=frames[1:],
            duration=1000 // fps,
            loop=0,
            quality=82,
            method=5,
            minimize_size=True,
        )
        print(f"Wrote {out_path.name} ({out_path.stat().st_size // 1024} KB, {bw}x{bh}, {len(frames)} frames)")


if __name__ == "__main__":
    make_spectral_exposure()
    make_sensitometry_dir()
    make_spectral_readout()
    make_emulsion_halation_animation()
    make_crystal_development_animation()
    make_highlight_headroom_animation()
    make_reciprocity_animation()
    print("All methodology figures generated successfully.")
