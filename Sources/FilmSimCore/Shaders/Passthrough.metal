#include <metal_stdlib>
using namespace metal;

struct ExposureParams {
    float gain;
};

kernel void exposure_passthrough(
    texture2d<float, access::read> inTex [[texture(0)]],
    texture2d<float, access::write> outTex [[texture(1)]],
    constant ExposureParams &params [[buffer(0)]],
    uint2 gid [[thread_position_in_grid]]
) {
    if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
        return;
    }

    float4 px = inTex.read(gid);
    float3 exposed = max(px.rgb * params.gain, float3(0.0f));
    outTex.write(float4(exposed, 1.0f), gid);
}
