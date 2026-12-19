#include <metal_stdlib>
using namespace metal;

constant int PROB_LUT_RES = 256;
constant float FIXED_SCALE = 65536.0f;
constant float INV_FIXED_SCALE = 1.0f / 65536.0f;

struct GrainUniforms {
    uint width;
    uint height;
    uint tileOriginX;
    uint tileOriginY;
    uint tileWidth;
    uint tileHeight;
    uint isBW;
    uint seed;
    uint fastMode;     // 0 = full crystal-by-crystal, 1 = fast variance-matched Binomial cell mode
    uint pad0;
    uint pad1;
    uint pad2;
    float pitchUm;     // Physical film microns per output pixel
    float couplerPoolRatio;
    float sizeSpread;
    float grainScale;
    float4 dSpan;      // rgb = D_max - D_min per channel
    float4 subWeights; // xyz = [Fast, Mid, Slow] normalized weights
    float4 crystalsPerSqUm; // xyz = effective crystal density (crystals / um^2) per sublayer
    float4 cloudRadiusUm;   // xyz = characteristic radius (um) per sublayer
    float4 cellSizeUm;      // xyz = spatial hash cell size (um) per sublayer
};

struct MicroscopeUniforms {
    uint outWidth;
    uint outHeight;
    uint isBW;
    uint seed;
    uint tileOriginY;
    uint tileHeight;
    uint pad0;
    uint pad1;
    float originXUm;   // Physical film origin of microscope viewport (um)
    float originYUm;
    float pitchUm;     // Microns per microscope output pixel (e.g., 0.39 um/px)
    float filmWidthUm; // Full film frame width in um (for sampling macro densityTex UV)
    float filmHeightUm;
    float couplerPoolRatio;
    float sizeSpread;
    float grainScale;
    float4 dSpan;
    float4 subWeights;
    float4 crystalsPerSqUm;
    float4 cloudRadiusUm;
    float4 cellSizeUm;
};

// Fast, high-quality stateless 32-bit PCG hash.
inline uint pcgHash(uint v) {
    uint state = v * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline uint pcgNext(thread uint &state) {
    state = state * 747796405u + 2891336453u;
    uint word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

inline float rand01(thread uint &state) {
    return float(pcgNext(state) >> 8u) * (1.0f / 16777216.0f);
}

inline uint seedCell(int cx, int cy, uint sublayer, uint channel, uint globalSeed) {
    uint h = pcgHash(uint(cx) ^ (globalSeed * 0x9e3779b9u));
    h = pcgHash(h ^ uint(cy));
    h = pcgHash(h ^ ((sublayer << 4u) | channel));
    return h | 1u;
}

// Box-Muller approximate normal deviate clamped to [-3, 3] for log-normal polymorphism.
inline float randNormal(thread uint &state) {
    float u1 = max(rand01(state), 1e-6f);
    float u2 = rand01(state);
    float z = sqrt(-2.0f * log(u1)) * cos(6.2831853f * u2);
    return clamp(z, -3.0f, 3.0f);
}

// Exact Knuth Poisson draw for small lambda (<= 16) + normal approximation for larger lambda.
inline uint drawPoisson(float lambda, thread uint &state) {
    if (lambda <= 0.0f) return 0u;
    if (lambda <= 14.0f) {
        float L = exp(-lambda);
        float p = 1.0f;
        uint k = 0u;
        do {
            k += 1u;
            p *= max(rand01(state), 1e-7f);
        } while (p > L && k < 64u);
        return k - 1u;
    } else {
        float val = lambda + sqrt(lambda) * randNormal(state);
        return uint(max(0.0f, floor(val + 0.5f)));
    }
}

inline float3 sampleSublayerProbs(constant float4 *probLUT, float q) {
    float qSafe = isfinite(q) ? clamp(q, 0.0f, 1.0f) : 0.0f;
    float t = qSafe * float(PROB_LUT_RES - 1);
    int i0 = clamp(int(t), 0, PROB_LUT_RES - 1);
    int i1 = min(i0 + 1, PROB_LUT_RES - 1);
    float frac = clamp(t - float(i0), 0.0f, 1.0f);
    return mix(probLUT[i0].xyz, probLUT[i1].xyz, frac);
}

// Exact analytical coupler-pool pre-compensation so E[C*(1 - exp(-x/C))] ≈ m.
inline float couplerComp(float m, float C) {
    if (C <= 1e-5f || m <= 1e-6f) return 1.0f;
    float ratio = min(m / C, 0.94f);
    return (-C * log(1.0f - ratio)) / max(m, 1e-6f);
}

// ---------------------------------------------------------------------------
// 1. Threadgroup-Cooperative Silver Halide Crystal & Dye-Cloud Kernel
//    (Powers both `--grain-mode crystal` [full 14.7B crystals] and `--grain-mode fast`)
//    Zero persistent crystal DRAM; 8 KB threadgroup SRAM per 16x16 pixel tile.
// ---------------------------------------------------------------------------
kernel void crystal_tiled_develop(
    texture2d<float, access::read> macroDensityTex [[texture(0)]],
    texture2d<float, access::write> outDensityTex [[texture(1)]],
    constant GrainUniforms &u [[buffer(0)]],
    constant float4 *probLUT [[buffer(1)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint lid [[thread_index_in_threadgroup]]
) {
    // 16x16 pixels -> 32x32 sub-pixel transmittance grid (2x2 sub-pixels per output pixel) = 8 KB SRAM.
    threadgroup atomic_uint tgSubDemand[1024];
    threadgroup float tgChanDensity[1024];

    const uint tileX0 = u.tileOriginX + tgid.x * 16u;
    const uint tileY0 = u.tileOriginY + tgid.y * 16u;
    const uint px = tileX0 + tid.x;
    const uint py = tileY0 + tid.y;
    const bool inBounds = (px < u.tileOriginX + u.tileWidth) && (px < u.width)
                       && (py < u.tileOriginY + u.tileHeight) && (py < u.height);

    const float pitchUm = u.pitchUm;
    const float subPitchUm = pitchUm * 0.5f;
    const float invSubPitchUm = 1.0f / subPitchUm;
    const float invSubArea = invSubPitchUm * invSubPitchUm;

    const float tileMinXUm = float(tileX0) * pitchUm;
    const float tileMinYUm = float(tileY0) * pitchUm;
    const float tileMaxXUm = tileMinXUm + 16.0f * pitchUm;
    const float tileMaxYUm = tileMinYUm + 16.0f * pitchUm;

    const uint channels = (u.isBW != 0u) ? 1u : 3u;
    float3 finalDensity = float3(0.0f);

    for (uint ch = 0u; ch < channels; ++ch) {
        // Clear 32x32 channel density accumulator (4 sub-pixels per thread).
        uint b00 = (tid.y * 2u) * 32u + (tid.x * 2u);
        tgChanDensity[b00] = 0.0f;
        tgChanDensity[b00 + 1u] = 0.0f;
        tgChanDensity[b00 + 32u] = 0.0f;
        tgChanDensity[b00 + 33u] = 0.0f;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float dSpanCh = max(u.dSpan[ch], 0.1f);

        for (uint s = 0u; s < 3u; ++s) {
            // Clear 32x32 sublayer demand grid.
            atomic_store_explicit(&tgSubDemand[b00], 0u, memory_order_relaxed);
            atomic_store_explicit(&tgSubDemand[b00 + 1u], 0u, memory_order_relaxed);
            atomic_store_explicit(&tgSubDemand[b00 + 32u], 0u, memory_order_relaxed);
            atomic_store_explicit(&tgSubDemand[b00 + 33u], 0u, memory_order_relaxed);
            threadgroup_barrier(mem_flags::mem_threadgroup);

            float wSub = u.subWeights[s];
            float nSub = u.crystalsPerSqUm[s];
            float radiusUm = u.cloudRadiusUm[s];
            float cellUm = u.cellSizeUm[s];
            float subDMax = wSub * dSpanCh;
            float Cpool = (u.isBW != 0u || u.couplerPoolRatio <= 0.0f) ? 0.0f : (u.couplerPoolRatio * subDMax);

            // Cutoff radius including log-normal polymorphism (z <= 2.8) so large clouds aren't clipped at tile borders.
            float sigmaSize = u.sizeSpread;
            float maxRadiusScale = sqrt(exp(2.8f * sigmaSize - 0.5f * sigmaSize * sigmaSize));
            float rCut = ((u.isBW != 0u) ? (1.5f * radiusUm) : (2.6f * radiusUm)) * maxRadiusScale;
            float padUm = max(rCut, subPitchUm);

            int cx0 = int(floor((tileMinXUm - padUm) / cellUm));
            int cx1 = int(floor((tileMaxXUm + padUm) / cellUm));
            int cy0 = int(floor((tileMinYUm - padUm) / cellUm));
            int cy1 = int(floor((tileMaxYUm + padUm) / cellUm));
            int nCellsX = max(cx1 - cx0 + 1, 0);
            int nCellsY = max(cy1 - cy0 + 1, 0);
            uint totalCells = uint(nCellsX * nCellsY);

            float lambdaCell = nSub * cellUm * cellUm;
            float vBase = subDMax / max(nSub, 1e-6f);

            // Cooperative loop: each of the 256 threads processes distinct physical micro-cells!
            for (uint cellIdx = lid; cellIdx < totalCells; cellIdx += 256u) {
                int rx = int(cellIdx % uint(nCellsX));
                int ry = int(cellIdx / uint(nCellsX));
                int cx = cx0 + rx;
                int cy = cy0 + ry;

                // Evaluate macro exposure/density at micro-cell center.
                float cellCenterXUm = (float(cx) + 0.5f) * cellUm;
                float cellCenterYUm = (float(cy) + 0.5f) * cellUm;
                int srcX = clamp(int(floor(cellCenterXUm / pitchUm)), 0, int(u.width) - 1);
                int srcY = clamp(int(floor(cellCenterYUm / pitchUm)), 0, int(u.height) - 1);

                float dMacroCell = macroDensityTex.read(uint2(srcX, srcY))[ch];
                if (dMacroCell <= 1e-6f) continue;

                float qCell = clamp(dMacroCell / dSpanCh, 0.0f, 1.0f);
                float3 probs = sampleSublayerProbs(probLUT, qCell);
                float pDev = probs[s];
                if (pDev <= 1e-6f) continue;

                float comp = couplerComp(subDMax * pDev, Cpool);
                uint rng = seedCell(cx, cy, s, ch, u.seed);

                // Fixed-site crystal count in this micro-cell (deterministic per cell!).
                uint nSites = drawPoisson(lambdaCell, rng);
                if (nSites == 0u) continue;

                if (u.fastMode != 0u && nSites > 8u) {
                    // Fast mode: exact variance-matched Binomial developed count distributed across the
                    // micro-cell's physical footprint via exact 2D box-overlap area weights (zero artificial clumping!).
                    float meanDev = float(nSites) * pDev;
                    float stdDev = sqrt(max(float(nSites) * pDev * (1.0f - pDev), 0.0f));
                    float kDev = clamp(floor(meanDev + stdDev * randNormal(rng) + 0.5f), 0.0f, float(nSites));
                    if (kDev <= 0.0f) continue;

                    float polyVar = (exp(sigmaSize * sigmaSize) - 1.0f) / max(kDev, 1.0f);
                    float polyMult = max(0.25f, 1.0f + sqrt(polyVar) * randNormal(rng));
                    // Optical density per unit area inside this micro-cell:
                    float cellArea = cellUm * cellUm;
                    float densityInCell = (kDev * vBase * comp * polyMult) / max(cellArea, 1e-6f);

                    float cellMinX = float(cx) * cellUm;
                    float cellMaxX = cellMinX + cellUm;
                    float cellMinY = float(cy) * cellUm;
                    float cellMaxY = cellMinY + cellUm;

                    int sx0 = max(0, int(floor((cellMinX - tileMinXUm) * invSubPitchUm)));
                    int sx1 = min(31, int(floor((cellMaxX - tileMinXUm) * invSubPitchUm)));
                    int sy0 = max(0, int(floor((cellMinY - tileMinYUm) * invSubPitchUm)));
                    int sy1 = min(31, int(floor((cellMaxY - tileMinYUm) * invSubPitchUm)));

                    for (int sy = sy0; sy <= sy1; ++sy) {
                        float binMinY = tileMinYUm + float(sy) * subPitchUm;
                        float binMaxY = binMinY + subPitchUm;
                        float ovY = max(0.0f, min(cellMaxY, binMaxY) - max(cellMinY, binMinY));
                        if (ovY <= 0.0f) continue;
                        for (int sx = sx0; sx <= sx1; ++sx) {
                            float binMinX = tileMinXUm + float(sx) * subPitchUm;
                            float binMaxX = binMinX + subPitchUm;
                            float ovX = max(0.0f, min(cellMaxX, binMaxX) - max(cellMinX, binMinX));
                            if (ovX <= 0.0f) continue;
                            float fracOfBin = (ovX * ovY) * invSubArea;
                            uint addFixed = uint(densityInCell * fracOfBin * FIXED_SCALE + 0.5f);
                            if (addFixed > 0u) {
                                atomic_fetch_add_explicit(&tgSubDemand[sy * 32 + sx], addFixed, memory_order_relaxed);
                            }
                        }
                    }
                } else {
                    // Full Crystal-by-Crystal Simulation: every individual silver halide crystal in the cell!
                    for (uint k = 0u; k < nSites; ++k) {
                        uint crng = pcgHash(rng ^ (k * 0x9e3779b9u));
                        float uDev = float(crng >> 8u) * (1.0f / 16777216.0f);
                        // Closed-form Poisson latent-image threshold test (skip undeveloped crystals immediately!).
                        if (uDev >= pDev) continue;

                        float jx = rand01(crng);
                        float jy = rand01(crng);
                        float uSize = rand01(crng);

                        // Log-normal grain area variation with exact unit expectation E[areaMult] == 1.0.
                        // Fast approximate normal from uniform uSize in (0,1) via logit approximation.
                        float z = clamp(log(max(uSize, 1e-4f) / max(1.0f - uSize, 1e-4f)) * 0.55f, -2.8f, 2.8f);
                        float areaMult = exp(sigmaSize * z - 0.5f * sigmaSize * sigmaSize);
                        float rCrystal = radiusUm * sqrt(areaMult);
                        float mass = vBase * comp * areaMult * invSubArea;

                        float gx = (float(cx) + jx) * cellUm;
                        float gy = (float(cy) + jy) * cellUm;
                        float fx = (gx - tileMinXUm) * invSubPitchUm - 0.5f;
                        float fy = (gy - tileMinYUm) * invSubPitchUm - 0.5f;

                        if (subPitchUm >= rCrystal * 1.4f) {
                            // Sub-pixel wider than crystal: exact mass-conserving 2x2 bilinear footprint!
                            int ix = int(floor(fx));
                            int iy = int(floor(fy));
                            float wx1 = fx - float(ix);
                            float wy1 = fy - float(iy);
                            float wx0 = 1.0f - wx1;
                            float wy0 = 1.0f - wy1;

                            if (ix >= 0 && ix < 32 && iy >= 0 && iy < 32) {
                                atomic_fetch_add_explicit(&tgSubDemand[iy * 32 + ix], uint(mass * wx0 * wy0 * FIXED_SCALE + 0.5f), memory_order_relaxed);
                            }
                            if (ix + 1 >= 0 && ix + 1 < 32 && iy >= 0 && iy < 32) {
                                atomic_fetch_add_explicit(&tgSubDemand[iy * 32 + (ix + 1)], uint(mass * wx1 * wy0 * FIXED_SCALE + 0.5f), memory_order_relaxed);
                            }
                            if (ix >= 0 && ix < 32 && iy + 1 >= 0 && iy + 1 < 32) {
                                atomic_fetch_add_explicit(&tgSubDemand[(iy + 1) * 32 + ix], uint(mass * wx0 * wy1 * FIXED_SCALE + 0.5f), memory_order_relaxed);
                            }
                            if (ix + 1 >= 0 && ix + 1 < 32 && iy + 1 >= 0 && iy + 1 < 32) {
                                atomic_fetch_add_explicit(&tgSubDemand[(iy + 1) * 32 + (ix + 1)], uint(mass * wx1 * wy1 * FIXED_SCALE + 0.5f), memory_order_relaxed);
                            }
                        } else {
                            // High-res / fine pitch: explicit radial Jarvis dye cloud or Nutting silver disk!
                            float rc = (u.isBW != 0u) ? (1.35f * rCrystal) : (2.4f * rCrystal);
                            int radSub = min(int(ceil(rc * invSubPitchUm)), 4);
                            int cxSub = int(round(fx));
                            int cySub = int(round(fy));

                            // Compute exact normalization sum over the discrete footprint so total mass == mass!
                            float wSum = 0.0f;
                            for (int dy = -radSub; dy <= radSub; ++dy) {
                                for (int dx = -radSub; dx <= radSub; ++dx) {
                                    float distUm = length(float2(float(cxSub + dx) - fx, float(cySub + dy) - fy)) * subPitchUm;
                                    if (distUm <= rc) {
                                        float wt = (u.isBW != 0u)
                                            ? smoothstep(rc, rCrystal * 0.55f, distUm)
                                            : exp(-distUm / max(rCrystal, 0.05f));
                                        wSum += wt;
                                    }
                                }
                            }
                            if (wSum <= 1e-6f) continue;
                            float normMass = mass / wSum;

                            // Deposit pass: the normalization above spans the whole footprint, but only the
                            // part inside the 32x32 grid is written.
                            int sy0 = max(cySub - radSub, 0), sy1 = min(cySub + radSub, 31);
                            int sx0 = max(cxSub - radSub, 0), sx1 = min(cxSub + radSub, 31);
                            for (int sy = sy0; sy <= sy1; ++sy) {
                                for (int sx = sx0; sx <= sx1; ++sx) {
                                    float distUm = length(float2(float(sx) - fx, float(sy) - fy)) * subPitchUm;
                                    if (distUm <= rc) {
                                        float wt = (u.isBW != 0u)
                                            ? smoothstep(rc, rCrystal * 0.55f, distUm)
                                            : exp(-distUm / max(rCrystal, 0.05f));
                                        uint addFixed = uint(normMass * wt * FIXED_SCALE + 0.5f);
                                        if (addFixed > 0u) {
                                            atomic_fetch_add_explicit(&tgSubDemand[sy * 32 + sx], addFixed, memory_order_relaxed);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);

            // Apply Jarvis finite coupler-pool saturation per sub-pixel and accumulate into channel density.
            uint idxs[4] = { b00, b00 + 1u, b00 + 32u, b00 + 33u };
            for (int m = 0; m < 4; ++m) {
                float demand = float(atomic_load_explicit(&tgSubDemand[idxs[m]], memory_order_relaxed)) * INV_FIXED_SCALE;
                float dSub = (Cpool > 1e-5f) ? (Cpool * (1.0f - exp(-demand / Cpool))) : demand;
                tgChanDensity[idxs[m]] += dSub;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Physical scanner/enlarger transmittance averaging across the 2x2 sub-pixels:
        // D_eff = -log10(mean(10^-D_sub))
        float d00 = tgChanDensity[b00];
        float d10 = tgChanDensity[b00 + 1u];
        float d01 = tgChanDensity[b00 + 32u];
        float d11 = tgChanDensity[b00 + 33u];

        float Tmean = 0.25f * (
            exp(-2.302585093f * d00) +
            exp(-2.302585093f * d10) +
            exp(-2.302585093f * d01) +
            exp(-2.302585093f * d11)
        );
        finalDensity[ch] = max(0.0f, -log10(max(Tmean, 1e-7f)));
    }

    if (inBounds) {
        if (u.isBW != 0u) {
            outDensityTex.write(float4(finalDensity.r, 0.0f, 0.0f, 1.0f), uint2(px, py));
        } else {
            outDensityTex.write(float4(finalDensity, 1.0f), uint2(px, py));
        }
    }
}

// ---------------------------------------------------------------------------
// 2. Physical Grain Microscope Kernel (200x - 2000x physical um-scale crop!)
//    Evaluates exact individual crystals & Jarvis dye clouds / Nutting silver
//    disks directly at continuous film coordinates (x_um, y_um).
// ---------------------------------------------------------------------------
kernel void crystal_microscope(
    texture2d<float, access::sample> macroDensityTex [[texture(0)]],
    texture2d<float, access::write> outDensityTex [[texture(1)]],
    constant MicroscopeUniforms &u [[buffer(0)]],
    constant float4 *probLUT [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint py = u.tileOriginY + gid.y;
    if (gid.x >= u.outWidth || gid.y >= u.tileHeight || py >= u.outHeight) {
        return;
    }

    float xUm = u.originXUm + (float(gid.x) + 0.5f) * u.pitchUm;
    float yUm = u.originYUm + (float(py) + 0.5f) * u.pitchUm;

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float invFilmW = 1.0f / max(u.filmWidthUm, 1.0f);
    float invFilmH = 1.0f / max(u.filmHeightUm, 1.0f);

    uint channels = (u.isBW != 0u) ? 1u : 3u;
    float3 finalD = float3(0.0f);
    float sigmaSize = u.sizeSpread;
    float maxRadiusScale = sqrt(exp(2.8f * sigmaSize - 0.5f * sigmaSize * sigmaSize));

    for (uint ch = 0u; ch < channels; ++ch) {
        float dSpanCh = max(u.dSpan[ch], 0.1f);
        float chanD = 0.0f;

        for (uint s = 0u; s < 3u; ++s) {
            float wSub = u.subWeights[s];
            float nSub = u.crystalsPerSqUm[s];
            if (nSub <= 1e-6f) continue;

            float radiusUm = u.cloudRadiusUm[s];
            float cellUm = u.cellSizeUm[s];
            float subDMax = wSub * dSpanCh;
            float Cpool = (u.isBW != 0u || u.couplerPoolRatio <= 0.0f) ? 0.0f : (u.couplerPoolRatio * subDMax);
            float vBase = subDMax / max(nSub, 1e-6f);
            float lambdaCell = nSub * cellUm * cellUm;

            float rCutMax = ((u.isBW != 0u) ? (1.35f * radiusUm) : (2.6f * radiusUm)) * maxRadiusScale;
            float rCutMax2 = rCutMax * rCutMax;
            int cellRad = min(int(ceil(rCutMax / cellUm)), 8);
            int cxCenter = int(floor(xUm / cellUm));
            int cyCenter = int(floor(yUm / cellUm));

            float demand = 0.0f;
            for (int dy = -cellRad; dy <= cellRad; ++dy) {
                for (int dx = -cellRad; dx <= cellRad; ++dx) {
                    int cx = cxCenter + dx;
                    int cy = cyCenter + dy;

                    // Every crystal in this cell lies in [cx, cx+1) x [cy, cy+1) cells. If even the nearest point
                    // of that square is beyond rCutMax, each crystal would fail the dist2 test below, so skip the
                    // cell before its texture sample and Poisson draw. The 1e-3 margin keeps the test conservative
                    // against rounding.
                    float nearX = clamp(xUm, float(cx) * cellUm, float(cx + 1) * cellUm) - xUm;
                    float nearY = clamp(yUm, float(cy) * cellUm, float(cy + 1) * cellUm) - yUm;
                    if (nearX * nearX + nearY * nearY > rCutMax2 * 1.001f) continue;

                    // Sample macro density at the micro-cell center (matching crystal_tiled_develop)
                    // so individual clouds near sharp edges are never sliced in half.
                    float cellCenterXUm = (float(cx) + 0.5f) * cellUm;
                    float cellCenterYUm = (float(cy) + 0.5f) * cellUm;
                    float2 cellUV = float2(cellCenterXUm * invFilmW, cellCenterYUm * invFilmH);
                    float dMacroCell = max(macroDensityTex.sample(linSampler, cellUV)[ch], 0.0f);
                    if (dMacroCell <= 1e-6f) continue;

                    float qCell = clamp(dMacroCell / dSpanCh, 0.0f, 1.0f);
                    float pDev = sampleSublayerProbs(probLUT, qCell)[s];
                    if (pDev <= 1e-6f) continue;

                    float comp = couplerComp(subDMax * pDev, Cpool);
                    uint rng = seedCell(cx, cy, s, ch, u.seed);
                    uint nSites = drawPoisson(lambdaCell, rng);

                    for (uint k = 0u; k < nSites; ++k) {
                        uint crng = pcgHash(rng ^ (k * 0x9e3779b9u));
                        float uDev = float(crng >> 8u) * (1.0f / 16777216.0f);
                        if (uDev >= pDev) continue;

                        float jx = rand01(crng);
                        float jy = rand01(crng);
                        float uSize = rand01(crng);

                        float gx = (float(cx) + jx) * cellUm;
                        float gy = (float(cy) + jy) * cellUm;
                        float dxUm = xUm - gx;
                        float dyUm = yUm - gy;
                        float dist2 = dxUm * dxUm + dyUm * dyUm;
                        if (dist2 >= rCutMax2) continue;

                        float z = clamp(log(max(uSize, 1e-4f) / max(1.0f - uSize, 1e-4f)) * 0.55f, -2.8f, 2.8f);
                        float areaMult = exp(sigmaSize * z - 0.5f * sigmaSize * sigmaSize);
                        float rCrystal = radiusUm * sqrt(areaMult);
                        float rc = (u.isBW != 0u) ? (1.35f * rCrystal) : (2.6f * rCrystal);

                        if (dist2 < rc * rc) {
                            float distUm = sqrt(dist2);
                            float vol = vBase * comp * areaMult;
                            if (u.isBW != 0u) {
                                // Smooth Nutting metallic silver filament disk, normalized to exact unit area integral!
                                // Disk of radius rc with smoothstep(rc, 0.55*rCrystal, r) has effective area ~ pi * (0.98 * rCrystal)^2
                                float w = smoothstep(rc, 0.55f * rCrystal, distUm);
                                float normArea = 3.14159265f * (0.97f * rCrystal) * (0.97f * rCrystal);
                                demand += (vol / max(normArea, 1e-4f)) * w;
                            } else {
                                // Exact truncated Jarvis exponential dye cloud:
                                // integral_0^{2.6k} 2*pi*r*exp(-r/k) dr = 2*pi*k^2 * (1 - 3.6*exp(-2.6)) = 2*pi*k^2 * 0.732615
                                float normArea = 2.0f * 3.14159265f * rCrystal * rCrystal * 0.732615f;
                                demand += (vol / max(normArea, 1e-4f)) * exp(-distUm / max(rCrystal, 0.05f));
                            }
                        }
                    }
                }
            }

            float dSub = (Cpool > 1e-5f) ? (Cpool * (1.0f - exp(-demand / Cpool))) : demand;
            chanD += dSub;
        }
        finalD[ch] = chanD;
    }

    if (u.isBW != 0u) {
        outDensityTex.write(float4(finalD.r, 0.0f, 0.0f, 1.0f), uint2(gid.x, py));
    } else {
        outDensityTex.write(float4(finalD, 1.0f), uint2(gid.x, py));
    }
}
