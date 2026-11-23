// Fullscreen draw used when the image has to be resampled on its way into the
// drawable. A same-size image goes in with a blit instead, which needs no shader.

#include "ShaderCommon.h"

struct PresentVertex {
    float4 position [[position]];
    float2 texCoord;
};

vertex PresentVertex present_vertex(uint vertexID [[vertex_id]]) {
    const float2 positions[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };
    const float2 texCoords[4] = { float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0) };

    PresentVertex out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.texCoord = texCoords[vertexID];
    return out;
}

fragment half4 present_fragment(PresentVertex in [[stage_in]],
                                texture2d<half> image [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return image.sample(s, in.texCoord);
}

// For content an app drew at half the window's pixels and showed as blocks of two by two: shown the same way again.
fragment half4 present_fragment_nearest(PresentVertex in [[stage_in]],
                                        texture2d<half> image [[texture(0)]]) {
    constexpr sampler s(filter::nearest, address::clamp_to_edge);
    return image.sample(s, in.texCoord);
}

// An image drawn over the picture in the drawable, the HUD or the pointer: `rect` is where it goes, its left, top, right
// and bottom edges as fractions of the target from the top-left corner. The image is premultiplied, and blended over what
// is there.

struct SpriteVertex {
    float4 position [[position]];
    float2 texCoord;
};

vertex SpriteVertex sprite_vertex(uint vertexID [[vertex_id]], constant float4 &rect [[buffer(0)]]) {
    const float2 corners[4] = { float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0) };
    const float2 corner = corners[vertexID];
    const float2 place = mix(rect.xy, rect.zw, corner);

    SpriteVertex out;
    out.position = float4(place.x * 2.0 - 1.0, 1.0 - place.y * 2.0, 0.0, 1.0);
    out.texCoord = corner;
    return out;
}

fragment half4 sprite_fragment(SpriteVertex in [[stage_in]],
                               texture2d<half> image [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    return image.sample(s, in.texCoord);
}

// Split compare: the captures alone on the left half, as the app's own window shows them, and the same moment with the
// generated images on the right, at the size of `shown`, with a white line edged in black between them. Both are sampled
// at the output's texel centres, so a capture of another size is resampled rather than cut.
kernel void splitCompare(texture2d<half, access::sample> captured [[texture(0)]],
                         texture2d<half, access::sample> shown [[texture(1)]],
                         texture2d<half, access::write> output [[texture(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
    const uint width = output.get_width(), height = output.get_height();
    if (gid.x >= width || gid.y >= height) return;
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    const float2 uv = (float2(gid) + 0.5f) / float2(width, height);
    const int middle = int(width / 2);
    const int distance = abs(int(gid.x) - middle);
    const int line = max(2, int(width) / 640);
    half4 color;
    if (distance < line) {
        color = half4(1.0h);
    } else if (distance < line + 1) {
        color = half4(0.0h, 0.0h, 0.0h, 1.0h);
    } else {
        color = int(gid.x) < middle ? captured.sample(s, uv, level(0)) : shown.sample(s, uv, level(0));
    }
    output.write(color, gid);
}
