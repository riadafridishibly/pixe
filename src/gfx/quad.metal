#include <metal_stdlib>
using namespace metal;

// One textured rectangle per draw, generated from the vertex id (4-vertex
// triangle strip, no vertex buffer). `rect` is center x/y and half extents in
// NDC. The corner at c (0..1, from the top left) samples
// uv0 + c.x * uv_x + c.y * uv_y, which covers sub-rects as well as rotations
// and mirroring.
struct QuadUniforms {
    float4 rect;
    float4 uv0_x; // uv0.xy, uv_x.xy
    float4 uv_y;  // uv_y.xy, unused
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
    o.uv = u.uv0_x.xy + c.x * u.uv0_x.zw + c.y * u.uv_y.xy;
    return o;
}

// Images use tint (1, 1, 1, opacity); text uses a white atlas and the text color.
fragment float4 fs_main(VOut in [[stage_in]],
                        constant float4 &tint [[buffer(0)]],
                        texture2d<float> tex [[texture(0)]],
                        sampler smp [[sampler(0)]]) {
    return tex.sample(smp, in.uv) * tint;
}

// color.Transform: images with an embedded profile other than sRGB.
struct ColorUniforms {
    float4 rows[3];   // linear source RGB -> linear sRGB, by output channel
    float4 lut[256];  // source tone curve decoded at each 8-bit level
};

// Decodes the source curve, converts to sRGB primaries, clips to the sRGB
// gamut and encodes sRGB, which the swapchain is tagged with. Filtered
// samples fall between levels, so the curve is interpolated.
fragment float4 fs_color(VOut in [[stage_in]],
                         constant float4 &tint [[buffer(0)]],
                         constant ColorUniforms &cm [[buffer(1)]],
                         texture2d<float> tex [[texture(0)]],
                         sampler smp [[sampler(0)]]) {
    float4 c = tex.sample(smp, in.uv);
    float3 x = saturate(c.rgb) * 255.0;
    int3 i = int3(min(floor(x), 254.0));
    float3 f = x - float3(i);
    float3 lin = float3(mix(cm.lut[i.r].r, cm.lut[i.r + 1].r, f.r),
                        mix(cm.lut[i.g].g, cm.lut[i.g + 1].g, f.g),
                        mix(cm.lut[i.b].b, cm.lut[i.b + 1].b, f.b));
    float3 o = saturate(float3(dot(cm.rows[0].xyz, lin), dot(cm.rows[1].xyz, lin), dot(cm.rows[2].xyz, lin)));
    float3 e = select(1.055 * pow(o, 1.0 / 2.4) - 0.055, 12.92 * o, o <= 0.0031308);
    return float4(e, c.a) * tint;
}
