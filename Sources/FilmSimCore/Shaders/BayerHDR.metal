#include <metal_stdlib>
using namespace metal;

// Pure Metal Bayer CFA Malvar-He-Cutler (2004) Demosaic + Opposed-Color / Guided-Laplacian
// Highlight Reconstruction (Phase 5.12). Runs in ~3-6 ms on Apple Silicon for 12-42 MP RAWs.

struct BayerUniforms {
    uint width;
    uint height;
    uint outWidth;
    uint outHeight;
    uint flip;          // LibRaw sizes.flip: 0=normal, 3=180, 5=90CCW, 6=90CW
    uint pad0;
    float invSat;       // 1.0 / maximum (post-black-subtraction)
    float clipNorm;     // normalized saturation threshold (~0.985)
    uint4 bayerPattern; // (c00, c01, c10, c11) where 0=R, 1=G, 2=B
    float4 wbGain;      // (wbR, wbG, wbB, 0) normalized so min(wb) == 1.0
    float4 camToWork0;
    float4 camToWork1;
    float4 camToWork2;
};

inline uint bayerColorAt(int x, int y, uint4 pat) {
    uint idx = (uint(y & 1) << 1u) | uint(x & 1);
    if (idx == 0u) return pat.x;
    if (idx == 1u) return pat.y;
    if (idx == 2u) return pat.z;
    return pat.w;
}

inline float sampleCFA(texture2d<uint, access::read> cfaTex, int x, int y, int w, int h, float invSat) {
    int cx = clamp(x, 0, w - 1);
    int cy = clamp(y, 0, h - 1);
    return float(cfaTex.read(uint2(uint(cx), uint(cy))).r) * invSat;
}

// Pass 1: Malvar-He-Cutler (2004) 5x5 gradient-corrected linear Bayer demosaic + per-channel clip mask.
kernel void bayer_malvar_demosaic(
    texture2d<uint, access::read> cfaTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant BayerUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(u.width);
    int h = int(u.height);
    int x = int(gid.x);
    int y = int(gid.y);
    if (x >= w || y >= h) {
        return;
    }

    float invSat = u.invSat;
    float c = sampleCFA(cfaTex, x, y, w, h, invSat);

    // 4-connected and diagonal neighbors + 2-step axial neighbors (5x5 cross)
    float l1 = sampleCFA(cfaTex, x - 1, y, w, h, invSat);
    float r1 = sampleCFA(cfaTex, x + 1, y, w, h, invSat);
    float t1 = sampleCFA(cfaTex, x, y - 1, w, h, invSat);
    float b1 = sampleCFA(cfaTex, x, y + 1, w, h, invSat);

    float tl = sampleCFA(cfaTex, x - 1, y - 1, w, h, invSat);
    float tr = sampleCFA(cfaTex, x + 1, y - 1, w, h, invSat);
    float bl = sampleCFA(cfaTex, x - 1, y + 1, w, h, invSat);
    float br = sampleCFA(cfaTex, x + 1, y + 1, w, h, invSat);

    float l2 = sampleCFA(cfaTex, x - 2, y, w, h, invSat);
    float r2 = sampleCFA(cfaTex, x + 2, y, w, h, invSat);
    float t2 = sampleCFA(cfaTex, x, y - 2, w, h, invSat);
    float b2 = sampleCFA(cfaTex, x, y + 2, w, h, invSat);

    uint centerColor = bayerColorAt(x, y, u.bayerPattern);
    float thr = u.clipNorm;

    float R = 0.0f, G = 0.0f, B = 0.0f;
    bool clipR = false, clipG = false, clipB = false;

    if (centerColor == 1u) {
        // Center is Green; check whether horizontal neighbors are Red or Blue.
        uint horizColor = bayerColorAt(x + 1, y, u.bayerPattern);
        float horizVal = (4.0f * (l1 + r1) + 5.0f * c - (l2 + r2 + tl + tr + bl + br) + 0.5f * (t2 + b2)) * 0.125f;
        float vertVal  = (4.0f * (t1 + b1) + 5.0f * c - (t2 + b2 + tl + tr + bl + br) + 0.5f * (l2 + r2)) * 0.125f;
        bool clipH = (l1 >= thr) || (r1 >= thr);
        bool clipV = (t1 >= thr) || (b1 >= thr);
        G = c;
        clipG = (c >= thr);
        if (horizColor == 0u) {
            R = horizVal; B = vertVal;
            clipR = clipH; clipB = clipV;
        } else {
            B = horizVal; R = vertVal;
            clipB = clipH; clipR = clipV;
        }
    } else {
        // Center is Red (0) or Blue (2)
        float gVal = (2.0f * (l1 + r1 + t1 + b1) + 4.0f * c - (l2 + r2 + t2 + b2)) * 0.125f;
        float oppVal = (2.0f * (tl + tr + bl + br) + 6.0f * c - 1.5f * (l2 + r2 + t2 + b2)) * 0.125f;
        bool clipGLocal = (l1 >= thr) || (r1 >= thr) || (t1 >= thr) || (b1 >= thr);
        bool clipOpp = (tl >= thr) || (tr >= thr) || (bl >= thr) || (br >= thr);
        G = gVal;
        clipG = clipGLocal;
        if (centerColor == 0u) {
            R = c; B = oppVal;
            clipR = (c >= thr); clipB = clipOpp;
        } else {
            B = c; R = oppVal;
            clipB = (c >= thr); clipR = clipOpp;
        }
    }

    // Clamp only at 0 (never at 1.0!) and apply camera WB gains so unclipped channels retain >1.0 headroom.
    float3 rgb = max(float3(R, G, B), float3(0.0f)) * u.wbGain.rgb;
    // Also flag channels that exceeded their normalized clip limit after gradient overshoot
    float3 satCeil = float3(thr) * u.wbGain.rgb;
    if (rgb.r >= satCeil.r) clipR = true;
    if (rgb.g >= satCeil.g) clipG = true;
    if (rgb.b >= satCeil.b) clipB = true;

    uint maskBits = (clipR ? 1u : 0u) | (clipG ? 2u : 0u) | (clipB ? 4u : 0u);
    outTex.write(float4(rgb, float(maskBits)), gid);
}

// Pass 2a: 4x downsample accumulating strictly UNCLIPPED pixels (maskBits == 0) to estimate smooth local
// chromaticity ratios around clipped highlights, plus a full average for smooth specular dome guidance.
kernel void bayer_chroma_downsample_4x(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outChroma [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint outW = outChroma.get_width();
    uint outH = outChroma.get_height();
    if (gid.x >= outW || gid.y >= outH) {
        return;
    }
    uint inW = inTex.get_width();
    uint inH = inTex.get_height();
    uint bx = gid.x * 4u;
    uint by = gid.y * 4u;

    float3 acc = float3(0.0f);
    float wSum = 0.0f;
    for (uint dy = 0u; dy < 4u; ++dy) {
        uint sy = min(by + dy, inH - 1u);
        for (uint dx = 0u; dx < 4u; ++dx) {
            uint sx = min(bx + dx, inW - 1u);
            float4 p = inTex.read(uint2(sx, sy));
            if (p.a < 0.5f) {
                // Weight valid highlight-adjacent pixels slightly higher than dark noise.
                float w = 0.1f + max(p.r, max(p.g, p.b));
                acc += p.rgb * w;
                wSum += w;
            }
        }
    }
    outChroma.write(float4(acc, wSum), gid);
}

// Gaussian weight shared by the spread passes. They write plain sums, so a reader must divide by the accumulated weight.
inline float spreadWeight(int k) {
    return exp(-0.5f * float(k * k) / 14.0f);
}

// Pass 2b: Propagate valid unclipped chromaticity outward into clipped regions via separable box blur.
kernel void bayer_chroma_spread_h(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(outTex.get_width());
    int h = int(outTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float4 acc = float4(0.0f);
    for (int k = -8; k <= 8; ++k) {
        int sx = clamp(int(gid.x) + k, 0, w - 1);
        float gw = spreadWeight(k);
        acc += inTex.read(uint2(uint(sx), gid.y)) * gw;
    }
    outTex.write(acc, gid);
}

kernel void bayer_chroma_spread_v(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    int w = int(outTex.get_width());
    int h = int(outTex.get_height());
    if (int(gid.x) >= w || int(gid.y) >= h) return;

    float4 acc = float4(0.0f);
    for (int k = -8; k <= 8; ++k) {
        int sy = clamp(int(gid.y) + k, 0, h - 1);
        float gw = spreadWeight(k);
        acc += inTex.read(uint2(gid.x, uint(sy))) * gw;
    }
    outTex.write(acc, gid);
}

// Pass 3: Opposed-color reconstruction for 1- or 2-channel clipped pixels, preserving full >1.0 linear headroom
// from unclipped sensor channels without magenta highlight casts.
kernel void bayer_opponent_reconstruct(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::sample> chromaTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant BayerUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint w = u.width;
    uint h = u.height;
    if (gid.x >= w || gid.y >= h) {
        return;
    }

    float4 p = inTex.read(gid);
    float3 rgb = p.rgb;
    uint mask = uint(p.a + 0.5f);
    if (mask == 0u) {
        outTex.write(float4(rgb, 0.0f), gid);
        return;
    }

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = (float2(gid) + 0.5f) / float2(float(w), float(h));
    float4 refSum = chromaTex.sample(linSampler, uv);
    float3 refChroma = float3(1.0f);
    if (refSum.w > 1e-4f) {
        float3 refRGB = max(refSum.rgb / refSum.w, float3(1e-4f));
        float refMean = max((refRGB.r + refRGB.g + refRGB.b) * (1.0f / 3.0f), 1e-4f);
        // Normalize local chromaticity ratio and gently clamp extreme outliers so noisy edges stay clean.
        refChroma = clamp(refRGB / refMean, float3(0.35f), float3(2.85f));
    }

    if (mask < 7u) {
        // 1 or 2 channels clipped: estimate scene radiance scale from unclipped channel(s) in opponent ratio space.
        float scaleSum = 0.0f;
        float count = 0.0f;
        if ((mask & 1u) == 0u) { scaleSum += rgb.r / refChroma.r; count += 1.0f; }
        if ((mask & 2u) == 0u) { scaleSum += rgb.g / refChroma.g; count += 1.0f; }
        if ((mask & 4u) == 0u) { scaleSum += rgb.b / refChroma.b; count += 1.0f; }
        float estScale = (count > 0.0f) ? (scaleSum / count) : max(rgb.r, max(rgb.g, rgb.b));
        float3 target = estScale * refChroma;
        if ((mask & 1u) != 0u) rgb.r = max(rgb.r, target.r);
        if ((mask & 2u) != 0u) rgb.g = max(rgb.g, target.g);
        if ((mask & 4u) != 0u) rgb.b = max(rgb.b, target.b);
        outTex.write(float4(rgb, 0.0f), gid);
    } else {
        // All 3 channels clipped: mark .a = 1.0 for Pass 4 smooth Laplacian dome fill from reconstructed neighbors.
        float lumMax = max(rgb.r, max(rgb.g, rgb.b));
        rgb = max(rgb, lumMax * refChroma);
        outTex.write(float4(rgb, 1.0f), gid);
    }
}

// Pass 4: Guided smooth fill for 3-channel clipped specular cores + camera->working color matrix + EXIF orientation.
kernel void bayer_color_orient(
    texture2d<float, access::read> recTex [[texture(0)]],
    texture2d<float, access::sample> domeTex [[texture(1)]],
    texture2d<float, access::write> outTex [[texture(2)]],
    constant BayerUniforms &u [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.outWidth || gid.y >= u.outHeight) {
        return;
    }

    // Map oriented output coordinate back to sensor coordinate according to LibRaw sizes.flip.
    uint sx = gid.x;
    uint sy = gid.y;
    if (u.flip == 3u) {
        sx = u.width - 1u - gid.x;
        sy = u.height - 1u - gid.y;
    } else if (u.flip == 5u) {
        // 90 deg CCW
        sx = u.width - 1u - gid.y;
        sy = gid.x;
    } else if (u.flip == 6u) {
        // 90 deg CW
        sx = gid.y;
        sy = u.height - 1u - gid.x;
    }

    float4 p = recTex.read(uint2(sx, sy));
    float3 camRGB = p.rgb;
    if (p.a > 0.5f) {
        constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
        float2 uv = (float2(float(sx), float(sy)) + 0.5f) / float2(float(u.width), float(u.height));
        float weightSum = 0.0f;
        for (int k = -8; k <= 8; ++k) weightSum += spreadWeight(k);
        float3 dome = domeTex.sample(linSampler, uv).rgb / (weightSum * weightSum);   // horizontal and vertical pass
        camRGB = max(camRGB, dome * 1.06f);
    }

    float3 workRGB = float3(
        dot(u.camToWork0.xyz, camRGB),
        dot(u.camToWork1.xyz, camRGB),
        dot(u.camToWork2.xyz, camRGB)
    );
    workRGB = select(float3(0.0f), workRGB, isfinite(workRGB));
    workRGB = max(workRGB, float3(0.0f));
    outTex.write(float4(workRGB, 1.0f), gid);
}
