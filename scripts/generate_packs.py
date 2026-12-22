#!/usr/bin/env python3
"""
Latent Add-on Pack Generator
============================
Converts MIT-licensed digitized film & print paper datasheets from
`JanLohse/spectral_film_lut` into validated Latent `.latentstock` and
`.latentpaper` add-on packs ready for drag-and-drop import or GitHub Releases.

Requires only Python 3.10+ and NumPy (no PySide6, colour-science, or SciPy).

Usage:
  python3 scripts/generate_packs.py --out Packs/Generated
  python3 scripts/generate_packs.py --source /path/to/spectral_film_lut --out Packs/Generated
  python3 scripts/generate_packs.py --list
"""

from __future__ import annotations

import argparse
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
WAVELENGTHS = np.arange(380.0, 780.1, 5.0, dtype=np.float64)  # 81 bands, 380-780 nm
BAND_COUNT = 81

# CIE 1931 2-degree Y (luminance) on 380-780 nm (5 nm) for print-paper neutral mid-gray calibration.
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

# Generic C-41 CMY analytical dye shapes used only if a datasheet omits isolated `spectral_density`
# and provides only composite `d_ref_sd` + `d_min_sd`.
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
    balanced_k = float(fd.exposure_kelvin or 5500)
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
        else:
            # Fit non-negative weights onto generic C-41 dye basis if only composite d_ref_sd exists.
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
            "halationRadiusMm": 0.20,
            "halationBounceDecay": 0.35,
        }
        dir_couplers = {
            "matrix": [[intra_str, 0.0, 0.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]],
            "diffusionSigmaMm": 0.018,
            "intraDiffusionSigmaMm": intra_sigma,
        }
    else:
        if has_remjet:
            halo = [0.02, 0.005, 0.0]
            halo_r, halo_dec = 0.25, 0.40
        elif is_clear_base:
            halo = [0.14, 0.035, 0.005]
            halo_r, halo_dec = 0.32, 0.45
        else:
            halo = [0.05, 0.01, 0.0]
            halo_r, halo_dec = 0.22, 0.35
        optics = {
            "mtfCoreSigmaMm": mtf_sigma,
            "mtfScatterWeight": 0.17,
            "mtfCoreSigmaMmRGB": mtf_core_rgb,
            "mtfFlareSigmaMmRGB": mtf_flare_rgb,
            "mtfFlareWeightRGB": mtf_flare_w,
            "halationStrength": halo,
            "halationRadiusMm": halo_r,
            "halationBounceDecay": halo_dec,
        }
        dir_couplers = {
            "matrix": [[intra_str, 0.035, 0.01], [0.035, intra_str, 0.035], [0.01, 0.035, intra_str]],
            "diffusionSigmaMm": 0.010,
            "intraDiffusionSigmaMm": intra_sigma,
        }

    grain = calibrate_grain(fd.rms, iso=iso, is_bw=is_bw, rms_curve=fd.rms_curve, is_reversal=is_reversal)
    stock_id = sanitize_id(fd.name)

    return {
        "schemaVersion": 1,
        "id": stock_id,
        "name": fd.name,
        "author": "Jan Lohse (spectral_film_lut) / Latent Pack Generator",
        "description": f"{fd.manufacturer} {fd.name} ({fd.year or 'datasheet'}) — adapted from spectral_film_lut (MIT).",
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

    if fd.spectral_density and len(fd.spectral_density) >= 3 and all(fd.spectral_density[c] for c in range(3)):
        dye_arrs = []
        for c in range(3):
            d_arr = resample_density_spectrum(fd.spectral_density[c], clamp_zero=True)
            pk = max(float(np.max(d_arr)), 1e-6)
            dye_arrs.append(d_arr / pk)
        dye_mat = np.stack(dye_arrs, axis=0)
    else:
        dye_mat = GENERIC_CMY_BASIS.copy()

    # Detect reflective RA-4 / color photo papers vs transmissive cinema print film (e.g., Kodak 2383).
    is_reflective = (fd.medium != "cine")
    view_k = float(fd.projection_kelvin or 6500)
    enlarger_k = 3200.0
    view_w = planckian_spectrum(view_k) * CIE_Y_81
    r1_wc, r2_wc = 0.044, 0.600
    a_wc = (1.0 - r1_wc) * (1.0 - r2_wc)
    r0_base = np.maximum(np.power(10.0, -np.maximum(base_arr, 0.0)), 1e-6)
    rg_wc = np.clip(r0_base / (a_wc + r2_wc * r0_base), 1e-6, 0.995)

    def eval_refl(conc: float) -> np.ndarray:
        if is_reflective:
            d_s = np.maximum(conc * (dye_mat[0] + dye_mat[1] + dye_mat[2]), 0.0)
            u = rg_wc * np.power(10.0, -2.0 * d_s)
            return (a_wc * u) / np.maximum(1.0 - r2_wc * u, 1e-6)
        d_tot = base_arr + conc * (dye_mat[0] + dye_mat[1] + dye_mat[2])
        return np.power(10.0, -np.maximum(d_tot, 0.0))

    white_y = float(np.sum(eval_refl(0.0) * view_w))
    lo, hi = 0.02, 3.0
    for _ in range(40):
        mid = 0.5 * (lo + hi)
        y_val = float(np.sum(eval_refl(mid) * view_w)) / max(white_y, 1e-9)
        if y_val > 0.18:
            lo = mid
        else:
            hi = mid
    neutral_c = 0.5 * (lo + hi)

    # ISO 5-3 Status A integral net density corresponding to analytical concentration (neutral_c, neutral_c, neutral_c)
    d_base_a = -np.log10(np.maximum(STATUS_A_81 @ eval_refl(0.0), 1e-12))
    d_mid_a = -np.log10(np.maximum(STATUS_A_81 @ eval_refl(neutral_c), 1e-12))
    neutral_net_status_a = np.maximum(d_mid_a - d_base_a, 0.0)

    mid_gray_log_e: list[float] = []
    for c in range(3):
        ys = np.array(hd_density[c], dtype=np.float64)
        xs = np.array(hd_log_e[c], dtype=np.float64)
        target_y = float(ys[0]) + float(neutral_net_status_a[c])
        mid_gray_log_e.append(round(float(np.interp(target_y, np.maximum.accumulate(ys), xs)), 4))

    paper_id = sanitize_id(fd.name)
    profile: dict[str, Any] = {
        "schemaVersion": 1,
        "id": paper_id,
        "name": fd.name,
        "author": "Jan Lohse (spectral_film_lut) / Latent Pack Generator",
        "description": f"{fd.manufacturer} {fd.name} ({fd.year or 'datasheet'}) — adapted from spectral_film_lut (MIT).",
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
}


def write_pack_docs(pack_dir: pathlib.Path, title: str, items: list[tuple[str, str]], is_paper: bool) -> None:
    kind_dir = "Papers" if is_paper else "Stocks"
    ext = ".latentpaper" if is_paper else ".latentstock"
    bullet_lines = "\n".join(f"- `{pid}{ext}` — {name}" for pid, name in sorted(items))

    readme = f"""# {title} for Latent

Generated add-on pack containing {len(items)} profile(s) in `{kind_dir}/`:

{bullet_lines}

## How to Install

- **Drag & drop** this entire `{pack_dir.name}` folder onto the **Latent** window, or
- Use **File → Import Add-on…** (`⇧⌘I`) and select this folder, or
- Copy `{kind_dir}/*` into `~/Library/Application Support/Latent/Addons/{kind_dir}/` and click **Reload**.
"""
    attribution = """# Attribution & License

This add-on pack is distributed under the **MIT License**.

## Data Source

Digitized film and print-paper datasheet curves are adapted from
[`JanLohse/spectral_film_lut`](https://github.com/JanLohse/spectral_film_lut)
(MIT License, Copyright (c) 2026 Jan Lohse), resampled onto Latent's uniform
81-band (380–780 nm, 5 nm) grid and paired with Latent's optical/grain parameters.

## Trademark Disclaimer

Film, paper, and manufacturer names are trademarks of their respective owners
and are used solely for nominative identification of simulated photographic
materials. Latent is not affiliated with or endorsed by any manufacturer.
"""
    (pack_dir / "README.md").write_text(readme, encoding="utf-8")
    (pack_dir / "ATTRIBUTION.md").write_text(attribution, encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate MIT-licensed Latent add-on packs from JanLohse/spectral_film_lut.")
    parser.add_argument("--source", type=pathlib.Path, default=None, help="Path to an existing local clone of JanLohse/spectral_film_lut.")
    parser.add_argument("--out", type=pathlib.Path, default=pathlib.Path("Packs/Generated"), help="Output directory for generated packs.")
    parser.add_argument(
        "--packs",
        type=str,
        default="color-negative,cinema,monochrome,print-papers",
        help="Comma-separated pack keys to build: color-negative,cinema,monochrome,print-papers",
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

        for subdir, _stem, fd in discovered:
            pack_key = classify_pack(subdir, fd)
            if pack_key is None or pack_key not in selected_packs:
                continue
            profile = build_print_paper_profile(fd) if pack_key == "print-papers" else build_stock_profile(fd)
            if profile is None:
                skipped.append(fd.name)
                continue
            grouped[pack_key].append((profile["id"], profile["name"], profile))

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

        out_root = args.out.expanduser().resolve()
        out_root.mkdir(parents=True, exist_ok=True)

        total_written = 0
        for key in ["color-negative", "cinema", "monochrome", "print-papers"]:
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

            write_pack_docs(pack_dir, title, manifest_items, is_paper=is_paper)
            print(f"Wrote {pack_dir} ({len(manifest_items)} {'papers' if is_paper else 'stocks'})")

        if skipped:
            print(f"Skipped {len(skipped)} incomplete datasheet(s): {', '.join(skipped)}")
        print(f"Done: generated {total_written} validated profile(s) in {out_root}")
        return 0
    finally:
        if temp_clone is not None:
            shutil.rmtree(temp_clone, ignore_errors=True)


if __name__ == "__main__":
    raise SystemExit(main())
