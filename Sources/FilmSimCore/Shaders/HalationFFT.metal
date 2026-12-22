#include <metal_stdlib>
using namespace metal;

// Pure Metal 2D Radix-2 In-SRAM FFT for Exact Fresnel-TIR Halation Convolution (DePalma & Gasper 1972).
// Each threadgroup transforms an entire row or column (up to N = 2048 complex float2 = 16 KB) inside
// Apple Silicon's 32 KB threadgroup SRAM, requiring only 3 global passes for full 2D convolution.

constant uint FFT_MAX_N = 2048;
constant uint PSF_LUT_LEN = 512;

struct FFTUniforms {
    uint imgW;       // quarter-res image width
    uint imgH;       // quarter-res image height
    uint fftW;       // power-of-2 padded FFT width (<= 2048)
    uint fftH;       // power-of-2 padded FFT height (<= 2048)
    uint log2W;
    uint log2H;
    uint padR;       // clamp-to-edge padding radius (px) so boundaries have zero wrap-around or darkening
    uint pair;       // forward rows: 0 = red and green, 1 = blue. Inverse rows: number of pairs
    float maxRadiusPx; // physical max radius mapped to PSF_LUT_LEN - 1
    float psfNorm;     // 1.0 / exact 2D discrete PSF sum (energy conservation == 1.0)
    float pad1;
    float pad2;
};

inline float2 cmul(float2 a, float2 b) {
    return float2(a.x * b.x - a.y * b.y, a.x * b.y + a.y * b.x);
}

inline void fft1DInPlace(
    threadgroup float2 *buf,
    uint N,
    uint log2N,
    float sign,
    uint tid,
    uint tgSize
) {
    uint halfN = N >> 1;
    for (uint s = 0; s < log2N; ++s) {
        uint halfLen = 1u << s;
        uint len = halfLen << 1;
        float angleStep = sign * (-2.0f * M_PI_F) / float(len);
        for (uint b = tid; b < halfN; b += tgSize) {
            uint group = b >> s;
            uint j = b & (halfLen - 1u);
            uint i0 = (group << (s + 1u)) + j;
            uint i1 = i0 + halfLen;
            float theta = angleStep * float(j);
            float2 w = float2(cos(theta), sin(theta));
            float2 a = buf[i0];
            float2 c = buf[i1];
            float2 wc = cmul(w, c);
            buf[i0] = a + wc;
            buf[i1] = a - wc;
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
}

inline void bitReverseInPlace(
    threadgroup float2 *buf,
    uint N,
    uint log2N,
    uint tid,
    uint tgSize
) {
    uint shift = 32u - log2N;
    for (uint i = tid; i < N; i += tgSize) {
        uint r = reverse_bits(i) >> shift;
        if (i < r) {
            float2 tmp = buf[i];
            buf[i] = buf[r];
            buf[r] = tmp;
        }
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);
}

inline float samplePSFLUT(constant float *lut, float rPx, float maxRadiusPx) {
    if (rPx >= maxRadiusPx) {
        return 0.0f;
    }
    float t = (rPx / max(maxRadiusPx, 1e-5f)) * float(PSF_LUT_LEN - 1);
    uint i0 = min(uint(t), PSF_LUT_LEN - 1u);
    uint i1 = min(i0 + 1u, PSF_LUT_LEN - 1u);
    float frac = t - float(i0);
    return mix(lut[i0], lut[i1], frac);
}

// ---------------------------------------------------------------------------
// PSF Spectrum Preparation (2 passes, cached across frames of identical geometry)
// ---------------------------------------------------------------------------
kernel void fft_psf_rows_fwd(
    device float2 *psfBuf [[buffer(0)]],
    constant FFTUniforms &u [[buffer(1)]],
    constant float *psfLUT [[buffer(2)]],
    uint row [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]]
) {
    if (row >= u.fftH) {
        return;
    }
    threadgroup float2 buf[FFT_MAX_N];
    uint N = u.fftW;
    uint shift = 32u - u.log2W;
    float dy = (row <= (u.fftH >> 1)) ? float(row) : float(int(row) - int(u.fftH));

    for (uint x = tid; x < N; x += tgSize) {
        float dx = (x <= (N >> 1)) ? float(x) : float(int(x) - int(N));
        float r = length(float2(dx, dy));
        float val = samplePSFLUT(psfLUT, r, u.maxRadiusPx) * u.psfNorm;
        uint rev = reverse_bits(x) >> shift;
        buf[rev] = float2(val, 0.0f);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    fft1DInPlace(buf, N, u.log2W, 1.0f, tid, tgSize);

    uint base = row * N;
    for (uint x = tid; x < N; x += tgSize) {
        psfBuf[base + x] = buf[x];
    }
}

kernel void fft_psf_cols_fwd(
    device float2 *psfBuf [[buffer(0)]],
    constant FFTUniforms &u [[buffer(1)]],
    uint col [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]]
) {
    if (col >= u.fftW) {
        return;
    }
    threadgroup float2 buf[FFT_MAX_N];
    uint N = u.fftH;
    uint stride = u.fftW;
    uint shift = 32u - u.log2H;

    for (uint y = tid; y < N; y += tgSize) {
        uint rev = reverse_bits(y) >> shift;
        buf[rev] = psfBuf[y * stride + col];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    fft1DInPlace(buf, N, u.log2H, 1.0f, tid, tgSize);

    for (uint y = tid; y < N; y += tgSize) {
        psfBuf[y * stride + col] = buf[y];
    }
}

// ---------------------------------------------------------------------------
// Image 2D Convolution (3 fused SRAM passes: rows fwd -> cols fwd*PSF*inv -> rows inv)
// The PSF is real and symmetric, so its spectrum is real and one complex transform carries two channels: red in the real
// part and green in the imaginary part. Blue needs a second transform, run only for stocks whose blue layer halates.
// ---------------------------------------------------------------------------
inline int mapPaddedCoord(uint idx, uint imgDim, uint fftDim, uint padR) {
    if (idx < imgDim) {
        return int(idx);
    }
    if (idx < imgDim + padR) {
        return int(imgDim - 1u);
    }
    if (idx + padR >= fftDim) {
        return 0;
    }
    return -1; // strictly zero outside clamp-to-edge halo guard band
}

kernel void fft_img_rows_fwd(
    texture2d<float, access::read> qBaseTex [[texture(0)]],
    device float2 *imgBuf [[buffer(0)]],
    constant FFTUniforms &u [[buffer(1)]],
    uint row [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]]
) {
    if (row >= u.fftH) {
        return;
    }
    threadgroup float2 buf[FFT_MAX_N];
    uint N = u.fftW;
    uint shift = 32u - u.log2W;
    int sy = mapPaddedCoord(row, u.imgH, u.fftH, u.padR);

    for (uint x = tid; x < N; x += tgSize) {
        float2 val = float2(0.0f);
        if (sy >= 0) {
            int sx = mapPaddedCoord(x, u.imgW, N, u.padR);
            if (sx >= 0) {
                float3 base = qBaseTex.read(uint2(uint(sx), uint(sy))).rgb;
                val = (u.pair == 0) ? base.rg : float2(base.b, 0.0f);
            }
        }
        uint rev = reverse_bits(x) >> shift;
        buf[rev] = val;
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    fft1DInPlace(buf, N, u.log2W, 1.0f, tid, tgSize);

    uint base = row * N;
    for (uint x = tid; x < N; x += tgSize) {
        imgBuf[base + x] = buf[x];
    }
}

kernel void fft_img_cols_convolve(
    device float2 *imgBuf [[buffer(0)]],
    device const float2 *psfBuf [[buffer(1)]],
    constant FFTUniforms &u [[buffer(2)]],
    uint col [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]]
) {
    if (col >= u.fftW) {
        return;
    }
    threadgroup float2 buf[FFT_MAX_N];
    uint N = u.fftH;
    uint stride = u.fftW;
    uint shift = 32u - u.log2H;

    // 1. Forward 1D FFT along column
    for (uint y = tid; y < N; y += tgSize) {
        uint rev = reverse_bits(y) >> shift;
        buf[rev] = imgBuf[y * stride + col];
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    fft1DInPlace(buf, N, u.log2H, 1.0f, tid, tgSize);

    // 2. Frequency-domain complex multiply with 2D Fresnel-TIR PSF spectrum
    for (uint y = tid; y < N; y += tgSize) {
        buf[y] = cmul(buf[y], psfBuf[y * stride + col]);
    }
    threadgroup_barrier(mem_flags::mem_threadgroup);

    // 3. Inverse 1D FFT along column (in-place inside SRAM)
    bitReverseInPlace(buf, N, u.log2H, tid, tgSize);
    fft1DInPlace(buf, N, u.log2H, -1.0f, tid, tgSize);

    float invN = 1.0f / float(N);
    for (uint y = tid; y < N; y += tgSize) {
        imgBuf[y * stride + col] = buf[y] * invN;
    }
}

kernel void fft_img_rows_inv(
    device float2 *imgBuf [[buffer(0)]], // one fftW * fftH plane per pair
    texture2d<float, access::write> haloOutTex [[texture(0)]],
    constant FFTUniforms &u [[buffer(1)]],
    uint row [[threadgroup_position_in_grid]],
    uint tid [[thread_index_in_threadgroup]],
    uint tgSize [[threads_per_threadgroup]]
) {
    if (row >= u.imgH) {
        return;
    }
    threadgroup float2 buf[FFT_MAX_N];
    uint N = u.fftW;
    uint shift = 32u - u.log2W;
    uint plane = N * u.fftH;
    float invN = 1.0f / float(N);

    for (uint pair = 0; pair < u.pair; ++pair) {
        uint base = pair * plane + row * N;
        for (uint x = tid; x < N; x += tgSize) {
            uint rev = reverse_bits(x) >> shift;
            buf[rev] = imgBuf[base + x];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);

        fft1DInPlace(buf, N, u.log2W, -1.0f, tid, tgSize);

        for (uint x = tid; x < u.imgW; x += tgSize) {
            imgBuf[base + x] = max(float2(0.0f), buf[x] * invN);
        }
        threadgroup_barrier(mem_flags::mem_device | mem_flags::mem_threadgroup);
    }

    for (uint x = tid; x < u.imgW; x += tgSize) {
        float2 rg = imgBuf[row * N + x];
        float b = (u.pair > 1) ? imgBuf[plane + row * N + x].x : 0.0f;
        haloOutTex.write(float4(rg, b, 1.0f), uint2(x, row));
    }
}
