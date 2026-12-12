// The rotated framebuffer's turning pass (NativeBridgeMetalFrontend.mm, rotatedSurfaceTexture): a landscape texture of
// ours drawn into CoreAnimation's portrait surface. From Project Relish's iOS 16 SweetMetal2 (0196, MIT).
#include <metal_stdlib>
using namespace metal;
struct RotV { float4 position [[position]]; };
vertex RotV rot_v(uint vid [[vertex_id]]) {
 float2 p=float2(float((vid<<1)&2),float(vid&2)); RotV o; o.position=float4(p*2.0-1.0,0.0,1.0); return o;
}
// portrait pixel p (width W = the landscape height, height H = the landscape width)
fragment float4 rot_cw(RotV in [[stage_in]], texture2d<float, access::read> src [[texture(0)]]) {
 uint2 p=uint2(in.position.xy); uint W=src.get_height(); return src.read(uint2(p.y, W-1-min(p.x,W-1)));
}
fragment float4 rot_ccw(RotV in [[stage_in]], texture2d<float, access::read> src [[texture(0)]]) {
 uint2 p=uint2(in.position.xy); uint H=src.get_width(); return src.read(uint2(H-1-min(p.y,H-1), p.x));
}
