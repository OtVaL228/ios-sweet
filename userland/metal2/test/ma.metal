#include <metal_stdlib>
using namespace metal;
// CoreAnimation's fixed_vert_lph_spc is also made with a vertex descriptor that lists only position (float2) and color
// (half4): its attributes 1 and 2 have no source. Here attribute 1 is added to the position and written out as color.
struct VI { float2 pos [[attribute(0)]]; float2 extra [[attribute(1)]]; half4 color [[attribute(3)]]; };
struct V { float4 position [[position]]; float4 c; };
vertex V ma_v(VI in [[stage_in]]) { V o; o.position = float4(in.pos + in.extra, 0, 1); o.c = float4(float3(in.color.rgb), 1) ; o.c.g = 0.5 + in.extra.x; return o; }
fragment float4 ma_f(V in [[stage_in]]) { return in.c; }
