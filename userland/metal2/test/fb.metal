#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
vertex V fb_v(uint vid [[vertex_id]]) { float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o; }
// reads the pixel's current color: r -> 1 - r, g -> g + 0.5
fragment float4 fb_f(V in [[stage_in]], float4 c [[color(0)]]) { return float4(1.0 - c.r, min(c.g + 0.5, 1.0), c.b, 1.0); }
// returns what it read (one draw over the clear color shows the fetch itself)
fragment float4 fb_id_f(V in [[stage_in]], float4 c [[color(0)]]) { return c; }
