#include <metal_stdlib>
using namespace metal;

struct VeloImageUniforms {
    float2 viewportSize;
    float2 imageSize;
    float2 panOffset;
    float  zoom;
    float  exposureEV;
    float  gamma;
    uint   showCheckerboard;
    float  checkerScale;
    float  edrHeadroom;
};

struct VeloImageVertexOut {
    float4 position [[position]];
    float2 texCoord;
    float2 pixelCoord;
};

vertex VeloImageVertexOut veloImageVertex(
    uint vertexID [[vertex_id]],
    constant VeloImageUniforms &u [[buffer(0)]]
) {
    // Triangle strip quad: (-1,-1), (1,-1), (-1,1), (1,1)
    constexpr float2 kPos[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    constexpr float2 kUV[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    float2 vp = max(u.viewportSize, float2(1.0));
    float2 img = max(u.imageSize, float2(1.0));

    float fitScale = min(vp.x / img.x, vp.y / img.y);
    float2 scaledPx = img * fitScale * max(u.zoom, 0.05);
    float2 ndcScale = scaledPx / vp;
    float2 ndcOffset = (u.panOffset * 2.0) / vp;

    float2 p = kPos[vertexID] * ndcScale + float2(ndcOffset.x, -ndcOffset.y);

    VeloImageVertexOut out;
    out.position = float4(p, 0.0, 1.0);
    out.texCoord = kUV[vertexID];
    out.pixelCoord = kUV[vertexID] * img;
    return out;
}

fragment half4 veloImageFragment(
    VeloImageVertexOut in [[stage_in]],
    texture2d<float, access::sample> imageTex [[texture(0)]],
    constant VeloImageUniforms &u [[buffer(0)]]
) {
    constexpr sampler nearestOrLinear(
        coord::normalized,
        address::clamp_to_edge,
        filter::linear
    );
    constexpr sampler pixelCrisp(
        coord::normalized,
        address::clamp_to_edge,
        filter::nearest
    );

    float4 texel = (u.zoom >= 2.0)
        ? imageTex.sample(pixelCrisp, in.texCoord)
        : imageTex.sample(nearestOrLinear, in.texCoord);

    float exposureScale = exp2(u.exposureEV);
    float3 rgb = texel.rgb * exposureScale;

    float invGamma = 1.0 / max(u.gamma, 0.1);
    rgb = sign(rgb) * pow(max(abs(rgb), float3(0.0)), float3(invGamma));

    // Clamp to display EDR headroom while keeping HDR luminance above 1.0 intact
    float maxHeadroom = max(u.edrHeadroom, 1.0);
    rgb = min(rgb, float3(maxHeadroom));

    float alpha = clamp(texel.a, 0.0, 1.0);
    if (u.showCheckerboard != 0u && alpha < 0.999) {
        float2 cell = floor(in.position.xy / max(u.checkerScale, 4.0));
        float parity = fmod(cell.x + cell.y, 2.0);
        float3 checker = mix(float3(0.16), float3(0.24), parity);
        rgb = mix(checker, rgb, alpha);
        alpha = 1.0;
    }

    return half4(half3(rgb), half(alpha));
}

/* =========================================================================
 * Thumbnail Atlas Quad Renderer
 * ========================================================================= */

struct VeloAtlasInstance {
    float4 dstRectNDC; // x, y, w, h in NDC (-1..1)
    float4 uvRect;     // u, v, uw, vh in normalized atlas coords
    float  cornerRadiusPx;
    float  opacity;
    float2 quadSizePx;
};

struct VeloAtlasVertexOut {
    float4 position [[position]];
    float2 texCoord;
    float2 localUV;
    float  opacity;
    float  cornerRadiusPx;
    float2 quadSizePx;
};

vertex VeloAtlasVertexOut veloAtlasVertex(
    uint vertexID [[vertex_id]],
    uint instanceID [[instance_id]],
    constant VeloAtlasInstance *instances [[buffer(0)]]
) {
    constexpr float2 kUnit[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };

    VeloAtlasInstance inst = instances[instanceID];
    float2 unit = kUnit[vertexID];

    float2 ndcPos = inst.dstRectNDC.xy + unit * inst.dstRectNDC.zw;
    float2 uv = inst.uvRect.xy + float2(unit.x, 1.0 - unit.y) * inst.uvRect.zw;

    VeloAtlasVertexOut out;
    out.position = float4(ndcPos, 0.0, 1.0);
    out.texCoord = uv;
    out.localUV = unit;
    out.opacity = inst.opacity;
    out.cornerRadiusPx = inst.cornerRadiusPx;
    out.quadSizePx = inst.quadSizePx;
    return out;
}

fragment half4 veloAtlasFragment(
    VeloAtlasVertexOut in [[stage_in]],
    texture2d<float, access::sample> atlasTex [[texture(0)]]
) {
    constexpr sampler s(coord::normalized, address::clamp_to_edge, filter::linear);
    float4 c = atlasTex.sample(s, in.texCoord);

    float2 halfSize = max(in.quadSizePx * 0.5, float2(1.0));
    float2 p = (in.localUV - 0.5) * in.quadSizePx;
    float r = min(in.cornerRadiusPx, min(halfSize.x, halfSize.y));
    float2 q = abs(p) - (halfSize - r);
    float dist = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - r;
    float edgeAlpha = 1.0 - smoothstep(-0.75, 0.75, dist);

    return half4(half3(c.rgb), half(c.a * in.opacity * edgeAlpha));
}
