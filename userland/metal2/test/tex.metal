#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
vertex V tx_v(uint vid [[vertex_id]]) { float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o; }
// red: a 1D texture's texel 3; green: level 3 (1x1) of a mipmapped texture after generateMipmaps; blue: a BGR5A1 texel
fragment float4 tx_f(V in [[stage_in]], texture1d<float> t1 [[texture(0)]], texture2d<float> t2 [[texture(1)]],
                     texture2d<float> t3 [[texture(2)]], sampler s [[sampler(0)]]) {
 float r=t1.sample(s, 0.875).r; float g=t2.sample(s, float2(0.5), level(3)).g; float b=t3.sample(s, float2(0.25)).b;
 return float4(r,g,b,1);
}
