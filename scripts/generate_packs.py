#!/usr/bin/env python3
"""
Latent Add-on Pack Generator
============================
Converts MIT-licensed digitized film & print paper datasheets from
`JanLohse/spectral_film_lut` into Latent `.latentstock` and `.latentpaper`
add-on packs ready for drag-and-drop import or GitHub Releases. Every profile is
checked against the app's main limits before anything is written.

Requires only Python 3.10+ and NumPy (no PySide6, colour-science, or SciPy).

Usage:
  python3 scripts/generate_packs.py --out Packs/Generated
  python3 scripts/generate_packs.py --source /path/to/spectral_film_lut --out Packs/Generated
  python3 scripts/generate_packs.py --list

To check a run by hand, copy the contents of the packs' Stocks and Papers folders
into <dir>/Stocks and <dir>/Papers. `filmsim-cli stocks --addons-dir <dir>` must list
them all without a warning, and an evenly lit 18% grey image rendered with
`--stock <id> --readout print:<id> --halation 0 --grain-mode none` must stay neutral.
"""

from __future__ import annotations

import argparse
import copy
import importlib.util
import json
import math
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import types
from dataclasses import dataclass
from typing import Any

import numpy as np

UPSTREAM_REPO = "https://github.com/JanLohse/spectral_film_lut.git"
# How each film looks in Latent, by film ID, written from measurements of its renders (docs/specs/stock-inspector.md).
LOOKS = json.loads((pathlib.Path(__file__).parent / "stock_descriptions.json").read_text(encoding="utf-8"))
WAVELENGTHS = np.arange(380.0, 780.1, 5.0, dtype=np.float64)  # 81 bands, 380-780 nm
BAND_COUNT = 81

# CIE 1931 2-degree X, Y and Z on 380-780 nm (5 nm) for print-paper neutral mid-gray calibration.
CIE_X_81 = np.array(
    [
        0.001368, 0.002236, 0.004243, 0.007650, 0.014310, 0.023190, 0.043510, 0.077630,
        0.134380, 0.214770, 0.283900, 0.328500, 0.348280, 0.348060, 0.336200, 0.318700,
        0.290800, 0.251100, 0.195360, 0.142100, 0.095640, 0.057950, 0.032010, 0.014700,
        0.004900, 0.002400, 0.009300, 0.029100, 0.063270, 0.109600, 0.165500, 0.225750,
        0.290400, 0.359700, 0.433450, 0.512050, 0.594500, 0.678400, 0.762100, 0.842500,
        0.916300, 0.978600, 1.026300, 1.056700, 1.062200, 1.045600, 1.002600, 0.938400,
        0.854450, 0.751400, 0.642400, 0.541900, 0.447900, 0.360800, 0.283500, 0.218700,
        0.164900, 0.121200, 0.087400, 0.063600, 0.046770, 0.032900, 0.022700, 0.015840,
        0.011359, 0.008111, 0.005790, 0.004110, 0.002899, 0.002049, 0.001440, 0.001000,
        0.000690, 0.000476, 0.000332, 0.000235, 0.000166, 0.000117, 0.000083, 0.000059,
        0.000041,
    ],
    dtype=np.float64,
)

CIE_Z_81 = np.array(
    [
        0.006450, 0.010550, 0.020050, 0.036210, 0.067850, 0.110200, 0.207400, 0.371300,
        0.645600, 1.039050, 1.385600, 1.622960, 1.747060, 1.782600, 1.772110, 1.744100,
        1.669200, 1.528100, 1.287640, 1.041900, 0.812950, 0.616200, 0.465180, 0.353300,
        0.272000, 0.212300, 0.158200, 0.111700, 0.078250, 0.057250, 0.042160, 0.029840,
        0.020300, 0.013400, 0.008750, 0.005750, 0.003900, 0.002750, 0.002100, 0.001800,
        0.001650, 0.001400, 0.001100, 0.001000, 0.000800, 0.000600, 0.000340, 0.000240,
        0.000190, 0.000100, 0.000050, 0.000030, 0.000020, 0.000010, 0.000000, 0.000000,
        0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000,
        0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000,
        0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000, 0.000000,
        0.000000,
    ],
    dtype=np.float64,
)

CIE_Y_81 = np.array(
    [
        0.000039, 0.000064, 0.000120, 0.000217, 0.000396, 0.000640, 0.001210, 0.002180,
        0.004000, 0.007300, 0.011600, 0.016840, 0.023000, 0.029800, 0.038000, 0.048000,
        0.060000, 0.073900, 0.090980, 0.112600, 0.139020, 0.169300, 0.208020, 0.258600,
        0.323000, 0.407300, 0.503000, 0.608200, 0.710000, 0.793200, 0.862000, 0.914850,
        0.954000, 0.980300, 0.994950, 1.000000, 0.995000, 0.978600, 0.952000, 0.915400,
        0.870000, 0.816300, 0.757000, 0.694900, 0.631000, 0.566800, 0.503000, 0.441200,
        0.381000, 0.321000, 0.265000, 0.217000, 0.175000, 0.138200, 0.107000, 0.081600,
        0.061000, 0.044580, 0.032000, 0.023200, 0.017000, 0.011920, 0.008210, 0.005723,
        0.004102, 0.002929, 0.002091, 0.001484, 0.001047, 0.000740, 0.000520, 0.000361,
        0.000249, 0.000172, 0.000120, 0.000085, 0.000060, 0.000042, 0.000030, 0.000021,
        0.000015,
    ],
    dtype=np.float64,
)

# ISO 5-3 Status A spectral products (R, G, B) for print-paper integral density calibration.
_STATUS_A_LOG10 = [
    {599: 2.298, 600: 2.568, 610: 4.638, 620: 5.000, 630: 4.871, 640: 4.604, 650: 4.286, 660: 3.900, 670: 3.551, 680: 3.165, 690: 2.776, 700: 2.383, 710: 1.970, 720: 1.551, 730: 1.141, 740: 0.741, 750: 0.341, 751: 0.301},
    {499: 1.430, 500: 1.650, 510: 3.822, 520: 4.782, 530: 5.000, 540: 4.906, 550: 4.644, 560: 4.221, 570: 3.609, 580: 2.766, 590: 1.579, 591: 1.409},
    {419: 3.222, 420: 3.602, 430: 4.819, 440: 5.000, 450: 4.912, 460: 4.620, 470: 4.040, 480: 2.989, 490: 1.566, 500: 0.165, 501: 0.015},
]


def _build_status_filters(raw_log10: list[dict[int, float]]) -> np.ndarray:
    rows = []
    for table in raw_log10:
        xs = np.array(sorted(table.keys()), dtype=np.float64)
        ys = np.array([table[k] for k in xs], dtype=np.float64)
        sl = (ys[1] - ys[0]) / (xs[1] - xs[0])
        sr = (ys[-1] - ys[-2]) / (xs[-1] - xs[-2])
        vals = np.empty(BAND_COUNT, dtype=np.float64)
        for i, wl in enumerate(WAVELENGTHS):
            if wl < xs[0]:
                lv = ys[0] + sl * (wl - xs[0])
            elif wl > xs[-1]:
                lv = ys[-1] + sr * (wl - xs[-1])
            else:
                lv = float(np.interp(wl, xs, ys))
            vals[i] = 10.0 ** max(lv, -30.0) if lv > -20.0 else 0.0
        rows.append(vals / max(float(np.sum(vals)), 1e-12))
    return np.stack(rows, axis=0)


STATUS_A_81 = _build_status_filters(_STATUS_A_LOG10)

# Generic C-41 CMY dye shapes, used only for a film or paper with neither its own dye curves nor a neutral curve
# to split. Its description then says so.
def _gaussian(x: np.ndarray, mu: float, sigma: float) -> np.ndarray:
    return np.exp(-0.5 * ((x - mu) / sigma) ** 2)


GENERIC_CMY_BASIS = np.stack(
    [
        # Cyan dye (absorbs red ~665 nm + minor blue tail)
        _gaussian(WAVELENGTHS, 668.0, 62.0) + 0.14 * _gaussian(WAVELENGTHS, 405.0, 35.0),
        # Magenta dye (absorbs green ~542 nm)
        _gaussian(WAVELENGTHS, 542.0, 44.0) + 0.06 * _gaussian(WAVELENGTHS, 420.0, 30.0),
        # Yellow dye (absorbs blue ~442 nm)
        _gaussian(WAVELENGTHS, 442.0, 38.0),
    ],
    axis=0,
)
GENERIC_CMY_BASIS /= np.max(GENERIC_CMY_BASIS, axis=1, keepdims=True)


GENERIC_DYES_NOTE = " Its datasheet gives no dye curves, so it uses generic ones."
SPLIT_DYES_NOTE = " Its dye curves are estimated from the datasheet's neutral and D-min curves."

# Films balanced for tungsten light that upstream leaves at its 5500 K default. Kodak lists 5248 (1952), 5250 (1959),
# 5247 (1974) and 5293 (1982 and 1992) as tungsten films: https://www.kodak.com/en/motion/page/chronology-of-film/
TUNGSTEN_KELVIN = {
    "kodak_5247_ii": 3200.0,
    "kodak_5248": 3200.0,
    "kodak_5250": 3200.0,
    "kodak_exr_200t_5293": 3200.0,
}

# Halo size for a film base of thickness d: 2 * d * tan(asin(1 / 1.49)) / 0.54 = 3.353 * d. Upstream has no base thickness,
# so every film gets 0.125 mm (Kodak's 35 mm acetate is 4.92 to 5 mil).
HALATION_RADIUS_MM = 0.42


def planckian_spectrum(kelvin: float) -> np.ndarray:
    lam_m = WAVELENGTHS * 1e-9
    c1 = 3.741771e-16
    c2 = 1.438776877e-2
    spd = c1 / (np.power(lam_m, 5.0) * np.expm1(c2 / (lam_m * max(kelvin, 1000.0))))
    return spd / max(float(spd[36]), 1e-12)  # normalize at 560 nm


def sanitize_id(raw: str) -> str:
    s = re.sub(r"[^a-z0-9]+", "_", raw.lower()).strip("_")
    return s or "custom_profile"


def install_stub_modules(source_root: pathlib.Path) -> type:
    """Install lightweight stubs for spectral_film_lut so data modules import cleanly with stdlib + numpy."""
    @dataclass
    class FilmData:
        name: str
        manufacturer: str
        film_type: str
        stage: str
        medium: str
        density_measure: str
        sensiometric_curve: list[dict[float, float]]
        year: int | None = None
        iso: int | None = None
        alias: str | None = None
        comment: str | None = None
        exposure_kelvin: int = 5500
        projection_kelvin: int = 6500
        exposure_base: int = 10
        rms: float | None = None
        lad: list[float] | None = None
        d_min_adjustment: bool | None = None
        log_sensitivity: list[dict[float, float]] | None = None
        sensitivity: Any = None
        spectral_density: list[dict[float, float]] | None = None
        d_ref_sd: dict[float, float] | None = None
        d_min_sd: dict[float, float] | None = None
        rms_curve: list[dict[float, float]] | None = None
        rms_density: list[dict[float, float]] | None = None
        mtf: list[dict[float, float]] | None = None

    data_root = source_root / "src" / "spectral_film_lut" / "data"
    pkg = types.ModuleType("spectral_film_lut")
    pkg.__path__ = [str(source_root / "src" / "spectral_film_lut")]
    core_pkg = types.ModuleType("spectral_film_lut.core")
    core_pkg.__path__ = [str(source_root / "src" / "spectral_film_lut" / "core")]
    dens_mod = types.ModuleType("spectral_film_lut.core.densiometry")
    dens_mod.DENSITY_MEASURE = str
    data_pkg = types.ModuleType("spectral_film_lut.data")
    data_pkg.__path__ = [str(data_root)]
    fd_mod = types.ModuleType("spectral_film_lut.data.film_data")
    fd_mod.FilmData = FilmData

    sys.modules["spectral_film_lut"] = pkg
    sys.modules["spectral_film_lut.core"] = core_pkg
    sys.modules["spectral_film_lut.core.densiometry"] = dens_mod
    sys.modules["spectral_film_lut.data"] = data_pkg
    sys.modules["spectral_film_lut.data.film_data"] = fd_mod

    for sub in ("negative_film", "bw_negative_film", "reversal_film", "positive_film", "print_film", "bw_print_film"):
        sub_pkg = types.ModuleType(f"spectral_film_lut.data.{sub}")
        sub_pkg.__path__ = [str(data_root / sub)]
        sys.modules[f"spectral_film_lut.data.{sub}"] = sub_pkg

    return FilmData


def discover_film_data(source_root: pathlib.Path, film_data_cls: type) -> list[tuple[str, str, Any]]:
    """Import all supported FilmData instances from negative_film, bw_negative_film, and print_film."""
    data_root = source_root / "src" / "spectral_film_lut" / "data"
    if not data_root.is_dir():
        raise RuntimeError(f"Expected spectral_film_lut data directory at {data_root}")

    subdirs = ["negative_film", "bw_negative_film", "print_film"]
    found: list[tuple[str, str, Any]] = []
    seen_ids: set[str] = set()

    for sub in subdirs:
        folder = data_root / sub
        if not folder.is_dir():
            continue
        for py_file in sorted(folder.glob("*.py")):
            if py_file.name == "__init__.py":
                continue
            mod_name = f"spectral_film_lut.data.{sub}.{py_file.stem}"
            spec = importlib.util.spec_from_file_location(mod_name, py_file)
            if spec is None or spec.loader is None:
                continue
            mod = importlib.util.module_from_spec(spec)
            try:
                spec.loader.exec_module(mod)
            except Exception as exc:
                print(f"  [skip] {py_file.relative_to(data_root)}: {exc}", file=sys.stderr)
                continue

            # Collect top-level FilmData objects (prefer base stock or explicit dev variants)
            candidates = [
                (attr, val)
                for attr, val in vars(mod).items()
                if isinstance(val, film_data_cls) and not attr.startswith("_")
            ]
            # If a B&W module defines both a base object and *_DEV_* variants, keep the primary default
            # (or 7-min / 5-min standard dev time) plus the distinct variants.
            for attr, fd in candidates:
                pid = sanitize_id(fd.name)
                if pid in seen_ids:
                    continue
                seen_ids.add(pid)
                found.append((sub, py_file.stem, fd))
    return found


def resample_log_sensitivity(curve_dict: dict[float, float]) -> np.ndarray:
    """Resample log10 spectral sensitivity onto 380-780 nm with smooth exponential tail decay."""
    pairs = sorted((float(k), float(v)) for k, v in curve_dict.items())
    xs = np.array([p[0] for p in pairs], dtype=np.float64)
    ys = np.array([p[1] for p in pairs], dtype=np.float64)
    if len(xs) < 2:
        return np.zeros(BAND_COUNT, dtype=np.float64)

    # Linear interpolation inside measured wavelength bounds; steep exponential drop outside bounds.
    left_slope = max((ys[1] - ys[0]) / max(xs[1] - xs[0], 1e-3), 0.04)
    right_slope = min((ys[-1] - ys[-2]) / max(xs[-1] - xs[-2], 1e-3), -0.04)

    out = np.empty(BAND_COUNT, dtype=np.float64)
    for i, wl in enumerate(WAVELENGTHS):
        if wl < xs[0]:
            log_val = ys[0] + left_slope * (wl - xs[0])
        elif wl > xs[-1]:
            log_val = ys[-1] + right_slope * (wl - xs[-1])
        else:
            log_val = float(np.interp(wl, xs, ys))
        out[i] = 10.0 ** max(log_val, -12.0)
    return out


def resample_density_spectrum(curve_dict: dict[float, float], clamp_zero: bool = False) -> np.ndarray:
    pairs = sorted((float(k), float(v)) for k, v in curve_dict.items())
    xs = np.array([p[0] for p in pairs], dtype=np.float64)
    ys = np.array([p[1] for p in pairs], dtype=np.float64)
    vals = np.interp(WAVELENGTHS, xs, ys)
    if clamp_zero:
        vals = np.maximum(vals, 0.0)
    return vals


# The next three functions are ported from spectral_film_lut (MIT License, Copyright (c) 2026 Jan Lohse):
# `gaussian_extrapolation` and `estimate_d_min_sd` in film_spectral.py, `construct_spectral_density` in densiometry.py.


def resample_with_gaussian_tails(curve_dict: dict[float, float]) -> np.ndarray:
    """Resample a density spectrum, continuing it outside the measured range as a Gaussian that fits its end slope."""
    vals = resample_density_spectrum(curve_dict)
    inside = np.flatnonzero((WAVELENGTHS >= min(curve_dict)) & (WAVELENGTHS <= max(curve_dict)))
    for edge, inner, outside in (
        (inside[0], inside[2], slice(0, inside[0])),
        (inside[-1], inside[-3], slice(inside[-1] + 1, None)),
    ):
        x, y = WAVELENGTHS[edge], vals[edge]
        slope = (y - vals[inner]) / (x - WAVELENGTHS[inner])
        if abs(slope) < 1e-9:
            continue
        if abs(y) < 0.001:
            y = math.copysign(0.001, y)
        d = 30.0 * slope / abs(y) ** 0.75
        fall = math.exp(-(d**2))
        width = y / slope * -2.0 * d * fall
        peak = y / max(fall, 1e-10)
        vals[outside] = peak * np.exp(-((WAVELENGTHS[outside] - (x - width * d)) ** 2) / max(width**2, 0.0001))
    return vals


def split_neutral_density(net_density: np.ndarray) -> np.ndarray:
    """Split a neutral's density above D-min into cyan, magenta and yellow at its two valleys, blended over about 20 nm."""

    def extreme(pick: Any, low: float, high: float) -> float:
        band = np.flatnonzero((WAVELENGTHS >= low) & (WAVELENGTHS <= high))
        return float(WAVELENGTHS[band[pick(net_density[band])]])

    red_peak = extreme(np.argmax, 600.0, 750.0)
    green_peak = extreme(np.argmax, 500.0, 600.0)
    blue_peak = extreme(np.argmax, 400.0, 500.0)
    blue_green = extreme(np.argmin, blue_peak, green_peak)
    green_red = extreme(np.argmin, green_peak, red_peak)
    shares = np.stack(
        [
            WAVELENGTHS >= green_red,
            (WAVELENGTHS > blue_green) & (WAVELENGTHS < green_red),
            WAVELENGTHS <= blue_green,
        ]
    ).astype(np.float64)
    kernel = _gaussian(np.arange(-80.0, 80.1, 5.0), 0.0, 20.0)
    kernel /= np.sum(kernel)
    pad = len(kernel) // 2
    blended = [np.convolve(np.pad(share, pad, mode="symmetric"), kernel, mode="valid") for share in shares]
    return np.stack(blended) * net_density


def subtract_base_density(curves: list[dict[float, float]]) -> list[dict[float, float]]:
    """Remove the base density that some print datasheets leave in every dye curve: the lower hull of the three curves."""
    hull: list[tuple[float, float]] = []
    for x, y in sorted((float(k), float(v)) for curve in curves for k, v in curve.items()):
        while len(hull) >= 2:
            (x0, y0), (x1, y1) = hull[-2], hull[-1]
            if (x1 - x0) * (y - y0) - (y1 - y0) * (x - x0) > 0:
                break
            hull.pop()
        hull.append((x, y))
    # The hull always touches the first and last sample, so those two say nothing about the base.
    xs, ys = np.array(hull[1:-1]).T

    def base(x: float) -> float:
        i = int(np.clip(np.searchsorted(xs, x), 1, len(xs) - 1))
        return float(ys[i - 1] + (ys[i] - ys[i - 1]) * (x - xs[i - 1]) / (xs[i] - xs[i - 1]))

    return [{x: y - base(x) + 0.005 for x, y in curve.items()} for curve in curves]


def clean_hd_curve(curve_dict: dict[float, float], exposure_base: int, ref_log_e: float) -> tuple[list[float], list[float]]:
    pairs = sorted((float(k), float(v)) for k, v in curve_dict.items())
    xs: list[float] = []
    ys: list[float] = []
    for raw_x, y in pairs:
        # log10(base**raw_x * 10**ref) computed in log space so large exponents can't overflow.
        x = raw_x if exposure_base == 10 else raw_x * math.log10(exposure_base) + ref_log_e
        if xs and x <= xs[-1] + 1e-5:
            continue
        xs.append(round(x, 4))
        ys.append(round(y, 4))
    return xs, ys


def fit_frieser_eberhard_mtf(
    mtf_list: list[dict[float, float]] | None,
    is_bw: bool,
) -> tuple[float, list[float], list[float], list[float], float, float]:
    """Fit per-channel [R, G, B] Frieser two-component scattering sigmas and >100% Eberhard CSF overshoot.

    Returns `(scalar_sigma_mm, core_sigma_rgb, flare_sigma_rgb, flare_weight_rgb, intra_strength, intra_sigma_mm)`.
    """
    default_core = [0.009, 0.009, 0.009] if is_bw else [0.0080, 0.0060, 0.0046]
    default_flare = [0.025, 0.025, 0.025] if is_bw else [0.022, 0.016, 0.012]
    default_flare_w = [0.055, 0.055, 0.055] if is_bw else [0.050, 0.038, 0.025]
    default_intra_str = 0.08 if is_bw else 0.08
    default_intra_sigma = 0.042 if is_bw else 0.036

    if not mtf_list:
        return (
            round(float(np.mean(default_core)), 4),
            default_core,
            default_flare,
            default_flare_w,
            default_intra_str,
            default_intra_sigma,
        )

    per_ch_sigma: list[float] = []
    overshoots: list[float] = []
    peak_freqs: list[float] = []

    for curve in mtf_list[:3]:
        if not isinstance(curve, dict) or len(curve) < 2:
            continue
        pairs = sorted((float(k), float(v)) for k, v in curve.items())
        freqs = np.array([p[0] for p in pairs], dtype=np.float64)
        vals = np.array([p[1] for p in pairs], dtype=np.float64)
        # Keep raw percent scale relative to DC (f -> 0 = 100%) so published >100% Eberhard peaks are preserved.
        dc_ref = 100.0 if float(np.max(vals)) > 2.0 else 1.0
        v_rel = vals / dc_ref

        peak_idx = int(np.argmax(v_rel))
        if v_rel[peak_idx] > 1.01 and freqs[peak_idx] >= 2.0:
            overshoots.append(float(v_rel[peak_idx] - 1.0))
            peak_freqs.append(float(freqs[peak_idx]))

        # Find 50% optical roll-off frequency past the Eberhard peak.
        post_f = freqs[peak_idx:]
        post_v = v_rel[peak_idx:]
        if len(post_f) >= 2 and post_v[-1] <= 0.5 <= post_v[0]:
            f50 = float(np.interp(0.5, post_v[::-1], post_f[::-1]))
            if f50 > 5.0:
                sigma = math.sqrt(math.log(2.0) / 2.0) / (math.pi * f50)
                per_ch_sigma.append(float(np.clip(sigma, 0.0038, 0.015)))

    if not per_ch_sigma:
        core_rgb = default_core
    elif is_bw or len(per_ch_sigma) == 1:
        s = per_ch_sigma[0]
        core_rgb = [s, s, s] if is_bw else [
            float(np.clip(s * 1.28, 0.004, 0.015)),
            s,
            float(np.clip(s * 0.76, 0.0038, 0.014)),
        ]
    elif len(per_ch_sigma) == 2:
        core_rgb = [per_ch_sigma[0], per_ch_sigma[1], float(np.clip(per_ch_sigma[1] * 0.80, 0.0038, 0.014))]
    else:
        core_rgb = per_ch_sigma[:3]

    core_rgb = [round(v, 4) for v in core_rgb]
    flare_rgb = [round(float(np.clip(v * 2.7, 0.010, 0.040)), 4) for v in core_rgb]
    if is_bw:
        flare_w = default_flare_w
    else:
        flare_w = [0.050, 0.038, 0.025]

    if overshoots:
        # CSF high-frequency gain ≈ 1 + gamma * e_intra; for typical gamma ≈ 0.7, e_intra ≈ overshoot / 0.7.
        intra_str = round(float(np.clip(np.mean(overshoots) / 0.70, 0.05, 0.16)), 3)
        f_pk = float(np.mean(peak_freqs))
        mean_opt = float(np.mean(core_rgb))
        intra_sigma = round(float(np.clip(1.0 / (4.0 * math.pi * math.pi * max(f_pk * f_pk * mean_opt, 1e-4)), 0.025, 0.060)), 4)
    else:
        intra_str = default_intra_str
        intra_sigma = default_intra_sigma

    return (
        round(float(np.mean(core_rgb)), 4),
        core_rgb,
        flare_rgb,
        flare_w,
        intra_str,
        intra_sigma,
    )


def calibrate_grain(
    rms: float | None,
    iso: int,
    is_bw: bool,
    rms_curve: list[dict[float, float]] | None = None,
    is_reversal: bool = False,
) -> dict[str, Any]:
    if rms is not None and rms > 0:
        target_rms = float(rms * 1000.0 if rms < 1.0 else rms)
    else:
        if is_bw:
            target_rms = 10.0 * ((max(iso, 25) / 100.0) ** 0.32)
        else:
            # As grainy as the calibration stock below at that stock's speed.
            target_rms = (8.0 if is_reversal else 4.8) * ((max(iso, 25) / 100.0) ** 0.28)
    target_rms = round(float(np.clip(target_rms, 2.5, 24.0)), 1)

    rms_slope: float | None = None
    channel_crystal_scale = [1.0, 1.0, 1.0]
    channel_radius_scale = [1.0, 1.0, 1.0]
    layer_targets: list[float] | None = None

    if rms_curve and isinstance(rms_curve, list):
        non_empty = [c for c in rms_curve if isinstance(c, dict) and len(c) >= 2]
        if non_empty:
            # Estimate density slope d(log10 RMS)/dD from the primary/green curve.
            ref_curve = non_empty[1] if len(non_empty) >= 3 else non_empty[0]
            xs = np.array(sorted(ref_curve.keys()), dtype=np.float64)
            ys = np.array([ref_curve[k] for k in xs], dtype=np.float64)
            ys = np.where(ys < 1.0, ys * 1000.0, ys)
            if len(xs) >= 2 and (xs[-1] - xs[0]) > 1e-4 and np.all(ys > 0):
                slope = float(np.polyfit(xs, np.log10(ys), 1)[0])
                rms_slope = round(float(np.clip(slope, -0.5, 1.0)), 4)

        if not is_bw and len(rms_curve) >= 3 and all(isinstance(c, dict) and len(c) >= 1 for c in rms_curve[:3]):
            meds = []
            for c in rms_curve[:3]:
                vals = np.array(list(c.values()), dtype=np.float64)
                vals = np.where(vals < 1.0, vals * 1000.0, vals)
                meds.append(float(np.median(vals)))
            ref_g = max(meds[1], 1e-3)
            channel_crystal_scale = [round(float(np.clip((ref_g / max(m, 1e-3)) ** 2, 0.12, 2.2)), 3) for m in meds]
            channel_radius_scale = [round(float(np.clip((max(m, 1e-3) / ref_g) ** 0.25, 0.80, 1.25)), 3) for m in meds]
            if not is_reversal:
                layer_targets = [round(target_rms * m / ref_g, 1) for m in meds]
        elif not is_bw:
            # Physical multi-layer stratification: top blue-sensitive yellow layer is slightly coarser.
            channel_crystal_scale = [1.04, 1.0, 0.88]
            channel_radius_scale = [0.98, 1.0, 1.08]
    elif not is_bw:
        channel_crystal_scale = [1.04, 1.0, 0.88]
        channel_radius_scale = [0.98, 1.0, 1.08]

    if is_bw:
        # Calibrated against Tri-X 400 (RMS 17.0 -> [0.77, 2.07, 3.57] crystals/um^2)
        density_scale = float(np.clip((17.0 / target_rms) ** 2, 0.25, 16.0))
        rad_scale = float(np.clip((target_rms / 17.0) ** 0.25, 0.65, 1.35))
        grain_dict: dict[str, Any] = {
            "targetRMS48": target_rms,
            "sublayerWeights": [0.25, 0.45, 0.30],
            "sublayerSpeeds": [3.6, 1.0, 0.28],
            "crystalsPerSqUm": [round(v * density_scale, 3) for v in (0.77, 2.07, 3.57)],
            "cloudRadiusUm": [round(v * rad_scale, 3) for v in (1.35, 0.85, 0.52)],
            "couplerPoolRatio": 0.0,
            "sizeSpread": 0.35,
            "channelCrystalScale": [1.0, 1.0, 1.0],
            "channelRadiusScale": [1.0, 1.0, 1.0],
        }
    else:
        # Calibrated against the green layer of Vision3 500T (RMS 7.5 -> [1.5, 4.5, 6.5] crystals/um^2) and, for slides,
        # Ektachrome E100 (visual RMS 8.0 -> [0.6, 1.8, 2.63]).
        ref_rms, ref_crystals = (8.0, (0.6, 1.8, 2.63)) if is_reversal else (7.5, (1.5, 4.5, 6.5))
        density_scale = float(np.clip((ref_rms / target_rms) ** 2, 0.15, 6.0))
        rad_scale = float(np.clip((target_rms / ref_rms) ** 0.25, 0.72, 1.35))
        grain_dict = {
            "targetRMS48": target_rms,
            "sublayerWeights": [0.22, 0.45, 0.33],
            "sublayerSpeeds": [3.9, 1.0, 0.26],
            "crystalsPerSqUm": [round(v * density_scale, 3) for v in ref_crystals],
            "cloudRadiusUm": [round(v * rad_scale, 3) for v in (1.65, 1.40, 1.15)],
            "couplerPoolRatio": 2.5,
            "sizeSpread": 0.26,
            "channelCrystalScale": channel_crystal_scale,
            "channelRadiusScale": channel_radius_scale,
        }
    if layer_targets is not None:
        grain_dict["targetRMS48PerLayer"] = layer_targets
    if rms_slope is not None:
        grain_dict["rmsDensitySlope"] = rms_slope
    return grain_dict


def build_stock_profile(fd: Any) -> dict[str, Any] | None:
    if fd.stage != "camera" or fd.film_type not in ("negative", "positive", "reversal"):
        return None
    if not fd.sensiometric_curve or not fd.log_sensitivity:
        return None
    # Each spectral sensitivity curve needs at least two samples (empty dicts would give all-zero sensitivity).
    if any(len(curve or {}) < 2 for curve in fd.log_sensitivity[:3]):
        return None

    is_bw = fd.density_measure == "bw" or len(fd.sensiometric_curve) == 1
    is_reversal = (fd.film_type in ("positive", "reversal")) and (not is_bw)
    iso = int(fd.iso) if fd.iso else 200
    balanced_k = TUNGSTEN_KELVIN.get(sanitize_id(fd.name), float(fd.exposure_kelvin or 5500))
    dyes_note = ""
    ref_log_e_iso = math.log10(12.5 / max(iso, 1))

    # 1. Spectral sensitivities [3][81], normalized so global max == 1.0
    if is_bw:
        s0 = resample_log_sensitivity(fd.log_sensitivity[0])
        peak = max(float(np.max(s0)), 1e-12)
        s_norm = np.round(s0 / peak, 5).tolist()
        sensitivity = [s_norm, s_norm, s_norm]
    else:
        if len(fd.log_sensitivity) < 3:
            return None
        chans = [resample_log_sensitivity(fd.log_sensitivity[c]) for c in range(3)]
        peak = max(float(max(np.max(c) for c in chans)), 1e-12)
        sensitivity = [np.round(c / peak, 5).tolist() for c in chans]

    # 2. H&D curves [3][N]
    if is_bw:
        xs, ys = clean_hd_curve(fd.sensiometric_curve[0], fd.exposure_base, ref_log_e_iso)
        if len(xs) < 2:
            return None
        hd_log_e = [xs, xs, xs]
        hd_density = [ys, ys, ys]
    else:
        if len(fd.sensiometric_curve) < 3:
            return None
        hd_log_e = []
        hd_density = []
        for c in range(3):
            xs, ys = clean_hd_curve(fd.sensiometric_curve[c], fd.exposure_base, ref_log_e_iso)
            if len(xs) < 2:
                return None
            hd_log_e.append(xs)
            hd_density.append(ys)

    # 3. Mid-gray logE: target net density ~0.75 on green (or 0.745 for 18% slide transmission)
    g_xs = np.array(hd_log_e[1], dtype=np.float64)
    g_ys = np.array(hd_density[1], dtype=np.float64)
    if is_reversal or (len(g_ys) >= 2 and g_ys[0] > g_ys[-1]):
        is_reversal = not is_bw
        d_min_g = float(np.min(g_ys))
        target_d = d_min_g + 0.745
        mid_gray_log_e = round(float(np.interp(target_d, np.maximum.accumulate(g_ys[::-1]), g_xs[::-1])), 4)
    else:
        d_min_g = float(g_ys[0])
        d_span_g = max(float(g_ys[-1] - d_min_g), 0.2)
        target_d = d_min_g + min(0.75, 0.42 * d_span_g)
        # np.interp needs increasing sample points: make the density curve monotone before inverting it.
        mid_gray_log_e = round(float(np.interp(target_d, np.maximum.accumulate(g_ys), g_xs)), 4)

    # 4. Base & Dye spectral densities [81] and [3][81]
    if is_bw:
        d_min_val = round(float(hd_density[0][0]), 4)
        base_density = [d_min_val] * BAND_COUNT
        dye_density = [
            [1.0] * BAND_COUNT,
            [0.0] * BAND_COUNT,
            [0.0] * BAND_COUNT,
        ]
    else:
        if fd.d_min_sd:
            base_arr = resample_density_spectrum(fd.d_min_sd, clamp_zero=True)
        else:
            base_arr = np.full(BAND_COUNT, float(hd_density[0][0]), dtype=np.float64)
        base_density = np.round(base_arr, 5).tolist()

        if fd.spectral_density and len(fd.spectral_density) >= 3 and all(fd.spectral_density[c] for c in range(3)):
            dyes = []
            for c in range(3):
                # Preserve negative colored-coupler bleaching regions present in Kodak color negative datasheets.
                d_arr = resample_density_spectrum(fd.spectral_density[c], clamp_zero=False)
                pk = max(float(np.max(d_arr)), 1e-6)
                dyes.append(np.round(d_arr / pk, 5).tolist())
            dye_density = dyes
        elif fd.d_ref_sd and fd.d_min_sd:
            dyes_note = SPLIT_DYES_NOTE
            net = resample_with_gaussian_tails(fd.d_ref_sd) - resample_with_gaussian_tails(fd.d_min_sd)
            dye_density = [np.round(d / np.max(d), 5).tolist() for d in split_neutral_density(net)]
        else:
            dyes_note = GENERIC_DYES_NOTE
            dye_density = [np.round(GENERIC_CMY_BASIS[c], 5).tolist() for c in range(3)]

    # 5. Optics (per-channel Frieser MTF + Eberhard >100% CSF + remjet/halation)
    mtf_sigma, mtf_core_rgb, mtf_flare_rgb, mtf_flare_w, intra_str, intra_sigma = fit_frieser_eberhard_mtf(
        fd.mtf, is_bw=is_bw
    )
    name_low = fd.name.lower()
    is_cine = (fd.medium == "cine") and not is_bw
    is_clear_base = "aerocolor" in name_low
    has_remjet = is_cine and not is_clear_base
    # 3D cutaway crystal habit: color and T-Max / Delta B&W are tabular; other B&W (Tri-X, HP5+ class) is cubic.
    is_tabular_bw = any(k in name_low for k in ("t-max", "tmax", "delta"))
    grain_habit = "tabular" if (not is_bw or is_tabular_bw) else "cubic"

    if is_bw:
        optics = {
            "mtfCoreSigmaMm": mtf_sigma,
            "mtfScatterWeight": 0.20,
            "mtfCoreSigmaMmRGB": mtf_core_rgb,
            "mtfFlareSigmaMmRGB": mtf_flare_rgb,
            "mtfFlareWeightRGB": mtf_flare_w,
            "halationStrength": [0.06, 0.06, 0.06],
            "halationRadiusMm": HALATION_RADIUS_MM,
            "halationBounceDecay": 0.35,
        }
        dir_couplers = {
            "matrix": [[intra_str, 0.0, 0.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]],
            "diffusionSigmaMm": 0.018,
            "intraDiffusionSigmaMm": intra_sigma,
        }
    else:
        if has_remjet:
            halo, halo_dec = [0.02, 0.005, 0.0], 0.40
        elif is_clear_base:
            halo, halo_dec = [0.14, 0.035, 0.005], 0.45
        else:
            halo, halo_dec = [0.05, 0.01, 0.0], 0.35
        optics = {
            "mtfCoreSigmaMm": mtf_sigma,
            "mtfScatterWeight": 0.17,
            "mtfCoreSigmaMmRGB": mtf_core_rgb,
            "mtfFlareSigmaMmRGB": mtf_flare_rgb,
            "mtfFlareWeightRGB": mtf_flare_w,
            "halationStrength": halo,
            "halationRadiusMm": HALATION_RADIUS_MM,
            "halationBounceDecay": halo_dec,
        }
        dir_couplers = {
            "matrix": [[intra_str, 0.035, 0.01], [0.035, intra_str, 0.035], [0.01, 0.035, intra_str]],
            "diffusionSigmaMm": 0.010,
            "intraDiffusionSigmaMm": intra_sigma,
        }

    grain = calibrate_grain(fd.rms, iso=iso, is_bw=is_bw, rms_curve=fd.rms_curve, is_reversal=is_reversal)
    stock_id = sanitize_id(fd.name)
    name = fd.name.replace("Trix-X", "Tri-X")  # Upstream's typo; the ID keeps it, because photos refer to it.
    source_notes = f"{name} ({fd.year or 'datasheet'}), adapted from spectral_film_lut (MIT).{dyes_note}"

    return {
        "schemaVersion": 1,
        "id": stock_id,
        "name": name,
        "author": "Jan Lohse (spectral_film_lut) / Latent Pack Generator",
        # The app shows the first paragraph as the look and the rest as the source.
        "description": "\n\n".join(filter(None, [LOOKS.get(stock_id), source_notes])),
        "license": "MIT",
        "kind": "bwNegative" if is_bw else ("colorReversal" if is_reversal else "colorNegative"),
        "iso": iso,
        "balancedKelvin": balanced_k,
        "midGrayLogE": mid_gray_log_e,
        "hasRemjet": has_remjet,
        "grainHabit": grain_habit,
        "sensitivity": sensitivity,
        "hdLogE": hd_log_e,
        "hdDensity": hd_density,
        "baseDensity": base_density,
        "dyeDensity": dye_density,
        "optics": optics,
        "dirCouplers": dir_couplers,
        "grain": grain,
    }


def build_print_paper_profile(fd: Any) -> dict[str, Any] | None:
    if fd.stage != "print" or fd.film_type != "negative":
        return None
    if not fd.sensiometric_curve or len(fd.sensiometric_curve) < 3:
        return None
    if not fd.log_sensitivity or len(fd.log_sensitivity) < 3:
        return None
    if any(len(curve or {}) < 2 for curve in fd.log_sensitivity[:3]):
        return None

    chans = [resample_log_sensitivity(fd.log_sensitivity[c]) for c in range(3)]
    peak = max(float(max(np.max(c) for c in chans)), 1e-12)
    sensitivity = [np.round(c / peak, 5).tolist() for c in chans]

    hd_log_e: list[list[float]] = []
    hd_density: list[list[float]] = []
    for c in range(3):
        xs, ys = clean_hd_curve(fd.sensiometric_curve[c], fd.exposure_base, 0.0)
        if len(xs) < 2:
            return None
        hd_log_e.append(xs)
        hd_density.append(ys)

    if fd.d_min_sd:
        base_arr = resample_density_spectrum(fd.d_min_sd, clamp_zero=True)
    else:
        base_arr = np.full(BAND_COUNT, float(hd_density[1][0]), dtype=np.float64)

    dyes_note = ""
    if fd.spectral_density and len(fd.spectral_density) >= 3 and all(fd.spectral_density[c] for c in range(3)):
        curves = fd.spectral_density[:3]
        # Upstream's test for dye curves that still contain the base.
        if fd.density_measure == "status_a" and min(min(curve.values()) for curve in curves) > 0.05:
            curves = subtract_base_density(curves)
        dye_arrs = []
        for c in range(3):
            d_arr = resample_density_spectrum(curves[c], clamp_zero=True)
            pk = max(float(np.max(d_arr)), 1e-6)
            dye_arrs.append(d_arr / pk)
        dye_mat = np.stack(dye_arrs, axis=0)
    else:
        dyes_note = GENERIC_DYES_NOTE
        dye_mat = GENERIC_CMY_BASIS.copy()

    # Detect reflective RA-4 / color photo papers vs transmissive cinema print film (e.g., Kodak 2383).
    is_reflective = (fd.medium != "cine")
    view_k = float(fd.projection_kelvin or 6500)
    enlarger_k = 3200.0
    view_xyz = planckian_spectrum(view_k) * np.stack([CIE_X_81, CIE_Y_81, CIE_Z_81])
    r1_wc, r2_wc = 0.044, 0.600
    a_wc = (1.0 - r1_wc) * (1.0 - r2_wc)
    r0_base = np.maximum(np.power(10.0, -np.maximum(base_arr, 0.0)), 1e-6)
    rg_wc = np.clip(r0_base / (a_wc + r2_wc * r0_base), 1e-6, 0.995)

    def eval_refl(conc: np.ndarray) -> np.ndarray:
        if is_reflective:
            u = rg_wc * np.power(10.0, -2.0 * np.maximum(conc @ dye_mat, 0.0))
            return (a_wc * u) / np.maximum(1.0 - r2_wc * u, 1e-6)
        return np.power(10.0, -np.maximum(base_arr + conc @ dye_mat, 0.0))

    def solve_dyes(densities: Any, target: np.ndarray, conc: np.ndarray) -> np.ndarray:
        """Newton's method for the dye amounts (never negative) whose three `densities` equal `target`."""
        for _ in range(20):
            miss = densities(conc) - target
            if np.max(np.abs(miss)) < 1e-7:
                break
            slopes = np.stack([(densities(conc + h) - densities(conc - h)) / 2e-4 for h in 1e-4 * np.eye(3)], axis=1)
            conc = np.maximum(conc - np.linalg.solve(slopes, miss), 0.0)
        return conc

    # The three dye amounts of a neutral mid-gray: the colour of the viewing light at 18% of the paper white.
    def xyz_density(conc: np.ndarray) -> np.ndarray:
        return -np.log10(view_xyz @ eval_refl(conc))

    light_xyz = np.sum(view_xyz, axis=1)
    neutral = xyz_density(np.zeros(3))[1] - np.log10(0.18 * light_xyz / light_xyz[1])
    neutral_c = solve_dyes(xyz_density, neutral, np.full(3, 0.7))
    if np.max(np.abs(xyz_density(neutral_c) - neutral)) > 1e-6:
        raise ValueError(f"{fd.name}: no mix of its dyes gives a neutral mid-gray")

    # The dye amounts along the H&D curves, solved from the three ISO 5-3 Status A densities at each exposure as
    # `bakeAnalyticalHD` does in the app. Each layer's mid-gray is the exposure that gives its neutral amount.
    def status_a_density(conc: np.ndarray) -> np.ndarray:
        return -np.log10(STATUS_A_81 @ eval_refl(conc))

    log_e = np.linspace(min(xs[0] for xs in hd_log_e), max(xs[-1] for xs in hd_log_e), 512)
    net = np.stack([np.interp(log_e, xs, ys) - min(ys) for xs, ys in zip(hd_log_e, hd_density, strict=True)], axis=1)
    base_a = status_a_density(np.zeros(3))
    amounts = np.zeros((len(log_e), 3))
    for i in range(1, len(log_e)):
        amounts[i] = np.maximum(solve_dyes(status_a_density, base_a + net[i], amounts[i - 1]), amounts[i - 1])
    if np.any(neutral_c >= amounts[-1]):
        raise ValueError(f"{fd.name}: its curves don't reach a neutral mid-gray")
    mid_gray_log_e = [round(float(np.interp(neutral_c[c], amounts[:, c], log_e)), 4) for c in range(3)]

    paper_id = sanitize_id(fd.name)
    profile: dict[str, Any] = {
        "schemaVersion": 1,
        "id": paper_id,
        "name": fd.name,
        "author": "Jan Lohse (spectral_film_lut) / Latent Pack Generator",
        "description": f"{fd.manufacturer} {fd.name} ({fd.year or 'datasheet'}) — adapted from spectral_film_lut (MIT).{dyes_note}",
        "license": "MIT",
        "mediaType": "reflectivePaper" if is_reflective else "transmissivePrint",
        "enlargerKelvin": enlarger_k,
        "viewingKelvin": view_k,
        "midGrayLogE": mid_gray_log_e,
        "sensitivity": sensitivity,
        "hdLogE": hd_log_e,
        "hdDensity": hd_density,
        "baseDensity": np.round(base_arr, 5).tolist(),
        "dyeDensity": [np.round(dye_mat[c], 5).tolist() for c in range(3)],
    }
    if is_reflective:
        profile["surfaceFresnelR1"] = r1_wc
        profile["internalReflectanceR2"] = r2_wc
        profile["surfaceSpecularFraction"] = 0.0
    return profile


def profile_problems(profile: dict[str, Any]) -> list[str]:
    """Check a profile against the limits in FilmStock.swift (`validate`, `checkLimits`, `validateHDCurves`)."""
    problems: list[str] = []

    def check(name: str, value: Any, shape: tuple[int, ...], low: float = -math.inf, high: float = math.inf) -> None:
        try:
            arr = np.array(value, dtype=np.float64)
        except ValueError:
            problems.append(f"{name} has rows of different length")
            return
        if arr.shape != shape:
            problems.append(f"{name} has shape {arr.shape}, not {shape}")
        elif not np.all(np.isfinite(arr)) or np.min(arr) < low or np.max(arr) > high:
            problems.append(f"{name} must be finite and within {low}...{high}")

    if not profile["id"].strip() or not profile["name"].strip():
        problems.append("id and name must not be empty")
    check("sensitivity", profile["sensitivity"], (3, BAND_COUNT), 0.0)
    check("baseDensity", profile["baseDensity"], (BAND_COUNT,))
    check("dyeDensity", profile["dyeDensity"], (3, BAND_COUNT))
    for c, (xs, ys) in enumerate(zip(profile["hdLogE"], profile["hdDensity"], strict=True)):
        check(f"hdLogE[{c}]", xs, (len(xs),))
        check(f"hdDensity[{c}]", ys, (len(xs),))
        if not 2 <= len(xs) <= 4096 or np.any(np.diff(xs) <= 0):
            problems.append(f"hdLogE[{c}] must have 2...4096 strictly increasing knots")
        # Stricter than the app: density must keep one direction, apart from the digitised plots' reading error.
        rising = np.array(ys if ys[-1] >= ys[0] else ys[::-1])
        if np.max(np.maximum.accumulate(rising) - rising) > 0.05:
            problems.append(f"hdDensity[{c}] goes back by more than 0.05")

    if "mediaType" in profile:
        check("midGrayLogE", profile["midGrayLogE"], (3,))
        check("enlargerKelvin and viewingKelvin", [profile["enlargerKelvin"], profile["viewingKelvin"]], (2,), 1000.0, 25000.0)
        return problems

    check("midGrayLogE", profile["midGrayLogE"], ())
    if profile.get("hasRemjet") is True and profile.get("remjetRemoved") is True:
        problems.append("hasRemjet and remjetRemoved cannot both be true")
    check("iso", profile["iso"], (), 1.0)
    check("balancedKelvin", profile["balancedKelvin"], (), 1000.0, 25000.0)
    optics, dirs, grain = profile["optics"], profile["dirCouplers"], profile["grain"]
    check("mtfCoreSigmaMm", optics["mtfCoreSigmaMm"], (), 0.0, 0.5)
    check("mtfCoreSigmaMmRGB", optics["mtfCoreSigmaMmRGB"], (3,), 0.0, 0.5)
    check("mtfFlareSigmaMmRGB", optics["mtfFlareSigmaMmRGB"], (3,), 0.0, 0.5)
    check("mtfFlareWeightRGB", optics["mtfFlareWeightRGB"], (3,), 0.0, 1.0)
    check("mtfScatterWeight", optics["mtfScatterWeight"], (), 0.0, 1.0)
    check("halationStrength", optics["halationStrength"], (3,), 0.0)
    check("halationRadiusMm", optics["halationRadiusMm"], (), 0.0, 20.0)
    check("halationBounceDecay", optics["halationBounceDecay"], (), 0.0, 0.999)
    check("dirCouplers.matrix", dirs["matrix"], (3, 3))
    check("diffusionSigmaMm", dirs["diffusionSigmaMm"], (), 0.0, 0.5)
    check("intraDiffusionSigmaMm", dirs["intraDiffusionSigmaMm"], (), 0.0, 0.5)
    check("grain.targetRMS48", grain["targetRMS48"], (), 0.0)
    check("grain.targetRMS48PerLayer", grain.get("targetRMS48PerLayer", [0.0] * 3), (3,), 0.0)
    check("grain.sublayerWeights", grain["sublayerWeights"], (3,), 0.0)
    check("grain.sublayerSpeeds", grain["sublayerSpeeds"], (3,), 1e-6)
    check("grain.crystalsPerSqUm", grain["crystalsPerSqUm"], (3,), 0.0)
    check("grain.cloudRadiusUm", grain["cloudRadiusUm"], (3,), 1e-6, 10.0)
    check("grain.couplerPoolRatio", grain["couplerPoolRatio"], (), 0.0)
    check("grain.sizeSpread", grain["sizeSpread"], (), 0.0, 0.6)
    check("grain.channelCrystalScale", grain["channelCrystalScale"], (3,), 1e-6, 16.0)
    check("grain.channelRadiusScale", grain["channelRadiusScale"], (3,), 1e-6, 8.0)
    count, radius = np.array(grain["channelCrystalScale"]), np.array(grain["channelRadiusScale"])
    crystals, clouds = np.array(grain["crystalsPerSqUm"]), np.array(grain["cloudRadiusUm"])
    layers = 1.0 if profile["kind"] == "bwNegative" else float(np.sum(count))
    check("crystals per square micron over all layers", np.sum(crystals) * layers, (), 0.0, 1000.0)
    check("crystal overlap", crystals * clouds**2 * np.max(count * radius**2), (3,), 0.0, 100.0)
    return problems


def classify_pack(subdir: str, fd: Any) -> str | None:
    if subdir == "print_film":
        return "print-papers"
    if subdir == "bw_negative_film":
        return "monochrome"
    if subdir == "negative_film":
        return "cinema" if fd.medium == "cine" else "color-negative"
    return None


PACK_TITLES = {
    "color-negative": ("ColorNegativePack", "Classic Color Negative Pack"),
    "cinema": ("CinemaPack", "Motion Picture Negative Pack"),
    "monochrome": ("MonochromePack", "Black & White Negative Pack"),
    "print-papers": ("PrintPapersPack", "Optical Print Papers Pack"),
    "remjet-removed": ("RemjetRemovedPack", "Remjet-Removed Cinema Pack"),
}

# Remjet-removed cinema stocks (§5 of docs/specs/remjet-removed.md): (id, name, source_id, iso).
REMJET_REMOVED_STOCKS = [
    ("liminal_64d", "Liminal 64D (Vision3 50D)", "kodak_vision3_50d_5203", 64),
    ("liminal_250d", "Liminal 250D (Verita 200D)", "kodak_verita_200d_5206", 250),
    ("liminal_125t", "Liminal 125T (EXR 100T)", "kodak_exr_100t_5248", 125),
    ("liminal_160t", "Liminal 160T (5247 II Alt)", "kodak_5247_ii_alt", 160),
    ("liminal_640v", "Liminal 640V (Eterna 500 Vivid)", "fuji_eterna_500_vivid", 640),
]
# (halationStrength, halationBounceDecay); calmer in daylight, where the tungsten values turn hard backlight yellow.
REMJET_REMOVED_TUNGSTEN_GLOW = ([0.36, 0.065, 0.005], 0.5)
REMJET_REMOVED_DAYLIGHT_GLOW = ([0.24, 0.035, 0.003], 0.45)
REMJET_REMOVED_SPEED_SHIFT = 0.11
REMJET_REMOVED_CONTRAST_SCALE = [1.15, 1.12, 1.12]
REMJET_REMOVED_NOTE = "These are invented films without their remjet; halation, speed and contrast are Latent's estimates."


def derive_remjet_removed_profile(source: dict[str, Any], new_id: str, new_name: str, iso: int) -> dict[str, Any]:
    """Derive a remjet-removed profile from a finished cinema profile without mutating it."""
    profile = copy.deepcopy(source)
    profile["id"] = new_id
    profile["name"] = new_name
    profile["author"] = "Jan Lohse (spectral_film_lut) / Latent"
    dyes_note = next((n for n in (SPLIT_DYES_NOTE, GENERIC_DYES_NOTE) if n in source["description"]), "")
    source_notes = (
        f"An invented film: {source['name']} without its remjet. Halation, speed and contrast are Latent's estimates. "
        f"Adapted from spectral_film_lut (MIT).{dyes_note}"
    )
    profile["description"] = "\n\n".join(filter(None, [LOOKS.get(new_id), source_notes]))
    profile["iso"] = iso
    profile["midGrayLogE"] = round(source["midGrayLogE"] - REMJET_REMOVED_SPEED_SHIFT, 4)
    profile["hasRemjet"] = False
    profile["remjetRemoved"] = True
    profile["hdLogE"] = [[round(x - REMJET_REMOVED_SPEED_SHIFT, 4) for x in xs] for xs in source["hdLogE"]]
    profile["hdDensity"] = [
        [round((low := min(ys)) + (y - low) * scale, 4) for y in ys]
        for ys, scale in zip(source["hdDensity"], REMJET_REMOVED_CONTRAST_SCALE, strict=True)
    ]
    strength, decay = REMJET_REMOVED_DAYLIGHT_GLOW if source["balancedKelvin"] > 5000 else REMJET_REMOVED_TUNGSTEN_GLOW
    profile["optics"]["halationStrength"] = list(strength)
    profile["optics"]["halationBounceDecay"] = decay
    return profile


def write_pack_docs(
    pack_dir: pathlib.Path,
    title: str,
    items: list[tuple[str, str]],
    is_paper: bool,
    upstream_license: str,
    extra_note: str | None = None,
) -> None:
    kind_dir = "Papers" if is_paper else "Stocks"
    ext = ".latentpaper" if is_paper else ".latentstock"
    bullet_lines = "\n".join(f"- `{pid}{ext}` — {name}" for pid, name in sorted(items))
    note_block = f"\n{extra_note}\n" if extra_note else ""

    readme = f"""# {title} for Latent

Generated add-on pack containing {len(items)} profile(s) in `{kind_dir}/`:
{note_block}
{bullet_lines}

## How to Install

- **Drag & drop** this entire `{pack_dir.name}` folder onto the **Latent** window, or
- Use **Stock → Import Add-on…** (`⇧⌘I`) and select this folder, or
- Copy `{kind_dir}/*` into `~/Library/Application Support/Latent/Addons/{kind_dir}/`, then choose **Reload Add-ons** from the **…** menu in the Darkroom toolbar.
"""
    attribution = f"""# Attribution & License

This add-on pack is distributed under the **MIT License**.

## Data Source

Digitized film and print-paper datasheet curves are adapted from
[`JanLohse/spectral_film_lut`](https://github.com/JanLohse/spectral_film_lut)
(MIT License, Copyright (c) 2026 Jan Lohse; full text in
[`LICENSE-spectral_film_lut.txt`](LICENSE-spectral_film_lut.txt), keep it with the
pack when you share it), resampled onto Latent's uniform
81-band (380–780 nm, 5 nm) grid and paired with Latent's optical/grain parameters.
{note_block}
## Trademark Disclaimer

Film, paper, and manufacturer names are trademarks of their respective owners
and are used solely for nominative identification of simulated photographic
materials. Latent is not affiliated with or endorsed by any manufacturer.
"""
    (pack_dir / "README.md").write_text(readme, encoding="utf-8")
    (pack_dir / "ATTRIBUTION.md").write_text(attribution, encoding="utf-8")
    (pack_dir / "LICENSE-spectral_film_lut.txt").write_text(upstream_license, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate MIT-licensed Latent add-on packs from JanLohse/spectral_film_lut.")
    parser.add_argument("--source", type=pathlib.Path, default=None, help="Path to an existing local clone of JanLohse/spectral_film_lut.")
    parser.add_argument("--out", type=pathlib.Path, default=pathlib.Path("Packs/Generated"), help="Output directory for generated packs.")
    parser.add_argument(
        "--packs",
        type=str,
        default=",".join(PACK_TITLES),
        help=f"Comma-separated pack keys to build: {','.join(PACK_TITLES)}",
    )
    parser.add_argument("--list", action="store_true", help="List available upstream stocks/papers without writing files.")
    args = parser.parse_args()

    selected_packs = {p.strip() for p in args.packs.split(",") if p.strip()}
    unknown_packs = selected_packs - PACK_TITLES.keys()
    if unknown_packs or not selected_packs:
        parser.error(
            f"unknown --packs key(s): {', '.join(sorted(unknown_packs)) or '(none given)'}; "
            f"valid keys: {', '.join(PACK_TITLES)}"
        )
    temp_clone: pathlib.Path | None = None

    try:
        if args.source is not None:
            source_root = args.source.expanduser().resolve()
        else:
            temp_clone = pathlib.Path(tempfile.mkdtemp(prefix="latent-sfl-"))
            print(f"Cloning {UPSTREAM_REPO} (shallow)...")
            subprocess.run(
                ["git", "clone", "--depth", "1", UPSTREAM_REPO, str(temp_clone)],
                check=True,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            source_root = temp_clone

        film_data_cls = install_stub_modules(source_root)
        discovered = discover_film_data(source_root, film_data_cls)

        grouped: dict[str, list[tuple[str, str, dict[str, Any]]]] = {k: [] for k in PACK_TITLES}
        skipped: list[str] = []

        build_packs = set(selected_packs)
        if "remjet-removed" in selected_packs:
            build_packs.add("cinema")

        for subdir, _stem, fd in discovered:
            pack_key = classify_pack(subdir, fd)
            if pack_key is None or pack_key not in build_packs:
                continue
            profile = build_print_paper_profile(fd) if pack_key == "print-papers" else build_stock_profile(fd)
            if profile is None:
                if pack_key in selected_packs:
                    skipped.append(fd.name)
                continue
            grouped[pack_key].append((profile["id"], profile["name"], profile))

        if "remjet-removed" in selected_packs:
            cinema_by_id = {pid: prof for pid, _, prof in grouped["cinema"]}
            missing = [src_id for _, _, src_id, _ in REMJET_REMOVED_STOCKS if src_id not in cinema_by_id]
            if missing:
                print(
                    f"Missing required cinema source profile(s) for remjet-removed: {', '.join(missing)}",
                    file=sys.stderr,
                )
                return 1
            for new_id, new_name, src_id, iso in REMJET_REMOVED_STOCKS:
                derived = derive_remjet_removed_profile(cinema_by_id[src_id], new_id, new_name, iso)
                grouped["remjet-removed"].append((new_id, new_name, derived))

        if args.list:
            for key in sorted(selected_packs):
                if key not in grouped:
                    continue
                _, title = PACK_TITLES[key]
                print(f"\n[{key}] {title} ({len(grouped[key])}):")
                for pid, name, _ in sorted(grouped[key]):
                    print(f"  {pid:36s} {name}")
            if skipped:
                print(f"\nSkipped ({len(skipped)}): {', '.join(skipped)}")
            return 0

        failed = {
            pid: problems
            for key in selected_packs
            for pid, _, p in grouped[key]
            if (problems := profile_problems(p))
        }
        if failed:
            for pid, problems in failed.items():
                print(f"  [invalid] {pid}: {'; '.join(problems)}", file=sys.stderr)
            print("Nothing written.", file=sys.stderr)
            return 1

        # The MIT licence asks for its notice in every copy; a source without it stops here, before anything is written.
        upstream_license = (source_root / "LICENSE").read_text(encoding="utf-8")
        out_root = args.out.expanduser().resolve()
        out_root.mkdir(parents=True, exist_ok=True)

        total_written = 0
        for key in PACK_TITLES:
            if key not in selected_packs or not grouped[key]:
                continue
            folder_name, title = PACK_TITLES[key]
            pack_dir = out_root / folder_name
            is_paper = key == "print-papers"
            sub_dir = pack_dir / ("Papers" if is_paper else "Stocks")
            ext = ".latentpaper" if is_paper else ".latentstock"
            sub_dir.mkdir(parents=True, exist_ok=True)

            manifest_items: list[tuple[str, str]] = []
            for pid, name, profile in sorted(grouped[key]):
                dest = sub_dir / f"{pid}{ext}"
                dest.write_text(json.dumps(profile, separators=(",", ":")), encoding="utf-8")
                manifest_items.append((pid, name))
                total_written += 1

            extra_note = REMJET_REMOVED_NOTE if key == "remjet-removed" else None
            write_pack_docs(pack_dir, title, manifest_items, is_paper=is_paper, upstream_license=upstream_license, extra_note=extra_note)
            print(f"Wrote {pack_dir} ({len(manifest_items)} {'papers' if is_paper else 'stocks'})")

        if skipped:
            print(f"Skipped {len(skipped)} incomplete datasheet(s): {', '.join(skipped)}")
        print(f"Done: generated and checked {total_written} profile(s) in {out_root}")
        return 0
    finally:
        if temp_clone is not None:
            shutil.rmtree(temp_clone, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
