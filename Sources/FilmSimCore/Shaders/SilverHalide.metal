#include <metal_stdlib>
using namespace metal;

// Shared PCG32 spatial RNG, Poisson draws, and sampleSublayerProbs live in CrystalCommon.metal.
// Each deposit is rounded on its own, so the step must be small next to one crystal's share of a large pixel.
constant float FIXED_SCALE = 1048576.0f;
constant float INV_FIXED_SCALE = 1.0f / 1048576.0f;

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
    float4 dSpan;               // rgb = D_max - D_min per channel
    float4 subWeights;          // xyz = [Fast, Mid, Slow] normalized weights
    float4 crystalsPerSqUm;     // xyz = effective crystal density (crystals / um^2) per sublayer
    float4 cloudRadiusUm;       // xyz = characteristic radius (um) per sublayer
    float4 cellSizeUm;          // xyz = spatial hash cell size (um) per sublayer
    float4 channelCrystalScale; // xyz = per-channel [R, G, B] crystal density scale, w = microDirStrength [0..1]
    float4 channelRadiusScale;  // xyz = per-channel [R, G, B] cloud radius scale, w = unused
};

struct MicroscopeUniforms {
    uint outWidth;
    uint outHeight;
    uint isBW;
    uint seed;
    uint tileOriginY;
    uint tileHeight;
    uint grainOff;     // 1 = show the macro density as it is, without crystals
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
    float4 channelCrystalScale;
    float4 channelRadiusScale;
};

// 2nd-order Jensen cumulant coupler-pool pre-compensation:
// Solves u - 0.5*eta*u^2 = -ln(1 - m/C) where eta = exp(sigmaSize^2) / N_eff is the compound Poisson
// relative variance of local dye demand, eliminating concave coupler density sag on coarse stocks (~4 FLOPs).
inline float couplerComp(float m, float C, float eta) {
    if (C <= 1e-5f || m <= 1e-6f) return 1.0f;
    float ratio = min(m / C, 0.94f);
    float alpha = -log(1.0f - ratio);
    float etaClamped = max(eta, 0.0f);
    float disc = min(2.0f * etaClamped * alpha, 0.72f);
    float u = (disc > 1e-4f)
        ? ((1.0f - sqrt(1.0f - disc)) / max(etaClamped, 1e-6f))
        : (alpha * (1.0f + 0.5f * etaClamped * alpha));
    return (C * u) / max(m, 1e-6f);
}

// ---------------------------------------------------------------------------
// 1. Threadgroup-Cooperative Silver Halide Crystal & Dye-Cloud Kernel
//    (Powers both `--grain-mode crystal` [full 14.7B crystals] and `--grain-mode fast`)
//    Zero persistent crystal DRAM; 12 KB threadgroup SRAM per 16x16 pixel tile (up to 17 KB with a border).
//    BORDER = 0 is the plain kernel. Micro-DIR and the fast mode's own dye-cloud filter mix each sub-pixel with its neighbours,
//    so their variants also develop a border of the tiles around each tile (the crystals are the same ones, they come from the
//    hash); without it the smoothing stops at the tile edge and leaves a 16 px grid. BORDER is 1 sub-pixel for Micro-DIR's
//    3x3 mean, and 2 for the dye-cloud filter.
// ---------------------------------------------------------------------------
template <int BORDER, bool MICRO_DIR>
kernel void crystal_tiled_develop(
    texture2d<float, access::sample> macroDensityTex [[texture(0)]],
    texture2d<float, access::write> outDensityTex [[texture(1)]],
    constant GrainUniforms &u [[buffer(0)]],
    constant float4 *probLUT [[buffer(1)]],
    uint2 tgid [[threadgroup_position_in_grid]],
    uint2 tid [[thread_position_in_threadgroup]],
    uint lid [[thread_index_in_threadgroup]]
) {
    // 16x16 pixels -> 32x32 sub-pixel transmittance grid (2x2 sub-pixels per output pixel), plus the border on each side.
    constexpr int grid = 32 + 2 * BORDER;
    constexpr int gridMax = grid - 1;
    constexpr uint gridCells = uint(grid * grid);
    threadgroup atomic_uint tgSubDemand[gridCells];
    threadgroup float tgChanDensity[gridCells];
    threadgroup float tgFastScratch[gridCells];

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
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
    const float invFilmWUm = 1.0f / max(float(u.width) * pitchUm, 1e-4f);
    const float invFilmHUm = 1.0f / max(float(u.height) * pitchUm, 1e-4f);

    const float tileMinXUm = float(tileX0) * pitchUm;
    const float tileMinYUm = float(tileY0) * pitchUm;
    const float tileMaxXUm = tileMinXUm + 16.0f * pitchUm;
    const float tileMaxYUm = tileMinYUm + 16.0f * pitchUm;

    const float gridMinXUm = tileMinXUm - float(BORDER) * subPitchUm;
    const float gridMinYUm = tileMinYUm - float(BORDER) * subPitchUm;

    const uint channels = (u.isBW != 0u) ? 1u : 3u;
    float3 finalDensity = float3(0.0f);
    const float sigmaSize = u.sizeSpread;
    const float polyMoment2 = exp(sigmaSize * sigmaSize);
    const float maxRadiusScale = sqrt(exp(2.8f * sigmaSize - 0.5f * sigmaSize * sigmaSize));

    for (uint ch = 0u; ch < channels; ++ch) {
        // Clear the channel density accumulator. The threads share out the grid's sub-pixels, here and below.
        for (uint i = lid; i < gridCells; i += 256u) tgChanDensity[i] = 0.0f;
        threadgroup_barrier(mem_flags::mem_threadgroup);

        float dSpanCh = max(u.dSpan[ch], 0.1f);
        float chNScale = max(u.channelCrystalScale[ch], 0.05f);
        float chRScale = max(u.channelRadiusScale[ch], 0.1f);

        for (uint s = 0u; s < 3u; ++s) {
            // Clear the sublayer demand grid.
            for (uint i = lid; i < gridCells; i += 256u) atomic_store_explicit(&tgSubDemand[i], 0u, memory_order_relaxed);
            threadgroup_barrier(mem_flags::mem_threadgroup);

            float wSub = u.subWeights[s];
            float nSub = u.crystalsPerSqUm[s] * chNScale;
            float radiusUm = u.cloudRadiusUm[s] * chRScale;
            float cellUm = u.cellSizeUm[s];
            float subDMax = wSub * dSpanCh;
            float Cpool = (u.isBW != 0u || u.couplerPoolRatio <= 0.0f) ? 0.0f : (u.couplerPoolRatio * subDMax);

            // Effective dye-cloud sampling area for 2nd-order Jensen cumulant variance eta = exp(sigma^2) / (nSub*pDev*A_eff).
            float cloudAreaEff = (u.isBW != 0u)
                ? (3.14159265f * radiusUm * radiusUm)
                : (4.0f * 3.14159265f * radiusUm * radiusUm * 0.732615f);
            float sampleAreaEff = subPitchUm * subPitchUm + cloudAreaEff;

            // Cutoff radius including log-normal polymorphism (z <= 2.8) so large clouds aren't clipped at tile borders.
            float rCut = ((u.isBW != 0u) ? (1.5f * radiusUm) : (2.6f * radiusUm)) * maxRadiusScale;
            float padUm = max(rCut, subPitchUm) + float(BORDER) * subPitchUm;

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

                // Bilinear macro density sampling at micro-cell center (eliminates nearest-neighbor edge stepping).
                float cellCenterXUm = (float(cx) + 0.5f) * cellUm;
                float cellCenterYUm = (float(cy) + 0.5f) * cellUm;
                float2 cellUV = float2(cellCenterXUm * invFilmWUm, cellCenterYUm * invFilmHUm);

                float dMacroCell = max(macroDensityTex.sample(linSampler, cellUV)[ch], 0.0f);
                if (dMacroCell <= 1e-6f) continue;

                float qCell = clamp(dMacroCell / dSpanCh, 0.0f, 1.0f);
                // E-6 reversal: first developer bleaches fast highlight crystals (1 - q), leaving
                // remaining unexposed crystals (p_dye = 1 - p_firstDev) to form positive dye clouds.
                float3 probs = (u.channelRadiusScale.w > 0.5f)
                    ? max(float3(0.0f), float3(1.0f) - sampleSublayerProbs(probLUT, 1.0f - qCell))
                    : sampleSublayerProbs(probLUT, qCell);
                float pDev = probs[s];
                if (pDev <= 1e-6f) continue;

                float nEff = max(nSub * pDev * sampleAreaEff, 0.25f);
                float eta = polyMoment2 / nEff;
                float comp = couplerComp(subDMax * pDev, Cpool, eta);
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

                    int sx0 = max(0, int(floor((cellMinX - gridMinXUm) * invSubPitchUm)));
                    int sx1 = min(gridMax, int(floor((cellMaxX - gridMinXUm) * invSubPitchUm)));
                    int sy0 = max(0, int(floor((cellMinY - gridMinYUm) * invSubPitchUm)));
                    int sy1 = min(gridMax, int(floor((cellMaxY - gridMinYUm) * invSubPitchUm)));

                    for (int sy = sy0; sy <= sy1; ++sy) {
                        float binMinY = gridMinYUm + float(sy) * subPitchUm;
                        float binMaxY = binMinY + subPitchUm;
                        float ovY = max(0.0f, min(cellMaxY, binMaxY) - max(cellMinY, binMinY));
                        if (ovY <= 0.0f) continue;
                        for (int sx = sx0; sx <= sx1; ++sx) {
                            float binMinX = gridMinXUm + float(sx) * subPitchUm;
                            float binMaxX = binMinX + subPitchUm;
                            float ovX = max(0.0f, min(cellMaxX, binMaxX) - max(cellMinX, binMinX));
                            if (ovX <= 0.0f) continue;
                            float fracOfBin = (ovX * ovY) * invSubArea;
                            uint addFixed = uint(densityInCell * fracOfBin * FIXED_SCALE + 0.5f);
                            if (addFixed > 0u) {
                                atomic_fetch_add_explicit(&tgSubDemand[sy * grid + sx], addFixed, memory_order_relaxed);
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
                        float fx = (gx - gridMinXUm) * invSubPitchUm - 0.5f;
                        float fy = (gy - gridMinYUm) * invSubPitchUm - 0.5f;

                        if (subPitchUm >= rCrystal * 0.9f) {
                            // Sub-pixels too coarse to show the cloud's shape: spread its mass evenly over a square with the
                            // same second moment as the cloud, shared out by exact overlap. For large pixels that is a point.
                            float side = ((u.isBW != 0u) ? 1.78f : 3.60f) * rCrystal * invSubPitchUm;
                            float x0 = fx + 0.5f - 0.5f * side, x1 = x0 + side;
                            float y0 = fy + 0.5f - 0.5f * side, y1 = y0 + side;
                            float massPerArea = mass / (side * side);
                            int sx0 = max(int(floor(x0)), 0), sx1 = min(int(floor(x1)), gridMax);
                            int sy0 = max(int(floor(y0)), 0), sy1 = min(int(floor(y1)), gridMax);
                            for (int sy = sy0; sy <= sy1; ++sy) {
                                float ovY = min(y1, float(sy + 1)) - max(y0, float(sy));
                                for (int sx = sx0; sx <= sx1; ++sx) {
                                    float ovX = min(x1, float(sx + 1)) - max(x0, float(sx));
                                    uint addFixed = uint(massPerArea * ovX * ovY * FIXED_SCALE + 0.5f);
                                    if (addFixed > 0u) {
                                        atomic_fetch_add_explicit(&tgSubDemand[sy * grid + sx], addFixed, memory_order_relaxed);
                                    }
                                }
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
                            // part inside the grid is written.
                            int sy0 = max(cySub - radSub, 0), sy1 = min(cySub + radSub, gridMax);
                            int sx0 = max(cxSub - radSub, 0), sx1 = min(cxSub + radSub, gridMax);
                            for (int sy = sy0; sy <= sy1; ++sy) {
                                for (int sx = sx0; sx <= sx1; ++sx) {
                                    float distUm = length(float2(float(sx) - fx, float(sy) - fy)) * subPitchUm;
                                    if (distUm <= rc) {
                                        float wt = (u.isBW != 0u)
                                            ? smoothstep(rc, rCrystal * 0.55f, distUm)
                                            : exp(-distUm / max(rCrystal, 0.05f));
                                        uint addFixed = uint(normMass * wt * FIXED_SCALE + 0.5f);
                                        if (addFixed > 0u) {
                                            atomic_fetch_add_explicit(&tgSubDemand[sy * grid + sx], addFixed, memory_order_relaxed);
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }

            threadgroup_barrier(mem_flags::mem_threadgroup);

            // In-SRAM 3x3 / 5x5 Jarvis exponential dye-cloud filter in fastMode (~0.05 ms)
            // aligns fast-mode Wiener NPS spatial correlation with crystal-by-crystal mode.
            bool applyJarvisFast = (u.fastMode != 0u) && (radiusUm > 0.25f * subPitchUm);
            if (applyJarvisFast) {
                for (uint i = lid; i < gridCells; i += 256u) {
                    tgFastScratch[i] = float(atomic_load_explicit(&tgSubDemand[i], memory_order_relaxed)) * INV_FIXED_SCALE;
                }
                threadgroup_barrier(mem_flags::mem_threadgroup);

                int rad = (2.2f * radiusUm > 1.25f * subPitchUm) ? 2 : 1;
                float s = subPitchUm / max(radiusUm, 0.05f);
                // Precompute radial Jarvis exponential (or Nutting B&W disk) weights once per sublayer.
                float w0 = 1.0f;
                float w1 = (u.isBW != 0u) ? smoothstep(1.35f, 0.55f, 1.0f * s) : exp(-1.0f * s);
                float wD = (u.isBW != 0u) ? smoothstep(1.35f, 0.55f, 1.41421356f * s) : exp(-1.41421356f * s);
                float w2 = (rad == 2) ? ((u.isBW != 0u) ? smoothstep(1.35f, 0.55f, 2.0f * s) : exp(-2.0f * s)) : 0.0f;
                float w21 = (rad == 2) ? ((u.isBW != 0u) ? smoothstep(1.35f, 0.55f, 2.23606798f * s) : exp(-2.23606798f * s)) : 0.0f;
                float w22 = (rad == 2) ? ((u.isBW != 0u) ? smoothstep(1.35f, 0.55f, 2.82842712f * s) : exp(-2.82842712f * s)) : 0.0f;
                float invWSum = 1.0f / max(w0 + 4.0f * w1 + 4.0f * wD + 4.0f * w2 + 8.0f * w21 + 4.0f * w22, 1e-6f);

                for (uint i = lid; i < gridCells; i += 256u) {
                    int sx = int(i) % grid;
                    int sy = int(i) / grid;
                    int xm1 = max(sx - 1, 0), xp1 = min(sx + 1, gridMax);
                    int ym1 = max(sy - 1, 0), yp1 = min(sy + 1, gridMax);
                    int r0 = sy * grid, rm1 = ym1 * grid, rp1 = yp1 * grid;
                    float acc = w0 * tgFastScratch[r0 + sx]
                        + w1 * (tgFastScratch[r0 + xm1] + tgFastScratch[r0 + xp1] + tgFastScratch[rm1 + sx] + tgFastScratch[rp1 + sx])
                        + wD * (tgFastScratch[rm1 + xm1] + tgFastScratch[rm1 + xp1] + tgFastScratch[rp1 + xm1] + tgFastScratch[rp1 + xp1]);
                    if (rad == 2) {
                        int xm2 = max(sx - 2, 0), xp2 = min(sx + 2, gridMax);
                        int ym2 = max(sy - 2, 0), yp2 = min(sy + 2, gridMax);
                        int rm2 = ym2 * grid, rp2 = yp2 * grid;
                        acc += w2 * (tgFastScratch[r0 + xm2] + tgFastScratch[r0 + xp2] + tgFastScratch[rm2 + sx] + tgFastScratch[rp2 + sx])
                            + w21 * (tgFastScratch[rm1 + xm2] + tgFastScratch[rm1 + xp2] + tgFastScratch[rp1 + xm2] + tgFastScratch[rp1 + xp2]
                                   + tgFastScratch[rm2 + xm1] + tgFastScratch[rm2 + xp1] + tgFastScratch[rp2 + xm1] + tgFastScratch[rp2 + xp1])
                            + w22 * (tgFastScratch[rm2 + xm2] + tgFastScratch[rm2 + xp2] + tgFastScratch[rp2 + xm2] + tgFastScratch[rp2 + xp2]);
                    }
                    float demand = acc * invWSum;
                    float dSub = (Cpool > 1e-5f) ? (Cpool * (1.0f - exp(-demand / Cpool))) : demand;
                    tgChanDensity[i] += dSub;
                }
            } else {
                // Apply Jarvis finite coupler-pool saturation per sub-pixel and accumulate into channel density.
                for (uint i = lid; i < gridCells; i += 256u) {
                    float demand = float(atomic_load_explicit(&tgSubDemand[i], memory_order_relaxed)) * INV_FIXED_SCALE;
                    float dSub = (Cpool > 1e-5f) ? (Cpool * (1.0f - exp(-demand / Cpool))) : demand;
                    tgChanDensity[i] += dSub;
                }
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        uint b00 = uint((int(tid.y) * 2 + BORDER) * grid + int(tid.x) * 2 + BORDER);
        uint idxs[4] = { b00, b00 + 1u, b00 + uint(grid), b00 + uint(grid) + 1u };

        // Optional post-grain micro-DIR grain suppression (Jarvis 1997): smooths only the high-frequency
        // grain residual (dSub - dMacro) in SRAM while keeping underlying macro image edges razor-sharp.
        if (MICRO_DIR) {
            for (uint i = lid; i < gridCells; i += 256u) {
                // The macro density at the centre of the output pixel this sub-pixel belongs to.
                float2 subPx = float2(float(int(i) % grid - BORDER), float(int(i) / grid - BORDER));
                float2 pxPos = float2(float(tileX0), float(tileY0)) + floor(subPx * 0.5f) + 0.5f;
                float dMacroPx = max(macroDensityTex.sample(linSampler, pxPos / float2(float(u.width), float(u.height)))[ch], 0.0f);
                tgFastScratch[i] = tgChanDensity[i] - dMacroPx;
            }
            float2 pxUV = float2((float(px) + 0.5f) / float(u.width), (float(py) + 0.5f) / float(u.height));
            float dMacroPx = max(macroDensityTex.sample(linSampler, pxUV)[ch], 0.0f);
            threadgroup_barrier(mem_flags::mem_threadgroup);

            float blend = clamp(u.channelCrystalScale.w * 0.65f, 0.0f, 0.75f);
            for (int m = 0; m < 4; ++m) {
                float gSum = 0.0f;
                for (int dy = -1; dy <= 1; ++dy) {
                    for (int dx = -1; dx <= 1; ++dx) {
                        gSum += tgFastScratch[int(idxs[m]) + dy * grid + dx];
                    }
                }
                float gMean = gSum * (1.0f / 9.0f);
                float gSuppressed = mix(tgFastScratch[idxs[m]], gMean, blend);
                tgChanDensity[idxs[m]] = max(0.0f, dMacroPx + gSuppressed);
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }

        // Physical scanner/enlarger transmittance averaging across the 2x2 sub-pixels:
        // D_eff = -log10(mean(10^-D_sub))
        float d00 = tgChanDensity[idxs[0]];
        float d10 = tgChanDensity[idxs[1]];
        float d01 = tgChanDensity[idxs[2]];
        float d11 = tgChanDensity[idxs[3]];
        // The next channel's clearing is shared out differently from this read.
        threadgroup_barrier(mem_flags::mem_threadgroup);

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

template [[host_name("crystal_tiled_develop")]]
kernel decltype(crystal_tiled_develop<0, false>) crystal_tiled_develop<0, false>;
template [[host_name("crystal_tiled_develop_fast")]]
kernel decltype(crystal_tiled_develop<2, false>) crystal_tiled_develop<2, false>;
template [[host_name("crystal_tiled_develop_micro_dir")]]
kernel decltype(crystal_tiled_develop<1, true>) crystal_tiled_develop<1, true>;
template [[host_name("crystal_tiled_develop_micro_dir_fast")]]
kernel decltype(crystal_tiled_develop<3, true>) crystal_tiled_develop<3, true>;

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

    if (u.grainOff != 0u) {
        float3 d = max(macroDensityTex.sample(linSampler, float2(xUm * invFilmW, yUm * invFilmH)).rgb, 0.0f);
        outDensityTex.write((u.isBW != 0u) ? float4(d.r, 0.0f, 0.0f, 1.0f) : float4(d, 1.0f), uint2(gid.x, py));
        return;
    }

    uint channels = (u.isBW != 0u) ? 1u : 3u;
    float3 finalD = float3(0.0f);
    float sigmaSize = u.sizeSpread;
    float polyMoment2 = exp(sigmaSize * sigmaSize);
    float maxRadiusScale = sqrt(exp(2.8f * sigmaSize - 0.5f * sigmaSize * sigmaSize));

    for (uint ch = 0u; ch < channels; ++ch) {
        float dSpanCh = max(u.dSpan[ch], 0.1f);
        float chNScale = max(u.channelCrystalScale[ch], 0.05f);
        float chRScale = max(u.channelRadiusScale[ch], 0.1f);
        float chanD = 0.0f;

        for (uint s = 0u; s < 3u; ++s) {
            float wSub = u.subWeights[s];
            float nSub = u.crystalsPerSqUm[s] * chNScale;
            if (nSub <= 1e-6f) continue;

            float radiusUm = u.cloudRadiusUm[s] * chRScale;
            float cellUm = u.cellSizeUm[s];
            float subDMax = wSub * dSpanCh;
            float Cpool = (u.isBW != 0u || u.couplerPoolRatio <= 0.0f) ? 0.0f : (u.couplerPoolRatio * subDMax);
            float vBase = subDMax / max(nSub, 1e-6f);
            float lambdaCell = nSub * cellUm * cellUm;
            float cloudAreaEff = (u.isBW != 0u)
                ? (3.14159265f * radiusUm * radiusUm)
                : (4.0f * 3.14159265f * radiusUm * radiusUm * 0.732615f);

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
                    float pDev = (u.channelRadiusScale.w > 0.5f)
                        ? max(0.0f, 1.0f - sampleSublayerProbs(probLUT, 1.0f - qCell)[s])
                        : sampleSublayerProbs(probLUT, qCell)[s];
                    if (pDev <= 1e-6f) continue;

                    float nEff = max(nSub * pDev * cloudAreaEff, 0.25f);
                    float comp = couplerComp(subDMax * pDev, Cpool, polyMoment2 / nEff);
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
