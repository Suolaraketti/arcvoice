#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Small shaders for the look of paper, cloth and a speaking voice. Each is
// a SwiftUI color effect: it gets a pixel's position and color and returns
// the color to draw. Colors are premultiplied by alpha.

static float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}

static float smoothNoise(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1, 0));
    float c = hash21(i + float2(0, 1));
    float d = hash21(i + float2(1, 1));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}

// The tooth of uncoated paper: fine grain plus slow, faint unevenness, so a
// page is not one flat color. `strength` is how far a pixel may move from
// the color under it, about 0.02.
[[ stitchable ]] half4 paperGrain(float2 position, half4 color, float strength) {
    float fine = hash21(floor(position * 2.0)) - 0.5;
    float fibre = smoothNoise(position * float2(0.9, 0.18)) - 0.5;
    float cloud = smoothNoise(position * 0.012) - 0.5;
    float n = fine * 0.6 + fibre * 0.5 + cloud * 0.9;
    half3 rgb = color.rgb + half3(n * strength) * color.a;
    return half4(rgb, color.a);
}

// Book cloth: the over and under of a plain weave, slightly irregular, with
// light falling from the upper left. Drawn over the cover's flat color.
[[ stitchable ]] half4 bookCloth(float2 position, half4 color, float2 size, float strength) {
    float pitch = 1.6;
    float2 cell = position / pitch;
    float wobble = smoothNoise(position * 0.05) * 0.8;
    float warp = sin((cell.x + wobble) * 3.14159);
    float weft = sin((cell.y - wobble) * 3.14159);
    // Threads alternate which one is on top, as in a plain weave.
    float over = fmod(floor(cell.x) + floor(cell.y), 2.0) < 1.0 ? warp * warp : weft * weft;
    float slub = smoothNoise(position * float2(0.03, 0.4)) - 0.5;
    float weave = (over - 0.5) * 0.7 + slub * 0.6;
    // A soft light across the board.
    float2 uv = position / max(size, float2(1.0));
    float light = (1.0 - uv.x) * 0.5 + (1.0 - uv.y) * 0.5 - 0.5;
    half3 rgb = color.rgb + half3(weave * strength + light * 0.07) * color.a;
    return half4(rgb, color.a);
}

// A voice speaking: a soft halo around the play button whose edge drifts
// like breath. `level` (0 to 1) fades it in and out; `tint` is its color.
[[ stitchable ]] half4 voiceAura(float2 position, half4 color, float2 size, float time, float level, half4 tint) {
    float2 p = (position - size * 0.5) / (min(size.x, size.y) * 0.5);
    float r = length(p);
    float a = atan2(p.y, p.x);
    float wobble = 0.045 * sin(3.0 * a + time * 1.1)
                 + 0.030 * sin(5.0 * a - time * 0.8)
                 + 0.025 * sin(2.0 * a + time * 0.55);
    float breath = 0.035 * sin(time * 1.6);
    float edge = 0.56 + breath + wobble;
    // Dense at the button's rim, gone before the view's edge.
    float glow = smoothstep(edge + 0.44, edge - 0.10, r);
    glow = glow * glow;
    float inner = smoothstep(edge + 0.12, edge - 0.06, r);
    float alpha = clamp((glow * 0.55 + inner * 0.25) * level, 0.0, 1.0);
    return half4(tint.rgb * alpha, alpha);
}
