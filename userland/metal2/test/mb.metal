#include <metal_stdlib>
using namespace metal;
struct V { float4 position [[position]]; float4 color; };
struct U { float4 v; };
// 16 constant buffers in the fragment stage, each holding 1/64 in red: red = 16/64 = 0.25 (64) when all are read
fragment float4 mb_f(V in [[stage_in]],
 constant U &b0 [[buffer(0)]], constant U &b1 [[buffer(1)]], constant U &b2 [[buffer(2)]], constant U &b3 [[buffer(3)]],
 constant U &b4 [[buffer(4)]], constant U &b5 [[buffer(5)]], constant U &b6 [[buffer(6)]], constant U &b7 [[buffer(7)]],
 constant U &b8 [[buffer(8)]], constant U &b9 [[buffer(9)]], constant U &b10 [[buffer(10)]], constant U &b11 [[buffer(11)]],
 constant U &b12 [[buffer(12)]], constant U &b13 [[buffer(13)]], constant U &b14 [[buffer(14)]], constant U &b15 [[buffer(15)]]) {
 float r=b0.v.r+b1.v.r+b2.v.r+b3.v.r+b4.v.r+b5.v.r+b6.v.r+b7.v.r+b8.v.r+b9.v.r+b10.v.r+b11.v.r+b12.v.r+b13.v.r+b14.v.r+b15.v.r;
 return float4(r, in.color.g, 0, 1);
}
// the vertex stage samples a cube texture (face +X holds 0.75 in green)
vertex V mb_v(uint vid [[vertex_id]], texturecube<float> cube [[texture(0)]], sampler s [[sampler(0)]]) {
 float2 p=float2(float((vid<<1)&2),float(vid&2)); V o; o.position=float4(p*2.0-1.0,0.0,1.0);
 o.color=float4(0, cube.sample(s, float3(1,0,0), level(0)).g, 0, 1); return o;
}
