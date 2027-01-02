#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

namespace {

inline float momoHash21(float2 p) {
    p = fract(p * float2(123.34f, 456.21f));
    p += dot(p, p + 45.32f);
    return fract(p.x * p.y);
}

inline float momoValueNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    float2 u = f * f * (3.0f - 2.0f * f);
    return mix(
        mix(momoHash21(i + float2(0.0f, 0.0f)), momoHash21(i + float2(1.0f, 0.0f)), u.x),
        mix(momoHash21(i + float2(0.0f, 1.0f)), momoHash21(i + float2(1.0f, 1.0f)), u.x),
        u.y
    );
}

inline float momoFbm(float2 p) {
    float v = 0.0f;
    float a = 0.5f;
    float2x2 rot = float2x2(float2(0.80f, 0.60f), float2(-0.60f, 0.80f));
    for (int i = 0; i < 3; i++) {
        v += a * momoValueNoise(p);
        p = rot * p * 1.92f + float2(3.1f, 1.7f);
        a *= 0.5f;
    }
    return v;
}

} // namespace

/// Native SwiftUI `.colorEffect` shader implementing MoMo's dual silk-drape & film-grain portals:
/// - `variant < 0.5`: Card 1 ("性格与偏好") — sculpted Alabaster-Paper silk (light) / Warm Brushed Platinum (dark)
/// - `variant >= 0.5`: Card 2 ("记忆") — Obsidian Ink & Cool Brushed Silver-Slate silk
[[ stitchable ]] half4 momoSilkPortal(
    float2 position,
    half4 currentColor,
    float2 size,
    float time,
    float2 pointer,
    float hover,
    float dark,
    float variant
) {
    float2 safeSize = max(size, float2(1.0f, 1.0f));
    // Match WebGL UV origin (y = 0 at bottom, y = 1 at top).
    float2 uv = float2(position.x / safeSize.x, 1.0f - (position.y / safeSize.y));
    float aspect = safeSize.x / safeSize.y;
    float2 p = (uv - 0.5f) * float2(aspect, 1.0f);
    float2 ptr = (pointer - 0.5f) * float2(aspect, 1.0f);

    float2 pShift = p - ptr * (0.14f * hover);
    float t = time;

    float3 col;
    float grainAmp = 0.10f;

    if (variant < 0.5f) {
        // Card 1: Sculpted Alabaster-Paper (Light) / Warm Brushed Platinum (Dark)
        float warp = momoFbm(pShift * 0.96f + float2(t * 0.13f, -t * 0.095f));

        float sweep = pShift.x * 1.15f + pShift.y * 0.90f
                    + 0.78f * sin(pShift.y * 1.38f - t * 0.54f + warp * 1.02f)
                    - 0.46f * cos(pShift.x * 0.96f + t * 0.44f);
        float phase = sweep + t * 0.72f;
        float s = sin(phase);
        float drape = smoothstep(-0.86f, 0.92f, s);
        float rimCrest = pow(smoothstep(-0.18f, 1.0f, cos(phase - 0.38f)), 2.0f) * smoothstep(-0.42f, 0.68f, s);

        // Secondary flowing harmonic silk sheen
        float wave2 = smoothstep(0.08f, 0.96f, sin(pShift.x * 1.65f - pShift.y * 1.12f - t * 0.62f + warp * 0.80f));

        float2 glowPos = float2(0.48f * cos(t * 0.46f) + 0.18f, 0.30f * sin(t * 0.52f) + 0.12f);
        float pearlPocket = exp(-dot(pShift - glowPos, pShift - glowPos) * 1.14f);

        float mist = smoothstep(-0.55f, 0.85f, sin(pShift.x * 0.82f + pShift.y * 0.64f - t * 0.36f + warp * 0.58f));

        float3 cShadow = mix(float3(0.675f, 0.658f, 0.628f), float3(0.148f, 0.143f, 0.136f), dark);
        float3 cStone  = mix(float3(0.816f, 0.802f, 0.775f), float3(0.264f, 0.254f, 0.240f), dark);
        float3 cCream  = mix(float3(0.912f, 0.900f, 0.876f), float3(0.430f, 0.412f, 0.386f), dark);
        float3 cPearl  = mix(float3(0.984f, 0.977f, 0.960f), float3(0.665f, 0.642f, 0.606f), dark);

        col = mix(cShadow, cStone, drape * 0.72f + 0.16f);
        col = mix(col, cCream, mist * 0.40f + pearlPocket * 0.34f + wave2 * 0.14f);
        col = mix(col, cPearl, clamp(rimCrest * 0.62f + pearlPocket * 0.24f + wave2 * 0.10f, 0.0f, 0.86f));
        grainAmp = mix(0.060f, 0.098f, dark);
    } else {
        // Card 2: Obsidian Ink & Cool Brushed Silver-Slate Silk
        float warp = momoFbm(pShift * 1.04f + float2(-t * 0.14f, t * 0.105f));

        float sweep = pShift.x * 1.26f - pShift.y * 1.08f
                    + 0.68f * sin(pShift.x * 1.06f + pShift.y * 0.86f - t * 0.58f + warp * 0.94f);
        float phase = sweep + t * 0.78f;
        float s = sin(phase);
        float drape = smoothstep(-0.84f, 0.90f, s);
        float satinBeam = pow(smoothstep(-0.12f, 1.0f, cos(phase - 0.32f)), 2.3f) * smoothstep(-0.36f, 0.72f, s);

        // Secondary flowing cool-silver ribbon
        float wave2 = smoothstep(0.12f, 0.98f, sin(pShift.x * 1.52f + pShift.y * 1.24f + t * 0.66f + warp * 0.75f));

        float deepFold = smoothstep(-0.62f, 0.88f, sin(pShift.x * 0.78f - pShift.y * 0.84f - t * 0.42f + 1.35f + warp * 0.48f));

        float2 moonPos = float2(-0.40f * sin(t * 0.44f) + 0.14f, 0.24f * cos(t * 0.52f) + 0.08f);
        float moon = exp(-dot(pShift - moonPos, pShift - moonPos) * 1.26f);

        float3 cAbyss    = mix(float3(0.052f, 0.057f, 0.070f), float3(0.062f, 0.069f, 0.085f), dark);
        float3 cObsidian = mix(float3(0.116f, 0.130f, 0.156f), float3(0.130f, 0.148f, 0.178f), dark);
        float3 cGraphite = mix(float3(0.246f, 0.276f, 0.324f), float3(0.264f, 0.296f, 0.348f), dark);
        float3 cSilver   = mix(float3(0.520f, 0.566f, 0.630f), float3(0.545f, 0.592f, 0.660f), dark);

        col = mix(cAbyss, cObsidian, drape * 0.78f + 0.14f);
        col = mix(col, cGraphite, deepFold * 0.46f + moon * 0.34f + wave2 * 0.14f);
        col = mix(col, cSilver, clamp(satinBeam * 0.64f + moon * 0.22f + wave2 * 0.12f, 0.0f, 0.86f));
        grainAmp = 0.098f;
    }

    // Subtle pointer sheen
    float ptrGlow = exp(-dot(p - ptr, p - ptr) * 2.4f) * (0.075f * hover);
    col += float3(ptrGlow * 0.98f, ptrGlow * 0.99f, ptrGlow * 1.00f);

    // Gentle edge vignette
    float edgeDist = length((uv - float2(0.54f, 0.48f)) * float2(1.15f, 1.10f));
    float vigFloor = (variant < 0.5f) ? mix(0.94f, 0.86f, dark) : 0.86f;
    col *= mix(1.0f, vigFloor, smoothstep(0.48f, 1.02f, edgeDist));

    // Physical Kodak-style triangular film grain locked to card coordinates
    float g1 = momoHash21(position);
    float g2 = momoHash21(position + float2(37.1f, 19.7f));
    float grain = ((g1 + g2) * 0.5f - 0.5f) * grainAmp;
    col = clamp(col + grain, 0.0f, 1.0f);

    return half4(half3(col) * currentColor.a, currentColor.a);
}
