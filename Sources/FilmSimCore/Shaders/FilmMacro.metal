#include <metal_stdlib>
using namespace metal;

constant int SPECTRAL_BANDS = 81;
constant int HD_LUT_RES = 512;

struct SpectralExposeUniforms {
    float4 toP3Row0;
    float4 toP3Row1;
    float4 toP3Row2;
    float4 calGain;   // rgb = per-layer mid-gray calibration gain, w = base-irradiance calibration gain
    uint isBW;
    uint lutRes;
    float exposureGain; // 2^EV
    uint pad1;
    float4 halfSensSum; // rgba = 0.5 * sum_i(sensWeighted[i]), including .w for spectral base irradiance
};

struct BlurUniforms {
    float sigma;
    int radius;
    int pad0;
    int pad1;
};

struct CombineOpticsUniforms {
    float4 halationStrength; // rgb = per-layer reflection strength, w = mtfScatterWeight
    float4 bounceWeights;    // xyz = normalized geometric bounce weights (b0, b1, b2), w = useHalation (0/1)
    float4 invHaloGridSize;  // xy = 1.0 / (haloWidth * scale, haloHeight * scale)
};

struct HDUniforms {
    float minLogE;
    float invLogERange;
    float midGrayLogE;
    uint isBW;
    float4 dMin;
    float4 dirRow0;
    float4 dirRow1;
    float4 dirRow2;
};

struct ReadoutUniforms {
    uint mode; // 0 = scanner, 1 = optical print, 2 = physical negative, 3 = scanner + 3D .cube LUT
    uint isBW;
    float printMinLogE;
    float printInvLogERange;
    float4 scanBaseT;       // rgb = transmitted light through unexposed base
    float4 scanMidD;        // rgb = mid-gray printing density above base
    float4 scanGamma;       // rgb = effective gamma slope for scanner inversion, w = contrast
    float4 enlargerBalance; // rgb = dichroic CMY enlarger gains, w = paperWhiteNorm
    float4 printDMin;       // rgb = print paper D_min
    float4 xyzToWorkRow0;
    float4 xyzToWorkRow1;
    float4 xyzToWorkRow2;
    float4 lutDomainMin;    // xyz = DOMAIN_MIN, w = float(LUT_3D_SIZE)
    float4 lutDomainMax;    // xyz = DOMAIN_MAX, w = unused
};

inline float3 linearToSRGBTransfer(float3 c) {
    float3 x = max(c, float3(0.0f));
    float3 lo = x * 12.92f;
    float3 hi = 1.055f * pow(x, float3(1.0f / 2.4f)) - 0.055f;
    return select(hi, lo, x <= 0.0031308f);
}

inline float3 srgbTransferToLinear(float3 c) {
    float3 x = max(c, float3(0.0f));
    float3 lo = x * (1.0f / 12.92f);
    float3 hi = pow((x + 0.055f) * (1.0f / 1.055f), float3(2.4f));
    return select(hi, lo, x <= 0.04045f);
}

inline float sampleHD(constant float *lut, int channel, float logE, float minLogE, float invRange) {
    float norm = isfinite(logE) ? clamp((logE - minLogE) * invRange, 0.0f, 1.0f) : 0.0f;
    float t = norm * float(HD_LUT_RES - 1);
    int i0 = clamp(int(t), 0, HD_LUT_RES - 1);
    int i1 = min(i0 + 1, HD_LUT_RES - 1);
    float frac = clamp(t - float(i0), 0.0f, 1.0f);
    int base = channel * HD_LUT_RES;
    return mix(lut[base + i0], lut[base + i1], frac);
}

// ---------------------------------------------------------------------------
// 1. Spectral Upsampling (Jakob-Hanika 3-face max=0.5 LUT) -> Layer Exposure
// ---------------------------------------------------------------------------
kernel void spectral_expose(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> expTex [[texture(1)]],
    texture2d_array<float, access::read> rgb2spec [[texture(2)]],
    constant SpectralExposeUniforms &u [[buffer(0)]],
    constant float4 *sensWeighted [[buffer(1)]], // 81 entries: sceneIlluminant(lambda) * filmSens_rgb(lambda)
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= expTex.get_width() || gid.y >= expTex.get_height()) {
        return;
    }

    float3 inRGB = inTex.read(gid).rgb;
    inRGB = select(float3(0.0f), inRGB, isfinite(inRGB));
    float3 rawRGB = clamp(inRGB, float3(-1e20f), float3(1e20f)) * u.exposureGain;
    rawRGB = select(float3(0.0f), rawRGB, isfinite(rawRGB));
    float3 p3 = float3(
        dot(u.toP3Row0.xyz, rawRGB),
        dot(u.toP3Row1.xyz, rawRGB),
        dot(u.toP3Row2.xyz, rawRGB)
    );
    p3 = max(select(float3(0.0f), p3, isfinite(p3)), float3(0.0f));

    float maxC = max(p3.r, max(p3.g, p3.b));
    if (maxC <= 1e-8f) {
        expTex.write(float4(0.0f, 0.0f, 0.0f, 0.0f), gid);
        return;
    }

    float invMax = 1.0f / maxC;
    uint face;
    float uCoord;
    float vCoord;
    if (p3.r >= p3.g && p3.r >= p3.b) {
        face = 0;
        uCoord = p3.g * invMax;
        vCoord = p3.b * invMax;
    } else if (p3.g >= p3.r && p3.g >= p3.b) {
        face = 1;
        uCoord = p3.r * invMax;
        vCoord = p3.b * invMax;
    } else {
        face = 2;
        uCoord = p3.r * invMax;
        vCoord = p3.g * invMax;
    }

    // Exact 4-tap FP32 bilinear lookup (works universally without requiring supports32BitFloatFiltering).
    float maxIdx = float(u.lutRes - 1u);
    float fx = clamp(uCoord, 0.0f, 1.0f) * maxIdx;
    float fy = clamp(vCoord, 0.0f, 1.0f) * maxIdx;
    uint x0 = min(uint(fx), u.lutRes - 1u);
    uint y0 = min(uint(fy), u.lutRes - 1u);
    uint x1 = min(x0 + 1u, u.lutRes - 1u);
    uint y1 = min(y0 + 1u, u.lutRes - 1u);
    float tx = fx - float(x0);
    float ty = fy - float(y0);
    float3 c00 = rgb2spec.read(uint2(x0, y0), face).rgb;
    float3 c10 = rgb2spec.read(uint2(x1, y0), face).rgb;
    float3 c01 = rgb2spec.read(uint2(x0, y1), face).rgb;
    float3 c11 = rgb2spec.read(uint2(x1, y1), face).rgb;
    float3 c = mix(mix(c00, c10, tx), mix(c01, c11, tx), ty);

    // refl(lambda) = 0.5 + 0.5 * s(lambda), so sum(refl * w) = 0.5 * sum(w) + 0.5 * sum(s * w);
    // the first term is a per-frame constant computed on the CPU.
    // sensWeighted[i].w holds sceneIlluminant[i] * baseTransmittance[i] for exact spectral halation base irradiance.
    float4 E4;
    if (u.isBW != 0) {
        // B&W film has one emulsion layer plus spectral base transmittance (.w).
        float2 sumS = float2(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float t = float(i) * (1.0f / 80.0f);
            float p = fma(fma(c.x, t, c.y), t, c.z);
            float4 sw = sensWeighted[i];
            sumS = fma(float2(p * rsqrt(1.0f + p * p)), float2(sw.r, sw.w), sumS);
        }
        float eLayer = fma(0.5f, sumS.x, u.halfSensSum.r);
        float eBase = fma(0.5f, sumS.y, u.halfSensSum.w);
        E4 = float4(eLayer, eLayer, eLayer, eBase);
    } else {
        float4 sumS = float4(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float t = float(i) * (1.0f / 80.0f);
            float p = fma(fma(c.x, t, c.y), t, c.z);
            sumS = fma(float4(p * rsqrt(1.0f + p * p)), sensWeighted[i], sumS);
        }
        E4 = fma(float4(0.5f), sumS, u.halfSensSum);
    }

    // Scale by 2*maxC (table solved for max channel = 0.5) and mid-gray calibration gains.
    E4 *= (2.0f * maxC) * u.calGain;
    // Clamp below FP16 max (65504) so blur/halation stages never produce +Inf/NaN blotches.
    E4 = select(float4(0.0f), E4, isfinite(E4));
    E4 = clamp(E4, float4(0.0f), float4(65000.0f));
    expTex.write(E4, gid);
}

// ---------------------------------------------------------------------------
// 2. Separable Gaussian Blur & 4x Downsample (for MTF, Halation, DIR Diffusion)
// ---------------------------------------------------------------------------
kernel void box_downsample_4x(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }
    uint inW = inTex.get_width();
    uint inH = inTex.get_height();
    uint baseX = gid.x * 4;
    uint baseY = gid.y * 4;

    float4 acc = float4(0.0f);
    for (uint dy = 0; dy < 4; ++dy) {
        uint sy = min(baseY + dy, inH - 1);
        for (uint dx = 0; dx < 4; ++dx) {
            uint sx = min(baseX + dx, inW - 1);
            acc += inTex.read(uint2(sx, sy));
        }
    }
    outTex.write(acc * (1.0f / 16.0f), gid);
}

// Normalized Gaussian weights w[0...radius] (w[0] + 2*sum(w[1...radius]) == 1) are precomputed on the CPU.
// Zero-radius blurs are bypassed on the CPU and never dispatched.
kernel void separable_blur_h(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BlurUniforms &u [[buffer(0)]],
    constant float *weights [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(outTex.get_width());
    int h = int(outTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) {
        return;
    }

    float4 acc = inTex.read(gid) * weights[0];
    for (int k = 1; k <= u.radius; ++k) {
        int xL = max(int(gid.x) - k, 0);
        int xR = min(int(gid.x) + k, w - 1);
        acc += (inTex.read(uint2(xL, gid.y)) + inTex.read(uint2(xR, gid.y))) * weights[k];
    }
    outTex.write(acc, gid);
}

kernel void separable_blur_v(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BlurUniforms &u [[buffer(0)]],
    constant float *weights [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(outTex.get_width());
    int h = int(outTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) {
        return;
    }

    float4 acc = inTex.read(gid) * weights[0];
    for (int k = 1; k <= u.radius; ++k) {
        int yT = max(int(gid.y) - k, 0);
        int yB = min(int(gid.y) + k, h - 1);
        acc += (inTex.read(uint2(gid.x, yT)) + inTex.read(uint2(gid.x, yB))) * weights[k];
    }
    outTex.write(acc, gid);
}

kernel void combine_optics(
    texture2d<float, access::read> sharpTex [[texture(0)]],
    texture2d<float, access::read> mtfTex [[texture(1)]],
    texture2d<float, access::sample> halo1 [[texture(2)]],
    texture2d<float, access::sample> halo2 [[texture(3)]],
    texture2d<float, access::sample> halo3 [[texture(4)]],
    texture2d<float, access::write> outTex [[texture(5)]],
    constant CombineOpticsUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float3 sharp = sharpTex.read(gid).rgb;
    float3 mtf = mtfTex.read(gid).rgb;
    float3 exposed = mix(sharp, mtf, u.halationStrength.w);

    if (u.bounceWeights.w > 0.5f) {
        constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) * u.invHaloGridSize.xy;
        // Exact spectral base irradiance E_base (including Carey Lea yellow filter <500 nm absorption)
        // carried in the .a channel through downsample & multi-bounce Gaussian halation.
        float baseLight =
            halo1.sample(linSampler, uv).a * u.bounceWeights.x +
            halo2.sample(linSampler, uv).a * u.bounceWeights.y +
            halo3.sample(linSampler, uv).a * u.bounceWeights.z;
        exposed += u.halationStrength.rgb * float3(baseLight);
    }

    exposed = select(float3(0.0f), exposed, isfinite(exposed));
    exposed = clamp(exposed, float3(0.0f), float3(65000.0f));
    outTex.write(float4(exposed, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 3. Sensitometry (H&D Curves) & Chemical Development (DIR Couplers)
// ---------------------------------------------------------------------------
kernel void hd_initial_density(
    texture2d<float, access::read> expTex [[texture(0)]],
    texture2d<float, access::write> d0Tex [[texture(1)]],
    constant HDUniforms &u [[buffer(0)]],
    constant float *rawHD [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= d0Tex.get_width() || gid.y >= d0Tex.get_height()) {
        return;
    }
    float3 E = max(expTex.read(gid).rgb, float3(1e-7f));
    float3 logE = log10(E) + u.midGrayLogE;

    float dR = max(0.0f, sampleHD(rawHD, 0, logE.r, u.minLogE, u.invLogERange) - u.dMin.r);
    float dG = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(rawHD, 1, logE.g, u.minLogE, u.invLogERange) - u.dMin.g);
    float dB = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(rawHD, 2, logE.b, u.minLogE, u.invLogERange) - u.dMin.b);
    d0Tex.write(float4(dR, dG, dB, 1.0f), gid);
}

kernel void hd_dir_develop(
    texture2d<float, access::read> expTex [[texture(0)]],
    texture2d<float, access::read> dBlurTex [[texture(1)]],
    texture2d<float, access::write> densityTex [[texture(2)]],
    constant HDUniforms &u [[buffer(0)]],
    constant float *precompHD [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= densityTex.get_width() || gid.y >= densityTex.get_height()) {
        return;
    }
    float3 E = max(expTex.read(gid).rgb, float3(1e-7f));
    float3 logE = log10(E) + u.midGrayLogE;
    float3 dBlur = dBlurTex.read(gid).rgb;

    float3 inhib = float3(
        dot(u.dirRow0.xyz, dBlur),
        dot(u.dirRow1.xyz, dBlur),
        dot(u.dirRow2.xyz, dBlur)
    );
    float3 logEeff = logE - inhib;

    float dR = max(0.0f, sampleHD(precompHD, 0, logEeff.r, u.minLogE, u.invLogERange) - u.dMin.r);
    float dG = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(precompHD, 1, logEeff.g, u.minLogE, u.invLogERange) - u.dMin.g);
    float dB = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(precompHD, 2, logEeff.b, u.minLogE, u.invLogERange) - u.dMin.b);
    densityTex.write(float4(dR, dG, dB, 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 4. Exact 81-Band Beer-Lambert Spectral Readout (Scanner / Optical Print / Negative)
// ---------------------------------------------------------------------------
kernel void readout_spectral(
    texture2d<float, access::read> densityTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    texture3d<float, access::sample> lut3d [[texture(2)]],
    constant ReadoutUniforms &u [[buffer(0)]],
    // negBaseDye / printBaseDye are premultiplied by log2(10), so 10^-D == exp2(-D') below.
    constant float4 *negBaseDye [[buffer(1)]],   // 81: log2(10) * (base, dyeC, dyeM, dyeY)
    constant float4 *filterOrPrintSens [[buffer(2)]], // 81: scanner filters OR enlarger*paperSens
    constant float4 *printBaseDye [[buffer(3)]], // 81: log2(10) * (paperBase, pDyeC, pDyeM, pDyeY)
    constant float4 *viewCMF [[buffer(4)]],      // 81: viewingD65 * cieXYZ
    constant float *printHD [[buffer(5)]],       // 3 * 512 print H&D table
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }

    float3 d = densityTex.read(gid).rgb;
    d = max(select(float3(0.0f), d, isfinite(d)), float3(0.0f));
    float3 outRGB = float3(0.0f);

    if (u.mode == 0 || u.mode == 3) {
        // Virtual Scanner: integrate Beer-Lambert negative transmittance against RGB scanner channels.
        float3 Dscan;
        if (u.isBW != 0) {
            // B&W: the single silver layer is read through the green channel only.
            float Tg = 0.0f;
            for (int i = 0; i < SPECTRAL_BANDS; ++i) {
                float4 bd = negBaseDye[i];
                float Dneg = bd.x + d.x * bd.y + d.y * bd.z + d.z * bd.w;
                Tg = fma(exp2(-max(Dneg, 0.0f)), filterOrPrintSens[i].g, Tg);
            }
            Dscan = float3(-log10(max(Tg / max(u.scanBaseT.g, 1e-7f), 1e-7f)));
        } else {
            float3 T = float3(0.0f);
            for (int i = 0; i < SPECTRAL_BANDS; ++i) {
                float4 bd = negBaseDye[i];
                float Dneg = bd.x + d.x * bd.y + d.y * bd.z + d.z * bd.w;
                float trans = exp2(-max(Dneg, 0.0f));
                T = fma(float3(trans), filterOrPrintSens[i].rgb, T);
            }
            Dscan = -log10(max(T / max(u.scanBaseT.rgb, float3(1e-7f)), float3(1e-7f)));
        }
        // Convert printing density above mid-gray into linear positive light.
        float3 expStops = ((Dscan - u.scanMidD.rgb) / max(u.scanGamma.rgb, float3(0.05f))) * u.scanGamma.w;
        outRGB = 0.18f * exp(2.302585093f * clamp(expStops, float3(-6.0f), float3(4.0f)));
        // Smooth asymptotic scanner ceiling above ~0.95 to mimic scanner dynamic range gracefully
        // while keeping midtones/shadows completely linear.
        outRGB = outRGB / (1.0f + max(outRGB - 0.85f, float3(0.0f)) * 0.18f);

        if (u.mode == 3) {
            // Apply 3D .cube print/scanner LUT in display-referred sRGB space with exact texel-center alignment.
            float3 enc = linearToSRGBTransfer(clamp(outRGB, float3(0.0f), float3(1.0f)));
            float3 domSpan = max(u.lutDomainMax.xyz - u.lutDomainMin.xyz, float3(1e-6f));
            float3 normCoord = clamp((enc - u.lutDomainMin.xyz) / domSpan, float3(0.0f), float3(1.0f));
            float lutN = max(u.lutDomainMin.w, 2.0f);
            float3 uvw = (normCoord * (lutN - 1.0f) + 0.5f) / lutN;
            constexpr sampler lutSampler(coord::normalized, address::clamp_to_edge, filter::linear);
            float3 lutOut = lut3d.sample(lutSampler, uvw).rgb;
            outRGB = srgbTransferToLinear(clamp(lutOut, float3(0.0f), float3(1.0f)));
        }
    } else if (u.mode == 1) {
        // Physical Optical Print (Kodak 2383 / RA-4 Endura):
        // Enlarger lamp -> Negative transmittance -> Print paper exposure -> Print H&D -> Print dyes -> Viewing XYZ.
        float3 Epaper = float3(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float4 bd = negBaseDye[i];
            float Dneg = bd.x + d.x * bd.y + d.y * bd.z + d.z * bd.w;
            float trans = exp2(-max(Dneg, 0.0f));
            Epaper = fma(float3(trans), filterOrPrintSens[i].rgb, Epaper);
        }
        Epaper = max(Epaper * u.enlargerBalance.rgb, float3(1e-10f));
        float3 logEp = log10(Epaper);

        float dpC = max(0.0f, sampleHD(printHD, 0, logEp.r, u.printMinLogE, u.printInvLogERange) - u.printDMin.r);
        float dpM = max(0.0f, sampleHD(printHD, 1, logEp.g, u.printMinLogE, u.printInvLogERange) - u.printDMin.g);
        float dpY = max(0.0f, sampleHD(printHD, 2, logEp.b, u.printMinLogE, u.printInvLogERange) - u.printDMin.b);

        float3 xyz = float3(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float4 pbd = printBaseDye[i];
            float Dp = pbd.x + dpC * pbd.y + dpM * pbd.z + dpY * pbd.w;
            float refl = exp2(-max(Dp, 0.0f));
            xyz = fma(float3(refl), viewCMF[i].xyz, xyz);
        }
        xyz *= u.enlargerBalance.w; // normalize paper white to Y = 1.0
        outRGB = float3(
            dot(u.xyzToWorkRow0.xyz, xyz),
            dot(u.xyzToWorkRow1.xyz, xyz),
            dot(u.xyzToWorkRow2.xyz, xyz)
        );
        outRGB = max(outRGB, float3(0.0f));
        if (u.isBW != 0) {
            // Exact luminance: CIE Y maps to equal RGB in any D65-white working space (P3, Rec.2020, sRGB).
            outRGB = float3(max(xyz.y, 0.0f));
        }
    } else {
        // Physical Uninverted Negative on D65 Light Table (shows real orange mask!).
        float3 xyz = float3(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float4 bd = negBaseDye[i];
            float Dneg = bd.x + d.x * bd.y + d.y * bd.z + d.z * bd.w;
            float trans = exp2(-max(Dneg, 0.0f));
            xyz = fma(float3(trans), viewCMF[i].xyz, xyz);
        }
        outRGB = float3(
            dot(u.xyzToWorkRow0.xyz, xyz),
            dot(u.xyzToWorkRow1.xyz, xyz),
            dot(u.xyzToWorkRow2.xyz, xyz)
        );
        outRGB = max(outRGB, float3(0.0f));
    }

    outTex.write(float4(outRGB, 1.0f), gid);
}
