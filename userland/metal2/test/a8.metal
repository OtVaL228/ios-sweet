#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
vertex V a8_v(uint vid [[vertex_id]]) { float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o; }
// texel (x, y): A8 (u.x 0): alpha read into red, alpha sampled into green; RG8 (u.x 1): red and green read, red sampled into blue
fragment float4 a8_f(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]], constant uint &rg [[buffer(0)]]) {
 uint2 p = uint2(in.position.xy);
 float4 r = t.read(p);
 float4 m = t.sample(s, (float2(p) + 0.5) / float2(t.get_width(), t.get_height()));
 return rg ? float4(r.r, r.g, m.r, 1) : float4(r.a, m.a, 0, 1);
}
