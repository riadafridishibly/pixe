#include <metal_stdlib>
using namespace metal;

// One textured rectangle per draw, generated from the vertex id (4-vertex
// triangle strip, no vertex buffer). `rect` is center x/y and half extents in NDC.
struct QuadUniforms {
    float4 rect;
};

struct VOut {
    float4 pos [[position]];
    float2 uv;
};

vertex VOut vs_main(uint vid [[vertex_id]], constant QuadUniforms &u [[buffer(0)]]) {
    float2 c = float2(vid & 1, vid >> 1);
    VOut o;
    o.pos = float4(u.rect.x + u.rect.z * (2.0 * c.x - 1.0),
                   u.rect.y + u.rect.w * (1.0 - 2.0 * c.y),
                   0.0, 1.0);
    o.uv = c;
    return o;
}

fragment float4 fs_main(VOut in [[stage_in]],
                        constant float &opacity [[buffer(0)]],
                        texture2d<float> tex [[texture(0)]],
                        sampler smp [[sampler(0)]]) {
    float4 c = tex.sample(smp, in.uv);
    return float4(c.rgb, c.a * opacity);
}
