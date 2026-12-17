/* a8test: A8 textures over a buffer (CoreAnimation's glyph and shape masks), the rows of A8_ROW bytes (default 224, which
 * relish-metal refuses and the frontend stages) at offset A8_OFF (default 256), A8_W x A8_H texels (209 x 40): the texel
 * (x, y) holds (x * 7 + y * 13) & 255. Read and sampled into an RGBA8 target of the same size; mismatches counted. */
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include "a8test_metallib.h"

static int env(const char *n, int d) { const char *v = getenv(n); return v ? atoi(v) : d; }

int main(void)
{
	@autoreleasepool {
		/* A8_RG=1: an RG8 texture instead (CoreAnimation's 1125x699 keyboard image): red (x*7+y*13), green (x*3+y*5) */
		const int rg = env("A8_RG", 0), bpp = rg ? 2 : 1;
		const int W = env("A8_W", 209), H = env("A8_H", 40), row = env("A8_ROW", 224), off = env("A8_OFF", 256);
		id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
		if (!dev) { printf("FAIL no device\n"); return 1; }
		NSError *e = nil;
		dispatch_data_t data = dispatch_data_create(kA8Test, kA8Test_len, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
		id<MTLLibrary> lib = [dev newLibraryWithData:data error:&e];
		MTLRenderPipelineDescriptor *pd = [MTLRenderPipelineDescriptor new];
		pd.vertexFunction = [lib newFunctionWithName:@"a8_v"]; pd.fragmentFunction = [lib newFunctionWithName:@"a8_f"];
		pd.colorAttachments[0].pixelFormat = MTLPixelFormatRGBA8Unorm;
		id<MTLRenderPipelineState> ps = [dev newRenderPipelineStateWithDescriptor:pd error:&e];
		if (!ps) { printf("FAIL pipeline %s\n", e.description.UTF8String); return 1; }
		id<MTLBuffer> b = [dev newBufferWithLength:off + row * H + 4096 options:MTLResourceStorageModeShared];
		uint8_t *p = (uint8_t *)b.contents + off;
		memset(b.contents, 0x55, b.length);
		for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
			p[y * row + x * bpp] = (uint8_t)((x * 7 + y * 13) & 255);
			if (rg) p[y * row + x * 2 + 1] = (uint8_t)((x * 3 + y * 5) & 255);
		}
		MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:rg ? MTLPixelFormatRG8Unorm : MTLPixelFormatA8Unorm width:W height:H mipmapped:NO];
		td.usage = MTLTextureUsageShaderRead; td.storageMode = MTLStorageModeShared;
		id<MTLTexture> t = [b newTextureWithDescriptor:td offset:off bytesPerRow:row];
		if (!t) { printf("FAIL no texture over buffer\n"); return 1; }
		MTLTextureDescriptor *od = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:W height:H mipmapped:NO];
		od.usage = MTLTextureUsageRenderTarget; od.storageMode = MTLStorageModeShared;
		id<MTLTexture> out = [dev newTextureWithDescriptor:od];
		id<MTLSamplerState> smp = [dev newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
		id<MTLCommandBuffer> cb = [[dev newCommandQueue] commandBuffer];
		MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
		rp.colorAttachments[0].texture = out; rp.colorAttachments[0].loadAction = MTLLoadActionClear; rp.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> en = [cb renderCommandEncoderWithDescriptor:rp];
		[en setRenderPipelineState:ps]; [en setFragmentTexture:t atIndex:0]; [en setFragmentSamplerState:smp atIndex:0];
		const uint32_t rgv = rg; [en setFragmentBytes:&rgv length:4 atIndex:0];
		[en drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3]; [en endEncoding];
		[cb commit]; [cb waitUntilCompleted];
		uint32_t *px = malloc(W * H * 4);
		[out getBytes:px bytesPerRow:W * 4 fromRegion:MTLRegionMake2D(0, 0, W, H) mipmapLevel:0];
		int badr = 0, bads = 0, shown = 0;
		for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
			int want = (x * 7 + y * 13) & 255, want2 = (x * 3 + y * 5) & 255, r = px[y * W + x] & 255, g = (px[y * W + x] >> 8) & 255,
			    b = (px[y * W + x] >> 16) & 255;
			int readbad = rg ? (abs(r - want) > 1 || abs(g - want2) > 1) : abs(r - want) > 1;
			int samplebad = rg ? abs(b - want) > 1 : abs(g - want) > 1;
			if (readbad) { badr++; if (shown++ < 4) printf("  (%d,%d) got %d %d %d want %d %d\n", x, y, r, g, b, want, rg ? want2 : want); }
			if (samplebad) bads++;
		}
		printf("%dx%d rows %d offset %d: read %d bad, sample %d bad: %s\n", W, H, row, off, badr, bads, badr || bads ? "FAIL" : "PASS");
		return 0;
	}
}
