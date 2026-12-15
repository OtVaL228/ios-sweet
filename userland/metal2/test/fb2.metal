#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
// full-screen strip per instance
vertex V acc_v(uint vid [[vertex_id]], uint iid [[instance_id]]) {
 float2 p=float2(float(vid&1),float(vid>>1)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o;
}
struct AccOut { float4 c0 [[color(0)]]; float c2 [[color(2)]]; };
// adds 0.25 to attachment 2 (blend one + one), leaves attachment 0 (write mask 0)
fragment AccOut acc_f(V in [[stage_in]]) { AccOut o; o.c0=float4(0); o.c2=0.25; return o; }
// reads attachment 2's coverage and writes it to attachment 0 as red
struct BlitOut { float4 c0 [[color(0)]]; };
fragment BlitOut show_f(V in [[stage_in]], float cov [[color(2)]]) { BlitOut o; o.c0=float4(cov,0,0,1); return o; }
// variant: also writes attachment 2 back
struct Blit2Out { float4 c0 [[color(0)]]; float c2 [[color(2)]]; };
fragment Blit2Out show2_f(V in [[stage_in]], float cov [[color(2)]]) { Blit2Out o; o.c0=float4(cov,0,0,1); o.c2=cov; return o; }
// variant for an RGBA8 attachment 2
struct AccOut8 { float4 c0 [[color(0)]]; float4 c2 [[color(2)]]; };
fragment AccOut8 acc8_f(V in [[stage_in]]) { AccOut8 o; o.c0=float4(0); o.c2=float4(0.25,0,0,0); return o; }
fragment BlitOut show8_f(V in [[stage_in]], float4 cov [[color(2)]]) { BlitOut o; o.c0=float4(cov.r,0,0,1); return o; }
