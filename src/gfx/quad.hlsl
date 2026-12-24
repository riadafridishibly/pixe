// quad.metal for Vulkan: the same shaders and uniforms, so change both
// together. build.sh compiles each entry point to SPIR-V with glslc. The
// spaces are the ones SDL_GPU asks for, and also fit DXIL (D3D12).

struct VOut {
    float4 pos : SV_Position;
    float2 uv : TEXCOORD0;
};

cbuffer Quad : register(b0, space1) {
    float4 rect;
    float4 uv0_x; // uv0.xy, uv_x.xy
    float4 uv_y;  // uv_y.xy, unused
};

VOut vs_main(uint vid : SV_VertexID) {
    float2 c = float2(vid & 1, vid >> 1);
    VOut o;
    o.pos = float4(rect.x + rect.z * (2.0 * c.x - 1.0),
                   rect.y + rect.w * (1.0 - 2.0 * c.y),
                   0.0, 1.0);
    o.uv = uv0_x.xy + c.x * uv0_x.zw + c.y * uv_y.xy;
    return o;
}

Texture2D<float4> tex : register(t0, space2);
SamplerState smp : register(s0, space2);

cbuffer Tint : register(b0, space3) {
    float4 tint;
};

float4 fs_main(VOut i) : SV_Target0 {
    return tex.Sample(smp, i.uv) * tint;
}

// SDL_GPU binds only 4096 bytes of a uniform buffer in Vulkan, which lut
// fills, so rows goes with the tint.
cbuffer Color : register(b0, space3) {
    float4 color_tint;
    float4 rows[3];
};

cbuffer Curve : register(b1, space3) {
    float4 lut[256];
};

float encode(float o) {
    return o <= 0.0031308 ? 12.92 * o : 1.055 * pow(o, 1.0 / 2.4) - 0.055;
}

float4 fs_color(VOut i) : SV_Target0 {
    float4 c = tex.Sample(smp, i.uv);
    float3 x = saturate(c.rgb) * 255.0;
    int3 n = int3(min(floor(x), 254.0));
    float3 f = x - float3(n);
    float3 lin = float3(lerp(lut[n.r].r, lut[n.r + 1].r, f.r),
                        lerp(lut[n.g].g, lut[n.g + 1].g, f.g),
                        lerp(lut[n.b].b, lut[n.b + 1].b, f.b));
    float3 o = saturate(float3(dot(rows[0].xyz, lin), dot(rows[1].xyz, lin), dot(rows[2].xyz, lin)));
    return float4(encode(o.r), encode(o.g), encode(o.b), c.a) * color_tint;
}

cbuffer Round : register(b0, space3) {
    float4 color;
    float4 size;   // width, height in pixels
    float4 radii;  // top left, top right, bottom right, bottom left
    float4 border; // left, top, right, bottom widths; all 0 fills
};

float round_box(float2 p, float2 h, float r) {
    float2 q = abs(p) - h + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

float corner(float2 p, float4 r) {
    return p.x < 0.0 ? (p.y < 0.0 ? r.x : r.w) : (p.y < 0.0 ? r.y : r.z);
}

float4 fs_round(VOut i) : SV_Target0 {
    float2 p = i.uv * size.xy;
    float2 c = p - size.xy * 0.5;
    float r = min(corner(c, radii), min(size.x, size.y) * 0.5);
    float a = saturate(0.5 - round_box(c, size.xy * 0.5, r));
    if (any(border != 0.0)) {
        float2 lo = border.xy;
        float2 hi = size.xy - border.zw;
        float2 ic = p - (lo + hi) * 0.5;
        float2 ih = max((hi - lo) * 0.5, 0.0);
        float ir = max(r - max(max(border.x, border.y), max(border.z, border.w)), 0.0);
        a *= saturate(0.5 + round_box(ic, ih, min(ir, min(ih.x, ih.y))));
    }
    return float4(color.rgb, color.a * a);
}
