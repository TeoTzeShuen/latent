#include <metal_stdlib>
using namespace metal;

struct DisplayVertexOut {
    float4 position [[position]];
    float2 uv;
};

struct DisplayUniforms {
    float2 viewportSize;
    float2 imageSize;
    float2 pan;          // normalized image-space pan offset
    float zoom;          // 1.0 = aspect-fit, >1.0 = zoom in
    float splitX;        // 0..1 viewport X for split compare
    float beforeGain;    // linear exposure gain applied to before (raw) preview
    uint compareMode;    // 0 = after (film), 1 = before (linear input), 2 = split
    uint nearestFilter;  // from 100% up: 0 = bilinear, 1 = nearest (crisp pixels / microscope)
    uint hasBefore;      // 1 if beforeTex is bound and valid
    // Picture position (0..1 over the displayed image) -> texture position: uvOrigin + x * uvDx + y * uvDy.
    // Identity (0, (1,0), (0,1)) shows the whole texture; a crop or tilt puts its box here.
    float2 uvOrigin;
    float2 uvDx;
    float2 uvDy;
    float borderWidth;   // white border around the picture, in screen pixels; 0 = none
};

vertex DisplayVertexOut display_blit_vertex(uint vid [[vertex_id]]) {
    constexpr float2 positions[4] = {
        float2(-1.0f, -1.0f),
        float2( 1.0f, -1.0f),
        float2(-1.0f,  1.0f),
        float2( 1.0f,  1.0f)
    };
    constexpr float2 uvs[4] = {
        float2(0.0f, 1.0f),
        float2(1.0f, 1.0f),
        float2(0.0f, 0.0f),
        float2(1.0f, 0.0f)
    };

    DisplayVertexOut out;
    out.position = float4(positions[vid], 0.0f, 1.0f);
    out.uv = uvs[vid];
    return out;
}

// Mean of the texels under one screen pixel, each weighted by how much of it the pixel covers. `stepX` and `stepY` are the
// texels per screen pixel to the right and down: at right angles, and longer than 1.
inline float3 display_area_average(texture2d<float, access::sample> tex, float2 texUV, float2 stepX, float2 stepY) {
    int2 size = int2(tex.get_width(), tex.get_height());
    float2 center = texUV * float2(size);
    float lenX = length(stepX), lenY = length(stepY);
    float2 dirX = stepX / lenX, dirY = stepY / lenY;
    // A texel is partly covered up to half a texel outside the pixel's edge.
    float2 reach = 0.5f * float2(lenX, lenY) + 0.5f;
    float2 extent = fabs(dirX) * reach.x + fabs(dirY) * reach.y;
    int2 lo = max(int2(floor(center - extent)), int2(0));
    int2 hi = min(int2(floor(center + extent)), size - 1);
    float3 sum = float3(0.0f);
    float weightSum = 0.0f;
    for (int y = lo.y; y <= hi.y; ++y) {
        for (int x = lo.x; x <= hi.x; ++x) {
            float2 d = float2(x, y) + 0.5f - center;
            float2 w = saturate(reach - fabs(float2(dot(d, dirX), dot(d, dirY))));
            float weight = w.x * w.y;
            if (weight <= 0.0f) continue;
            sum += weight * tex.read(uint2(x, y)).rgb;
            weightSum += weight;
        }
    }
    return sum / max(weightSum, 1e-6f);
}

// Below 100% the mean of what the screen pixel covers, so grain looks as strong as in an export of that size; from 100% up
// a single sample.
inline float3 display_sample(
    texture2d<float, access::sample> tex, float2 texUV, float2 uvStepX, float2 uvStepY, bool nearest
) {
    float2 size = float2(tex.get_width(), tex.get_height());
    float2 stepX = uvStepX * size, stepY = uvStepY * size;
    // The margin keeps rounding from turning an exact 100% into an average.
    if (min(length(stepX), length(stepY)) > 1.001f) return display_area_average(tex, texUV, stepX, stepY);

    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr sampler nearSamp(coord::normalized, address::clamp_to_edge, filter::nearest);
    return nearest ? tex.sample(nearSamp, texUV).rgb : tex.sample(linSamp, texUV).rgb;
}

fragment float4 display_blit_fragment(
    DisplayVertexOut in [[stage_in]],
    texture2d<float, access::sample> afterTex [[texture(0)]],
    texture2d<float, access::sample> beforeTex [[texture(1)]],
    constant DisplayUniforms& u [[buffer(0)]]
) {
    // Darkroom canvas background in linear Display P3 (~#19191c in sRGB).
    const float4 bg = float4(0.0095f, 0.0095f, 0.0115f, 1.0f);

    float vpW = max(u.viewportSize.x, 1.0f);
    float vpH = max(u.viewportSize.y, 1.0f);
    float imgW = max(u.imageSize.x, 1.0f);
    float imgH = max(u.imageSize.y, 1.0f);

    float vpAspect = vpW / vpH;
    float imgAspect = imgW / imgH;

    // Aspect-fit scale inside the viewport.
    float2 fitScale = (imgAspect > vpAspect)
        ? float2(1.0f, vpAspect / imgAspect)
        : float2(imgAspect / vpAspect, 1.0f);

    float2 shownScale = fitScale * max(u.zoom, 0.1f);
    float2 centered = (in.uv - 0.5f) / shownScale;
    float2 imgUV = centered + 0.5f - u.pan;

    if (imgUV.x < 0.0f || imgUV.x > 1.0f || imgUV.y < 0.0f || imgUV.y > 1.0f) {
        // How far outside the picture, in screen pixels.
        float2 past = max(-imgUV, imgUV - 1.0f) * shownScale * float2(vpW, vpH);
        return max(past.x, past.y) <= u.borderWidth ? float4(1.0f) : bg;
    }

    // Picture position to texture position. Positions the mapping puts outside the texture (the crop box can overhang
    // the photo while it is being edited) show the background.
    float2 texUV = u.uvOrigin + imgUV.x * u.uvDx + imgUV.y * u.uvDy;
    const float texEps = 1e-5f;
    if (texUV.x < -texEps || texUV.x > 1.0f + texEps || texUV.y < -texEps || texUV.y > 1.0f + texEps) {
        return bg;
    }

    bool useBefore = (u.hasBefore != 0) &&
        ((u.compareMode == 1) || (u.compareMode == 2 && in.uv.x < u.splitX));

    // Crisp 1.5px split divider line in split compare mode.
    if (u.compareMode == 2 && u.hasBefore != 0) {
        float pxDist = fabs((in.uv.x - u.splitX) * vpW);
        if (pxDist < 1.25f) {
            return float4(0.85f, 0.72f, 0.48f, 1.0f);
        }
    }

    // Texture positions one screen pixel to the right and one down.
    float2 uvStepX = u.uvDx / (vpW * shownScale.x);
    float2 uvStepY = u.uvDy / (vpH * shownScale.y);
    bool nearest = u.nearestFilter != 0;
    float3 rgb = useBefore
        ? display_sample(beforeTex, texUV, uvStepX, uvStepY, nearest) * u.beforeGain
        : display_sample(afterTex, texUV, uvStepX, uvStepY, nearest);

    // Clamp negative out-of-gamut values while preserving >1.0 EDR highlight headroom.
    return float4(max(rgb, float3(0.0f)), 1.0f);
}
