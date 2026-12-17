/* rgtest: partial texture updates at origins (CoreAnimation fills its image atlases so): replaceRegion at (5,3) with padded
 * rows, a blit from a buffer at offset 128 with padded rows to (20,10), a texture-to-texture copy (2,2)->(30,1), and a
 * getBytes of a sub-region. Prints a checksum per step and the texel mismatches against the CPU's model. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <string.h>

enum { W = 40, H = 24 };
static uint32_t model[W * H];

int main(void)
{
	@autoreleasepool {
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		id<MTLCommandQueue> q = [dev newCommandQueue];
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:W height:H mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
		id<MTLTexture> t = [dev newTextureWithDescriptor:td];
		uint32_t zero[W * H]; memset(zero, 0, sizeof zero);
		[t replaceRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0 withBytes:zero bytesPerRow:W * 4];
		/* 1: replaceRegion 7x4 at (5,3), rows of 64 bytes */
		uint32_t src[16 * 4];
		for (int y = 0; y < 4; y++) for (int x = 0; x < 16; x++) src[y * 16 + x] = 0xff000000u | (1u << 16) | (uint32_t)(y << 8) | (uint32_t)x;
		[t replaceRegion:MTLRegionMake2D(5, 3, 7, 4) mipmapLevel:0 withBytes:src bytesPerRow:64];
		for (int y = 0; y < 4; y++) for (int x = 0; x < 7; x++) model[(3 + y) * W + 5 + x] = src[y * 16 + x];
		/* 2: buffer -> texture, 6x5 at (20,10), source offset 128, rows of 48 bytes */
		id<MTLBuffer> b = [dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
		uint32_t *bp = (uint32_t *)((uint8_t *)b.contents + 128);
		for (int y = 0; y < 5; y++) for (int x = 0; x < 12; x++) bp[y * 12 + x] = 0xff000000u | (2u << 16) | (uint32_t)(y << 8) | (uint32_t)x;
		id<MTLCommandBuffer> cb = [q commandBuffer];
		id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
		[bl copyFromBuffer:b sourceOffset:128 sourceBytesPerRow:48 sourceBytesPerImage:48 * 5 sourceSize:MTLSizeMake(6, 5, 1)
		         toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(20, 10, 0)];
		for (int y = 0; y < 5; y++) for (int x = 0; x < 6; x++) model[(10 + y) * W + 20 + x] = bp[y * 12 + x];
		/* 3: texture -> texture, 4x3 from (6,4) to (30,1) */
		[bl copyFromTexture:t sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(6, 4, 0) sourceSize:MTLSizeMake(4, 3, 1)
		          toTexture:t destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(30, 1, 0)];
		for (int y = 0; y < 3; y++) for (int x = 0; x < 4; x++) model[(1 + y) * W + 30 + x] = model[(4 + y) * W + 6 + x];
		[bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
		uint32_t got[W * H];
		[t getBytes:got bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		int bad = 0;
		for (int i = 0; i < W * H; i++) if (got[i] != model[i]) { if (bad < 6) printf("  (%d,%d) got %#x want %#x\n", i % W, i / W, got[i], model[i]); bad++; }
		/* 4: getBytes of a sub-region (5,3) 7x4 into rows of 64 */
		uint32_t sub[16 * 4]; memset(sub, 0, sizeof sub);
		[t getBytes:sub bytesPerRow:64 fromRegion:MTLRegionMake2D(5, 3, 7, 4) mipmapLevel:0];
		int subbad = 0;
		for (int y = 0; y < 4; y++) for (int x = 0; x < 7; x++) if (sub[y * 16 + x] != src[y * 16 + x]) subbad++;
		printf("whole %d bad, sub-read %d bad: %s\n", bad, subbad, bad || subbad ? "FAIL" : "PASS");
		return 0;
	}
}
