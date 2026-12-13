#include <metal_stdlib>
using namespace metal;

/// 16-byte aligned uniform block matching Swift `OpticalVeilUniforms` (192 bytes, zero padding).
struct OpticalVeilUniforms {
    /// (gainR, gainG, gainB, veilOpacity)
    float4 gainsAndOpacity;
    /// (viewportWidthPts, viewportHeightPts, viewportScale, featherPixels)
    float4 viewportAndFeather;
    /// (loupeCenterXPts, loupeCenterYPts, loupeRadiusPts, loupeStrength) in local AppKit points
    float4 loupe;
    /// (apertureCount, cornerRadiusPts, mode [0=multiplyBackdrop, 1=fallbackDimOnly], reserved)
    float4 config;
    /// Up to 8 rounded-rect apertures encoded as (originX, originY, width, height) in local AppKit points
    float4 apertures[8];
};

static_assert(sizeof(OpticalVeilUniforms) == 192, "OpticalVeilUniforms must match 192-byte Swift ABI");

struct OpticalVeilVertexOut {
    float4 position [[position]];
};

/// Fullscreen triangle covering NDC [-1, 1]^2 with zero vertex buffer overhead.
vertex OpticalVeilVertexOut opticalVeilVertex(uint vid [[vertex_id]]) {
    OpticalVeilVertexOut out;
    float2 pos;
    pos.x = (vid == 1) ? 3.0f : -1.0f;
    pos.y = (vid == 2) ? 3.0f : -1.0f;
    out.position = float4(pos, 0.0f, 1.0f);
    return out;
}

/// Exact analytical signed distance to an axis-aligned rounded rectangle (negative inside, positive outside).
inline float sdRoundedBox(float2 p, float2 center, float2 halfSize, float radius) {
    float r = clamp(radius, 0.0f, min(halfSize.x, halfSize.y));
    float2 q = abs(p - center) - (halfSize - float2(r));
    return length(max(q, 0.0f)) + min(max(q.x, q.y), 0.0f) - r;
}

/// Exact analytical signed distance to a circle (negative inside, positive outside).
inline float sdCircle(float2 p, float2 center, float radius) {
    return length(p - center) - radius;
}

fragment float4 opticalVeilFragment(
    OpticalVeilVertexOut in [[stage_in]],
    constant OpticalVeilUniforms &u [[buffer(0)]]
) {
    float opacity = clamp(u.gainsAndOpacity.w, 0.0f, 1.0f);
    if (opacity <= 0.0f) {
        return float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    float scale = max(u.viewportAndFeather.z, 1.0f);
    float featherPts = max(0.001f, u.viewportAndFeather.w / scale);

    // Convert framebuffer pixel coords (top-left origin) to local AppKit point coords (bottom-left origin).
    float2 pointPos = float2(
        in.position.x / scale,
        u.viewportAndFeather.y - (in.position.y / scale)
    );

    int count = clamp(int(round(u.config.x)), 0, 8);
    float cornerRadius = max(0.0f, u.config.y);

    // Aperture union mask: 0.0 inside any aperture cutout (untouched true color), 1.0 outside.
    float apertureMask = 1.0f;
    if (count > 0) {
        float minDist = 1e6f;
        for (int i = 0; i < count; ++i) {
            float4 rect = u.apertures[i];
            if (rect.z > 0.0f && rect.w > 0.0f) {
                float2 halfSize = 0.5f * rect.zw;
                float2 center = rect.xy + halfSize;
                float d = sdRoundedBox(pointPos, center, halfSize, cornerRadius);
                minDist = min(minDist, d);
            }
        }
        // Anti-alias strictly outward from the cutout boundary so color-critical window pixels stay 100% untouched.
        apertureMask = smoothstep(0.0f, featherPts, minDist);
    }

    // Optional circular cursor Loupe cutout.
    float loupeMask = 1.0f;
    float loupeRadius = u.loupe.z;
    float loupeStrength = clamp(u.loupe.w, 0.0f, 1.0f);
    if (loupeRadius > 0.001f && loupeStrength > 0.001f) {
        float loupeDist = sdCircle(pointPos, u.loupe.xy, loupeRadius);
        float loupeOpen = 1.0f - smoothstep(0.0f, featherPts, loupeDist);
        loupeMask = 1.0f - (loupeOpen * loupeStrength);
    }

    float m = clamp(apertureMask * loupeMask * opacity, 0.0f, 1.0f);
    if (m <= 0.0f) {
        return float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    float3 gains = clamp(u.gainsAndOpacity.xyz, 0.0f, 1.0f);
    int mode = int(round(u.config.z));
    if (mode == 1) {
        // Fallback dim-only mode when CABackdropLayer is unavailable:
        // Premultiplied black under source-over preserves pure #000000 without fake milky warmth.
        float p3Luma = dot(gains, float3(0.22897f, 0.69174f, 0.07929f));
        float dimAlpha = clamp(1.0f - p3Luma, 0.0f, 0.88f) * m;
        return float4(0.0f, 0.0f, 0.0f, dimAlpha);
    }

    // True premultiplied optical multiply veil for CABackdropLayer + multiplyBlendMode:
    // Composited output = (1 - Sa) * D + S * D = D * mix(1, gains, m).
    // Pure #000000 stays #000000; #FFFFFF multiplies cleanly to gains (or pure red in Darkroom).
    return float4(m * gains.r, m * gains.g, m * gains.b, m);
}
