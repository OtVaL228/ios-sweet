// Copy-back of render targets the driver could not lay over their surface's rows (NativeBridgeMetalFrontend.mm,
// stagedTextureOnBuffer: freedreno wants linear rows 64 bytes apart; backboardd's capture surfaces have 4512-byte rows):
// the texture of ours the pass rendered into is written into the surface's buffer, row by row, as 32-bit texels.
// p.x: the first word, p.y: words per row, p.z: 1 when the format's bytes are BGRA, p.w: 1 when it is sRGB.
#include <metal_stdlib>
using namespace metal;
kernel void stage_copy(texture2d<float, access::read> t [[texture(0)]], device uint *b [[buffer(0)]],
                       constant uint4 &p [[buffer(1)]], uint2 g [[thread_position_in_grid]]) {
 if (g.x >= t.get_width() || g.y >= t.get_height()) return;
 float4 c = t.read(g);
 if (p.z != 0) c = c.bgra;
 b[p.x + g.y * p.y + g.x] = p.w != 0 ? pack_float_to_srgb_unorm4x8(c) : pack_float_to_unorm4x8(c);
}
