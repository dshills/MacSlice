import Foundation

/// Metal shading language source, compiled at runtime (keeps the package buildable with plain `swift build`).
enum ShaderSource {
    static let source = """
#include <metal_stdlib>
using namespace metal;

struct Frame {
    float4x4 viewProj;
    float4x4 view;
    float4 eye;         // xyz
    float4 viewport;    // w, h, 1/w, 1/h in pixels
    float4 keyDir;      // world space, towards the light
    float4 fillDir;
    float4 bgTop;
    float4 bgBottom;
    float4 bed;         // width, depth, circular, dark
    float4 misc;        // overhang sin threshold, overhang enabled, world units per pixel at w = 1, camera below bed
    float4 tp;          // colour mode, scalar min, scalar max, unused
    float4 bedColor;
    float4 gridColor;
    float4 selColor;    // rgb, outline radius in pixels
    float4 shadow;      // light dir xyz (towards light), opacity
    float4 brush;       // paint brush centre xyz (world), radius in mm
    float4 brushColor;  // rgb (linear), enabled
    float4 paintColors[4]; // support enforce, support block, seam enforce, seam block (linear rgb)
    float4 paintInfo;   // layer shown on top where both are painted (0 support, 1 seam)
    float4 featureTable[16]; // rgb (linear), visible
    float4 toolTable[16];    // rgb (linear) per filament slot
};

struct Obj {
    float4x4 model;
    float4x4 normalM;
    float4 color;
    float4 flags;       // selected, out of bounds, lit, alpha
    float4 extra;       // helper volume, brush cursor target, has paint buffer, unused
};

static inline float3 shade(float3 base, float3 N, float3 V, float3 keyDir, float3 fillDir, float specAmt) {
    float hemi = mix(0.26, 0.60, N.z * 0.5 + 0.5);
    float kd = max(dot(N, keyDir), 0.0);
    float fd = max(dot(N, fillDir), 0.0);
    float3 H = normalize(keyDir + V);
    float spec = pow(max(dot(N, H), 0.0), 42.0) * specAmt;
    float rim = pow(1.0 - max(dot(N, V), 0.0), 3.0) * 0.07;
    return base * (hemi + kd * 0.58 + fd * 0.20) + spec + rim * (0.5 + base);
}

static inline float hash21(float2 p) {
    return fract(sin(dot(p, float2(12.9898, 78.233))) * 43758.5453);
}

// ---------------------------------------------------------------- background

struct BgOut {
    float4 position [[position]];
    float2 uv;
};

vertex BgOut bg_vertex(uint vid [[vertex_id]]) {
    float2 p = float2((vid << 1) & 2, vid & 2);
    BgOut o;
    o.position = float4(p * 2.0 - 1.0, 1.0, 1.0);
    o.uv = p;
    return o;
}

fragment float4 bg_fragment(BgOut in [[stage_in]], constant Frame& F [[buffer(1)]]) {
    // Radial wash: bgTop at the centre of the view, bgBottom at its corners.
    float2 d = (in.uv - float2(0.5, 0.52)) * float2(1.0, 0.86);
    float t = smoothstep(0.05, 0.62, length(d));
    float3 c = mix(F.bgTop.rgb, F.bgBottom.rgb, t);
    c += (hash21(in.position.xy) - 0.5) / 255.0;
    return float4(c, 1.0);
}

// ---------------------------------------------------------------- bed

struct BedOut {
    float4 position [[position]];
    float2 world;
};

vertex BedOut bed_vertex(uint vid [[vertex_id]], constant Frame& F [[buffer(1)]]) {
    const float2 corners[6] = { float2(0,0), float2(1,0), float2(1,1), float2(0,0), float2(1,1), float2(0,1) };
    float margin = 12.0;
    float2 size = F.bed.xy;
    float2 p = corners[vid] * (size + 2.0 * margin) - margin;
    BedOut o;
    o.world = p;
    o.position = F.viewProj * float4(p, -0.03, 1.0);
    return o;
}

fragment float4 bed_fragment(BedOut in [[stage_in]], constant Frame& F [[buffer(1)]]) {
    float2 p = in.world;
    float2 size = F.bed.xy;
    float d;
    if (F.bed.z > 0.5) {
        d = length(p - size * 0.5) - size.x * 0.5;
    } else {
        float r = 5.0;
        float2 q = abs(p - size * 0.5) - size * 0.5 + r;
        d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
    }
    float aa = max(fwidth(d), 1e-4);
    float plate = 1.0 - smoothstep(-aa, aa, d);
    if (plate < 0.004) discard_fragment();

    float2 fw = max(fwidth(p), 1e-5);
    float fwm = max(fw.x, fw.y);
    float2 g10 = abs(fract(p / 10.0 - 0.5) - 0.5) * 10.0;
    float2 g50 = abs(fract(p / 50.0 - 0.5) - 0.5) * 50.0;
    float2 l10v = 1.0 - smoothstep(fw * 0.4, fw * 1.4, g10);
    float2 l50v = 1.0 - smoothstep(fw * 0.9, fw * 2.0, g50);
    float l10 = max(l10v.x, l10v.y) * saturate(1.0 - fwm / 2.2);
    float l50 = max(l50v.x, l50v.y) * saturate(1.0 - fwm / 11.0);
    float inside = 1.0 - smoothstep(-1.5 * aa, 0.0, d + 0.5);
    float grid = max(l10 * 0.36, l50 * 0.62) * inside;
    float border = 1.0 - smoothstep(aa * 0.8, aa * 2.2, abs(d + aa * 1.5));

    float3 base = F.bedColor.rgb;
    // soft sheen towards the centre of the plate
    float2 c = (p - size * 0.5) / max(size.x, size.y);
    base *= 1.0 + 0.06 * (1.0 - saturate(dot(c, c) * 3.0));
    float3 col = mix(base, F.gridColor.rgb, grid);
    col = mix(col, F.gridColor.rgb, border * 0.9);
    float alpha = plate * (F.misc.w > 0.5 ? 0.45 : 1.0);
    return float4(col, alpha);
}

// ---------------------------------------------------------------- meshes

struct MeshIn {
    float3 position [[attribute(0)]];
    float4 normal [[attribute(1)]];
    float4 faceNormal [[attribute(2)]];
};

struct MeshOut {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float3 faceNormal;
    float paint [[flat]];
};

vertex MeshOut mesh_vertex(MeshIn in [[stage_in]],
                           uint vid [[vertex_id]],
                           constant Frame& F [[buffer(1)]],
                           constant Obj& O [[buffer(2)]],
                           const device uchar* paint [[buffer(4)]]) {
    MeshOut o;
    // one byte per triangle: support mark in bits 0-1, seam mark in bits 4-5
    o.paint = O.extra.z > 0.5 ? float(paint[vid / 3]) : 0.0;
    float4 wp = O.model * float4(in.position, 1.0);
    o.world = wp.xyz;
    o.position = F.viewProj * wp;
    o.normal = (O.normalM * float4(in.normal.xyz, 0.0)).xyz;
    o.faceNormal = (O.normalM * float4(in.faceNormal.xyz, 0.0)).xyz;
    return o;
}

fragment float4 mesh_fragment(MeshOut in [[stage_in]],
                              bool front [[front_facing]],
                              constant Frame& F [[buffer(1)]],
                              constant Obj& O [[buffer(2)]]) {
    float nl = length(in.normal);
    float3 N = nl > 1e-6 ? in.normal / nl : float3(0, 0, 1);
    float gl = length(in.faceNormal);
    float3 Ng = gl > 1e-6 ? in.faceNormal / gl : N;
    float3 V = normalize(F.eye.xyz - in.world);
    float3 base = O.color.rgb;

    if (O.extra.x > 0.5) {
        // helper volume: translucent, two-sided, edges read stronger than faces
        if (!front) N = -N;
        float3 hc = shade(base, N, V, F.keyDir.xyz, F.fillDir.xyz, 0.10);
        float fres = pow(1.0 - saturate(dot(N, V)), 2.0);
        float a = O.flags.w * (front ? 1.0 : 0.55);
        a = mix(a, min(1.0, a * 2.6 + 0.12), fres);
        if (O.flags.x > 0.5) hc = hc * 1.08 + F.selColor.rgb * (0.08 + 0.30 * fres);
        return float4(hc, a);
    }

    float3 warn = float3(0.0);
    float warnAmt = 0.0;
    if (F.misc.y > 0.5 && in.world.z > 0.08) {
        float thr = F.misc.x;
        warnAmt = smoothstep(thr - 0.015, thr + 0.04, -Ng.z);
        warn = mix(float3(1.0, 0.42, 0.05), float3(0.95, 0.08, 0.05), saturate((-Ng.z - thr) / max(1.0 - thr, 0.05)));
        base = mix(base, warn, warnAmt * 0.88);
    }
    if (O.flags.y > 0.5) {
        float sv = fract((in.position.x + in.position.y) / 16.0);
        float stripes = smoothstep(0.42, 0.5, sv) - smoothstep(0.92, 1.0, sv);
        base = mix(float3(0.78, 0.05, 0.04), float3(0.95, 0.30, 0.22), stripes);
    }
    float3 tint = float3(0.0);
    float tintAmt = 0.0;
    int pbits = int(in.paint + 0.5);
    if (pbits != 0) {
        int sup = pbits & 3;
        int seam = (pbits >> 4) & 3;
        bool seamFirst = F.paintInfo.x > 0.5;
        int idx = -1;
        if (seam != 0 && (seamFirst || sup == 0)) idx = 1 + min(seam, 2);
        else if (sup != 0) idx = min(sup, 2) - 1;
        if (idx >= 0) {
            tint = F.paintColors[idx].rgb;
            tintAmt = 1.0;
            base = mix(base, tint, 0.90);
            warnAmt = 0.0;
        }
    }
    if (!front) {
        N = -N;
        base = base * 0.35 + float3(0.05, 0.01, 0.01);
    }
    float3 col = shade(base, N, V, F.keyDir.xyz, F.fillDir.xyz, 0.16);
    // keep overhang warnings readable on faces that point away from the lights
    col = mix(col, max(col, warn * 0.72), warnAmt * (front ? 1.0 : 0.0));
    // painted faces stay readable where they point away from the lights
    col = mix(col, max(col, tint * 0.62), tintAmt * (front ? 1.0 : 0.0));
    if (O.flags.x > 0.5) {
        float fres = pow(1.0 - max(dot(N, V), 0.0), 2.5);
        col = col * 1.08 + F.selColor.rgb * (0.05 + 0.30 * fres);
    }
    if (O.extra.y > 0.5 && F.brushColor.a > 0.5) {
        // brush cursor: a sphere around the hit point, drawn where it cuts the surface
        float d = distance(in.world, F.brush.xyz);
        float r = F.brush.w;
        float aa = max(fwidth(d), 1e-4);
        float inside = 1.0 - smoothstep(r - aa, r, d);
        float ring = 1.0 - smoothstep(aa * 0.9, aa * 2.4, abs(d - r));
        float halo = 1.0 - smoothstep(aa * 2.4, aa * 4.2, abs(d - r));
        col = mix(col, F.brushColor.rgb, inside * 0.22);
        col = mix(col, float3(0.02), halo * 0.55);
        col = mix(col, mix(F.brushColor.rgb, float3(1.0), 0.72), ring);
    }
    return float4(col, 1.0);
}

fragment float4 mask_fragment(MeshOut in [[stage_in]]) {
    return float4(1.0);
}

fragment float4 helper_mask_fragment(MeshOut in [[stage_in]], constant Obj& O [[buffer(2)]]) {
    return float4(O.color.rgb, 1.0);
}

struct ShadowOut {
    float4 position [[position]];
    float height;
};

vertex ShadowOut shadow_vertex(MeshIn in [[stage_in]],
                               constant Frame& F [[buffer(1)]],
                               constant Obj& O [[buffer(2)]]) {
    float4 wp = O.model * float4(in.position, 1.0);
    float3 L = F.shadow.xyz;
    float h = max(wp.z, 0.0);
    float2 xy = wp.xy - L.xy * (h / max(L.z, 0.05));
    ShadowOut o;
    o.height = wp.z;
    o.position = F.viewProj * float4(xy, 0.0, 1.0);
    return o;
}

fragment float4 shadow_fragment(ShadowOut in [[stage_in]], constant Frame& F [[buffer(1)]]) {
    return float4(0.0, 0.0, 0.0, F.shadow.w);
}

// ---------------------------------------------------------------- coloured geometry (lines, axes, nozzle)

struct ColorIn {
    float3 position [[attribute(0)]];
    float4 color [[attribute(1)]];
};

struct ColorOut {
    float4 position [[position]];
    float3 world;
    float4 color;
};

vertex ColorOut color_vertex(ColorIn in [[stage_in]],
                             constant Frame& F [[buffer(1)]],
                             constant Obj& O [[buffer(2)]]) {
    ColorOut o;
    float4 wp = O.model * float4(in.position, 1.0);
    o.world = wp.xyz;
    o.position = F.viewProj * wp;
    o.color = in.color * O.color;
    return o;
}

fragment float4 color_fragment(ColorOut in [[stage_in]],
                               constant Frame& F [[buffer(1)]],
                               constant Obj& O [[buffer(2)]]) {
    float3 col = in.color.rgb;
    if (O.flags.z > 0.5) {
        float3 V = normalize(F.eye.xyz - in.world);
        float3 N = normalize(cross(dfdx(in.world), dfdy(in.world)));
        if (dot(N, V) < 0.0) N = -N;
        col = shade(col, N, V, F.keyDir.xyz, F.fillDir.xyz, 0.12);
    }
    return float4(col, in.color.a * O.flags.w);
}

// ---------------------------------------------------------------- tool paths (instanced prisms)

struct TVert {
    float4 p;   // side (-1…1), up (-1…1), along (0 / 1), cap (-1 start, 0 side, +1 end)
};

struct Inst {
    float4 a;   // start xyz, width
    float4 b;   // end xyz, height
    float4 c;   // speed, flow, fan, feature + 32 * tool
};

struct TPOut {
    float4 position [[position]];
    float3 world;
    float3 normal;
    float3 color [[flat]];
};

static inline float3 gradient(float t) {
    const float3 stops[5] = {
        float3(0.10, 0.25, 0.85), float3(0.05, 0.70, 0.90), float3(0.20, 0.80, 0.35),
        float3(0.98, 0.85, 0.20), float3(0.90, 0.20, 0.15)
    };
    float x = saturate(t) * 4.0;
    int i = min(int(x), 3);
    float3 c = mix(stops[i], stops[i + 1], x - float(i));
    // sRGB → linear (approximation is fine for a legend match within a few percent)
    return pow(c, float3(2.2));
}

vertex TPOut tp_vertex(uint vid [[vertex_id]],
                       uint iid [[instance_id]],
                       const device TVert* tv [[buffer(0)]],
                       constant Frame& F [[buffer(1)]],
                       const device Inst* insts [[buffer(3)]]) {
    Inst I = insts[iid];
    TVert v = tv[vid];
    int fpack = int(I.c.w + 0.5);           // feature in bits 0-4, tool above
    int feat = clamp(fpack & 31, 0, 15);
    int tool = clamp(fpack >> 5, 0, 15);
    float4 entry = F.featureTable[feat];
    TPOut o;
    if (entry.a < 0.5) {
        o.position = float4(0.0, 0.0, 2.0, 1.0);
        o.world = float3(0.0);
        o.normal = float3(0.0, 0.0, 1.0);
        o.color = float3(0.0);
        return o;
    }
    bool travel = (feat == 11);
    float3 s = I.a.xyz;
    float3 e = I.b.xyz;
    float w = I.a.w;
    float h = I.b.w;
    float3 d = e - s;
    float len = length(d);
    float3 t = len > 1e-6 ? d / len : float3(1.0, 0.0, 0.0);
    float3 side = cross(t, float3(0.0, 0.0, 1.0));
    float sl = length(side);
    side = sl > 1e-4 ? side / sl : float3(1.0, 0.0, 0.0);
    float3 up = cross(side, t);
    float hw = w * 0.5;
    float hh = h * 0.5;
    float zoff = -hh;
    float ext = min(w * 0.22, len * 0.5 + 0.02);
    float3 c = mix(s, e, v.p.z);
    if (travel) {
        float4 cp = F.viewProj * float4(c, 1.0);
        float r = max(0.03, cp.w * F.misc.z * 0.65);
        hw = r;
        hh = r;
        zoff = 0.0;
        ext = 0.0;
    }
    c += t * (ext * (v.p.z * 2.0 - 1.0));
    float3 pos = c + side * (v.p.x * hw) + up * (v.p.y * hh) + float3(0.0, 0.0, zoff);
    float3 n = (v.p.w != 0.0) ? t * v.p.w : normalize(side * v.p.x + up * v.p.y);

    float3 col = entry.rgb;
    int mode = int(F.tp.x + 0.5);
    if (mode == 6) {
        if (!travel) col = F.toolTable[tool].rgb;
    } else if (mode != 0 && !travel) {
        float sv = I.c.x;
        if (mode == 2) sv = h;
        else if (mode == 3) sv = w;
        else if (mode == 4) sv = I.c.z;
        else if (mode == 5) sv = I.c.y;
        float range = max(F.tp.z - F.tp.y, 1e-5);
        col = gradient((sv - F.tp.y) / range);
    }
    o.world = pos;
    o.position = F.viewProj * float4(pos, 1.0);
    o.normal = n;
    o.color = col;
    return o;
}

fragment float4 tp_fragment(TPOut in [[stage_in]], constant Frame& F [[buffer(1)]]) {
    float3 N = normalize(in.normal);
    float3 V = normalize(F.eye.xyz - in.world);
    float hemi = mix(0.30, 0.62, N.z * 0.5 + 0.5);
    float kd = max(dot(N, F.keyDir.xyz), 0.0);
    float fd = max(dot(N, F.fillDir.xyz), 0.0);
    float3 H = normalize(F.keyDir.xyz + V);
    float spec = pow(max(dot(N, H), 0.0), 24.0) * 0.10;
    float3 col = in.color * (hemi + kd * 0.52 + fd * 0.18) + spec;
    return float4(col, 1.0);
}

// ---------------------------------------------------------------- selection outline

fragment float4 outline_fragment(BgOut in [[stage_in]],
                                 constant Frame& F [[buffer(1)]],
                                 texture2d<float> mask [[texture(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
    float c = mask.sample(smp, uv).r;
    float r = F.selColor.w;
    float2 px = F.viewport.zw;
    float m = 0.0;
    float acc = 0.0;
    for (int i = 0; i < 16; i++) {
        float a = float(i) * 0.39269908;
        float2 dir = float2(cos(a), sin(a));
        float s1 = mask.sample(smp, uv + dir * px * r).r;
        float s2 = mask.sample(smp, uv + dir * px * r * 0.5).r;
        m = max(m, max(s1, s2));
        acc += s1 + s2;
    }
    float soft = acc / 32.0;
    float outline = saturate(max(m, soft * 2.0)) * (1.0 - c);
    if (outline < 0.01) discard_fragment();
    return float4(F.selColor.rgb, outline);
}

// Thin outline around helper volumes, in each volume's own colour (drawn over everything so volumes
// buried inside a model can still be found).
fragment float4 helper_outline_fragment(BgOut in [[stage_in]],
                                        constant Frame& F [[buffer(1)]],
                                        texture2d<float> mask [[texture(0)]]) {
    constexpr sampler smp(filter::linear, address::clamp_to_edge);
    float2 uv = float2(in.uv.x, 1.0 - in.uv.y);
    float c = mask.sample(smp, uv).a;
    float r = max(1.0, F.selColor.w * 0.62);
    float2 px = F.viewport.zw;
    float m = 0.0;
    float4 acc = float4(0.0);
    for (int i = 0; i < 12; i++) {
        float a = float(i) * 0.52359878;
        float2 dir = float2(cos(a), sin(a));
        float4 s1 = mask.sample(smp, uv + dir * px * r);
        float4 s2 = mask.sample(smp, uv + dir * px * r * 0.5);
        m = max(m, max(s1.a, s2.a));
        acc += s1 + s2;
    }
    float outline = saturate(m) * (1.0 - c);
    if (outline < 0.01 || acc.a < 1e-4) discard_fragment();
    float3 col = acc.rgb / acc.a;
    return float4(col, outline * 0.95);
}
"""
}
