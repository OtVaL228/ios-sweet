#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
vertex V so_v(uint vid [[vertex_id]]) { float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o; }
// an 8x8 texture whose texel (x, y) holds x/8 in red and y/8 in green, read at texel (2, 3)'s center:
// red/green: plain, blue: with offset (2, 1) (red of texel 4: 0.5), alpha: with offset (-1, 2) and level(0) (green of y 5: 0.625)
fragment float4 so_f(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) {
 float2 uv = float2(2.5/8.0, 3.5/8.0);
 float4 a = t.sample(s, uv);
 float4 b = t.sample(s, uv, int2(2, 1));
 float4 c = t.sample(s, uv, level(0), int2(-1, 2));
 return float4(a.r, a.g, b.r, c.g);
}
