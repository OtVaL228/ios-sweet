#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; float4 color; };
// the vertex stage reads an R32Float texture (WebKit/Maps labels read positions this way): texel 1 is the red level,
// texel 2 the green one, both through a sampler (nearest, pixel coordinates) and by read()
vertex V vt_v(uint vid [[vertex_id]], texture2d<float> data [[texture(0)]], sampler s [[sampler(0)]]) {
 float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0);
 float r=data.sample(s, float2(1.5, 0.5)).r; float g=data.read(uint2(2,0)).r;
 o.color=float4(r,g,0,1); return o;
}
fragment float4 vt_f(V in [[stage_in]]) { return in.color; }
vertex V vtn_v(uint vid [[vertex_id]], texture2d<float> data [[texture(0)]], sampler s [[sampler(0)]]) {
 float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0);
 float r=data.sample(s, float2(1.5/4.0, 0.5), level(0)).r; float g=data.read(uint2(2,0)).r;
 o.color=float4(r,g,0,1); return o;
}
