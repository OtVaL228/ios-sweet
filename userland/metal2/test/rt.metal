#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
// the left half of the target (x < 0 in clip space)
vertex V rt_v(uint vid [[vertex_id]]) { float2 q[3]={float2(-1,-1),float2(0,-1),float2(-1,3)}; float2 r[3]={float2(0,-1),float2(0,3),float2(-1,3)};
 float2 p = vid < 3 ? q[vid] : r[vid-3]; V o; o.position=float4(p,0,1); return o; }
fragment float4 rt_f(V in [[stage_in]]) { return float4(1,0,0,1); }
