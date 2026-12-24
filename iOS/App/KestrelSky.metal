#include <metal_stdlib>
using namespace metal;

struct SkyVertex { float2 place; float2 from; float light; float spare; };
struct SkyPoint { float4 position [[position]]; float2 from; float light; float size [[point_size]]; };

static float4 screen(float2 place, float2 size) { return float4(place.x / size.x * 2 - 1, 1 - place.y / size.y * 2, 0, 1); }

vertex SkyPoint skyPicture(uint i [[vertex_id]], constant SkyVertex *all [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    return {screen(all[i].place, size), all[i].from, all[i].light, 1};
}
fragment float4 skyPictureColor(SkyPoint in [[stage_in]], texture2d<float> picture [[texture(0)]]) {
    constexpr sampler smooth(filter::linear, mip_filter::linear, address::clamp_to_edge);
    float4 color = picture.sample(smooth, in.from);
    return float4(min(color.rgb * in.light, color.a), color.a);
}
/// `from.x` is the dot's width in pixels.
vertex SkyPoint skyDot(uint i [[vertex_id]], constant SkyVertex *all [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
    return {screen(all[i].place, size), float2(0), all[i].light, all[i].from.x};
}
fragment float4 skyDotColor(SkyPoint in [[stage_in]], float2 at [[point_coord]]) {
    float edge = length(at - 0.5) * 2, soft = fwidth(edge);
    return float4(in.light * (1 - smoothstep(1 - soft * 1.5, 1.0, edge)));
}
