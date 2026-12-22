#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------
// 3D Emulsion Cutaway Microscope — Compute Extraction + Instanced 3D Shaders
// Reuses exact PCG32 crystal spatial hash helpers from CrystalCommon.metal
// (prepended ahead of all feature shaders by MetalContext).
// All shared CPU/GPU structs use float4 packing for guaranteed 16-byte stride parity.
// ---------------------------------------------------------------------------

struct Crystal3DInstance {
    float4 posAndRadius; // xyz = (xUm, localY in [0,1], zUm), w = radiusUm
    float4 rotQuat;      // Unit orientation quaternion (xyz, w)
    uint   channel;      // 0 = Red-sens (Cyan dye), 1 = Green-sens (Magenta dye), 2 = Blue-sens (Yellow dye)
    uint   sublayer;     // 0 = Fast, 1 = Mid, 2 = Slow
    uint   developed;    // 0 = undeveloped AgX, 1 = exposed/developed
    float  mass;         // Relative crystal area / density weight
};

struct Microscope3DExtractUniforms {
    uint   seed;
    uint   maxInstances;
    uint   cellsX;
    uint   cellsY;
    int    cx0;
    int    cy0;
    uint   sublayer;
    uint   channel;
    float  originXUm;
    float  originYUm;
    float  fovUm;
    float  filmWidthUm;
    float  filmHeightUm;
    float  cellUm;
    float  crystalsPerSqUm;
    float  cloudRadiusUm;
    float  sizeSpread;
    float  dSpanCh;
    float  isReversal;
    uint   grainHabit;   // 0 = tabular, 1 = cubic, 2 = octahedral
    float  keepFraction; // Share of the crystals written as instances; below 1 only when they would not all fit
};

struct Microscope3DRayGridUniforms {
    uint   gridRes;
    uint   isBW;
    float  originXUm;
    float  originYUm;
    float  fovUm;
    float  filmWidthUm;
    float  filmHeightUm;
    float  isReversal;
    float4 dSpan;
};

// Atomics buffer layout:
// [0] = writtenInstances (clamped to maxInstances)
// [1] = totalCrystalsInPatch (uncapped physical count)
// [2] = developedInPatch (uncapped physical developed count)
// [3] = wasCapped (0 or 1)
// [4] = developed instances written (stored from the front of the buffer)
// [5] = undeveloped instances written (stored from the back of the buffer)

// Turns about x (roll), then y (pitch), then z (yaw). In this scene y is up, across the film.
inline float4 m3d_quatFromEuler(float yaw, float pitch, float roll) {
    float cy = cos(yaw * 0.5f), sy = sin(yaw * 0.5f);
    float cp = cos(pitch * 0.5f), sp = sin(pitch * 0.5f);
    float cr = cos(roll * 0.5f), sr = sin(roll * 0.5f);
    return float4(
        sr * cp * cy - cr * sp * sy,
        cr * sp * cy + sr * cp * sy,
        cr * cp * sy - sr * sp * cy,
        cr * cp * cy + sr * sp * sy
    );
}

inline float3 m3d_rotateByQuat(float3 v, float4 q) {
    float3 t = 2.0f * cross(q.xyz, v);
    return v + q.w * t + cross(q.xyz, t);
}

// ---------------------------------------------------------------------------
// 1. Compute Kernel: Extract Exact Silver Halide Crystals in 3D Patch
//    Matches SilverHalide.metal's seedCell / drawPoisson / crng bit-for-bit!
// ---------------------------------------------------------------------------
kernel void m3d_extract_crystals(
    texture2d<float, access::sample> macroDensityTex [[texture(0)]],
    constant Microscope3DExtractUniforms &u [[buffer(0)]],
    constant float4 *probLUT [[buffer(1)]],
    device Crystal3DInstance *outInstances [[buffer(2)]],
    device atomic_uint *stats [[buffer(3)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.cellsX || gid.y >= u.cellsY) {
        return;
    }

    int cx = u.cx0 + int(gid.x);
    int cy = u.cy0 + int(gid.y);

    float lambdaCell = u.crystalsPerSqUm * u.cellUm * u.cellUm;
    uint rng = seedCell(cx, cy, u.sublayer, u.channel, u.seed);
    uint nSites = drawPoisson(lambdaCell, rng);
    if (nSites == 0u) return;

    // The same development rule as crystal_tiled_develop and crystal_microscope: one density per cell, taken at its centre.
    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 cellUV = float2((float(cx) + 0.5f) * u.cellUm / max(u.filmWidthUm, 1.0f), (float(cy) + 0.5f) * u.cellUm / max(u.filmHeightUm, 1.0f));
    float dMacroCell = max(macroDensityTex.sample(linSampler, cellUV)[u.channel], 0.0f);
    float pDev = 0.0f;
    if (dMacroCell > 1e-6f) {
        float q = clamp(dMacroCell / max(u.dSpanCh, 0.1f), 0.0f, 1.0f);
        pDev = (u.isReversal > 0.5f)
            ? max(0.0f, 1.0f - sampleSublayerProbs(probLUT, 1.0f - q)[u.sublayer])
            : sampleSublayerProbs(probLUT, q)[u.sublayer];
    }
    float halfFov = 0.5f * u.fovUm;

    for (uint k = 0u; k < nSites; ++k) {
        uint crng = pcgHash(rng ^ (k * 0x9e3779b9u));
        // Its own hash, so which crystals are left out has nothing to do with their development, size or position.
        float uKeep = float(pcgHash(crng ^ 0x5bd1e995u) >> 8u) * (1.0f / 16777216.0f);
        float uDev = float(crng >> 8u) * (1.0f / 16777216.0f);
        float jx = rand01(crng);
        float jy = rand01(crng);
        float uSize = rand01(crng);

        float gx = (float(cx) + jx) * u.cellUm;
        float gy = (float(cy) + jy) * u.cellUm;

        // Strictly clip to the physical cutaway cube [origin, origin + fov].
        if (gx < u.originXUm || gx > (u.originXUm + u.fovUm) ||
            gy < u.originYUm || gy > (u.originYUm + u.fovUm)) {
            continue;
        }

        // Extra deterministic 3D attributes (Z depth in sublayer + crystal orientation).
        float jz = rand01(crng);
        float yaw = rand01(crng) * 6.2831853f;
        // Tabular plates settle flat during coating; cubic and octahedral grains sit at random angles.
        float tiltMax = (u.grainHabit == 0u) ? 0.42f : 1.05f;
        float pitch = (rand01(crng) * 2.0f - 1.0f) * tiltMax;
        float roll = (rand01(crng) * 2.0f - 1.0f) * tiltMax;

        // Vertical placement within channel layer: Fast near top (0.68..0.96), Mid (0.34..0.68), Slow near bottom (0.04..0.34).
        float subBandMin = (u.sublayer == 0u) ? 0.68f : ((u.sublayer == 1u) ? 0.34f : 0.04f);
        float subBandMax = (u.sublayer == 0u) ? 0.96f : ((u.sublayer == 1u) ? 0.68f : 0.34f);
        float localY = mix(subBandMin, subBandMax, jz);

        uint isDev = (uDev < pDev) ? 1u : 0u;

        // Track uncapped physical counts.
        atomic_fetch_add_explicit(&stats[1], 1u, memory_order_relaxed);
        if (isDev != 0u) {
            atomic_fetch_add_explicit(&stats[2], 1u, memory_order_relaxed);
        }
        if (uKeep >= u.keepFraction) continue;

        float zNorm = clamp(log(max(uSize, 1e-4f) / max(1.0f - uSize, 1e-4f)) * 0.55f, -2.8f, 2.8f);
        float areaMult = exp(u.sizeSpread * zNorm - 0.5f * u.sizeSpread * u.sizeSpread);
        float rCrystal = u.cloudRadiusUm * sqrt(areaMult);

        uint writeIdx = atomic_fetch_add_explicit(&stats[0], 1u, memory_order_relaxed);
        if (writeIdx >= u.maxInstances) {
            atomic_store_explicit(&stats[3], 1u, memory_order_relaxed);
            continue;
        }
        // Partition the buffer so each draw only covers instances it can show: developed crystals fill
        // [0, devCount), undeveloped ones fill (maxInstances - undevCount, maxInstances]. The cap above keeps
        // devCount + undevCount <= maxInstances, so the two ranges never overlap.
        uint slot = (isDev != 0u)
            ? atomic_fetch_add_explicit(&stats[4], 1u, memory_order_relaxed)
            : (u.maxInstances - 1u - atomic_fetch_add_explicit(&stats[5], 1u, memory_order_relaxed));

        Crystal3DInstance inst;
        inst.posAndRadius = float4(
            (gx - u.originXUm) - halfFov,
            localY,
            (gy - u.originYUm) - halfFov,
            rCrystal
        );
        // The free turn goes about y, so flat plates spin in the plane of the film.
        inst.rotQuat = m3d_quatFromEuler(pitch, yaw, roll);
        inst.channel = u.channel;
        inst.sublayer = u.sublayer;
        inst.developed = isDev;
        inst.mass = clamp(areaMult, 0.25f, 2.5f);
        outInstances[slot] = inst;
    }
}

// ---------------------------------------------------------------------------
// 2. Compute Kernel: Sample Local Patch Exposure Grid for Halation Light Rays
// ---------------------------------------------------------------------------
kernel void m3d_sample_ray_grid(
    texture2d<float, access::sample> macroDensityTex [[texture(0)]],
    constant Microscope3DRayGridUniforms &u [[buffer(0)]],
    device float4 *outGrid [[buffer(1)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= u.gridRes || gid.y >= u.gridRes) return;

    float fx = (float(gid.x) + 0.5f) / float(u.gridRes);
    float fy = (float(gid.y) + 0.5f) / float(u.gridRes);
    float gx = u.originXUm + fx * u.fovUm;
    float gy = u.originYUm + fy * u.fovUm;

    constexpr sampler linSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    float2 uv = float2(gx / max(u.filmWidthUm, 1.0f), gy / max(u.filmHeightUm, 1.0f));
    float3 dMacro = max(macroDensityTex.sample(linSampler, uv).rgb, float3(0.0f));

    float3 q;
    if (u.isBW != 0u) {
        float qm = clamp(dMacro.r / max(u.dSpan.r, 0.1f), 0.0f, 1.0f);
        q = float3(qm, qm, qm);
    } else {
        q = float3(
            clamp(dMacro.r / max(u.dSpan.r, 0.1f), 0.0f, 1.0f),
            clamp(dMacro.g / max(u.dSpan.g, 0.1f), 0.0f, 1.0f),
            clamp(dMacro.b / max(u.dSpan.b, 0.1f), 0.0f, 1.0f)
        );
    }
    // Slide film is densest where it got the least light.
    if (u.isReversal > 0.5f) q = 1.0f - q;
    float lum = (q.r + q.g + q.b) * (1.0f / 3.0f);
    outGrid[gid.y * u.gridRes + gid.x] = float4(q, lum);
}

// ---------------------------------------------------------------------------
// 3. 3D Scene Rendering Uniforms & Helpers
// ---------------------------------------------------------------------------
struct Scene3DUniforms {
    float4x4 viewProj;
    float4   cameraPos;      // xyz = eye pos
    float4   cameraRight;    // xyz = camera right vector (for billboards)
    float4   cameraUp;       // xyz = camera up vector
    float4   layerMinY;      // x = Red, y = Green, z = Blue, w = Base
    float4   layerMaxY;      // x = Red, y = Green, z = Blue, w = Base
    float4   backingY;       // x = backMinY, y = backMaxY, z = yFilterMinY, w = yFilterMaxY
    float4   halation;       // xyz = halationStrength * halationScale, w = timeSec
    float    fovUm;
    float    crystalScale;   // visual radius multiplier for readability
    float    cloudOpacity;
    uint     isBW;
    uint     stage;          // 0 = Latent Crystals, 1 = Crystals + Dye, 2 = Developed
    uint     showUndeveloped;
    uint     hasRemjet;
    uint     rayGridRes;
    uint     grainHabit;     // 0 = tabular, 1 = cubic, 2 = octahedral
    uint     isReversal;
};

inline float m3d_channelWorldY(constant Scene3DUniforms &s, uint ch, float localY) {
    if (s.isBW != 0u) {
        return mix(s.layerMinY.x, s.layerMaxY.x, localY);
    }
    if (ch == 0u) return mix(s.layerMinY.x, s.layerMaxY.x, localY); // Red-sens (bottom)
    if (ch == 1u) return mix(s.layerMinY.y, s.layerMaxY.y, localY); // Green-sens (middle)
    return mix(s.layerMinY.z, s.layerMaxY.z, localY);               // Blue-sens (top)
}

// ---------------------------------------------------------------------------
// 4. Instanced 3D Silver Halide Crystal Shaders (tabular / cubic / octahedral habit)
// ---------------------------------------------------------------------------
// Mesh atlas slots from Microscope3DGeometry.buildCrystalMeshAtlas():
// 0 = hexagon, 1 = truncated triangle, 2 = triangle (tabular), 3 = cube, 4 = octahedron.
constant uint M3D_CRYSTAL_VERTS_PER_SHAPE = 108u;
struct CrystalMeshVertex {
    float4 pos;
    float4 normal;
};

struct CrystalVSOut {
    float4 clipPos [[position]];
    float3 worldPos;
    float3 worldNormal;
    float3 baseColor;
    float  metallic;
    float  emissive;
    float  alpha;
};

vertex CrystalVSOut m3d_crystal_vert(
    const device CrystalMeshVertex *meshVerts [[buffer(0)]],
    const device Crystal3DInstance *instances [[buffer(1)]],
    constant Scene3DUniforms &s [[buffer(2)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    CrystalVSOut out;
    Crystal3DInstance inst = instances[iid];

    // On slide film `developed` marks the crystals that form dye, which are the ones light did not reach. The latent stage
    // shows the exposed ones.
    bool developed = (inst.developed != 0u) != (s.isReversal != 0u && s.stage == 0u);

    bool visible = true;
    if (!developed && s.showUndeveloped == 0u) {
        visible = false;
    }
    // In pure Developed mode on color film, bleached AgX cores hide unless undeveloped crystals are shown.
    if (s.isBW == 0u && s.stage == 2u && developed && s.showUndeveloped == 0u) {
        visible = false;
    }

    if (!visible) {
        out.clipPos = float4(2.0f, 2.0f, 2.0f, 1.0f);
        out.worldPos = float3(0.0f);
        out.worldNormal = float3(0.0f, 1.0f, 0.0f);
        out.baseColor = float3(0.0f);
        out.metallic = 0.0f;
        out.emissive = 0.0f;
        out.alpha = 0.0f;
        return out;
    }

    float radiusUm = inst.posAndRadius.w;
    float physCrystalR = radiusUm * ((s.isBW != 0u) ? 0.56f : 0.34f) * s.crystalScale;
    physCrystalR = clamp(physCrystalR, 0.14f, 1.40f);

    // Per-crystal shape and thickness from a hash of the crystal's position, which is itself fixed by the
    // spatial crystal hash, so a crystal keeps its shape across re-extracts and stage changes.
    uint shapeHash = pcgHash(as_type<uint>(inst.posAndRadius.x) ^ pcgHash(as_type<uint>(inst.posAndRadius.z)));
    float shapeU = float(shapeHash >> 8u) * (1.0f / 16777216.0f);
    uint shape;
    float thicknessRatio;
    if (s.grainHabit == 1u) {
        shape = 3u;
        thicknessRatio = 1.0f;
    } else if (s.grainHabit == 2u) {
        shape = 4u;
        thicknessRatio = 1.0f;
    } else {
        // Tabular mix: mostly hexagons, then truncated triangles and sharp triangles.
        shape = (shapeU < 0.55f) ? 0u : ((shapeU < 0.80f) ? 1u : 2u);
        float thicknessU = float(pcgHash(shapeHash) >> 8u) * (1.0f / 16777216.0f);
        thicknessRatio = ((inst.sublayer == 0u) ? 0.32f : 0.44f) * (0.75f + 0.5f * thicknessU);
    }
    if (!developed && s.stage != 0u) {
        physCrystalR *= 0.72f;
    }
    if (s.isBW == 0u && s.stage == 2u && developed) {
        physCrystalR *= 0.42f;
    }

    CrystalMeshVertex mv = meshVerts[shape * M3D_CRYSTAL_VERTS_PER_SHAPE + vid];
    float3 scaledLocal = float3(mv.pos.x * physCrystalR, mv.pos.y * physCrystalR * thicknessRatio, mv.pos.z * physCrystalR);
    float3 rotPos = m3d_rotateByQuat(scaledLocal, inst.rotQuat);
    float3 rotNorm = normalize(m3d_rotateByQuat(float3(mv.normal.x, mv.normal.y / max(thicknessRatio, 0.2f), mv.normal.z), inst.rotQuat));

    float worldY = m3d_channelWorldY(s, inst.channel, inst.posAndRadius.y);
    float3 worldPos = float3(inst.posAndRadius.x, worldY, inst.posAndRadius.z) + rotPos;

    float3 col;
    float metallic = 0.25f;
    float emissive = 0.0f;
    float alpha = 1.0f;

    if (!developed) {
        float3 layerHint = (s.isBW != 0u)
            ? float3(0.76f, 0.78f, 0.82f)
            : ((inst.channel == 0u) ? float3(0.78f, 0.65f, 0.65f)
               : ((inst.channel == 1u) ? float3(0.65f, 0.78f, 0.67f)
                  : float3(0.65f, 0.71f, 0.84f)));
        col = (s.stage == 0u)
            ? mix(float3(0.72f, 0.73f, 0.76f), layerHint, 0.35f)
            : mix(float3(0.36f, 0.38f, 0.42f), layerHint * 0.65f, 0.30f);
        metallic = 0.18f;
        alpha = 1.0f;
    } else if (s.isBW != 0u) {
        if (s.stage == 0u) {
            col = float3(0.96f, 0.74f, 0.32f);
            metallic = 0.55f;
            emissive = 0.28f;
        } else {
            col = float3(0.24f, 0.25f, 0.28f);
            metallic = 0.88f;
            emissive = 0.04f;
        }
    } else {
        if (s.stage == 0u) {
            col = (inst.channel == 0u) ? float3(0.98f, 0.34f, 0.26f)
                : ((inst.channel == 1u) ? float3(0.32f, 0.94f, 0.46f)
                   : float3(0.32f, 0.62f, 1.0f));
            metallic = 0.45f;
            emissive = 0.32f;
        } else {
            col = (inst.channel == 0u) ? float3(0.14f, 0.84f, 0.96f)
                : ((inst.channel == 1u) ? float3(0.96f, 0.22f, 0.68f)
                   : float3(1.0f, 0.86f, 0.20f));
            metallic = 0.60f;
            emissive = 0.16f;
        }
    }

    out.clipPos = s.viewProj * float4(worldPos, 1.0f);
    out.worldPos = worldPos;
    out.worldNormal = rotNorm;
    out.baseColor = col;
    out.metallic = metallic;
    out.emissive = emissive;
    out.alpha = alpha;
    return out;
}

fragment float4 m3d_crystal_frag(
    CrystalVSOut in [[stage_in]],
    constant Scene3DUniforms &s [[buffer(2)]]
) {
    if (in.alpha <= 0.01f) discard_fragment();

    float3 N = normalize(in.worldNormal);
    float3 V = normalize(s.cameraPos.xyz - in.worldPos);
    float3 L1 = normalize(float3(0.45f, 0.82f, 0.35f));
    float3 L2 = normalize(float3(-0.65f, 0.30f, -0.55f));

    float diff1 = max(dot(N, L1), 0.0f);
    float diff2 = max(dot(N, L2), 0.0f);
    float3 H1 = normalize(L1 + V);
    float spec1 = pow(max(dot(N, H1), 0.0f), mix(18.0f, 48.0f, in.metallic));
    float fresnelBase = max(1.0f - max(dot(N, V), 0.0f), 0.0f);
    float fresnel = fresnelBase * fresnelBase * fresnelBase;

    float3 ambient = in.baseColor * 0.32f;
    float3 diffuse = in.baseColor * (diff1 * 0.72f + diff2 * 0.22f);
    float3 specColor = mix(float3(1.0f), in.baseColor + 0.35f, in.metallic);
    float3 spec = specColor * spec1 * mix(0.28f, 0.85f, in.metallic);
    float3 rim = mix(float3(0.85f, 0.90f, 1.0f), in.baseColor, 0.4f) * fresnel * 0.26f;

    float3 finalRGB = ambient + diffuse + spec + rim + in.baseColor * in.emissive;
    return float4(finalRGB, in.alpha);
}

// ---------------------------------------------------------------------------
// 5. Instanced 3D Jarvis Dye-Cloud Volumetric Billboards
// ---------------------------------------------------------------------------
struct CloudVSOut {
    float4 clipPos [[position]];
    float2 uv;
    float3 color;
    float  opacity;
};

vertex CloudVSOut m3d_cloud_vert(
    const device Crystal3DInstance *instances [[buffer(0)]],
    constant Scene3DUniforms &s [[buffer(1)]],
    uint vid [[vertex_id]],
    uint iid [[instance_id]]
) {
    CloudVSOut out;
    Crystal3DInstance inst = instances[iid];

    if (inst.developed == 0u || s.isBW != 0u || s.stage == 0u || s.cloudOpacity <= 0.005f) {
        out.clipPos = float4(2.0f, 2.0f, 2.0f, 1.0f);
        out.uv = float2(0.0f);
        out.color = float3(0.0f);
        out.opacity = 0.0f;
        return out;
    }

    const float2 corners[6] = {
        float2(-1.0f, -1.0f), float2( 1.0f, -1.0f), float2( 1.0f,  1.0f),
        float2(-1.0f, -1.0f), float2( 1.0f,  1.0f), float2(-1.0f,  1.0f)
    };
    float2 c = corners[vid];

    float cloudR = clamp(inst.posAndRadius.w * 1.35f, 0.65f, 3.2f);
    float worldY = m3d_channelWorldY(s, inst.channel, inst.posAndRadius.y);
    float3 center = float3(inst.posAndRadius.x, worldY, inst.posAndRadius.z);
    float3 worldPos = center + (s.cameraRight.xyz * c.x + s.cameraUp.xyz * c.y) * cloudR;

    float3 dyeCol = (inst.channel == 0u) ? float3(0.06f, 0.82f, 0.96f)
                  : ((inst.channel == 1u) ? float3(0.95f, 0.16f, 0.64f)
                     : float3(1.0f, 0.84f, 0.14f));

    float stageBoost = (s.stage == 2u) ? 1.35f : 0.85f;
    out.clipPos = s.viewProj * float4(worldPos, 1.0f);
    out.uv = c;
    out.color = dyeCol;
    out.opacity = clamp(s.cloudOpacity * stageBoost * (0.15f + 0.08f * inst.mass), 0.02f, 0.42f);
    return out;
}

fragment float4 m3d_cloud_frag(CloudVSOut in [[stage_in]]) {
    float r = length(in.uv);
    if (r >= 1.0f || in.opacity <= 0.002f) discard_fragment();

    float falloff = exp(-2.45f * r) * smoothstep(1.0f, 0.55f, r);
    float a = in.opacity * falloff;
    return float4(in.color * a, a);
}

// ---------------------------------------------------------------------------
// 6. Structural Cutaway Slabs (Gelatin, Yellow Filter, Base, Remjet Backing)
// ---------------------------------------------------------------------------
struct SlabVertex {
    float4 pos;
    float4 normal;
    float4 color; // rgb = tint, a = base opacity
};

struct SlabVSOut {
    float4 clipPos [[position]];
    float3 worldPos;
    float3 worldNormal;
    float4 color;
};

vertex SlabVSOut m3d_slab_vert(
    const device SlabVertex *verts [[buffer(0)]],
    constant Scene3DUniforms &s [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    SlabVertex v = verts[vid];
    SlabVSOut out;
    out.clipPos = s.viewProj * float4(v.pos.xyz, 1.0f);
    out.worldPos = v.pos.xyz;
    out.worldNormal = v.normal.xyz;
    out.color = v.color;
    return out;
}

fragment float4 m3d_slab_frag(
    SlabVSOut in [[stage_in]],
    constant Scene3DUniforms &s [[buffer(1)]]
) {
    float3 N = normalize(in.worldNormal);
    float3 V = normalize(s.cameraPos.xyz - in.worldPos);
    float3 L = normalize(float3(0.45f, 0.85f, 0.35f));

    float ndl = abs(dot(N, L));
    float fresnel = pow(max(1.0f - abs(dot(N, V)), 0.0f), 2.2f);
    float3 lit = in.color.rgb * (0.45f + 0.55f * ndl) + float3(0.85f, 0.90f, 0.98f) * fresnel * 0.25f;

    float alpha = clamp(in.color.a + fresnel * (1.0f - in.color.a) * 0.28f, 0.0f, 1.0f);
    return float4(lit, alpha);
}

// ---------------------------------------------------------------------------
// 7. Crisp Wireframe Edges & Animated Halation Optical Rays
// ---------------------------------------------------------------------------
struct LineVertex {
    float4 posAndPhase; // xyz = pos, w = phase (>= 0 animated photon wave, < 0 static edge)
    float4 color;
};

struct LineVSOut {
    float4 clipPos [[position]];
    float4 color;
    float  phase;
};

vertex LineVSOut m3d_line_vert(
    const device LineVertex *verts [[buffer(0)]],
    constant Scene3DUniforms &s [[buffer(1)]],
    uint vid [[vertex_id]]
) {
    LineVertex v = verts[vid];
    LineVSOut out;
    out.clipPos = s.viewProj * float4(v.posAndPhase.xyz, 1.0f);
    out.color = v.color;
    out.phase = v.posAndPhase.w;
    return out;
}

fragment float4 m3d_line_frag(
    LineVSOut in [[stage_in]],
    constant Scene3DUniforms &s [[buffer(1)]]
) {
    float4 col = in.color;
    if (in.phase >= 0.0f) {
        float waveBase = max(0.5f + 0.5f * sin(in.phase * 14.0f - s.halation.w * 5.2f), 0.0f);
        float wave = 0.55f + 0.45f * waveBase * waveBase * waveBase;
        col.rgb *= (0.75f + 0.95f * wave);
        col.a *= (0.45f + 0.55f * wave);
    }
    return col;
}
