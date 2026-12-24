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

// The tint and color.Transform: images with an embedded profile other than
// sRGB. The curve has a buffer of its own because of Vulkan, see quad.hlsl.
struct ColorUniforms {
    float4 tint;
    float4 rows[3];   // linear source RGB -> linear sRGB, by output channel
};
struct CurveUniforms {
    float4 lut[256];  // source tone curve decoded at each 8-bit level
};

// Decodes the source curve, converts to sRGB primaries, clips to the sRGB
// gamut and encodes sRGB, which the swapchain is tagged with. Filtered
// samples fall between levels, so the curve is interpolated.
fragment float4 fs_color(VOut in [[stage_in]],
                         constant ColorUniforms &cm [[buffer(0)]],
                         constant CurveUniforms &curve [[buffer(1)]],
                         texture2d<float> tex [[texture(0)]],
                         sampler smp [[sampler(0)]]) {
    float4 c = tex.sample(smp, in.uv);
    float3 x = saturate(c.rgb) * 255.0;
    int3 i = int3(min(floor(x), 254.0));
    float3 f = x - float3(i);
    float3 lin = float3(mix(curve.lut[i.r].r, curve.lut[i.r + 1].r, f.r),
                        mix(curve.lut[i.g].g, curve.lut[i.g + 1].g, f.g),
                        mix(curve.lut[i.b].b, curve.lut[i.b + 1].b, f.b));
    float3 o = saturate(float3(dot(cm.rows[0].xyz, lin), dot(cm.rows[1].xyz, lin), dot(cm.rows[2].xyz, lin)));
    float3 e = select(1.055 * pow(o, 1.0 / 2.4) - 0.055, 12.92 * o, o <= 0.0031308);
    return float4(e, c.a) * cm.tint;
}

// Interface shapes: a rectangle with rounded corners, filled or as a border,
// with edges smoothed over one pixel. Drawn with uv 0..1 across the quad.
struct RoundUniforms {
    float4 color;
    float4 size;   // width, height in pixels
    float4 radii;  // top left, top right, bottom right, bottom left
    float4 border; // left, top, right, bottom widths; all 0 fills
};

// Signed distance from p to a box of half size h centered at 0, with corner
// radius r, in pixels. Negative inside.
static float round_box(float2 p, float2 h, float r) {
    float2 q = abs(p) - h + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static float corner(float2 p, float4 radii) {
    return p.x < 0.0 ? (p.y < 0.0 ? radii.x : radii.w) : (p.y < 0.0 ? radii.y : radii.z);
}

fragment float4 fs_round(VOut in [[stage_in]], constant RoundUniforms &u [[buffer(0)]]) {
    float2 size = u.size.xy;
    float2 p = in.uv * size;
    float2 c = p - size * 0.5;
    float r = min(corner(c, u.radii), min(size.x, size.y) * 0.5);
    float a = saturate(0.5 - round_box(c, size * 0.5, r));
    if (any(u.border != 0.0)) {
        float2 lo = u.border.xy;
        float2 hi = size - u.border.zw;
        float2 ic = p - (lo + hi) * 0.5;
        float2 ih = max((hi - lo) * 0.5, 0.0);
        float ir = max(r - max(max(u.border.x, u.border.y), max(u.border.z, u.border.w)), 0.0);
        a *= saturate(0.5 + round_box(ic, ih, min(ir, min(ih.x, ih.y))));
    }
    return float4(u.color.rgb, u.color.a * a);
}
