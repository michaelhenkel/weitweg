#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 position [[position]];
    float2 uv;
    float2 point;
};

vertex Vertex desktopVertex(uint id [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    constexpr float2 corners[] = {float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1)};
    float2 point = corners[id];
    return {float4(point.x * 2 - 1, 1 - point.y * 2, 0, 1), (point - rect.xy) / rect.zw, point};
}

inline float4 desktopColor(float2 source, texture2d<float> desktop, float backdrop) {
    constexpr sampler sampling(filter::linear, address::clamp_to_edge);
    // Reconstruct magnified texels with a one-output-pixel transition at each
    // boundary. At native size or below this is ordinary linear sampling.
    float2 size = float2(desktop.get_width(), desktop.get_height());
    float2 texel = source * size;
    // Compute the footprint and sample before lanes diverge at the panel edges.
    float2 footprint = clamp(fwidth(texel), float2(1e-4), float2(1));
    float2 blend = clamp((fract(texel - 0.5) - 0.5) / footprint + 0.5, 0.0, 1.0);
    float2 uv = (floor(texel - 0.5) + 0.5 + blend) / size;
    float3 color = desktop.sample(sampling, uv).rgb;
    // The old desktop can have a different aspect ratio during a mode change.
    // Extend its edge colors outside the live rectangle without stretching text.
    if (any(source < 0.0) || any(source > 1.0)) {
        float2 edge = saturate(source);
        float distance = length(source - edge);
        float radius = mix(0.025, 0.14, backdrop) * (1.0 + min(distance, 1.0));
        float3 tint = 0;
        for (int y = -1; y <= 1; y++) {
            for (int x = -1; x <= 1; x++) {
                float2 p = edge + float2(x, y) * radius;
                tint += desktop.sample(sampling, p, level(0)).rgb;
            }
        }
        return float4(tint * (mix(0.56, 0.28, backdrop) / 9.0) / (1.0 + distance), 1);
    }
    // A partial texel on an antialiased stroke represents edge coverage. At high
    // magnification, reconstruct the edge across the texel using its neighbors.
    float magnification = 1.0 - max(footprint.x, footprint.y);
    if (magnification <= 0.25) return float4(color, 1);

    constexpr sampler nearest(coord::pixel, filter::nearest, address::clamp_to_edge);
    constexpr float3 luma = float3(0.2126, 0.7152, 0.0722);
    float2 center = floor(texel) + 0.5;
    float3 middle = desktop.sample(nearest, center).rgb;
    float3 left = desktop.sample(nearest, center + float2(-1, 0)).rgb;
    float3 right = desktop.sample(nearest, center + float2(1, 0)).rgb;
    float3 top = desktop.sample(nearest, center + float2(0, -1)).rgb;
    float3 bottom = desktop.sample(nearest, center + float2(0, 1)).rgb;
    float2 gradient = float2(dot(right - left, luma), dot(bottom - top, luma));
    float strength = length(gradient);
    if (strength < 0.08) return float4(color, 1);

    float3 dark = middle, light = middle;
    float3 neighbors[] = {left, right, top, bottom};
    for (float3 neighbor : neighbors) {
        if (dot(neighbor - dark, luma) < 0) dark = neighbor;
        if (dot(neighbor - light, luma) > 0) light = neighbor;
    }
    float3 span = light - dark;
    float coverage = saturate(dot(middle - dark, luma) / max(dot(span, luma), 1e-4));
    float2 normal = gradient / strength;
    float width = dot(abs(normal), footprint);
    float subpixel = saturate(0.5 + (coverage - 0.5 + dot(texel - center, normal)) / width);
    // Interpolate toward a real neighbor so the correction stays in the local color range.
    float3 edge = subpixel < coverage
        ? mix(middle, dark, (coverage - subpixel) / max(coverage, 1e-4))
        : mix(middle, light, (subpixel - coverage) / max(1.0 - coverage, 1e-4));
    float weight = smoothstep(0.25, 0.65, magnification) * smoothstep(0.08, 0.35, strength);
    return float4(mix(color, edge, weight), 1);
}

fragment float4 desktopFragment(Vertex input [[stage_in]], texture2d<float> desktop [[texture(0)]]) {
    return desktopColor(input.uv, desktop, 1.0);
}

fragment float4 desktopTransitionFragment(Vertex input [[stage_in]],
                                          texture2d<float> desktop [[texture(0)]],
                                          texture2d<float> outgoing [[texture(1)]],
                                          constant float4 &rect [[buffer(0)]],
                                          constant float2 &weights [[buffer(1)]]) {
    float4 current = desktopColor(input.uv, desktop, weights.x);
    if (weights.y == 0) return current;
    float2 prior = (input.point - rect.xy) / rect.zw;
    return mix(current, desktopColor(prior, outgoing, weights.x), weights.y);
}

// Measurement of the Mac click fixture, in remote desktop coordinates.
kernel void classifyClickTarget(texture2d<float, access::read> desktop [[texture(0)]],
                                device uchar *grid [[buffer(0)]],
                                constant uint2 &extent [[buffer(1)]],
                                uint2 cell [[thread_position_in_grid]]) {
    if (any(cell >= uint2(128))) return;
    uint2 point = cell * 8;
    uchar color = 0;
    if (all(point < extent)) {
        uint2 size = uint2(desktop.get_width(), desktop.get_height());
        float3 rgb = desktop.read(point * size / extent).rgb * 255;
        if (rgb.g - rgb.r > 55 && rgb.g - rgb.b > 45) color = 2;
        else if (rgb.r - rgb.g > 60 && rgb.b - rgb.g > 40) color = 1;
        else if (rgb.g - rgb.r > 50 && rgb.b - rgb.r > 75) color = 3;
    }
    grid[cell.y * 128 + cell.x] = color;
}
