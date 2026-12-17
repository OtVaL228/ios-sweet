#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; float4 color; };
struct U { float4 rect; float4 color; };   // rect: x0 y0 x1 y1 in clip space
vertex V uo_v(uint vid [[vertex_id]], constant U &u [[buffer(0)]]) {
 float2 q[6]={float2(0,0),float2(1,0),float2(0,1),float2(1,0),float2(1,1),float2(0,1)};
 V o; o.position=float4(mix(u.rect.xy,u.rect.zw,q[vid]),0,1); o.color=u.color; return o;
}
fragment float4 uo_f(V in [[stage_in]]) { return in.color; }
