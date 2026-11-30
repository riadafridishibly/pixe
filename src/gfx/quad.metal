#include <metal_stdlib>
using namespace metal;

// One textured rectangle per draw, generated from the vertex id (4-vertex
// triangle strip, no vertex buffer). `rect` is center x/y and half extents in
// NDC; `uv` is the texture region as u0, v0, u1, v1.
struct QuadUniforms {
    float4 rect;
    float4 uv;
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
    o.uv = mix(u.uv.xy, u.uv.zw, c);
    return o;
}

// Images use tint (1, 1, 1, opacity); text uses a white atlas and the text color.
fragment float4 fs_main(VOut in [[stage_in]],
                        constant float4 &tint [[buffer(0)]],
                        texture2d<float> tex [[texture(0)]],
                        sampler smp [[sampler(0)]]) {
    return tex.sample(smp, in.uv) * tint;
}
