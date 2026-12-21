#include <metal_stdlib>
using namespace metal;

// ---------------------------------------------------------------------------
// Crop / tilt resample (spec docs/specs/crop.md): the finished picture is cut out of the developed full-frame texture.
// Input and output are linear light; the output has the input's pixel format.
// ---------------------------------------------------------------------------

struct CropCopyParams {
    uint originX;      // top-left of the copied source region
    uint originY;
    uint regionW;      // size of that region in the source
    uint regionH;
    uint quarterTurns; // 0...3, clockwise
};

// Angle 0: an exact pixel copy of a region, turned by whole quarter turns.
kernel void crop_copy(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant CropCopyParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint ow = outTex.get_width(), oh = outTex.get_height();
    if (gid.x >= ow || gid.y >= oh) return;
    uint sx, sy;
    switch (p.quarterTurns & 3u) {
        case 0u: sx = gid.x;                  sy = gid.y;                  break;
        case 1u: sx = gid.y;                  sy = p.regionH - 1u - gid.x; break;
        case 2u: sx = p.regionW - 1u - gid.x; sy = p.regionH - 1u - gid.y; break;
        default: sx = p.regionW - 1u - gid.y; sy = gid.x;                  break;
    }
    outTex.write(inTex.read(uint2(p.originX + sx, p.originY + sy)), gid);
}

struct CropResampleParams {
    float2 center;     // box centre in source pixels
    float2 box;        // box size in source pixels (upright, as displayed)
    float sinT;        // sine and cosine of the total rotation (clockwise)
    float cosT;
};

inline float crop_lanczos3(float x) {
    x = fabs(x);
    if (x < 1e-5f) return 1.0f;
    if (x >= 3.0f) return 0.0f;
    float px = M_PI_F * x;
    return 3.0f * sin(px) * sin(px / 3.0f) / (px * px);
}

// Any angle: Lanczos-3 in linear light, normalized so a constant image stays constant, sample positions clamped to the
// photo's edge, results clamped to >= 0.
kernel void crop_resample_lanczos(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant CropResampleParams &p [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    uint ow = outTex.get_width(), oh = outTex.get_height();
    if (gid.x >= ow || gid.y >= oh) return;

    float u = (float(gid.x) + 0.5f) / float(ow);
    float v = (float(gid.y) + 0.5f) / float(oh);
    float dx = (u - 0.5f) * p.box.x;
    float dy = (v - 0.5f) * p.box.y;
    // p = c + R(-theta) * d
    float2 pos = float2(p.center.x + p.cosT * dx + p.sinT * dy,
                        p.center.y - p.sinT * dx + p.cosT * dy);

    int w = int(inTex.get_width()), h = int(inTex.get_height());
    // Texel k has its centre at k + 0.5.
    float2 f = pos - 0.5f;
    int2 base = int2(floor(f));
    float wx[6], wy[6];
    float sx = 0.0f, sy = 0.0f;
    for (int i = 0; i < 6; i++) {
        wx[i] = crop_lanczos3(f.x - float(base.x - 2 + i));
        wy[i] = crop_lanczos3(f.y - float(base.y - 2 + i));
        sx += wx[i];
        sy += wy[i];
    }
    float norm = 1.0f / (sx * sy);

    float3 acc = float3(0.0f);
    for (int j = 0; j < 6; j++) {
        int yy = clamp(base.y - 2 + j, 0, h - 1);
        float3 row = float3(0.0f);
        for (int i = 0; i < 6; i++) {
            int xx = clamp(base.x - 2 + i, 0, w - 1);
            row += wx[i] * inTex.read(uint2(xx, yy)).rgb;
        }
        acc += wy[j] * row;
    }
    outTex.write(float4(max(acc * norm, float3(0.0f)), 1.0f), gid);
}
