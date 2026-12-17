#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; };
vertex V h16_v(uint vid [[vertex_id]]) { float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o; }
// half data from setFragmentBytes (buffer 0) and from a buffer (buffer 1), at odd half offsets
struct H { half a; half3 b; half2 c; half d; float e; };
fragment float4 h16_f(V in [[stage_in]], constant H &x [[buffer(0)]], constant H *y [[buffer(1)]]) {
 uint px = uint(in.position.x);
 if (px == 0) return float4(x.a, x.b.y, x.c.x, x.d);
 if (px == 1) return float4(y[1].a, y[1].b.z, y[1].c.y, float(x.e));
 return float4(float(x.b.x) + float(y[0].d), float(x.c.y) * float(y[1].b.x), 0, 1);
}
