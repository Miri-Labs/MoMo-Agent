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
    float press,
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
    float grainAmp = 0.105f;

    if (variant < 0.5f) {
        // Card 1: Sculpted Alabaster-Paper (Light) / Warm Brushed Platinum (Dark)
        float warp = momoFbm(pShift * 0.95f + float2(t * 0.06f, -t * 0.045f));

        float sweep = pShift.x * 1.12f + pShift.y * 0.92f
                    + 0.74f * sin(pShift.y * 1.32f - t * 0.28f + warp * 0.92f)
                    - 0.48f * cos(pShift.x * 0.92f + t * 0.22f);
        float phase = sweep + t * 0.32f;
        float s = sin(phase);
        float drape = smoothstep(-0.88f, 0.92f, s);
        float rimCrest = pow(smoothstep(-0.14f, 1.0f, cos(phase - 0.40f)), 2.2f) * smoothstep(-0.45f, 0.65f, s);

        float2 glowPos = float2(0.46f * cos(t * 0.24f) + 0.20f, 0.28f * sin(t * 0.29f) + 0.14f);
        float pearlPocket = exp(-dot(pShift - glowPos, pShift - glowPos) * 1.18f);

        float mist = smoothstep(-0.55f, 0.85f, sin(pShift.x * 0.78f + pShift.y * 0.62f - t * 0.19f + warp * 0.55f));

        float3 cShadow = mix(float3(0.685f, 0.668f, 0.638f), float3(0.155f, 0.150f, 0.142f), dark);
        float3 cStone  = mix(float3(0.818f, 0.804f, 0.778f), float3(0.268f, 0.258f, 0.244f), dark);
        float3 cCream  = mix(float3(0.908f, 0.896f, 0.872f), float3(0.422f, 0.405f, 0.380f), dark);
        float3 cPearl  = mix(float3(0.976f, 0.968f, 0.950f), float3(0.635f, 0.612f, 0.578f), dark);

        col = mix(cShadow, cStone, drape * 0.72f + 0.16f);
        col = mix(col, cCream, mist * 0.44f + pearlPocket * 0.36f);
        col = mix(col, cPearl, clamp(rimCrest * 0.54f + pearlPocket * 0.22f, 0.0f, 0.80f));
        grainAmp = mix(0.064f, 0.102f, dark);
    } else {
        // Card 2: Obsidian Ink & Cool Brushed Silver-Slate Silk
        float warp = momoFbm(pShift * 1.02f + float2(-t * 0.065f, t * 0.05f));

        float sweep = pShift.x * 1.24f - pShift.y * 1.08f
                    + 0.62f * sin(pShift.x * 1.02f + pShift.y * 0.82f - t * 0.32f + warp * 0.86f);
        float phase = sweep + t * 0.36f;
        float s = sin(phase);
        float drape = smoothstep(-0.86f, 0.90f, s);
        float satinBeam = pow(smoothstep(-0.08f, 1.0f, cos(phase - 0.34f)), 2.6f) * smoothstep(-0.38f, 0.72f, s);

        float deepFold = smoothstep(-0.65f, 0.88f, sin(pShift.x * 0.74f - pShift.y * 0.82f - t * 0.21f + 1.35f + warp * 0.45f));

        float2 moonPos = float2(-0.36f * sin(t * 0.22f) + 0.14f, 0.22f * cos(t * 0.28f) + 0.10f);
        float moon = exp(-dot(pShift - moonPos, pShift - moonPos) * 1.32f);

        float3 cAbyss    = mix(float3(0.055f, 0.060f, 0.072f), float3(0.065f, 0.072f, 0.088f), dark);
        float3 cObsidian = mix(float3(0.118f, 0.132f, 0.158f), float3(0.132f, 0.150f, 0.180f), dark);
        float3 cGraphite = mix(float3(0.242f, 0.270f, 0.315f), float3(0.258f, 0.290f, 0.338f), dark);
        float3 cSilver   = mix(float3(0.495f, 0.538f, 0.598f), float3(0.515f, 0.560f, 0.624f), dark);

        col = mix(cAbyss, cObsidian, drape * 0.78f + 0.14f);
        col = mix(col, cGraphite, deepFold * 0.48f + moon * 0.34f);
        col = mix(col, cSilver, clamp(satinBeam * 0.56f + moon * 0.20f, 0.0f, 0.80f));
        grainAmp = 0.104f;
    }

    // Subtle pointer sheen & tactile press bloom
    float ptrGlow = exp(-dot(p - ptr, p - ptr) * 2.4f) * (0.065f * hover + 0.075f * press);
    col += float3(ptrGlow * 0.98f, ptrGlow * 0.99f, ptrGlow * 1.00f);
    col *= (1.0f + press * 0.045f);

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
