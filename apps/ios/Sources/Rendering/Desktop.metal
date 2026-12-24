#include <metal_stdlib>
using namespace metal;

struct Vertex {
    float4 position [[position]];
    float2 uv;
};

vertex Vertex desktopVertex(uint id [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    constexpr float2 corners[] = {float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 1)};
    float2 point = corners[id];
    return {float4(point.x * 2 - 1, 1 - point.y * 2, 0, 1), (point - rect.xy) / rect.zw};
}

static float4 desktopColor(float2 coordinate, texture2d<float> desktop) {
    constexpr sampler sampling(filter::linear, address::clamp_to_edge);
    // Reconstruct magnified texels with a one-output-pixel transition at each
    // boundary. At native size or below this is ordinary linear sampling.
    float2 size = float2(desktop.get_width(), desktop.get_height());
    float2 texel = coordinate * size;
    // Compute the footprint and sample before lanes diverge at the panel edges.
    float2 footprint = clamp(fwidth(texel), float2(1e-4), float2(1));
    float2 blend = clamp((fract(texel - 0.5) - 0.5) / footprint + 0.5, 0.0, 1.0);
    float2 uv = (floor(texel - 0.5) + 0.5 + blend) / size;
    float3 color = desktop.sample(sampling, uv).rgb;
    // The old desktop can have a different aspect ratio during a mode change.
    // Extend its edge colors outside the live rectangle without stretching text.
    if (any(coordinate < 0.0) || any(coordinate > 1.0)) {
        float2 edge = saturate(coordinate);
        float distance = length(coordinate - edge);
        float2 axis = float2(edge.x == coordinate.x, edge.y == coordinate.y);
        float3 tint = 0;
        for (int i = -4; i <= 4; i++) {
            tint += desktop.sample(sampling, edge + axis * float(i) * 0.015, level(0)).rgb;
        }
        return float4(tint * (0.28 / 9.0) / (1.0 + distance), 1);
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
    return desktopColor(input.uv, desktop);
}

// An HDR picture arrives as PQ codes of absolute brightness in Display P3. The
// Mac sends its white at 100 nits. Store the extended sRGB values that the other
// shaders and the display expect: one is white and brighter colors exceed it.
kernel void decodeHighRange(texture2d<float, access::read> source [[texture(0)]],
                            texture2d<float, access::write> target [[texture(1)]],
                            uint2 position [[thread_position_in_grid]]) {
    constexpr float m1 = 2610.0 / 16384.0, m2 = 2523.0 / 32.0;
    constexpr float c1 = 3424.0 / 4096.0, c2 = 2413.0 / 128.0, c3 = 2392.0 / 128.0;
    constexpr float white = 100;
    float3 code = pow(saturate(source.read(position).rgb), 1 / m2);
    float3 nits = 10000 * pow(max(code - c1, 0) / (c2 - c3 * code), 1 / m1);
    const float3x3 displayP3 = float3x3(float3(1.2249402, -0.0420570, -0.0196376),
                                        float3(-0.2249402, 1.0420570, -0.0786360),
                                        float3(0, 0, 1.0982736));
    float3 light = displayP3 * nits / white;
    float3 size = abs(light);
    float3 encoded = select(1.055 * pow(size, 1 / 2.4) - 0.055, 12.92 * size, size <= 0.0031308);
    target.write(float4(sign(light) * encoded, 1), position);
}

// The Mac answers a resize after more than a second. Until then the last
// desktop stands in for the new layout. macOS keeps windows at their size and
// distance from the top left corner, status items at the right edge, and the
// Dock centered at the bottom. All lengths are Mac points.
struct Reflow {
    float2 source;
    float2 target;
};

// Boundaries of the parts that move independently, measured from the picture.
struct Seams {
    float menu;    // Height of the menu bar.
    float status;  // Left edge of the status items, or the source width.
    float dock;    // Height of the strip at the bottom edge, or zero.
    float4 backdrop;  // Color of the right edge, beside the windows.
};

constant uint menuRows = 40;
constant uint dockRows = 112;
constant uint maximumColumns = 4096;

static float lightness(texture2d<float> desktop, float2 point, float2 size) {
    constexpr sampler sampling(filter::linear, address::clamp_to_edge);
    return dot(desktop.sample(sampling, point / size, level(0)).rgb, float3(0.2126, 0.7152, 0.0722));
}

// The detail along each candidate cut: rows below the top edge, rows above the
// bottom edge, then columns of the menu bar. Only the right half of the menu
// bar moves, and one clipped icon there would show.
kernel void profileDesktop(texture2d<float> desktop [[texture(0)]],
                           device float *detail [[buffer(0)]],
                           constant Reflow &reflow [[buffer(1)]],
                           uint line [[thread_position_in_grid]]) {
    float2 size = reflow.source;
    float sum = 0;
    if (line < menuRows + dockRows) {
        bool menu = line < menuRows;
        float y = menu ? line + 0.5 : size.y - (line - menuRows) - 0.5;
        float peak = 0;
        constexpr int samples = 400;
        // Compare consecutive samples. No edge can fall between them.
        float start = menu ? 0.5 : 0.0;
        float previous = lightness(desktop, float2(start * size.x + 0.5, y), size);
        for (int i = 1; i <= samples; i++) {
            float x = mix(start, 1.0, float(i) / samples) * size.x - 0.5;
            float next = lightness(desktop, float2(x, y), size);
            float step = abs(next - previous);
            sum += step;
            peak = max(peak, step);
            previous = next;
        }
        detail[line] = menu ? peak : sum / samples;
        return;
    }
    float x = line - menuRows - dockRows + 0.5;
    if (x >= size.x) return;
    for (float y = 4.5; y < 21; y++) {
        sum = max(sum, abs(lightness(desktop, float2(x + 1, y), size) - lightness(desktop, float2(x, y), size)));
    }
    detail[line] = sum;
}

// Cut where the picture is flat, so that moving or repeating the line beside
// the cut leaves no mark. Leave a part in place if every cut would show.
kernel void findSeams(texture2d<float> desktop [[texture(0)]],
                      device const float *detail [[buffer(0)]],
                      device Seams &seams [[buffer(1)]],
                      constant Reflow &reflow [[buffer(2)]]) {
    constexpr float flat = 0.012;
    constexpr float edge = 0.04;
    constexpr sampler sampling(filter::linear, address::clamp_to_edge);
    constexpr int samples = 32;
    float3 backdrop = 0;
    for (int i = 0; i < samples; i++) {
        float2 point = float2(1 - 3 / reflow.source.x, mix(0.4, 0.9, (i + 0.5) / samples));
        backdrop += desktop.sample(sampling, point, level(0)).rgb / samples;
    }
    seams = {0, reflow.source.x, 0, float4(backdrop, 1)};
    if (reflow.source.y < 2 * (menuRows + dockRows)) return;

    uint row = 22;
    for (uint y = row; y < menuRows; y++) if (detail[y] < detail[row]) row = y;
    device const float *columns = detail + menuRows + dockRows;
    uint width = min(uint(reflow.source.x), maximumColumns);
    // The widest gap separates the menus from the status items. In a crowded
    // menu bar several gaps match. The status items take about a third of it.
    uint widest = 0, split = 0;
    for (int pass = 0; pass < 2; pass++) {
        uint start = 0;
        for (uint x = 0; x < width; x++) {
            if (columns[x] < edge) continue;
            uint gap = x - start;
            if (start > 0 && pass == 0) widest = max(widest, gap);
            if (start > 0 && pass == 1 && gap >= 20 && gap * 6 >= widest * 5) {
                float middle = start + gap / 2;
                float typical = width * 0.65;
                if (split == 0 || abs(middle - typical) < abs(split - typical)) split = uint(middle);
            }
            start = x + 1;
        }
    }
    if (detail[row] < edge && split > 0) {
        seams.menu = row + 0.5;
        seams.status = split;
    }

    device const float *rows = detail + menuRows;
    uint best = 30;
    for (uint y = best; y < dockRows; y++) if (rows[y] < rows[best]) best = y;
    if (rows[best] >= flat) return;
    for (uint y = 30; y < best; y++) {
        if (rows[y] <= rows[best] + 0.001) { best = y; break; }
    }
    seams.dock = best + 0.5;
}

// The last desktop arranged for the new resolution, at the same scale.
static float4 reflowedColor(float2 point, texture2d<float> desktop,
                            constant Reflow &reflow, constant Seams &seams) {
    float growth = reflow.target.x - reflow.source.x;
    float fit = min(1.0, reflow.target.x / reflow.source.x);
    // A window can end just short of the display. Continue from inside it.
    float2 inside = reflow.source - float2(reflow.target.x > reflow.source.x ? 6 : 1, 1);
    float2 from = point;
    if (point.y < seams.menu) {
        from.x = point.x >= seams.status + growth ? point.x - growth : min(point.x, seams.status);
    } else if (point.y >= reflow.target.y - seams.dock * fit) {
        // macOS shrinks a wide Dock to a narrower display.
        from = float2(0.5, 1) * reflow.source + (point - float2(0.5, 1) * reflow.target) / fit;
    } else {
        inside.y -= seams.dock;
    }
    float2 edge = clamp(from, float2(1), inside);
    float4 sharp = desktopColor(edge / reflow.source, desktop);
    float2 beyond = max(abs(from - edge) - 1, 0.0);
    if (all(beyond <= 0)) return sharp;

    // Continue the colors at the edge, softer with distance.
    constexpr sampler sampling(filter::linear, address::clamp_to_edge);
    float2 spread = min(beyond.yx * 0.05, 4.0);
    float3 sum = 0;
    float total = 0;
    for (int i = -8; i <= 8; i++) {
        float weight = exp(-float(i * i) / 24.0);
        float2 tap = clamp(edge + spread * float(i) * 0.5, float2(1), inside);
        sum += desktop.sample(sampling, tap / reflow.source, level(0)).rgb * weight;
        total += weight;
    }
    return float4(sum / total, 1);
}

fragment float4 desktopReflow(Vertex input [[stage_in]],
                              texture2d<float> previous [[texture(1)]],
                              constant Reflow &reflow [[buffer(0)]],
                              constant Seams &seams [[buffer(1)]]) {
    return reflowedColor(input.uv * reflow.target, previous, reflow, seams);
}

// Marks the cells in which text changed. Compression noise stays below the
// threshold and a few stray texels do not count.
kernel void findChanges(texture2d<float, access::read> previous [[texture(0)]],
                        texture2d<float, access::read> next [[texture(1)]],
                        device uchar *cells [[buffer(0)]],
                        uint2 cell [[thread_position_in_grid]]) {
    constexpr uint side = 64;
    uint2 size = uint2(next.get_width(), next.get_height());
    uint2 start = cell * size / side;
    uint2 end = (cell + 1) * size / side;
    uint changed = 0;
    for (uint y = start.y; y < end.y; y++) {
        for (uint x = start.x; x < end.x; x++) {
            float3 step = next.read(uint2(x, y)).rgb - previous.read(uint2(x, y)).rgb;
            changed += abs(dot(step, float3(0.2126, 0.7152, 0.0722))) > 0.15;
        }
    }
    cells[cell.y * side + cell.x] = changed >= 4;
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
