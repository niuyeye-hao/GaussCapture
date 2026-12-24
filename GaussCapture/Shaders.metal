#include <metal_stdlib>
using namespace metal;

// 必须与 Swift 侧 Splat 结构体布局一致：48 字节
struct SplatGPU {
    float3 position;   // offset 0
    float  radius;     // offset 16
    float4 color;      // offset 32
};

struct Uniforms {
    float4x4 viewProj;     // offset 0
    float2   viewportSize; // offset 64（像素）
    float    focalPx;      // offset 72
    float    splatScale;   // offset 76
};

struct VOut {
    float4 position [[position]];
    float2 uv;
    float4 color;
};

constant float2 kCorners[4] = {
    float2(-1.0, -1.0),
    float2( 1.0, -1.0),
    float2(-1.0,  1.0),
    float2( 1.0,  1.0)
};

vertex VOut splatVertex(uint vid [[vertex_id]],
                        uint iid [[instance_id]],
                        constant Uniforms &u [[buffer(0)]],
                        const device SplatGPU *splats [[buffer(1)]])
{
    VOut out;
    SplatGPU s = splats[iid];
    float4 clip = u.viewProj * float4(s.position, 1.0);

    if (clip.w <= 0.05) {
        out.position = float4(2.0, 2.0, 2.0, 1.0); // 移到裁剪空间外
        out.uv = float2(0.0);
        out.color = float4(0.0);
        return out;
    }

    float3 ndc = clip.xyz / clip.w;
    float radiusPx = max(u.focalPx * s.radius / clip.w, 1.2) * u.splatScale;
    float2 corner = kCorners[vid];
    float2 offset = corner * radiusPx * 2.0 / u.viewportSize;

    out.position = float4(ndc.xy + offset, ndc.z, 1.0);
    out.uv = corner;
    out.color = s.color;
    return out;
}

fragment float4 splatFragment(VOut in [[stage_in]])
{
    float d2 = dot(in.uv, in.uv);
    if (d2 > 1.0) {
        discard_fragment();
    }
    // 高斯衰减核
    float a = exp(-4.0 * d2) * in.color.a;
    // 预乘 alpha 输出
    return float4(in.color.rgb * a, a);
}
