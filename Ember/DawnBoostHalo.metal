#include <metal_stdlib>
using namespace metal;

/// 16-byte aligned uniform block matching Swift `DawnBoostHaloUniforms` (48 bytes, zero padding).
/// Static geometry only — no time-varying breathing clock.
struct DawnBoostHaloUniforms {
    /// (emissionR, emissionG, emissionB, opacity) in extended linear Display P3 (>1.0 for EDR)
    float4 emissionAndOpacity;
    /// (viewportWidthPts, viewportHeightPts, haloThicknessPts, menuBarInsetPts)
    float4 geometry;
    /// (notchInsetPts, notchWidthPts, notchCenterXPts, skyBias)
    float4 notchAndSky;
};

static_assert(sizeof(DawnBoostHaloUniforms) == 48, "DawnBoostHaloUniforms must match 48-byte Swift ABI");

struct DawnBoostVertexOut {
    float4 position [[position]];
};

/// Fullscreen triangle covering NDC [-1, 1]^2 with zero vertex buffer overhead.
vertex DawnBoostVertexOut dawnBoostHaloVertex(uint vid [[vertex_id]]) {
    DawnBoostVertexOut out;
    float2 pos;
    pos.x = (vid == 1) ? 3.0f : -1.0f;
    pos.y = (vid == 2) ? 3.0f : -1.0f;
    out.position = float4(pos, 0.0f, 1.0f);
    return out;
}

fragment float4 dawnBoostHaloFragment(
    DawnBoostVertexOut in [[stage_in]],
    constant DawnBoostHaloUniforms &u [[buffer(0)]]
) {
    float opacity = clamp(u.emissionAndOpacity.w, 0.0f, 1.0f);
    float3 emission = max(u.emissionAndOpacity.xyz, 0.0f);
    if (opacity <= 0.0f || max(emission.r, max(emission.g, emission.b)) <= 0.0f) {
        return float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    // 1x point-resolution framebuffer: in.position.xy is directly in top-left screen points.
    float2 p = in.position.xy;
    float width = max(u.geometry.x, 1.0f);
    float height = max(u.geometry.y, 1.0f);
    float thickness = max(u.geometry.z, 4.0f);
    float menuBarInset = max(0.0f, u.geometry.w);
    float skyBias = clamp(u.notchAndSky.w, 0.0f, 1.0f);

    // The halo sits above the menu bar window. Any light in there, from the sides too, washes out the text.
    if (p.y < menuBarInset) {
        return float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    // Start below the menu bar, and sculpt the top contour cleanly around a MacBook display notch when present.
    float notchInset = max(0.0f, u.notchAndSky.x);
    float notchWidth = max(0.0f, u.notchAndSky.y);
    float notchCenterX = u.notchAndSky.z;

    float topSurfaceY = menuBarInset;
    if (notchInset > 0.5f && notchWidth > 1.0f) {
        float halfNotch = 0.5f * notchWidth;
        float shoulder = clamp(notchInset * 0.55f, 8.0f, 22.0f);
        float dx = abs(p.x - notchCenterX);
        float innerEdge = max(0.0f, halfNotch - 3.0f);
        float outerEdge = innerEdge + max(shoulder, 1.0f);
        float notchMask = 1.0f - smoothstep(innerEdge, outerEdge, dx);
        topSurfaceY = max(menuBarInset, notchInset * notchMask);
    }

    // Sky-biased peripheral reach: deeper & stronger along the upper (skyward) visual field
    // to target inferior-retina ipRGCs while keeping the central work area bit-exact zero.
    float topThickness = thickness * (1.0f + 0.55f * skyBias);
    float sideThickness = thickness;
    float bottomThickness = thickness * (1.0f - 0.25f * skyBias);

    // Top edge falloff flowing seamlessly below the notch contour.
    float wTop = 0.0f;
    if (p.y >= topSurfaceY - 1.5f) {
        float dTop = max(0.0f, p.y - topSurfaceY);
        if (dTop < topThickness) {
            float uTop = clamp(1.0f - (dTop / topThickness), 0.0f, 1.0f);
            float notchEntry = (p.y < topSurfaceY) ? smoothstep(topSurfaceY - 1.5f, topSurfaceY, p.y) : 1.0f;
            wTop = smoothstep(0.0f, 1.0f, uTop) * notchEntry;
        }
    }

    // Side edges taper smoothly from skyward intensity at the top toward gentler lower bezels.
    float verticalT = clamp(p.y / height, 0.0f, 1.0f);
    float sideSkyScale = mix(1.0f, 0.78f, verticalT * skyBias);

    float wLeft = 0.0f;
    if (p.x < sideThickness) {
        float uLeft = clamp(1.0f - (p.x / sideThickness), 0.0f, 1.0f);
        wLeft = smoothstep(0.0f, 1.0f, uLeft) * sideSkyScale;
    }

    float wRight = 0.0f;
    float dRight = width - p.x;
    if (dRight < sideThickness) {
        float uRight = clamp(1.0f - (dRight / sideThickness), 0.0f, 1.0f);
        wRight = smoothstep(0.0f, 1.0f, uRight) * sideSkyScale;
    }

    // Bottom bezel remains gentle and slim so dock and lower text stay comfortable.
    float wBottom = 0.0f;
    float dBottom = height - p.y;
    if (dBottom < bottomThickness) {
        float uBottom = clamp(1.0f - (dBottom / bottomThickness), 0.0f, 1.0f);
        float bottomScale = mix(1.0f, 0.76f, skyBias);
        wBottom = smoothstep(0.0f, 1.0f, uBottom) * bottomScale;
    }

    // Soft union across all four perimeter bezels without hot-spotting corners.
    float w = 1.0f - (1.0f - wTop) * (1.0f - wLeft) * (1.0f - wRight) * (1.0f - wBottom);
    if (w <= 0.0f) {
        return float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    float intensityScale = w * opacity;
    float3 rgb = emission * intensityScale;
    float alpha = clamp(intensityScale * 0.72f, 0.0f, 1.0f);
    return float4(rgb, alpha);
}
