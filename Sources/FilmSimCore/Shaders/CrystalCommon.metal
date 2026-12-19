#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------
// Shared Stateless PCG32 Spatial RNG & Sublayer Probability LUT Helpers
// Concatenated ahead of feature shaders by MetalContext so SilverHalide.metal
// and Microscope3D.metal share identical bit-exact crystal hashing without
// depending on each other's load order.
// ---------------------------------------------------------------------------

constant int PROB_LUT_RES = 256;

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
