#include <metal_stdlib>
using namespace metal;
constant float4 kColor [[function_constant(0)]];
constant half4 kHalf [[function_constant(1)]];
constant bool kUseHalf [[function_constant(2)]];
constant float kScale = is_function_constant_defined(kColor) ? 1.0 : 0.0;
struct V { float4 position [[position]]; };
vertex V fc_v(uint vid [[vertex_id]]) { float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0); return o; }
fragment float4 fc_f(V in [[stage_in]]) { return kUseHalf ? float4(kHalf) : kColor * kScale; }
