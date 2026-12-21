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
    uint nearestFilter;  // 0 = bilinear, 1 = nearest (crisp pixels / microscope)
    uint hasBefore;      // 1 if beforeTex is bound and valid
    // Picture position (0..1 over the displayed image) -> texture position: uvOrigin + x * uvDx + y * uvDy.
    // Identity (0, (1,0), (0,1)) shows the whole texture; a crop or tilt puts its box here.
    float2 uvOrigin;
    float2 uvDx;
    float2 uvDy;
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

    float2 centered = (in.uv - 0.5f) / (fitScale * max(u.zoom, 0.1f));
    float2 imgUV = centered + 0.5f - u.pan;

    if (imgUV.x < 0.0f || imgUV.x > 1.0f || imgUV.y < 0.0f || imgUV.y > 1.0f) {
        return bg;
    }

    // Picture position to texture position. Positions the mapping puts outside the texture (the crop box can overhang
    // the photo while it is being edited) show the background.
    float2 texUV = u.uvOrigin + imgUV.x * u.uvDx + imgUV.y * u.uvDy;
    const float texEps = 1e-5f;
    if (texUV.x < -texEps || texUV.x > 1.0f + texEps || texUV.y < -texEps || texUV.y > 1.0f + texEps) {
        return bg;
    }

    constexpr sampler linSamp(coord::normalized, address::clamp_to_edge, filter::linear);
    constexpr sampler nearSamp(coord::normalized, address::clamp_to_edge, filter::nearest);

    bool useBefore = (u.hasBefore != 0) &&
        ((u.compareMode == 1) || (u.compareMode == 2 && in.uv.x < u.splitX));

    // Crisp 1.5px split divider line in split compare mode.
    if (u.compareMode == 2 && u.hasBefore != 0) {
        float pxDist = fabs((in.uv.x - u.splitX) * vpW);
        if (pxDist < 1.25f) {
            return float4(0.85f, 0.72f, 0.48f, 1.0f);
        }
    }

    float3 rgb;
    if (useBefore) {
        float4 s = (u.nearestFilter != 0)
            ? beforeTex.sample(nearSamp, texUV)
            : beforeTex.sample(linSamp, texUV);
        rgb = s.rgb * u.beforeGain;
    } else {
        float4 s = (u.nearestFilter != 0)
            ? afterTex.sample(nearSamp, texUV)
            : afterTex.sample(linSamp, texUV);
        rgb = s.rgb;
    }

    // Clamp negative out-of-gamut values while preserving >1.0 EDR highlight headroom.
    return float4(max(rgb, float3(0.0f)), 1.0f);
}
