#include <metal_stdlib>
using namespace metal;

constant int SPECTRAL_BANDS = 81;
constant int HD_LUT_RES = 512;

struct SpectralExposeUniforms {
    float4 toRec2020Row0;
    float4 toRec2020Row1;
    float4 toRec2020Row2;
    float4 calGain;   // rgb = per-layer mid-gray calibration gain
    uint isBW;
    uint lutRes;
    float exposureGain; // 2^EV
    uint useHalation;   // 0/1: also compute the light reflected from the film base
    float4 halfSensSum; // rgb = 0.5 * sum_i(sensWeighted[i])
    float4 halfBaseSum; // rgb = 0.5 * sum_i(baseWeighted[i])
};

struct BlurUniforms {
    float invDim; // 1.0 / width (H pass) or 1.0 / height (V pass)
    int tapCount; // number of bilinear-folded tap pairs (or radius for RGB pass)
    int pad0;
    int pad1;
};

struct CombineOpticsUniforms {
    float4 bounceWeights;    // xyz = normalized geometric bounce weights (b0, b1, b2), w = useHalation (0/1)
    float4 invHaloGridSize;  // xy = 1.0 / (haloW * scale, haloH * scale), zw = 1.0 / (flareW * scale, flareH * scale)
    float4 mtfCoreWeights;   // rgb = per-channel core scatter weights, w = useFlare (0/1)
    float4 mtfFlareWeights;  // rgb = per-channel wide turbidity flare weights
    float4 chiefRayParams;   // x = 2 * d_base_mm (0 = disabled), y = focalLengthMm, z = filmWidthMm, w = filmHeightMm
    float4 mirrorShare;      // rgb = share of the returned light that is the direct beam's mirror reflection (0 = disabled)
};

struct HDUniforms {
    float minLogE;
    float invLogERange;
    float midGrayLogE;
    uint isBW;
    float4 dMin;             // xyz = dMin, w = damping omega (1.0 = full replace, <1 = mix(dPrev, dNew, omega))
    float4 dirRow0;          // xyz = inter-layer row 0, w = hasInter (0/1)
    float4 dirRow1;          // xyz = inter-layer row 1, w = hasIntra (0/1)
    float4 dirRow2;          // xyz = inter-layer row 2, w = unused
    float4 intraDiag;        // xyz = intra-layer Eberhard CSF diagonal [R, G, B]
    float4 exhaustion;       // x = developer exhaustion strength [0..1], yzw = neutral mid-gray net density
    float4 invGridSizes;     // xy = 1/(intraW*scale, intraH*scale), zw = 1/(macroW*scale, macroH*scale)
    float4 rlfExponents;     // xyz = low-intensity power-law slopes [R, G, B], w = irradiance coupling alpha
    float4 rlfTiming;        // x = lowTimeLog, y = lowRamp (0 = bypass), z = hiTimeLog, w = hiRamp (0 = bypass)
    float4 rlfHighExponents; // xyz = high-intensity exponents [R, G, B]
    float4 reversalSpan;     // xyz = reversal dSpan (dMax - dMin), w = isReversal (0/1)
};

struct ReadoutUniforms {
    uint mode; // 0 = scanner, 1 = optical print, 2 = physical negative, 3 = scanner + LUT, 4 = E-6 slide light table, 5 = E-6 slide + LUT
    uint isBW;
    float printMinLogE;
    float printInvLogERange;
    float4 scanBaseT;       // rgb = transmitted light through unexposed base, w = Callier Q-factor specularity [0..1]
    float4 scanMidD;        // rgb = mid-gray printing density above base, w = useAdx16Matrix (0/1)
    float4 scanGamma;       // rgb = effective gamma slope for scanner inversion, w = contrast
    float4 enlargerBalance; // rgb = dichroic CMY enlarger gains, w = paperWhiteNorm (or slideWhiteNorm)
    float4 printDMin;       // rgb = print paper D_min, w = lutInputSpace (0=srgb, 1=cineonLog, 2=adx10, 3=linear)
    float4 xyzToWorkRow0;
    float4 xyzToWorkRow1;
    float4 xyzToWorkRow2;
    float4 lutDomainMin;    // xyz = DOMAIN_MIN, w = float(LUT_3D_SIZE)
    float4 lutDomainMax;    // xyz = DOMAIN_MAX, w = unused
    float4 wcParams;        // x = isReflective (0/1), y = (1-r1)*(1-r2), z = r2, w = rSpec
};

struct EnlargerOpticsUniforms {
    float4 invFlareGrid;    // xy = 1.0 / (flareW * scale, flareH * scale), z = enlargerFlare [0..0.05], w = irradScale (for fp16 headroom)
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
    texture2d<float, access::write> baseTex [[texture(3)]], // light each layer gets back from the base, before it spreads
    constant SpectralExposeUniforms &u [[buffer(0)]],
    constant float4 *sensWeighted [[buffer(1)]], // 81 entries: sceneIlluminant(lambda) * filmSens_rgb(lambda)
    constant float4 *baseWeighted [[buffer(2)]], // 81 entries: sensWeighted * baseTransmittance(lambda) * halation strength_rgb
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= expTex.get_width() || gid.y >= expTex.get_height()) {
        return;
    }

    float3 inRGB = inTex.read(gid).rgb;
    inRGB = select(float3(0.0f), inRGB, isfinite(inRGB));
    float3 rawRGB = clamp(inRGB, float3(-1e20f), float3(1e20f)) * u.exposureGain;
    rawRGB = select(float3(0.0f), rawRGB, isfinite(rawRGB));
    float3 rec = float3(
        dot(u.toRec2020Row0.xyz, rawRGB),
        dot(u.toRec2020Row1.xyz, rawRGB),
        dot(u.toRec2020Row2.xyz, rawRGB)
    );
    rec = max(select(float3(0.0f), rec, isfinite(rec)), float3(0.0f));

    float maxC = max(rec.r, max(rec.g, rec.b));
    if (maxC <= 1e-8f) {
        expTex.write(float4(0.0f), gid);
        if (u.useHalation != 0) {
            baseTex.write(float4(0.0f), gid);
        }
        return;
    }

    float invMax = 1.0f / maxC;
    uint face;
    float uCoord;
    float vCoord;
    if (rec.r >= rec.g && rec.r >= rec.b) {
        face = 0;
        uCoord = rec.g * invMax;
        vCoord = rec.b * invMax;
    } else if (rec.g >= rec.r && rec.g >= rec.b) {
        face = 1;
        uCoord = rec.r * invMax;
        vCoord = rec.b * invMax;
    } else {
        face = 2;
        uCoord = rec.r * invMax;
        vCoord = rec.g * invMax;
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
    float3 E;
    float3 B = float3(0.0f);
    if (u.isBW != 0) {
        // B&W film has one emulsion layer (x) and one reflection into it (y).
        float2 sumS = float2(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float t = float(i) * (1.0f / 80.0f);
            float p = fma(fma(c.x, t, c.y), t, c.z);
            sumS = fma(float2(p * rsqrt(1.0f + p * p)), float2(sensWeighted[i].r, baseWeighted[i].r), sumS);
        }
        E = float3(fma(0.5f, sumS.x, u.halfSensSum.r));
        B = float3(fma(0.5f, sumS.y, u.halfBaseSum.r));
    } else if (u.useHalation != 0) {
        float3 sumS = float3(0.0f);
        float3 sumB = float3(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float t = float(i) * (1.0f / 80.0f);
            float p = fma(fma(c.x, t, c.y), t, c.z);
            float3 s = float3(p * rsqrt(1.0f + p * p));
            sumS = fma(s, sensWeighted[i].rgb, sumS);
            sumB = fma(s, baseWeighted[i].rgb, sumB);
        }
        E = fma(float3(0.5f), sumS, u.halfSensSum.rgb);
        B = fma(float3(0.5f), sumB, u.halfBaseSum.rgb);
    } else {
        float3 sumS = float3(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float t = float(i) * (1.0f / 80.0f);
            float p = fma(fma(c.x, t, c.y), t, c.z);
            sumS = fma(float3(p * rsqrt(1.0f + p * p)), sensWeighted[i].rgb, sumS);
        }
        E = fma(float3(0.5f), sumS, u.halfSensSum.rgb);
    }

    // Scale by 2*maxC (table solved for max channel = 0.5) and mid-gray calibration gains.
    float3 gain = (2.0f * maxC) * u.calGain.rgb;
    E = max(E * gain, float3(0.0f));
    if (u.useHalation != 0) {
        // A characteristic curve is measured on large even patches, so it already contains the light reflected from the
        // base. Split the calibrated exposure into the share that stays here and the share the halo spreads: they add up
        // to E again wherever the scene is even, whatever its colour.
        B = max(B * gain, float3(0.0f));
        float3 share = E / max(E + B, float3(1e-20f));
        B = B * share;
        E = E * share;
        B = select(float3(0.0f), B, isfinite(B));
        baseTex.write(float4(min(B, float3(65000.0f)), 1.0f), gid);
    }
    // Clamp below FP16 max (65504) so blur/halation stages never produce +Inf/NaN blotches.
    E = select(float3(0.0f), E, isfinite(E));
    expTex.write(float4(min(E, float3(65000.0f)), 1.0f), gid);
}

// ---------------------------------------------------------------------------
// 2. Separable Gaussian Blur & 4x Downsample (for MTF, Halation, DIR Diffusion)
// ---------------------------------------------------------------------------
kernel void box_downsample_2x(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }
    uint inW = inTex.get_width();
    uint inH = inTex.get_height();
    uint x0 = gid.x * 2;
    uint y0 = gid.y * 2;
    uint x1 = min(x0 + 1, inW - 1);
    uint y1 = min(y0 + 1, inH - 1);

    float4 acc = inTex.read(uint2(x0, y0))
               + inTex.read(uint2(x1, y0))
               + inTex.read(uint2(x0, y1))
               + inTex.read(uint2(x1, y1));
    outTex.write(acc * 0.25f, gid);
}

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

// Hardware bilinear tap-folded separable Gaussian blur:
// taps[0] = (w0, 0), taps[1..tapCount] = (w_k + w_{k+1}, k + w_{k+1}/(w_k + w_{k+1})).
// Cuts texture fetches nearly in half while staying mathematically identical (including boundaries).
kernel void separable_blur_h(
    texture2d<float, access::sample> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BlurUniforms &u [[buffer(0)]],
    constant float2 *taps [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float invW = u.invDim;
    float v = (float(gid.y) + 0.5f) / float(h);
    float cx = float(gid.x) + 0.5f;

    float4 acc = inTex.sample(linSampler, float2(cx * invW, v)) * taps[0].x;
    for (int k = 1; k <= u.tapCount; ++k) {
        float2 t = taps[k];
        float4 sL = inTex.sample(linSampler, float2((cx - t.y) * invW, v));
        float4 sR = inTex.sample(linSampler, float2((cx + t.y) * invW, v));
        acc = fma(sL + sR, float4(t.x), acc);
    }
    outTex.write(acc, gid);
}

kernel void separable_blur_v(
    texture2d<float, access::sample> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BlurUniforms &u [[buffer(0)]],
    constant float2 *taps [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float invH = u.invDim;
    float uCoord = (float(gid.x) + 0.5f) / float(w);
    float cy = float(gid.y) + 0.5f;

    float4 acc = inTex.sample(linSampler, float2(uCoord, cy * invH)) * taps[0].x;
    for (int k = 1; k <= u.tapCount; ++k) {
        float2 t = taps[k];
        float4 sT = inTex.sample(linSampler, float2(uCoord, (cy - t.y) * invH));
        float4 sB = inTex.sample(linSampler, float2(uCoord, (cy + t.y) * invH));
        acc = fma(sT + sB, float4(t.x), acc);
    }
    outTex.write(acc, gid);
}

// Per-channel [R, G, B, A] separable Gaussian blur for emulsion layer-depth scattering MTF.
kernel void separable_blur_h_rgb(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BlurUniforms &u [[buffer(0)]],
    constant float4 *weights [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(outTex.get_width());
    int h = int(outTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) {
        return;
    }

    float4 acc = inTex.read(gid) * weights[0];
    for (int k = 1; k <= u.tapCount; ++k) {
        int xL = max(int(gid.x) - k, 0);
        int xR = min(int(gid.x) + k, w - 1);
        acc = fma(inTex.read(uint2(xL, gid.y)) + inTex.read(uint2(xR, gid.y)), weights[k], acc);
    }
    outTex.write(acc, gid);
}

kernel void separable_blur_v_rgb(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BlurUniforms &u [[buffer(0)]],
    constant float4 *weights [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(outTex.get_width());
    int h = int(outTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) {
        return;
    }

    float4 acc = inTex.read(gid) * weights[0];
    for (int k = 1; k <= u.tapCount; ++k) {
        int yT = max(int(gid.y) - k, 0);
        int yB = min(int(gid.y) + k, h - 1);
        acc = fma(inTex.read(uint2(gid.x, yT)) + inTex.read(uint2(gid.x, yB)), weights[k], acc);
    }
    outTex.write(acc, gid);
}

kernel void combine_optics(
    texture2d<float, access::read> sharpTex [[texture(0)]],
    texture2d<float, access::read> mtfCoreTex [[texture(1)]],
    texture2d<float, access::sample> halo1 [[texture(2)]],
    texture2d<float, access::sample> halo2 [[texture(3)]],
    texture2d<float, access::sample> halo3 [[texture(4)]],
    texture2d<float, access::write> outTex [[texture(5)]],
    texture2d<float, access::sample> mtfFlareTex [[texture(6)]],
    texture2d<float, access::sample> baseLightTex [[texture(7)]], // unspread base light, read only with the chief-ray tilt
    constant CombineOpticsUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = outTex.get_width();
    uint h = outTex.get_height();
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float3 sharp = sharpTex.read(gid).rgb;
    float3 mtfCore = mtfCoreTex.read(gid).rgb;
    float3 wCore = u.mtfCoreWeights.rgb;
    float3 wFlare = (u.mtfCoreWeights.w > 0.5f) ? u.mtfFlareWeights.rgb : float3(0.0f);
    float3 wSharp = max(float3(0.0f), float3(1.0f) - wCore - wFlare);
    float3 exposed = sharp * wSharp + mtfCore * wCore;
    if (u.mtfCoreWeights.w > 0.5f) {
        float2 uvFlare = (float2(gid) + 0.5f) * u.invHaloGridSize.zw;
        exposed += mtfFlareTex.sample(linSampler, uvFlare).rgb * wFlare;
    }

    if (u.bounceWeights.w > 0.5f) {
        float2 uv = (float2(gid) + 0.5f) * u.invHaloGridSize.xy;
        // Light each layer gets back from the base (halation strength included, see spectral_expose), spread by the
        // halation PSF (Fresnel-TIR FFT or Gaussian bounces, whose weights add up to 1).
        float3 halo = halo1.sample(linSampler, uv).rgb * u.bounceWeights.x;
        if (u.bounceWeights.y > 1e-5f) {
            halo += halo2.sample(linSampler, uv).rgb * u.bounceWeights.y;
        }
        if (u.bounceWeights.z > 1e-5f) {
            halo += halo3.sample(linSampler, uv).rgb * u.bounceWeights.z;
        }
        if (u.chiefRayParams.x > 1e-5f) {
            // Chief-ray tilt: the direct beam crosses the base at the lens's field angle phi (Snell, n = 1.49), and its weak
            // mirror reflection lands 2 * d * tan(phi) further out. The scattered light's ring stays centred.
            float2 filmDim = u.chiefRayParams.zw;
            float2 pMm = ((float2(gid) + 0.5f) / float2(float(w), float(h)) - 0.5f) * filmDim;
            float2 sinPhi = pMm * rsqrt(dot(pMm, pMm) + u.chiefRayParams.y * u.chiefRayParams.y) * (1.0f / 1.49f);
            float2 deltaMm = u.chiefRayParams.x * sinPhi * rsqrt(1.0f - dot(sinPhi, sinPhi));
            float2 deltaPx = deltaMm * (float2(float(w), float(h)) / filmDim);
            halo = mix(halo, baseLightTex.sample(linSampler, uv - deltaPx * u.invHaloGridSize.xy).rgb, u.mirrorShare.rgb);
        }
        exposed += halo;
    }

    exposed = select(float3(0.0f), exposed, isfinite(exposed));
    exposed = clamp(exposed, float3(0.0f), float3(65000.0f));
    outTex.write(float4(exposed, 1.0f), gid);
}

inline float3 applyReciprocity(float3 logERel, constant HDUniforms &u) {
    float3 loss = float3(0.0f);
    if (u.rlfTiming.y > 0.0f) {
        // Pixel-wise low-intensity reciprocity failure, a power law in time plus an irradiance term: dimmer regions (logERel < 0) lose more exposure.
        float3 xi = float3(u.rlfTiming.x) - u.rlfExponents.w * clamp(logERel, float3(-2.5f), float3(2.5f));
        float3 softXi = 0.5f * (xi + sqrt(xi * xi + float3(0.04f)));
        loss += u.rlfExponents.xyz * softXi * u.rlfTiming.y;
    }
    if (u.rlfTiming.w > 0.0f) {
        // High-intensity reciprocity failure for microsecond flash/strobe exposures (< 1/10,000 s).
        float3 hiXi = float3(u.rlfTiming.z) + 0.25f * clamp(logERel, float3(-2.5f), float3(2.5f));
        float3 softHi = 0.5f * (hiXi + sqrt(hiXi * hiXi + float3(0.04f)));
        loss += u.rlfHighExponents.xyz * softHi * u.rlfTiming.w;
    }
    return logERel - loss;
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
    float3 logERel = log10(E);
    if (u.rlfTiming.y > 0.0f || u.rlfTiming.w > 0.0f) {
        logERel = applyReciprocity(logERel, u);
    }
    float3 logE = logERel + u.midGrayLogE;

    float dR = max(0.0f, sampleHD(rawHD, 0, logE.r, u.minLogE, u.invLogERange) - u.dMin.r);
    float dG = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(rawHD, 1, logE.g, u.minLogE, u.invLogERange) - u.dMin.g);
    float dB = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(rawHD, 2, logE.b, u.minLogE, u.invLogERange) - u.dMin.b);
    d0Tex.write(float4(dR, dG, dB, 1.0f), gid);
}

kernel void hd_dir_develop(
    texture2d<float, access::read> expTex [[texture(0)]],
    texture2d<float, access::read> dInterTex [[texture(1)]],
    texture2d<float, access::sample> dIntraTex [[texture(2)]],
    texture2d<float, access::sample> dMacroTex [[texture(3)]],
    texture2d<float, access::read> dPrevTex [[texture(4)]],
    texture2d<float, access::write> densityTex [[texture(5)]],
    constant HDUniforms &u [[buffer(0)]],
    constant float *precompHD [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= densityTex.get_width() || gid.y >= densityTex.get_height()) {
        return;
    }
    float3 E = max(expTex.read(gid).rgb, float3(1e-7f));
    float3 logERel = log10(E);
    if (u.rlfTiming.y > 0.0f || u.rlfTiming.w > 0.0f) {
        logERel = applyReciprocity(logERel, u);
    }
    float3 logE = logERel + u.midGrayLogE;

    float3 inhib = float3(0.0f);
    bool isReversal = (u.reversalSpan.w > 0.5f);
    float3 revSpan = u.reversalSpan.xyz;
    if (u.dirRow0.w > 0.5f) {
        float3 dInter = dInterTex.read(gid).rgb;
        float3 dSrc = isReversal ? max(float3(0.0f), revSpan - dInter) : dInter;
        inhib += float3(
            dot(u.dirRow0.xyz, dSrc),
            dot(u.dirRow1.xyz, dSrc),
            dot(u.dirRow2.xyz, dSrc)
        );
    }
    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    if (u.dirRow1.w > 0.5f) {
        float2 uvIntra = (float2(gid) + 0.5f) * u.invGridSizes.xy;
        float3 dIntra = dIntraTex.sample(linSampler, uvIntra).rgb;
        float3 dSrc = isReversal ? max(float3(0.0f), revSpan - dIntra) : dIntra;
        inhib += u.intraDiag.xyz * dSrc;
    }
    if (u.exhaustion.x > 1e-4f) {
        float2 uvMacro = (float2(gid) + 0.5f) * u.invGridSizes.zw;
        float3 dMacro = dMacroTex.sample(linSampler, uvMacro).rgb;
        float3 dSrc = isReversal ? max(float3(0.0f), revSpan - dMacro) : dMacro;
        float3 dRef = isReversal ? max(float3(0.0f), revSpan - u.exhaustion.yzw) : u.exhaustion.yzw;
        float3 excess = max(float3(0.0f), dSrc - dRef);
        if (u.isBW != 0) {
            inhib.r += u.exhaustion.x * 0.45f * excess.r;
        } else {
            inhib += u.exhaustion.x * 0.45f * excess;
        }
    }
    float3 logEeff = logE - inhib;

    float dR = max(0.0f, sampleHD(precompHD, 0, logEeff.r, u.minLogE, u.invLogERange) - u.dMin.r);
    float dG = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(precompHD, 1, logEeff.g, u.minLogE, u.invLogERange) - u.dMin.g);
    float dB = (u.isBW != 0) ? 0.0f : max(0.0f, sampleHD(precompHD, 2, logEeff.b, u.minLogE, u.invLogERange) - u.dMin.b);
    float3 dNew = float3(dR, dG, dB);
    float omega = u.dMin.w;
    if (omega < 0.999f) {
        dNew = mix(dPrevTex.read(gid).rgb, dNew, omega);
    }
    densityTex.write(float4(dNew, 1.0f), gid);
}

/// The film's density at a pixel, moved by the shift that keeps grain from changing the area's mean light (GrainTone.swift).
inline float3 readoutDensity(
    texture2d<float, access::read> densityTex, texture2d<float, access::read> macroTex,
    texture3d<float, access::sample> toneShift, float4 shiftInvSpan, uint2 gid
) {
    float3 d = densityTex.read(gid).rgb;
    if (shiftInvSpan.w > 0.5f) {
        constexpr sampler shiftSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float3 n = float3(toneShift.get_width(), toneShift.get_height(), toneShift.get_depth());
        float3 q = saturate(macroTex.read(gid).rgb * shiftInvSpan.xyz);
        d += toneShift.sample(shiftSampler, (q * (n - 1.0f) + 0.5f) / n).rgb;
    }
    return max(select(float3(0.0f), d, isfinite(d)), float3(0.0f));
}

/// Callier effect of B&W silver in a condenser's directed light, as `Spectral.callierEffectiveDensity`:
/// D_eff = D * [1 + s * 1.1 / (1 + 0.75 * D)].
inline float callierDensity(float d, float s) {
    return (s > 1e-4f) ? d * (1.0f + s * 1.1f / (1.0f + 0.75f * d)) : d;
}

/// Brings a slide or print into 0...1, so files hold what the screen shows. `y` is its luminance, at most 1 (clear film or
/// paper white). Greys keep their value at contrast 1.
inline float3 rollOffToWhite(float3 rgb, float y, float contrast) {
    // A bright saturated colour can lie outside the working space, with one channel above 1. Darken it a little, all channels
    // alike to keep the hue: the brightest may use 80% of the room between the luminance and 1.0, then a hyperbola approaches 1.0.
    float room = max(1.0f - y, 0.0f);
    float peak = max(rgb.r, max(rgb.g, rgb.b));
    float over = peak - y - 0.8f * room;
    if (over > 0.0f) {
        rgb *= (y + 0.8f * room + 0.2f * room * over / (over + 0.2f * room)) / peak;
    }
    if (abs(contrast - 1.0f) > 1e-4f) {
        rgb = 0.18f * pow(max(rgb / 0.18f, float3(1e-7f)), float3(contrast));
        // More contrast moves white from 1.0 to `white`. A hyperbola that leaves 0.5 with slope 1 brings exactly that back
        // to 1.0. It works on the brightest channel and scales the others with it, which keeps the hue.
        float white = 0.18f * pow(1.0f / 0.18f, contrast);
        peak = max(rgb.r, max(rgb.g, rgb.b));
        if (white > 1.0f && peak > 0.5f) {
            float t = peak - 0.5f;
            rgb *= (0.5f + t / (1.0f + t * (2.0f - 1.0f / (white - 0.5f)))) / peak;
        }
    }
    return min(rgb, 1.0f);
}

// ---------------------------------------------------------------------------
// 4. 81-Band Beer-Lambert Spectral Readout (Scanner / Optical Print / Negative)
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
    texture2d<float, access::read> macroTex [[texture(3)]],
    texture3d<float, access::sample> toneShift [[texture(4)]],
    constant float4 &shiftInvSpan [[buffer(6)]], // xyz = 1 / density range per layer, w = 1 with grain, 0 without
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }

    float3 d = readoutDensity(densityTex, macroTex, toneShift, shiftInvSpan, gid);
    if (u.isBW != 0) {
        d.x = callierDensity(d.x, u.scanBaseT.w);
    }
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

        // Delta density above neutral mid-gray (optionally decoupled through the CDD->CID matrix of the Academy's ADX-to-ACES transform).
        float3 deltaD = Dscan - u.scanMidD.rgb;
        if (u.isBW == 0 && u.scanMidD.w > 0.5f) {
            float3 cdd = deltaD * float3(1.00f, 0.92f, 0.95f);
            deltaD = float3(
                dot(float3(0.75573f, 0.22197f,  0.02230f), cdd),
                dot(float3(0.05901f, 0.96928f, -0.02829f), cdd),
                dot(float3(0.16134f, 0.07406f,  0.76460f), cdd)
            );
        }

        // Convert density above mid-gray into linear positive light.
        float3 expStops = (deltaD / max(u.scanGamma.rgb, float3(0.05f))) * u.scanGamma.w;
        outRGB = 0.18f * exp(2.302585093f * clamp(expStops, float3(-6.0f), float3(4.0f)));
        // Scanner shoulder: linear up to 0.85, then a hyperbola that leaves with slope 1 and approaches 1.0 slowly enough
        // to keep +3, +4 and +6 EV apart in a 16-bit file. Nothing exceeds 1.0, so files hold what the screen shows.
        float3 over = max(outRGB - 0.85f, float3(0.0f));
        outRGB = min(outRGB, float3(0.85f)) + 0.15f * over / (over + 0.15f);

        if (u.mode == 3) {
            // Apply 3D .cube print/scanner LUT using the selected input encoding with exact texel-center alignment.
            uint lutSpace = uint(u.printDMin.w + 0.5f);
            float3 enc;
            if (lutSpace == 1) {
                // Kodak Cineon 10-bit Log printing density (black=95, mid-gray=470 at D=0.75, 0.002 D/code).
                float3 dCineon = (Dscan - u.scanMidD.rgb) * u.scanGamma.w + float3(0.75f);
                enc = clamp((float3(95.0f) + dCineon * 500.0f) * (1.0f / 1023.0f), float3(0.0f), float3(1.0f));
            } else if (lutSpace == 2) {
                // SMPTE ST 2065-3 ADX10 printing density encoding.
                float3 adxScale = (u.isBW != 0) ? float3(1.0f) : float3(1.00f, 0.92f, 0.95f);
                float3 dAdx = max((Dscan - u.scanMidD.rgb) * u.scanGamma.w + u.scanMidD.rgb, float3(0.0f));
                enc = clamp(4.0f * (adxScale * (8000.0f / 65535.0f) * dAdx + float3(1520.0f / 65535.0f)), float3(0.0f), float3(1.0f));
            } else if (lutSpace == 3) {
                // Direct linear domain input.
                enc = clamp(outRGB, u.lutDomainMin.xyz, u.lutDomainMax.xyz);
            } else {
                // Display-referred sRGB OETF (default).
                enc = linearToSRGBTransfer(clamp(outRGB, float3(0.0f), float3(1.0f)));
            }
            float3 domSpan = max(u.lutDomainMax.xyz - u.lutDomainMin.xyz, float3(1e-6f));
            float3 normCoord = clamp((enc - u.lutDomainMin.xyz) / domSpan, float3(0.0f), float3(1.0f));
            float lutN = max(u.lutDomainMin.w, 2.0f);
            float3 uvw = (normCoord * (lutN - 1.0f) + 0.5f) / lutN;
            constexpr sampler lutSampler(coord::normalized, address::clamp_to_edge, filter::linear);
            float3 lutOut = lut3d.sample(lutSampler, uvw).rgb;
            if (lutSpace == 3) {
                outRGB = clamp(lutOut, float3(0.0f), float3(1.0f));
            } else {
                outRGB = srgbTransferToLinear(clamp(lutOut, float3(0.0f), float3(1.0f)));
            }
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
        bool isReflective = (u.wcParams.x > 0.5f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float4 pbd = printBaseDye[i];
            float refl;
            if (isReflective) {
                // Clapper-Yule-type multiple internal reflection for reflective RA-4 paper (constant path lengths):
                // pbd.x = bare paper base reflectance R_g(lambda); pbd.yzw = 2 * log2(10) * dye_CMY(lambda).
                float twoD = max(dpC * pbd.y + dpM * pbd.z + dpY * pbd.w, 0.0f);
                float uRefl = pbd.x * exp2(-twoD);
                refl = u.wcParams.w + (u.wcParams.y * uRefl) / max(1.0f - u.wcParams.z * uRefl, 1e-4f);
            } else {
                float Dp = pbd.x + dpC * pbd.y + dpM * pbd.z + dpY * pbd.w;
                refl = exp2(-max(Dp, 0.0f));
            }
            xyz = fma(float3(refl), viewCMF[i].xyz, xyz);
        }
        xyz *= u.enlargerBalance.w; // normalize paper white to Y = 1.0
        outRGB = float3(
            dot(u.xyzToWorkRow0.xyz, xyz),
            dot(u.xyzToWorkRow1.xyz, xyz),
            dot(u.xyzToWorkRow2.xyz, xyz)
        );
        outRGB = rollOffToWhite(max(outRGB, float3(0.0f)), xyz.y, 1.0f);
        if (u.isBW != 0) {
            // Exact luminance: CIE Y maps to equal RGB in any D65-white working space (P3, Rec.2020, sRGB).
            outRGB = float3(clamp(xyz.y, 0.0f, 1.0f));
        }
    } else if (u.mode == 4 || u.mode == 5) {
        // E-6 Color Reversal (Positive Slide Film) Direct Light-Table Projection with Bradford CAT.
        float3 xyz = float3(0.0f);
        for (int i = 0; i < SPECTRAL_BANDS; ++i) {
            float4 bd = negBaseDye[i];
            float Dslide = bd.x + d.x * bd.y + d.y * bd.z + d.z * bd.w;
            float trans = exp2(-max(Dslide, 0.0f));
            xyz = fma(float3(trans), viewCMF[i].xyz, xyz);
        }
        xyz *= u.enlargerBalance.w; // normalize clear transparency base white to Y = 1.0
        outRGB = float3(
            dot(u.xyzToWorkRow0.xyz, xyz),
            dot(u.xyzToWorkRow1.xyz, xyz),
            dot(u.xyzToWorkRow2.xyz, xyz)
        );
        outRGB = rollOffToWhite(max(outRGB, float3(0.0f)), xyz.y, u.scanGamma.w);
        if (u.mode == 5) {
            uint lutSpace = uint(u.printDMin.w + 0.5f);
            float3 enc = (lutSpace == 3)
                ? clamp(outRGB, u.lutDomainMin.xyz, u.lutDomainMax.xyz)
                : linearToSRGBTransfer(clamp(outRGB, float3(0.0f), float3(1.0f)));
            float3 domSpan = max(u.lutDomainMax.xyz - u.lutDomainMin.xyz, float3(1e-6f));
            float3 normCoord = clamp((enc - u.lutDomainMin.xyz) / domSpan, float3(0.0f), float3(1.0f));
            float lutN = max(u.lutDomainMin.w, 2.0f);
            float3 uvw = (normCoord * (lutN - 1.0f) + 0.5f) / lutN;
            constexpr sampler lutSampler(coord::normalized, address::clamp_to_edge, filter::linear);
            float3 lutOut = lut3d.sample(lutSampler, uvw).rgb;
            outRGB = (lutSpace == 3) ? clamp(lutOut, float3(0.0f), float3(1.0f)) : srgbTransferToLinear(clamp(lutOut, float3(0.0f), float3(1.0f)));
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

// ---------------------------------------------------------------------------
// 5. Enlarger Optical Veiling Flare & Lens MTF Split Pass (used only when active in Mode 1)
// ---------------------------------------------------------------------------
kernel void enlarger_expose_paper(
    texture2d<float, access::read> densityTex [[texture(0)]],
    texture2d<float, access::write> paperIrradTex [[texture(1)]],
    constant ReadoutUniforms &u [[buffer(0)]],
    constant float4 *negBaseDye [[buffer(1)]],
    constant float4 *printSens [[buffer(2)]],
    constant EnlargerOpticsUniforms &eu [[buffer(3)]],
    texture2d<float, access::read> macroTex [[texture(3)]],
    texture3d<float, access::sample> toneShift [[texture(4)]],
    constant float4 &shiftInvSpan [[buffer(6)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= paperIrradTex.get_width() || gid.y >= paperIrradTex.get_height()) {
        return;
    }
    float3 d = readoutDensity(densityTex, macroTex, toneShift, shiftInvSpan, gid);
    if (u.isBW != 0) {
        d.x = callierDensity(d.x, u.scanBaseT.w);
    }
    float3 Epaper = float3(0.0f);
    for (int i = 0; i < SPECTRAL_BANDS; ++i) {
        float4 bd = negBaseDye[i];
        float Dneg = bd.x + d.x * bd.y + d.y * bd.z + d.z * bd.w;
        float trans = exp2(-max(Dneg, 0.0f));
        Epaper = fma(float3(trans), printSens[i].rgb, Epaper);
    }
    // Scale into fp16-centered irradiance units (mid-gray ~ 1.0) so blur/downsample preserves 8+ decades.
    float3 scaled = clamp(Epaper * u.enlargerBalance.rgb * eu.invFlareGrid.w, float3(1e-4f), float3(60000.0f));
    paperIrradTex.write(float4(scaled, 1.0f), gid);
}

kernel void readout_print_from_irradiance(
    texture2d<float, access::read> mtfIrradTex [[texture(0)]],
    texture2d<float, access::sample> flareIrradTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant ReadoutUniforms &u [[buffer(0)]],
    constant float4 *printBaseDye [[buffer(1)]],
    constant float4 *viewCMF [[buffer(2)]],
    constant float *printHD [[buffer(3)]],
    constant EnlargerOpticsUniforms &eu [[buffer(4)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }
    float3 Escaled = max(mtfIrradTex.read(gid).rgb, float3(1e-7f));
    float flareAmt = eu.invFlareGrid.z;
    if (flareAmt > 1e-5f) {
        constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(gid) + 0.5f) * eu.invFlareGrid.xy;
        float3 Eflare = max(flareIrradTex.sample(linSampler, uv).rgb, float3(0.0f));
        Escaled = mix(Escaled, Eflare, flareAmt);
    }
    float3 Epaper = max(Escaled / max(eu.invFlareGrid.w, 1e-10f), float3(1e-10f));
    float3 logEp = log10(Epaper);

    float dpC = max(0.0f, sampleHD(printHD, 0, logEp.r, u.printMinLogE, u.printInvLogERange) - u.printDMin.r);
    float dpM = max(0.0f, sampleHD(printHD, 1, logEp.g, u.printMinLogE, u.printInvLogERange) - u.printDMin.g);
    float dpY = max(0.0f, sampleHD(printHD, 2, logEp.b, u.printMinLogE, u.printInvLogERange) - u.printDMin.b);

    float3 xyz = float3(0.0f);
    bool isReflective = (u.wcParams.x > 0.5f);
    for (int i = 0; i < SPECTRAL_BANDS; ++i) {
        float4 pbd = printBaseDye[i];
        float refl;
        if (isReflective) {
            float twoD = max(dpC * pbd.y + dpM * pbd.z + dpY * pbd.w, 0.0f);
            float uRefl = pbd.x * exp2(-twoD);
            refl = u.wcParams.w + (u.wcParams.y * uRefl) / max(1.0f - u.wcParams.z * uRefl, 1e-4f);
        } else {
            float Dp = pbd.x + dpC * pbd.y + dpM * pbd.z + dpY * pbd.w;
            refl = exp2(-max(Dp, 0.0f));
        }
        xyz = fma(float3(refl), viewCMF[i].xyz, xyz);
    }
    xyz *= u.enlargerBalance.w;
    float3 outRGB = float3(
        dot(u.xyzToWorkRow0.xyz, xyz),
        dot(u.xyzToWorkRow1.xyz, xyz),
        dot(u.xyzToWorkRow2.xyz, xyz)
    );
    outRGB = rollOffToWhite(max(outRGB, float3(0.0f)), xyz.y, 1.0f);
    if (u.isBW != 0) {
        outRGB = float3(clamp(xyz.y, 0.0f, 1.0f));
    }
    outTex.write(float4(outRGB, 1.0f), gid);
}
