#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
vertex V t_v(uint vid [[vertex_id]]) { float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o; }
fragment float4 t_f(V in [[stage_in]], texture2d<float> t [[texture(0)]]) {
 constexpr sampler s(filter::nearest, coord::pixel); return t.sample(s, in.position.xy);
}
