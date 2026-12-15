// YCbCr -> RGB for a driver without YCbCr textures (relish-metal): QuartzCore asks a two-plane 420 texture over a video
// frame's IOSurface; the frontend (NativeBridgeMetalFrontend.mm, convertedYCbCrTexture) answers an RGB texture of its
// own and fills it from the surface's luma (R8) and chroma (RG8) planes with this pass before every command buffer that
// samples it. rgb = (dot(r, v), dot(g, v), dot(b, v)) for v = (Y, Cb, Cr, 1): range and matrix folded in by the caller.
#include <metal_stdlib>
using namespace metal;
struct YccV { float4 position [[position]]; };
struct YccParams { float4 r, g, b; };
vertex YccV ycc_v(uint vid [[vertex_id]]) {
 float2 p=float2(float((vid<<1)&2),float(vid&2)); YccV o; o.position=float4(p*2.0-1.0,0.0,1.0); return o;
}
fragment float4 ycc_f(YccV in [[stage_in]], texture2d<float, access::read> luma [[texture(0)]],
                      texture2d<float> chroma [[texture(1)]], constant YccParams &p [[buffer(0)]]) {
 constexpr sampler s(filter::linear, address::clamp_to_edge, coord::normalized);
 uint2 q=uint2(in.position.xy);
 float y=luma.read(min(q,uint2(luma.get_width()-1,luma.get_height()-1))).r;
 float2 c=chroma.sample(s,(in.position.xy)/float2(luma.get_width(),luma.get_height())).rg;
 float4 v=float4(y,c.x,c.y,1.0);
 return float4(saturate(dot(p.r,v)),saturate(dot(p.g,v)),saturate(dot(p.b,v)),1.0);
}
